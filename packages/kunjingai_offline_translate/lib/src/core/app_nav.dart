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
///   1) 设备门控（仅同传听译 / 面对面）→ 拦截弹窗「去连接」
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

  /// 各屏幕真正依赖的资源包（2026-12-10 收口：四页全加 mt1）。
  ///
  /// 方案 14 起 MT 统一为 Qwen3-0.6B 单整包 `mt1`，四页翻译都依赖它。
  /// 历史坑：文字 / 拍照曾是空集——ML Kit 时代按语种模型、不依赖整包，
  /// 但统一到 Qwen3 整包后没跟着改，导致 MT 下载到 2% 仍能进文字页、
  /// 点「翻译」时引擎加载卡住。现在四页都把 mt1 计入门控（见 15 号文档）。
  ///
  /// tts 依赖按平台区分，见 [needsFor]：iOS 走系统发音人、不计 tts 包。
  static const Map<String, Set<String>> resNeeds = {
    AppRoutes.listen: {'asr', 'tts', 'mt1'},
    AppRoutes.face: {'asr', 'tts', 'mt1'},
    AppRoutes.text: {'mt1', 'tts'},
    AppRoutes.camera: {'mt1'},
  };

  /// 该屏本次实际要校验的包集合（iOS 剔除 tts）。
  ///
  /// iOS 第一层 TTS 路由就命中系统发音人 AVSpeechSynthesizer（`kIosPreferSystemVoice`），
  /// 不下载、也不需要 `tts` 神经包。若照搬 resNeeds 里的 tts，iOS 用户会被永久
  /// 拦在门外——本机根本没有这个包的下载入口。Android 保留 tts 依赖。
  /// 平台判定走 KunjingAiPlatform.isIOS（可测试注入、兼容 web 预览）。
  static Set<String> needsFor(String target) {
    final needs = resNeeds[target] ?? const <String>{};
    if (KunjingAiPlatform.isIOS) {
      return needs.where((id) => id != 'tts').toSet();
    }
    return needs;
  }

  /// 这组依赖里当前还没 done 的包（按状态表，顺序稳定：asr / tts / mt1）。
  static Set<String> missingPkgs(AppState state, Set<String> needs) {
    const order = ['asr', 'tts', 'mt1'];
    return order.where((id) => needs.contains(id) && state.status(id) != PkgStatus.done).toSet();
  }

  /// 翻译类屏幕（原型 TRANSLATE，用于未保存确认）。
  static const translate = {AppRoutes.listen, AppRoutes.face, AppRoutes.camera, AppRoutes.text};

  /// 走「从右往左进 / 返回从左往右退」转场的目标页（二/三级页面）。
  ///
  /// 首页（含底栏 Tab 平级切换）与 `replacement == true` 的替换（完成弹窗回首页、
  /// 重置清栈）不在此列，继续用零时长 [InstantPageRoute] —— 否则切 Tab 也会
  /// 像进入下一级页面。
  static const slideTargets = {
    AppRoutes.listen,
    AppRoutes.face,
    AppRoutes.text,
    AppRoutes.camera,
    AppRoutes.resources,
    AppRoutes.history,
    AppRoutes.historyDetail,
  };

  /// 未保存内容注册：路由 → 是否有未保存内容。
  static final Map<String, bool Function()> _unsaved = {};
  /// 保存成功后通知页面清除未保存标记。
  static final Map<String, VoidCallback> _onSaved = {};
  /// 页面自定义保存逻辑（二期 W7：保存真实原文/译文，而非桩内容）。
  ///
  /// 用 Future 是因为拍照页落盘原图要真实 IO；同步回调会让「保存」
  /// 在写盘完成前就跳走，历史里留下一条空图记录。
  static final Map<String, Future<void> Function()> _savers = {};
  /// 页面自己的「离开前收尾」（停麦克风 / 停播报 / 放相机）。
  ///
  /// 宿主从 SDK 外面调 [closeActive] 时（客户的「退出离线翻译」按钮），
  /// 只有页面知道自己在录什么、播什么，所以收尾必须由页面登记进来。
  static final Map<String, Future<void> Function()> _leavers = {};

  /// 当前**存活**的翻译页路由，栈序（后进在前）。
  ///
  /// 这是「现在在哪一页」的**唯一可靠判据**。原来用
  /// `ModalRoute.of(context)?.settings.name`，但客户自己
  /// `Navigator.push(MaterialPageRoute(builder: (_) => KunjingAiTextPage()))`
  /// 时那条路由的 `settings.name` 是 null —— 判成「在首页」，
  /// 未保存确认于是**永不出现**，用户手一滑译文就没了。
  ///
  /// 页面在自己 `initState` 里登记（本来就要登记未保存判据），dispose 注销，
  /// 谁也不用关心宿主怎么 push 的。
  static final List<String> _alive = [];

  /// 由翻译页在 initState 注册、dispose 注销。
  /// [onSave] 提供时，离开保存走页面自己的真实内容（覆盖默认桩保存）。
  /// [onLeave] 是**不带导航**的收尾动作，供 [closeActive] 调用。
  static void registerUnsaved(
    String route,
    bool Function() probe, {
    VoidCallback? onSaved,
    Future<void> Function()? onSave,
    Future<void> Function()? onLeave,
  }) {
    _unsaved[route] = probe;
    if (onSaved != null) _onSaved[route] = onSaved;
    if (onSave != null) _savers[route] = onSave;
    if (onLeave != null) _leavers[route] = onLeave;
    // 重复登记（同一路由 push 了两层）时挪到栈顶，而不是留一份重复项。
    _alive.remove(route);
    _alive.add(route);
  }

  static void unregisterUnsaved(String route) {
    _unsaved.remove(route);
    _onSaved.remove(route);
    _savers.remove(route);
    _leavers.remove(route);
    _alive.remove(route);
  }

  /// 栈顶翻译页的路由（没有翻译页时返回 null）。
  ///
  /// 测试里也用它断言「客户 push 进来的页确实登记上了」。
  static String? get activeRoute => _alive.isEmpty ? null : _alive.last;

  /// 当前页路由：调用方自知（`from`）> 自登记栈顶 > 路由名（SDK 内部 push）。
  ///
  /// 三层回落是有序的：客户 `Navigator.push` 的页没有 `settings.name`，但页面
  /// 一定登记过，所以第二层兜得住；`from` 给非翻译页（历史 / 资源）用 ——
  /// 她们不登记未保存判据，但知道自己是谁。
  static String? _currentRoute(BuildContext context, String? from) {
    if (from != null && from.isNotEmpty) return from;
    if (_alive.isNotEmpty) return _alive.last;
    return ModalRoute.of(context)?.settings.name;
  }

  static bool _hasUnsaved(String route) => _unsaved[route]?.call() ?? false;

  /// 宿主自己的「准入规则」：返回 false 就拦下这次跳转（宿主负责提示）。
  ///
  /// **为什么是钩子，而不是 SDK 里写死一条**：译了么自家 App 曾要求「必须先连上
  /// 蓝牙外设才能进同传 / 面对面」（麦克风常开时外放会被自己的麦录进下一句），
  /// 12-14 起该准入取消。但无论规则怎么变，它都是**产品的取舍，不是翻译能力的
  /// 前提**：客户的 App 可能根本没有外设端口（`state.device == null`），写死在
  /// SDK 里等于让那两页永久不可达。
  ///
  /// 所以做成默认 null 的钩子：不注入 = 不拦（客户零影响），注入 = 宿主说了算。
  /// 宿主在 `main()` / App 的 `initState` 里赋值即可，跳转时会 `await` 它 ——
  /// 允许里面弹对话框再返回。
  static Future<bool> Function(BuildContext context, String target)? accessGate;

  /// 门控弹窗的标题（副标题已按产品要求全量移除，见 18 号文档）。
  ///
  /// 判定顺序：**先 ASR，再 MT，最后 TTS**。
  ///
  /// - 缺 asr：语音两页（同传 / 面对面）才可能命中。按「还缺什么」再分四档：
  ///   三包全缺 / asr+tts / asr+mt1 / 只缺 asr。
  /// - 缺 mt1（不含 asr）：三态共用同一句标题；**下载中 / 已暂停时把百分比并进标题**
  ///   （「翻译模型未下载（47%）」）—— 副标题删掉后，这是"正在下"与"没开始"的唯一区分，
  ///   丢掉用户会以为根本没下。
  /// - 只缺 tts（仅安卓，mt1 已 done）：语音包标题。
  /// - 其余（只剩 asr 等）：沿用原有通用标题。
  ///
  /// **为什么 ASR 必须单列**（问题 C-2）：原来只有 mt1 / tts 两个维度，于是
  /// 同传听译（缺 asr+tts+mt1）和文字翻译（缺 tts+mt1）落在同一句文案上 ——
  /// 弹窗只让用户下「翻译模型 + 语音包」，用户照做之后回来照样进不去，因为
  /// 真正缺的第一个包（语音识别）压根没被提起。
  static String _gateCopy(BuildContext context, AppState state, Set<String> missing) {
    final pct = '${state.progress('mt1').round()}';
    if (missing.contains('asr')) {
      final withTts = missing.contains('tts');
      final withMt = missing.contains('mt1');
      if (withTts && withMt) {
        // 三包全缺（安卓语音页）：定案一句话说清三个包，不报体积。
        return context.t('gd.resTitle2');
      }
      if (withTts) return context.t('gate.asrTts.title');
      if (withMt) return context.t('gate.asrMt.title');
      return context.t('gate.asr.title');
    }
    if (missing.contains('mt1')) {
      // idle 用纯标题：套模板会写成「未下载（0%）」，自相矛盾。
      final status = state.status('mt1');
      if (status == PkgStatus.downloading || status == PkgStatus.paused) {
        return context.t('gate.mt.titlePct', {'pct': pct});
      }
      return context.t('gate.mt.title');
    }
    if (missing.contains('tts')) return context.t('gate.tts.title');
    return context.t('gd.resTitle2');
  }

  /// 点「去资源包」后的续传动作。
  ///
  /// **按「这一页缺什么」精准下**（问题 C-1）：原来不管从哪一页进来都只起
  /// asr / tts，而文字页真正缺的 mt1、拍照页唯一缺的 mt1 一个字节都没动 ——
  /// 用户下去盯着 ASR 的进度条看完，回来还是被同一个弹窗拦住。
  ///
  /// 每个包的状态分流仍交给 `AppState.batchDownload`：idle 起、paused 续、
  /// downloading / done 不动（`start()` 自身也幂等，不会起两个 runner）。
  static void _resumeFromGate(AppState state, Set<String> missing) {
    if (missing.isEmpty) return;
    state.batchDownload(only: missing);
  }

  /// 统一跳转。返回 true 表示实际发生了导航。
  ///
  /// [from] 是「我从哪一页发起」。非翻译页（历史 / 资源）必须传 —— 她们不登记
  /// 未保存判据，光靠自登记栈推不出自己是谁；翻译页可省略。
  static Future<bool> go(
    BuildContext context,
    String target, {
    bool replacement = false,
    bool skipSaveConfirm = false,
    String? from,
  }) async {
    // 平台门控：web / 桌面不支持（见 `KunjingAiPlatform` 的说明）。
    // 客户把包加进 iOS 工程时，这里挡住所有 SDK 内跳转 —— 否则一进页面就抛
    // `MissingPluginException`。iOS 侧现有 `system` / `bg` 两个通道；`mic` 是
    // **故意不注册**的（录音交给 record_darwin 自己管 AVAudioSession），
    // `melo` 通道已随 MeloTTS 一并删除。
    if (!KunjingAiPlatform.isSupported) {
      showProtoToast(context, context.t('toast.androidOnly'));
      return false;
    }

    // 语音两屏的准入留在导航层，而不是靠页面自己兜：宿主自己
    // `Navigator.push` 推页时拦不住，进去以后第一个按钮（麦克风）就会踩空。
    // iOS 自 2026-12-07 起 `voiceSupported` 为 true（TTS 与录音都不依赖原生桥），
    // 这个分支现在只在宿主显式关闭语音能力时触发。
    if (devRequired.contains(target) && !KunjingAiPlatform.voiceSupported) {
      showProtoToast(context, context.t('toast.iosAdapting'));
      return false;
    }

    final state = AppScope.of(context);
    final navigator = Navigator.of(context);
    final current = _currentRoute(context, from) ?? AppRoutes.home;

    // 1) 资源门控：只校验该屏真正依赖的包（TC-GD-02/03）
    //
    // **必须排在宿主准入之前**（18 号文档问题 C）：资源是"有没有东西可用"，
    // 设备是"能不能用"，前者是后者的前提。原来设备门控在前，全新安装时用户
    // 先被叫去连蓝牙，连完回来再点一次才发现包没下 —— 顺序反了，白跑一趟。
    final needs = needsFor(target);
    if (resRequired.contains(target) && !state.packagesReady(needs)) {
      // 标题按「缺什么 + MT 什么状态」选：下载中会把百分比并进标题（无副标题了）
      final missing = missingPkgs(state, needs);
      final title = _gateCopy(context, state, missing);
      final action = await showGateDialog(
        context,
        icon: 'download',
        title: title,
        okText: context.t('gate.mt.goto'),
        result: 'download',
      );
      if (action == 'download' && context.mounted) {
        state.markEnteredResViaGate();
        _resumeFromGate(state, missing);
        showProtoToast(context, context.t('toast.downloading'));
        // **不能 replacement**：那会把用户原来那一页换掉，栈里只剩资源页，
        // 左上角返回就成了死键（build 27 真机：门控进来的资源页点返回毫无反应）。
        // 正常 push —— 下完 / 中途想走都退得回原来那一页，下载本来就在后台续着。
        await _push(navigator, AppRoutes.resources);
      }
      return false;
    }

    // 2) 宿主准入（设备门控是其中一种）：**由宿主注入，SDK 不写死**。
    //
    // 译了么自家 App 的规则是「没连蓝牙外设不许进同传 / 面对面」，但这条不能写进
    // SDK：客户 App 可能根本没有外设端口（`state.device == null`），写死等于把
    // 这两页变成永久不可达 —— 功能直接消失，比串音严重得多。规则放在
    // [accessGate]，默认 null = 不拦（客户零影响）。译了么曾注入过设备准入，
    // 12-14 起取消注入（同传 / 面对面不再要求连外设），钩子留作宿主可选能力。
    final gate = accessGate;
    if (gate != null) {
      if (!await gate(context, target)) return false;
      // 钩子里通常要弹对话框：await 之后当前页可能已经不在栈上了。
      // 资源块里也 await 过 showGateDialog，这里更要有这道检查。
      if (!context.mounted) return false;
    }

    // 4) 未保存确认（TC-TX-06）
    if (!skipSaveConfirm &&
        translate.contains(current) &&
        !translate.contains(target) &&
        !await _confirmLeave(context, state, current)) {
      return false;
    }

    await _push(navigator, target, replacement: replacement);
    return true;
  }

  /// 统一返回：先过保存确认，再出栈。返回 true 表示真的退出了当前页。
  ///
  /// **不再写死目标页**。原来四个翻译页 / 历史 / 资源页的返回箭头都是
  /// `AppNav.go(context, AppRoutes.home, replacement: true)` —— 在译了么自家 App
  /// 里没问题（`/s-home` 一定注册着），但在客户壳里 `/s-home` 根本不存在，
  /// 一点返回就是「Could not find a generator for route」。
  ///
  /// 出栈回到谁由「进入 SDK 的那一次 push」决定，那本来是宿主的栈，
  /// 我们只负责退一层。顺带修好一个现存 bug：从听译页进历史、再点返回，
  /// 原来跳的是首页而不是回听译页。
  static Future<bool> back(
    BuildContext context, {
    String? from,
    bool skipSaveConfirm = false,
  }) async {
    if (!KunjingAiPlatform.isSupported) {
      showProtoToast(context, context.t('toast.androidOnly'));
      return false;
    }

    final state = AppScope.of(context);
    final navigator = Navigator.of(context);
    final current = _currentRoute(context, from);

    if (!skipSaveConfirm &&
        current != null &&
        translate.contains(current) &&
        !await _confirmLeave(context, state, current)) {
      return false;
    }
    if (!context.mounted) return false;

    // 用 pop 而不是 maybePop：四个翻译页都有 `PopScope(canPop: false)` 接管
    // 返回做「离开前收尾」，maybePop 会立刻再触发一次它们的 `_leavePage`，
    // 绕回本方法 —— 无限套娃。PopScope 只拦系统返回，拦不住显式 pop。
    if (!navigator.canPop()) {
      // 栈里只剩本页（宿主把 SDK 页当根路由，或旧版门控把上一页 pushReplacement
      // 换掉了）——以前这里直接 `return false`，用户看到的就是**返回箭头点了没反应**
      // （build 27 真机反馈）。宁可退一层也不装死：回落首页。
      //
      // `_push` 查的是 SDK 页面表，表里**故意没有首页**（首页要带宿主底栏），
      // 所以走的是宿主命名路由。客户壳里没注册 `/s-home` 会抛
      // 「Could not find a generator for route」——那种情况保持原行为（不动），
      // 不能为了一个返回把 App 弄崩。
      if (current == AppRoutes.home) return false;
      try {
        await _push(navigator, AppRoutes.home, replacement: true);
        return true;
      } catch (_) {
        return false;
      }
    }
    navigator.pop();
    return true;
  }

  /// 宿主退出 SDK 时的收尾（客户的「退出离线翻译」按钮调它）。
  ///
  /// **不动导航栈** —— 客户在自己的页面上调用，栈归客户管。这里只做三件事：
  ///   1. 停栈顶翻译页的采集（麦克风 / 相机 / 播报）；
  ///   2. 有未保存内容就直接存进历史（不问 —— 用户已经明确要走了，
  ///      再弹窗就成了「点退出反被拦」）；
  ///   3. 清掉自登记状态。
  ///
  /// 不调它会发生什么：麦克风一直被占着、当次录音文件不落盘。所以这一行
  /// 写进了接入清单，不是可选项。
  static Future<void> closeActive() async {
    final route = activeRoute;
    if (route == null) return;

    final leave = _leavers[route];
    if (leave != null) {
      try {
        await leave();
      } catch (_) {
        // 收尾失败也要继续往下走，否则「退出」会被一个异常卡住。
      }
    }

    if (_hasUnsaved(route)) {
      // 只有页面自己提供异步保存时才可用：默认桩保存要 context，这里没有。
      final custom = _savers[route];
      if (custom != null) {
        try {
          await custom();
          _onSaved[route]?.call();
        } catch (_) {}
      }
    }
  }

  /// 未保存确认。返回 true 表示可以继续离开，false 表示用户取消了离开。
  ///
  /// [silent] 时不弹窗、直接保存（[closeActive] 用）。
  static Future<bool> _confirmLeave(
    BuildContext context,
    AppState state,
    String route, {
    bool silent = false,
  }) async {
    if (!_hasUnsaved(route)) return true;

    if (!silent) {
      final save = await showSaveConfirm(context);
      if (save == null) return false; // 点遮罩放弃离开
      if (save == false) return true; // 选「不保存」：照样走，只是不写历史
      if (!context.mounted) return false;
    }

    final custom = _savers[route];
    if (custom != null) {
      await custom();
    } else {
      _saveCurrent(context, state, route);
    }
    _onSaved[route]?.call();
    if (!context.mounted) return false;
    // 保存成功不再弹「已保存到历史记录」：历史列表本身可见，四个翻译页
    // （听译 / 面对面 / 文字 / 拍照）统一去掉这层提示。保存动作与确认框不变。
    // toast.savedHist 文案保留（客户侧可能引用），只是这里不再调用。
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
    final useSlide = !replacement && slideTargets.contains(target);
    final route = useSlide
        ? SlidePageRoute<void>(page: page, settings: RouteSettings(name: target))
        : InstantPageRoute<void>(page: page, settings: RouteSettings(name: target));
    if (replacement) {
      await navigator.pushReplacement(route);
    } else {
      await navigator.push(route);
    }
  }

  /// 保存当前翻译页内容到历史（桩：按路由生成对应条目）。
  static void _saveCurrent(BuildContext context, AppState state, String route) {
    final now = _now();
    final ts = DateTime.now().millisecondsSinceEpoch;
    switch (route) {
      case AppRoutes.text:
        state.addHistory(HistoryEntry(
          type: '文字翻译',
          summary: '文字翻译 · 中文→English',
          meta: '1 句 · $now',
          src: '你好，很高兴认识你。',
          mt: 'Hello, nice to meet you.',
          key: 'text-$now',
          createdAt: ts,
        ));
      case AppRoutes.listen:
        state.addHistory(HistoryEntry(
          type: '同传听译',
          summary: '同传听译 · 中文→English',
          meta: '3 句 · $now',
          src: '你好，很高兴认识你',
          mt: 'Hello, nice to meet you.',
          key: 'listen-$now',
          createdAt: ts,
        ));
      case AppRoutes.face:
        state.addHistory(HistoryEntry(
          type: '面对面',
          summary: '面对面 · 中文→English',
          meta: '4 句 · $now',
          src: '你好，请问卫生间在哪里？',
          mt: 'Hello, where is the restroom?',
          key: 'face-$now',
          createdAt: ts,
        ));
      case AppRoutes.camera:
        state.addHistory(HistoryEntry(
          type: '拍照翻译',
          summary: '拍照翻译 · 中文→English',
          meta: '2 句 · $now',
          src: 'No Smoking',
          mt: '禁止吸烟',
          key: 'camera-$now',
          createdAt: ts,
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
