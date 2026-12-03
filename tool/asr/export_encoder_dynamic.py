"""把 Qwen3-ASR 的 audio encoder 导出成**时间维动态**的 ONNX。

## 为什么原来必须是固定 3000 帧

`Qwen3OmniMoeAudioEncoder.forward` 里有这几行：

```python
chunk_list = input_features.T.split(chunk_lengths.tolist(), dim=0)   # ← Python list
padded_feature = nn.utils.rnn.pad_sequence(chunk_list, batch_first=True)
cu_chunk_lens = [0]
for cnn_len in aftercnn_lens:                                        # ← Python 循环
    cu_chunk_lens += [window_aftercnn] * (cnn_len // window_aftercnn)
```

`.tolist()` 和 `for ... in tensor` 在导出时会被 trace **固化成常量**，所以 T 一动
图里的 shape 就全错。旧版只能把 mel pad 到 3000 帧（30 秒）再导，于是「说 1 秒
也要按 30 秒算」——这就是"识别很慢"的根因，与音频长度无关。

## 本脚本做的事

不改 transformers 的类，而是包一层 `_DynamicEncoder`，用**纯张量**复现同样的计算：

| 原实现 | 这里 |
|---|---|
| 按 100 帧切 chunk，`split(tolist())` | `reshape(n_chunk, 100, 128)` |
| `pad_sequence` 补齐 | 不需要：chunk 等长，无尾块 |
| `padded_mask_after_cnn` 拉平有效 token | 不需要：全部有效 |
| `cu_seqlens` 分窗 + 块对角 mask | `idx // 104` 构造块对角 mask |
| 逐层 `layer(hidden)` | 手写 pre-LN + MHA + FFN（同参数） |

窗口大小 104 来自官方：
`window_aftercnn = 13 * (n_window_infer // (n_window*2)) = 13 * (800/100) = 104`
即每 104 个音频 token（= 8 个 chunk = 800 帧 = 8 秒）一个独立窗口，窗间不交互。
这本来是训练时的省钱技巧，顺带把"流式"的门也留着了。

## 用法

    python tool/asr/export_encoder_dynamic.py            # 导出 + 与 fixed 版对拍
    python tool/asr/export_encoder_dynamic.py --int8     # 再出一份 int8

产物（落在模型目录）：
    asr_encoder_dyn.onnx        fp32，mel[1,128,T] → embeds[1,L,1024]
    asr_encoder_dyn_int8.onnx   int8（--int8 时）
"""
import argparse
import json
import os
import sys
import time

import torch
import torch.nn.functional as F
from torch import nn

MODEL_DIR = r"D:/AI/models/qwen3-asr-0.6b"
CKPT = os.path.join(MODEL_DIR, "model.safetensors")
PREFIX = "thinker.audio_tower."

# 训练时的切块参数（与 audio_config 一致，硬编码在此以免 config 缺失）
N_WINDOW = 50
CHUNK_FRAMES = N_WINDOW * 2      # 100 帧一个 chunk
TOK_PER_CHUNK = 13               # 100 帧卷积后 13 个 token
WINDOW_TOKENS = TOK_PER_CHUNK * 8  # 104，见 _prepare_attention_mask 的 window_aftercnn


def load_audio_tower(cfg):
    """只从 1.8G safetensors 里取 audio_tower 那 301 个张量，别整份读进来。"""
    from safetensors.torch import safe_open
    from transformers.models.qwen3_omni_moe.modeling_qwen3_omni_moe import (
        Qwen3OmniMoeAudioEncoder,
    )
    from transformers.models.qwen3_omni_moe.configuration_qwen3_omni_moe import (
        Qwen3OmniMoeAudioEncoderConfig,
    )

    acfg = Qwen3OmniMoeAudioEncoderConfig(**cfg["thinker_config"]["audio_config"])
    model = Qwen3OmniMoeAudioEncoder(acfg)

    sd = {}
    with safe_open(CKPT, framework="pt") as f:
        for k in f.keys():
            if k.startswith(PREFIX):
                sd[k[len(PREFIX):]] = f.get_tensor(k)
    missing, unexpected = model.load_state_dict(sd, strict=False)
    if missing or unexpected:
        raise SystemExit(f"权重对不上 missing={missing[:5]} unexpected={unexpected[:5]}")
    model.eval()
    return model, acfg


