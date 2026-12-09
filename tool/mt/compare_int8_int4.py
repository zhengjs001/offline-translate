#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""用 App 里那条 prompt 和贪心解码，对比 int8 / int4 的译文。

为什么不能只看 logits 余弦：greedy 解码对早期 token 极敏感，余弦 0.95 也可能
在第 3 个 token 就分叉，最后读起来完全两样；而 0.77 也可能翻出同样的句子。
12-08 验收 int4 用的就是「同 prompt、同分词器、贪心解码、逐句比译文」，
这里把那套复现出来。

用法：python3 compare.py
"""

from __future__ import annotations

import sys

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

N_LAYERS = 28
N_KV = 8
HEAD_DIM = 128
IM_END = 151645
PREFILL = "<think>\n\n</think>\n\n"

SENTS = [
    "你明天下午三点有空吗？",
    "请把会议纪要发我一份。",
    "这个功能上线之前，我们要再测一轮稳定性。",
]


def make_prompt(text: str, src: str = "Chinese", tgt: str = "English") -> str:
    return (
        f"<|im_start|>user\n"
        f"Translate the following {src} text into {tgt}:\n{text}"
        f"<|im_end|>\n"
        f"<|im_start|>assistant\n{PREFILL}"
    )


def run_once(sess, ids, past, past_len):
    feed = {
        "input_ids": np.array([ids], dtype=np.int64),
        "attention_mask": np.ones((1, past_len + len(ids)), dtype=np.int64),
        "position_ids": np.arange(past_len, past_len + len(ids), dtype=np.int64)[None],
    }
    for i in range(N_LAYERS):
        for k in ("key", "value"):
            feed[f"past_key_values.{i}.{k}"] = past.get(
                (i, k), np.zeros((1, N_KV, 0, HEAD_DIM), dtype=np.float32)
            )
    names = [o.name for o in sess.get_outputs()]
    outs = sess.run(names, feed)
    d = dict(zip(names, outs))
    new_past = {(i, k): d[f"present.{i}.{k}"] for i in range(N_LAYERS) for k in ("key", "value")}
    return d["logits"], new_past


def greedy(sess, tok, text, limit=48):
    ids = tok.encode(make_prompt(text)).ids
    logits, past = run_once(sess, ids, {}, 0)
    nxt = int(np.argmax(logits[0, -1]))
    produced = []
    cur = len(ids)
    for _ in range(limit):
        if nxt == IM_END:
            break
        produced.append(nxt)
        logits, past = run_once(sess, [nxt], past, cur)
        nxt = int(np.argmax(logits[0, -1]))
        cur += 1
    return tok.decode(produced, skip_special_tokens=True), len(produced)


def main() -> int:
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--int8", default="/tmp/q4src")
    ap.add_argument("--int4", default="/tmp/q4")
    a = ap.parse_args()
    tok_file = a.int8.rstrip("/") + "/tokenizer.json"
    int8_model = a.int8.rstrip("/") + "/model_int8.onnx"
    int4_model = a.int4.rstrip("/") + "/model_int4.onnx"
    tok = Tokenizer.from_file(tok_file)
    print("载入 int8 …")
    s8 = ort.InferenceSession(int8_model, providers=["CPUExecutionProvider"])
    print("载入 int4 …")
    s4 = ort.InferenceSession(int4_model, providers=["CPUExecutionProvider"])

    for s in SENTS:
        print("\n源: " + s)
        for tag, sess in (("int8", s8), ("int4", s4)):
            out, n = greedy(sess, tok, s)
            print(f"  {tag}({n}tok): {out.strip()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
