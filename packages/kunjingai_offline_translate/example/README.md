# example —— 空壳客户工程

这个目录不是 Demo App，也**不是**给人看的样例。它是一个**可执行的证据**：

> 一个只有一条 `path:` 依赖 + 一个 70 行 `main.dart` 的空壳 Flutter 工程，
> 能不能编过、能不能跑起来。
>
> （`main.dart` 比最初多了几行：多了个 AppBar 按钮，进 `demo_panel.dart` 的
> **品牌调节面板 / 自检页**。那部分是 demo 附加件，客户的 App **不需要**它 ——
> 集成必需的仍然只有「加依赖 + initialize + wrap + 摆六宫格」那四步。）

能，就说明 SDK 的「零配置集成」不是嘴上说的。它替客户提前踩了这些坑：

| 客户本该操心的事 | 这里怎么做的 |
|---|---|
| 往 `AndroidManifest.xml` 抄权限 | 一行没写，11 条来自 AAR 合并 |
| 声明两个前台服务 | 没写，AAR 自带 |
| 配 `onGenerateRoute` | 没配，SDK 自带页面表 `kunjingAiPageOf` |
| 声明 `text-recognition-chinese` / sherpa jar | 没写，`dependencies {}` 是空的 |
| 配 R8 keep 规则 | 没配，`consumer-rules.pro` 随 AAR 下发 |
| 注入 `AppScope` | 没用 `wrap()` 也验证过（回落全局运行时，不崩） |

## 右上角那个 tune 按钮是什么

`lib/demo_panel.dart`（demo 附加件，客户不需要）：

- **品牌调节**：主色 6 个候选 / 字号刻度 0.8~1.5 / 六宫格列数 2~4、单卡高 64~180、
  间距 0~32、圆角 0~24。每拖一下都真的写进 SDK 的全局配置，下面的预览与真实页面同步
  —— 不是另画一个假预览。
- **自检**：一键调 `KunjingAiTranslateKit.diagnostics()`，JSON 原样展示 + 复制。
  报障时客户截这一屏就能定位大半问题。

谈外观、排障都靠它；想验证「零配置集成」则完全不需要打开它。

## 怎么跑

```bash
cd packages/kunjingai_offline_translate/example
flutter pub get
flutter build apk --release --split-per-abi
```

产物在 `build/app/outputs/flutter-apk/`。

> 本机（Windows + 多模块）如果报 `Could not close incremental caches ... .tab`，
> 是 `android/gradle.properties` 里的 `kotlin.incremental=false` / `org.gradle.parallel=false`
> 在起作用；这四条配置是**本机环境兜底**，客户不必抄。

## 出包后该验什么

别只看 `BUILD SUCCESSFUL` 和体积（本机遇到过「缓存把半成品原样还原」，
产物 177 个条目且没有 `AndroidManifest.xml`）：

```bash
python - <<'EOF'
import zipfile
z = zipfile.ZipFile('build/app/outputs/flutter-apk/app-arm64-v8a-release.apk')
n = z.namelist()
print('条目', len(n), '| 有清单', 'AndroidManifest.xml' in n)
print('包内资源', len([x for x in n if '/packages/kunjingai_offline_translate/' in x]))
EOF

aapt2 dump permissions build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
aapt2 dump xmltree --file AndroidManifest.xml build/app/outputs/flutter-apk/app-arm64-v8a-release.apk | grep offlinetranslate
```

`mapping.txt` 存在 = R8 确实开了；dex 里 `kunjingai/system|bg|mic|melo` 与
`OfflineTtsModelConfig`、`ai/onnxruntime` 未被改名 = keep 规则生效。

## 体积

同一份代码、只差 `android/app/build.gradle.kts` 里 `packaging { jniLibs { useLegacyPackaging = true } }` 一处：

| 配置 | arm64 体积 |
|---|---|
| 模板默认（**未**配 `useLegacyPackaging`） | **101.8 MB** |
| 配了（**本工程现在的默认状态**） | **43.0 MB**（45,125,326 字节，2026-12-06 实测） |

本工程**默认就是开着的**：这是「照抄就能用」的样板，漏了它客户第一句话就是
「你们的 SDK 让我的包翻倍」。想复现 101.8 MB 那个数，把 `app/build.gradle.kts` 里
那四行 `packaging { … }` 注释掉再 build —— 交付说明里两个数都写了，别只报小的那个。

开了之后 `.so` 压缩进 APK、安装时解压：**APK 变小、安装后占用略增**。谈客户要讲清利弊。
