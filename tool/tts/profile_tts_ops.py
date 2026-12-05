"""ORT 逐算子耗时剖析：确认 VITS 的热点到底是 MatMul 还是 Conv/ConvTranspose。

动态量化只把 MatMul/Gemm 换成 int8，如果热点是 Conv 系列，
那 int8 只会白拿一个「体积变小、速度变慢」的结果。
"""
import json
import os
import sys

import numpy as np
import onnxruntime as ort

HERE = os.environ.get("MELO_DIR") or os.getcwd()


def inputs_for(sess, t_len=120):
    # 词表大小 = tokens.txt 行数；声调类别 0..10（tone_emb 的 Gather 只认这个范围）
    with open(os.path.join(HERE, "tokens.txt"), encoding="utf-8") as f:
        vocab = sum(1 for line in f if line.strip())
    rng = np.random.default_rng(0)
    feed = {}
    for i in sess.get_inputs():
        if i.name == "x":
            feed[i.name] = rng.integers(1, vocab - 1, size=(1, t_len), dtype=np.int64)
        elif i.name == "tones":
            feed[i.name] = rng.integers(0, 11, size=(1, t_len), dtype=np.int64)
        elif i.name == "x_lengths":
            feed[i.name] = np.array([t_len], dtype=np.int64)
        elif i.name == "sid":
            feed[i.name] = np.array([0], dtype=np.int64)
        elif i.name == "noise_scale":
            feed[i.name] = np.array([0.667], dtype=np.float32)
        elif i.name == "length_scale":
            feed[i.name] = np.array([1.0], dtype=np.float32)
        elif i.name == "noise_scale_w":
            feed[i.name] = np.array([0.8], dtype=np.float32)
        else:
            raise SystemExit(f"unknown input {i.name}")
    return feed


def profile(path: str, tag: str):
    so = ort.SessionOptions()
    so.enable_profiling = True
    so.profile_file_prefix = os.path.join(HERE, f"prof_{tag}")
    so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    so.intra_op_num_threads = 4
    sess = ort.InferenceSession(path, so, providers=["CPUExecutionProvider"])
    feed = inputs_for(sess)
    sess.run(None, feed)
    prof_path = sess.end_profiling()

    with open(prof_path, encoding="utf-8") as f:
        ev = json.load(f)
    agg = {}
    for e in ev:
        if e.get("cat") != "Node" or e.get("name") == "model_run":
            continue
        op = e.get("args", {}).get("op_name", "?")
        agg[op] = agg.get(op, 0.0) + float(e.get("dur", 0))
    total = sum(agg.values())
    print(f"\n=== {tag}  total node time {total/1000:.0f} ms ===")
    for op, us in sorted(agg.items(), key=lambda kv: -kv[1])[:12]:
        print(f"  {op:22s} {us/1000:8.1f} ms  {us/total*100:5.1f}%")
    os.remove(prof_path)
    return agg


def main() -> int:
    for tag, name in (("fp32", "model.onnx"), ("int8", "model.upstream.int8.onnx")):
        p = os.path.join(HERE, name)
        if os.path.exists(p):
            profile(p, tag)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
