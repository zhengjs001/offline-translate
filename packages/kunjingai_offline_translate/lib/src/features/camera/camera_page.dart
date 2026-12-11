import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:app_settings/app_settings.dart';
import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../app/routes.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/gallery_saver.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../core/screen_awake.dart';
import '../../domain/pipeline_a.dart';
import '../../domain/shot_render.dart';
import '../../engine/mlkit_engine.dart';
import '../../engine/translator_engine.dart';
import '../shared/missing_lang.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';
import '../shared/shot_overlay.dart';
import 'camera_flip.dart';
import 'camera_grid.dart';
import 'scan_progress.dart';

/// 高保真原型 s-camera：语种栏 + 拍照预览 + 译文胶囊叠加 + 重拍/保存，1:1 还原。
///
/// W7：拍摄后走真实链路（OCR → 管线 A 翻译）。
/// W11：接真实相机取景；译文**画进图里**（原地替换），原图落盘并在历史详情里
/// 做「拍照前 / 拍照后」对比。照片一律 `BoxFit.cover` 铺满框 —— 和取景看到的是
/// 同一构图，不会拍完突然缩一圈露白边（`contain` 的旧行为）。
///
/// 降级链（保证任何机型都能用，且不破坏原型 1:1）：
///   无相机 / 无权限 / 非 Android-iOS 环境 → 退回原型示例图；
///   无 GMS / 无 ML Kit 通道 → 保留原型示例文案，胶囊回到两个固定位。
class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> with WidgetsBindingObserver {
  bool _shot = false;
  bool _saved = false;

  /// 识别 / 翻译进行中：防重入，同时驱动扫描动效。
  bool _busy = false;

  /// 识别「这一趟」的编号。
  ///
  /// OCR / 翻译都取消不掉（ML Kit 没有 abort），所以中断只能靠丢弃结果：
  /// 每次进 [_recognizeShot] 取一个新的号，每个 await 之后都比一次，
  /// 号变了说明用户已经点了重拍，这一趟的结果一律不许落到界面上。
  int _runId = 0;

  /// 取景中的相机；null 表示没有在取景。
  ///
  /// 生命周期跟着「取景」走，不跟页面走：进页面不碰相机（不弹权限、不耗电），
  /// 点「拍摄」才 create，退出取景 / 拍完 / 页面销毁 / 切后台一律 dispose。
  CameraController? _cam;

  /// 正在申请权限 + 初始化相机。这段时间框里显示「正在启动相机」。
  bool _camStarting = false;

  /// 正在按下快门（takePicture + 编码），防连点出两张。
  bool _capturing = false;

  /// 实拍图字节（相机成功时非空；退回示例图时为 null）。
  Uint8List? _shotBytes;

  /// 实拍图解码后的像素尺寸。只用于写历史的 `imageW/imageH`（显示不再需要
  /// 留白换算：照片是 cover 铺满的）。
  ui.Size? _imgSize;

  /// 译文原地替换后的整图。非空时预览直接显示它，不再浮胶囊。
  ///
  /// 直接持有 `ui.Image` 而不是 PNG 字节：显示只要位图，编码一张 2048×2896
  /// 要 1.8 秒（JIT，真机约三分之一），放在「出结果」那一刻就是纯卡顿。字节
  /// 只在真正落盘时由 `encodeShotPng` 生成一次。
  ///
  /// 换图 / 重拍 / 页面销毁时必须 dispose，否则这张全分辨率位图会留在显存里。
  ui.Image? _renderedImage;

  /// 是否正在看「原图」。
  ///
  /// 只影响显示，不影响任何落盘动作：保存图片和存历史永远用
  /// [_renderedImage]，否则用户在原文态点保存会拿到一张全英文的图，
  /// 还以为翻译失败。
  bool _showOrigin = false;

  /// 已落盘、待写入系统相册的那张图的本地路径。
  ///
  /// 只存路径不存字节：相册接口要的是文件，重复点「保存」时也不必再落一次盘。
  String? _albumPath;

  /// 是否已经成功写进相册（成功后不再插第二条）。
  bool _albumSaved = false;

  /// 正在进行的相册写入；并发点击共用它，避免插出重复条目。
  Future<GallerySaveStatus>? _albumTask;

  /// 逐块译文（真实识别成功才有；为空时走原型的两处固定胶囊）。
  List<ShotBlock> _blocks = const [];

  /// 原型 s-camera 固定两处胶囊：上（原文）/ 下（译文）。
  ///
  /// 初值刻意留空。这两个胶囊代表「本次识别的结果」，不能用原型示例文案
  /// 预付 —— 之前把它们初始化成 No Smoking / 禁止吸烟，只要 OCR 没拿到结果
  /// （无 GMS、没对准文字、识别失败），真机上就会冒出与照片毫无关系的两个
  /// 假气泡：拍了张鼠标，图上却写着「禁止吸烟」。
  String _src = '';
  String _mt = '';
  /// 历史 meta 的「N 句」，识别成功后才被真实块数覆盖。
  int _blockCount = 0;

  /// 内置示例图 `assets/images/cam-sign.jpg` 上的真实文案。
  ///
  /// 仅用于「无相机 / 桌面 / 测试环境」退回示例图的演示态：那张图本身就是
  /// 禁烟标志，配这两个胶囊才自洽。真实照片绝不允许回填。
  static const String _demoSrc = 'No Smoking';
  static const String _demoMt = '禁止吸烟';

