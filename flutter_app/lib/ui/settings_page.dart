import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../services/transcript_store.dart';
import '../services/transcription_service.dart';

/// App settings: Whisper model selector, storage info, export, and reset.
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.store,
    required this.transcription,
  });

  final TranscriptStore store;
  final TranscriptionService transcription;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  int _dbSizeBytes = 0;
  int _transcriptCount = 0;
  bool _downloading = false;

  @override
  void initState() {
    super.initState();
    _refreshStats();
  }

  Future<void> _refreshStats() async {
    final size = await widget.store.getDatabaseSize();
    final count = await widget.store.countTranscripts();
    if (mounted) {
      setState(() {
        _dbSizeBytes = size;
        _transcriptCount = count;
      });
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  // ──────────────────── Model Selection ────────────────────

  Future<void> _selectModel(WhisperModelTier tier) async {
    if (tier == widget.transcription.tier && widget.transcription.isReady) {
      return;
    }
    setState(() => _downloading = true);
    try {
      await widget.transcription.setModelTier(tier);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Model download failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  // ──────────────────── Export ────────────────────

  Future<void> _exportTranscripts() async {
    final rows = await widget.store.exportAll();
    if (rows.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No transcripts to export')),
        );
      }
      return;
    }

    final jsonStr = const JsonEncoder.withIndent('  ').convert(rows);
    final tempDir = await getTemporaryDirectory();
    final file = File(
      '${tempDir.path}/limitless_transcripts_${DateTime.now().millisecondsSinceEpoch}.json',
    );
    await file.writeAsString(jsonStr);

    await Share.shareXFiles([XFile(file.path)]);
  }

  // ──────────────────── Reset ────────────────────

  Future<void> _confirmReset() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A1A),
        title: const Text('Clear All Data?'),
        content: Text(
          'This will permanently delete $_transcriptCount transcripts and all session data. This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete All'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await widget.store.deleteAll();
      await _refreshStats();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('All data cleared')),
        );
      }
    }
  }

  // ──────────────────── Build ────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        centerTitle: true,
        backgroundColor: Colors.transparent,
        elevation: 0,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          children: [
            _buildSectionHeader('WHISPER MODEL'),
            _buildModelSelector(),
            const SizedBox(height: 24),
            _buildSectionHeader('STORAGE'),
            _buildStorageInfo(),
            const SizedBox(height: 24),
            _buildSectionHeader('DATA'),
            _buildExportTile(),
            _buildResetTile(),
            const SizedBox(height: 24),
            _buildSectionHeader('ABOUT'),
            _buildAboutTile(),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionHeader(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, top: 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: Colors.white.withValues(alpha: 0.4),
          letterSpacing: 1.0,
        ),
      ),
    );
  }

  Widget _buildModelSelector() {
    return Card(
      color: const Color(0xFF1A1A1A),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Column(
        children: [
          for (final tier in WhisperModelTier.values) ...[
            _buildModelTile(tier),
            if (tier != WhisperModelTier.values.last)
              Divider(
                height: 1,
                color: Colors.white.withValues(alpha: 0.06),
                indent: 16,
                endIndent: 16,
              ),
          ],
          // Download progress bar
          if (_downloading)
            StreamBuilder<double>(
              stream: widget.transcription.downloadProgress,
              initialData: 0.0,
              builder: (context, snapshot) {
                final progress = snapshot.data ?? 0.0;
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Column(
                    children: [
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(4),
                        child: LinearProgressIndicator(
                          value: progress,
                          backgroundColor: Colors.white12,
                          valueColor:
                              const AlwaysStoppedAnimation<Color>(Colors.blue),
                          minHeight: 4,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Downloading... ${(progress * 100).toStringAsFixed(0)}%',
                        style: TextStyle(
                          fontSize: 11,
                          color: Colors.white.withValues(alpha: 0.4),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _buildModelTile(WhisperModelTier tier) {
    final isSelected = widget.transcription.tier == tier;
    final isReady = isSelected && widget.transcription.isReady;

    return ListTile(
      title: Text(
        tier.label,
        style: TextStyle(
          color: isSelected ? Colors.blue : Colors.white,
          fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
      subtitle: Text(
        '~${tier.sizeMb} MB',
        style: TextStyle(
          fontSize: 12,
          color: Colors.white.withValues(alpha: 0.3),
        ),
      ),
      trailing: isSelected
          ? Icon(
              isReady ? Icons.check_circle : Icons.downloading,
              color: isReady ? Colors.greenAccent : Colors.blue,
              size: 20,
            )
          : null,
      onTap: _downloading ? null : () => _selectModel(tier),
    );
  }

  Widget _buildStorageInfo() {
    return Card(
      color: const Color(0xFF1A1A1A),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Database Size',
                    style: TextStyle(fontSize: 14, color: Colors.white),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _formatBytes(_dbSizeBytes),
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.white.withValues(alpha: 0.4),
                    ),
                  ),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                const Text(
                  'Transcripts',
                  style: TextStyle(fontSize: 14, color: Colors.white),
                ),
                const SizedBox(height: 4),
                Text(
                  '$_transcriptCount',
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.white.withValues(alpha: 0.4),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExportTile() {
    return Card(
      color: const Color(0xFF1A1A1A),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        leading: const Icon(Icons.share, color: Colors.blue, size: 20),
        title: const Text('Export Transcripts'),
        subtitle: Text(
          'Share as JSON',
          style: TextStyle(
            fontSize: 12,
            color: Colors.white.withValues(alpha: 0.3),
          ),
        ),
        onTap: _exportTranscripts,
      ),
    );
  }

  Widget _buildResetTile() {
    return Card(
      color: const Color(0xFF1A1A1A),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: ListTile(
        leading: Icon(Icons.delete_forever, color: Colors.red.shade400, size: 20),
        title: Text(
          'Clear All Data',
          style: TextStyle(color: Colors.red.shade400),
        ),
        subtitle: Text(
          'Delete all transcripts and sessions',
          style: TextStyle(
            fontSize: 12,
            color: Colors.white.withValues(alpha: 0.3),
          ),
        ),
        onTap: _transcriptCount > 0 ? _confirmReset : null,
      ),
    );
  }

  Widget _buildAboutTile() {
    return Card(
      color: const Color(0xFF1A1A1A),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Limitless Companion',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              'Version 1.0.0',
              style: TextStyle(
                fontSize: 12,
                color: Colors.white.withValues(alpha: 0.4),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'On-device audio extraction and transcription for the Limitless AI pendant.',
              style: TextStyle(
                fontSize: 12,
                color: Colors.white.withValues(alpha: 0.3),
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
