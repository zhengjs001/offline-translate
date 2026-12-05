# Supertonic-3 多语种 TTS 资源包 fp16 压缩方案

> 译了么 App · 语音合成资源包专项 · 2026-12-05

## 一、结论

把 Supertonic-3 资源包由 fp32 权重改为 fp16，整包从 **401.3 MB 降到约 203 MB**（净减约 198 MB，降幅 49%），其中四个模型本身由 398.0 MB 降到 200.0 MB。音质经频谱指标与人耳听辨双重复核无差异，**Dart 侧推理代码一行不改**。

**不做 lzma / xz 压缩** —— 体积收益来自精度选择，不是压缩层。

## 二、现状与瓶颈

资源包 1.0.0 共 **17 个文件**、合计 401,276,744 字节：

| 组成 | 数量 | 体积 |
|---|---|---|
| onnx 模型 | 4 | 398.0 MB |
| `tts.json` + `unicode_indexer.json` | 2 | < 0.1 MB |
| `voice_styles/*.json`（F1–F5、M1–M5） | 10 | 2.8 MB |
| `manifest.json` | 1 | 3 KB |

对四个 onnx 做过初始化器审计：446 + 103 个权重张量内容**全部互不相同**，Constant 张量 0 MB，非权重部分合计仅 0.8 MB。包里不存在任何结构性冗余（没有重复副本、没有别名共享），任何无损压缩都只能去动 fp32 尾数低位里那点残存规律。

对用户而言，401 MB 是首次使用的最大门槛：按移动网络常态速度下载要数分钟以上，而且加载后权重常驻内存，直接挤占低端机的可用堆。这也是本轮选择「换精度」而不是「加压缩」的根本原因 —— 前者同时减磁盘与内存，后者只减流量。

## 三、方案对比

| 方案 | 包体 | 收益 | 质量 | 代价 |
|---|---|---|---|---|
| xz 直压（preset 9） | 369.4 MB | −8% | 逐字节相同 | 端侧多 20–50 s 解压 |
| xz -9e 极限 | 369.4 MB | 同 preset 9 | 逐字节相同 | 输出一字节不差，无额外收益 |
| fp32 拆 4 个字节面再压 | 约 337 MB | −16% | 无损 | 需自写解码器，瞬时内存约 740 MB |
| **fp16（采用）** | **约 203 MB** | **−49%** | 谱差小于 0.08 dB，听感无差异 | 一轮真机验证 |
| int8 | 约 150 MB | −62% | 风险高 | 8 步 flow 误差累积 + 44.1 kHz 解码器 |

## 四、为什么不做 lzma

实测 xz 的 `-9e` 与 `-9` 输出**一个字节都不差**，说明已经压到这份数据的熵底：fp32 权重尾数低位本身接近随机，各字节面压缩率都在 81%–88%，再调字典与匹配深度都压不动。字节面拆分能把压缩率提到 84.8%，但 `archive` 的 `XZDecoder` 只接受一次性内存缓冲，337 MB 压缩流加 400 MB 还原结果，峰值约 **740 MB 瞬时占用** —— 比省下的 64 MB 危险得多。

改成 fp16 后权重熵更低，压缩收益预计只剩 3%–5%，却仍要付 20–50 s 解压和一次额外的内存峰值。因此这个包的正确路线是换精度，而不是加压缩层。无 `.xz` 文件也意味着 `PackageUnpacker` 完全不介入，下载完成即可用，少一条可能失败的链路。

## 五、fp16 实测数据

| 模型 | 体积（fp32 → fp16） | ORT 加载 | 输出 SNR |
|---|---|---|---|
| `text_encoder` | 36.4 → 18.6 MB | 通过 | 58.2 dB |
| `duration_predictor` | 3.7 → 2.1 MB | 通过 | 无损 |
| `vector_estimator` | 256.5 → 128.5 MB | 通过 | 44.8 dB |
| `vocoder` | 101.4 → 50.8 MB | 通过 | 49.3 dB |

端到端（英 / 日 / 韩 / 西四语种，同句同种子）：1/3 倍频程谱差中位 **0.01–0.03 dB**、最大 **0.08 dB**，相关系数 0.995–0.9999，最大单样本跳变 0.083 与 fp32 完全一致，无咔嗒声。谱差远低于人耳约 1 dB 的分辨率；人耳 A/B 复核结论同样是听不出区别。

### 两条必须记录的工程约束

1. **转换器只能用 `onnxruntime.transformers.float16`。** `onnxconverter-common` 转出的 `vector_estimator` 是坏图，ORT 直接拒绝加载；清 `value_info` 或改 `Cast` 只会把错误推到下一个节点。
2. **不可用波形 SNR 判音质。** 8 步 flow 对权重微扰敏感，会产生轨迹分叉，局部 SNR 只有 11–30 dB，但频谱与电平完全一致。判据是频谱差加人耳，不是波形相似度。

## 六、实施步骤

