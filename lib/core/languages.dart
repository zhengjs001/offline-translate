/// 语种静态兜底表（决策 #4：一期静态兜底，二期按引擎 + 已下载包 + 档位动态计算）。
/// 弹窗计数「共 N 种」取列表长度，不硬编码 119 / 30 / 59。
class Language {
  final String code;
  final String zh;
  final String en;

  const Language(this.code, this.zh, this.en);
}

class Languages {
  static const List<Language> fallback = [
    Language('zh', '中文', 'Chinese'),
    Language('en', '英语', 'English'),
    Language('ja', '日语', 'Japanese'),
    Language('ko', '韩语', 'Korean'),
    Language('fr', '法语', 'French'),
    Language('de', '德语', 'German'),
    Language('es', '西班牙语', 'Spanish'),
    Language('ru', '俄语', 'Russian'),
    Language('pt', '葡萄牙语', 'Portuguese'),
    Language('it', '意大利语', 'Italian'),
    Language('ar', '阿拉伯语', 'Arabic'),
    Language('th', '泰语', 'Thai'),
    Language('vi', '越南语', 'Vietnamese'),
    Language('id', '印尼语', 'Indonesian'),
    Language('hi', '印地语', 'Hindi'),
  ];

  /// 一期：当前可用语种即兜底表；计数 = 列表长度。
  static List<Language> available() => List.unmodifiable(fallback);

  static String name(Language l, {bool english = false}) => english ? l.en : l.zh;
}
