import 'dart:async';

import 'package:flutter/material.dart';

import '../api/kunjingai_platform.dart';
import '../app/routes.dart';
import '../features/page_table.dart';
import '../features/shared/proto_dialogs.dart';
import '../features/shared/proto_widgets.dart';
import 'app_state.dart';
import 'l10n/app_strings.dart';

/// W4 统一导航守卫，1:1 复刻原型 go(id) 的校验顺序：
///   1) 设备门控（仅同声听译 / 面对面）→ 拦截弹窗「去连接」
///   2) 资源门控（听译 / 面对面 / 拍照 / 文字）→ 拦截弹窗「去下载」
///   3) 未保存确认（从翻译页离开到非翻译页）→ 保存确认弹窗
/// 一期状态源为桩，默认未连接 / 未下载。
///
/// 注意：曾经这里还有一条「资源下载中禁止离开资源页」。已按需求删除 ——
/// 用户要的是「返回可以返回，下载在后台继续」，改为由前台服务保活 + 通知栏
/// 承载进度（见 `AppState._pushNotice`）。
class AppNav {
  /// 需蓝牙外设的屏幕（原型 DEV_REQUIRED）。
  static const devRequired = {AppRoutes.listen, AppRoutes.face};

  /// 需离线资源的屏幕（原型 RES_REQUIRED）。
  static const resRequired = {AppRoutes.listen, AppRoutes.face, AppRoutes.camera, AppRoutes.text};

  /// 各屏幕真正依赖的资源包（W8 收口）。
  ///
  /// 听译 / 面对面依赖 asr + tts 包；文字 / 拍照翻译依赖的是**翻译引擎**，
  /// 不依赖 asr/tts 包，故留空集合——引擎可用性由页面探测（ML Kit 无 GMS 时
  /// 会明确提示），不能在这里按「全部包 done」卡住，否则真机永久不可达。
  static const Map<String, Set<String>> resNeeds = {
    AppRoutes.listen: {'asr', 'tts'},
    AppRoutes.face: {'asr', 'tts'},
    AppRoutes.text: <String>{},
    AppRoutes.camera: <String>{},
  };

  /// 翻译类屏幕（原型 TRANSLATE，用于未保存确认）。
  static const translate = {AppRoutes.listen, AppRoutes.face, AppRoutes.camera, AppRoutes.text};

  /// 未保存内容注册：路由 → 是否有未保存内容。
  static final Map<String, bool Function()> _unsaved = {};
  /// 保存成功后通知页面清除未保存标记。
  static final Map<String, VoidCallback> _onSaved = {};
  /// 页面自定义保存逻辑（二期 W7：保存真实原文/译文，而非桩内容）。
  ///
  /// 用 Future 是因为拍照页落盘原图要真实 IO；同步回调会让「保存」
  /// 在写盘完成前就跳走，历史里留下一条空图记录。
  static final Map<String, Future<void> Function()> _savers = {};

  /// 由翻译页在 initState 注册、dispose 注销。
  /// [onSave] 提供时，离开保存走页面自己的真实内容（覆盖默认桩保存）。
  static void registerUnsaved(
    String route,
    bool Function() probe, {
    VoidCallback? onSaved,
    Future<void> Function()? onSave,
  }) {
    _unsaved[route] = probe;
    if (onSaved != null) _onSaved[route] = onSaved;
    if (onSave != null) _savers[route] = onSave;
  }

  static void unregisterUnsaved(String route) {
    _unsaved.remove(route);
    _onSaved.remove(route);
    _savers.remove(route);
  }

  static bool _hasUnsaved(String route) => _unsaved[route]?.call() ?? false;

  /// 统一跳转。返回 true 表示实际发生了导航。
  static Future<bool> go(
    BuildContext context,
    String target, {
    bool replacement = false,
    bool skipSaveConfirm = false,
  }) async {
    // 平台门控：一期仅 Android（见 `KunjingAiPlatform` 的说明）。
    // 客户把包加进 iOS 工程时，这里挡住所有 SDK 内跳转 —— 否则一进页面就是
    // `MissingPluginException`（四个原生通道 iOS 侧一个都没有）。
    if (!KunjingAiPlatform.isSupported) {
      showProtoToast(context, context.t('toast.androidOnly'));
      return false;
    }

    final state = AppScope.of(context);
    final navigator = Navigator.of(context);
    final current = ModalRoute.of(context)?.settings.name ?? AppRoutes.home;

    // 1) 设备门控：**已删除**。
    //
    // 原来 listen / face 要求「先连上蓝牙外设」，理由是麦克风常开时外放会被自己
    // 的麦克风录进下一句。但那是译了么自家 App 的取舍，不能当 SDK 的前置条件：
    //   * 客户 App 可能根本没有外设端口（`state.device == null`），门控会把这两页
    //     变成永久不可达 —— 功能直接消失，比串音严重得多；
    //   * 真正要判的是「有没有外接音频」，而那个判断已经下沉到页面里按需做
    //     （`hasExternalAudio()`，见 ListenPage._speakIfWired），不是导航层的职责。
    // 对外接设备有要求时由页面提示用户戴耳机，不在门控处直接拦死。

    // 3) 资源门控：只校验该屏真正依赖的包（TC-GD-02/03）
    final needs = resNeeds[target] ?? const <String>{};
    if (resRequired.contains(target) && !state.packagesReady(needs)) {
      final action = await showGateDialog(
        context,
        icon: 'download',
        title: context.t('gd.resTitle2'),
        subtitle: context.t('gd.resSub2'),
        okText: context.t('gd.download'),
        result: 'download',
      );
      if (action == 'download' && context.mounted) {
        state.markEnteredResViaGate();
        state.batchDownload();
        showProtoToast(context, context.t('toast.downloading'));
        await _push(navigator, AppRoutes.resources, replacement: true);
      }
      return false;
    }

    // 4) 未保存确认（TC-TX-06）
    if (!skipSaveConfirm && translate.contains(current) && !translate.contains(target) && _hasUnsaved(current)) {
      final save = await showSaveConfirm(context);
      if (save == null) return false; // 点遮罩放弃离开
      if (save == true && context.mounted) {
        final custom = _savers[current];
        if (custom != null) {
          await custom();
        } else {
          _saveCurrent(context, state, current);
        }
        _onSaved[current]?.call();
        if (!context.mounted) return false;
        showProtoToast(context, context.t('toast.savedHist'));
      }
    }

    await _push(navigator, target, replacement: replacement);
    return true;
  }

