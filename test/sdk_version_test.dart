import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kunjingai_offline_translate/kunjingai_offline_translate.dart';

/// SDK 版本号有两个落点，必须一致：
///   * `packages/kunjingai_offline_translate/pubspec.yaml` 的 `version`
///   * `KunjingAiTranslateKit.version`（客户在 `diagnostics()` 与报障里看到的就是它）
///
/// 为什么不引入 build_runner 自动生成：为了一个字符串常量把整个 SDK 的构建
/// 链路加一步代码生成不划算。改成一条单测守住 —— 改一处忘另一处会直接红，
/// 而不是等客户报障时发现「他说 0.1.0、你说 0.1.1」。
void main() {
  test('Kit.version 与 pubspec.yaml 的 version 一致', () {
    final pub = File('packages/kunjingai_offline_translate/pubspec.yaml').readAsStringSync();
    final m = RegExp(r'^version:\s*(\S+)', multiLine: true).firstMatch(pub);
    expect(m, isNotNull, reason: 'pubspec.yaml 里找不到 version 行');
    expect(
      KunjingAiTranslateKit.version,
      m!.group(1),
      reason: 'pubspec=${m.group(1)} 与 Kit.version=${KunjingAiTranslateKit.version} 不一致',
    );
  });

  test('版本号是 x.y.z 形式且不带 +build', () {
    // 客户拿 `diagnostics()` 的 sdkVersion 去对交付 zip 的名字；带 +build
    // 会让 `0.1.1+2` 这种串进日志，人一看就分不清是哪次交付。
    expect(RegExp(r'^\d+\.\d+\.\d+$').hasMatch(KunjingAiTranslateKit.version), isTrue,
        reason: '当前是 ${KunjingAiTranslateKit.version}');
  });
}
