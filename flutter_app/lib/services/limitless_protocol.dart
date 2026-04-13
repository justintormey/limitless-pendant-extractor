import '../models/flash_page.dart';

/// Result of encoding a BLE wrapper message.
/// Contains the encoded bytes and the next message index to use.
class BleWrappedMessage {
  const BleWrappedMessage(this.bytes, this.nextMessageIndex);
  final List<int> bytes;
  final int nextMessageIndex;
}

/// Result of encoding a request payload.
/// Contains the encoded bytes and the next request ID to use.
class RequestPayload {
  const RequestPayload(this.bytes, this.nextRequestId);
  final List<int> bytes;
  final int nextRequestId;
}

/// Varint decode result: the decoded value and the new position.
class VarintResult {
  const VarintResult(this.value, this.position);
  final int value;
  final int position;
}

/// Parsed storage buffer containing page index and raw flash page data.
class StorageBufferResult {
  const StorageBufferResult({this.pageIndex, this.flashPageData});
  final int? pageIndex;
  final List<int>? flashPageData;
}

/// Valid Opus TOC bytes for pendant audio.
/// Config 23/15/31 in mono. See RFC 6716 Table 2.
const List<int> validOpusTocBytes = [0xb8, 0x78, 0xf8, 0xb0, 0x70, 0xf0];

/// Static utility class for encoding and decoding the Limitless pendant
/// BLE protocol. Zero instance state. Zero Flutter or BLE dependencies.
/// All functions are pure: List<int> in → typed result out.
abstract final class LimitlessProtocol {
  // ──────────────────── Varint Codec ────────────────────

  /// Decode a protobuf varint starting at [pos] in [data].
  static VarintResult decodeVarint(List<int> data, int pos) {
    int result = 0;
    int shift = 0;
    while (pos < data.length) {
      final byte = data[pos];
      pos++;
      result |= (byte & 0x7f) << shift;
      if ((byte & 0x80) == 0) break;
      shift += 7;
    }
    return VarintResult(result, pos);
  }

  /// Encode an integer as a protobuf varint.
  static List<int> encodeVarint(int value) {
    final result = <int>[];
    while (value > 0x7f) {
      result.add((value & 0x7f) | 0x80);
      value >>= 7;
    }
    result.add(value & 0x7f);
    return result.isNotEmpty ? result : [0];
  }

  // ──────────────────── Field Encoders ────────────────────

  /// Encode a protobuf field tag + value.
  static List<int> encodeField(int fieldNum, int wireType, List<int> value) {
    final tag = (fieldNum << 3) | wireType;
    return [...encodeVarint(tag), ...value];
  }

  /// Encode a length-delimited (wire type 2) field.
  static List<int> encodeBytesField(int fieldNum, List<int> data) {
    final length = encodeVarint(data.length);
    return encodeField(fieldNum, 2, [...length, ...data]);
  }

  /// Encode a nested message field (wire type 2).
  static List<int> encodeMessage(int fieldNum, List<int> msgBytes) {
    return encodeBytesField(fieldNum, msgBytes);
  }

  /// Encode a varint (wire type 0) field, typically used for int64.
  static List<int> encodeInt64Field(int fieldNum, int value) {
    return encodeField(fieldNum, 0, encodeVarint(value));
  }

  /// Encode a varint (wire type 0) field, typically used for int32.
  static List<int> encodeInt32Field(int fieldNum, int value) {
    return encodeField(fieldNum, 0, encodeVarint(value));
  }

  // ──────────────────── BLE Wrapper ────────────────────

  /// Wrap a payload in the BLE message envelope (messageIndex, seq=0, numFrags=1, payload).
  /// Returns the wrapped bytes and the next message index.
  static BleWrappedMessage encodeBleWrapper(
    List<int> payload, {
    required int messageIndex,
  }) {
    final msg = <int>[];
    msg.addAll(encodeInt32Field(1, messageIndex));
    msg.addAll(encodeInt32Field(2, 0)); // seq
    msg.addAll(encodeInt32Field(3, 1)); // numFrags
    msg.addAll(encodeBytesField(4, payload));
    return BleWrappedMessage(msg, messageIndex + 1);
  }

  // ──────────────────── Request Encoding ────────────────────

  /// Encode the request-data trailer (field 30) with an auto-incremented request ID.
  static RequestPayload encodeRequestData({required int requestId}) {
    final nextId = requestId + 1;
    final msg = <int>[];
    msg.addAll(encodeInt64Field(1, nextId));
    msg.addAll(encodeField(2, 0, [0x00]));
    return RequestPayload(encodeMessage(30, msg), nextId);
  }

