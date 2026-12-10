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
/// 引擎标识（与 `TranslatorEngine.id` 一致）。
///
/// 放在这里而不是 app_state：语种表要按引擎过滤，而 app_state 已经依赖语种表，
/// 反向导入会成环。字符串常量最轻。
class MtEngineId {
  static const String mlkit = 'mlkit';
  static const String qwen3 = 'qwen3';
}

class Language {
  final String code;
  final String zh;
  final String en;

  /// 支持该语种的引擎集合。
  ///
  /// 默认两个都支持 —— 56 种高频语种是两个引擎的交集，写两遍只会写错。
  /// 只有三个例外需要覆盖：
  /// - `eo` 世界语：Qwen3 的 119 种里**完全没有**，真缺口；
  /// - `no` 挪威语 / `sq` 阿尔巴尼亚语：Qwen3 拆成了 `nb`/`nn` 与 `als`，
  ///   列表里不重复出现，切引擎时由 [Languages.mapForEngine] 静默映射。
  final Set<String> engines;

  const Language(this.code, this.zh, this.en, {this.engines = const {MtEngineId.mlkit, MtEngineId.qwen3}});

  bool supports(String engine) => engines.contains(engine);
}

class Languages {
  /// 语种列表置顶的 8 种，顺序即选择器里最前面的 8 条。
  ///
  /// 这 8 种都在端侧播报的覆盖范围内（`zh` 由 Kokoro 承担，其余 7 种属于多语种包
  /// 的 31 种）。59 条里把它们顶到最前，用户不用翻找；顺序是产品定死的
  /// 中→英→日→法→西→葡→意→印，改动需同步 [fallback] 前 8 条。
  ///
  /// 没有把多语种包覆盖的 31 种全部前置：全置顶等于没有主次。
  static const List<String> ttsFirst = ['zh', 'en', 'ja', 'fr', 'es', 'pt', 'it', 'hi'];

  /// 语音场景（同传听译 / 面对面）可支持的 28 种：26 种能出声 + 2 种仅文字。
  ///
  /// 集合严格等于 `onnx_asr_engine.dart` 的 `_langToken`（ASR 能强制出字的语种），
  /// 顺序沿用 [fallback]，所以前 8 条仍是 [ttsFirst]。
  /// 界面选择器只给这 28 种：表外语种没有 ASR 强制提示，识别质量不可控；
  /// 其中 2 种只出文字、不播报（见 [voiceTextOnly]），不会静默失败。
  static const Set<String> voiceCodes = {
    'zh', 'en', 'ja', 'ko', 'fr', 'de', 'es', 'pt', 'it', 'ru', 'ar',
    'th', 'vi', 'id', 'hi', 'tr', 'nl', 'ms', 'sv', 'da', 'fi', 'pl',
    'cs', 'tl', 'fa', 'el', 'ro', 'hu',
  };

  /// 能听懂、能翻，但**任何平台都没有**合成路径的 2 种：只显示文字，不播报。
  ///
  /// 2026-12-10 从 4 种收窄到 2 种：`th` / `ms` 在 iOS 上有系统发音人
  /// （`AVSpeechSynthesisVoice` 自带），现在能出声了，不能再当「仅文字」置灰。
  /// 但它们在**安卓**上仍然没有路径 —— 那是「这台机器没有」，不是「这个语种
  /// 没有」，所以由 [resolveTtsRoute] 按平台判，不能写进这张静态表里。
  ///
  /// 剩下 2 种是真没有：`tl` / `fa` 既不在 Supertonic 的 31 种里，iOS 也没装
  /// 它们的发音人（Apple 不提供）。想给它们出声只能等模型，改表没用。
  static const Set<String> voiceTextOnly = {'tl', 'fa'};

  /// 语音场景的 28 种，按 [fallback] 的顺序返回。
  static List<Language> voiceAvailable() =>
      List.unmodifiable(fallback.where((l) => voiceCodes.contains(l.code)));

