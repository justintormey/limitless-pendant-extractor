import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

class _FragmentAccumulator {
  _FragmentAccumulator(this.numFrags);

  int numFrags;
  final Map<int, List<int>> frags = {};
  int lastUpdatedMs = DateTime.now().millisecondsSinceEpoch;
}

// Limitless BLE UUIDs
final limitlessServiceUuid = Guid('632de001-604c-446b-a80f-7963e950f3fb');
final limitlessTxCharUuid = Guid('632de002-604c-446b-a80f-7963e950f3fb');
final limitlessRxCharUuid = Guid('632de003-604c-446b-a80f-7963e950f3fb');
final batteryServiceUuid = Guid('0000180f-0000-1000-8000-00805f9b34fb');
final batteryLevelCharUuid = Guid('00002a19-0000-1000-8000-00805f9b34fb');

class BatchDownloadPage extends StatefulWidget {
  const BatchDownloadPage({super.key});

  @override
  State<BatchDownloadPage> createState() => _BatchDownloadPageState();
}

class _BatchDownloadPageState extends State<BatchDownloadPage> {
  static final DateTime _postFeb4StartDate = DateTime(2026, 2, 5);
  static const int _ackCutoffThroughFeb4 = 1918387;
  static const int _progressAckIntervalPages = 50;
  static const double _secondsPerFlashPage = 1.4;

  BluetoothDevice? _device;
  BluetoothCharacteristic? _txChar;
  BluetoothCharacteristic? _rxChar;
  StreamSubscription? _rxSubscription;

  bool _isScanning = false;
  bool _isConnected = false;
  bool _isDownloading = false;
  String _status = 'Not connected';
  int _batteryLevel = -1;

  // BLE protocol state
  int _messageIndex = 0;
  int _requestId = 0;
  final Map<int, _FragmentAccumulator> _fragmentBuffer = {};
  int _highestPageIndexSeen = -1;
  int _lastAcknowledgedPageIndex = -1;
  bool _ackInFlight = false;

  // Streaming file writer - NO in-memory buffers!
  IOSink? _outputSink;
  File? _currentFile;
  int _bytesInCurrentFile = 0;
  int _totalBytesAllFiles = 0;
  int _fileCount = 0;
  bool _isRotatingFile = false;
  static const int _maxBytesPerFile = 5 * 1024 * 1024; // 5MB per file

  // Session management
  String _sessionTimestamp = '';
  String _sessionId = '';

  // Resume support
  bool _hasResumableSession = false;
  Map<String, dynamic>? _savedState;

  // Timestamp tracking
  String _lastDeviceTime = '';
  int _deviceTimeMs = 0;
  List<String> _timestampLog = [];

  // Recording dates tracking
  Map<String, int> _framesByDate = {}; // date string -> frame count
  String _currentRecordingDate = '';
  DateTime? _oldestDate;
  DateTime? _newestDate;

