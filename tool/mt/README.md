# MT 4-bit 变体的生产链

把上架的 `mt.qwen3-0.6b` int8 包压成 int4，让 4 GB 机也能三引擎共存。

**为什么不是直接拿原始 Qwen3 权重去量化**：App 用的是 ALiBi/RoPE 预展开、KV
cache 外置的定制图，输入输出名字（`past_key_values.N.key`）是引擎按名字绑定的。
换一份来源不同的图，模型能跑，引擎绑不上。所以源头必须是**已经在跑的那份 int8
包**，只能反量化再压。

## 四步

```bash
# 0. 依赖：onnx / onnxruntime>=1.32 / onnx-ir / tokenizers / modelscope
#    凭证：~/.config/modelscope.env 里的 MODELSCOPE_API_TOKEN

python3 tool/mt/fetch_int8_pack.py --out /tmp/q4src          # 下 int8g 包（756 MB，校验 sha256）
python3 tool/mt/dequant_int8_to_fp32.py --src /tmp/q4src --out /tmp/q4   # → fp32 图 2.3 GB
python3 tool/mt/quantize_int4.py --src /tmp/q4 --out /tmp/q4            # → int4 504 MB
python3 tool/mt/compare_int8_int4.py --int8 /tmp/q4src/model_int8.onnx --int4 /tmp/q4/model_int4.onnx
python3 tool/mt/publish_int4.py --src /tmp/q4/pkg                        # 上传 + 回读校验
```

## 两个必须记住的坑

1. **per-channel scale 是按列（输入通道）的**，`[N]` 形状里 N == `w.shape[1]`。
   Qwen3-0.6B 有 56 个方阵权重（`o_proj` 1024×1024 等），`[N]` 同时等于
   `w.shape[0]`，一旦按行广播就会整体错位 —— 译文退化成
   `"but, but, but, but…"` 这种重复乱码，**图能跑、不报错**，只有看译文才发现。
2. **只看 logits 余弦会误判**。greedy 解码对前几个 token 极敏感，余弦 0.95 也可能
   在第 3 个 token 就分叉；反过来 0.77 也可能翻出同一句。判据必须是
   `compare_int8_int4.py` 那种「同 prompt、同分词器、贪心解码、逐句比译文」。

## 验收基线（12-09 实测）

| 源句 | int8 | int4 |
|---|---|---|
| 你明天下午三点有空吗？ | Have you any empty seats at your next meeting?（错） | Are you free for the afternoon after three?（对） |
| 请把会议纪要发我一份。 | Please send me the meeting minutes. | Please send me a meeting summary.（轻微退步） |
| 这个功能上线之前，我们要再测一轮稳定性。 | Before the feature is launched, we need to test it again for stability. | 与 int8 完全相同 |

内存（iPhone XS，phys_footprint）：MT 加载增量 int8 +697 / int4 **+357**，
ASR+MT 双驻留 1758 → **1459**，距崩溃线从 ~73 MB 变成 ~372 MB。
