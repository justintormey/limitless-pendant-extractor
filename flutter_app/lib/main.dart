import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

void main() {
  runApp(const LimitlessBatchDownloaderApp());
}

class LimitlessBatchDownloaderApp extends StatelessWidget {
  const LimitlessBatchDownloaderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Limitless Batch Downloader',
      theme: ThemeData.dark().copyWith(
        primaryColor: Colors.blue,
        scaffoldBackgroundColor: const Color(0xFF0D0D0D),
      ),
      home: const BatchDownloadPage(),
    );
  }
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

  // Target date range (Jan 29 - Feb 4, 2026)
  static const String _targetStartDate = '2026-01-29';
  static const String _targetEndDate = '2026-02-04';

  @override
  void initState() {
    super.initState();
    _loadSavedState();
  }

  @override
  void dispose() {
    _outputSink?.close();
    _rxSubscription?.cancel();
    _device?.disconnect();
    super.dispose();
  }

  // ============== State Persistence ==============

  String get _stateFilePath => '${Directory.systemTemp.path}/limitless_download_state.json';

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
          final savedFramesByDate = _savedState!['framesByDate'] as Map<String, dynamic>?;
          if (savedFramesByDate != null) {
            _framesByDate = savedFramesByDate.map((k, v) => MapEntry(k, v as int));
          }

          String dateInfo = '';
          if (_framesByDate.isNotEmpty) {
            dateInfo = '\nDates: ${_framesByDate.length} days found';
            if (_hasTargetDates()) {
              dateInfo += '\n✓ Target dates available!';
            }
          }

          setState(() {
            _hasResumableSession = true;
            _status = 'Previous session found:\n${((_savedState!['totalBytes'] ?? 0) / (1024 * 1024)).toStringAsFixed(1)} MB in ${_savedState!['fileCount']} files$dateInfo\nTap Resume to continue';
          });
        }
      }
    } catch (e) {
      debugPrint('Error loading state: $e');
    }
  }

  Future<void> _saveState() async {
    try {
      final state = {
        'sessionId': _sessionId,
        'sessionTimestamp': _sessionTimestamp,
        'totalBytes': _totalBytesAllFiles,
        'fileCount': _fileCount,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'timestampLog': _timestampLog.take(100).toList(), // Keep last 100 timestamps
        'deviceTimeMs': _deviceTimeMs,
        'framesByDate': _framesByDate,
        'oldestDate': _oldestDate?.millisecondsSinceEpoch,
        'newestDate': _newestDate?.millisecondsSinceEpoch,
      };
      final file = File(_stateFilePath);
      await file.writeAsString(json.encode(state));
      debugPrint('State saved: ${_totalBytesAllFiles} bytes, ${_framesByDate.length} dates');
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
      if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
        setState(() {
          _status = 'Bluetooth is off';
          _isScanning = false;
        });
        return;
      }

      await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));

      await for (final result in FlutterBluePlus.scanResults) {
        for (final r in result) {
          final name = r.device.platformName;
          if (name.contains('Pendant') || name.contains('Limitless')) {
            await FlutterBluePlus.stopScan();
            await _connectToDevice(r.device);
            return;
          }
          for (final uuid in r.advertisementData.serviceUuids) {
            if (uuid.toString().toLowerCase() == limitlessServiceUuid.toString().toLowerCase()) {
              await FlutterBluePlus.stopScan();
              await _connectToDevice(r.device);
              return;
            }
          }
        }
      }

      setState(() {
        _status = 'Pendant not found. Make sure it\'s nearby.';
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
      await device.connect(timeout: const Duration(seconds: 15));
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

      // Subscribe to RX characteristic
      await _rxChar!.setNotifyValue(true);
      _rxSubscription = _rxChar!.lastValueStream.listen((data) {
        _handleNotification(data);
      });

      // Also subscribe to TX if possible
      try {
        await _txChar!.setNotifyValue(true);
        _txChar!.lastValueStream.listen((data) {
          _handleNotification(data);
        });
      } catch (e) {
        debugPrint('Could not subscribe to TX char: $e');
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
          _status = 'Connected! Previous session available.\nTap Resume or Start New.';
        } else {
          _status = 'Connected! Ready to download.';
        }
      });
    } catch (e) {
      setState(() {
        _status = 'Connection error: $e';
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

    _currentFile = File('$docPath/limitless_chunk_${_fileCount}_$_sessionTimestamp.bin');
    _outputSink = _currentFile!.openWrite();
    _bytesInCurrentFile = 0;
    _isRotatingFile = false;

    debugPrint('Created new file: ${_currentFile!.path}');
  }

  // ============== Data Handling ==============

  void _handleNotification(List<int> data) {
    if (data.isEmpty) return;

    // Try to extract device timestamp from log messages
    _extractTimestamp(data);

    // Only write to disk when downloading and sink is ready
    if (!_isDownloading || _outputSink == null || _isRotatingFile) return;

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
      debugPrint('Rotating file at ${(_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(1)} MB');
      _createNewOutputFile();
    }

    // Update UI every 500KB
    if (_totalBytesAllFiles % (512 * 1024) < data.length) {
      setState(() {
        final mbReceived = (_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(1);
        final estMinutes = (_totalBytesAllFiles / 1700).toStringAsFixed(0);
        _status = 'Receiving: $mbReceived MB\nFiles: $_fileCount\nEst: ~$estMinutes min audio';
        if (_currentRecordingDate.isNotEmpty) {
          _status += '\n\nCurrent date: $_currentRecordingDate';
        }
        if (_framesByDate.isNotEmpty) {
          _status += '\nDates found: ${_framesByDate.length}';
          // Show if we've reached target dates
          final hasTargetDates = _framesByDate.keys.any((d) =>
              d.compareTo('2026-01-29') >= 0 && d.compareTo('2026-02-04') <= 0);
          if (hasTargetDates) {
            _status += '\n✓ Target dates (Jan 29-Feb 4) found!';
          }
        }
      });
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
        _timestampLog.add('${DateTime.now().toIso8601String()}|$_lastDeviceTime|$_totalBytesAllFiles');

        // Keep only last 1000 entries
        if (_timestampLog.length > 1000) {
          _timestampLog = _timestampLog.sublist(_timestampLog.length - 1000);
        }
      }

      // Also look for "Set device time to XXXXX" pattern - this gives us the recording date!
      final setTimePattern = RegExp(r'Set device time to (\d+)');
      final setMatch = setTimePattern.firstMatch(str);
      if (setMatch != null) {
        _deviceTimeMs = int.tryParse(setMatch.group(1)!) ?? 0;
        if (_deviceTimeMs > 0) {
          final recordingDate = DateTime.fromMillisecondsSinceEpoch(_deviceTimeMs);
          final dateStr = '${recordingDate.year}-${recordingDate.month.toString().padLeft(2, '0')}-${recordingDate.day.toString().padLeft(2, '0')}';

          // Track frames per date
          _framesByDate[dateStr] = (_framesByDate[dateStr] ?? 0) + 1;
          _currentRecordingDate = dateStr;

          // Track date range
          if (_oldestDate == null || recordingDate.isBefore(_oldestDate!)) {
            _oldestDate = recordingDate;
          }
          if (_newestDate == null || recordingDate.isAfter(_newestDate!)) {
            _newestDate = recordingDate;
          }

          debugPrint('Recording date: $dateStr (total dates: ${_framesByDate.length})');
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
    try {
      await _txChar?.write(wrapped);
    } catch (e) {
      debugPrint('TimeSync write ERROR: $e');
    }
  }

  Future<void> _sendEnableDataStream() async {
    final msg = <int>[];
    msg.addAll(_encodeField(1, 0, [0x00]));
    msg.addAll(_encodeField(2, 0, [0x01]));
    final cmd = [..._encodeMessage(8, msg), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _txChar?.write(wrapped);
  }

  Future<void> _sendGetDeviceStatus() async {
    final cmd = [..._encodeMessage(21, []), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _txChar?.write(wrapped);
  }

  Future<void> _sendDownloadFlashPages({bool batchMode = true, bool realTime = false}) async {
    final msg = <int>[];
    msg.addAll(_encodeField(1, 0, [batchMode ? 0x01 : 0x00]));
    msg.addAll(_encodeField(2, 0, [realTime ? 0x01 : 0x00]));
    final cmd = [..._encodeMessage(8, msg), ..._encodeRequestData()];
    final wrapped = _encodeBleWrapper(cmd);
    await _txChar?.write(wrapped);
  }

  // ============== Download Control ==============

  Future<void> _startBatchDownload({bool resume = false}) async {
    if (!_isConnected || _txChar == null) return;

    if (resume && _savedState != null) {
      // Resume from saved state
      _sessionTimestamp = _savedState!['sessionTimestamp'] ?? DateTime.now().toIso8601String().replaceAll(':', '-').replaceAll('.', '-');
      _sessionId = _savedState!['sessionId'] ?? DateTime.now().millisecondsSinceEpoch.toString();
      _totalBytesAllFiles = _savedState!['totalBytes'] ?? 0;
      _fileCount = _savedState!['fileCount'] ?? 0;
      _timestampLog = List<String>.from(_savedState!['timestampLog'] ?? []);
      _deviceTimeMs = _savedState!['deviceTimeMs'] ?? 0;

      // Restore date tracking
      final savedFramesByDate = _savedState!['framesByDate'] as Map<String, dynamic>?;
      if (savedFramesByDate != null) {
        _framesByDate = savedFramesByDate.map((k, v) => MapEntry(k, v as int));
      }
      final oldestMs = _savedState!['oldestDate'] as int?;
      final newestMs = _savedState!['newestDate'] as int?;
      if (oldestMs != null) _oldestDate = DateTime.fromMillisecondsSinceEpoch(oldestMs);
      if (newestMs != null) _newestDate = DateTime.fromMillisecondsSinceEpoch(newestMs);

      debugPrint('Resuming session: $_sessionId');
      debugPrint('Previous: ${_totalBytesAllFiles} bytes, ${_fileCount} files, ${_framesByDate.length} dates');
    } else {
      // Start new session
      _totalBytesAllFiles = 0;
      _fileCount = 0;
      _bytesInCurrentFile = 0;
      _timestampLog = [];
      _framesByDate = {};
      _oldestDate = null;
      _newestDate = null;
      _currentRecordingDate = '';
      _sessionTimestamp = DateTime.now().toIso8601String().replaceAll(':', '-').replaceAll('.', '-');
      _sessionId = DateTime.now().millisecondsSinceEpoch.toString();
      await _clearSavedState();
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
      _status = 'Saved!\nTotal: $mbTotal MB\nFiles: $_fileCount\n\nResume later or transfer files.';
    });

    debugPrint('Download saved: $mbTotal MB in $_fileCount files');
  }

  Future<void> _saveTimestampLog() async {
    try {
      final tempDir = Directory.systemTemp;
      final logFile = File('${tempDir.path}/limitless_timestamps_$_sessionTimestamp.txt');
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

  bool _isTargetDate(String dateStr) {
    return dateStr.compareTo(_targetStartDate) >= 0 && dateStr.compareTo(_targetEndDate) <= 0;
  }

  bool _hasTargetDates() {
    return _framesByDate.keys.any((d) => _isTargetDate(d));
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
                        _isConnected ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
                        color: _isConnected ? Colors.green : Colors.grey,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _isConnected ? 'Connected' : 'Disconnected',
                        style: TextStyle(
                          color: _isConnected ? Colors.green : Colors.grey,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const Spacer(),
                      if (_batteryLevel >= 0)
                        Row(
                          children: [
                            const Icon(Icons.battery_full, color: Colors.green, size: 20),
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
                        _buildStat('Total', '${(_totalBytesAllFiles / (1024 * 1024)).toStringAsFixed(1)} MB'),
                        _buildStat('Current', '${(_bytesInCurrentFile / (1024 * 1024)).toStringAsFixed(1)} MB'),
                      ],
                    ),
                    if (_lastDeviceTime.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        'Device time: $_lastDeviceTime',
                        style: TextStyle(color: Colors.grey[400], fontSize: 12),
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
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    // Show target date range indicator
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: _hasTargetDates() ? Colors.green.withOpacity(0.2) : Colors.orange.withOpacity(0.2),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            _hasTargetDates() ? Icons.check_circle : Icons.hourglass_empty,
                            size: 16,
                            color: _hasTargetDates() ? Colors.green : Colors.orange,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _hasTargetDates()
                                  ? 'Target dates (Jan 29 - Feb 4) available!'
                                  : 'Keep downloading to reach Jan 29 - Feb 4...',
                              style: TextStyle(
                                fontSize: 12,
                                color: _hasTargetDates() ? Colors.green : Colors.orange,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    // Date list (scrollable)
                    SizedBox(
                      height: 150,
                      child: ListView.builder(
                        itemCount: _sortedDates.length,
                        itemBuilder: (context, index) {
                          final date = _sortedDates[index];
                          final frames = _framesByDate[date] ?? 0;
                          final minutes = (frames * 20 / 1000 / 60).toStringAsFixed(1);
                          final isTargetDate = _isTargetDate(date);

                          return Container(
                            margin: const EdgeInsets.only(bottom: 4),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: isTargetDate
                                  ? Colors.blue.withOpacity(0.2)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                              border: isTargetDate
                                  ? Border.all(color: Colors.blue.withOpacity(0.5))
                                  : null,
                            ),
                            child: Row(
                              children: [
                                if (isTargetDate)
                                  const Icon(Icons.star, size: 14, color: Colors.blue)
                                else
                                  const SizedBox(width: 14),
                                const SizedBox(width: 8),
                                Text(date, style: const TextStyle(fontFamily: 'monospace')),
                                const Spacer(),
                                Text(
                                  '~$minutes min',
                                  style: TextStyle(color: Colors.grey[400], fontSize: 12),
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

            const Spacer(),

            // Action buttons
            if (!_isConnected)
              ElevatedButton.icon(
                onPressed: _isScanning ? null : _scanAndConnect,
                icon: _isScanning
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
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
                label: Text(_hasResumableSession ? 'Start New Download' : 'Start Batch Download'),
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
        Text(value, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
        Text(label, style: TextStyle(color: Colors.grey[400], fontSize: 12)),
      ],
    );
  }
}