  /// 替换当前页（同意页 → 首页、完成弹窗 → 首页）。
  ///
  /// 走 [_push] 而不是 `pushReplacementNamed`：客户没配路由表时后者直接抛异常。
  static Future<void> replace(BuildContext context, String target) async {
    if (!KunjingAiPlatform.isSupported) {
      showProtoToast(context, context.t('toast.androidOnly'));
      return;
    }
    await _push(Navigator.of(context), target, replacement: true);
  }

  /// 清栈并落到指定页（清空数据后回到同意页）。
  ///
  /// 与 [replace] 的区别：这里要**丢掉整条栈**，否则首页 / 资源页还留着刚才的
  /// 内存状态，用户看到的不是「重新打开 App」。
  static Future<void> resetTo(BuildContext context, String target) async {
    if (!KunjingAiPlatform.isSupported) {
      showProtoToast(context, context.t('toast.androidOnly'));
      return;
    }
    final navigator = Navigator.of(context);
    final page = kunjingAiPageOf(target);
    if (page == null) {
      await navigator.pushNamedAndRemoveUntil(target, (route) => false);
      return;
    }
    await navigator.pushAndRemoveUntil(
      InstantPageRoute<void>(page: page, settings: RouteSettings(name: target)),
      (route) => false,
    );
  }

  /// 实际推页：优先用 SDK 自带的页面表直接构造，表里没有才走宿主的命名路由。
  ///
  /// 为什么不是一律 `pushNamed`：那样客户必须自己在 MaterialApp 上配
  /// `onGenerateRoute`，漏配就会在点第一个格子时抛
  /// 「Could not find a generator for route」—— 又一个「漏了才崩」的坑。
  ///
  /// settings.name 必须显式带上 target：`ModalRoute.of(context).settings.name`
  /// 是上面「当前在哪一页」的判据，缺了它未保存确认和门控全都会失灵。
  static Future<void> _push(
    NavigatorState navigator,
    String target, {
    bool replacement = false,
  }) async {
    final page = kunjingAiPageOf(target);
    if (page == null) {
      // 宿主自定义页（带参数的详情、登录墙等）走它自己的命名路由。
      if (replacement) {
        await navigator.pushReplacementNamed(target);
      } else {
        await navigator.pushNamed(target);
      }
      return;
    }
    final route = InstantPageRoute<void>(
      page: page,
      settings: RouteSettings(name: target),
    );
    if (replacement) {
      await navigator.pushReplacement(route);
    } else {
      await navigator.push(route);
    }
  }

  /// 保存当前翻译页内容到历史（桩：按路由生成对应条目）。
  static void _saveCurrent(BuildContext context, AppState state, String route) {
    final now = _now();
    switch (route) {
      case AppRoutes.text:
        state.addHistory(HistoryEntry(
          type: '文字翻译',
          summary: '文字翻译 · 中文→English',
          meta: '1 句 · $now',
          src: '你好，很高兴认识你。',
          mt: 'Hello, nice to meet you.',
          key: 'text-$now',
        ));
      case AppRoutes.listen:
        state.addHistory(HistoryEntry(
          type: '同声听译',
          summary: '同声听译 · 中文→English',
          meta: '3 句 · $now',
          src: '你好，很高兴认识你',
          mt: 'Hello, nice to meet you.',
          key: 'listen-$now',
        ));
      case AppRoutes.face:
        state.addHistory(HistoryEntry(
          type: '面对面',
          summary: '面对面 · 中文→English',
          meta: '4 句 · $now',
          src: '你好，请问卫生间在哪里？',
          mt: 'Hello, where is the restroom?',
          key: 'face-$now',
        ));
      case AppRoutes.camera:
        state.addHistory(HistoryEntry(
          type: '拍照翻译',
          summary: '拍照翻译 · 中文→English',
          meta: '2 句 · $now',
          src: 'No Smoking',
          mt: '禁止吸烟',
          key: 'camera-$now',
        ));
    }
  }

  static String _now() {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    // 原型 L2351-2354 历史时间只显示 HH:MM。
    return '${two(n.hour)}:${two(n.minute)}';
  }
}
