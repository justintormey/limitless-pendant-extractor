import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:limitless_batch_downloader/services/opus_decoder.dart';

void main() {
  group('WAV header construction', () {
    test('buildWav produces valid RIFF/WAVE header', () {
      final pcm = Uint8List(640); // 320 samples * 2 bytes = 20ms at 16kHz mono
      final wav = OpusDecoderService.buildWav(pcm);

      // Total size = 44 header + 640 data
      expect(wav.length, 44 + 640);

      // RIFF magic
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');

      // File size - 8
      final byteData = ByteData.sublistView(wav);
      expect(byteData.getUint32(4, Endian.little), wav.length - 8);

      // WAVE magic
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');

      // fmt chunk
      expect(String.fromCharCodes(wav.sublist(12, 16)), 'fmt ');
      expect(byteData.getUint32(16, Endian.little), 16); // chunk size
      expect(byteData.getUint16(20, Endian.little), 1); // PCM format
      expect(byteData.getUint16(22, Endian.little), 1); // mono
      expect(byteData.getUint32(24, Endian.little), 16000); // sample rate
      expect(byteData.getUint32(28, Endian.little), 32000); // byte rate (16000*1*2)
      expect(byteData.getUint16(32, Endian.little), 2); // block align
      expect(byteData.getUint16(34, Endian.little), 16); // bits per sample

      // data chunk
      expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
      expect(byteData.getUint32(40, Endian.little), 640); // data length
    });

    test('buildWav preserves PCM data', () {
      // Create some non-zero PCM data
      final pcm = Uint8List.fromList(
        List.generate(64, (i) => (i * 7) % 256),
      );
      final wav = OpusDecoderService.buildWav(pcm);

      // PCM data starts at offset 44
      expect(wav.sublist(44), pcm);
    });

    test('buildWav handles empty PCM', () {
      final wav = OpusDecoderService.buildWav(Uint8List(0));
      expect(wav.length, 44);

      final byteData = ByteData.sublistView(wav);
      expect(byteData.getUint32(40, Endian.little), 0); // zero data length
    });
  });

  group('OpusDecoderService state', () {
    test('decodeFrame throws if not initialized', () {
      final service = OpusDecoderService();
      expect(
        () => service.decodeFrame([0xb8, 0x00]),
        throwsA(isA<StateError>()),
      );
    });

    test('flush returns null when buffer is empty', () {
      final service = OpusDecoderService();
      expect(service.flush(), isNull);
    });

    test('reset clears buffer', () {
      final service = OpusDecoderService();
      service.reset(); // should not throw
      expect(service.flush(), isNull);
    });
  });
}