| # | 动作 | 具体内容 |
|---|---|---|
| 1 | 转换 | 新建 `tool/tts/convert_supertonic_fp16.py`，读 1.0.0 写 1.1.0；每个模型转换后自检：建 session、与 fp32 对拍 SNR、记录 sha256 |
| 2 | 打包 | 新建 `tool/tts/pack_supertonic_pkg.py`（现有 `pack_tts_pkg.py` 是 Kokoro 单模型专用，不通用），16 个资源文件写 manifest，不做 xz |
| 3 | 索引 | `assets/index/stable.json`：version 1.0.0→1.1.0、variant fp32→fp16、totalBytes 更新、tag `tts-v1.4.0`、manifest 路径同步 |
| 4 | 文案 | `app_state.dart` 的 383、`app_strings.dart` 的 `res.ttsMulti.m2`（中英）、`tts_multi_pkg_test.dart` 的 tag 与 totalBytes；重跑 golden `resources.png` |
| 5 | 真机 | `tool/tts_device_bench.dart` 增 Supertonic 分支（现仅 Kokoro），四语种各 3 句，记录加载耗时、每句 RTF、峰值 RSS、NaN；通过后走 build-guard 出包 |

下载与校验链路无需改动：无 `.xz` 故 `PackageUnpacker` 不介入，`ModelDownloader` 按 manifest 逐文件校验 sha256。文件名、目录结构与 IO 类型（`keep_io_types`，输入输出仍为 fp32）全部保持不变，`SupertonicTtsEngine` 原样读取 —— 这次改动不触碰任何推理逻辑。

## 七、制品存放位置（魔搭）

fp16 包**不覆盖 1.0.0**，作为新版本与旧包并存：

| 项 | 值 |
|---|---|
| 仓库 | `zhengjs008/yileme-tts`（model 类型，可匿名 resolve） |
| tag | **`tts-v1.4.0`**（新建；`tts-v1.0.0` 保留 fp32 旧包供回退） |
| 目录 | `packages/tts/supertonic-3/1.1.0/` |
| 内容 | 17 个文件：`onnx/` 下 4 个 fp16 模型 + `tts.json` + `unicode_indexer.json`；`voice_styles/` 下 10 个音色 json；`manifest.json` |
| manifest 直链 | `https://www.modelscope.cn/models/zhengjs008/yileme-tts/resolve/tts-v1.4.0/packages/tts/supertonic-3/1.1.0/manifest.json` |

tag 的语义是「本批次变更的那几个包」，不是整仓快照（实测：`tts-v1.0.0` 下只有 supertonic，`tts-v1.2.0`/`tts-v1.3.0` 下只有 kokoro，asr 走 master），因此只传这一个目录即可：

```bash
modelscope upload zhengjs008/yileme-tts \
  ".mirror_staging/packages/tts/supertonic-3/1.1.0" \
  "packages/tts/supertonic-3/1.1.0" \
  --repo-type model --revision tts-v1.4.0
```

不要用 `mirror_models.py upload`：它推整个 `staging/packages`，会把 1.0.0 的 401 MB 旧包一起重传。上传后三项校验：manifest 里的 sha256 与本地一致；对 `vector_estimator.onnx`（128.5 MB）发 Range 请求应返回 206；最后才改 `stable.json` 的 version / tag / totalBytes / variant 四个字段。

目录名跟 1.0.0 对齐，用 `supertonic-3`（不带 `tts.` 前缀）。kokoro 的 `tts.kokoro-zh` 是历史命名，保持不动 —— 改名会让已安装用户的请求 404。

## 八、工作量与排期

单人执行一天内可走完：

- 转换脚本编写与跑批：约 1 小时（含四个模型的对拍自检）
- 打包脚本：约 30 分钟
- 索引与文案改动：约 30 分钟
- 真机 bench 与出包：2–3 小时（取决于设备可用性）
- 真机出现退化时的降级验证与重新出包：再加约 2 小时

## 九、验收标准

- [ ] 整包落在 202–204 MB 区间
- [ ] 加载耗时不超过 fp32 的 1.2 倍，RTF 劣化不超过 10%
- [ ] 峰值内存相对 fp32 明显下降（权重 398 → 200 MB）
- [ ] 四语种跑批无 NaN、无咔嗒声
- [ ] `flutter analyze` 0 issue，全部测试通过

## 十、风险与回退

唯一未知项是 **ORT 1.28 在 Android ARM64 上对 fp16 的原生 kernel 覆盖度**。PC x86 实测 94 → 98 ms 基本持平，ARM 的 MLAS 有 fp16 Conv，但 rotary / attention 中个别算子可能需要来回 cast 而变慢，因此真机 RTF 与峰值内存必须实测，不能只看 PC 数据。

| 层级 | 动作 | 结果 |
|---|---|---|
| 一级退路 | 仅 `vocoder` 保留 fp32（直接产波形，最保守），其余三个 fp16 | 约 253 MB |
| 二级退路 | `stable.json` 改回 1.0.0 | 恢复 401 MB，十分钟完成，旧包持续在线 |

默认执行全量 fp16（听感已通过），真机翻车再按上表降级 —— 降级只改一个开关。`minDeviceRamMb` 维持 5000 不动，不因体积下降就在未实测机型上放松门槛。