  // ──────────────────── Command Encoders ────────────────────

  /// Encode a time-sync command payload (field 6).
  static List<int> encodeTimeSync(int timestampMs) {
    final timeMsg = encodeInt64Field(1, timestampMs);
    return encodeMessage(6, timeMsg);
  }

  /// Encode an enable-data-stream command payload (field 8).
  /// [batchMode] and [realTime] control the stream type.
  static List<int> encodeEnableDataStream({
    required bool batchMode,
    required bool realTime,
  }) {
    final msg = <int>[];
    msg.addAll(encodeField(1, 0, [batchMode ? 0x01 : 0x00]));
    msg.addAll(encodeField(2, 0, [realTime ? 0x01 : 0x00]));
    return encodeMessage(8, msg);
  }

  /// Encode a get-device-status command payload (field 21).
  static List<int> encodeGetDeviceStatus() {
    return encodeMessage(21, []);
  }

  /// Encode an acknowledge-processed-data command payload (field 7).
  static List<int> encodeAcknowledgeProcessedData(int upToIndex) {
    final ackMsg = encodeInt32Field(1, upToIndex);
    return encodeMessage(7, ackMsg);
  }

  // ──────────────────── Flash Page Parsing ────────────────────

  /// Parse a reassembled BLE payload into zero or more [FlashPage] objects.
  ///
  /// This combines the logic of `_processReassembledPayload` (outer envelope
  /// parsing) and `_processStorageBuffer` (page index + flash data extraction)
  /// from the original monolithic implementation.
  static List<FlashPage> parseReassembledPayload(List<int> payload) {
    final pages = <FlashPage>[];
    int pos = 0;

    while (pos < payload.length) {
      if (pos >= payload.length) break;
      final tag = payload[pos];
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;
      pos++;

      if (wireType == 0) {
        final result = decodeVarint(payload, pos);
        pos = result.position;
      } else if (wireType == 2) {
        final lengthResult = decodeVarint(payload, pos);
        final length = lengthResult.value;
        pos = lengthResult.position;
        if (length < 0 || pos + length > payload.length) break;

        if (fieldNum == 2) {
          final storageData = payload.sublist(pos, pos + length);
          final page = _parseStorageBuffer(storageData);
          if (page != null) {
            pages.add(page);
          }
        }
        pos += length;
      } else {
        break;
      }
    }
    return pages;
  }

  /// Parse a storage buffer into a [FlashPage].
  static FlashPage? _parseStorageBuffer(List<int> storageData) {
    int pos = 0;
    int? pageIndex;
    List<int>? flashPageData;

    while (pos < storageData.length) {
      final tag = storageData[pos];
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;
      pos++;

      if (wireType == 0) {
        final result = decodeVarint(storageData, pos);
        final value = result.value;
        pos = result.position;
        if (fieldNum == 5) {
          pageIndex = value;
        }
      } else if (wireType == 2) {
        final lengthResult = decodeVarint(storageData, pos);
        final length = lengthResult.value;
        pos = lengthResult.position;
        if (length < 0 || pos + length > storageData.length) return null;
        if (fieldNum == 6) {
          flashPageData = storageData.sublist(pos, pos + length);
        }
        pos += length;
      } else {
        return null;
      }
    }

    if (pageIndex == null) return null;

    int? timestampMs;
    List<List<int>> opusFrames = [];

    if (flashPageData != null) {
      timestampMs = parseFlashPageTimestampMs(flashPageData);
      opusFrames = extractOpusFrames(flashPageData);
    }

    return FlashPage(
      pageIndex: pageIndex,
      timestampMs: timestampMs,
      opusFrames: opusFrames,
    );
  }

  /// Extract the recording timestamp (field 1, varint) from raw flash page data.
  /// Returns epoch milliseconds, or null if not found or out of plausible range.
  static int? parseFlashPageTimestampMs(List<int> flashPageData) {
    int pos = 0;
    while (pos < flashPageData.length) {
      final tag = flashPageData[pos];
      final fieldNum = tag >> 3;
      final wireType = tag & 0x07;
      pos++;

      if (wireType == 0) {
        final result = decodeVarint(flashPageData, pos);
        final value = result.value;
        pos = result.position;
        // Plausible range: 2020-01-01 to ~2039
        if (fieldNum == 1 && value > 1577836800000 && value < 2200000000000) {
          return value;
        }
      } else if (wireType == 2) {
        final lengthResult = decodeVarint(flashPageData, pos);
        final length = lengthResult.value;
        pos = lengthResult.position;
        if (length < 0 || pos + length > flashPageData.length) return null;
        pos += length;
      } else {
        return null;
      }
    }
    return null;
  }