class _DynamicEncoder(nn.Module):
    """纯张量版本的 audio encoder，时间维 T 可变（须为 100 的倍数）。"""

    def __init__(self, enc):
        super().__init__()
        self.conv1 = enc.conv2d1
        self.conv2 = enc.conv2d2
        self.conv3 = enc.conv2d3
        self.conv_out = enc.conv_out
        self.layers = enc.layers
        self.ln_post = enc.ln_post
        self.proj1 = enc.proj1
        self.proj2 = enc.proj2
        self.act = enc.act
        self.register_buffer(
            "pos", enc.positional_embedding.positional_embedding.clone())
        a = enc.layers[0].self_attn
        self.n_heads = a.num_heads
        self.head_dim = a.head_dim
        self.scaling = a.scaling

    def _window_mask(self, L, dtype):
        # 空实现 = 全注意力。
        #
        # 一开始按 `window_aftercnn = 104` 做了块对角 mask，结果数值对不上。
        # 回去翻官方 forward 才看清：`encoder_layer(hidden_states, cu_seqlens)`
        # **没有传 attention_mask**，而 cu_seqlens 只在 flash_attention_2 路径里
        # 起作用；默认 eager/sdpa 下 attention_mask=None，就是整段全注意力。
        # 也就是说窗口切分只是 FA2 的优化，不改数值。这里照默认路径来。
        return None

    def forward(self, mel):
        # mel: [1, n_mels, T]，T 动态
        T = mel.shape[-1]
        n = T // CHUNK_FRAMES
        x = mel.reshape(1, mel.shape[1], n, CHUNK_FRAMES)      # [1,128,n,100]
        x = x.permute(2, 0, 1, 3).reshape(n, 1, mel.shape[1], CHUNK_FRAMES)
        x = F.gelu(self.conv1(x))
        x = F.gelu(self.conv2(x))
        x = F.gelu(self.conv3(x))                              # [n,480,16,13]
        b, c, f, t = x.shape
        x = self.conv_out(x.permute(0, 3, 1, 2).reshape(b, t, c * f))  # [n,13,896]
        # 官方在这里用的是 `positional_embedding[:padded_embed.shape[1]]`，
        # 而 padded_embed 是「每个 chunk 一列」的 [n_chunk, 13, 896]，
        # 于是**每个 chunk 都复用同一套 pos[0:13]**，不是全局递增。
        # 训练就是这么训的，必须照抄，否则数值全错。
        x = x + self.pos[:t].unsqueeze(0).to(x.dtype)
        emb_dim = x.shape[-1]
        x = x.reshape(1, n * t, emb_dim)
        L = x.shape[1]

        mask = self._window_mask(L, x.dtype)  # None = 全注意力
        h = x
        for layer in self.layers:
            a = layer.self_attn
            res = h
            hn = layer.self_attn_layer_norm(h)
            q = a.q_proj(hn).view(1, L, self.n_heads, self.head_dim).transpose(1, 2)
            k = a.k_proj(hn).view(1, L, self.n_heads, self.head_dim).transpose(1, 2)
            v = a.v_proj(hn).view(1, L, self.n_heads, self.head_dim).transpose(1, 2)
            scores = q @ k.transpose(-1, -2) * self.scaling
            if mask is not None:
                scores = scores + mask
            attn = torch.softmax(scores, dim=-1)
            o = (attn @ v).transpose(1, 2).reshape(1, L, self.n_heads * self.head_dim)
            h = res + a.out_proj(o)

            res = h
            hn = layer.final_layer_norm(h)
            hn = layer.fc2(layer.activation_fn(layer.fc1(hn)))
            h = res + hn

        h = self.ln_post(h)
        h = self.proj1(h)
        h = self.act(h)
        return self.proj2(h)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--int8", action="store_true", help="同时导出 int8 量化版")
    ap.add_argument("--check", action="store_true", default=True)
    args = ap.parse_args()

    cfg = json.load(open(os.path.join(MODEL_DIR, "config.json"), encoding="utf-8"))
    print("[1/4] 加载 audio_tower 权重…")
    t0 = time.time()
    enc, acfg = load_audio_tower(cfg)
    print(f"      ok {time.time()-t0:.1f}s  d_model={acfg.d_model} layers={acfg.encoder_layers} "
          f"output_dim={acfg.output_dim} max_pos={acfg.max_source_positions}")

    dyn = _DynamicEncoder(enc).eval()

    print("[2/4] 对拍：动态 wrapper vs 官方 forward（3000 帧 = 30 秒）…")
    torch.manual_seed(0)
    mel = torch.randn(1, acfg.num_mel_bins, 3000) * 0.5
    # 官方 forward 吃 input_features=[n_mels, T]（内部 .T 之后按 T 维切块）。
    feats = mel[0]
    with torch.no_grad():
        ref = enc(input_features=feats,
                  feature_lens=torch.tensor([3000])).last_hidden_state
        got = dyn(mel)
    if ref.dim() == 2:
        ref = ref.unsqueeze(0)  # 官方输出去掉 batch 维，这里补回来好比较
    print(f"      官方 {tuple(ref.shape)}  动态 {tuple(got.shape)}")
    if ref.shape != got.shape:
        raise SystemExit("形状不一致")
    err = (ref - got).abs()
    print(f"      max|Δ|={err.max():.3e}  mean|Δ|={err.mean():.3e}  "
          f"ref_absmax={ref.abs().max():.3f}")
    if err.max() > 1e-2:
        raise SystemExit(f"数值对不上（max|Δ|={err.max():.3e}），先查 wrapper 再谈导出")

    print("[3/4] 导出动态 ONNX…")
    out_path = os.path.join(MODEL_DIR, "asr_encoder_dyn.onnx")
    t0 = time.time()
    with torch.no_grad():
        torch.onnx.export(
            dyn, (mel,), out_path,
            input_names=["mel"], output_names=["embeds"],
            dynamic_axes={"mel": {2: "T"}, "embeds": {1: "L"}},
            opset_version=17, do_constant_folding=True, dynamo=False,
        )
    print(f"      {out_path}  {os.path.getsize(out_path)/1048576:.0f}MB  "
          f"{time.time()-t0:.1f}s")

    print("[4/4] 验证动态性：不同帧数都能跑，且与 PyTorch 一致…")
    import onnxruntime as ort
    so = ort.SessionOptions()
    so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    sess = ort.InferenceSession(out_path, so, providers=["CPUExecutionProvider"])
    for frames in (400, 800, 1600, 3000):
        m = torch.randn(1, acfg.num_mel_bins, frames) * 0.5
        with torch.no_grad():
            r = dyn(m).numpy()
        g = sess.run(None, {"mel": m.numpy()})[0]
        d = abs(r - g).max()
        print(f"      T={frames:5d} -> L={g.shape[1]:4d}  max|Δ|={d:.3e}")

    if args.int8:
        print("[+] int8 量化…")
        from onnxruntime.quantization import QuantType, quantize_dynamic
        q_path = os.path.join(MODEL_DIR, "asr_encoder_dyn_int8.onnx")
        quantize_dynamic(out_path, q_path, weight_type=QuantType.QInt8,
                         per_channel=False, reduce_range=False)
        print(f"      {q_path}  {os.path.getsize(q_path)/1048576:.0f}MB")

    print("DONE")


if __name__ == "__main__":
    sys.exit(main())
