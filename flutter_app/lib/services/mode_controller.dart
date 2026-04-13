import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/flash_page.dart';
import 'limitless_connection.dart';
import 'opus_decoder.dart';
import 'transcript_store.dart';
import 'transcription_service.dart';

// ──────────────────── Pendant Mode ────────────────────

/// High-level operating modes of the pendant connection pipeline.
enum PendantMode {
  disconnected,
  initializing,
  batchSync,
  switchingToRealtime,
  realtime,
}

// ──────────────────── Mode Controller ────────────────────

/// Central coordination service that wires BLE connection, Opus decoding,
/// Whisper transcription, and SQLite storage into a single pipeline.
///
/// ## State machine
/// ```
/// disconnected → initializing → batchSync → switchingToRealtime → realtime
///                                  ↑               ↓
///                                  └───────────────←┘ (on reconnect)
/// ```
///
/// ## ACK discipline
/// ACK is irreversible — the pendant deletes acknowledged pages. The
/// `_pendingAckIndex` advances only after a successful SQLite write.
/// BLE ACK writes use `unawaited()` with an in-flight guard in
/// [LimitlessConnection.acknowledgePages].
class ModeController {
  ModeController({
    required LimitlessConnection connection,
    required OpusDecoderService opusDecoder,
    required TranscriptionService transcriptionService,
    required TranscriptStore store,
  })  : _connection = connection,
        _opusDecoder = opusDecoder,
        _transcription = transcriptionService,
        _store = store;

  final LimitlessConnection _connection;
  final OpusDecoderService _opusDecoder;
  final TranscriptionService _transcription;
  final TranscriptStore _store;

  // ── Public streams ──

  /// Emits mode transitions.
  Stream<PendantMode> get modeStream => _modeController.stream;

  /// Emits live transcript text as it becomes available.
  Stream<String> get liveTranscriptStream => _transcriptController.stream;

  /// Current mode.
  PendantMode get mode => _mode;

  // ── Internal state ──

  PendantMode _mode = PendantMode.disconnected;

  final _modeController = StreamController<PendantMode>.broadcast();
  final _transcriptController = StreamController<String>.broadcast();

  StreamSubscription<FlashPage>? _pageSub;
  StreamSubscription<LimitlessConnectionState>? _connSub;

  Timer? _batchSilenceTimer;

  /// Current session ID in SQLite.
  int? _sessionId;

  /// Number of pages received in the current session.
  int _pageCount = 0;

  /// Highest page index whose transcript has been committed to SQLite.
  int _pendingAckIndex = 0;

  /// Page index at last BLE ACK send.
  int _lastAckedIndex = 0;

  /// Timestamp of the most recent page (for transcript recordedAt).
  int? _lastPageTimestampMs;

  // ── ACK constants ──

  /// Send a BLE ACK every N pages of committed progress.
  static const int _ackPageInterval = 50;

  /// Default batch silence timeout (seconds).
  static const int _batchSilenceTimeoutSec = 10;

  /// Shortened silence timeout when a session-stop flag is seen.
  static const int _batchStopSilenceTimeoutSec = 2;

  // ──────────────────── Lifecycle ────────────────────

  /// Start the controller. Subscribes to connection state and flash pages.
  Future<void> start() async {
    // Resume from last committed ACK index if available.
    final lastAck = await _store.getLastAckedPageIndex('batch');
    if (lastAck != null) {
      _pendingAckIndex = lastAck;
      _lastAckedIndex = lastAck;
    }

    _connSub = _connection.connectionStateStream.listen(_onConnectionState);

    // If already connected, kick off initialization.
    if (_connection.state == LimitlessConnectionState.connected) {
      _onConnected();
    }
  }

  /// Stop the controller and release resources.
  Future<void> dispose() async {
    _batchSilenceTimer?.cancel();
    await _pageSub?.cancel();
    await _connSub?.cancel();

    // Flush any remaining PCM in the decoder.
    await _flushDecoder();

    // Close the current session if open.
    await _closeSession();

    await _modeController.close();
    await _transcriptController.close();
  }

  // ──────────────────── Connection State ────────────────────

  void _onConnectionState(LimitlessConnectionState connState) {
    switch (connState) {
      case LimitlessConnectionState.connected:
        _onConnected();
      case LimitlessConnectionState.disconnected:
      case LimitlessConnectionState.error:
        _onDisconnected();
      case LimitlessConnectionState.scanning:
      case LimitlessConnectionState.connecting:
        // Transitional — no action needed.
        break;
    }
  }

  Future<void> _onConnected() async {
    _setMode(PendantMode.initializing);

    // Subscribe to incoming flash pages.
    _pageSub?.cancel();
    _pageSub = _connection.flashPageStream.listen(_onFlashPage);

    // Open a new session in SQLite.
    _sessionId = await _store.openOrCreateSession(
      DateTime.now().millisecondsSinceEpoch,
      'batch',
    );
    _pageCount = 0;

    // Send concurrent mode: batch + realtime simultaneously.
    try {
      await _connection.startConcurrentMode();
    } catch (e) {
      debugPrint('ModeController: startConcurrentMode failed: $e');
    }

    _setMode(PendantMode.batchSync);
    _resetBatchSilenceTimer();
  }

  void _onDisconnected() {
    _batchSilenceTimer?.cancel();
    _pageSub?.cancel();
    _pageSub = null;
    _opusDecoder.reset();
    _setMode(PendantMode.disconnected);
  }

  // ──────────────────── Flash Page Processing ────────────────────