  /// 翻译引擎由 `AppState` 按用户选择持有，页面只借用（见 text_page 的说明）。
  TranslatorEngine? _engineRef;
  TranslatorEngine get _engine =>
      _engineRef ??= AppScope.of(context).translatorEngine;
  late final PipelineA _pipeline = PipelineA(_engine);
  final OcrService _ocr = MlkitOcrService();
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    // 问题 F：本页常亮（引用计数，见 ScreenAwake）。
    unawaited(ScreenAwake.hold());
    // 切后台要主动放掉相机：不释放的话，回到前台预览是黑屏，而且相机会被
    // 我们一直占着，别的 App 打不开。
    WidgetsBinding.instance.addObserver(this);
    // 未保存判据 1:1 对齐原型：`hasUnsaved()` 对 camera 只判 `camShot===true`，
    // **不参考 camSaved**。所以点过「保存图片」之后再返回，仍然要弹
    // 「保存本次翻译？」—— 之前写成 `_shot && !_saved` 就把它吞掉了，
    // 表现为「保存后返回没有任何提示」。
    AppNav.registerUnsaved(
      AppRoutes.camera,
      () => _shot,
      // 弹窗里选「保存」走这里的真实内容；已存过则空转，不重复记一条。
      onSave: _saveFromLeave,
      onSaved: () => _saved = true,
      // 宿主从 SDK 外面退出（`KunjingAiRouter.close()`）时也要放掉相机。
      onLeave: _teardown,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // 取景中被打断（来电 / 切到别的 App / 锁屏）：直接退出取景。
    // 只 pausePreview 是不够的 —— camerax 在后台会断流，回来 resume 常黑屏，
    // 而且不少机型 resume 会抛异常。重建一次比修状态便宜。
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      if (_cam != null) _stopFraming();
    }
  }

  @override
  void dispose() {
    // 问题 F：与 initState 的 hold 成对。
    unawaited(ScreenAwake.release());
    WidgetsBinding.instance.removeObserver(this);
    AppNav.unregisterUnsaved(AppRoutes.camera);
    // 相机必须在这里放掉：页面被 pop 掉时 dispose 先于任何路由回调，
    // 漏了它下一次进拍照页会因为「相机被占用」初始化失败。
    final cam = _cam;
    _cam = null;
    cam?.dispose();
    // 全分辨率译文位图不归 GC 管，必须显式回收。
    _renderedImage?.dispose();
    _renderedImage = null;
    // 共享引擎不能在这里释放（另一页还在用），只放 OCR 自己的原生会话。
    _ocr.dispose();
    super.dispose();
  }

  /// 主按钮「拍摄」：没在取景就启动取景，已经在取景就是按下快门。
  ///
  /// 两者共用一颗按钮（文案恒为「拍摄」、位置尺寸不变）—— 用户要求的
  /// 「三个按钮固定」就是这么落的：进没进取景，按钮本身不挪也不改名。
  ///
  /// 已经拍过（含**识别中**）再点就是「再来一张」：识别中点它 = 中断本次，
  /// 直接回到取景。加载中按拍摄却毫无反应，是用户明确要求改掉的那一处。
  Future<void> _shoot() async {
    if (_shot) {
      _reshoot();
      return;
    }
    if (_busy || _capturing) return;
    // 按钮已置灰，这里再判一次：无障碍操作、快捷键、宿主直接调 onTap 都能
    // 绕过 `enabled`，只靠 UI 拦不住。
    if (_ocrUnsupported) {
      showProtoToast(context, context.t('camera.ocrUnsupported'));
      return;
    }
    if (_framing) {
      await _capture();
      return;
    }
    await _startFraming();
  }

  /// 是否正处于取景态（相机已初始化）。
  bool get _framing {
    final c = _cam;
    return c != null && c.value.isInitialized;
  }

  /// 启动取景：申请权限 → 拿后摄 → 建预览。
  ///
  /// 失败分两类，处理方式不同：
  /// - **权限类**（拒绝 / 受限）→ 弹「去设置」，用户去开了再回来；
  /// - **其它**（无相机设备、被别的 App 占着、初始化炸了）→ 回退内置示例图，
  ///   按钮不能点了没反应。
  Future<void> _startFraming() async {
    if (_camStarting || _framing) return;
    // 桌面 / 测试环境根本没有相机通道：直接走示例图，不弹「相机不可用」，
    // 那是正常降级不是故障。
    if (!_hasCamera) {
      await _demoShot();
      return;
    }

    setState(() => _camStarting = true);
    CameraController? opening;
    try {
      final cams = await availableCameras();
      // 枚举期间用户可能已经返回上一页：这时不能再建 controller，
      // 否则相机会被一个已销毁的页面占着，下次进来初始化失败。
      if (!mounted) return;
      if (cams.isEmpty) {
        await _fallbackShot();
        return;
      }
      final back = cams.firstWhere(
        (d) => d.lensDirection == CameraLensDirection.back,
        orElse: () => cams.first,
      );
      // enableAudio: false 是硬要求：听译/面对面在用麦克风，相机顺带开麦
      // 会把它抢掉（表现为切回听译页 mic 打不开）。
      // veryHigh = 1080p，拍照约 1920 宽，正好够 OCR、又不用解 4K 原图。
      opening = CameraController(back, ResolutionPreset.veryHigh, enableAudio: false);
      await opening.initialize();
      if (!mounted) {
        await opening.dispose();
        return;
      }
      setState(() => _cam = opening);
      opening = null; // 所有权交给 _cam
    } on CameraException catch (e) {
      await opening?.dispose();
      if (!mounted) return;
      if (_isPermissionError(e.code)) {
        await _askCameraPermission();
      } else {
        await _fallbackShot();
      }
    } catch (_) {
      await opening?.dispose();
      if (mounted) await _fallbackShot();
    } finally {
      if (mounted) setState(() => _camStarting = false);
    }
  }

  /// 快门：拍照 → 转正缩图 → 退出取景 → 识别。
  ///
  /// 拍完**立刻**退出取景（不等识别）：预览占着相机和一份 GPU 纹理，
  /// 让它跟 OCR、译文渲染同时跑，2GB 机型很容易被系统杀掉。
  Future<void> _capture() async {
    final cam = _cam;
    if (cam == null || _capturing || _busy) return;
    setState(() => _capturing = true);
    try {
      final file = await cam.takePicture();
      final raw = await file.readAsBytes();
      // 解码 / 旋转 / 重编码放 isolate：4~8MB 的 1080p 原图在主 isolate 上
      // 跑完要 1s 以上，界面会像卡死。
      final bytes = await compute(shrinkShotForOcr, raw);
      await _stopFraming();
      if (!mounted) return;
      setState(() => _resetShot(shot: true, bytes: bytes));
      await _recognizeShot(bytes);
    } catch (_) {
      if (mounted) showProtoToast(context, context.t('toast.camShootFail'));
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  /// 退出取景并释放相机。重复调用安全（_cam 先置空再 dispose）。
  Future<void> _stopFraming() async {
    final cam = _cam;
    if (cam == null) return;
    _cam = null;
    if (mounted) setState(() {});
    try {
      await cam.dispose();
    } catch (_) {
      // 已经断流 / 通道已销毁：dispose 抛异常不影响 UI。
    }
  }

  /// 相机不可用时的降级：示例图 + 明确提示。
  Future<void> _fallbackShot() async {
    if (!mounted) return;
    showProtoToast(context, context.t('toast.camFallback'));
    await _demoShot();
  }

  /// 用内置示例图走完整链路（桌面 / 测试 / 无相机设备）。
  Future<void> _demoShot() async {
    if (!mounted) return;
    setState(() => _resetShot(shot: true, bytes: null));
    await _recognizeShot(null);
  }

  /// 这个 CameraException 是不是「权限」问题。
  ///
  /// camerax 报的是 `CameraAccessDenied` / `CameraAccessDeniedWithoutPrompt`，
  /// iOS 偶发 `CameraAccessRestricted`。子串匹配一次全兜住。
  static bool _isPermissionError(String code) {
    const needles = ['AccessDenied', 'AccessRestricted'];
    return needles.any(code.contains);
  }

  /// 权限被拒 → 引导去系统设置，而不是直接退回示例图。
  ///
  /// 退回示例图等于「这个功能在这台手机上废了」，用户根本不知道是权限问题；
  /// 一句「去设置里打开」比一张假图有用得多。
  Future<void> _askCameraPermission() async {
    if (!mounted) return;
    final go = await showDialog<bool>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => Material(
        color: Colors.transparent,
        child: ProtoDialog(
          icon: 'camera',
          title: ctx.t('camera.permTitle'),
          subtitle: ctx.t('camera.permBody'),
          cancelText: ctx.t('res.cancel'),
          okText: ctx.t('camera.permGo'),
          onMaskTap: () => Navigator.of(ctx).pop(false),
          onCancel: () => Navigator.of(ctx).pop(false),
          onOk: () => Navigator.of(ctx).pop(true),
        ),
      ),
    );
    if (go != true) return;
    try {
      await AppSettings.openAppSettings(type: AppSettingsType.camera);
    } catch (_) {
      // 跳不过去（老系统 / 定制 ROM）：至少把路径说清楚。
      if (mounted) showProtoToast(context, context.t('camera.permBody'));
    }
  }


  /// 换一张新图时，把「这张图」相关的状态全部清掉。
  ///
  /// 相册那三个字段必须一起清：`_albumSaved` 是「**这一张**已经写进相册」的标记，
  /// 留到下一张身上，下一次点保存就会走 `if (_albumSaved) return ok` 直接短路 ——
  /// 历史记了、成功提示也弹了，相册里却没有新图。真机复现路径：
  /// 保存过一张 → 不清页直接再选/再拍一张 → 点保存 → 相册里什么都没有。
  void _resetShot({required bool shot, Uint8List? bytes}) {
    _shot = shot;
    _saved = false;
    _shotBytes = bytes;
    _imgSize = null;
    _renderedImage?.dispose();
    _renderedImage = null;
    // 换一张图必须退回译文态：停在上一次的原图态，拍完新照片会看不到
    // 译文，看起来像「这次没翻译成功」。
    _showOrigin = false;
    _blocks = const [];
    _albumPath = null;
    _albumSaved = false;
    _albumTask = null;
  }

  /// 预览框宽高比：有实拍尺寸就跟着照片走，空态固定 3:4。
  ///
  /// 框高不能写死。屏宽从 360 到 430 差着 70，定值高会让照片在 `contain`
  /// 下露出白边（360 屏上下各 24、平板左右各 200）。交给 [AspectRatio]
  /// 在原文态与译文态之间切换。没有译文就什么都不做（胶囊本身不渲染）。
  void _toggleOrigin() {
    if (_renderedImage == null) return;
    setState(() => _showOrigin = !_showOrigin);
  }

  /// 从系统相册选一张图走同一条识别链路（真机走查用：相机视野暗时可用相册图）。
  Future<void> _pickFromGallery() async {
    if (_busy) return;
    // 同 _shoot：按钮已置灰，这里兜无障碍与直接调用。
    if (_ocrUnsupported) {
      showProtoToast(context, context.t('camera.ocrUnsupported'));
      return;
    }

    Uint8List? bytes;
    try {
      final x = await _picker.pickImage(
        source: ImageSource.gallery,
        imageQuality: 90,
        maxWidth: 2048,
      );
      if (x == null) return; // 用户取消：保持当前状态
      bytes = await x.readAsBytes();
    } catch (_) {
      if (mounted) showProtoToast(context, context.t('toast.galleryFail'));
      return;
    }
    if (!mounted) return;
    setState(() => _resetShot(shot: true, bytes: bytes));
    await _recognizeShot(bytes);
  }

  /// 当前平台是否有可用的相机通道（桌面 / 测试环境没有）。
  bool get _hasCamera => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// 是否处于「内置示例图」演示态：已进入拍摄态但没有实拍字节。
  ///
  /// 只有这种情形才允许把示例文案填进胶囊；真实照片必须显示真实识别结果，
  /// 否则就是假数据。
  bool get _demoMode => _shot && _shotBytes == null;

  /// 重拍：丢掉上一张的一切，并**直接回到取景**。
  ///
  /// 识别中（OCR / 翻译还在跑）点它就是「中断重拍」：`_runId` 一变，
  /// 在途那一趟的结果全部作废，不会晚一步盖到新画面上。旧任务不会被真正
  /// 终止（ML Kit 没有 abort），只是结果没人收。
  ///
  /// 以前这里只清状态，用户还得再点一次「拍摄」才进相机 —— 点了拍摄却停在
  /// 空态，看着像没反应。现在一次点击直达取景；没有相机通道的降级环境
  /// （桌面 / 测试）保持原样，否则会立刻又走一遍示例图 + 弹 toast。
  void _reshoot() {
    _runId++;
    setState(() {
      _resetShot(shot: false);
      _src = '';
      _mt = '';
      _blockCount = 0;
      // 中断后没人会再把 _busy 收尾（那一趟已被判定作废），这里必须自己收。
      _busy = false;
    });
    if (_hasCamera) unawaited(_startFraming());
  }

  /// 解码图片像素尺寸；失败返回 null（后续退回 cover + 固定胶囊）。
  Future<ui.Size?> _decodeSize(Uint8List bytes) async {
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final size = ui.Size(frame.image.width.toDouble(), frame.image.height.toDouble());
      frame.image.dispose();
      codec.dispose();
      return size;
    } catch (_) {
      return null;
    }
  }

  /// 把译文原地写回原图，**只返回位图、不上屏**。
  ///
  /// 上屏由调用方在拿到结果后一次性提交（`_blocks` + `_renderedImage` 同一个
  /// setState）。以前这里自己 setState 过一次，而 `_blocks` 在调用**之前**就
  /// 已经提交了 —— 于是「译文到了、图没画完」的那几百毫秒到几秒里，几十个
  /// 深色胶囊会先糊在原图上（真机截图：书页标题被四个黑块压住，连原文都读
  /// 不到）；渲染失败时这些胶囊更是永久留在画面上。
  ///
  /// [run] 是发起这一趟识别时的编号：渲染要几百毫秒，期间用户可能已经重拍，
  /// 回来的图不能再往上盖 —— 而且必须自己回收，`ui.Image` 不受 GC 管。
  Future<ui.Image?> _renderReplaced(Uint8List bytes, List<ShotBlock> blocks, int run) async {
    // 目标语要传进去：中英双语的书页上，中文那行本来就不用翻，靠它挡掉
    // 「擦掉重画一遍」的白工（真机上表现为一行印刷体被换成系统粗黑体）。
    final tgt = mounted ? AppScope.of(context).langPair(AppRoutes.camera).$2 : null;
    final rendered = await renderTranslatedShot(
      bytes: bytes,
      blocks: blocks,
      tgtLang: tgt,
    );
    if (!mounted || run != _runId) {
      // 这一趟作废：图已经画好了但没人要，就地回收，别让它留在显存里。
      rendered?.dispose();
      return null;
    }
    return rendered;
  }

  Future<void> _recognizeShot(Uint8List? shotBytes) async {
    if (_busy) return;
    final run = ++_runId;
    // 每个 await 之后都要重问一次：页面还在吗、这一趟还算数吗。
    bool alive() => mounted && run == _runId;
    setState(() => _busy = true);
    try {
      final Uint8List bytes;
      if (shotBytes != null) {
        bytes = shotBytes;
        final size = await _decodeSize(bytes);
        if (!alive()) return;
        setState(() => _imgSize = size);
      } else {
        // 降级：用内置示例图，保证无相机设备也能演示完整链路。
        final data = await rootBundle.load('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg');
        bytes = data.buffer.asUint8List();
        final size = await _decodeSize(bytes);
        if (!alive()) return;
        setState(() => _imgSize = size);
      }

      // 源语种要传给 OCR：ML Kit 每个文字系统是独立模型，不传只能按拉丁猜，
      // 而猜错的表现是「拍到了但一个字都没认出来」——不崩、不报错。
      //
      // 上面几处 await 之后才取 context，所以要先单独判一次 mounted（lint 只认
      // 这一种守卫形式，`alive()` 里虽然也判了它看不出来）。
      if (!mounted) return;
      final pair = AppScope.of(context).langPair(AppRoutes.camera);
      final ocr = await _ocr.recognizeBytes(bytes, lang: pair.$1);
      // `!mounted` 单独写出来：lint 只认这一种守卫形式，`alive()` 里虽然也判了，
      // 它看不出来。
      if (!mounted || !alive()) return;
      // 历史 meta 的「N 句」按 OCR 识别到的块数算（不是叠加的块数）。
      final totalBlocks = ocr.blocks.where((b) => b.text.trim().isNotEmpty).length;

      // 逐块翻译（W11）：每块贴回它原来所在的包围盒。
      final blocks = await _pipeline.translateShotBlocks(
        ocr,
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
      if (!alive()) return;

      if (blocks.isNotEmpty) {
        // 首块译文顺带充当「主导文案」——不再单独调一次整段翻译，
        // 否则同一段文本会被翻两遍（每多一块就多一次引擎往返）。
        ShotBlock? head;
        for (final b in blocks) {
          if ((b.mt ?? '').isNotEmpty) {
            head = b;
            break;
          }
        }
        if (head != null) {
          // 先渲染，再一次性提交。渲染期间扫描线继续跑（`_busy` 还没落），
          // 用户看到的是「还在干活」，而不是一堆黑块先盖到书页上。
          final rendered = await _renderReplaced(bytes, blocks, run);
          if (!alive()) {
            // 这一趟作废：图已经交给没人要的地方，得自己回收。
            rendered?.dispose();
            return;
          }
          setState(() {
            _blocks = blocks;
            _src = head!.src;
            _mt = head.mt!;
            _blockCount = totalBlocks == 0 ? blocks.length : totalBlocks;
            // 渲染失败就是 null：照片保持原样，绝不退回去画逐块气泡 ——
            // 那正是「气囊挡住原文」的来源。这里给一句说明代替。
            _renderedImage?.dispose();
            _renderedImage = rendered;
            _showOrigin = false;
          });
          if (rendered == null && mounted) {
            showProtoToast(context, context.t('toast.shotOverlayFail'));
          }
          return;
        }
      }

      // 没有可叠加的块（OCR 空结果 / 全部译文失败）：退回整段翻译，
      // 至少把原文与译文填进原型的两处固定胶囊。
      final r = await _pipeline.translateShot(
        ocr,
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
      if (!mounted || !alive()) return;

      if (r.src.isEmpty) {
        // 一个字都没识别到：不能拿示例文案顶替，清空并说明原因。
        _clearRecognized(noText: true);
        return;
      }

      // 有原文就先显示原文；译文失败只影响下方胶囊，不再整体丢弃结果。
      setState(() {
        _blocks = blocks;
        _src = r.src;
        _mt = r.mt ?? '';
        _blockCount = r.blockCount == 0 ? 1 : r.blockCount;
      });
      if (r.mt == null) {
        // 缺语种模型：弹窗点名缺哪个语言并直接可下（与文字页同一套口径）。
        if (r.failure == TranslateFailure.modelMissing) {
          unawaited(showMissingLangDialog(context, r.missingLang ?? pair.$2));
        } else if (r.failure == TranslateFailure.engineUnavailable) {
          // 唯一的翻译引擎没加载起来：去资源页下约 542 MB 的整包，
          // 别提示「设备不支持」—— 那会误导用户去换手机。
          unawaited(showMissingMtPackDialog(context));
        } else {
          showProtoToast(context, _failureText(r.failure));
        }
      }
    } catch (_) {
      // 无 ML Kit 通道 / 无 GMS / 资源读取失败。
      // 演示态保留原型文案（示例图配示例字自洽），真实照片一律清空。
      if (alive()) _clearRecognized(noText: false);
    } finally {
      if (alive()) setState(() => _busy = false);
    }
  }

  /// 识别没拿到可用结果时的收尾。
  ///
  /// 真实照片一律清空胶囊并给出提示；只有内置示例图的演示态才回填示例文案
  /// —— 那是为了「无相机也能演示」，不是把假数据当成识别结果。
  void _clearRecognized({required bool noText}) {
    if (!mounted) return;
    if (_demoMode) {
      setState(() {
        _src = _demoSrc;
        _mt = _demoMt;
        _blockCount = 2;
      });
      return;
    }
    setState(() {
      _blocks = const [];
      _src = '';
      _mt = '';
      _blockCount = 0;
    });
    showProtoToast(
      context,
      context.t(noText ? 'toast.noText' : 'toast.ocrUnavailable'),
    );
  }

  /// 把翻译失败原因翻成用户能看懂的一句话（与文字页口径保持一致）。
  String _failureText(TranslateFailure? f) => switch (f) {
        TranslateFailure.engineUnavailable => context.t('mt.engineUnavailable'),
        TranslateFailure.langUnsupported => context.t('mt.langUnsupported'),
        TranslateFailure.modelMissing => context.t('mt.modelMissing'),
        TranslateFailure.googleUnreachable => context.t('mt.googleUnreachable'),
        TranslateFailure.timeout => context.t('mt.timeout'),
        TranslateFailure.badInput => context.t('toast.noText'),
        _ => context.t('mt.failed'),
      };

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.camera);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
      // 语种表随引擎变：ML Kit 59 种 / Qwen3 119 种（FR-6）。
      languages: state.languagesFor(AppRoutes.camera, isSource: isSrc),
    );
    if (picked == null || !mounted) return;
    // 撞车不提示也不拒绝：setLang 会把另一侧静默换成默认语言。
    state.setLang(AppRoutes.camera, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
  }

  String _langName(String code) {
    // 查的是「两个引擎的并集」：Qwen3 独有的粤语、柬埔寨语也要能显示名字。
    final l = Languages.byCode(code);
    if (l == null) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.code == 'en') return l.en;
    return AppStrings.of(context).isEn ? l.en : l.zh;
  }

  /// 当前源语种的文字系统有没有 OCR 模型。
  ///
  /// ML Kit 只按文字系统分了五个脚本包（拉丁/中文/日韩/天城），俄、阿、泰、
  /// 希伯来这些语种没有模型，拍出来必然是空文本。`AppScope.of` 走
  /// `dependOnInheritedWidgetOfExactType`，所以换语种后这个 getter 的值会跟着
  /// 页面重建刷新，不用额外 setState。
  bool get _ocrUnsupported {
    final src = AppScope.of(context).langPair(AppRoutes.camera).$1;
    return !Languages.ocrSupported(src);
  }

  /// 语种栏下方的一行说明。只在不支持时出现，正常语种下布局与原型一致
  /// （金标准测试拍的是默认 zh，不受影响）。
  Widget _ocrHint(Palette p) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.info_outline_rounded, size: 13, color: p.t3),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              context.t('camera.ocrUnsupported'),
              style: TextStyle(fontSize: 12, height: 1.3, color: p.t3),
            ),
          ),
        ],
      ),
    );
  }

  /// 把实拍原图落到 App 私有目录，供历史详情做「拍照前」对比。
  ///
  /// 存原图而不是缩略图：历史详情要用同一张图做前后对比，缩略图会被放大糊掉。
  Future<String?> _persistShot(Uint8List? bytes, String stamp) async {
    if (bytes == null) return null;
    try {
      final dir = await getApplicationSupportDirectory();
      final shots = Directory('${dir.path}/shots');
      if (!await shots.exists()) await shots.create(recursive: true);
      final f = File('${shots.path}/shot_$stamp.jpg');
      await f.writeAsBytes(bytes, flush: true);
      return f.path;
    } catch (_) {
      // 目录不可用 / 平台通道缺失：不影响保存历史，只是没有对比图。
      return null;
    }
  }

  /// 渲染后的图单独落盘：历史详情直接展示它，保证看到的与拍摄时一致。
  ///
  /// PNG 编码就发生在这里（而不是渲染完成时）：只有真要落盘才需要字节，
  /// 编码一张 2048×2896 要 1.8 秒（JIT），放在显示链路上纯粹是卡顿。
  Future<String?> _persistRendered(ui.Image? image, String stamp) async {
    if (image == null) return null;
    try {
      final bytes = await encodeShotPng(image);
      if (bytes == null) return null;
      final dir = await getApplicationSupportDirectory();
      final shots = Directory('${dir.path}/shots');
      if (!await shots.exists()) await shots.create(recursive: true);
      final f = File('${shots.path}/shot_${stamp}_translated.png');
      await f.writeAsBytes(bytes, flush: true);
      return f.path;
    } catch (_) {
      return null;
    }
  }

  /// TC-CM-05：一张照片只生成一条历史；重拍后才作为新记录。
  Future<void> _savePhoto() async {
    if (!_shot) {
      showProtoToast(context, context.t('toast.shootFirst'));
      return;
    }
    // 已经写过历史：重复点击只重试「存相册」，不再重复记一条历史。
    if (_saved) {
      final status = await _saveToAlbum();
      if (!mounted) return;
      _toastAlbum(status);
      return;
    }
    await _writeHistory();
    if (!mounted) return;
    // 历史记完再真正落相册。之前这里只弹「已保存到相册」却从没写过 MediaStore，
    // 相册里什么都没有 —— 提示必须等真实结果回来再说。
    final status = await _saveToAlbum();
    if (!mounted) return;
    _toastAlbum(status);
  }

  /// 返回弹窗里选「保存」：只补写历史，不碰相册。
  ///
  /// 已经存过就空转。原型里这一步走 `saveCurrentToHistory()`，camera 分支带
  /// `!camSaved` 判定，所以「保存图片」之后再来一次不会多出一条记录。
  Future<void> _saveFromLeave() async {
    if (!_shot || _saved) return;
    await _writeHistory();
  }

  /// 把当前识别结果写进历史（含原图 / 原地替换图落盘）。
  Future<void> _writeHistory() async {
    if (_saved) return;
    // 先把 state 抓在手里：下面有多次 await，页面可能在期间被销毁。
    final state = AppScope.of(context);
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    // 原型历史时间只显示 HH:MM（L2351-2354）。
    final stamp = '${two(now.hour)}:${two(now.minute)}';
    final fileStamp = '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
    final imagePath = await _persistShot(_shotBytes, fileStamp);
    final renderedPath = await _persistRendered(_renderedImage, fileStamp);
    // 相册里要看到的是「屏幕上这张」：有原地替换图就用它，否则用原图。
    _albumPath = renderedPath ?? imagePath;

    if (!mounted) return;
    final pair = state.langPair(AppRoutes.camera);
    state.addHistory(HistoryEntry(
      type: '拍照翻译',
      summary: '拍照翻译 · ${_langName(pair.$1)}→${_langName(pair.$2)}',
      meta: '$_blockCount 句 · $stamp',
      src: _src,
      mt: _mt,
      key: 'camera-shot-$stamp',
      // 必须显式写语言对：HistoryEntry 的默认值是 zh→en，漏传的话
      // 「English→中文」的记录在详情页会显示成「中文→English」——
      // 列表读 summary（对）、详情读这两个字段（错），两边打架。
      srcLang: pair.$1,
      tgtLang: pair.$2,
      imagePath: imagePath,
      renderedPath: renderedPath,
      imageW: _imgSize?.width.round() ?? 0,
      imageH: _imgSize?.height.round() ?? 0,
      blocks: [
        for (final b in _blocks)
          if ((b.mt ?? '').isNotEmpty)
            HistoryShotBlock(
              left: b.left,
              top: b.top,
              width: b.width,
              height: b.height,
              mt: b.mt!,
              angle: b.angle,
              rtl: b.rtl,
            ),
      ],
    ));
    setState(() => _saved = true);
  }

  /// 把当前结果写进系统相册。
  ///
  /// 两道去重是必须的：连点两下、或手指抖一下重复投递 tap，都会让相册里出现
  /// 同名文件（MediaStore 自动加「(1)」后缀），用户看到的就是一堆重复图。
  /// - [_albumSaved]：已经写成功过，直接当成功返回，不再插第二条；
  /// - [_albumTask]：上一次正在写，直接复用同一个 Future，不并发插两条。
  Future<GallerySaveStatus> _saveToAlbum() {
    if (_albumSaved) return Future.value(GallerySaveStatus.ok);
    final running = _albumTask;
    if (running != null) return running;
    final task = _writeToAlbum();
    _albumTask = task;
    return task.whenComplete(() {
      if (identical(_albumTask, task)) _albumTask = null;
    });
  }

  Future<GallerySaveStatus> _writeToAlbum() async {
    var path = _albumPath;
    if (path == null) {
      try {
        final data = await rootBundle.load('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg');
        final now = DateTime.now();
        String two(int v) => v.toString().padLeft(2, '0');
        final stamp =
            '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
        path = await _persistShot(data.buffer.asUint8List(), stamp);
      } catch (_) {
        // 资源读取失败：下面按「写失败」提示。
      }
    }
    if (path == null) return GallerySaveStatus.failed;
    _albumPath = path;
    final status = await GallerySaver.save(path);
    if (status == GallerySaveStatus.ok) _albumSaved = true;
    return status;
  }

  void _toastAlbum(GallerySaveStatus status) {
    final key = switch (status) {
      GallerySaveStatus.ok => 'toast.savedAlbum',
      GallerySaveStatus.denied => 'toast.saveAlbumDenied',
      GallerySaveStatus.failed => 'toast.saveAlbumFail',
    };
    showProtoToast(context, context.t(key));
  }

  /// 收尾：作废在途识别 + 放掉相机。**不做导航**。
  ///
  /// 拆出来是因为有两个调用方：页面自己的返回（[_leavePage]），和宿主从 SDK
  /// 外面退出时调的 `KunjingAiRouter.close()`。后者不该顺带改宿主的导航栈。
  Future<void> _teardown() async {
    // 在途结果作废：渲染/OCR 回来时不能再往一个正在离开的页面上盖图。
    _runId++;
    await _stopFraming();
  }

  /// 离开前收尾：作废在途识别 + 放掉相机，再交给 AppNav 弹保存确认。
  ///
  /// 顶部返回箭头与系统返回键/手势都走这里。收尾不是可选项：保存确认框
  /// 会浮在相机预览上，这时相机还在采流；如果用户点「不保存」直接走，
  /// 中间那几百毫秒相机仍被占着，下次进页面就可能初始化失败。
  Future<void> _leavePage() async {
    if (!mounted) return;
    await _teardown();
    if (!mounted) return;
    await AppNav.back(context, from: AppRoutes.camera);
  }

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    // 系统返回键 / 返回手势也必须过保存确认：原来只有顶部箭头会弹框，
    // 用手势就直接离开，未保存的翻译静默丢掉。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unawaited(_leavePage());
      },
      child: Scaffold(
        // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
        body: SafeArea(top: false,
          child: Column(
            children: [
              ProtoTopNav(title: context.t('camera.title'), from: AppRoutes.camera),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: Tokens.bodyPadH),
                  child: Column(
                    children: [
                      AnimatedBuilder(
                        animation: AppScope.of(context),
                        builder: (context, _) {
                          final pair = AppScope.of(context).langPair(AppRoutes.camera);
                          return LangBar(
                            src: _langName(pair.$1),
                            tgt: _langName(pair.$2),
                            swappable: false,
                            onTapSrc: () => _pickLang(true),
                            onTapTgt: () => _pickLang(false),
                            onSwap: () =>
                                AppScope.of(context).swapLangs(AppRoutes.camera),
                          );
                        },
                      ),
                      // 不支持该文字系统时的一行说明。
                      //
                      // 单独挂一个 AnimatedBuilder、正常语种返回 `SizedBox.shrink()`
                      // （0×0，不占布局），而**不是**把 LangBar 包进 Column ——
                      // 多包一层会改变语种栏的宽度约束，像素级对比的
                      // `shot_render_test` 会直接红。
                      AnimatedBuilder(
                        animation: AppScope.of(context),
                        builder: (context, _) {
                          final pair = AppScope.of(context).langPair(AppRoutes.camera);
                          if (Languages.ocrSupported(pair.$1)) {
                            return const SizedBox.shrink();
                          }
                          return _ocrHint(p);
                        },
                      ),
                      // 预览区吃掉导航与按钮之间的所有剩余高度，框直接填满它；
                      // 按钮行因此**钉死在屏幕底部**，不随图片高度上下浮动。
                      //
                      // 不用 Center 包：Center 给的是宽松约束，尺寸要靠 Container
                      // 的 infinity 去顶，绕一层没必要；Expanded 直接给紧约束最稳。
                      Expanded(child: _preview(p: p)),
                      Padding(
                        // 锚点：布局测试靠它量「按钮行底边离屏幕底多远」。
                        key: const Key('camera-actions'),
                        padding: const EdgeInsets.only(top: 20, bottom: 28),
                        // 三个按钮都按内容自适应宽度，文案一长（英文 Semantics 之类
                        // 的本地化长词）整行就会顶出屏幕右缘被裁掉。
                        // scaleDown 兜底：放得下时 1:1 不变形，放不下整体等比缩小，
                        // 绝不溢出、也不换行（保持原型的一行三按钮）。
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _ActionBtn(
                                label: context.t('camera.gallery'),
                                icon: 'folder',
                                primary: false,
                                p: p,
                                // 取景中不给进相册：相机正开着，跳过去再回来预览是黑的。
                                // 该语种没有 OCR 模型时一并置灰（拍了也认不出）。
                                enabled: !_framing && !_capturing && !_ocrUnsupported,
                                onTap: _pickFromGallery,
                              ),
                              const SizedBox(width: 8),
                              // 拍摄放中间：单手竖持时这颗正好在拇指的落点上，
                              // 左右两端反而要够。照片长边在上的时代，快门在
                              // 中间也是相机类界面的固定语汇。
                              //
                              // 主色也从「保存图片」挪到这颗：整页唯一的绿色
                              // 应该落在最高频、最想被点的动作上。保存是可选的
                              // 收尾（多数人拍完看译文就走），给次级样式足够。
                              _ActionBtn(
                                // 文案恒为「拍摄」，不再在「拍摄 / 重拍」之间跳。
                                // 用户拍完想再来一张时，图标、位置、文字全都没动过；
                                // 之前变成「重拍」等于让按钮换了个身份，得重新找。
                                // 行为仍按状态分流：没图就进/拍摄，有图就清空重拍。
                                label: context.t('camera.shoot'),
                                icon: 'camera',
                                primary: true,
                                p: p,
                                // 该语种没有 OCR 模型时置灰：连重拍一起拦，否则
                                // 用户不知道「为什么怎么拍都是空的」。
                                enabled: !_ocrUnsupported,
                                onTap: _shot ? _reshoot : _shoot,
                              ),
                              const SizedBox(width: 8),
                              _ActionBtn(
                                label: context.t('camera.save'),
                                icon: 'download',
                                primary: false,
                                p: p,
                                // 没拍、或正在取景：都没有可存的图。之前空态照样绿底
                                // 可点，点了只弹「请先拍摄」，等于骗一次点击。
                                enabled: _shot && !_framing,
                                onTap: _savePhoto,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _preview({required Palette p}) {
    final framing = _framing;
    return GestureDetector(
      // 测试与自动化用稳定锚点：没图时点预览区 = 拍摄。
      key: const Key('camera-preview'),
      // 三态分流：取景中点画面就是按快门（跟空态「点预览区拍摄」同一只手感）；
      // 有译图再点整张 = 切原图；其余 = 启动取景 / 走降级拍摄。
      onTap: framing ? _capture : (_renderedImage == null ? _shoot : _toggleOrigin),
      child: Container(
        // 框**吃满**导航、语言栏与按钮之间的全部空间：宽 = 可用宽，高 = 可用高。
        //
        // 不用 AspectRatio 固定比例，是因为「比例」和「照片尽量大」直接打架：
        // 竖拍的图（3:4 甚至 9:16）尺寸主要受**高度**限制，框高多少图就多高。
        // 锁 3:4 时框只有 432dp，长图被压成 259×432；放开后框高 586dp，
        // 同一张图能显示到 324×576，面积大 55%。
        //
        // 三态一致性不靠固定比例，靠「三态都用同一个框」：空态、取景、已拍
        // 共用这一个 Container，尺寸只由屏幕决定，所以永远是同一个矩形。
        width: double.infinity,
        height: double.infinity,
        decoration: BoxDecoration(border: Border.all(color: p.line), borderRadius: BorderRadius.circular(22)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (framing)
                ..._framingLayers()
              else if (!_shot) ...[
                // 空态：浅色底 + 四角取景角标 + 图标与两行提示。
                //
                // 这里原本是 `#2A2620 → #171512` 的深褐渐变。那块占了大半屏，
                // 在浅色页面里像一个挖空的洞，且和「拍照后是浅色书页」的实际
                // 结果反差过大。改成与页面同色的白底，靠角标界定可点区域。
                ColoredBox(color: p.panel),
                Positioned.fill(
                  child: CustomPaint(painter: _CornerMarksPainter(color: p.accent)),
                ),
                // 内容按 240 定宽排版，外层 FittedBox 负责在框被压得很矮时
                // 整体等比缩小。横屏已锁，这里只是布局兜底：加图标的空态比
                // 原来那一行字高得多，不缩的话 844×390 会溢出。
                Align(
                  alignment: const Alignment(0, -0.07),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: SizedBox(width: 240, child: _emptyHint(p)),
                    ),
                  ),
                ),
              ],
              // 已拍态底色：照片按 contain 摆进框里，非满框比例（长图、横图）
              // 必然留下边。没有底色时那块会露出页面背景，看着像「照片缩小
              // 悬空」；垫一层面板色，视觉上仍是「一个完整的框里放一张照片」。
              if (_shot && !framing) ColoredBox(color: p.panel),
              if (_shot) ..._shotLayers(p),
              // 识别中的「自上而下扫描」：盖在照片上，只画在照片实际绘制
              // 矩形内（`contain` 的留白不扫）。
              //
              // 恒挂在树里、靠 active 控制显隐，而不是有结果就把 widget 摘掉：
              // 摘掉就没法淡出，译图会硬切上来。不 active 时透明度 0、
              // 动画也已停，留着不花算力。
              if (_shot && !framing)
                Positioned.fill(
                  // 不再传 imageSize：照片现在 cover 铺满整框，没有留白可躲，
                  // 扫描线就该横扫整个框（传了就只会扫中间那条 contain 矩形）。
                  child: ScanProgress(active: _busy),
                ),
              // 启动相机期间盖住整个框：此刻既没有预览也没有空态提示，
              // 不给个反馈就是一块白板，用户会以为按钮没反应。
              if (_camStarting) _startingLayer(p),
              // 对比入口：压在图上层，不参与布局，出现/消失不会让框跳动。
              // 只在有译图时渲染 —— 空态和识别中没有可对比的对象。
              if (_renderedImage != null && !framing)
                Positioned(top: 12, right: 12, child: _compareChip()),
            ],
          ),
        ),
      ),
    );
  }

  /// 取景态图层：相机画面 + 九宫格 + 居中引导 + 退出胶囊。
  List<Widget> _framingLayers() {
    return [
      _CoverPreview(controller: _cam!),
      const Positioned.fill(child: CameraGrid()),
      // 「文字对准参考线」：只剩一行小字，无框无线（见 [CameraFramingHint]）。
      // 这句话说的是九宫格那几根线，不需要我们再画一根 —— 取景态画面上任何
      // 多出来的形状都会被读成"要拍的范围"，反而压住用户要识别的文字。
      const Positioned.fill(child: CameraFramingHint()),
      Positioned(top: 12, right: 12, child: _exitFramingChip()),
    ];
  }

  /// 右上角「退出取景」胶囊。位置与「看原图」胶囊一致，不占布局。
  ///
  /// 取景态**不画四角角标**：角标从框内 16dp 起、长 26dp，会和这颗胶囊打架；
  /// 网格已经把取景范围说清楚了。
  Widget _exitFramingChip() {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _stopFraming,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xCC1E1E20),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          context.t('camera.exitFraming'),
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.white),
        ),
      ),
    );
  }

  /// 启动相机时的占位：转圈 + 一句「正在启动相机」。
  Widget _startingLayer(Palette p) {
    return Positioned.fill(
      child: ColoredBox(
        color: p.panel,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                  strokeWidth: 2.4,
                  valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                context.t('camera.starting'),
                style: TextStyle(fontSize: 13, color: p.t3),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 空态中央的相机图标与一行提示。
  ///
  /// 只用一行、且用小字：原来那行 14dp 主文案 + 11.5dp 副文案，副文案
  /// 「拍摄后自动翻译，替换画面中的原文」其实在解释主文案，两行叠在一起
  /// 反而读着费劲。用户要求「去掉第二行、第一行改成第二行的样式」——
  /// 也就是只留一句话，用更轻的层级，让图标成为视觉主体。
  Widget _emptyHint(Palette p) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(color: p.accentSoft, shape: BoxShape.circle),
          child: Center(child: ProtoIconWidget('camera', size: 28, color: p.accent)),
        ),
        const SizedBox(height: 22),
        Text(
          context.t('camera.empty'),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 11.5, color: p.t3, height: 1.4),
        ),
      ],
    );
  }

  /// 右上角的「看原图 / 看译文」胶囊。
  ///
  /// 做成开关而不是「对比」二字：点之前就能看出会切到哪张。两态宽度只差
  /// 几个像素，切换时不横向跳动。
  Widget _compareChip() {
    final onOrigin = _showOrigin;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleOrigin,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: onOrigin ? Colors.white : const Color(0xCC1E1E20),
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          context.t(onOrigin ? 'camera.viewTranslation' : 'camera.viewOrigin'),
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: onOrigin ? const Color(0xFF18181A) : Colors.white,
          ),
        ),
      ),
    );
  }

  /// 已拍摄后的图层：图片 + 原型遮罩 + 胶囊。
  ///
  /// 有实拍尺寸时用 `Positioned.fromRect` 把图片画在 contain 的实际矩形里，
  /// 再用同一矩形把每块译文换算回原位；拿不到尺寸就退回 cover + 两处固定胶囊。
  List<Widget> _shotLayers(Palette p) {
    final bytes = _shotBytes;

    // 原地替换成功：显示渲染后的整图，不再叠胶囊/遮罩。
    final rendered = _renderedImage;
    if (rendered != null) {
      final origin = _shotBytes;
      // 没有原图字节（示例图降级态）就没什么可切的，直接显示译文。
      if (origin == null) {
        return [
          RawImage(
            image: rendered,
            fit: BoxFit.cover,
            key: const Key('camera-translated'),
          ),
        ];
      }
      // 两张图同时常驻、只切透明度，见 [CameraFlip] 的说明。
      return [
        CameraFlip(origin: origin, translated: rendered, showOrigin: _showOrigin),
      ];
    }

    final picture = bytes != null
        ? Image.memory(bytes, fit: BoxFit.cover, gaplessPlayback: true)
        : Image.asset('packages/kunjingai_offline_translate/assets/images/cam-sign.jpg', fit: BoxFit.cover);

    // 实拍照片上**永远不叠任何气泡**，逐块译文胶囊也不例外。
    //
    // 译文在这页只有一种呈现方式：画进图里（原地替换）。渲染没跑完、或者
    // 渲染失败时，宁可只给原图 + 一句说明，也不拿黑块把原文盖住 —— 用户
    // 反馈的那张书页封面就是被四个黑块压住了标题，连"要翻的是哪一行"都
    // 看不出来。历史详情里的旧记录仍按 blocks 叠加，那是另一条路径。
    if (!_demoMode) return [picture];

    // 演示态（无相机 / 桌面 / 测试，画面是内置示例图）才用原型的两处固定
    // 胶囊：那是为了「没有相机也能演示」，不是把假数据当识别结果。内容为空
    // 就不画，避免冒出与照片毫无关系的假气泡。
    return [
      picture,
      // 原型 .scrim：rgba(0,0,0,.1) -> rgba(0,0,0,.45) 渐变遮罩
      const DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0x1A000000), Color(0x73000000)],
          ),
        ),
      ),
      if (_src.isNotEmpty)
        Align(alignment: const Alignment(0, -0.4), child: ShotPill(text: _src)),
      if (_mt.isNotEmpty)
        Align(alignment: const Alignment(0.76, 0.48), child: ShotPill(text: _mt)),
    ];
  }
}

