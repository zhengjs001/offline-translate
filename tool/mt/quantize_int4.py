#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 fp32 图量化成 4-bit（MatMulNBits），得到 iOS/Android 都能跑的 int4 模型。

参数来自 12-08 在真机上验过的那一版：bits=4 / block_size=32 / symmetric /
accuracy_level=4。当时在 Windows 上产出 504 MB（int4 MatMul 320 MB + 词表
uint8 148 MB），iPhone XS 实测 MT 加载增量 +357 MB（int8 是 +697）。

用法：python3 to_int4.py
"""

from __future__ import annotations

import os

import onnx
from onnx import ModelProto
from onnxruntime.quantization import matmul_nbits_quantizer as M

SRC = "/tmp/q4/model_fp32.onnx"
OUT = "/tmp/q4/model_int4.onnx"


def _unwrap(obj):
    """`q.model` 在不同版本里返回 ModelProto 或 ONNXModel 包装，逐层剥到 proto。"""
    seen = 0
    while not isinstance(obj, ModelProto):
        nxt = getattr(obj, "model", None)
        if nxt is None or nxt is obj or seen > 4:
            raise TypeError(f"剥不出 ModelProto: {type(obj)}")
        obj = nxt
        seen += 1
    return obj


def main() -> int:
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=SRC)
    ap.add_argument("--out", default=OUT)
    a = ap.parse_args()
    global SRC, OUT
    SRC, OUT = a.src, a.out
    print(f"量化 {SRC}")
    q = M.MatMulNBitsQuantizer(
        SRC,
        bits=4,
        block_size=32,
        is_symmetric=True,
        accuracy_level=4,
    )
    q.process()
    m = _unwrap(q.model)

    # 只留一份外部数据，名字要和包里的文件名对上（App 按 model_int4.onnx.data 找）。
    for init in m.graph.initializer:
        init.ClearField("external_data")
    onnx.save_model(
        m, OUT,
        save_as_external_data=True,
        all_tensors_to_one_file=True,
        location=os.path.basename(OUT) + ".data",
        size_threshold=1024,
    )
    print("完成", OUT)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
