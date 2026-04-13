import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../models/flash_page.dart';
import 'limitless_protocol.dart';

// ──────────────────── BLE UUIDs ────────────────────

final _limitlessServiceUuid = Guid('632de001-604c-446b-a80f-7963e950f3fb');
final _limitlessTxCharUuid = Guid('632de002-604c-446b-a80f-7963e950f3fb');
final _limitlessRxCharUuid = Guid('632de003-604c-446b-a80f-7963e950f3fb');
final _batteryServiceUuid = Guid('0000180f-0000-1000-8000-00805f9b34fb');
final _batteryLevelCharUuid = Guid('00002a19-0000-1000-8000-00805f9b34fb');

// ──────────────────── Connection States ────────────────────

/// High-level connection lifecycle states.
enum LimitlessConnectionState {
  disconnected,
  scanning,
  connecting,
  connected,
  error,
}

// ──────────────────── Fragment Accumulator ────────────────────

class _FragmentAccumulator {
  _FragmentAccumulator(this.numFrags);

  int numFrags;
  final Map<int, List<int>> frags = {};
  int lastUpdatedMs = DateTime.now().millisecondsSinceEpoch;
}

// ──────────────────── Connection Service ────────────────────

/// Manages BLE connection to the Limitless pendant.
///
/// Provides typed streams for [FlashPage] and connection state changes,
/// auto-reconnect on disconnect, fragment reassembly, and command senders
/// for mode control and page acknowledgment.
///
/// Depends on [LimitlessProtocol] for all encode/decode operations.
class LimitlessConnection {
  // ── Public streams ──

  /// Emits parsed flash pages as they arrive via BLE notifications.
  Stream<FlashPage> get flashPageStream => _flashPageController.stream;

  /// Emits high-level connection state transitions.
  Stream<LimitlessConnectionState> get connectionStateStream =>
      _connectionStateController.stream;

  /// Current connection state.
  LimitlessConnectionState get state => _state;

  /// Last known battery level (0-100), or -1 if unknown.
  int get batteryLevel => _batteryLevel;

  /// Whether auto-reconnect is enabled (default: true).
  bool autoReconnect = true;

  // ── Internal state ──

  LimitlessConnectionState _state = LimitlessConnectionState.disconnected;
  BluetoothDevice? _device;
  BluetoothCharacteristic? _txChar;
  BluetoothCharacteristic? _rxChar;
  StreamSubscription? _rxSubscription;
  StreamSubscription? _txSubscription;
  StreamSubscription? _disconnectSubscription;
  int _batteryLevel = -1;

  // BLE protocol counters
  int _messageIndex = 0;
  int _requestId = 0;

  // Fragment reassembly
  final Map<int, _FragmentAccumulator> _fragmentBuffer = {};

  // ACK mutex
  bool _ackInFlight = false;

  // Stream controllers
  final _flashPageController = StreamController<FlashPage>.broadcast();
  final _connectionStateController =
      StreamController<LimitlessConnectionState>.broadcast();

  // ──────────────────── Scan & Connect ────────────────────