/// 取景态的画面引导：**一行小字**，无框无线。
///
/// 单独抽成公开 widget 是为了可单测 —— 取景态要真机 CameraController 才能进，
/// widget 测试里泵不出来；把这一层独立出来就能直接 pump 验证文案与样式。
///
/// 2026-12-10 真机改版（两轮反馈合起来的结果）：
/// 1. 原来是「橙色描边方框 + 17px 大字」→ 用户要求**删掉方框**。方框会被读成
///    "要拍的范围"，可拍照翻译并不受它约束（九宫格才是取景语义），框线还正好
///    压在要识别的文字上；
/// 2. 改成「一条橙色横线 + 压在线上小字」后 → 用户要求**线也去掉**。
///    留下的只有那句提示：它指的是九宫格那几根线，不需要我们再画一根。
///
/// 所以现在刻意保持"零装饰"：不加背景、不加边框、不加引线。取景态画面上任何
/// 多出来的形状都会被当成拍摄约束，用户的字反而被压住。
class CameraFramingHint extends StatelessWidget {
  /// 引导字号。17 在真机上压住了键盘上的字母（用户就是这么反馈的），
  /// 降到 12 之后用户仍嫌大，再降到 10 —— 这基本是下限：再小在白字 + 轻阴影
  /// 下会发虚，反而变成画面上的噪点。
  static const double fontSize = 10;

