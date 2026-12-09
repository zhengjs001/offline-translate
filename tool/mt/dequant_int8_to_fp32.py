#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 Qwen3-0.6B 的 int8 ONNX 图反量化回 fp32，只为下一步做 4-bit 量化。

为什么必须反量化：ORT 的 `MatMulNBitsQuantizer` 只认浮点 `MatMul`，而这份图里
197 个线性层是 `DynamicQuantizeLinear -> MatMulInteger -> Cast -> Mul` 的原生
int8 形态。直接喂给 4-bit 量化器它一个都不改。

恒等式（整段替换的依据）：
    (Aq - Azp) @ (Wq - Wzp) * (a_scale * b_scale)  ==  A_f @ W_f
其中 `A_f` 是 DQL 的输入（本来就是 float），`W_f = (Wq - Wzp) * b_scale`
预先算成 fp32 常量。所以：

    DQL(A_f) -> MatMulInteger -> Cast -> Mul(·, mixed_scale)
    改写成
    MatMul(A_f, W_f)

之后 DQL / Cast / Mul / Split 全部变成不可达，统一由 DCE 清掉 —— 否则激活量化
那套算力白烧。

用法：python3 dequant.py
"""

from __future__ import annotations

import os
import sys

import numpy as np
import onnx
from onnx import numpy_helper
from onnx.external_data_helper import load_external_data_for_tensor, uses_external_data

SRC_DIR = "/tmp/q4src"
OUT_DIR = "/tmp/q4"
OUT_NAME = "model_fp32.onnx"


def _bcast(v: np.ndarray, w: np.ndarray) -> np.ndarray:
    """把 per-channel 的 scale/zero_point 摆成能和 [K, N] 权重广播的形状。

    **必须按列（N = 输入通道）**。这里踩过一次：ORT 导出的 197 个线性层
    scale 形状全是 `[N]`（== w.shape[1]），但其中 56 个是方阵（o_proj 等），
    `[N]` 同时等于 w.shape[0]，于是「先判 shape[0] 再 reshape 成 [N,1]」会把它
    当成按行量化 —— 权重整体错位，译文退化成 "but, but, but…" 这种重复乱码。
    只用 size == shape[1] 判，判不上就断言，别猜。
    """
    if v.ndim == 0:
        return v
    assert v.size == w.shape[1], f"scale 维度既非标量也不等于输入通道: {v.shape} vs {w.shape}"
    return v


def main() -> int:
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=SRC_DIR)
    ap.add_argument("--out", default=OUT_DIR)
    a = ap.parse_args()
    global SRC_DIR, OUT_DIR
    SRC_DIR, OUT_DIR = a.src, a.out
    src = os.path.join(SRC_DIR, "model_int8.onnx")
    print(f"载入 {src}")
    m = onnx.load(src, load_external_data=False)
    g = m.graph

    # 外部权重全部读进内存：总量 751 MB，换来后面 to_array 能直接用。
    # 必须用 `uses_external_data` 判一下 —— 一部分 initializer（norm 的 weight
    # 之类）是内联的，对它们调 load 会报 "Location ... should not be empty"。
    loaded = 0
    for init in g.initializer:
        if uses_external_data(init):
            load_external_data_for_tensor(init, SRC_DIR)
            loaded += 1
    print(f"外部张量载入 {loaded}/{len(g.initializer)}")
    inits = {i.name: i for i in g.initializer}

    prod = {}
    for nd in g.node:
        for o in nd.output:
            prod[o] = nd
    cons = {}
    for nd in g.node:
        for i in nd.input:
            cons.setdefault(i, []).append(nd)

    mms = [n for n in g.node if n.op_type == "MatMulInteger"]
    print(f"MatMulInteger: {len(mms)}")

    dead_ids: set[int] = set()
    new_inits = []
    converted = 0
    total_in_bytes = 0

    for n in mms:
        dql = prod[n.input[0]]
        assert dql.op_type == "DynamicQuantizeLinear", (n.name, dql.op_type)
        wq_name, zp_name = n.input[1], n.input[3]
        sc_name = wq_name.replace("_quantized", "_scale")
        if sc_name not in inits:
            print(f"跳过（无 scale）: {n.name}", file=sys.stderr)
            continue

        wq = numpy_helper.to_array(inits[wq_name])
        wzp = numpy_helper.to_array(inits[zp_name])
        wsc = numpy_helper.to_array(inits[sc_name])
        wf = (wq.astype(np.int32) - _bcast(wzp, wq).astype(np.int32)) * _bcast(wsc, wq).astype(np.float32)
        wf = wf.astype(np.float32)

        fp_name = "fp32_" + wq_name.replace("::", "_").replace("/", "_")
        new_inits.append(numpy_helper.from_array(wf, fp_name))
        total_in_bytes += wf.nbytes

        # MatMulInteger -> MatMul（输入换成 DQL 的浮点输入 + fp32 权重）
        n.op_type = "MatMul"
        del n.input[:]
        n.input.extend([dql.input[0], fp_name])

        # Cast 与 Mul 都变成可有可无：Cast 直接删，Mul 换成 Identity。
        casts = cons.get(n.output[0], [])
        if len(casts) == 1 and casts[0].op_type == "Cast":
            cast = casts[0]
            dead_ids.add(id(cast))
            muls = cons.get(cast.output[0], [])
            if len(muls) == 1 and muls[0].op_type == "Mul":
                mul = muls[0]
                mul.op_type = "Identity"
                del mul.input[:]
                mul.input.append(n.output[0])
        converted += 1

    print(f"转换 {converted} 个线性层，fp32 权重共 {total_in_bytes/1e9:.2f} GB")

    # 删掉被替换掉的节点。protobuf 的 repeated field 不支持切片赋值，
    # 只能整段重建（del + extend）。
    survivors = [nd for nd in g.node if id(nd) not in dead_ids]
    del g.node[:]
    g.node.extend(survivors)
    g.initializer.extend(new_inits)

    # DCE：从图输出反推可达集。DQL / Split / 组合 scale 都应在这里消失。
    keep: set[int] = set()
    seen_ids: set[int] = set()
    stack = [o.name for o in g.output]
    prod2 = {}
    for nd in g.node:
        for o in nd.output:
            prod2[o] = nd
    while stack:
        nm = stack.pop()
        nd = prod2.get(nm)
        if nd is None or id(nd) in seen_ids:
            continue
        seen_ids.add(id(nd))
        keep.add(id(nd))
        stack.extend(nd.input)
    before = len(g.node)
    survivors = [nd for nd in g.node if id(nd) in keep]
    del g.node[:]
    g.node.extend(survivors)
    used = {i for nd in g.node for i in nd.input}
    keep_init = [i for i in g.initializer if i.name in used]
    dropped_init = len(g.initializer) - len(keep_init)
    del g.initializer[:]
    g.initializer.extend(keep_init)
    print(f"DCE: 节点 {before} -> {len(g.node)}，initializer 删 {dropped_init} 个")

    out = os.path.join(OUT_DIR, OUT_NAME)
    print(f"保存 {out}（外部数据）")
    onnx.save_model(
        m, out,
        save_as_external_data=True,
        all_tensors_to_one_file=True,
        location=OUT_NAME + ".data",
        size_threshold=1024,
    )
    print("完成")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
