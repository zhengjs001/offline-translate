import 'package:flutter/material.dart';

/// 中英字典 + context.t() 取值层（03 §13.7）。
/// W2 只建骨架与基础 key；12 页文案在 W3 还原时补齐。
class AppStrings {
  static const supportedLocales = [Locale('zh'), Locale('en')];

  static const _zh = <String, String>{
    'appName': '离线翻译',
    'tabHome': '首页',
    'tabNoise': '白噪音',
    'tabMe': '我的',
    'navListen': '同声听译',
    'navFace': '面对面',
    'navText': '文字翻译',
    'navCamera': '拍照翻译',
    'navResources': '资源包',
    'navHistory': '历史记录',
    'commonOk': '知道了',
    'commonCancel': '取消',
    'me.theme': '外观',
    'me.language': '语言',
    'me.cache': '清理缓存',
    'me.about': '关于',
    'me.contact': '联系我们',
    'theme.light': '浅色',
    'theme.dark': '深色',
    'langApp.follow': '跟随系统',
    'langApp.zh': '简体中文',
    'langApp.en': 'English',
    'theme.sheet': '选择外观',
  };

  static const _en = <String, String>{
    'appName': 'Offline Translate',
    'tabHome': 'Home',
    'tabNoise': 'Noise',
    'tabMe': 'Me',
    'navListen': 'Live Translate',
    'navFace': 'Face to Face',
    'navText': 'Text',
    'navCamera': 'Camera',
    'navResources': 'Packages',
    'navHistory': 'History',
    'commonOk': 'Got it',
    'commonCancel': 'Cancel',
    'me.theme': 'Appearance',
    'me.language': 'Language',
    'me.cache': 'Clear cache',
    'me.about': 'About',
    'me.contact': 'Contact us',
    'theme.light': 'Light',
    'theme.dark': 'Dark',
    'langApp.follow': 'Follow system',
    'langApp.zh': '简体中文',
    'langApp.en': 'English',
    'theme.sheet': 'Choose appearance',
  };

  final Locale locale;

  AppStrings(this.locale);

  String t(String key) {
    final dict = locale.languageCode == 'en' ? _en : _zh;
    return dict[key] ?? key;
  }

  static AppStrings of(BuildContext context) =>
      Localizations.of<AppStrings>(context, AppStrings)!;
}

class AppStringsDelegate extends LocalizationsDelegate<AppStrings> {
  const AppStringsDelegate();

  @override
  bool isSupported(Locale locale) =>
      AppStrings.supportedLocales.any((l) => l.languageCode == locale.languageCode);

  @override
  Future<AppStrings> load(Locale locale) async => AppStrings(locale);

  @override
  bool shouldReload(covariant AppStringsDelegate old) => false;
}

extension AppL10n on BuildContext {
  String t(String key) => AppStrings.of(this).t(key);
}