  const CameraFramingHint({super.key});

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      // 纵向位置：九宫格两条横线落在画面 1/3 与 2/3 处。用户要求「放在**第一条**
      // 横线的下面」—— 就是画面 1/3 那条，不是最后一条。y=-0.29 → 画面 35.5%，
      // 字顶距线约 18px：贴在第一格下沿外侧，既不在线上，也不落到第二格中央去。
      child: Align(
        alignment: const Alignment(0, -0.29),
        child: FractionallySizedBox(
          widthFactor: 0.74,
          child: Text(
            context.t('camera.framingHint'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: fontSize,
              height: 1.0,
              fontWeight: FontWeight.w500,
              color: Color(0xFFEDEDED),
              shadows: [
                // 阴影跟着字号一起收：10 号字配 blur 3 会把自己糊成一团，
                // 2 刚好托出轮廓、又不脏。
                Shadow(
                  offset: Offset(0, 1),
                  blurRadius: 2,
                  color: Color(0x99000000),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ActionBtn extends StatelessWidget {
  final String label, icon;
  final bool primary;

  /// 不可点时置灰、并且真的不响应 —— 空态下「保存图片」原来照样是绿底可点，
  /// 点完只弹一句「请先拍摄」，等于骗用户按一次。
  final bool enabled;
  final Palette p;
  final VoidCallback onTap;
  const _ActionBtn({
    required this.label,
    required this.icon,
    required this.primary,
    required this.p,
    required this.onTap,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final solid = enabled && primary;
    final fg = !enabled
        ? p.t3.withValues(alpha: 0.5)
        : (primary ? p.onAccent : p.t1);
    return GestureDetector(
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        decoration: BoxDecoration(
          color: solid ? p.accent : p.t3.withValues(alpha: 0.06),
          border: solid ? null : Border.all(color: p.line),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            ProtoIconWidget(icon, size: 18, color: fg),
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: fg)),
          ],
        ),
      ),
    );
  }
}

/// 空态的四角取景角标。
///
/// 用 L 形而不是整圈虚线：虚线框读起来像「上传区」，而四角开口在相机类界面
/// 里已经是「取景区」的固定语汇，同时不把画面切成一块封闭的灰盒子。
class _CornerMarksPainter extends CustomPainter {
  const _CornerMarksPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const inset = 16.0;
    const len = 26.0;
    const r = 10.0;

    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final l = inset;
    final t = inset;
    final rt = size.width - inset;
    final b = size.height - inset;
    final radius = Radius.circular(r);

    // 左上
    canvas.drawPath(
      Path()
        ..moveTo(l, t + len)
        ..lineTo(l, t + r)
        ..arcToPoint(Offset(l + r, t), radius: radius)
        ..lineTo(l + len, t),
      paint,
    );
    // 右上
    canvas.drawPath(
      Path()
        ..moveTo(rt - len, t)
        ..lineTo(rt - r, t)
        ..arcToPoint(Offset(rt, t + r), radius: radius)
        ..lineTo(rt, t + len),
      paint,
    );
    // 右下
    canvas.drawPath(
      Path()
        ..moveTo(rt, b - len)
        ..lineTo(rt, b - r)
        ..arcToPoint(Offset(rt - r, b), radius: radius)
        ..lineTo(rt - len, b),
      paint,
    );
    // 左下
    canvas.drawPath(
      Path()
        ..moveTo(l + len, b)
        ..lineTo(l + r, b)
        ..arcToPoint(Offset(l, b - r), radius: radius)
        ..lineTo(l, b - len),
      paint,
    );
  }

  @override
  bool shouldRepaint(_CornerMarksPainter old) => old.color != color;
}

/// 让相机预览按 cover 铺满取景框。
///
/// [CameraController.value.previewSize] 是**横向**尺寸（宽 > 高）。竖屏下
/// 直接把 `CameraPreview` 塞进 3:4 的框，会得到 90° 旋转或横向压扁的画面 ——
/// 必须先把宽高对调，再交给 `FittedBox` 做 cover 裁切。
///
/// 用 cover 而不是 contain：传感器比例（4:3）和取景框（3:4）只在竖拍时相等，
/// contain 会在两侧留黑边，取景框里出现黑边比裁掉一点边缘难看得多。
class _CoverPreview extends StatelessWidget {
  const _CoverPreview({required this.controller});

  final CameraController controller;

  @override
  Widget build(BuildContext context) {
    final size = controller.value.previewSize;
    if (size == null || size.width <= 0 || size.height <= 0) {
      return CameraPreview(controller);
    }
    return ClipRect(
      child: SizedBox.expand(
        child: FittedBox(
          fit: BoxFit.cover,
          clipBehavior: Clip.hardEdge,
          child: SizedBox(
            width: size.height,
            height: size.width,
            child: CameraPreview(controller),
          ),
        ),
      ),
    );
  }
}

/// OCR 用的最大边长。和原来 `image_picker.maxWidth: 2048` 同一个口径：
/// 再大对识别没有增益，只换来解码耗时和内存峰值。
const int _maxShotWidth = 2048;

/// 快门后的「转正 + 缩图 + 重编码」。由 [compute] 扔到 isolate 里跑。
///
/// 三件事缺一不可：
/// 1. `bakeOrientation`：相机给的是**带 EXIF** 的原图，而 Flutter 解码位图
///    不转方向、ML Kit 会按 EXIF 转 —— 不把方向烘进像素，胶囊会整体偏转 90°。
///    这是以前 `imageQuality: 90` 顺带帮我们做掉的事，自建相机后要自己补。
/// 2. 缩到 2048：4~8MB 的原图解码 + 识别，2GB 机型会直接被系统杀掉。
/// 3. 重新编码 JPEG 90：与旧链路压缩率一致，历史里的对比图看起来不会突然变糊。
Uint8List shrinkShotForOcr(Uint8List raw) {
  final decoded = img.decodeImage(raw);
  if (decoded == null) return raw;
  var out = img.bakeOrientation(decoded);
  if (out.width > _maxShotWidth) {
    out = img.copyResize(
      out,
      width: _maxShotWidth,
      interpolation: img.Interpolation.average,
    );
  }
  return img.encodeJpg(out, quality: 90);
}
