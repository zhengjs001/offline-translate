# 译了么（offline_translate）

独立离线翻译 APP，主目录新建工程（决策 #2，**不复用 `lixianFy APP_Bak/flutter_app`**）。

- 包名：`com.kunjing.yileme`（2026-11-30 由 `com.kunjing.offline_translate` 改；Dart 包名仍为 `offline_translate`，仅内部标识）
- 展示名：译了么（2026-11-30 由「离线翻译」更名）
- 一期范围：12 屏 UI 对齐 + 白噪音真实出声（W12 前移）；翻译相关引擎全为桩
- 二期范围：两条管线、资源包真实下载、原生推理、蓝牙、真机验证与上架
- 范围 / 分期见 `../产品需求/doc/04-开发方案.md`；技术规格见 `../产品需求/doc/03-技术方案.md`

## 环境

- Flutter 3.47.5 / Dart 3.13.4（本机 SDK 在 `D:\flutter\bin`）
- 依赖从腾讯云 Flutter 镜像拉取
- Windows 上构建插件需开启开发者模式（symlink 支持）

## 依赖基线（W2 已核实）

| 依赖 | 用途 | 说明 |
| --- | --- | --- |
| `flutter_localizations` | 中英 i18n 委托 | SDK 依赖 |
| `shared_preferences` | 设置 / 历史 / 下载任务持久化 | 一期桩 |
| `audioplayers` | W12 白噪音 10 场景播放（R9） | 本地合成 PCM / 音频资源，不依赖蓝牙；具体合成方式在 W12 定 |
| `flutter_lints` | 静态分析 | dev |

### R5 结论：回退标准 Material 组件库

备份工程使用 `material_ui ^1.11.1`（来自 `pub.flutter-io.cn`）并要求 Dart ^3.14.0，理由是该 SDK 环境的 Material 组件替换包。**本机 Flutter 3.47.5 / Dart 3.13.4 实测标准 `package:flutter/material.dart` 可正常解析，`flutter analyze` 零问题**（2026-11-30 W2）。因此本工程**不引入 `material_ui`，统一使用标准 `flutter/material.dart`**。若后续切换 SDK 出现 Material 组件缺失，再按 03 §13.8 重新评估。

## 目录结构

```
lib/
├── main.dart              入口
├── app/                   app 根组件、13 路由表、浅深主题
├── core/                  languages / text_utils / device_tier / l10n
├── domain/                feature_gate / language_catalog / pipeline_a / pipeline_b（W4）
├── engine/                四引擎抽象 + native_bridge + manifest_repository + 下载器（W4）
├── data/                  模型 + 仓库（W4）
├── state/                 settings / bt / noise / conversation 控制器（W4）
└── features/              12 屏 + shell + shared（W3 还原）
assets/
├── index/stable.json      App 内置 index（一期桩，双平台 sources 待补）
└── sample/manifest.json   一期样例包清单（manifest 驱动）
```

## 当前状态（W2 完成，2026-11-30）

- 工程可启动、路由表 13 路由就位、浅深主题 + 中英 i18n 骨架已建
- 12 屏为占位骨架，W3 按 `高保真原型.html` 还原
- 资源包读内置 index 样例；不发起网络请求；CDN 不兜底
- 内置 index 中 `PENDING_MODELSCOPE_REPO` / `PENDING_HF_REPO` 待平台账号确认后替换（03 §7.5.6）

## 常用命令

```bash
D:/flutter/bin/flutter analyze
D:/flutter/bin/flutter test
D:/flutter/bin/flutter run
```
