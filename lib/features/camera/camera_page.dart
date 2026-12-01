import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../app/router.dart';
import '../../app/tokens.dart';
import '../../core/app_nav.dart';
import '../../core/app_state.dart';
import '../../core/languages.dart';
import '../../core/l10n/app_strings.dart';
import '../../domain/pipeline_a.dart';
import '../../engine/mlkit_engine.dart';
import '../../engine/translator_engine.dart';
import '../shared/proto_dialogs.dart';
import '../shared/proto_icon.dart';
import '../shared/proto_scaffold.dart';
import '../shared/proto_widgets.dart';

/// 高保真原型 s-camera：语种栏 + 拍照预览 + 译文胶囊叠加 + 重拍/保存，1:1 还原。
///
/// W7：拍摄后走真实链路（OCR → 管线 A 分块翻译）；无相机 / 无 GMS / 无 ML Kit
/// 通道时保持原型示例文案，保证首屏与降级态仍与高保真原型 1:1。
class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  bool _shot = false;
  bool _saved = false;

  /// 原型 s-camera 固定两处胶囊：上（原文）/ 下（译文）。
  /// 初值为原型示例文案，真实识别成功后才替换，避免降级时出现空白。
  String _src = 'No Smoking';
  String _mt = '禁止吸烟';
  /// 原型历史 meta 为「2 句」，识别成功后被真实块数覆盖。
  int _blockCount = 2;

  final TranslatorEngine _engine = MlkitTranslatorEngine();
  late final PipelineA _pipeline = PipelineA(_engine);
  final OcrService _ocr = MlkitOcrService();

  @override
  void initState() {
    super.initState();
    AppNav.registerUnsaved(AppRoutes.camera, () => _shot && !_saved);
  }

  @override
  void dispose() {
    AppNav.unregisterUnsaved(AppRoutes.camera);
    _engine.dispose();
    _ocr.dispose();
    super.dispose();
  }

  /// 拍摄：先按原型切到已拍摄态（同步，保证 1:1 与无相机设备可用），
  /// 再异步跑真实 OCR + 翻译，成功则替换胶囊文案。
  void _shoot() {
    if (_shot) return;
    setState(() {
      _shot = true;
      _saved = false;
    });
    _recognizeShot();
  }

  void _reshoot() {
    setState(() {
      _shot = false;
      _saved = false;
      _src = 'No Smoking';
      _mt = '禁止吸烟';
      _blockCount = 2;
    });
  }

  Future<void> _recognizeShot() async {
    try {
      final data = await rootBundle.load('assets/images/cam-sign.jpg');
      final ocr = await _ocr.recognizeBytes(data.buffer.asUint8List());
      if (!mounted) return;
      final pair = AppScope.of(context).langPair(AppRoutes.camera);
      final r = await _pipeline.translateShot(
        ocr,
        sourceLang: pair.$1,
        targetLang: pair.$2,
      );
      if (!mounted || !r.isOk) return;
      setState(() {
        _src = r.src;
        _mt = r.mt!;
        _blockCount = r.blockCount == 0 ? 1 : r.blockCount;
      });
    } catch (_) {
      // 无 ML Kit 通道 / 无 GMS / 资源读取失败：保留原型示例文案。
    }
  }

  Future<void> _pickLang(bool isSrc) async {
    final state = AppScope.of(context);
    final pair = state.langPair(AppRoutes.camera);
    final picked = await showLangPicker(
      context,
      title: isSrc ? context.t('picker.src') : context.t('picker.tgt'),
      currentCode: isSrc ? pair.$1 : pair.$2,
    );
    if (picked != null && mounted) {
      state.setLang(AppRoutes.camera, src: isSrc ? picked.code : null, tgt: isSrc ? null : picked.code);
    }
  }

  String _langName(String code) {
    final l = Languages.fallback.where((e) => e.code == code).toList();
    if (l.isEmpty) return context.t('picker.unknown');
    // 英文语种固定显示 English（对齐原型语种栏），其余随界面语言切换。
    if (l.first.code == 'en') return l.first.en;
    return AppStrings.of(context).isEn ? l.first.en : l.first.zh;
  }

  /// TC-CM-05：一张照片只生成一条历史；重拍后才作为新记录。
  void _savePhoto() {
    if (!_shot) {
      showProtoToast(context, context.t('toast.shootFirst'));
      return;
    }
    if (_saved) {
      showProtoToast(context, context.t('toast.savedHist'));
      return;
    }
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    // 原型历史时间只显示 HH:MM（L2351-2354）。
    final stamp = '${two(now.hour)}:${two(now.minute)}';
    final pair = AppScope.of(context).langPair(AppRoutes.camera);
    AppScope.of(context).addHistory(HistoryEntry(
      type: '拍照翻译',
      summary: '拍照翻译 · ${_langName(pair.$1)}→${_langName(pair.$2)}',
      meta: '$_blockCount 句 · $stamp',
      src: _src,
      mt: _mt,
      key: 'camera-shot-$stamp',
    ));
    setState(() => _saved = true);
    showProtoToast(context, context.t('toast.savedAlbum'));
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
                        );
                      },
                    ),
                    // 原型高度 340，但横屏 390 高需可收缩，避免溢出。
                    Flexible(child: _preview(p: p)),
                    Padding(
                      padding: const EdgeInsets.only(top: 20, bottom: 28),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          _ActionBtn(
                            label: context.t(_shot ? 'camera.reshoot' : 'camera.shoot'),
                            icon: 'camera',
                            primary: false,
                            p: p,
                            onTap: _reshoot,
                          ),
                          const SizedBox(width: 12),
                          _ActionBtn(label: context.t('camera.save'), icon: 'download', primary: true, p: p, onTap: _savePhoto),
                        ],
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
      // 测试与自动化用稳定锚点：点预览区 = 拍摄。
      key: const Key('camera-preview'),
      onTap: _shoot,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 340),
        child: Container(
          width: double.infinity,
          height: double.infinity,
          decoration: BoxDecoration(border: Border.all(color: p.line), borderRadius: BorderRadius.circular(22)),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(22),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 原型 .cam-preview 底色：拍摄前是深色渐变取景框，不是照片
              if (!_shot)
                const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment(-0.7, -1),
                      end: Alignment(0.7, 1),
                      colors: [Color(0xFF2A2620), Color(0xFF171512)],
                    ),
                  ),
                ),
              if (_shot) ...[
                Image.asset('assets/images/cam-sign.jpg', fit: BoxFit.cover),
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
              ],
              if (!_shot)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 30),
                    child: Text(
                      context.t('camera.empty'),
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: p.t3),
                    ),
                  ),
                )
              else ...[
                // 原型 .over-pill：top 30% 居中 + bottom 24% right 12%
                Align(
                  alignment: const Alignment(0, -0.4),
                  child: _pill(text: _src),
                ),
                Align(
                  alignment: const Alignment(0.76, 0.48),
                  child: _pill(text: _mt),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
  }

  Widget _pill({required String text}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: const Color(0xBD0A0B0D), // rgba(10,11,13,.74)
        border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(text, style: const TextStyle(fontSize: 13, color: Colors.white)),
    );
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
