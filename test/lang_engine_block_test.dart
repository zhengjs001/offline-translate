import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kunjingai_offline_translate/src/app/theme.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/l10n/app_strings.dart';
import 'package:kunjingai_offline_translate/src/core/network_probe.dart';
import 'package:kunjingai_offline_translate/src/engine/mlkit_engine.dart';
import 'package:kunjingai_offline_translate/src/features/resources/resources_page.dart';

import 'support/system_channel_stub.dart';

/// 设备级不可用要**在用户点之前**说清楚。
///
/// 改之前：无 GMS 的机器照样显示一排「下载」按钮，用户挨个点、每个等十几秒、
/// 每个都失败一次，最后才知道这台机器根本下不了。
/// 改之后：进页面就出提示条，写明原因和处置方向。
void main() {
  setUp(() {
    // 资源页的掉网观察用 periodic Timer，测试里必须走 override。
    NetworkProbe.overrideForTest = () async => true;
  });
  tearDown(() {
    NetworkProbe.overrideForTest = null;
    restoreSystemChannelStub();
  });

  Future<AppState> pumpResources(WidgetTester tester) async {
    // ML Kit 的通道也要桩：hasGms=true 的用例会走到 ModelManager，
    // 未注册的通道在测试进程里永远不回包，只能靠 5s timeout 收敛，
    // 留下的悬挂 Timer 会让用例收尾失败。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('google_mlkit_on_device_translator'),
      (call) async {
        if (call.method == 'nlp#manageLanguageModelModels') {
          final args = (call.arguments as Map).cast<String, dynamic>();
          if (args['task'] == 'check') return false;
          return true;
        }
        return null;
      },
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('google_mlkit_on_device_translator'),
        null,
      );
    });

    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState();
    await tester.pumpWidget(AppScope(
      state: state,
      child: MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('zh'),
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: const [
          AppStringsDelegate(),
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: ResourcesPage(engine: MlkitTranslatorEngine()),
      ),
    ));
    await tester.pumpAndSettle();
    return state;
  }

  testWidgets('无 GMS：进页面就出提示条，而不是让用户逐个点失败', (tester) async {
    installSystemChannelStub(hasGms: false);
    final state = await pumpResources(tester);

    expect(
      find.textContaining('未安装 Google 服务'),
      findsOneWidget,
      reason: '设备级不可用必须前置告知',
    );
    state.langRetry.cancelAll();
  });

  testWidgets('有 GMS 但没有异常：不出误报提示条', (tester) async {
    // 默认桩 hasGms=false 已经覆盖了「不可用」，这里反过来钉住「可用时别乱提示」。
    installSystemChannelStub(hasGms: true);
    final state = await pumpResources(tester);

    expect(find.textContaining('未安装 Google 服务'), findsNothing);
    state.langRetry.cancelAll();
  });
}
