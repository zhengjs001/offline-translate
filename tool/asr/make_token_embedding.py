"""从 safetensors 重新生成 `token_embedding.bin`（端侧查表用的量化嵌入）。

格式见 `lib/engine/asr/token_embedding.dart`：

    magic  'YEMB1' (5B)
    rows   int32 le      # 151936
    cols   int32 le      # 1024
    q      int8[rows*cols]
    scale  float32[rows]
    zp     int8[rows]

    emb[t][i] = (q[t*cols+i] - zp[t]) * scale[t]

为什么要单独做这个文件：端侧只需要「按 token id 查一行」，没必要把 596MB 的
decoder 图里的 embedding 也放进 ONNX；而且 tied lm_head 与 embed_tokens 共用
权重，量化成 per-row int8 后 151936×1024 只要 156MB。
"""
import json
import os
import struct
import sys

import torch

MODEL_DIR = r"D:/AI/models/qwen3-asr-0.6b"
CKPT = os.path.join(MODEL_DIR, "model.safetensors")
OUT = os.path.join(MODEL_DIR, "token_embedding.bin")
KEY = "thinker.model.embed_tokens.weight"


def main():
    from safetensors.torch import safe_open

    with safe_open(CKPT, framework="pt") as f:
        w = f.get_tensor(KEY).to(torch.float32)  # [rows, cols] bf16 -> fp32
    rows, cols = w.shape
    print(f"权重 {KEY} {tuple(w.shape)}")

    # per-row 对称量化：scale = max|w| / 127，zp = 0
    amax = w.abs().amax(dim=1).clamp(min=1e-8)
    scale = amax / 127.0
    q = torch.round(w / scale.unsqueeze(1)).clamp(-127, 127).to(torch.int8)
    zp = torch.zeros(rows, dtype=torch.int8)

    # 反量化误差自检
    deq = (q.to(torch.float32) - zp.to(torch.float32).unsqueeze(1)) * scale.unsqueeze(1)
    rel = (deq - w).abs().max() / w.abs().max()
    print(f"量化误差 max|Δ|/max|w| = {rel:.4f}")

    with open(OUT, "wb") as f:
        f.write(b"YEMB1")
        f.write(struct.pack("<ii", rows, cols))
        f.write(q.numpy().tobytes())
        f.write(scale.numpy().astype("<f4").tobytes())
        f.write(zp.numpy().tobytes())
    print(f"写出 {OUT}  {os.path.getsize(OUT)/1048576:.0f}MB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
