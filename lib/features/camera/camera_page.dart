import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/gallery_saver.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../domain/pipeline_a.dart';
import '../../domain/shot_layout.dart';
import '../../domain/shot_render.dart';
import '../../engine/mlkit_engine.dart';
import '../../engine/translator_engine.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';
import '../shared/shot_overlay.dart';

/// 高保真原型 s-camera：语种栏 + 拍照预览 + 译文胶囊叠加 + 重拍/保存，1:1 还原。
///
/// W7：拍摄后走真实链路（OCR → 管线 A 翻译）。
/// W11：接真实相机取景；按 `BoxFit.contain` 的**实际绘制矩形**把每块译文贴回
/// 原位置；原图落盘并在历史详情里做「拍照前 / 拍照后」对比。
///
/// 降级链（保证任何机型都能用，且不破坏原型 1:1）：
///   无相机 / 无权限 / 非 Android-iOS 环境 → 退回原型示例图；
///   无 GMS / 无 ML Kit 通道 → 保留原型示例文案，胶囊回到两个固定位。
class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  bool _shot = false;
  bool _saved = false;

  /// 识别 / 翻译进行中：只用于防重入，不加任何原型没有的加载态。
  bool _busy = false;

  /// 实拍图字节（相机成功时非空；退回示例图时为 null）。
  Uint8List? _shotBytes;

  /// 实拍图解码后的像素尺寸，用于 contain 留白换算。
  ui.Size? _imgSize;

  /// 译文原地替换后的图片。非空时预览直接显示它，不再浮胶囊。
  Uint8List? _renderedBytes;

  /// 是否正在看「原图」。
  ///
  /// 只影响显示，不影响任何落盘动作：保存图片和存历史永远用
  /// [_renderedBytes]，否则用户在原文态点保存会拿到一张全英文的图，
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

  final TranslatorEngine _engine = MlkitTranslatorEngine();
  late final PipelineA _pipeline = PipelineA(_engine);
  final OcrService _ocr = MlkitOcrService();
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    // 未保存判据 1:1 对齐原型：`hasUnsaved()` 对 camera 只判 `camShot===true`，
    // **不参考 camSaved**。所以点过「保存图片」之后再返回，仍然要弹
    // 「保存本次翻译？」—— 之前写成 `_shot && !_saved` 就把它吞掉了，
    // 表现为「保存后返回没有任何提示」。
    AppNav.registerUnsaved(
      AppRoutes.camera,
      () => _shot,
      // 弹窗里选「保存并返回」走这里的真实内容；已存过则空转，不重复记一条。
      onSave: _saveFromLeave,
      onSaved: () => _saved = true,
    );
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.camera);
    _engine.dispose();
    _ocr.dispose();
    super.dispose();
  }

  /// 拍摄：先取真实相机，取不到再退回内置示例图。
  ///
  /// 三种情形要分开处理：
  /// 1. 平台没有相机通道（桌面 / 测试环境）→ 直接用示例图走完整链路，保证可演示；
  /// 2. 用户取消拍照（返回 null）→ 什么都不做，不能把预览切成已拍摄态；
  /// 3. 相机异常 / 权限被拒 → 退回示例图，按钮不能点了没反应。
  Future<void> _shoot() async {
    if (_shot || _busy) return;

    Uint8List? bytes;
    var cancelled = false;
    var unavailable = false;
    if (_hasCamera) {
      // 相机 Intent 起不来（部分 OEM 相机要求带 output 才会响应）时，
      // image_picker 也会**立刻**回 null —— 和用户取消长得一模一样。
      // 用耗时区分：1 秒内返回的连相机都没打开，一定不是人手取消。
      final sw = Stopwatch()..start();
      try {
        // imageQuality < 100 会让 image_picker 在平台侧重编码：EXIF 方向被**烘焙
        // 进像素**并去掉 orientation 标记。这很关键 —— ML Kit 按 EXIF 旋转后的
        // 坐标出包围盒，而 Flutter 解码位图不转方向，两者基准不一致时胶囊会整体
        // 偏转 90°。重编码后两边都以「正立像素」为基准，才不会各说各话。
        final x = await _picker.pickImage(
          source: ImageSource.camera,
          imageQuality: 90,
          maxWidth: 2048,
        );
        if (x == null) {
          if (sw.elapsedMilliseconds < _cancelFloorMs) {
            unavailable = true; // 相机没打开：不是用户取消
          } else {
            cancelled = true; // 用户取消：保持拍摄前状态
          }
        } else {
          bytes = await x.readAsBytes();
        }
      } catch (_) {
        // 权限被拒 / 通道异常：退回示例图，按钮不能点了没反应。
        unavailable = true;
      }
    }
    if (cancelled) return;

    if (!mounted) return;
    if (unavailable) {
      showProtoToast(context, context.t('toast.camFallback'));
    }
    setState(() => _resetShot(shot: true, bytes: bytes));
    await _recognizeShot(bytes);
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
    _renderedBytes = null;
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
  /// 由比例推高度，再让外层 [Flexible] 兜住可用高度：任何屏、任何照片
  /// 比例都铺满，不变形也不裁字。
  ///
  /// [_imgSize] 为空（相册图还没解码完、解码失败）时按 3:4 兜底，
  /// 不能返回 0 或 NaN —— AspectRatio 会直接抛断言。
  double get _frameRatio {
    final s = _imgSize;
    if (s == null || s.height <= 0 || s.width <= 0) return 3 / 4;
    return s.width / s.height;
  }

  /// 在原文态与译文态之间切换。没有译文就什么都不做（胶囊本身不渲染）。
  void _toggleOrigin() {
    if (_renderedBytes == null) return;
    setState(() => _showOrigin = !_showOrigin);
  }

  /// 从系统相册选一张图走同一条识别链路（真机走查用：相机视野暗时可用相册图）。
  Future<void> _pickFromGallery() async {
    if (_busy) return;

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

  /// 判定「不是用户取消」的耗时下限：低于这个时长连相机都没来得及打开。
  static const int _cancelFloorMs = 900;

  void _reshoot() {
    setState(() {
      _resetShot(shot: false);
      _src = '';
      _mt = '';
      _blockCount = 0;
    });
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

  /// 把译文原地写回原图；失败时保留原图 + 旧胶囊作为降级。
  Future<void> _renderReplaced(Uint8List bytes, List<ShotBlock> blocks) async {
    // 目标语要传进去：中英双语的书页上，中文那行本来就不用翻，靠它挡掉
    // 「擦掉重画一遍」的白工（真机上表现为一行印刷体被换成系统粗黑体）。
    final tgt = mounted ? AppScope.of(context).langPair(AppRoutes.camera).$2 : null;
    final rendered = await renderTranslatedShot(
      bytes: bytes,
      blocks: blocks,
      tgtLang: tgt,
    );
    if (!mounted || rendered == null) return;
    setState(() => _renderedBytes = rendered);
  }

  Future<void> _recognizeShot(Uint8List? shotBytes) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final Uint8List bytes;
      if (shotBytes != null) {
        bytes = shotBytes;
        final size = await _decodeSize(bytes);
        if (mounted) setState(() => _imgSize = size);
      } else {
        // 降级：用内置示例图，保证无相机设备也能演示完整链路。
        final data = await rootBundle.load('assets/images/cam-sign.jpg');
        bytes = data.buffer.asUint8List();
        final size = await _decodeSize(bytes);
        if (mounted) setState(() => _imgSize = size);
      }

      final ocr = await _ocr.recognizeBytes(bytes);
      if (!mounted) return;
      final pair = AppScope.of(context).langPair(AppRoutes.camera);
      // 历史 meta 的「N 句」按 OCR 识别到的块数算（不是叠加的块数）。
      final totalBlocks = ocr.blocks.where((b) => b.text.trim().isNotEmpty).length;

      // 逐块翻译（W11）：每块贴回它原来所在的包围盒。
      final blocks = await _pipeline.translateShotBlocks(
        ocr,
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
      if (!mounted) return;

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
          setState(() {
            _blocks = blocks;
            _src = head!.src;
            _mt = head.mt!;
            _blockCount = totalBlocks == 0 ? blocks.length : totalBlocks;
          });
          await _renderReplaced(bytes, blocks);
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
      if (!mounted) return;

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
        showProtoToast(context, _failureText(r.failure));
      }
    } catch (_) {
      // 无 ML Kit 通道 / 无 GMS / 资源读取失败。
      // 演示态保留原型文案（示例图配示例字自洽），真实照片一律清空。
      _clearRecognized(noText: false);
    } finally {
      if (mounted) setState(() => _busy = false);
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
    );
    if (picked == null || !mounted) return;
    // 撞车不提示也不拒绝：setLang 会把另一侧静默换成默认语言。
    state.setLang(AppRoutes.camera, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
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
  Future<String?> _persistRendered(Uint8List? bytes, String stamp) async {
    if (bytes == null) return null;
    try {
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

  /// 返回弹窗里选「保存并返回」：只补写历史，不碰相册。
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
    final renderedPath = await _persistRendered(_renderedBytes, fileStamp);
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
        final data = await rootBundle.load('assets/images/cam-sign.jpg');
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

  @override
  Widget build(BuildContext context) {
    final p = Tokens.of(context);
    return Scaffold(
      // ProtoTopNav 自带 52px 顶部 padding（原型 .topnav），不能再叠 SafeArea 状态栏高度。
      body: SafeArea(top: false,
        child: Column(
          children: [
            ProtoTopNav(title: context.t('camera.title'), routeName: AppRoutes.home),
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
                    // 原型高度 340，但横屏 390 高需可收缩，避免溢出。
                    Flexible(child: _preview(p: p)),
                    Padding(
                      padding: const EdgeInsets.only(top: 20, bottom: 28),
                      // 三个按钮都按内容自适应宽度，文案一长（英文 Save Image 比
                      // 中文「保存图片」宽）整行就会顶出屏幕右缘被裁掉。
                      // scaleDown 兜底：放得下时 1:1 不变形，放不下整体等比缩小，
                      // 绝不溢出、也不换行（保持原型的一行三按钮）。
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _ActionBtn(
                              // 文案恒为「拍摄」，不再在「拍摄 / 重拍」之间跳。
                              // 用户拍完想再来一张时，图标、位置、文字全都没动过；
                              // 之前变成「重拍」等于让按钮换了个身份，得重新找。
                              // 行为仍按状态分流：没图就拍，有图就清空重拍。
                              label: context.t('camera.shoot'),
                              icon: 'camera',
                              primary: false,
                              p: p,
                              onTap: _shot ? _reshoot : _shoot,
                            ),
                            const SizedBox(width: 8),
                            _ActionBtn(label: context.t('camera.gallery'), icon: 'folder', primary: false, p: p, onTap: _pickFromGallery),
                            const SizedBox(width: 8),
                            _ActionBtn(label: context.t('camera.save'), icon: 'download', primary: true, p: p, onTap: _savePhoto),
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
    );
  }

  Widget _preview({required Palette p}) {
    return GestureDetector(
      // 测试与自动化用稳定锚点：没图时点预览区 = 拍摄。
      key: const Key('camera-preview'),
      // 有译图后点整张 = 切原图，不再是重拍。之前这里恒为 `_shoot`，
      // 用户想看原图点一下图，译文直接被清空，等于误删。
      onTap: _renderedBytes == null ? _shoot : _toggleOrigin,
      child: AspectRatio(
        aspectRatio: _frameRatio,
        child: Container(
          width: double.infinity,
          height: double.infinity,
          decoration: BoxDecoration(border: Border.all(color: p.line), borderRadius: BorderRadius.circular(22)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 空态：浅色底 + 四角取景角标 + 图标与两行提示。
              //
              // 这里原本是 `#2A2620 → #171512` 的深褐渐变。那块占了大半屏，
              // 在浅色页面里像一个挖空的洞，且和「拍照后是浅色书页」的实际
              // 结果反差过大。改成与页面同色的白底，靠角标界定可点区域。
              if (!_shot) ...[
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
              if (_shot) ..._shotLayers(p),
              // 对比入口：压在图上层，不参与布局，出现/消失不会让框跳动。
              // 只在有译图时渲染 —— 空态和识别中没有可对比的对象。
              if (_renderedBytes != null)
                Positioned(top: 12, right: 12, child: _compareChip()),
            ],
          ),
        ),
      ),
      ),
    );
  }

  /// 空态中央的相机图标与两行提示。
  ///
  /// 副文案不是凑数：这个功能是「把原文替换成译文」，不是「另外给一段译文」。
  /// 不说清的话，第一次用的人会以为拍完还要再点一下才能看译文。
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
          style: TextStyle(fontSize: 14, color: p.t2, height: 1.4),
        ),
        const SizedBox(height: 8),
        Text(
          context.t('camera.emptySub'),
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
    final imgSize = _imgSize;
    final blocks = _blocks;

    // 原地替换成功：显示渲染后的整图，不再叠胶囊/遮罩。
    // 用 contain 让 Flutter 按原图比例绘制，四周留白与替换用的像素坐标无关。
    final rendered = _renderedBytes;
    if (rendered != null) {
      final shown = Image.memory(rendered, fit: BoxFit.contain, gaplessPlayback: true);
      final origin = _shotBytes;
      // 没有原图字节（示例图降级态）就没什么可切的，直接显示译文。
      if (origin == null) return [shown];
      // 两张图尺寸完全一致（原地替换的输出尺寸等于输入），叠着淡入不会错位。
      // 硬切会像屏幕刷新出错，120ms 的交叉淡化才像一次「翻面」。
      return [
        AnimatedCrossFade(
          duration: const Duration(milliseconds: 120),
          firstChild: shown,
          secondChild: Image.memory(origin, fit: BoxFit.contain, gaplessPlayback: true),
          crossFadeState: _showOrigin ? CrossFadeState.showSecond : CrossFadeState.showFirst,
        ),
      ];
    }

    final picture = bytes != null
        ? Image.memory(bytes, fit: BoxFit.contain, gaplessPlayback: true)
        : Image.asset('assets/images/cam-sign.jpg', fit: BoxFit.cover);

    // 原型 .scrim：rgba(0,0,0,.1) -> rgba(0,0,0,.45) 渐变遮罩
    const scrim = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x1A000000), Color(0x73000000)],
        ),
      ),
    );

    // 判据用「有没有能贴回原位的译文」，而不是 blocks 是否为空：
    // OCR 认出了原文但整段翻译失败时 blocks 非空、却一个胶囊都画不出来，
    // 那种情况要退回固定胶囊显示原文，不能让画面变成「有图无字」。
    final hasPlacedPill = blocks.any((b) => (b.mt ?? '').isNotEmpty);
    if (imgSize == null || !hasPlacedPill) {
      // 降级：原型两处固定胶囊（上原文 / 下译文）。
      // 内容为空就不画 —— 空字符串不能再占位，否则真机上会看到两个与照片
      // 毫无关系的假气泡。
      return [
        picture,
        scrim,
        if (_src.isNotEmpty)
          Align(alignment: const Alignment(0, -0.4), child: ShotPill(text: _src)),
        if (_mt.isNotEmpty)
          Align(alignment: const Alignment(0.76, 0.48), child: ShotPill(text: _mt)),
      ];
    }

    return [
      LayoutBuilder(
        builder: (context, c) {
          final box = Size(c.maxWidth, c.maxHeight);
          final imageRect = ShotLayout.containRect(image: imgSize, box: box);
          if (imageRect.width <= 0 || imageRect.height <= 0) {
            return picture;
          }
          // 图片与胶囊放在同一个「实际绘制矩形」里，两者共用一套坐标系：
          // 图片 BoxFit.fill 铺满该矩形，等价于外层 contain 的效果。
          return Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fromRect(
                rect: imageRect,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    bytes != null
                        ? Image.memory(bytes, fit: BoxFit.fill, gaplessPlayback: true)
                        : Image.asset('assets/images/cam-sign.jpg', fit: BoxFit.fill),
                    ShotPillLayer(
                      spots: [
                        for (final b in blocks)
                          if ((b.mt ?? '').isNotEmpty)
                            PillSpot(left: b.left, top: b.top, width: b.width, height: b.height, text: b.mt!),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
      scrim,
    ];
  }
}

class _ActionBtn extends StatelessWidget {
  final String label, icon;
  final bool primary;
  final Palette p;
  final VoidCallback onTap;
  const _ActionBtn({required this.label, required this.icon, required this.primary, required this.p, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 13),
        decoration: BoxDecoration(
          color: primary ? p.accent : p.t3.withValues(alpha: 0.06),
          border: primary ? null : Border.all(color: p.line),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            ProtoIconWidget(icon, size: 18, color: primary ? Colors.white : p.t1),
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: primary ? Colors.white : p.t1)),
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
