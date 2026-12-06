import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/melo_tts_engine.dart';

/// 原生 PCM 解码的回归测试。
///
/// 真机踩过一次：通道返回的 Uint8List 是某个更大 buffer 的切片，
/// `offsetInBytes` = 14（不是 4 的倍数），直接 `asFloat32List` 抛
/// `RangeError: Offset (14) must be a multiple of BYTES_PER_ELEMENT (4)`，
/// 表现是「点播报没声音」。单元测试里用同样构造复现。
void main() {
  Float32List f32(List<double> v) => Float32List.fromList(v);

  Uint8List bytesOf(Float32List src) =>
      Uint8List.fromList(src.buffer.asUint8List());

  test('对齐的字节直接读，数值不变', () {
    final src = f32([0.0, 0.25, -0.5, 1.0]);
    final got = float32FromNativePcm(bytesOf(src));
    expect(got, src);
  });

  test('切片偏移不是 4 的倍数时也能正确解码（真机 offset=14 场景）', () {
    final src = f32([0.1, -0.2, 0.3]);
    final payload = bytesOf(src);

    // 造一个 offset=2 的切片：前面垫 2 个无用字节，再用 sublist 拿出来。
    final padded = Uint8List(2 + payload.length)..setRange(2, 2 + payload.length, payload);
    final view = Uint8List.sublistView(padded, 2);
    expect(view.offsetInBytes % 4, isNot(0), reason: '构造必须真的不对齐');

    expect(float32FromNativePcm(view), src);
  });

  test('offset 对齐但非 0 的切片不走复制，数值正确', () {
    final src = f32([2.0, -3.0]);
    final padded = Uint8List(8 + src.lengthInBytes)
      ..setRange(8, 8 + src.lengthInBytes, bytesOf(src));
    final view = Uint8List.sublistView(padded, 8);
    expect(view.offsetInBytes % 4, 0);
    expect(float32FromNativePcm(view), src);
  });

  test('尾部残留不足 4 字节时按整帧截断，不抛异常', () {
    final src = f32([1.5, -1.5]);
    final payload = bytesOf(src);
    final padded = Uint8List(4 + payload.length + 3)
      ..setRange(4, 4 + payload.length, payload);
    final view = Uint8List.sublistView(padded, 4);
    expect(float32FromNativePcm(view), src);
  });
}
