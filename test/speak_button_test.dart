import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/tokens.dart';
import 'package:kunjingai_offline_translate/src/engine/tts/tts_service.dart';
import 'package:kunjingai_offline_translate/src/features/shared/proto_widgets.dart';

void main() {
  tearDown(() {
    TtsService.instance.speaking.value = null;
    TtsService.instance.preparing.value = null;
  });

  testWidgets('气泡：空闲是喇叭可点，播报中换波形且点击无效', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: ChatBubble(
            src: '你现在在哪里？',
            mt: 'Where are you now?',
            onSpeak: () => taps++,
          ),
        ),
      ),
    ));

    expect(find.byType(SpeakingWaves), findsNothing, reason: '没播时报错图标');

    await tester.tap(find.byType(SpeakCircle));
    expect(taps, 1);

    // 模拟这一句开始播报
    TtsService.instance.speaking.value = const TtsUtterance('Where are you now?', null);
    await tester.pump();
    expect(find.byType(SpeakingWaves), findsOneWidget);

    await tester.tap(find.byType(SpeakCircle), warnIfMissed: false);
    await tester.pump();
    expect(taps, 1, reason: '播放中再点不能重复播报');

    // 停播后恢复可点
    TtsService.instance.speaking.value = null;
    await tester.pump();
    expect(find.byType(SpeakingWaves), findsNothing);
    await tester.tap(find.byType(SpeakCircle));
    expect(taps, 2);
  });

  testWidgets('占位气泡（识别中）不画喇叭、文字用弱色', (tester) async {
    // 回归：听译页取到一段音频会先挂一条空串占位（字要 1~2 秒才流出来），
    // 早期实现把它画成「一张空卡片 + 一个点不动的喇叭」，用户报「识别会有
    // 这样的空页面」。占位态必须是弱色文字、且没有喇叭。
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Column(children: [
          ChatBubble(src: '识别中…', mt: '', muted: true),
          ChatBubble(src: '三十岁的生。', mt: 'A thirty-year-old man.', onSpeak: null),
        ]),
      ),
    ));

    // 只有正常那条有喇叭。
    expect(find.byType(SpeakCircle), findsOneWidget);

    Color? colorOf(String text) => tester
        .widgetList<Text>(find.text(text))
        .first
        .style
        ?.color;
    expect(colorOf('识别中…'), isNotNull);
    expect(colorOf('识别中…'), isNot(colorOf('三十岁的生。')),
        reason: '占位态的文字必须比正文淡，否则看不出「还没出字」');
  });

  testWidgets('波形在动：两帧之间的柱高不同', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: SpeakingWaves(color: Colors.teal))),
    ));
    await tester.pump(const Duration(milliseconds: 60));

    List<double> heights() => tester
        .widgetList<Container>(
          find.descendant(of: find.byType(SpeakingWaves), matching: find.byType(Container)),
        )
        .map((c) => c.constraints!.maxHeight)
        .toList();

    final a = heights();
    expect(a.length, 3);
    await tester.pump(const Duration(milliseconds: 260));
    final b = heights();
    expect(b, isNot(equals(a)), reason: '波形必须逐帧变化，否则看着像卡住');

    // 别忘了收尾：repeat 的动画会留下 pending timer
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('播的是别人那句时，这条仍可点', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: ChatBubble(
            src: '你好，你好。',
            mt: 'Hello, hello.',
            onSpeak: () => taps++,
          ),
        ),
      ),
    ));

    TtsService.instance.speaking.value = const TtsUtterance('Where are you now?', null);
    await tester.pump();
    expect(find.byType(SpeakingWaves), findsNothing);

    await tester.tap(find.byType(SpeakCircle));
    expect(taps, 1, reason: '切换到另一句应该允许');
  });

  testWidgets('合成中转圈（不是喇叭也不是波形），且点击无效', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: ChatBubble(
            src: '你来吗？',
            mt: 'Are you coming?',
            onSpeak: () => taps++,
          ),
        ),
      ),
    ));

    // 还没合成完：325MB 会话上要 1~2s，这段时间不给反馈用户会以为坏了。
    TtsService.instance.preparing.value = const TtsUtterance('Are you coming?', null);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(SpeakingWaves), findsNothing, reason: '还没出声，不能装成在播');

    await tester.tap(find.byType(SpeakCircle), warnIfMissed: false);
    await tester.pump();
    expect(taps, 0, reason: '合成中再点会重复起任务');

    // 出声了：转圈换波形
    TtsService.instance.preparing.value = null;
    TtsService.instance.speaking.value = const TtsUtterance('Are you coming?', null);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(SpeakingWaves), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    TtsService.instance.speaking.value = null;
  });

  test('stop() 会把播放状态清掉（没建播放器也不会抛）', () async {
    TtsService.instance.speaking.value = const TtsUtterance('Hello', null);
    await TtsService.instance.stop();
    expect(TtsService.instance.speaking.value, isNull);
  });

  group('触摸热区', () {
    // 用户反馈过两次「这个位置经常点不到」：圆本身 40px，热区一开始也是 40，
    // 比 Material 建议的 48 下限还小一圈；提到 48 后真机回看仍然不好点，
    // 最终定在 56。
    //
    // 注：断言写 56 而不是 48，是为了让「以后谁把热区改回去」能立刻炸出来。
    const minHit = 56.0;

    Future<Rect> pumpAt(WidgetTester tester, double size) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: SpeakCircle(size: size, iconSize: 19, playing: false, onTap: () {}, p: Palette.light),
          ),
        ),
      ));
      return tester.getRect(find.byType(SpeakCircle));
    }

    testWidgets('40 的圆，热区至少 56', (tester) async {
      final r = await pumpAt(tester, 40);
      expect(r.width, greaterThanOrEqualTo(minHit));
      expect(r.height, greaterThanOrEqualTo(minHit));
    });

    testWidgets('更小的圆（列表里的 32）也不低于 56', (tester) async {
      final r = await pumpAt(tester, 32);
      expect(r.width, greaterThanOrEqualTo(minHit));
      expect(r.height, greaterThanOrEqualTo(minHit));
    });

    testWidgets('点在圆的边缘仍然能触发', (tester) async {
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: SpeakCircle(size: 40, iconSize: 19, playing: false, onTap: () => taps++, p: Palette.light),
          ),
        ),
      ));
      final c = tester.getCenter(find.byType(SpeakCircle));
      // 圆心外 26px：已经出了 40 的圆（半径 20），但在 56 的热区内（半径 28）。
      await tester.tapAt(c + const Offset(26, 0));
      await tester.pump();
      expect(taps, 1, reason: '圆外一圈也应该可点');
    });

    testWidgets('播放中尺寸不缩水，避免波形出现时挤动周围元素', (tester) async {
      final idle = await pumpAt(tester, 40);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: SpeakCircle(size: 40, iconSize: 19, playing: true, onTap: null, p: Palette.light),
          ),
        ),
      ));
      final playing = tester.getRect(find.byType(SpeakCircle));
      expect(playing.size, idle.size);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('整块气泡可点（记录详情）', () {
    /// 挂一个气泡，返回计数变量本身（测试里读 `.value`）。
    Future<ValueNotifier<int>> pumpBubble(
      WidgetTester tester, {
      required bool tapAnywhere,
    }) async {
      final taps = ValueNotifier(0);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: ChatBubble(
              src: '你现在在哪里？',
              mt: 'Where are you now?',
              onSpeak: () => taps.value++,
              tapAnywhere: tapAnywhere,
            ),
          ),
        ),
      ));
      return taps;
    }

    testWidgets('默认不开：点原文不播报', (tester) async {
      final taps = await pumpBubble(tester, tapAnywhere: false);
      await tester.tap(find.text('你现在在哪里？'));
      await tester.pump();
      expect(taps.value, 0, reason: '听译页录音时会滚动，不能整块可点');
    });

    testWidgets('开了之后：点原文也能播报', (tester) async {
      final taps = await pumpBubble(tester, tapAnywhere: true);
      await tester.tap(find.text('你现在在哪里？'));
      await tester.pump();
      expect(taps.value, 1);
    });

    testWidgets('开了之后：点喇叭只触发一次，不会连着念两遍', (tester) async {
      final taps = await pumpBubble(tester, tapAnywhere: true);
      await tester.tap(find.byType(SpeakCircle));
      await tester.pump();
      expect(taps.value, 1, reason: '内外两层手势不能叠加');
    });

    testWidgets('播报中整块也不可点', (tester) async {
      final taps = await pumpBubble(tester, tapAnywhere: true);
      TtsService.instance.speaking.value = const TtsUtterance('Where are you now?', null);
      await tester.pump();
      await tester.tap(find.text('Where are you now?'), warnIfMissed: false);
      await tester.pump();
      expect(taps.value, 0, reason: '正在念这句，再点会打断重来');
      await tester.pumpWidget(const SizedBox.shrink());
      TtsService.instance.speaking.value = null;
    });

    testWidgets('没译文（onSpeak 为 null）时整块也不可点', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: ChatBubble(src: '……', mt: '', tapAnywhere: true),
          ),
        ),
      ));
      // 不崩、不触发播报即可（onSpeak 为 null，没有可回调的对象）。
      await tester.tap(find.text('……'));
      await tester.pump();
      expect(find.text('……'), findsOneWidget);
    });
  });

  group('同一句出现两条（用户真把「我们回家吃饭」说了两遍）', () {
    // 真机截图反馈：两条一模一样的译文同时变成波形、同时被禁点，
    // 看起来像「两个一起播」。根因是播报状态按**文本**匹配。
    test('matches：有身份时只认身份，绝不退回文本', () {
      const active = TtsUtterance('同样的话', 7);
      expect(TtsService.matches(active, text: '同样的话', tag: 7), isTrue);
      expect(TtsService.matches(active, text: '同样的话', tag: 8), isFalse,
          reason: '文本相同但不是我这条，不能亮');
      expect(TtsService.matches(active, text: '同样的话'), isFalse,
          reason: '在播的那条有身份时，没给身份的调用点也不能靠文本冒充它');
      expect(TtsService.matches(null, text: '同样的话', tag: 7), isFalse);
      expect(
        TtsService.matches(const TtsUtterance('同样的话', null), text: '同样的话'),
        isTrue,
        reason: '没传 tag 的调用点（文字页、历史卡片）仍按文本比',
      );
    });

    testWidgets('只有正在念的那条亮波形，另一条仍可点', (tester) async {
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ChatBubble(
                src: 'We go to home to eat.',
                mt: '我们回家吃饭。',
                speakTag: 1,
                onSpeak: () => taps += 1,
              ),
              ChatBubble(
                src: 'We go to home to eat.',
                mt: '我们回家吃饭。',
                speakTag: 2,
                onSpeak: () => taps += 10,
              ),
            ]),
          ),
        ),
      ));

      // 第二条在念
      TtsService.instance.speaking.value = const TtsUtterance('我们回家吃饭。', 2);
      await tester.pump();

      expect(find.byType(SpeakingWaves), findsOneWidget,
          reason: '文本一样，但只有 id=2 那条在播');

      // 第一条仍在空闲：点它应该能播（+1）
      await tester.tap(find.byType(SpeakCircle).first);
      await tester.pump();
      expect(taps, 1, reason: '另一条不该被一起禁点');

      // 正在念的那条点了没反应
      await tester.tap(find.byType(SpeakCircle).last, warnIfMissed: false);
      await tester.pump();
      expect(taps, 1, reason: '在播的那条再点不能重复播报');
    });
  });
}
