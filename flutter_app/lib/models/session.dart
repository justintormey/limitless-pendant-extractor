/// A recording session row from the sessions table.
class SessionRow {
  const SessionRow({
    this.id,
    required this.startedAt,
    this.endedAt,
    required this.source,
    this.pageCount,
    this.ackedPageIndex,
  });

  factory SessionRow.fromRow(Map<String, Object?> row) {
    return SessionRow(
      id: row['id'] as int?,
      startedAt: row['started_at'] as int,
      endedAt: row['ended_at'] as int?,
      source: row['source'] as String,
      pageCount: row['page_count'] as int?,
      ackedPageIndex: row['acked_page_index'] as int?,
    );
  }

  final int? id;

  /// Unix epoch milliseconds when session started.
  final int startedAt;

  /// Unix epoch milliseconds when session ended, or null if still active.
  final int? endedAt;

  /// Source type: 'realtime' or 'batch'.
  final String source;

  /// Number of flash pages received in this session.
  final int? pageCount;

  /// Highest page index acknowledged to the pendant for this session.
  final int? ackedPageIndex;

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'started_at': startedAt,
        'ended_at': endedAt,
        'source': source,
        'page_count': pageCount,
        'acked_page_index': ackedPageIndex,
      };
}
