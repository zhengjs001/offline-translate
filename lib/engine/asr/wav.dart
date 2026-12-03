import 'dart:io';
import 'dart:typed_data';

/// 最小 WAV 解析：只处理 record 插件输出的 16-bit PCM 单声道。
///
/// 不引第三方解码器：录音链路固定 `AudioEncoder.wav / 16k / mono / 16bit`，
/// 手写 RIFF 解析比拉一个音频库轻得多，也能直接给出 `Float32List` 喂给 mel。
class WavData {
  final Float32List pcm; // -1..1
  final int sampleRate;
  final int channels;

  const WavData({required this.pcm, required this.sampleRate, required this.channels});

  static WavData parse(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    if (bytes.length < 44) throw const FormatException('wav too short');
    var off = 12; // 跳过 RIFF....WAVE
    int? sampleRate;
    int? channels;
    int? bits;
    int? dataOff;
    int? dataLen;
    while (off + 8 <= bytes.length) {
      final id = String.fromCharCodes(bytes.sublist(off, off + 4));
      final size = bd.getUint32(off + 4, Endian.little);
      final body = off + 8;
      if (id == 'fmt ') {
        channels = bd.getUint16(body + 2, Endian.little);
        sampleRate = bd.getUint32(body + 4, Endian.little);
        bits = bd.getUint16(body + 14, Endian.little);
      } else if (id == 'data') {
        dataOff = body;
        dataLen = size;
        break;
      }
      off = body + size + (size.isOdd ? 1 : 0);
    }
    if (dataOff == null || sampleRate == null || channels == null) {
      throw const FormatException('wav missing fmt/data chunk');
    }
    if (bits != 16) throw FormatException('unsupported wav bits: $bits');

    final n = (dataLen ?? 0) ~/ 2;
    final pcm = Float32List(n);
    for (var i = 0; i < n; i++) {
      pcm[i] = bd.getInt16(dataOff + i * 2, Endian.little) / 32768.0;
    }
    return WavData(pcm: pcm, sampleRate: sampleRate, channels: channels);
  }

  static Future<WavData> readFile(String path) async =>
      parse(await File(path).readAsBytes());
}
