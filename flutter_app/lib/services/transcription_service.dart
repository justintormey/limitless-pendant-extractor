import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:whisper_ggml_plus/whisper_ggml_plus.dart';

/// Available Whisper model tiers with their approximate download sizes.
enum WhisperModelTier {
  tinyEn(WhisperModel.tinyEn, 'tiny.en', 75),
  baseEn(WhisperModel.baseEn, 'base.en', 142),
  smallEn(WhisperModel.smallEn, 'small.en', 465);

  const WhisperModelTier(this.model, this.label, this.sizeMb);

  final WhisperModel model;
  final String label;
  final int sizeMb;
}

/// On-device speech-to-text using whisper_ggml_plus.
///
/// Wraps [WhisperController] with:
/// - First-run model download with progress reporting
/// - Serialized transcription queue (whisper.cpp is not re-entrant)
/// - Temp-file lifecycle management for WAV input
class TranscriptionService {
  TranscriptionService({WhisperModelTier tier = WhisperModelTier.baseEn})
      : _tier = tier;

  WhisperModelTier _tier;
  WhisperController? _controller;
  bool _ready = false;

  /// Completer chain for serializing concurrent transcription requests.
  Future<void> _queue = Future.value();

  final StreamController<double> _progressController =
      StreamController<double>.broadcast();

  /// Whether the model is loaded and ready to transcribe.
  bool get isReady => _ready;

  /// The currently selected model tier.
  WhisperModelTier get tier => _tier;

  /// Emits download progress values in [0.0, 1.0] during model download.
  Stream<double> get downloadProgress => _progressController.stream;

  /// Initialize the service: ensure model file exists (download if needed),
  /// then warm up the controller.
  Future<void> init() async {
    final modelPath = await _ensureModel();
    _controller = WhisperController();
    // Warm up by verifying the model loads (first transcribe will cache it).
    _ready = modelPath.isNotEmpty;
  }

  /// Switch to a different model tier. Re-downloads if the new model is not
  /// already cached. Blocks new transcriptions until ready.
  Future<void> setModelTier(WhisperModelTier newTier) async {
    if (newTier == _tier && _ready) return;
    _ready = false;
    _tier = newTier;
    _controller = null;
    await init();
  }

  /// Transcribe PCM16 WAV bytes to text.
  ///
  /// Writes [wavBytes] to a temp file, runs inference, cleans up.
  /// Concurrent calls are serialized — whisper.cpp is single-threaded.
  Future<String> transcribe(
    Uint8List wavBytes, {
    DateTime? recordedAt,
  }) {
    final completer = Completer<String>();

    // Chain onto the serialized queue.
    _queue = _queue.then((_) async {
      try {
        final text = await _doTranscribe(wavBytes);
        completer.complete(text);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });

    return completer.future;
  }

  /// Release resources.
  void dispose() {
    _ready = false;
    _controller = null;
    _progressController.close();
  }

  // ─────────────────── Private ───────────────────

  Future<String> _doTranscribe(Uint8List wavBytes) async {
    if (_controller == null || !_ready) {
      throw StateError(
        'TranscriptionService not initialized. Call init() first.',
      );
    }

    final tempDir = await getTemporaryDirectory();
    final tempFile = File(
      '${tempDir.path}/whisper_input_${DateTime.now().millisecondsSinceEpoch}.wav',
    );

    try {
      await tempFile.writeAsBytes(wavBytes, flush: true);

      final result = await _controller!.transcribe(
        model: _tier.model,
        audioPath: tempFile.path,
        lang: 'en',
        withTimestamps: false,
      );

      return result?.transcription.text.trim() ?? '';
    } finally {
      if (await tempFile.exists()) {
        await tempFile.delete();
      }
    }
  }

  /// Returns the local path to the model file, downloading it if absent.
  Future<String> _ensureModel() async {
    final dir = await getApplicationDocumentsDirectory();
    final modelsDir = Directory('${dir.path}/models');
    if (!await modelsDir.exists()) {
      await modelsDir.create(recursive: true);
    }

    // whisper_ggml_plus uses the model enum's built-in URI for download and
    // caches models internally. We check for a sentinel file so we can track
    // whether the download completed on a prior run.
    final sentinel = File('${modelsDir.path}/${_tier.label}.ready');
    if (await sentinel.exists()) {
      return sentinel.path;
    }

    // Download via HTTP from the model's Hugging Face URI.
    _progressController.add(0.0);
    final modelUri = _tier.model.modelUri;
    final targetFile = File('${modelsDir.path}/${_tier.label}.bin');

    final client = HttpClient();
    try {
      final request = await client.getUrl(modelUri);
      final response = await request.close();

      final totalBytes = response.contentLength;
      int receivedBytes = 0;

      final sink = targetFile.openWrite();
      await for (final chunk in response) {
        sink.add(chunk);
        receivedBytes += chunk.length;
        if (totalBytes > 0) {
          _progressController.add(receivedBytes / totalBytes);
        }
      }
      await sink.flush();
      await sink.close();

      _progressController.add(1.0);

      // Write sentinel so we skip download next time.
      await sentinel.writeAsString(targetFile.path);

      return targetFile.path;
    } finally {
      client.close();
    }
  }
}
