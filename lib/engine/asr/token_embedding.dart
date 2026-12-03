import 'dart:io';
import 'dart:typed_data';

/// tied lm_head 反量化出来的 token 嵌入表（按需逐行读取）。
///
/// 文件格式（小端，`token_embedding.bin`）：
/// ```
/// magic  'YEMB1' (5 bytes)
/// rows   int32      // vocab size, 151936
/// cols   int32      // hidden size, 1024
/// q      int8[rows*cols]   // 量化权重，行优先
/// scale  float32[rows]
/// zp     int8[rows]
/// ```
/// 反量化：`emb[t][i] = (q[t*cols+i] - zp[t]) * scale[t]`
///
/// 为什么分批读而不是整块读：文件 156MB，`readAsBytes` 会在 Dart 堆里再占一份，
/// 叠加 596MB 的 decoder 会话，4GB 机型直接 OOM。一次解码最多查 ~110 行（1KB/行），
/// 只把 760KB 的 scale / zp 常驻内存即可。
class TokenEmbedding {
  final int rows;
  final int cols;
  final RandomAccessFile _raf;
  final Uint8List _scaleBytes;
  final Uint8List _zpBytes;
  final int _qOffset;

  TokenEmbedding._(this.rows, this.cols, this._raf, this._scaleBytes, this._zpBytes, this._qOffset);

  static Future<TokenEmbedding> load(String path) async {
    final raf = await File(path).open();
    final head = await raf.read(13);
    if (String.fromCharCodes(head.sublist(0, 5)) != 'YEMB1') {
      await raf.close();
      throw const FormatException('bad token embedding header');
    }
    final bd = ByteData.sublistView(head);
    final rows = bd.getInt32(5, Endian.little);
    final cols = bd.getInt32(9, Endian.little);
    final qOffset = 13;
    await raf.setPosition(qOffset + rows * cols);
    final scaleBytes = await raf.read(rows * 4);
    final zpBytes = await raf.read(rows);
    return TokenEmbedding._(rows, cols, raf, scaleBytes, zpBytes, qOffset);
  }

  /// 取某个 token 的嵌入向量（新分配，调用方持有）。
  Future<Float32List> lookup(int id) async {
    if (id < 0 || id >= rows) throw RangeError.range(id, 0, rows - 1, 'id');
    await _raf.setPosition(_qOffset + id * cols);
    final q = await _raf.read(cols);
    final s = ByteData.sublistView(_scaleBytes).getFloat32(id * 4, Endian.little);
    final z = _zpBytes[id].toSigned(8);
    final out = Float32List(cols);
    for (var i = 0; i < cols; i++) {
      out[i] = (q[i].toSigned(8) - z) * s;
    }
    return out;
  }

  Future<void> dispose() => _raf.close();
}