  void _onFlashPage(FlashPage page) {
    _pageCount++;
    if (page.timestampMs != null) {
      _lastPageTimestampMs = page.timestampMs;
    }

    // Reset batch silence timer on every incoming page.
    if (_mode == PendantMode.batchSync) {
      final timeout = page.didStopSession
          ? _batchStopSilenceTimeoutSec
          : _batchSilenceTimeoutSec;
      _resetBatchSilenceTimer(timeoutSec: timeout);
    }

    // Route Opus frames through the decoder pipeline.
    for (final frame in page.opusFrames) {
      final wav = _opusDecoder.accumulateAndFlush(frame);
      if (wav != null) {
        _onWavReady(wav, page.pageIndex);
      }
    }

    // Track highest page index for ACK (but don't ACK yet).
    if (page.pageIndex > _pendingAckIndex) {
      _pendingAckIndex = page.pageIndex;
    }
  }

  // ──────────────────── Transcription Pipeline ────────────────────

  /// Called when the Opus decoder has accumulated enough PCM for a WAV chunk.
  void _onWavReady(Uint8List wavBytes, int pageIndex) {
    final recordedAtMs =
        _lastPageTimestampMs ?? DateTime.now().millisecondsSinceEpoch;
    final durationMs = _estimateWavDurationMs(wavBytes);

    // Fire-and-forget the async transcription pipeline.
    // Errors are caught internally to prevent stream cancellation.
    unawaited(_transcribeAndStore(
      wavBytes: wavBytes,
      recordedAtMs: recordedAtMs,
      durationMs: durationMs,
      pageIndex: pageIndex,
    ));
  }

  Future<void> _transcribeAndStore({
    required Uint8List wavBytes,
    required int recordedAtMs,
    required int durationMs,
    required int pageIndex,
  }) async {
    try {
      // 1. Transcribe
      final text = await _transcription.transcribe(wavBytes);
      if (text.isEmpty) return;

      // 2. Emit to live stream
      _transcriptController.add(text);

      // 3. Store in SQLite
      await _store.saveTranscript(
        sessionId: _sessionId,
        recordedAtMs: recordedAtMs,
        durationMs: durationMs,
        text: text,
      );

      // 4. Checkpoint ACK index in SQLite (write-ahead)
      if (_sessionId != null && pageIndex > _lastAckedIndex) {
        await _store.updateAckedPageIndex(_sessionId!, pageIndex);
      }

      // 5. Send BLE ACK every _ackPageInterval pages
      _maybeAck(pageIndex);
    } catch (e) {
      debugPrint('ModeController: transcribe/store error: $e');
    }
  }

  // ──────────────────── ACK Logic ────────────────────

  void _maybeAck(int pageIndex) {
    if (pageIndex - _lastAckedIndex >= _ackPageInterval) {
      _lastAckedIndex = pageIndex;
      // Fire-and-forget — LimitlessConnection has its own _ackInFlight mutex.
      unawaited(_connection.acknowledgePages(pageIndex).then(
        (ok) {
          if (ok) {
            debugPrint('ModeController: ACK sent up to page $pageIndex');
          }
        },
      ));
    }
  }

  // ──────────────────── Batch Completion ────────────────────

  void _resetBatchSilenceTimer({int timeoutSec = _batchSilenceTimeoutSec}) {
    _batchSilenceTimer?.cancel();
    _batchSilenceTimer = Timer(
      Duration(seconds: timeoutSec),
      _onBatchSilenceTimeout,
    );
  }

  Future<void> _onBatchSilenceTimeout() async {
    if (_mode != PendantMode.batchSync) return;

    debugPrint('ModeController: batch silence timeout — switching to realtime');

    _setMode(PendantMode.switchingToRealtime);

    // Flush any remaining PCM as a final WAV chunk.
    await _flushDecoder();

    // Send a final ACK for everything we've processed.
    if (_pendingAckIndex > _lastAckedIndex) {
      _lastAckedIndex = _pendingAckIndex;
      if (_sessionId != null) {
        await _store.updateAckedPageIndex(_sessionId!, _pendingAckIndex);
      }
      unawaited(_connection.acknowledgePages(_pendingAckIndex));
    }

    // Close the batch session, open a realtime session.
    await _closeSession();
    _sessionId = await _store.openOrCreateSession(
      DateTime.now().millisecondsSinceEpoch,
      'realtime',
    );
    _pageCount = 0;

    // Switch to realtime-only mode on the pendant.
    try {
      await _connection.startRealtimeMode();
    } catch (e) {
      debugPrint('ModeController: startRealtimeMode failed: $e');
    }

    _setMode(PendantMode.realtime);
  }

  // ──────────────────── Helpers ────────────────────

  void _setMode(PendantMode newMode) {
    if (_mode == newMode) return;
    _mode = newMode;
    _modeController.add(newMode);
    debugPrint('ModeController: mode → $newMode');
  }

  Future<void> _flushDecoder() async {
    final remaining = _opusDecoder.flush();
    if (remaining != null && remaining.isNotEmpty) {
      _onWavReady(remaining, _pendingAckIndex);
    }
  }

  Future<void> _closeSession() async {
    if (_sessionId == null) return;
    await _store.closeSession(
      _sessionId!,
      ackedPageIndex: _pendingAckIndex > 0 ? _pendingAckIndex : null,
      pageCount: _pageCount > 0 ? _pageCount : null,
    );
    _sessionId = null;
  }

  /// Estimate WAV duration from byte length.
  /// Format: 16kHz mono PCM16 (32,000 bytes/sec) + 44-byte header.
  static int _estimateWavDurationMs(Uint8List wavBytes) {
    const bytesPerSec = OpusDecoderService.sampleRate *
        OpusDecoderService.channels *
        OpusDecoderService.bytesPerSample;
    final dataBytes = wavBytes.length > 44 ? wavBytes.length - 44 : 0;
    return (dataBytes * 1000) ~/ bytesPerSec;
  }
}
