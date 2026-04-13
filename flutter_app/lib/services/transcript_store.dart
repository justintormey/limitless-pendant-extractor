import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../models/session.dart';
import '../models/transcript.dart';

/// Thin typed wrapper around sqflite for session/transcript persistence.
///
/// Accepts a [Database] instance so callers can provide either a real
/// on-disk database (production) or an in-memory database (tests).
class TranscriptStore {
  TranscriptStore(this._db);

  final Database _db;

  /// Open or create the database at [path] with the schema applied.
  /// For production use with path_provider's documents directory.
  static Future<TranscriptStore> open(String path) async {
    final db = await openDatabase(
      path,
      version: 1,
      onCreate: _onCreate,
    );
    return TranscriptStore(db);
  }

  /// Create from an already-opened [Database] (e.g. in-memory for tests).
  static Future<TranscriptStore> fromDatabase(Database db) async {
    await _onCreate(db, 1);
    return TranscriptStore(db);
  }

  static Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sessions (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        started_at INTEGER NOT NULL,
        ended_at INTEGER,
        source TEXT NOT NULL,
        page_count INTEGER,
        acked_page_index INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS transcripts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id INTEGER REFERENCES sessions(id),
        recorded_at INTEGER NOT NULL,
        duration_ms INTEGER NOT NULL,
        text TEXT NOT NULL,
        confidence REAL
      )
    ''');
    // FTS5 content-sync table for full-text search
    await db.execute('''
      CREATE VIRTUAL TABLE IF NOT EXISTS transcripts_fts
      USING fts5(text, content=transcripts, content_rowid=id)
    ''');
    // Triggers to keep FTS index in sync
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS transcripts_ai AFTER INSERT ON transcripts BEGIN
        INSERT INTO transcripts_fts(rowid, text) VALUES (new.id, new.text);
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS transcripts_ad AFTER DELETE ON transcripts BEGIN
        INSERT INTO transcripts_fts(transcripts_fts, rowid, text) VALUES('delete', old.id, old.text);
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS transcripts_au AFTER UPDATE ON transcripts BEGIN
        INSERT INTO transcripts_fts(transcripts_fts, rowid, text) VALUES('delete', old.id, old.text);
        INSERT INTO transcripts_fts(rowid, text) VALUES (new.id, new.text);
      END
    ''');
  }

  // ──────────────────── Sessions ────────────────────

  /// Create or find an active session. Returns the session ID.
  Future<int> openOrCreateSession(int startedAtMs, String source) async {
    return await _db.insert('sessions', {
      'started_at': startedAtMs,
      'source': source,
    });
  }

  /// Close a session by setting its end time and optionally the ack index.
  Future<void> closeSession(
    int sessionId, {
    int? ackedPageIndex,
    int? pageCount,
  }) async {
    final values = <String, Object?>{
      'ended_at': DateTime.now().millisecondsSinceEpoch,
    };
    if (ackedPageIndex != null) values['acked_page_index'] = ackedPageIndex;
    if (pageCount != null) values['page_count'] = pageCount;

    await _db.update(
      'sessions',
      values,
      where: 'id = ?',
      whereArgs: [sessionId],
    );
  }

  /// Update the acknowledged page index for a session.
  /// Used by ModeController to checkpoint ACK progress during batch sync.
  Future<void> updateAckedPageIndex(int sessionId, int ackedPageIndex) async {
    await _db.update(
      'sessions',
      {'acked_page_index': ackedPageIndex},
      where: 'id = ?',
      whereArgs: [sessionId],
    );
  }

  /// Get the last acked page index for the most recent session of [source].
  /// Returns null if no prior session exists.
  Future<int?> getLastAckedPageIndex(String source) async {
    final rows = await _db.query(
      'sessions',
      columns: ['acked_page_index'],
      where: 'source = ? AND acked_page_index IS NOT NULL',
      whereArgs: [source],
      orderBy: 'started_at DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['acked_page_index'] as int?;
  }

  /// Get a session by ID.
  Future<SessionRow?> getSession(int sessionId) async {
    final rows = await _db.query(
      'sessions',
      where: 'id = ?',
      whereArgs: [sessionId],
    );
    return rows.isEmpty ? null : SessionRow.fromRow(rows.first);
  }

  // ──────────────────── Transcripts ────────────────────

  /// Save a transcript, returning its ID.
  Future<int> saveTranscript({
    int? sessionId,
    required int recordedAtMs,
    required int durationMs,
    required String text,
    double? confidence,
  }) async {
    return await _db.insert('transcripts', {
      'session_id': sessionId,
      'recorded_at': recordedAtMs,
      'duration_ms': durationMs,
      'text': text,
      'confidence': confidence,
    });
  }

  /// Query transcripts with optional date range filter.
  /// [fromMs] and [toMs] are epoch milliseconds (inclusive).
  Future<List<TranscriptRow>> getTranscripts({
    int? fromMs,
    int? toMs,
  }) async {
    final where = <String>[];
    final args = <Object>[];

    if (fromMs != null) {
      where.add('recorded_at >= ?');
      args.add(fromMs);
    }
    if (toMs != null) {
      where.add('recorded_at <= ?');
      args.add(toMs);
    }

    final rows = await _db.query(
      'transcripts',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'recorded_at DESC',
    );

    return rows.map(TranscriptRow.fromRow).toList();
  }

  /// Full-text search across transcript text using FTS5.
  Future<List<TranscriptRow>> search(String query) async {
    if (query.trim().isEmpty) return [];

    final rows = await _db.rawQuery('''
      SELECT t.* FROM transcripts t
      JOIN transcripts_fts fts ON t.id = fts.rowid
      WHERE transcripts_fts MATCH ?
      ORDER BY t.recorded_at DESC
    ''', [query]);

    return rows.map(TranscriptRow.fromRow).toList();
  }

  /// Returns the total number of transcripts.
  Future<int> countTranscripts() async {
    final result =
        await _db.rawQuery('SELECT COUNT(*) as cnt FROM transcripts');
    return Sqflite.firstIntValue(result) ?? 0;
  }

  /// Returns the database file size in bytes, or 0 if unavailable.
  Future<int> getDatabaseSize() async {
    final path = _db.path;
    final file = File(path);
    if (await file.exists()) {
      return await file.length();
    }
    return 0;
  }

  /// Delete all transcripts and sessions. Resets FTS index.
  Future<void> deleteAll() async {
    await _db.delete('transcripts');
    await _db.delete('sessions');
    // Rebuild FTS index after bulk delete
    await _db.execute(
        "INSERT INTO transcripts_fts(transcripts_fts) VALUES('rebuild')");
  }

  /// Export all transcripts as a list of maps (for JSON serialization).
  Future<List<Map<String, Object?>>> exportAll() async {
    return await _db.query('transcripts', orderBy: 'recorded_at ASC');
  }

  /// Close the database.
  Future<void> close() async {
    await _db.close();
  }
}