  static const List<Language> fallback = [
    // —— 端侧播报覆盖内的 8 种常用语言置顶（顺序同 ttsFirst） ——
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
    // Qwen3 只有托斯克方言 `als`，切引擎时静默映射。
    Language('sq', '阿尔巴尼亚语', 'Albanian', engines: {MtEngineId.mlkit}),
    Language('be', '白俄罗斯语', 'Belarusian'),
    Language('bn', '孟加拉语', 'Bengali'),
    Language('bg', '保加利亚语', 'Bulgarian'),
    Language('ca', '加泰罗尼亚语', 'Catalan'),
    Language('hr', '克罗地亚语', 'Croatian'),
    Language('cs', '捷克语', 'Czech'),
    Language('da', '丹麦语', 'Danish'),
    Language('nl', '荷兰语', 'Dutch'),
    // Qwen3 的 119 种里没有世界语：切过去必须指名告知，不能静默改语种。
    Language('eo', '世界语', 'Esperanto', engines: {MtEngineId.mlkit}),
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
    // Qwen3 拆成书面形式 `nb` / `nn`，切引擎时静默映射到 `nb`。
    Language('no', '挪威语', 'Norwegian', engines: {MtEngineId.mlkit}),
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

  /// Qwen3 独有、ML Kit 没有的 63 种（ISO 639-3 三字母码 + 少数地区变体）。
  ///
  /// 清单来自 Qwen3 官方 119 种与 ML Kit 59 种的逐条比对：交集 56，ML Kit 独有
  /// 3（eo / no / sq），剩下 63 条只在这里出现。其中 25 条是三字母码，**不在
  /// ML Kit 的编码体系内** —— Qwen3 是 LLM，提示词里只用英文语种名，三字母码
  /// 只作内部标识，不参与任何 `mlkitLanguageOf` 映射。
  ///
  /// 顺序：阿拉伯语方言与中文变体贴近各自的基语言（由 [forEngine] 插入），
  /// 其余按英文名字母序，最后是历史遗留的三字母码。
  static const List<Language> qwen3Extra = [
    // —— 阿拉伯语方言 7 种（紧跟 `ar`） ——
    Language('ar-egyptian', '埃及阿拉伯语', 'Egyptian Arabic', engines: {MtEngineId.qwen3}),
    Language('ar-levantine', '黎凡特阿拉伯语', 'Levantine Arabic', engines: {MtEngineId.qwen3}),
    Language('ar-mesopotamian', '美索不达米亚阿拉伯语', 'Mesopotamian Arabic', engines: {MtEngineId.qwen3}),
    Language('ar-moroccan', '摩洛哥阿拉伯语', 'Moroccan Arabic', engines: {MtEngineId.qwen3}),
    Language('ar-najdi', '内志阿拉伯语', 'Najdi Arabic', engines: {MtEngineId.qwen3}),
    Language('ar-taizzi', '塔伊兹-亚丁阿拉伯语', "Ta'izzi-Adeni Arabic", engines: {MtEngineId.qwen3}),
    Language('ar-tunisian', '突尼斯阿拉伯语', 'Tunisian Arabic', engines: {MtEngineId.qwen3}),
    // —— 中文变体 2 种（紧跟 `zh`） ——
    Language('zh-Hant', '中文（繁体）', 'Chinese (Traditional)', engines: {MtEngineId.qwen3}),
    Language('yue', '粤语', 'Cantonese', engines: {MtEngineId.qwen3}),

    Language('als', '托斯克阿尔巴尼亚语', 'Tosk Albanian', engines: {MtEngineId.qwen3}),
    Language('as', '阿萨姆语', 'Assamese', engines: {MtEngineId.qwen3}),
    Language('ast', '阿斯图里亚语', 'Asturian', engines: {MtEngineId.qwen3}),
    Language('awa', '阿瓦德语', 'Awadhi', engines: {MtEngineId.qwen3}),
    Language('az', '北阿塞拜疆语', 'North Azerbaijani', engines: {MtEngineId.qwen3}),
    Language('ba', '巴什基尔语', 'Bashkir', engines: {MtEngineId.qwen3}),
    Language('ban', '巴厘语', 'Balinese', engines: {MtEngineId.qwen3}),
    Language('bho', '博杰普尔语', 'Bhojpuri', engines: {MtEngineId.qwen3}),
    Language('bjn', '班加语', 'Banjar', engines: {MtEngineId.qwen3}),
    Language('bs', '波斯尼亚语', 'Bosnian', engines: {MtEngineId.qwen3}),
    Language('ceb', '宿务语', 'Cebuano', engines: {MtEngineId.qwen3}),
    Language('eu', '巴斯克语', 'Basque', engines: {MtEngineId.qwen3}),
    Language('fo', '法罗语', 'Faroese', engines: {MtEngineId.qwen3}),
    Language('fur', '弗留利语', 'Friulian', engines: {MtEngineId.qwen3}),
    Language('hne', '恰蒂斯加尔语', 'Chhattisgarhi', engines: {MtEngineId.qwen3}),
    Language('hy', '亚美尼亚语', 'Armenian', engines: {MtEngineId.qwen3}),
    Language('ilo', '伊洛科语', 'Ilocano', engines: {MtEngineId.qwen3}),
    Language('jv', '爪哇语', 'Javanese', engines: {MtEngineId.qwen3}),
    Language('kea', '卡布维尔迪亚努语', 'Kabuverdianu', engines: {MtEngineId.qwen3}),
    Language('kk', '哈萨克语', 'Kazakh', engines: {MtEngineId.qwen3}),
    Language('km', '高棉语', 'Khmer', engines: {MtEngineId.qwen3}),
    Language('lb', '卢森堡语', 'Luxembourgish', engines: {MtEngineId.qwen3}),
    Language('li', '林堡语', 'Limburgish', engines: {MtEngineId.qwen3}),
    Language('lij', '利古里亚语', 'Ligurian', engines: {MtEngineId.qwen3}),
    Language('lmo', '伦巴第语', 'Lombard', engines: {MtEngineId.qwen3}),
    Language('lo', '老挝语', 'Lao', engines: {MtEngineId.qwen3}),
    Language('mag', '马加希语', 'Magahi', engines: {MtEngineId.qwen3}),
    Language('mai', '迈蒂利语', 'Maithili', engines: {MtEngineId.qwen3}),
    Language('min', '米南加保语', 'Minangkabau', engines: {MtEngineId.qwen3}),
    Language('ml', '马拉雅拉姆语', 'Malayalam', engines: {MtEngineId.qwen3}),
    Language('my', '缅甸语', 'Burmese', engines: {MtEngineId.qwen3}),
    Language('nb', '挪威语（博克马尔）', 'Norwegian Bokmål', engines: {MtEngineId.qwen3}),
    Language('ne', '尼泊尔语', 'Nepali', engines: {MtEngineId.qwen3}),
    Language('nn', '挪威语（尼诺斯克）', 'Norwegian Nynorsk', engines: {MtEngineId.qwen3}),
    Language('oc', '奥克语', 'Occitan', engines: {MtEngineId.qwen3}),
    Language('or', '奥里雅语', 'Odia', engines: {MtEngineId.qwen3}),
    Language('pa', '旁遮普语', 'Punjabi', engines: {MtEngineId.qwen3}),
    Language('pag', '邦阿西楠语', 'Pangasinan', engines: {MtEngineId.qwen3}),
    Language('pap', '帕皮阿门托语', 'Papiamento', engines: {MtEngineId.qwen3}),
    Language('prs', '达里语', 'Dari', engines: {MtEngineId.qwen3}),
    Language('sc', '撒丁岛语', 'Sardinian', engines: {MtEngineId.qwen3}),
    Language('scn', '西西里语', 'Sicilian', engines: {MtEngineId.qwen3}),
    Language('sd', '信德语', 'Sindhi', engines: {MtEngineId.qwen3}),
    Language('si', '僧伽罗语', 'Sinhala', engines: {MtEngineId.qwen3}),
    Language('sr', '塞尔维亚语', 'Serbian', engines: {MtEngineId.qwen3}),
    Language('su', '巽他语', 'Sundanese', engines: {MtEngineId.qwen3}),
    Language('szl', '西里西亚语', 'Silesian', engines: {MtEngineId.qwen3}),
    Language('tg', '塔吉克语', 'Tajik', engines: {MtEngineId.qwen3}),
    Language('tpi', '托克皮辛语', 'Tok Pisin', engines: {MtEngineId.qwen3}),
    Language('tt', '鞑靼语', 'Tatar', engines: {MtEngineId.qwen3}),
    Language('uz', '乌兹别克语', 'Uzbek', engines: {MtEngineId.qwen3}),
    Language('vec', '威尼斯语', 'Venetian', engines: {MtEngineId.qwen3}),
    Language('war', '瓦雷语', 'Waray', engines: {MtEngineId.qwen3}),
    Language('yi', '东意第绪语', 'Eastern Yiddish', engines: {MtEngineId.qwen3}),
  ];

  /// 切引擎时的语种映射：ML Kit 有、Qwen3 没有的那两个，换成语义最近的条目。
  ///
  /// 只做**有对等项**的两个（世界语没有，不能映射，只能回退并告知）。
  static const Map<String, String> _qwen3Map = {
    'no': 'nb', // 挪威语 → 博克马尔（书面语主体）
    'sq': 'als', // 阿尔巴尼亚语 → 托斯克方言（使用者占多数）
  };

  /// 把某语种 code 换算成目标引擎能接受的形式。
  ///
  /// 返回 null 表示**该引擎真的不支持**（如世界语之于 Qwen3），调用方必须
  /// 回退默认语种并指名告知，不能静默丢掉。
  static String? mapForEngine(String code, String engine) {
    // 先归一到表里的写法：老存档有 `zh-CN` / `pt-BR` 这种带地区的写法，
    // 表里只有主语言码（`zh-Hant` 例外，它本身是独立条目）。
    var c = code;
    if (!_all.any((l) => l.code == c) && c.contains('-')) {
      final lower = c.toLowerCase();
      final hit = _all.where((l) => l.code.toLowerCase() == lower).toList();
      c = hit.isNotEmpty ? hit.first.code : c.split('-').first;
    }
    if (engine == MtEngineId.mlkit) {
      // 反向映射：`nb`/`nn` 都回到 ML Kit 的 `no`；`als` 回到 `sq`；三字母码
      // 一律不认（ML Kit 只有 ISO 639-1），如实返回 null 让调用方回退。
      const back = {'nb': 'no', 'nn': 'no', 'als': 'sq'};
      final mapped = back[c] ?? c;
      return _all.any((l) => l.code == mapped && l.supports(MtEngineId.mlkit)) ? mapped : null;
    }
    final mapped = _qwen3Map[c] ?? c;
    return _all.any((l) => l.code == mapped && l.supports(engine)) ? mapped : null;
  }

  /// 某引擎支持的语种（列表顺序即选择器顺序）。
  ///
  /// ML Kit 模式的列表**保持原 59 条顺序不动**（golden 与既有习惯都依赖它），
  /// Qwen3 模式在交集之后插入各自的变体，两个列表的公共前缀一致。
  static List<Language> forEngine(String engine) {
    if (engine == MtEngineId.mlkit) return available();
    return _qwen3;
  }

  static final List<Language> _qwen3 = _buildQwen3();

  static List<Language> _buildQwen3() {
    final out = <Language>[];
    for (final l in fallback) {
      if (!l.supports(MtEngineId.qwen3)) continue;
      out.add(l);
      if (l.code == 'zh') {
        out.addAll(qwen3Extra.where((e) => e.code == 'zh-Hant' || e.code == 'yue'));
      } else if (l.code == 'ar') {
        out.addAll(qwen3Extra.where((e) => e.code.startsWith('ar-')));
      }
    }
    final used = out.map((e) => e.code).toSet();
    out.addAll(qwen3Extra.where((e) => !used.contains(e.code)));
    return List.unmodifiable(out);
  }

  /// 两个引擎的并集（122 条）：只用于按 code 查名字，不直接给选择器。
  static final List<Language> _all = _buildAll();

  static List<Language> _buildAll() {
    final out = <Language>[...fallback];
    final used = out.map((e) => e.code).toSet();
    out.addAll(qwen3Extra.where((e) => !used.contains(e.code)));
    return List.unmodifiable(out);
  }

  /// ML Kit 全量（59 条）：资源页语种包列表与「按语种下载」都按这张表。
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
  ///
  /// 查的是**两个引擎的并集**：Qwen3 独有的语种也要能显示名字。
  static Language? byCode(String code) {
    for (final l in _all) {
      if (l.code == code) return l;
    }
    // 大小写不敏感兜底：`zh-hant` / `ZH-HANT` 这类存档写法。
    final lower = code.toLowerCase();
    for (final l in _all) {
      if (l.code.toLowerCase() == lower) return l;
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
    for (final l in _all) {
      if (l.zh == t || l.en.toLowerCase() == t.toLowerCase()) return l.code;
    }
    return null;
  }

  /// 该语种有没有 ML Kit 的 OCR 脚本模型（拍照翻译用）。
  ///
  /// 「能翻译」与「能认出图里的字」是两件事：OCR 引擎只按**文字系统**分了五个
  /// 脚本包，所以西里尔、阿拉伯、泰、希伯来、希腊、缅甸、高棉这些语种再怎么
  /// 配置也拍不出字来，换引擎也不改变这个上限（Qwen3 的 119 种里约 40 种落在这
  /// 条线外）。上层用它决定拍照入口是否可用，避免用户对着俄文菜单反复重拍。
  ///
  /// 口径分三层，对外只说第一层：
  /// - ML Kit 官方验证（精度有背书）：拉丁 30 + 中文 + 日文 + 韩文 + 天城 hi/mr/ne；
  /// - 同脚本但官方未验证（能认字，精度无保证）：7 个拉丁方言 + 5 个天城语种
  ///   + Qwen3 独有的 30 个拉丁语种；
  /// - 其余：没有模型，做不到。
  static bool ocrSupported(String code) {
    final c = code.trim();
    if (c.isEmpty) return false;
    return _ocrCjk.contains(c) ||
        _ocrDevanagari.contains(c) ||
        _ocrLatin.contains(c);
  }

  /// 中文系。`zh-Hant` 在 Qwen3 表里是独立条目，识别器仍是同一套汉字模型。
  static const Set<String> _ocrCjk = {
    'zh',
    'zh-Hant',
    'zh-hant',
    'yue',
    'ja',
    'ko',
  };

  /// 天城文。前三个是 ML Kit 官方验证的，后五个落在同一脚本内、能认字。
  static const Set<String> _ocrDevanagari = {
    'hi',
    'mr',
    'ne',
    'awa',
    'bho',
    'hne',
    'mag',
    'mai',
  };

  /// 拉丁字母语种。
  static const Set<String> _ocrLatin = {
    // ML Kit 官方验证的 30 种。官方用 `fil` 表示菲律宾语，本 App 用等价的 `tl`。
    'af', 'sq', 'ca', 'hr', 'cs', 'da', 'nl', 'en', 'et', 'fi', //
    'fr', 'de', 'hu', 'is', 'id', 'it', 'lv', 'lt', 'ms', 'no', //
    'pl', 'pt', 'ro', 'sk', 'sl', 'es', 'sv', 'tr', 'vi', 'tl',
    // 拉丁字母、官方未验证：能认字，精度无背书。
    'eo', 'gl', 'ht', 'ga', 'mt', 'sw', 'cy',
    // Qwen3 独有的拉丁字母语种，同理能认字。
    'als', 'ast', 'az', 'bjn', 'bs', 'ceb', 'eu', 'fo', 'fur', 'ilo', //
    'jv', 'kea', 'lb', 'li', 'lij', 'lmo', 'min', 'nb', 'nn', 'oc', //
    'pag', 'pap', 'sc', 'scn', 'su', 'szl', 'tpi', 'uz', 'vec', 'war',
  };
}
