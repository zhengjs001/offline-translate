"""在 bias decoder 图上再加 TopK 输出，供方案 A（top-K + 可疑位置重解码）用。

输入/权重都不动，只改尾部：
  biased_logits [1,1,151936]
    ├─ ArgMax                  -> token_id   [1,1]  （保留，旧路径/贪心直接用）
    └─ LogSoftmax(axis=-1)
         └─ TopK(K=4, axis=-1) -> top_scores [1,1,4] float（对数概率，降序）
                                  top_ids    [1,1,4] int64

图必须从**设备 int4 decoder 图**（已有的 bias 补丁图）派生：权重外置偏移
指向 `asr_decoder_int8.onnx.data`，运行时复制到模型目录即可复用设备权重，
不需要重发 739MB 资源包。
"""
import os
import onnx
from onnx import helper, TensorProto

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(
    HERE, '..', '..', 'packages', 'kunjingai_offline_translate',
    'assets', 'asr_bias', 'asr_decoder_bias_int8.onnx',
)
DST = os.path.join(os.path.dirname(SRC), 'asr_decoder_topk_int8.onnx')

TOP_K = 4

m = onnx.load(SRC, load_external_data=False)
g = m.graph

# 防重复打补丁
if any(n.name == 'TopKScores' for n in g.node):
    raise SystemExit('already patched')

g.initializer.extend([
    helper.make_tensor('topk_k', TensorProto.INT64, [1], [TOP_K]),
])
g.node.extend([
    helper.make_node(
        'LogSoftmax', ['biased_logits'], ['log_probs'],
        axis=-1, name='LogSoftmaxForTopK',
    ),
    helper.make_node(
        'TopK', ['log_probs', 'topk_k'], ['top_scores', 'top_ids'],
        axis=-1, largest=1, sorted=1, name='TopKScores',
    ),
])
g.output.extend([
    helper.make_tensor_value_info('top_scores', TensorProto.FLOAT, [1, 1, TOP_K]),
    helper.make_tensor_value_info('top_ids', TensorProto.INT64, [1, 1, TOP_K]),
])

onnx.save(m, DST)
print('saved', DST, os.path.getsize(DST), 'bytes, opset', [(o.domain, o.version) for o in m.opset_import])
