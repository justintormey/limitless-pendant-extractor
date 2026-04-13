/// A transcript row from the transcripts table.
class TranscriptRow {
  const TranscriptRow({
    this.id,
    this.sessionId,
    required this.recordedAt,
    required this.durationMs,
    required this.text,
    this.confidence,
  });

  factory TranscriptRow.fromRow(Map<String, Object?> row) {
    return TranscriptRow(
      id: row['id'] as int?,
      sessionId: row['session_id'] as int?,
      recordedAt: row['recorded_at'] as int,
      durationMs: row['duration_ms'] as int,
      text: row['text'] as String,
      confidence: row['confidence'] as double?,
    );
  }

  final int? id;

  /// FK to sessions table.
  final int? sessionId;

  /// Unix epoch milliseconds when this transcript was recorded.
  final int recordedAt;

  /// Duration of the audio segment in milliseconds.
  final int durationMs;

  /// Transcribed text.
  final String text;

  /// Transcription confidence score (0.0–1.0), or null.
  final double? confidence;

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'session_id': sessionId,
        'recorded_at': recordedAt,
        'duration_ms': durationMs,
        'text': text,
        'confidence': confidence,
      };
}
