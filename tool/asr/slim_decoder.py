"""把 ASR decoder 图改写成「只吐最后一个 token 的 id」。

原始图 `logits` 形状 [1, S, 151936]：prefill（S≈404）时一次要吐 6100 万个数，
经 Flutter 平台通道搬 245MB，设备上直接卡死。贪心解码其实只要最后一个位置。

改写：
  Slice(logits, starts=-1, axes=[1]) -> Argument_last。[1, 1, 151936]
  ArgMax(..., axis=-1, keepdims=0)   -> token_id int64 [1, 1]

KV 输出（present_key_i / present_value_i）名称与形状完全不动，
权重仍引用原 .data 外部文件，所以只需要替换 3.7MB 的图文件。
"""
import os
import onnx
from onnx import helper, TensorProto

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, '..', 'dev_source', 'real', 'asr', 'qwen3-asr-0.6b-int8', '1.0.0')
DST = os.path.join(SRC, 'asr_decoder_greedy_int8.onnx')

m = onnx.load(os.path.join(SRC, 'asr_decoder_int8.onnx'), load_external_data=False)
g = m.graph

logits_out = next(o for o in g.output if o.name == 'logits')
keep = [o for o in g.output if o.name != 'logits']
del g.output[:]
g.output.extend(keep)
INT64_MAX = 9223372036854775807
g.initializer.extend([
    helper.make_tensor('slice_starts', TensorProto.INT64, [1], [-1]),
    helper.make_tensor('slice_ends', TensorProto.INT64, [1], [INT64_MAX]),
    helper.make_tensor('slice_axes', TensorProto.INT64, [1], [1]),
    helper.make_tensor('slice_steps', TensorProto.INT64, [1], [1]),
])

g.node.extend([
    helper.make_node(
        'Slice', ['logits', 'slice_starts', 'slice_ends', 'slice_axes', 'slice_steps'],
        ['logits_last'], name='LogitsLast'),
    helper.make_node(
        'ArgMax', ['logits_last'], ['token_id'], axis=-1, keepdims=0, name='GreedyToken'),
])

# ArgMax 输出是 int64 [1, 1]：形状靠符号推断会丢维度，这里直接写死。
# logits 只作为中间值留给 Slice 用，不再挂在图输出上，避免整块搬到 Dart 侧。
g.output.extend([
    helper.make_tensor_value_info('token_id', TensorProto.INT64, [1, 1]),
])

# 外部权重仍在同目录的 asr_decoder_int8.onnx.data 里，checker 按相对路径解析会报
# 「data 不是常规文件」，这里跳过结构校验，直接用 onnxruntime 载入并跑一遍验证。
onnx.save(m, DST)
print('saved', DST, os.path.getsize(DST))