  // Date range filter
  late DateTime _filterStartDate;
  late DateTime _filterEndDate;
  bool _filterEnabled = true;
  bool _advanceCursorWithAcks = false;
  bool _applyArchiveCutoffAck = false;
  bool _archiveCutoffApplied = false;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    _filterStartDate = _postFeb4StartDate.isAfter(today)
        ? today
        : _postFeb4StartDate;
    _filterEndDate = DateTime(now.year, now.month, now.day);
    _loadSavedState();
    _loadCheckpoint();
  }

  @override
  void dispose() {
    _outputSink?.close();
    _rxSubscription?.cancel();
    _device?.disconnect();
    super.dispose();
  }

  // ============== State Persistence ==============

  String get _stateFilePath =>
      '${Directory.systemTemp.path}/limitless_download_state.json';
  String get _checkpointFilePath =>
      '${Directory.systemTemp.path}/limitless_sync_checkpoint.json';

  Future<void> _loadSavedState() async {
    try {
      final file = File(_stateFilePath);
      if (await file.exists()) {
        final content = await file.readAsString();
        _savedState = json.decode(content);

        // Check if session is recent (within 24 hours)
        final savedTime = _savedState!['timestamp'] as int? ?? 0;
        final now = DateTime.now().millisecondsSinceEpoch;
        final hoursSince = (now - savedTime) / (1000 * 60 * 60);

        if (hoursSince < 24 && (_savedState!['totalBytes'] as int? ?? 0) > 0) {
          // Restore date info for display
          final savedFramesByDate =
              _savedState!['framesByDate'] as Map<String, dynamic>?;
          if (savedFramesByDate != null) {
            _framesByDate = savedFramesByDate.map(
              (k, v) => MapEntry(k, v as int),
            );
          }

          String dateInfo = '';
          if (_framesByDate.isNotEmpty) {
            dateInfo = '\nDates: ${_framesByDate.length} days found';
          }

          setState(() {
            _hasResumableSession = true;
            _status =
                'Previous session found:\n${((_savedState!['totalBytes'] ?? 0) / (1024 * 1024)).toStringAsFixed(1)} MB in ${_savedState!['fileCount']} files$dateInfo\nTap Resume to continue';
          });
        }
      }
    } catch (e) {
      debugPrint('Error loading state: $e');
    }
  }

  Future<void> _loadCheckpoint() async {
    try {
      final file = File(_checkpointFilePath);
      if (!await file.exists()) return;

      final content = await file.readAsString();
      final checkpoint = json.decode(content) as Map<String, dynamic>;

      final lastAck = checkpoint['lastAcknowledgedPageIndex'] as int?;
      final cutoffApplied = checkpoint['archiveCutoffApplied'] as bool?;
      final inferredCutoffApplied = (lastAck ?? -1) >= _ackCutoffThroughFeb4;
      if (mounted) {
        setState(() {
          if (lastAck != null && lastAck >= 0) {
            _lastAcknowledgedPageIndex = lastAck;
          }
          _archiveCutoffApplied =
              (cutoffApplied ?? false) || inferredCutoffApplied;
        });
      } else {
        if (lastAck != null && lastAck >= 0) {
          _lastAcknowledgedPageIndex = lastAck;
        }
        _archiveCutoffApplied =
            (cutoffApplied ?? false) || inferredCutoffApplied;
      }
    } catch (e) {
      debugPrint('Error loading checkpoint: $e');
    }
  }

  Future<void> _saveCheckpoint() async {
    try {
      final checkpoint = {
        'lastAcknowledgedPageIndex': _lastAcknowledgedPageIndex,
        'archiveCutoffApplied': _archiveCutoffApplied,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      };
      final file = File(_checkpointFilePath);
      await file.writeAsString(json.encode(checkpoint));
    } catch (e) {
      debugPrint('Error saving checkpoint: $e');
    }
  }

  Future<void> _resetLocalCheckpoint() async {
    if (_isDownloading) return;
    setState(() {
      _lastAcknowledgedPageIndex = 0;
      _highestPageIndexSeen = 0;
      _archiveCutoffApplied = false;
      _advanceCursorWithAcks = false;
      _applyArchiveCutoffAck = false;
      _status =
          'Local ACK cursor reset to page 0.\nStart Batch Download to re-read available pages.';
    });
    await _saveCheckpoint();
  }

  Future<void> _saveState() async {
    try {
      final state = {
        'sessionId': _sessionId,
        'sessionTimestamp': _sessionTimestamp,
        'totalBytes': _totalBytesAllFiles,
        'fileCount': _fileCount,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'timestampLog': _timestampLog
            .take(100)
            .toList(), // Keep last 100 timestamps
        'deviceTimeMs': _deviceTimeMs,
        'framesByDate': _framesByDate,
        'oldestDate': _oldestDate?.millisecondsSinceEpoch,
        'newestDate': _newestDate?.millisecondsSinceEpoch,
      };
      final file = File(_stateFilePath);
      await file.writeAsString(json.encode(state));
      debugPrint(
        'State saved: ${_totalBytesAllFiles} bytes, ${_framesByDate.length} dates',
      );
    } catch (e) {
      debugPrint('Error saving state: $e');
    }
  }

  Future<void> _clearSavedState() async {
    try {
      final file = File(_stateFilePath);
      if (await file.exists()) {
        await file.delete();
      }
      _savedState = null;
      _hasResumableSession = false;
    } catch (e) {
      debugPrint('Error clearing state: $e');
    }
  }

  // ============== Connection ==============

  Future<void> _scanAndConnect() async {
    setState(() {
      _isScanning = true;
      _status = 'Scanning for Pendant...';
    });

    try {
      if (await FlutterBluePlus.adapterState.first !=
          BluetoothAdapterState.on) {
        setState(() {
          _status = 'Bluetooth is off';
          _isScanning = false;
        });
        return;
      }

      // Fallback path: iOS may already know the peripheral even when it is not actively advertising.
      final knownDevices = await FlutterBluePlus.systemDevices([
        limitlessServiceUuid,
      ]);
      for (final d in knownDevices) {
        final name = d.platformName;
        if (name.contains('Pendant') ||
            name.contains('Limitless') ||
            name.isNotEmpty) {
          await _connectToDevice(d);
          return;
        }
      }

      final foundDevice = Completer<BluetoothDevice?>();
      final subscription = FlutterBluePlus.scanResults.listen(
        (results) {
          for (final r in results) {
            final name = r.device.platformName;
            final matchesName =
                name.contains('Pendant') || name.contains('Limitless');
            final matchesService = r.advertisementData.serviceUuids.any(
              (uuid) =>
                  uuid.toString().toLowerCase() ==
                  limitlessServiceUuid.toString().toLowerCase(),
            );
            if (matchesName || matchesService) {
              if (!foundDevice.isCompleted) {
                foundDevice.complete(r.device);
              }
              return;
            }
          }
        },
        onError: (e) {
          if (!foundDevice.isCompleted) {
            foundDevice.completeError(e);
          }
        },
      );

      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 15));

      BluetoothDevice? candidate;
      try {
        candidate = await foundDevice.future.timeout(
          const Duration(seconds: 16),
          onTimeout: () => null,
        );
      } finally {
        await subscription.cancel();
        try {
          await FlutterBluePlus.stopScan();
        } catch (_) {}
      }

      if (candidate != null) {
        await _connectToDevice(candidate);
        return;
      }

      setState(() {
        _status =
            'Pendant not found.\nMake sure it is awake and not connected to another app/phone.';
        _isScanning = false;
      });
    } catch (e) {
      setState(() {
        _status = 'Scan error: $e';
        _isScanning = false;
      });
    }
  }

  Future<void> _connectToDevice(BluetoothDevice device) async {
    setState(() {
      _status = 'Connecting to ${device.platformName}...';
    });

    try {
      try {
        await device.connect(timeout: const Duration(seconds: 15));
      } catch (e) {
        final msg = e.toString().toLowerCase();
        if (!msg.contains('already connected')) {
          rethrow;
        }
      }
      _device = device;

      setState(() {
        _status = 'Discovering services...';
      });

      final services = await device.discoverServices();

      for (final service in services) {
        if (service.uuid == limitlessServiceUuid) {
          for (final char in service.characteristics) {
            if (char.uuid == limitlessTxCharUuid) {
              _txChar = char;
            } else if (char.uuid == limitlessRxCharUuid) {
              _rxChar = char;
            }
          }
        }
        if (service.uuid == batteryServiceUuid) {
          for (final char in service.characteristics) {
            if (char.uuid == batteryLevelCharUuid) {
              try {
                final data = await char.read();
                if (data.isNotEmpty) {
                  setState(() => _batteryLevel = data[0]);
                }
              } catch (_) {}
            }
          }
        }
      }

      if (_txChar == null || _rxChar == null) {
        setState(() {
          _status = 'Limitless service not found on device';
          _isScanning = false;
        });
        return;
      }

      debugPrint('TX properties: ${_formatCharProperties(_txChar!)}');
      debugPrint('RX properties: ${_formatCharProperties(_rxChar!)}');

      // Subscribe to RX characteristic
      if (!_supportsNotify(_rxChar!)) {
        setState(() {
          _status = 'RX characteristic does not support notifications';
          _isScanning = false;
        });
        return;
      }

      await _rxChar!.setNotifyValue(true);
      _rxSubscription = _rxChar!.lastValueStream.listen((data) {
        _handleNotification(data);
      });

      // Also subscribe to TX if possible
      if (_supportsNotify(_txChar!)) {
        await _txChar!.setNotifyValue(true);
        _txChar!.lastValueStream.listen((data) {
          _handleNotification(data);
        });
      } else {
        debugPrint(
          'TX char does not support notify/indicate; skipping TX subscription',
        );
      }

      await Future.delayed(const Duration(seconds: 1));

      // Initialize
      await _sendTimeSync();
      await Future.delayed(const Duration(seconds: 1));
      await _sendEnableDataStream();
      await Future.delayed(const Duration(seconds: 1));
      await _sendGetDeviceStatus();

      setState(() {
        _isConnected = true;
        _isScanning = false;
        if (_hasResumableSession) {
          _status =
              'Connected! Previous session available.\nTap Resume or Start New.';
        } else {
          _status = 'Connected! Ready to download.';
        }
      });
    } catch (e) {
      setState(() {
        if (_isBleSecurityError(e)) {
          _status =
              'Connection error: BLE encryption/authentication required.\n'
              'Pair the pendant in macOS Bluetooth settings, then reconnect.';
        } else {
          _status = 'Connection error: $e';
        }
        _isScanning = false;
      });
    }
  }

  // ============== File Management ==============

  Future<void> _createNewOutputFile() async {
    _isRotatingFile = true;

    // Close previous file if exists
    if (_outputSink != null) {
      await _outputSink!.flush();
      await _outputSink!.close();
      _outputSink = null;

      // Save state after each file rotation
      await _saveState();
    }

    _fileCount++;

    final tempDir = Directory.systemTemp;
    final docPath = tempDir.path;

    _currentFile = File(
      '$docPath/limitless_chunk_${_fileCount}_$_sessionTimestamp.bin',
    );
    _outputSink = _currentFile!.openWrite();
    _bytesInCurrentFile = 0;
    _isRotatingFile = false;

    debugPrint('Created new file: ${_currentFile!.path}');
  }

  // ============== Data Handling ==============

  // Track total bytes streamed (including skipped) for UI updates
  int _bytesStreamed = 0;

  void _handleNotification(List<int> data) {
    if (data.isEmpty) return;

    // Track page indices from protobuf so we can ACK progress incrementally.
    _trackPageIndexFromNotification(data);

    // Always extract timestamps to track current date
    _extractTimestamp(data);

    // Only process writes when downloading and sink is ready
    if (!_isDownloading || _outputSink == null || _isRotatingFile) return;

    _bytesStreamed += data.length;

    // Check if current date passes the filter
    final shouldSave =
        !_filterEnabled ||
        (_currentRecordingDate.isNotEmpty &&
            _isInFilterRange(_currentRecordingDate));

    if (shouldSave) {
      // Write directly to disk - NO buffering
      try {
        _outputSink!.add(Uint8List.fromList(data));
        _bytesInCurrentFile += data.length;
        _totalBytesAllFiles += data.length;
      } catch (e) {
        debugPrint('Write error (ignoring): $e');
        return;
      }

      // Rotate file every 5MB
      if (_bytesInCurrentFile >= _maxBytesPerFile && !_isRotatingFile) {
        debugPrint(
          'Rotating file at ${(_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(1)} MB',
        );
        _createNewOutputFile();
      }
    }

    // Update UI periodically
    if (_bytesStreamed % (512 * 1024) < data.length) {
      setState(() {
        if (_filterEnabled &&
            _currentRecordingDate.isNotEmpty &&
            !_isInFilterRange(_currentRecordingDate)) {
          final startStr = _formatDate(_filterStartDate);
          if (_currentRecordingDate.compareTo(startStr) < 0) {
            _status =
                'Skipping $_currentRecordingDate...\nWaiting for $startStr';
          } else {
            _status = 'Skipping $_currentRecordingDate (past end date)';
          }
        } else {
          final mbSaved = (_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(
            1,
          );
          _status = 'Saving: $mbSaved MB\nFiles: $_fileCount';
          if (_currentRecordingDate.isNotEmpty) {
            _status += '\nRecording: $_currentRecordingDate';
          }
        }
        final mbStreamed = (_bytesStreamed / (1024 * 1024)).toStringAsFixed(1);
        _status += '\n\nStreamed: $mbStreamed MB total';
        if (_framesByDate.isNotEmpty) {
          _status += '\nDates seen: ${_framesByDate.length}';
        }
      });
    }
  }

  void _trackPageIndexFromNotification(List<int> data) {
    if (data.isEmpty || data.first != 0x08) return;

    int pos = 0;
    int? messageIndex;
    int seq = 0;
    int numFrags = 1;
    List<int>? payload;

    try {
      while (pos < data.length) {
        final tag = data[pos];
        final fieldNum = tag >> 3;
        final wireType = tag & 0x07;
        pos++;

        if (wireType == 0) {
          final result = _decodeVarint(data, pos);
          final value = result[0] as int;
          pos = result[1] as int;

          if (fieldNum == 1) {
            messageIndex = value;
          } else if (fieldNum == 2) {
            seq = value;
          } else if (fieldNum == 3) {
            numFrags = value;
          }
        } else if (wireType == 2) {
          final lengthResult = _decodeVarint(data, pos);
          final length = lengthResult[0] as int;
          pos = lengthResult[1] as int;
          if (length < 0 || pos + length > data.length) return;

          if (fieldNum == 4) {
            payload = data.sublist(pos, pos + length);
          }
          pos += length;
        } else {
          return;
        }
      }
    } catch (_) {
      return;
    }

    if (messageIndex == null || payload == null) return;
    if (numFrags <= 0 || seq < 0 || seq >= numFrags) return;

    if (numFrags == 1) {
      _processReassembledPayload(payload);
      return;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final entry = _fragmentBuffer.putIfAbsent(
      messageIndex,
      () => _FragmentAccumulator(numFrags),
    );
    if (entry.numFrags != numFrags) {
      entry.numFrags = numFrags;
      entry.frags.clear();
    }
    entry.lastUpdatedMs = nowMs;
    entry.frags[seq] = payload;

    if (entry.frags.length == entry.numFrags) {
      final complete = <int>[];
      for (int i = 0; i < entry.numFrags; i++) {
        final frag = entry.frags[i];
        if (frag == null) {
          return;
        }
        complete.addAll(frag);
      }
      _fragmentBuffer.remove(messageIndex);
      _processReassembledPayload(complete);
    } else if (_fragmentBuffer.length > 2048) {
      _pruneFragmentBuffer(nowMs);
    }
  }

  void _pruneFragmentBuffer(int nowMs) {
    final staleBefore = nowMs - 10000;
    final staleKeys = _fragmentBuffer.entries
        .where((entry) => entry.value.lastUpdatedMs < staleBefore)
        .map((entry) => entry.key)
        .toList();
    for (final key in staleKeys) {
      _fragmentBuffer.remove(key);
    }

    if (_fragmentBuffer.length > 4096) {
      final overflowKeys = _fragmentBuffer.keys
          .take(_fragmentBuffer.length - 2048)
          .toList();
      for (final key in overflowKeys) {
        _fragmentBuffer.remove(key);
      }
    }
  }

  void _processReassembledPayload(List<int> payload) {
    int pos = 0;
    while (pos < payload.length) {
      final tag = payload[pos];
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;
      pos++;

      if (wireType == 0) {
        final result = _decodeVarint(payload, pos);
        pos = result[1] as int;
      } else if (wireType == 2) {
        final lengthResult = _decodeVarint(payload, pos);
        final length = lengthResult[0] as int;
        pos = lengthResult[1] as int;
        if (length < 0 || pos + length > payload.length) return;

        if (fieldNum == 2) {
          _processStorageBuffer(payload.sublist(pos, pos + length));
        }
        pos += length;
      } else {
        return;
      }
    }
  }

  void _processStorageBuffer(List<int> storageData) {
    int pos = 0;
    int? pageIndex;
    List<int>? flashPageData;

    while (pos < storageData.length) {
      final tag = storageData[pos];
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;
      pos++;

      if (wireType == 0) {
        final result = _decodeVarint(storageData, pos);
        final value = result[0] as int;
        pos = result[1] as int;
        if (fieldNum == 5) {
          pageIndex = value;
        }
      } else if (wireType == 2) {
        final lengthResult = _decodeVarint(storageData, pos);
        final length = lengthResult[0] as int;
        pos = lengthResult[1] as int;
        if (length < 0 || pos + length > storageData.length) return;
        if (fieldNum == 6) {
          flashPageData = storageData.sublist(pos, pos + length);
        }
        pos += length;
      } else {
        return;
      }
    }

    if (pageIndex != null) {
      _onPageIndexSeen(pageIndex);
    }
    if (flashPageData != null) {
      final timestampMs = _parseFlashPageTimestampMs(flashPageData);
      if (timestampMs != null) {
        _updateRecordingDateFromEpochMs(timestampMs);
      }
    }
  }

  void _onPageIndexSeen(int pageIndex) {
    if (pageIndex <= _highestPageIndexSeen) return;
    _highestPageIndexSeen = pageIndex;

    if (_isDownloading &&
        _advanceCursorWithAcks &&
        (_lastAcknowledgedPageIndex < 0 ||
            pageIndex - _lastAcknowledgedPageIndex >=
                _progressAckIntervalPages)) {
      unawaited(_sendCheckpointAck(pageIndex, reason: 'progress'));
    }
  }

  int? _parseFlashPageTimestampMs(List<int> flashPageData) {
    int pos = 0;
    while (pos < flashPageData.length) {
      final tag = flashPageData[pos];
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;
      pos++;

      if (wireType == 0) {
        final result = _decodeVarint(flashPageData, pos);
        final value = result[0] as int;
        pos = result[1] as int;
        if (fieldNum == 1 && value > 1577836800000 && value < 2200000000000) {
          return value;
        }
      } else if (wireType == 2) {
        final lengthResult = _decodeVarint(flashPageData, pos);
        final length = lengthResult[0] as int;
        pos = lengthResult[1] as int;
        if (length < 0 || pos + length > flashPageData.length) return null;
        pos += length;
      } else {
        return null;
      }
    }
    return null;
  }

  void _updateRecordingDateFromEpochMs(int timestampMs) {
    if (timestampMs <= 0) return;

    _deviceTimeMs = timestampMs;
    final recordingDate = DateTime.fromMillisecondsSinceEpoch(timestampMs);
    final dateStr =
        '${recordingDate.year}-${recordingDate.month.toString().padLeft(2, '0')}-${recordingDate.day.toString().padLeft(2, '0')}';

    _framesByDate[dateStr] = (_framesByDate[dateStr] ?? 0) + 1;
    _currentRecordingDate = dateStr;

    if (_oldestDate == null || recordingDate.isBefore(_oldestDate!)) {
      _oldestDate = recordingDate;
    }
    if (_newestDate == null || recordingDate.isAfter(_newestDate!)) {
      _newestDate = recordingDate;
    }
  }

  void _extractTimestamp(List<int> data) {
    // Look for device time patterns like [HH:MM:SS.mmm
    try {
      final str = String.fromCharCodes(data.where((c) => c >= 32 && c < 127));

      // Pattern: [HH:MM:SS.mmm,uuu]
      final timePattern = RegExp(r'\[(\d{2}:\d{2}:\d{2}\.\d{3})');
      final match = timePattern.firstMatch(str);
      if (match != null) {
        _lastDeviceTime = match.group(1)!;
        _timestampLog.add(
          '${DateTime.now().toIso8601String()}|$_lastDeviceTime|$_totalBytesAllFiles',
        );

        // Keep only last 1000 entries
        if (_timestampLog.length > 1000) {
          _timestampLog = _timestampLog.sublist(_timestampLog.length - 1000);
        }
      }

      // Also look for "Set device time to XXXXX" pattern - this gives us the recording date!
      final setTimePattern = RegExp(r'Set device time to (\d+)');
      final setMatch = setTimePattern.firstMatch(str);
      if (setMatch != null) {
        final parsed = int.tryParse(setMatch.group(1)!);
        if (parsed != null) {
          _updateRecordingDateFromEpochMs(parsed);
          if (_framesByDate.length % 10 == 0) {
            debugPrint(
              'Recording date markers detected: ${_framesByDate.length} days',
            );
          }
        }
      }
    } catch (_) {}
  }

  // ============== Protocol Encoding ==============

  List<dynamic> _decodeVarint(List<int> data, int pos) {
    int result = 0;
    int shift = 0;
    while (pos < data.length) {
      final byte = data[pos];
      pos++;
      result |= (byte & 0x7f) << shift;
      if ((byte & 0x80) == 0) break;
      shift += 7;
    }
    return [result, pos];
  }

  List<int> _encodeVarint(int value) {
    final result = <int>[];
    while (value > 0x7f) {
      result.add((value & 0x7f) | 0x80);
      value >>= 7;
    }
    result.add(value & 0x7f);
    return result.isNotEmpty ? result : [0];
  }

  List<int> _encodeField(int fieldNum, int wireType, List<int> value) {
    final tag = (fieldNum << 3) | wireType;
    return [..._encodeVarint(tag), ...value];
  }

  List<int> _encodeBytesField(int fieldNum, List<int> data) {
    final length = _encodeVarint(data.length);
    return _encodeField(fieldNum, 2, [...length, ...data]);
  }

  List<int> _encodeMessage(int fieldNum, List<int> msgBytes) {
    return _encodeBytesField(fieldNum, msgBytes);
  }

  List<int> _encodeInt64Field(int fieldNum, int value) {
    return _encodeField(fieldNum, 0, _encodeVarint(value));
  }

  List<int> _encodeInt32Field(int fieldNum, int value) {
    return _encodeField(fieldNum, 0, _encodeVarint(value));
  }

  List<int> _encodeBleWrapper(List<int> payload) {
    final msg = <int>[];
    msg.addAll(_encodeInt32Field(1, _messageIndex));
    msg.addAll(_encodeInt32Field(2, 0));
    msg.addAll(_encodeInt32Field(3, 1));
    msg.addAll(_encodeBytesField(4, payload));
    _messageIndex++;
    return msg;
  }

  bool _supportsNotify(BluetoothCharacteristic characteristic) {
    return characteristic.properties.notify ||
        characteristic.properties.indicate;
  }

  String _formatCharProperties(BluetoothCharacteristic characteristic) {
    final p = characteristic.properties;
    final supported = <String>[];
    if (p.read) supported.add('read');
    if (p.write) supported.add('write');
    if (p.writeWithoutResponse) supported.add('writeWithoutResponse');
    if (p.notify) supported.add('notify');
    if (p.indicate) supported.add('indicate');
    if (p.broadcast) supported.add('broadcast');
    if (p.authenticatedSignedWrites) supported.add('authenticatedSignedWrites');
    if (p.extendedProperties) supported.add('extendedProperties');
    if (p.notifyEncryptionRequired) supported.add('notifyEncryptionRequired');
    if (p.indicateEncryptionRequired) {
      supported.add('indicateEncryptionRequired');
    }
    return supported.join(', ');
  }

  bool _isBleSecurityError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('encryption is insufficient') ||
        msg.contains('authentication is insufficient') ||
        msg.contains('insufficient encryption') ||
        msg.contains('insufficient authentication');
  }

  Future<void> _writeTx(List<int> payload, {required String op}) async {
    if (_txChar == null) {
      throw StateError('TX characteristic is not available');
    }
    try {
      await _txChar!.write(payload);
    } catch (e) {
      debugPrint('$op write ERROR: $e');
      if (_isBleSecurityError(e) && mounted) {
        setState(() {
          _status =
              'BLE write blocked by security.\n'
              'Pair/authenticate pendant in macOS Bluetooth settings, then reconnect.';
        });
      }
      rethrow;
    }
  }

  List<int> _encodeRequestData() {
    _requestId++;
    final msg = <int>[];
    msg.addAll(_encodeInt64Field(1, _requestId));
    msg.addAll(_encodeField(2, 0, [0x00]));
    return _encodeMessage(30, msg);
  }

  Future<void> _sendTimeSync() async {
    final timestampMs = DateTime.now().millisecondsSinceEpoch;
    final timeMsg = _encodeInt64Field(1, timestampMs);
    final cmd = [..._encodeMessage(6, timeMsg), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _writeTx(wrapped, op: 'TimeSync');
  }

  Future<void> _sendEnableDataStream() async {
    final msg = <int>[];
    msg.addAll(_encodeField(1, 0, [0x00]));
    msg.addAll(_encodeField(2, 0, [0x01]));
    final cmd = [..._encodeMessage(8, msg), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _writeTx(wrapped, op: 'EnableDataStream');
  }

  Future<void> _sendGetDeviceStatus() async {
    final cmd = [..._encodeMessage(21, []), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _writeTx(wrapped, op: 'GetDeviceStatus');
  }

  Future<void> _sendDownloadFlashPages({
    bool batchMode = true,
    bool realTime = false,
  }) async {
    final msg = <int>[];
    msg.addAll(_encodeField(1, 0, [batchMode ? 0x01 : 0x00]));
    msg.addAll(_encodeField(2, 0, [realTime ? 0x01 : 0x00]));
    final cmd = [..._encodeMessage(8, msg), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _writeTx(wrapped, op: 'DownloadFlashPages');
  }

  Future<void> _sendAcknowledgeProcessedData(int upToIndex) async {
    final ackMsg = _encodeInt32Field(1, upToIndex);
    final cmd = [..._encodeMessage(7, ackMsg), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _writeTx(wrapped, op: 'AckProcessedData');
  }

  Future<void> _sendCheckpointAck(
    int upToIndex, {
    required String reason,
  }) async {
    if (!_advanceCursorWithAcks) return;
    if (_txChar == null || !_isConnected || upToIndex <= 0) return;
    if (_ackInFlight) return;
    if (upToIndex <= _lastAcknowledgedPageIndex) return;

    _ackInFlight = true;
    try {
      await _sendAcknowledgeProcessedData(upToIndex);
      _lastAcknowledgedPageIndex = upToIndex;
      await _saveCheckpoint();
      debugPrint('ACK [$reason] up to page $upToIndex');
    } catch (e) {
      debugPrint('ACK [$reason] failed: $e');
    } finally {
      _ackInFlight = false;
    }
  }

  // ============== Download Control ==============

  Future<void> _startBatchDownload({bool resume = false}) async {
    if (!_isConnected || _txChar == null) return;
    _fragmentBuffer.clear();
    _highestPageIndexSeen = _lastAcknowledgedPageIndex;

    if (resume && _savedState != null) {
      // Resume from saved state
      _sessionTimestamp =
          _savedState!['sessionTimestamp'] ??
          DateTime.now()
              .toIso8601String()
              .replaceAll(':', '-')
              .replaceAll('.', '-');
      _sessionId =
          _savedState!['sessionId'] ??
          DateTime.now().millisecondsSinceEpoch.toString();
      _totalBytesAllFiles = _savedState!['totalBytes'] ?? 0;
      _fileCount = _savedState!['fileCount'] ?? 0;
      _timestampLog = List<String>.from(_savedState!['timestampLog'] ?? []);
      _deviceTimeMs = _savedState!['deviceTimeMs'] ?? 0;

      // Restore date tracking
      final savedFramesByDate =
          _savedState!['framesByDate'] as Map<String, dynamic>?;
      if (savedFramesByDate != null) {
        _framesByDate = savedFramesByDate.map((k, v) => MapEntry(k, v as int));
      }
      final oldestMs = _savedState!['oldestDate'] as int?;
      final newestMs = _savedState!['newestDate'] as int?;
      if (oldestMs != null)
        _oldestDate = DateTime.fromMillisecondsSinceEpoch(oldestMs);
      if (newestMs != null)
        _newestDate = DateTime.fromMillisecondsSinceEpoch(newestMs);

      debugPrint('Resuming session: $_sessionId');
      debugPrint(
        'Previous: ${_totalBytesAllFiles} bytes, ${_fileCount} files, ${_framesByDate.length} dates',
      );
    } else {
      // Start new session
      _totalBytesAllFiles = 0;
      _fileCount = 0;
      _bytesInCurrentFile = 0;
      _bytesStreamed = 0;
      _timestampLog = [];
      _framesByDate = {};
      _oldestDate = null;
      _newestDate = null;
      _currentRecordingDate = '';
      _sessionTimestamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .replaceAll('.', '-');
      _sessionId = DateTime.now().millisecondsSinceEpoch.toString();
      await _clearSavedState();
    }

    if (!resume &&
        _advanceCursorWithAcks &&
        _applyArchiveCutoffAck &&
        !_archiveCutoffApplied) {
      try {
        setState(
          () => _status = 'Applying one-time cutoff through 2026-02-04...',
        );
        await _sendCheckpointAck(
          _ackCutoffThroughFeb4,
          reason: 'bootstrap-cutoff',
        );
        _archiveCutoffApplied = true;
        await _saveCheckpoint();
        await Future.delayed(const Duration(milliseconds: 300));
      } catch (e) {
        debugPrint('ACK cutoff failed: $e');
      }
    }

    // Create output file
    await _createNewOutputFile();

    setState(() {
      _isDownloading = true;
      _hasResumableSession = false;
      _status = resume ? 'Resuming download...' : 'Starting batch download...';
    });

    try {
      await _sendDownloadFlashPages(batchMode: true, realTime: false);
      setState(() => _status = 'Downloading... waiting for data...');
    } catch (e) {
      await _outputSink?.close();
      _outputSink = null;
      setState(() {
        _isDownloading = false;
        _status = 'Error starting download: $e';
      });
    }
  }

  Future<void> _stopAndSave() async {
    setState(() {
      _isDownloading = false;
      _status = 'Saving...';
    });

    try {
      await _sendDownloadFlashPages(batchMode: false, realTime: true);
    } catch (_) {}

    // Ensure the next run starts after what we already archived in this run.
    if (_advanceCursorWithAcks &&
        _highestPageIndexSeen > _lastAcknowledgedPageIndex) {
      await _sendCheckpointAck(_highestPageIndexSeen, reason: 'final-save');
    }
    _fragmentBuffer.clear();

    // Close the file
    await _outputSink?.flush();
    await _outputSink?.close();
    _outputSink = null;

    // Save final state
    await _saveState();

    // Save timestamp log to separate file
    await _saveTimestampLog();

    final mbTotal = (_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(1);

    setState(() {
      _hasResumableSession = true;
      _status =
          'Saved!\nTotal: $mbTotal MB\nFiles: $_fileCount\n\nResume later or transfer files.';
    });

    debugPrint('Download saved: $mbTotal MB in $_fileCount files');
  }

  Future<void> _saveTimestampLog() async {
    try {
      final tempDir = Directory.systemTemp;
      final logFile = File(
        '${tempDir.path}/limitless_timestamps_$_sessionTimestamp.txt',
      );
      final content = _timestampLog.join('\n');
      await logFile.writeAsString(content);
      debugPrint('Timestamp log saved: ${logFile.path}');
    } catch (e) {
      debugPrint('Error saving timestamp log: $e');
    }
  }

  // ============== Helpers ==============

  List<String> get _sortedDates {
    final dates = _framesByDate.keys.toList();
    dates.sort((a, b) => b.compareTo(a)); // Newest first
    return dates;
  }

  String _formatDate(DateTime dt) {
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }

  bool _isInFilterRange(String dateStr) {
    if (!_filterEnabled) return true;
    final startStr = _formatDate(_filterStartDate);
    final endStr = _formatDate(_filterEndDate);
    return dateStr.compareTo(startStr) >= 0 && dateStr.compareTo(endStr) <= 0;
  }

  // ============== UI ==============

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Limitless Batch Downloader'),
        backgroundColor: const Color(0xFF1C1C1E),
      ),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Status card
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1C1C1E),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                _isConnected
                                    ? Icons.bluetooth_connected
                                    : Icons.bluetooth_disabled,
                                color: _isConnected
                                    ? Colors.green
                                    : Colors.grey,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _isConnected ? 'Connected' : 'Disconnected',
                                style: TextStyle(
                                  color: _isConnected
                                      ? Colors.green
                                      : Colors.grey,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const Spacer(),
                              if (_batteryLevel >= 0)
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.battery_full,
                                      color: Colors.green,
                                      size: 20,
                                    ),
                                    const SizedBox(width: 4),
                                    Text('$_batteryLevel%'),
                                  ],
                                ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Text(_status, style: const TextStyle(fontSize: 14)),
                        ],
                      ),
                    ),

                    const SizedBox(height: 20),

                    // Download stats
                    if (_isDownloading || _totalBytesAllFiles > 0)
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1C1C1E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceAround,
                              children: [
                                _buildStat('Files', _fileCount.toString()),
                                _buildStat(
                                  'Total',
                                  '${(_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(1)} MB',
                                ),
                                _buildStat(
                                  'Current',
                                  '${(_bytesInCurrentFile / (1024 * 1024)).toStringAsFixed(1)} MB',
                                ),
                              ],
                            ),
                            if (_lastDeviceTime.isNotEmpty) ...[
                              const SizedBox(height: 12),
                              Text(
                                'Device time: $_lastDeviceTime',
                                style: TextStyle(
                                  color: Colors.grey[400],
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),

                    // Recordings by date list
                    if (_framesByDate.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1C1C1E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.calendar_today, size: 18),
                                const SizedBox(width: 8),
                                Text(
                                  'Recordings by Date (${_framesByDate.length} days)',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            if (_filterEnabled) ...[
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.blue.withOpacity(0.15),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Row(
                                  children: [
                                    const Icon(
                                      Icons.filter_alt,
                                      size: 16,
                                      color: Colors.blue,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'Saving: ${_formatDate(_filterStartDate)} to ${_formatDate(_filterEndDate)}',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: Colors.blue,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 12),
                            ],
                            // Date list (scrollable)
                            SizedBox(
                              height: 150,
                              child: ListView.builder(
                                itemCount: _sortedDates.length,
                                itemBuilder: (context, index) {
                                  final date = _sortedDates[index];
                                  final pageCount = _framesByDate[date] ?? 0;
                                  final minutes =
                                      (pageCount * _secondsPerFlashPage / 60)
                                          .toStringAsFixed(1);
                                  final inRange = _isInFilterRange(date);

                                  return Container(
                                    margin: const EdgeInsets.only(bottom: 4),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 8,
                                    ),
                                    decoration: BoxDecoration(
                                      color: inRange
                                          ? Colors.blue.withOpacity(0.2)
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(6),
                                      border: inRange
                                          ? Border.all(
                                              color: Colors.blue.withOpacity(
                                                0.5,
                                              ),
                                            )
                                          : null,
                                    ),
                                    child: Row(
                                      children: [
                                        if (inRange)
                                          const Icon(
                                            Icons.save,
                                            size: 14,
                                            color: Colors.blue,
                                          )
                                        else
                                          Icon(
                                            Icons.skip_next,
                                            size: 14,
                                            color: Colors.grey[600],
                                          ),
                                        const SizedBox(width: 8),
                                        Text(
                                          date,
                                          style: const TextStyle(
                                            fontFamily: 'monospace',
                                          ),
                                        ),
                                        const Spacer(),
                                        Text(
                                          '~$minutes min',
                                          style: TextStyle(
                                            color: Colors.grey[400],
                                            fontSize: 12,
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],

                    // Date filter controls
                    if (_isConnected && !_isDownloading) ...[
                      const SizedBox(height: 16),
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1C1C1E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Icon(Icons.date_range, size: 18),
                                const SizedBox(width: 8),
                                const Text(
                                  'Date Filter',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                                const Spacer(),
                                Switch(
                                  value: _filterEnabled,
                                  onChanged: (v) =>
                                      setState(() => _filterEnabled = v),
                                  activeColor: Colors.blue,
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Checkbox(
                                  value: _advanceCursorWithAcks,
                                  onChanged: _isDownloading
                                      ? null
                                      : (v) => setState(() {
                                          _advanceCursorWithAcks = v ?? false;
                                          if (!_advanceCursorWithAcks) {
                                            _applyArchiveCutoffAck = false;
                                          }
                                        }),
                                  activeColor: Colors.redAccent,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    _advanceCursorWithAcks
                                        ? 'ACK to device is enabled (this advances pendant cursor)'
                                        : 'ACK to device is disabled (safer for re-reading older data)',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Colors.redAccent,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                Checkbox(
                                  value: _applyArchiveCutoffAck,
                                  onChanged:
                                      (!_advanceCursorWithAcks ||
                                          _archiveCutoffApplied)
                                      ? null
                                      : (v) => setState(
                                          () => _applyArchiveCutoffAck =
                                              v ?? false,
                                        ),
                                  activeColor: Colors.orange,
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    !_advanceCursorWithAcks
                                        ? 'Enable ACK to device above to use one-time cutoff.'
                                        : _archiveCutoffApplied
                                        ? 'One-time 2026-02-04 cutoff already applied'
                                        : 'Apply one-time cutoff through 2026-02-04 before first download',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Colors.orange,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _lastAcknowledgedPageIndex >= 0
                                  ? 'Auto-resume checkpoint page: $_lastAcknowledgedPageIndex'
                                  : 'Auto-resume checkpoint page: not set yet',
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.grey[400],
                              ),
                            ),
                            const SizedBox(height: 6),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: TextButton.icon(
                                onPressed: _isDownloading
                                    ? null
                                    : () => _resetLocalCheckpoint(),
                                icon: const Icon(Icons.restart_alt, size: 16),
                                label: const Text('Reset Local ACK Cursor'),
                              ),
                            ),
                            if (_filterEnabled) ...[
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Expanded(
                                    child: _buildDateButton(
                                      'From',
                                      _filterStartDate,
                                      (picked) {
                                        setState(
                                          () => _filterStartDate = picked,
                                        );
                                      },
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: _buildDateButton(
                                      'To',
                                      _filterEndDate,
                                      (picked) {
                                        setState(() => _filterEndDate = picked);
                                      },
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  _buildPresetChip('Last 7 days', () {
                                    final now = DateTime.now();
                                    setState(() {
                                      _filterStartDate = DateTime(
                                        now.year,
                                        now.month,
                                        now.day,
                                      ).subtract(const Duration(days: 7));
                                      _filterEndDate = DateTime(
                                        now.year,
                                        now.month,
                                        now.day,
                                      );
                                    });
                                  }),
                                  const SizedBox(width: 8),
                                  _buildPresetChip('Last 30 days', () {
                                    final now = DateTime.now();
                                    setState(() {
                                      _filterStartDate = DateTime(
                                        now.year,
                                        now.month,
                                        now.day,
                                      ).subtract(const Duration(days: 30));
                                      _filterEndDate = DateTime(
                                        now.year,
                                        now.month,
                                        now.day,
                                      );
                                    });
                                  }),
                                  const SizedBox(width: 8),
                                  _buildPresetChip('All', () {
                                    setState(() => _filterEnabled = false);
                                  }),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),

            const SizedBox(height: 12),

            // Action buttons
            if (!_isConnected)
              ElevatedButton.icon(
                onPressed: _isScanning ? null : _scanAndConnect,
                icon: _isScanning
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.bluetooth_searching),
                label: Text(_isScanning ? 'Scanning...' : 'Connect to Pendant'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  backgroundColor: Colors.blue,
                ),
              ),

            if (_isConnected && !_isDownloading) ...[
              if (_hasResumableSession) ...[
                ElevatedButton.icon(
                  onPressed: () => _startBatchDownload(resume: true),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Resume Download'),
                  style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    backgroundColor: Colors.orange,
                  ),
                ),
                const SizedBox(height: 12),
              ],
              ElevatedButton.icon(
                onPressed: () => _startBatchDownload(resume: false),
                icon: const Icon(Icons.download),
                label: Text(
                  _hasResumableSession
                      ? 'Start New Download'
                      : 'Start Batch Download',
                ),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  backgroundColor: Colors.green,
                ),
              ),
            ],

            if (_isDownloading) ...[
              ElevatedButton.icon(
                onPressed: _stopAndSave,
                icon: const Icon(Icons.pause),
                label: const Text('Pause & Save'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  backgroundColor: Colors.orange,
                ),
              ),
            ],

            const SizedBox(height: 20),
          ],
        ),
      ),
    );
  }

  Widget _buildStat(String label, String value) {
    return Column(
      children: [
        Text(
          value,
          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
        ),
        Text(label, style: TextStyle(color: Colors.grey[400], fontSize: 12)),
      ],
    );
  }

  Widget _buildDateButton(
    String label,
    DateTime date,
    ValueChanged<DateTime> onPicked,
  ) {
    return GestureDetector(
      onTap: () async {
        final picked = await showDatePicker(
          context: context,
          initialDate: date,
          firstDate: DateTime(2025, 1, 1),
          lastDate: DateTime.now(),
          builder: (context, child) {
            return Theme(
              data: ThemeData.dark().copyWith(
                colorScheme: const ColorScheme.dark(primary: Colors.blue),
              ),
              child: child!,
            );
          },
        );
        if (picked != null) onPicked(picked);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.08),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(color: Colors.grey[400], fontSize: 11),
            ),
            const SizedBox(height: 4),
            Text(
              _formatDate(date),
              style: const TextStyle(fontSize: 15, fontFamily: 'monospace'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPresetChip(String label, VoidCallback onTap) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.08),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(label, style: const TextStyle(fontSize: 12)),
      ),
    );
  }
}
