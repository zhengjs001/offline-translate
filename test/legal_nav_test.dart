import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:offline_translate/app/app.dart';
import 'package:kunjingai_offline_translate/src/app/routes.dart';
import 'package:kunjingai_offline_translate/src/core/app_links.dart';
import 'package:kunjingai_offline_translate/src/core/app_state.dart';
import 'package:kunjingai_offline_translate/src/core/prefs.dart';
import 'package:kunjingai_offline_translate/src/features/about/legal_page.dart';
import 'package:kunjingai_offline_translate/src/features/home/home_page.dart';

/// 协议页导航策略（合规回归）：
/// 点「用户协议 / 隐私政策」必须在 App 内打开，绝不能被踢到系统浏览器。
///
/// 线上出过一次：`cdn2.dhefeng.com` 301 到 `dhefeng.com`，旧实现按 host 比对，
/// 把重定向后的地址当成外链直接 `launchUrl(externalApplication)`。
void main() {
  group('isWebNavigationScheme', () {
    test('http / https 留在 App 内', () {
      expect(
        isWebNavigationScheme(Uri.parse('https://cdn2.dhefeng.com/share/privacy.html')),
        isTrue,
      );
      expect(isWebNavigationScheme(Uri.parse('http://dhefeng.com/')), isTrue);
      expect(
        isWebNavigationScheme(Uri.parse('HTTPS://DHEFENG.COM/')),
        isTrue,
        reason: 'scheme 大小写不敏感',
      );
    });

    test('301 落地后的主域地址同样留在 App 内（线上挂掉的就是这一步）', () {
      // cdn2.dhefeng.com → 301 → dhefeng.com
      final landed = Uri.parse('https://dhefeng.com/share/privacy.html');
      expect(isWebNavigationScheme(landed), isTrue);
    });

    test('tel / mailto / 应用私有 scheme 交给系统', () {
      const externals = [
        'tel:10086',
        'mailto:383990061@qq.com',
        'weixin://dl/chat',
        'intent://scan#Intent;scheme=zxing;end',
      ];
      for (final raw in externals) {
        expect(isWebNavigationScheme(Uri.parse(raw)), isFalse, reason: raw);
      }
    });

    test('没有任何 scheme 的相对地址不导航', () {
      expect(isWebNavigationScheme(Uri.parse('/share/privacy.html')), isFalse);
    });
  });

  testWidgets('关于页点「用户协议」在 App 内打开，不跳浏览器', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final state = AppState();
    await state.bindStore(MemoryStore({'legal.consent': AppLinks.consentVersion}));
    await tester.pumpWidget(OfflineTranslateApp(state: state));
    await tester.pump();

    Navigator.of(tester.element(find.byType(HomePage))).pushNamed(AppRoutes.about);
    await tester.pumpAndSettle();

    await tester.tap(find.text('用户协议'));
    await tester.pumpAndSettle();

    // 测试环境没有 WebView 实现，LegalPage 会停在降级页；
    // 关键是页面自己被 push 出来了，而不是跳去浏览器。
    expect(find.byType(LegalPage), findsOneWidget, reason: '必须是应用内页面');
    expect(find.text('用户协议'), findsWidgets, reason: '标题栏写着协议名');

    await tester.pumpWidget(const SizedBox());
  });
}