  // ──────────────────── Opus Frame Extraction ────────────────────

  /// Extract validated Opus audio frames from raw flash page data.
  ///
  /// The pendant stores Opus frames in a protobuf-like nesting:
  ///   - Outer container: field tag 0x1a (field 3, wire type 2) with length byte
  ///   - Inner: optional varint field (0x08), then audio wrapper (0x12)
  ///   - Audio wrapper: contains 0x22 (field 4) holding raw Opus data
  ///   - Validation: first byte of Opus data must be a valid TOC byte
  ///
  /// Reference: Omi `_extractOpusFramesFromFlashPage`, Python `extract_opus_frames`.
  static List<List<int>> extractOpusFrames(List<int> data) {
    final frames = <List<int>>[];
    int pos = 0;

    while (pos < data.length - 10) {
      // Look for outer container markers (0x1a = field 3, 0x12 = field 2)
      if (data[pos] == 0x1a || data[pos] == 0x12) {
        try {
          final containerLen = data[pos + 1];
          if (containerLen >= 0x10 &&
              containerLen <= 0x80 &&
              pos + 2 + containerLen <= data.length) {
            final container = data.sublist(pos + 2, pos + 2 + containerLen);
            final frame = _extractOpusFromContainer(container);
            if (frame != null) {
              frames.add(frame);
            }
            pos += 2 + containerLen;
            continue;
          }
        } catch (_) {
          // Malformed container — skip byte and continue scanning
        }
      }
      pos++;
    }

    return frames;
  }

  /// Parse a single container to find the Opus frame inside.
  /// Returns the raw Opus bytes if valid, null otherwise.
  static List<int>? _extractOpusFromContainer(List<int> container) {
    int pos = 0;

    while (pos < container.length - 5) {
      if (container[pos] == 0x08) {
        // Varint field (skip it)
        pos++;
        while (pos < container.length && (container[pos] & 0x80) != 0) {
          pos++;
        }
        pos++;
      } else if (container[pos] == 0x12) {
        // Audio wrapper field
        pos++;
        if (pos >= container.length) return null;

        final audioLen = container[pos];
        pos++;
        if (pos + audioLen > container.length) return null;

        final audioContainer = container.sublist(pos, pos + audioLen);

        // Look for 0x22 (field 4) containing raw Opus data
        if (audioContainer.length > 4 && audioContainer[0] == 0x22) {
          final opusLen = audioContainer[1];
          if (2 + opusLen <= audioContainer.length) {
            final opusData = audioContainer.sublist(2, 2 + opusLen);
            if (opusData.length > 5 &&
                validOpusTocBytes.contains(opusData[0])) {
              return opusData;
            }
          }
        }
        return null; // Only one audio wrapper per container
      } else {
        pos++;
      }
    }

    return null;
  }

  // ──────────────────── BLE Fragment Reassembly ────────────────────

  /// Parse the outer BLE notification envelope.
  /// Returns (messageIndex, sequenceNumber, totalFragments, payload) or null.
  static ({int messageIndex, int seq, int numFrags, List<int> payload})?
      parseBleNotification(List<int> data) {
    if (data.isEmpty || data.first != 0x08) return null;

    int pos = 0;
    int? messageIndex;
    int seq = 0;
    int numFrags = 1;
    List<int>? payload;

    try {
      while (pos < data.length) {
        final tag = data[pos];
        final fieldNum = tag >> 3;
        final wireType = tag & 0x07;
        pos++;

        if (wireType == 0) {
          final result = decodeVarint(data, pos);
          final value = result.value;
          pos = result.position;

          if (fieldNum == 1) messageIndex = value;
          else if (fieldNum == 2) seq = value;
          else if (fieldNum == 3) numFrags = value;
        } else if (wireType == 2) {
          final lengthResult = decodeVarint(data, pos);
          final length = lengthResult.value;
          pos = lengthResult.position;
          if (length < 0 || pos + length > data.length) return null;

          if (fieldNum == 4) {
            payload = data.sublist(pos, pos + length);
          }
          pos += length;
        } else {
          return null;
        }
      }
    } catch (_) {
      return null;
    }

    if (messageIndex == null || payload == null) return null;
    if (numFrags <= 0 || seq < 0 || seq >= numFrags) return null;

    return (
      messageIndex: messageIndex,
      seq: seq,
      numFrags: numFrags,
      payload: payload,
    );
  }
}