  /// Scan for the Limitless pendant and connect.
  ///
  /// Checks iOS system-known devices first (fast path when previously paired),
  /// then falls back to active BLE scan with a 15-second timeout.
  Future<void> scanAndConnect() async {
    _setState(LimitlessConnectionState.scanning);

    try {
      if (await FlutterBluePlus.adapterState.first !=
          BluetoothAdapterState.on) {
        _setState(LimitlessConnectionState.error);
        return;
      }

      // Fast path: iOS may already know the peripheral.
      final knownDevices = await FlutterBluePlus.systemDevices([
        _limitlessServiceUuid,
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

      // Active scan fallback.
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
                  _limitlessServiceUuid.toString().toLowerCase(),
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
      } else {
        _setState(LimitlessConnectionState.disconnected);
      }
    } catch (e) {
      debugPrint('Scan error: $e');
      _setState(LimitlessConnectionState.error);
    }
  }

  /// Disconnect from the pendant and stop auto-reconnect.
  Future<void> disconnect() async {
    autoReconnect = false;
    await _teardown();
    _setState(LimitlessConnectionState.disconnected);
  }

  // ──────────────────── Mode Commands ────────────────────

  /// Start batch mode (download flash pages from device storage).
  Future<void> startBatchMode() async {
    await _sendCommand(
      LimitlessProtocol.encodeEnableDataStream(
        batchMode: true,
        realTime: false,
      ),
      op: 'StartBatchMode',
    );
  }

  /// Start realtime mode (live audio stream only).
  Future<void> startRealtimeMode() async {
    await _sendCommand(
      LimitlessProtocol.encodeEnableDataStream(
        batchMode: false,
        realTime: true,
      ),
      op: 'StartRealtimeMode',
    );
  }

  /// Start concurrent mode (batch + realtime simultaneously).
  Future<void> startConcurrentMode() async {
    await _sendCommand(
      LimitlessProtocol.encodeEnableDataStream(
        batchMode: true,
        realTime: true,
      ),
      op: 'StartConcurrentMode',
    );
  }

  // ──────────────────── ACK ────────────────────

  /// Acknowledge processed pages up to [upToIndex].
  ///
  /// ACK is irreversible — the pendant deletes acknowledged pages.
  /// Serialized with [_ackInFlight] to prevent concurrent ACKs.
  Future<bool> acknowledgePages(int upToIndex) async {
    if (_ackInFlight || upToIndex <= 0) return false;

    _ackInFlight = true;
    try {
      await _sendCommand(
        LimitlessProtocol.encodeAcknowledgeProcessedData(upToIndex),
        op: 'AckPages($upToIndex)',
      );
      return true;
    } catch (e) {
      debugPrint('ACK failed: $e');
      return false;
    } finally {
      _ackInFlight = false;
    }
  }

  // ──────────────────── Storage Status ────────────────────

  /// Request device status (oldest/newest page info).
  /// Response arrives asynchronously via the notification stream.
  Future<void> getStorageStatus() async {
    await _sendCommand(
      LimitlessProtocol.encodeGetDeviceStatus(),
      op: 'GetDeviceStatus',
    );
  }

  // ──────────────────── Dispose ────────────────────

  /// Release all resources.
  Future<void> dispose() async {
    autoReconnect = false;
    await _teardown();
    await _flashPageController.close();
    await _connectionStateController.close();
  }

  // ──────────────────── Private: Connection ────────────────────

  Future<void> _connectToDevice(BluetoothDevice device) async {
    _setState(LimitlessConnectionState.connecting);

    try {
      try {
        await device.connect(timeout: const Duration(seconds: 15));
      } catch (e) {
        if (!e.toString().toLowerCase().contains('already connected')) {
          rethrow;
        }
      }
      _device = device;

      final services = await device.discoverServices();

      for (final service in services) {
        if (service.uuid == _limitlessServiceUuid) {
          for (final char in service.characteristics) {
            if (char.uuid == _limitlessTxCharUuid) _txChar = char;
            if (char.uuid == _limitlessRxCharUuid) _rxChar = char;
          }
        }
        if (service.uuid == _batteryServiceUuid) {
          for (final char in service.characteristics) {
            if (char.uuid == _batteryLevelCharUuid) {
              try {
                final data = await char.read();
                if (data.isNotEmpty) _batteryLevel = data[0];
              } catch (_) {}
            }
          }
        }
      }

      if (_txChar == null || _rxChar == null) {
        _setState(LimitlessConnectionState.error);
        return;
      }

      // Subscribe to notifications.
      if (_rxChar!.properties.notify || _rxChar!.properties.indicate) {
        await _rxChar!.setNotifyValue(true);
        _rxSubscription = _rxChar!.lastValueStream.listen(_handleNotification);
      }
      if (_txChar!.properties.notify || _txChar!.properties.indicate) {
        await _txChar!.setNotifyValue(true);
        _txSubscription = _txChar!.lastValueStream.listen(_handleNotification);
      }

      // Listen for disconnection for auto-reconnect.
      _disconnectSubscription = FlutterBluePlus.events.onConnectionStateChanged
          .listen((event) {
        if (event.device.remoteId == device.remoteId &&
            event.connectionState == BluetoothConnectionState.disconnected) {
          _onDisconnect();
        }
      });

      await Future.delayed(const Duration(seconds: 1));

      // Time sync + device status on connect.
      await _sendCommand(
        LimitlessProtocol.encodeTimeSync(
          DateTime.now().millisecondsSinceEpoch,
        ),
        op: 'TimeSync',
      );
      await Future.delayed(const Duration(seconds: 1));
      await _sendCommand(
        LimitlessProtocol.encodeGetDeviceStatus(),
        op: 'GetDeviceStatus',
      );

      _setState(LimitlessConnectionState.connected);
    } catch (e) {
      debugPrint('Connection error: $e');
      _setState(LimitlessConnectionState.error);
    }
  }

  void _onDisconnect() {
    _rxSubscription?.cancel();
    _rxSubscription = null;
    _txSubscription?.cancel();
    _txSubscription = null;
    _txChar = null;
    _rxChar = null;
    _fragmentBuffer.clear();

    if (autoReconnect) {
      debugPrint('Disconnected — auto-reconnecting in 3s');
      _setState(LimitlessConnectionState.disconnected);
      Future.delayed(const Duration(seconds: 3), () {
        if (autoReconnect) scanAndConnect();
      });
    } else {
      _setState(LimitlessConnectionState.disconnected);
    }
  }

  Future<void> _teardown() async {
    _disconnectSubscription?.cancel();
    _disconnectSubscription = null;
    _rxSubscription?.cancel();
    _rxSubscription = null;
    _txSubscription?.cancel();
    _txSubscription = null;
    _txChar = null;
    _rxChar = null;
    _fragmentBuffer.clear();

    try {
      await _device?.disconnect();
    } catch (_) {}
    _device = null;
  }

  // ──────────────────── Private: Notifications ────────────────────

  void _handleNotification(List<int> data) {
    if (data.isEmpty) return;

    final parsed = LimitlessProtocol.parseBleNotification(data);
    if (parsed == null) return;

    if (parsed.numFrags == 1) {
      _emitPages(parsed.payload);
      return;
    }

    // Multi-fragment reassembly.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final entry = _fragmentBuffer.putIfAbsent(
      parsed.messageIndex,
      () => _FragmentAccumulator(parsed.numFrags),
    );
    if (entry.numFrags != parsed.numFrags) {
      entry.numFrags = parsed.numFrags;
      entry.frags.clear();
    }
    entry.lastUpdatedMs = nowMs;
    entry.frags[parsed.seq] = parsed.payload;

    if (entry.frags.length == entry.numFrags) {
      final complete = <int>[];
      for (int i = 0; i < entry.numFrags; i++) {
        final frag = entry.frags[i];
        if (frag == null) return;
        complete.addAll(frag);
      }
      _fragmentBuffer.remove(parsed.messageIndex);
      _emitPages(complete);
    } else if (_fragmentBuffer.length > 2048) {
      _pruneFragmentBuffer(nowMs);
    }
  }

