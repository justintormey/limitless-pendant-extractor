import 'package:flutter_test/flutter_test.dart';
import 'package:limitless_batch_downloader/services/limitless_protocol.dart';
import 'package:limitless_batch_downloader/models/flash_page.dart';

void main() {
  group('Varint codec', () {
    test('round-trips small values', () {
      for (final value in [0, 1, 42, 127]) {
        final encoded = LimitlessProtocol.encodeVarint(value);
        final decoded = LimitlessProtocol.decodeVarint(encoded, 0);
        expect(decoded.value, value);
        expect(decoded.position, encoded.length);
      }
    });

    test('round-trips multi-byte values', () {
      for (final value in [128, 300, 16384, 1000000, 1918387]) {
        final encoded = LimitlessProtocol.encodeVarint(value);
        expect(encoded.length, greaterThan(1));
        final decoded = LimitlessProtocol.decodeVarint(encoded, 0);
        expect(decoded.value, value);
        expect(decoded.position, encoded.length);
      }
    });

    test('decodes at offset', () {
      final prefix = [0xAA, 0xBB]; // junk bytes
      final encoded = LimitlessProtocol.encodeVarint(300);
      final data = [...prefix, ...encoded, 0xCC];
      final decoded = LimitlessProtocol.decodeVarint(data, 2);
      expect(decoded.value, 300);
      expect(decoded.position, 2 + encoded.length);
    });

    test('encodes zero correctly', () {
      final encoded = LimitlessProtocol.encodeVarint(0);
      expect(encoded, [0]);
    });
  });

  group('Field encoders', () {
    test('encodeInt32Field produces valid protobuf', () {
      // Field 1, value 42: tag = 0x08 (1 << 3 | 0), varint(42) = 0x2a
      final bytes = LimitlessProtocol.encodeInt32Field(1, 42);
      expect(bytes, [0x08, 42]);
    });

    test('encodeInt64Field produces valid protobuf', () {
      final bytes = LimitlessProtocol.encodeInt64Field(1, 300);
      // tag = 0x08, varint(300) = [0xac, 0x02]
      expect(bytes[0], 0x08);
      final decoded = LimitlessProtocol.decodeVarint(bytes, 1);
      expect(decoded.value, 300);
    });

    test('encodeBytesField produces length-delimited field', () {
      final payload = [0x01, 0x02, 0x03];
      final bytes = LimitlessProtocol.encodeBytesField(4, payload);
      // tag = (4 << 3) | 2 = 0x22, length = 3, then payload
      expect(bytes[0], 0x22);
      expect(bytes[1], 3);
      expect(bytes.sublist(2), payload);
    });

    test('encodeMessage wraps as length-delimited field', () {
      final inner = [0x08, 0x01]; // field 1, varint 1
      final bytes = LimitlessProtocol.encodeMessage(6, inner);
      // tag = (6 << 3) | 2 = 0x32, length = 2
      expect(bytes[0], 0x32);
      expect(bytes[1], 2);
      expect(bytes.sublist(2), inner);
    });
  });

  group('BLE wrapper', () {
    test('wraps payload with message index', () {
      final payload = [0x01, 0x02];
      final result = LimitlessProtocol.encodeBleWrapper(
        payload,
        messageIndex: 5,
      );

      expect(result.nextMessageIndex, 6);

      // Parse the wrapper back
      final parsed = LimitlessProtocol.parseBleNotification(result.bytes);
      expect(parsed, isNotNull);
      expect(parsed!.messageIndex, 5);
      expect(parsed.seq, 0);
      expect(parsed.numFrags, 1);
      expect(parsed.payload, payload);
    });

    test('increments message index', () {
      final r1 = LimitlessProtocol.encodeBleWrapper(
        [0x01],
        messageIndex: 0,
      );
      final r2 = LimitlessProtocol.encodeBleWrapper(
        [0x02],
        messageIndex: r1.nextMessageIndex,
      );
      expect(r1.nextMessageIndex, 1);
      expect(r2.nextMessageIndex, 2);
    });
  });

  group('Request data', () {
    test('encodes request with incrementing ID', () {
      final r1 = LimitlessProtocol.encodeRequestData(requestId: 0);
      expect(r1.nextRequestId, 1);
      expect(r1.bytes, isNotEmpty);

      final r2 = LimitlessProtocol.encodeRequestData(requestId: r1.nextRequestId);
      expect(r2.nextRequestId, 2);
    });

    test('request data starts with field 30 tag', () {
      final result = LimitlessProtocol.encodeRequestData(requestId: 0);
      // field 30, wire type 2 → tag = (30 << 3) | 2 = 0xF2, 0x01
      expect(result.bytes[0], 0xF2);
      expect(result.bytes[1], 0x01);
    });
  });

  group('Command encoders', () {
    test('encodeTimeSync wraps timestamp in field 6', () {
      final ts = 1700000000000; // example epoch ms
      final bytes = LimitlessProtocol.encodeTimeSync(ts);
      // Outer: field 6, wire type 2 → tag = 0x32
      expect(bytes[0], 0x32);
      // Inner should decode back to the timestamp
      final innerLen = bytes[1];
      final inner = bytes.sublist(2, 2 + innerLen);
      // inner field 1 varint = ts
      expect(inner[0], 0x08);
      final decoded = LimitlessProtocol.decodeVarint(inner, 1);
      expect(decoded.value, ts);
    });

    test('encodeEnableDataStream batch+realtime', () {
      final bytes = LimitlessProtocol.encodeEnableDataStream(
        batchMode: true,
        realTime: false,
      );
      // Outer: field 8, wire type 2 → tag = 0x42
      expect(bytes[0], 0x42);
    });

    test('encodeGetDeviceStatus is field 21 with empty body', () {
      final bytes = LimitlessProtocol.encodeGetDeviceStatus();
      // field 21, wire type 2 → tag bytes (21 << 3 | 2 = 170 → varint [0xAA, 0x01])
      expect(bytes[0], 0xAA);
      expect(bytes[1], 0x01);
      // length = 0
      expect(bytes[2], 0x00);
    });

    test('encodeAcknowledgeProcessedData encodes page index', () {
      final bytes = LimitlessProtocol.encodeAcknowledgeProcessedData(500);
      // Outer: field 7, wire type 2 → tag = 0x3A
      expect(bytes[0], 0x3A);
    });
  });

  group('parseBleNotification', () {
    test('returns null for empty data', () {
      expect(LimitlessProtocol.parseBleNotification([]), isNull);
    });

    test('returns null for non-0x08 start', () {
      expect(LimitlessProtocol.parseBleNotification([0x10, 0x01]), isNull);
    });

    test('parses single-fragment notification', () {
      // Build: messageIndex=3, seq=0, numFrags=1, payload=[0xAA, 0xBB]
      final wrapper = LimitlessProtocol.encodeBleWrapper(
        [0xAA, 0xBB],
        messageIndex: 3,
      );
      final parsed = LimitlessProtocol.parseBleNotification(wrapper.bytes);
      expect(parsed, isNotNull);
      expect(parsed!.messageIndex, 3);
      expect(parsed.seq, 0);
      expect(parsed.numFrags, 1);
      expect(parsed.payload, [0xAA, 0xBB]);
    });
  });

  group('parseFlashPageTimestampMs', () {
    test('extracts valid timestamp', () {
      // Encode: field 1, varint, value = 1700000000000 (Nov 2023)
      final ts = 1700000000000;
      final flashData = LimitlessProtocol.encodeInt64Field(1, ts);
      final result = LimitlessProtocol.parseFlashPageTimestampMs(flashData);
      expect(result, ts);
    });

    test('rejects out-of-range timestamp', () {
      // Too old (year 2000)
      final flashData = LimitlessProtocol.encodeInt64Field(1, 946684800000);
      final result = LimitlessProtocol.parseFlashPageTimestampMs(flashData);
      expect(result, isNull);
    });

    test('returns null for empty data', () {
      expect(LimitlessProtocol.parseFlashPageTimestampMs([]), isNull);
    });
  });

  group('extractOpusFrames', () {
    /// Build a flash page data blob containing one Opus frame.
    /// Mimics the pendant's nested protobuf structure:
    ///   0x1a <len> [ 0x08 <varint> 0x12 <len> [ 0x22 <len> <opus_data> ] ]
    List<int> buildFlashPageWithOpus(List<int> opusPayload) {
      // Inner: 0x22 <len> <opus_data>
      final audioInner = [0x22, opusPayload.length, ...opusPayload];
      // Audio wrapper: 0x12 <len> <audioInner>
      final audioWrapper = [0x12, audioInner.length, ...audioInner];
      // Varint field: 0x08 0x01 (frame index = 1)
      final varintField = [0x08, 0x01];
      // Container contents
      final containerContents = [...varintField, ...audioWrapper];
      // Outer: 0x1a <len> <container>
      return [0x1a, containerContents.length, ...containerContents];
    }

    test('extracts valid Opus frame with 0xb8 TOC', () {
      // Opus frame: TOC=0xb8 followed by enough data
      final opusData = [0xb8, ...List.filled(20, 0x42)];
      final flashData = buildFlashPageWithOpus(opusData);

      final frames = LimitlessProtocol.extractOpusFrames(flashData);
      expect(frames, hasLength(1));
      expect(frames[0], opusData);
    });

    test('extracts valid Opus frame with 0x78 TOC', () {
      final opusData = [0x78, ...List.filled(15, 0x33)];
      final flashData = buildFlashPageWithOpus(opusData);

      final frames = LimitlessProtocol.extractOpusFrames(flashData);
      expect(frames, hasLength(1));
      expect(frames[0], opusData);
    });

    test('extracts valid Opus frame with 0xf8 TOC', () {
      final opusData = [0xf8, ...List.filled(15, 0x11)];
      final flashData = buildFlashPageWithOpus(opusData);

      final frames = LimitlessProtocol.extractOpusFrames(flashData);
      expect(frames, hasLength(1));
    });

    test('rejects invalid TOC byte', () {
      final opusData = [0x00, ...List.filled(15, 0x42)];
      final flashData = buildFlashPageWithOpus(opusData);

      final frames = LimitlessProtocol.extractOpusFrames(flashData);
      expect(frames, isEmpty);
    });

    test('rejects too-short Opus data', () {
      // Only 3 bytes — below the 5-byte minimum
      final opusData = [0xb8, 0x01, 0x02];
      final flashData = buildFlashPageWithOpus(opusData);

      final frames = LimitlessProtocol.extractOpusFrames(flashData);
      expect(frames, isEmpty);
    });

    test('extracts multiple frames from concatenated containers', () {
      final opus1 = [0xb8, ...List.filled(20, 0x11)];
      final opus2 = [0x78, ...List.filled(18, 0x22)];
      final page1 = buildFlashPageWithOpus(opus1);
      final page2 = buildFlashPageWithOpus(opus2);

      final flashData = [...page1, ...page2];
      final frames = LimitlessProtocol.extractOpusFrames(flashData);
      expect(frames, hasLength(2));
      expect(frames[0], opus1);
      expect(frames[1], opus2);
    });

    test('returns empty for all-zeros data', () {
      final frames = LimitlessProtocol.extractOpusFrames(List.filled(256, 0));
      expect(frames, isEmpty);
    });

    test('returns empty for all-0xFF data', () {
      final frames =
          LimitlessProtocol.extractOpusFrames(List.filled(256, 0xFF));
      expect(frames, isEmpty);
    });
  });

  group('parseReassembledPayload', () {
    test('parses storage buffer with page index and timestamp', () {
      // Build a minimal reassembled payload:
      // Outer: field 2 (storage buffer) containing:
      //   field 5 = pageIndex (varint)
      //   field 6 = flashPageData (bytes) containing field 1 = timestamp

      final ts = 1700000000000;
      final flashPageData = LimitlessProtocol.encodeInt64Field(1, ts);

      final storageBuffer = <int>[
        ...LimitlessProtocol.encodeInt32Field(5, 42), // pageIndex = 42
        ...LimitlessProtocol.encodeBytesField(6, flashPageData), // flash data
      ];

      final payload = LimitlessProtocol.encodeBytesField(2, storageBuffer);

      final pages = LimitlessProtocol.parseReassembledPayload(payload);
      expect(pages, hasLength(1));
      expect(pages[0].pageIndex, 42);
      expect(pages[0].timestampMs, ts);
    });

    test('returns empty for payload with no storage buffers', () {
      // Just a varint field, no field 2
      final payload = LimitlessProtocol.encodeInt32Field(1, 99);
      final pages = LimitlessProtocol.parseReassembledPayload(payload);
      expect(pages, isEmpty);
    });
  });

  group('FlashPage model', () {
    test('recordingDate converts timestampMs', () {
      final page = FlashPage(pageIndex: 1, timestampMs: 1700000000000);
      expect(page.recordingDate, isNotNull);
      expect(page.recordingDate!.year, 2023);
    });

    test('recordingDate is null when timestampMs is null', () {
      const page = FlashPage(pageIndex: 1);
      expect(page.recordingDate, isNull);
    });

    test('toString includes all fields', () {
      const page = FlashPage(pageIndex: 5, timestampMs: 1000);
      expect(page.toString(), contains('page=5'));
      expect(page.toString(), contains('ts=1000'));
    });
  });

  group('Full encode → wrap → parse round-trip', () {
    test('time sync command round-trips through BLE wrapper', () {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final cmd = LimitlessProtocol.encodeTimeSync(ts);
      final req = LimitlessProtocol.encodeRequestData(requestId: 0);
      final fullPayload = [...cmd, ...req.bytes];
      final wrapped = LimitlessProtocol.encodeBleWrapper(
        fullPayload,
        messageIndex: 0,
      );

      final parsed = LimitlessProtocol.parseBleNotification(wrapped.bytes);
      expect(parsed, isNotNull);
      expect(parsed!.payload, fullPayload);
    });

    test('acknowledge command round-trips through BLE wrapper', () {
      final ackCmd = LimitlessProtocol.encodeAcknowledgeProcessedData(500);
      final req = LimitlessProtocol.encodeRequestData(requestId: 3);
      final fullPayload = [...ackCmd, ...req.bytes];
      final wrapped = LimitlessProtocol.encodeBleWrapper(
        fullPayload,
        messageIndex: 10,
      );

      final parsed = LimitlessProtocol.parseBleNotification(wrapped.bytes);
      expect(parsed, isNotNull);
      expect(parsed!.messageIndex, 10);
      expect(parsed.payload, fullPayload);
    });
  });
}
