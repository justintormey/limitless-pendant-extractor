import 'dart:typed_data';

import 'package:opus_dart/opus_dart.dart';
import 'package:opus_flutter/opus_flutter.dart' as opus_flutter;

/// On-device Opus decoder wrapping opus_dart/opus_flutter.
///
/// Audio specs: Opus config 23, 16kHz mono, 20ms frames (320 samples).
/// Whisper requires 16kHz mono PCM — no resampling needed.
class OpusDecoderService {
  static const int sampleRate = 16000;
  static const int channels = 1;
  static const int bytesPerSample = 2; // PCM16
  static const int samplesPerFrame = 320; // 20ms at 16kHz

  SimpleOpusDecoder? _decoder;
  final List<int> _pcmBuffer = [];

  /// Initialize the native opus library. Must be called once at startup.
  Future<void> init() async {
    final lib = await opus_flutter.load();
    initOpus(lib);
    _decoder = SimpleOpusDecoder(sampleRate: sampleRate, channels: channels);
  }

  /// Decode a single Opus frame to PCM16 samples.
  /// Returns the decoded samples as Int16List, or null on error.
  Int16List? decodeFrame(List<int> opusFrame) {
    if (_decoder == null) {
      throw StateError('OpusDecoderService not initialized. Call init() first.');
    }
    try {
      return _decoder!.decode(input: Uint8List.fromList(opusFrame));
    } catch (_) {
      return null;
    }
  }

  /// Accumulate decoded PCM from an Opus frame. Returns WAV bytes (44-byte
  /// header + PCM16 data) when the buffer reaches [targetMs] of audio,
  /// or null if more frames are needed.
  Uint8List? accumulateAndFlush(List<int> opusFrame, {int targetMs = 15000}) {
    final samples = decodeFrame(opusFrame);
    if (samples == null) return null;

    // Append raw PCM16 bytes (little-endian)
    final byteData = ByteData(samples.length * bytesPerSample);
    for (int i = 0; i < samples.length; i++) {
      byteData.setInt16(i * bytesPerSample, samples[i], Endian.little);
    }
    _pcmBuffer.addAll(byteData.buffer.asUint8List());

    final bufferedMs =
        (_pcmBuffer.length / (sampleRate * channels * bytesPerSample) * 1000)
            .floor();

    if (bufferedMs >= targetMs) {
      final wav = _buildWav(Uint8List.fromList(_pcmBuffer));
      _pcmBuffer.clear();
      return wav;
    }

    return null;
  }

  /// Clear the PCM accumulator (e.g. between sessions).
  void reset() {
    _pcmBuffer.clear();
  }

  /// Flush whatever PCM is currently buffered as a WAV, even if below target.
  /// Returns null if buffer is empty.
  Uint8List? flush() {
    if (_pcmBuffer.isEmpty) return null;
    final wav = _buildWav(Uint8List.fromList(_pcmBuffer));
    _pcmBuffer.clear();
    return wav;
  }

  /// Release native resources.
  void dispose() {
    _decoder?.destroy();
    _decoder = null;
    _pcmBuffer.clear();
  }

  /// Build a WAV file from raw PCM16 data.
  /// Format: 16kHz, mono, 16-bit signed little-endian.
  static Uint8List _buildWav(Uint8List pcmData) {
    final dataLength = pcmData.length;
    final fileLength = 44 + dataLength;
    final header = ByteData(44);

    // RIFF header
    header.setUint8(0, 0x52); // R
    header.setUint8(1, 0x49); // I
    header.setUint8(2, 0x46); // F
    header.setUint8(3, 0x46); // F
    header.setUint32(4, fileLength - 8, Endian.little); // file size - 8
    header.setUint8(8, 0x57); // W
    header.setUint8(9, 0x41); // A
    header.setUint8(10, 0x56); // V
    header.setUint8(11, 0x45); // E

    // fmt chunk
    header.setUint8(12, 0x66); // f
    header.setUint8(13, 0x6D); // m
    header.setUint8(14, 0x74); // t
    header.setUint8(15, 0x20); // (space)
    header.setUint32(16, 16, Endian.little); // chunk size
    header.setUint16(20, 1, Endian.little); // PCM format
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(
      28,
      sampleRate * channels * bytesPerSample,
      Endian.little,
    ); // byte rate
    header.setUint16(32, channels * bytesPerSample, Endian.little); // block align
    header.setUint16(34, bytesPerSample * 8, Endian.little); // bits per sample

    // data chunk
    header.setUint8(36, 0x64); // d
    header.setUint8(37, 0x61); // a
    header.setUint8(38, 0x74); // t
    header.setUint8(39, 0x61); // a
    header.setUint32(40, dataLength, Endian.little);

    final wav = Uint8List(fileLength);
    wav.setAll(0, header.buffer.asUint8List());
    wav.setAll(44, pcmData);
    return wav;
  }

  /// Build a WAV from raw PCM16 bytes (public static helper).
  /// Useful for testing or one-off conversions.
  static Uint8List buildWav(Uint8List pcmData) => _buildWav(pcmData);
}
