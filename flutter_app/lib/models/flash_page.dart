/// Data class representing a decoded flash page from the Limitless pendant.
///
/// Each flash page contains a timestamp and zero or more Opus audio frames.
/// Session boundary flags indicate recording start/stop events.
class FlashPage {
  const FlashPage({
    required this.pageIndex,
    this.timestampMs,
    this.opusFrames = const [],
    this.didStopSession = false,
    this.didStopRecording = false,
  });

  /// Flash storage page index (used for ACK tracking).
  final int pageIndex;

  /// Unix epoch milliseconds when this page was recorded.
  /// Null if the page contains no decodable timestamp.
  final int? timestampMs;

  /// Validated Opus audio frames extracted from this page.
  final List<List<int>> opusFrames;

  /// True if this page signals the end of a recording session.
  final bool didStopSession;

  /// True if this page signals the device stopped recording entirely.
  final bool didStopRecording;

  /// Convenience: recording date as DateTime (local time), or null.
  DateTime? get recordingDate =>
      timestampMs != null ? DateTime.fromMillisecondsSinceEpoch(timestampMs!) : null;

  @override
  String toString() =>
      'FlashPage(page=$pageIndex, ts=$timestampMs, frames=${opusFrames.length}, '
      'stopSession=$didStopSession, stopRecording=$didStopRecording)';
}