  void _emitPages(List<int> payload) {
    final pages = LimitlessProtocol.parseReassembledPayload(payload);
    for (final page in pages) {
      _flashPageController.add(page);
    }
  }

  void _pruneFragmentBuffer(int nowMs) {
    final staleBefore = nowMs - 10000;
    _fragmentBuffer.removeWhere(
      (_, entry) => entry.lastUpdatedMs < staleBefore,
    );
    if (_fragmentBuffer.length > 4096) {
      final overflowKeys =
          _fragmentBuffer.keys.take(_fragmentBuffer.length - 2048).toList();
      for (final key in overflowKeys) {
        _fragmentBuffer.remove(key);
      }
    }
  }

  // ──────────────────── Private: Command Sending ────────────────────

  Future<void> _sendCommand(List<int> commandPayload,
      {required String op}) async {
    if (_txChar == null) {
      throw StateError('TX characteristic not available ($op)');
    }

    final reqData =
        LimitlessProtocol.encodeRequestData(requestId: _requestId);
    _requestId = reqData.nextRequestId;

    final fullPayload = [...commandPayload, ...reqData.bytes];

    final wrapped = LimitlessProtocol.encodeBleWrapper(
      fullPayload,
      messageIndex: _messageIndex,
    );
    _messageIndex = wrapped.nextMessageIndex;

    try {
      await _txChar!.write(wrapped.bytes);
    } catch (e) {
      debugPrint('$op write error: $e');
      rethrow;
    }
  }

  void _setState(LimitlessConnectionState newState) {
    if (_state == newState) return;
    _state = newState;
    _connectionStateController.add(newState);
  }
}
