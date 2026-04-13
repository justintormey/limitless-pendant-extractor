import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:limitless_batch_downloader/models/session.dart';
import 'package:limitless_batch_downloader/models/transcript.dart';
import 'package:limitless_batch_downloader/services/transcript_store.dart';

void main() {
  // Use FFI-based SQLite for desktop tests (no Flutter engine needed).
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late TranscriptStore store;

  setUp(() async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    store = await TranscriptStore.fromDatabase(db);
  });

  tearDown(() async {
    await store.close();
  });

  group('Sessions', () {
    test('openOrCreateSession returns session ID', () async {
      final id = await store.openOrCreateSession(
        1700000000000,
        'batch',
      );
      expect(id, greaterThan(0));
    });

    test('getSession returns created session', () async {
      final id = await store.openOrCreateSession(
        1700000000000,
        'realtime',
      );
      final session = await store.getSession(id);
      expect(session, isNotNull);
      expect(session!.startedAt, 1700000000000);
      expect(session.source, 'realtime');
      expect(session.endedAt, isNull);
    });

    test('closeSession sets ended_at and acked_page_index', () async {
      final id = await store.openOrCreateSession(
        1700000000000,
        'batch',
      );
      await store.closeSession(id, ackedPageIndex: 500, pageCount: 100);

      final session = await store.getSession(id);
      expect(session!.endedAt, isNotNull);
      expect(session.ackedPageIndex, 500);
      expect(session.pageCount, 100);
    });

    test('getSession returns null for nonexistent ID', () async {
      final session = await store.getSession(9999);
      expect(session, isNull);
    });
  });

  group('Transcripts', () {
    test('saveTranscript returns transcript ID', () async {
      final id = await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Hello world',
      );
      expect(id, greaterThan(0));
    });

    test('getTranscripts returns saved transcripts', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'First transcript',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000015000,
        durationMs: 15000,
        text: 'Second transcript',
      );

      final transcripts = await store.getTranscripts();
      expect(transcripts, hasLength(2));
      // Ordered newest first
      expect(transcripts[0].text, 'Second transcript');
      expect(transcripts[1].text, 'First transcript');
    });

    test('getTranscripts filters by date range', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Early',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000100000,
        durationMs: 15000,
        text: 'Middle',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000200000,
        durationMs: 15000,
        text: 'Late',
      );

      final filtered = await store.getTranscripts(
        fromMs: 1700000050000,
        toMs: 1700000150000,
      );
      expect(filtered, hasLength(1));
      expect(filtered[0].text, 'Middle');
    });

    test('saveTranscript links to session', () async {
      final sessionId = await store.openOrCreateSession(
        1700000000000,
        'batch',
      );
      final transcriptId = await store.saveTranscript(
        sessionId: sessionId,
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Session transcript',
      );

      final transcripts = await store.getTranscripts();
      expect(transcripts, hasLength(1));
      expect(transcripts[0].sessionId, sessionId);
      expect(transcripts[0].id, transcriptId);
    });

    test('saveTranscript stores confidence', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Confident text',
        confidence: 0.95,
      );

      final transcripts = await store.getTranscripts();
      expect(transcripts[0].confidence, closeTo(0.95, 0.001));
    });
  });

  group('FTS5 Search', () {
    test('search returns matching transcripts', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'The quick brown fox jumps over the lazy dog',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000015000,
        durationMs: 15000,
        text: 'Flutter is a UI framework for building apps',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000030000,
        durationMs: 15000,
        text: 'The pendant records audio continuously',
      );

      final results = await store.search('fox');
      expect(results, hasLength(1));
      expect(results[0].text, contains('fox'));
    });

    test('search returns multiple matches', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Meeting with the audio team',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000015000,
        durationMs: 15000,
        text: 'Audio quality is excellent today',
      );
      await store.saveTranscript(
        recordedAtMs: 1700000030000,
        durationMs: 15000,
        text: 'No relevant content here',
      );

      final results = await store.search('audio');
      expect(results, hasLength(2));
    });

    test('search returns empty for no matches', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Hello world',
      );

      final results = await store.search('nonexistent');
      expect(results, isEmpty);
    });

    test('search returns empty for blank query', () async {
      await store.saveTranscript(
        recordedAtMs: 1700000000000,
        durationMs: 15000,
        text: 'Some text',
      );

      final results = await store.search('  ');
      expect(results, isEmpty);
    });
  });

  group('Model classes', () {
    test('SessionRow round-trips through toMap/fromRow', () {
      const session = SessionRow(
        startedAt: 1700000000000,
        source: 'batch',
        pageCount: 50,
        ackedPageIndex: 42,
      );
      final map = session.toMap();
      final restored = SessionRow.fromRow({...map, 'id': 1, 'ended_at': null});
      expect(restored.startedAt, session.startedAt);
      expect(restored.source, session.source);
      expect(restored.pageCount, session.pageCount);
      expect(restored.ackedPageIndex, session.ackedPageIndex);
    });

    test('TranscriptRow round-trips through toMap/fromRow', () {
      const transcript = TranscriptRow(
        sessionId: 1,
        recordedAt: 1700000000000,
        durationMs: 15000,
        text: 'Test transcript',
        confidence: 0.87,
      );
      final map = transcript.toMap();
      final restored = TranscriptRow.fromRow({...map, 'id': 5});
      expect(restored.recordedAt, transcript.recordedAt);
      expect(restored.durationMs, transcript.durationMs);
      expect(restored.text, transcript.text);
      expect(restored.confidence, transcript.confidence);
      expect(restored.id, 5);
    });
  });
}
