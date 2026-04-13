import 'dart:async';

import 'package:flutter/material.dart';

import '../services/limitless_connection.dart';
import '../services/transcription_service.dart';

// ──────────────────── Pendant Mode ────────────────────

/// High-level pendant operating mode.
///
/// Owned here temporarily — will move to mode_controller.dart (HAL-323).
enum PendantMode {
  disconnected,
  initializing,
  batchSync,
  switchingToRealtime,
  realtime,
}

// ──────────────────── Home Page ────────────────────

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.connection,
    required this.transcription,
  });

  final LimitlessConnection connection;
  final TranscriptionService transcription;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  PendantMode _mode = PendantMode.disconnected;
  final List<String> _transcriptSegments = [];
  StreamSubscription? _connectionSub;

  @override
  void initState() {
    super.initState();
    _syncMode(widget.connection.state);
    _connectionSub = widget.connection.connectionStateStream.listen((state) {
      setState(() => _syncMode(state));
    });
  }

  void _syncMode(LimitlessConnectionState bleState) {
    switch (bleState) {
      case LimitlessConnectionState.disconnected:
      case LimitlessConnectionState.error:
        _mode = PendantMode.disconnected;
      case LimitlessConnectionState.scanning:
      case LimitlessConnectionState.connecting:
        _mode = PendantMode.initializing;
      case LimitlessConnectionState.connected:
        // Will be refined by ModeController (HAL-323)
        _mode = PendantMode.realtime;
    }
  }

  @override
  void dispose() {
    _connectionSub?.cancel();
    super.dispose();
  }

  // ──────────────────── Actions ────────────────────

  Future<void> _onConnectPressed() async {
    if (widget.connection.state == LimitlessConnectionState.disconnected ||
        widget.connection.state == LimitlessConnectionState.error) {
      await widget.connection.scanAndConnect();
    } else {
      await widget.connection.disconnect();
    }
  }

  // ──────────────────── Build ────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Limitless'),
        centerTitle: true,
        backgroundColor: Colors.transparent,
        elevation: 0,
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildConnectionCard(),
              const SizedBox(height: 16),
              _buildModelStatusBar(),
              const SizedBox(height: 16),
              const Text(
                'Live Transcript',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 8),
              Expanded(child: _buildTranscriptList()),
            ],
          ),
        ),
      ),
    );
  }

  // ──────────────────── Connection Card ────────────────────

  Widget _buildConnectionCard() {
    return StreamBuilder<LimitlessConnectionState>(
      stream: widget.connection.connectionStateStream,
      initialData: widget.connection.state,
      builder: (context, snapshot) {
        final bleState = snapshot.data ?? LimitlessConnectionState.disconnected;
        final isConnected =
            bleState == LimitlessConnectionState.connected;
        final isConnecting =
            bleState == LimitlessConnectionState.scanning ||
            bleState == LimitlessConnectionState.connecting;

        return Card(
          color: const Color(0xFF1A1A1A),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Row(
              children: [
                // Connection dot
                Container(
                  width: 12,
                  height: 12,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: isConnected
                        ? Colors.greenAccent
                        : isConnecting
                            ? Colors.amber
                            : Colors.red.shade400,
                    boxShadow: [
                      BoxShadow(
                        color: (isConnected
                                ? Colors.greenAccent
                                : isConnecting
                                    ? Colors.amber
                                    : Colors.red.shade400)
                            .withValues(alpha: 0.5),
                        blurRadius: 8,
                        spreadRadius: 2,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 14),
                // Device info
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        isConnected
                            ? 'Pendant Connected'
                            : isConnecting
                                ? 'Connecting...'
                                : 'Disconnected',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          _buildModeBadge(),
                          if (isConnected &&
                              widget.connection.batteryLevel >= 0) ...[
                            const SizedBox(width: 12),
                            _buildBatteryIndicator(
                              widget.connection.batteryLevel,
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                // Connect/disconnect button
                IconButton(
                  onPressed: isConnecting ? null : _onConnectPressed,
                  icon: Icon(
                    isConnected
                        ? Icons.bluetooth_connected
                        : Icons.bluetooth_searching,
                    color: isConnected ? Colors.greenAccent : Colors.white54,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildModeBadge() {
    final (label, color) = switch (_mode) {
      PendantMode.disconnected => ('OFFLINE', Colors.grey),
      PendantMode.initializing => ('CONNECTING', Colors.amber),
      PendantMode.batchSync => ('SYNCING', Colors.blue),
      PendantMode.switchingToRealtime => ('SWITCHING', Colors.blue),
      PendantMode.realtime => ('LIVE', Colors.greenAccent),
    };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: color,
          letterSpacing: 1.0,
        ),
      ),
    );
  }

  Widget _buildBatteryIndicator(int level) {
    final color = level > 20 ? Colors.greenAccent : Colors.red.shade400;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          level > 80
              ? Icons.battery_full
              : level > 50
                  ? Icons.battery_5_bar
                  : level > 20
                      ? Icons.battery_3_bar
                      : Icons.battery_1_bar,
          size: 16,
          color: color,
        ),
        const SizedBox(width: 2),
        Text(
          '$level%',
          style: TextStyle(fontSize: 12, color: color),
        ),
      ],
    );
  }

  // ──────────────────── Model Download Status ────────────────────

  Widget _buildModelStatusBar() {
    if (widget.transcription.isReady) return const SizedBox.shrink();

    return StreamBuilder<double>(
      stream: widget.transcription.downloadProgress,
      initialData: 0.0,
      builder: (context, snapshot) {
        final progress = snapshot.data ?? 0.0;
        if (progress >= 1.0) return const SizedBox.shrink();

        return Card(
          color: const Color(0xFF1A1A1A),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.download, size: 16, color: Colors.blue),
                    const SizedBox(width: 8),
                    Text(
                      'Downloading ${widget.transcription.tier.label} model...',
                      style: const TextStyle(fontSize: 13, color: Colors.white70),
                    ),
                    const Spacer(),
                    Text(
                      '${(progress * 100).toStringAsFixed(0)}%',
                      style: const TextStyle(fontSize: 13, color: Colors.blue),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: progress,
                    backgroundColor: Colors.white12,
                    valueColor:
                        const AlwaysStoppedAnimation<Color>(Colors.blue),
                    minHeight: 6,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  // ──────────────────── Transcript List ────────────────────

  Widget _buildTranscriptList() {
    if (_transcriptSegments.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.mic_none, size: 48, color: Colors.white.withValues(alpha: 0.15)),
            const SizedBox(height: 12),
            Text(
              _mode == PendantMode.disconnected
                  ? 'Connect your pendant to start'
                  : 'Waiting for audio...',
              style: TextStyle(
                fontSize: 14,
                color: Colors.white.withValues(alpha: 0.3),
              ),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      reverse: true,
      itemCount: _transcriptSegments.length,
      itemBuilder: (context, index) {
        // Show newest first (reverse order)
        final segment = _transcriptSegments[
            _transcriptSegments.length - 1 - index];
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Card(
            color: const Color(0xFF1A1A1A),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Text(
                segment,
                style: const TextStyle(
                  fontSize: 14,
                  color: Colors.white,
                  height: 1.5,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Add a new transcript segment (called by ModeController when wired).
  void addTranscriptSegment(String text) {
    if (text.trim().isEmpty) return;
    setState(() {
      _transcriptSegments.add(text);
      // Keep last ~5 segments visible
      if (_transcriptSegments.length > 20) {
        _transcriptSegments.removeRange(
          0,
          _transcriptSegments.length - 20,
        );
      }
    });
  }
}
