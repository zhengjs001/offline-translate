"""验证 Qwen3-ASR 的 audio_tower 能否用 transformers 的 Qwen3OmniMoeAudioEncoder 直接加载。

背景：当前 venv 的 transformers 4.57.6 **没有** qwen3_asr 模块（自动加载会报
ImportError），但 Qwen3-ASR 的音频编码器就是 Qwen3-Omni 的 AuT encoder，
config.audio_config 的字段（d_model / encoder_layers / downsample_hidden_size /
n_window / max_source_positions）与 omni 完全对得上。

先只做「构造 + 加载权重 + key 是否一一对应」，通过再谈导出。
"""
import json
import struct
import sys

import torch

MODEL = r"D:/AI/models/qwen3-asr-0.6b"


def read_safetensors_keys(path):
    with open(path, "rb") as f:
        n = struct.unpack("<Q", f.read(8))[0]
        hdr = json.loads(f.read(n))
    hdr.pop("__metadata__", None)
    return hdr


def main():
    from transformers.models.qwen3_omni_moe.modeling_qwen3_omni_moe import (
        Qwen3OmniMoeAudioEncoder,
    )
    from transformers.models.qwen3_omni_moe.configuration_qwen3_omni_moe import (
        Qwen3OmniMoeAudioEncoderConfig,
    )

    cfg = json.load(open(f"{MODEL}/config.json", encoding="utf-8"))
    acfg_dict = cfg["thinker_config"]["audio_config"]
    print("audio_config model_type:", acfg_dict.get("model_type"))
    acfg = Qwen3OmniMoeAudioEncoderConfig(**acfg_dict)
    print("构造 encoder config 成功: d_model=%s layers=%s heads=%s" % (
        acfg.d_model, acfg.encoder_layers, acfg.encoder_attention_heads))

    model = Qwen3OmniMoeAudioEncoder(acfg)
    n_params = sum(p.numel() for p in model.parameters())
    print("参数数: %.1fM" % (n_params / 1e6))

    hdr = read_safetensors_keys(f"{MODEL}/model.safetensors")
    tower = [k for k in hdr if k.startswith("thinker.audio_tower.")]
    print("权重里 audio_tower 张量数:", len(tower))

    # 去掉 thinker.audio_tower. 前缀
    want = {k[len("thinker.audio_tower."):]: hdr[k]["shape"] for k in tower}
    have = {k: list(v.shape) for k, v in model.state_dict().items()}

    only_want = sorted(set(want) - set(have))
    only_have = sorted(set(have) - set(want))
    shape_mismatch = [(k, want[k], have[k]) for k in sorted(set(want) & set(have))
                      if list(want[k]) != have[k]]

    print("只在权重里:", len(only_want), only_want[:5])
    print("只在模型里:", len(only_have), only_have[:5])
    print("形状不一致:", len(shape_mismatch), shape_mismatch[:5])
    if not only_want and not only_have and not shape_mismatch:
        print("OK 完全对应，可以直接加载导出")
        return 0
    print("FAIL 结构不一致，需要另找实现")
    return 1


if __name__ == "__main__":
    sys.exit(main())
