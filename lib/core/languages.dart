/// 语种表：ML Kit On-Device Translation 支持的全量 59 种。
///
/// `code` 严格取 `google_mlkit_translation` 1.0.3 里 `TranslateLanguage` 的
/// BCP-47 值（逐条比对过枚举与 `BCP47Code` extension，59 条一一对应），不是
/// 凭印象写的 —— 写错一个，引擎侧 `mlkitLanguageOf` 找不到就静默降级成
/// 「语种不支持」。
///
/// 排序：前 8 位固定是端侧 TTS 能出声的语种（见 [Languages.ttsFirst]），
/// 之后是其余常用语种，最后按英文名字母序。弹窗「共 N 种」与资源页列表都
/// 直接取本表长度，不硬编码任何数字。
class Language {
  final String code;
  final String zh;
  final String en;

  const Language(this.code, this.zh, this.en);
}

class Languages {
  /// 端侧 TTS（Kokoro-82M）能出声的 8 种语言，顺序即语种列表的置顶顺序。
  ///
  /// 59 种语言里只有这 8 种点喇叭能念出来，其余 51 种 ML Kit 能翻译但合成不了
  /// （`TtsService.speak` 会返回 `TtsOutcome.unsupported`）。所以把「能读」的
  /// 语种顶到选择器最前面，用户不用在 59 条里翻找；顺序是产品定死的
  /// 中→英→日→法→西→葡→意→印，改动需同步 [fallback] 前 8 条。
  static const List<String> ttsFirst = ['zh', 'en', 'ja', 'fr', 'es', 'pt', 'it', 'hi'];

  static const List<Language> fallback = [
    // —— 端侧 TTS 支持的 8 种语言置顶（顺序同 ttsFirst） ——
    Language('zh', '中文', 'Chinese'),
    Language('en', '英语', 'English'),
    Language('ja', '日语', 'Japanese'),
    Language('fr', '法语', 'French'),
    Language('es', '西班牙语', 'Spanish'),
    Language('pt', '葡萄牙语', 'Portuguese'),
    Language('it', '意大利语', 'Italian'),
    Language('hi', '印地语', 'Hindi'),
    // —— 其余常用语种前置 ——
    Language('ko', '韩语', 'Korean'),
    Language('de', '德语', 'German'),
    Language('ru', '俄语', 'Russian'),
    Language('ar', '阿拉伯语', 'Arabic'),
    Language('th', '泰语', 'Thai'),
    Language('vi', '越南语', 'Vietnamese'),
    Language('id', '印尼语', 'Indonesian'),
    // —— 其余按英文名字母序 ——
    Language('af', '南非荷兰语', 'Afrikaans'),
    Language('sq', '阿尔巴尼亚语', 'Albanian'),
    Language('be', '白俄罗斯语', 'Belarusian'),
    Language('bn', '孟加拉语', 'Bengali'),
    Language('bg', '保加利亚语', 'Bulgarian'),
    Language('ca', '加泰罗尼亚语', 'Catalan'),
    Language('hr', '克罗地亚语', 'Croatian'),
    Language('cs', '捷克语', 'Czech'),
    Language('da', '丹麦语', 'Danish'),
    Language('nl', '荷兰语', 'Dutch'),
    Language('eo', '世界语', 'Esperanto'),
    Language('et', '爱沙尼亚语', 'Estonian'),
    Language('tl', '菲律宾语', 'Tagalog'),
    Language('fi', '芬兰语', 'Finnish'),
    Language('gl', '加利西亚语', 'Galician'),
    Language('ka', '格鲁吉亚语', 'Georgian'),
    Language('el', '希腊语', 'Greek'),
    Language('gu', '古吉拉特语', 'Gujarati'),
    Language('ht', '海地克里奥尔语', 'Haitian Creole'),
    Language('he', '希伯来语', 'Hebrew'),
    Language('hu', '匈牙利语', 'Hungarian'),
    Language('is', '冰岛语', 'Icelandic'),
    Language('ga', '爱尔兰语', 'Irish'),
    Language('kn', '卡纳达语', 'Kannada'),
    Language('lv', '拉脱维亚语', 'Latvian'),
    Language('lt', '立陶宛语', 'Lithuanian'),
    Language('mk', '马其顿语', 'Macedonian'),
    Language('ms', '马来语', 'Malay'),
    Language('mt', '马耳他语', 'Maltese'),
    Language('mr', '马拉地语', 'Marathi'),
    Language('no', '挪威语', 'Norwegian'),
    Language('fa', '波斯语', 'Persian'),
    Language('pl', '波兰语', 'Polish'),
    Language('ro', '罗马尼亚语', 'Romanian'),
    Language('sk', '斯洛伐克语', 'Slovak'),
    Language('sl', '斯洛文尼亚语', 'Slovenian'),
    Language('sw', '斯瓦希里语', 'Swahili'),
    Language('sv', '瑞典语', 'Swedish'),
    Language('ta', '泰米尔语', 'Tamil'),
    Language('te', '泰卢固语', 'Telugu'),
    Language('tr', '土耳其语', 'Turkish'),
    Language('uk', '乌克兰语', 'Ukrainian'),
    Language('ur', '乌尔都语', 'Urdu'),
    Language('cy', '威尔士语', 'Welsh'),
  ];

  /// 二期：当前可用语种即 ML Kit 全量表。
  /// 后续接入自托管引擎或按档位裁剪时，在这里按能力过滤，调用方无需改动。
  static List<Language> available() => List.unmodifiable(fallback);

  static String name(Language l, {bool english = false}) => english ? l.en : l.zh;

  /// 语种在界面上的显示名，规则与语种栏一致：
  /// 英文固定显示 `English`（历史摘要、语种胶囊都按这个约定），
  /// 其余随界面语言切换；查不到就原样返回 code，便于排查未收录语种。
  static String label(String code, {required bool isEn}) {
    final l = byCode(code);
    if (l == null) return code;
    if (l.code == 'en') return l.en;
    return isEn ? l.en : l.zh;
  }

  /// 按 code 反查，找不到返回 null（用于从持久化存档恢复语种对）。
  static Language? byCode(String code) {
    for (final l in fallback) {
      if (l.code == code) return l;
    }
    return null;
  }

  /// 按显示名反查 code（中文名、英文名都认），认不出返回 null。
  ///
  /// 只为一件事：**兼容 4027 及更早保存的旧历史**。那之前的拍照/文字记录没把
  /// srcLang/tgtLang 写进去，落到构造函数默认的 zh→en，于是「English→中文」的
  /// 记录在详情页显示成「中文→English」。既然 summary 里那份是对的，就从里面
  /// 把语言读回来。
  static String? codeOfLabel(String text) {
    final t = text.trim();
    if (t.isEmpty) return null;
    for (final l in fallback) {
      if (l.zh == t || l.en.toLowerCase() == t.toLowerCase()) return l.code;
    }
    return null;
  }
}
