"""静态量化（QDQ/QOperator）：让 Conv 变成 QLinearConv，把量化搬进算子内部。

动态量化在 VITS 上失败的原因已由 profile_ops.py 证实：
Conv 占 78%，动态量化把 Conv 换成 ConvInteger 后，每层周围都套了一圈
DynamicQuantizeLinear + Cast + Mul + Add，额外约 400ms，收益全被吃掉。

静态量化用真实输入校准激活范围，量化/反量化可以折叠进 QLinearConv，
所以既能减体积，又有机会真正提速。ConvTranspose 只占 5%，且 ORT 的
QLinear 版本支持有限，这里不碰它，留 fp32。
"""
import os
import sys
from typing import List

import numpy as np
import onnxruntime as ort
from onnxruntime.quantization import (
    CalibrationDataReader,
    CalibrationMethod,
    QuantFormat,
    QuantType,
    quantize_static,
)

# 模型目录：默认当前工作目录，也可用 MELO_DIR 指定（里面要有 model.onnx / lexicon.txt / tokens.txt）
HERE = os.environ.get("MELO_DIR") or os.getcwd()
SRC = os.path.join(HERE, "model.onnx")
DST = os.path.join(HERE, "model.static.onnx")

CHINESE_SENTENCES = [
    "你好欢迎使用译了么", "今天天气不错我们去公园散步吧",
    "这是一段用于对比量化前后音质的测试语音", "请仔细听清楚每个字",
    "前方路口请减速慢行", "会议改到明天下午三点",
    "请把空调温度调高一点", "他说这句话的时候很平静",
    "我们明天早上八点出发", "这个方案还需要再讨论一次",
    "翻译功能已经更新到最新版本", "请重复一遍刚才的内容",
    "今天北京的最高气温是十五度", "手机上显示还有百分之三十的电",
    "我想订一张去上海的高铁票", "他正在准备一份很重要的报告",
    "请把手机关机或者调成静音", "这个季节的雨水比较多",
    "孩子们在操场上跑步", "服务员麻烦帮我打包一下",
]


def load_vocab():
    with open(os.path.join(HERE, "tokens.txt"), encoding="utf-8") as f:
        return {line.split()[0]: int(line.split()[1]) for line in f if line.strip()}


def load_lexicon(chars: set):
    """只装载用到的那几个字的词条，195828 行全读太慢。"""
    table = {}
    with open(os.path.join(HERE, "lexicon.txt"), encoding="utf-8") as f:
        for line in f:
            parts = line.split()
            if len(parts) < 3 or parts[0] not in chars:
                continue
            body = parts[1:]
            tones = []
            while body and body[-1].isdigit():
                tones.append(int(body.pop()))
            tones.reverse()
            if len(tones) != len(body):
                continue
            table[parts[0]] = (body, tones)
    return table


def build_cases():
    vocab = load_vocab()
    chars = {c for s in CHINESE_SENTENCES for c in s}
    lex = load_lexicon(chars)
    missing = chars - set(lex)
    if missing:
        print("词典缺字（跳过）:", "".join(sorted(missing)))
    cases = []
    for s in CHINESE_SENTENCES:
        ids, tones = [], []
        for c in s:
            if c not in lex:
                continue
            ph, tn = lex[c]
            for p, t in zip(ph, tn):
                if p not in vocab:
                    continue
                ids.append(vocab[p])
                tones.append(t)
        if ids:
            cases.append((ids, tones))
    return cases


class Reader(CalibrationDataReader):
    def __init__(self, cases, repeat=1):
        self.queue: List[dict] = []
        for _ in range(repeat):
            for ids, tones in cases:
                n = len(ids)
                self.queue.append(
                    {
                        "x": np.array([ids], dtype=np.int64),
                        "x_lengths": np.array([n], dtype=np.int64),
                        "tones": np.array([tones], dtype=np.int64),
                        "sid": np.array([0], dtype=np.int64),
                        "noise_scale": np.array([0.667], dtype=np.float32),
                        "length_scale": np.array([1.0], dtype=np.float32),
                        "noise_scale_w": np.array([0.8], dtype=np.float32),
                    }
                )
        # 校准集要覆盖不同长度，短句长句都喂一遍
        self.queue.sort(key=lambda d: int(d["x_lengths"][0]))
        self.it = iter(self.queue)

    def get_next(self):
        return next(self.it, None)


def main() -> int:
    cases = build_cases()
    lens = sorted(len(c[0]) for c in cases)
    print(f"校准样本 {len(cases)} 句，token 长度 {lens[0]}~{lens[-1]}")
    if len(cases) < 8:
        print("校准样本不足", file=sys.stderr)
        return 2

    quantize_static(
        model_input=SRC,
        model_output=DST,
        calibration_data_reader=Reader(cases, repeat=3),
        quant_format=QuantFormat.QOperator,
        activation_type=QuantType.QUInt8,
        weight_type=QuantType.QInt8,
        per_channel=True,
        calibrate_method=CalibrationMethod.MinMax,
        op_types_to_quantize=["Conv", "MatMul", "Gemm"],
        extra_options={"ActivationSymmetric": False, "WeightSymmetric": True},
    )

    src, dst = os.path.getsize(SRC), os.path.getsize(DST)
    print(f"fp32 : {src/1024/1024:6.1f} MB")
    print(f"int8 : {dst/1024/1024:6.1f} MB  ({dst/src*100:.1f}%)")

    sess = ort.InferenceSession(DST, providers=["CPUExecutionProvider"])
    names = [n.op_type for n in onnx_load(DST).graph.node]
    for k in ("QLinearConv", "Conv", "ConvInteger", "QLinearMatMul"):
        print(f"  {k:16s} {names.count(k)}")
    print("session ok:", [i.name for i in sess.get_inputs()])
    return 0


def onnx_load(p):
    import onnx

    return onnx.load(p, load_external_data=False)


if __name__ == "__main__":
    raise SystemExit(main())
