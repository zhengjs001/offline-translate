"""为 Kokoro 生成各语言的「词 → 音素」查表（端侧只查表，不移植规则）。

思路与中文（build_zh_g2p.py）完全一致：**把规则搬到构建期，端侧只做最长匹配 + 查表**。
差别在于各语言的音素化后端不同：

    语言   后端                              说明
    ----   --------------------------------  -------------------------------------
    en     misaki 自带词典(us/gb gold+silver) 13 万词，比 espeak 准；缺的用 espeak 补
    es     espeak-ng (es)                    规则语言，词表覆盖后质量足够
    fr     espeak-ng (fr-fr)                 同上，法语拼读不规则、更依赖词表
    it     espeak-ng (it)
    pt     espeak-ng (pt-br)
    hi     espeak-ng (hi)                    天城文，端侧另有字母规则兜底
    ja     misaki JAG2P (pyopenjtalk+fugashi) 汉字读音必须靠分词/词典，端侧 kana+汉字兜底

产物：`assets/tts/g2p/<lang>.json`

    {
      "lang": "en",
      "words": {"hello": "həlˈO", ...},   # 词 → 音素（小写、去重）
      "chars": {"19968": "..."},          # 仅 ja：单汉字 → 片假名读音（兜底）
      "punct": {"，": ", ", ...},
      "digits": ["zero", ...],            # 0-9 的读法（端侧数字逐位读）
      "maxWord": 24                       # 最长词长度（端侧最长匹配用）
    }

用法：
    python tool/tts/build_multi_g2p.py            # 全部语言
    python tool/tts/build_multi_g2p.py en ja      # 指定语言
"""
import json
import os
import sys
import unicodedata

SP = r'D:/AI/models/venvs/qwen_asr/Lib/site-packages'
sys.path.insert(0, SP)

from wordfreq import top_n_list  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
OUT_DIR = os.path.normpath(os.path.join(HERE, '..', '..', 'assets', 'tts', 'g2p'))

# 各语言用多少词。词表越长越准，体积也越大；10 万词对日常文本覆盖已足够。
TOP_N = {'en': 120000, 'es': 100000, 'fr': 100000, 'it': 100000,
         'pt': 100000, 'hi': 40000, 'ja': 80000}

# espeak 的 locale 代码（misaki EspeakG2P 直接吃这个）
ESPEAK_LOCALE = {'en': 'en-us', 'es': 'es', 'fr': 'fr-fr', 'it': 'it',
                 'pt': 'pt-br', 'hi': 'hi'}

# 端侧数字逐位读用的 0-9
DIGITS = {
    'en': ['zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine'],
    'es': ['cero', 'uno', 'dos', 'tres', 'cuatro', 'cinco', 'seis', 'siete', 'ocho', 'nueve'],
    'fr': ['zéro', 'un', 'deux', 'trois', 'quatre', 'cinq', 'six', 'sept', 'huit', 'neuf'],
    'it': ['zero', 'uno', 'due', 'tre', 'quattro', 'cinque', 'sei', 'sette', 'otto', 'nove'],
    'pt': ['zero', 'um', 'dois', 'três', 'quatro', 'cinco', 'seis', 'sete', 'oito', 'nove'],
    'hi': ['शून्य', 'एक', 'दो', 'तीन', 'चार', 'पाँच', 'छह', 'सात', 'आठ', 'नौ'],
    'ja': ['ゼロ', 'いち', 'に', 'さん', 'よん', 'ご', 'ろく', 'なな', 'はち', 'きゅう'],
}

PUNCT = {
    ',': ',', ';': ';', ':': ':', '.': '.', '!': '!', '?': '?',
    '，': ', ', '。': '. ', '、': ', ', '；': '; ', '：': ': ',
    '！': '! ', '？': '? ', '…': '…', '—': '—', '“': '“', '”': '”',
    '「': '“', '」': '”', '（': '(', '）': ')', '《': '《', '》': '》',
    # 天城文句号（danda / 双 danda）。印地语文本几乎不用 ASCII 句点，
    # 不映射的话整句末尾没有停顿标记，Kokoro 会把最后一句念得很赶。
    '।': '. ', '॥': '. ',
}


def norm(w: str) -> str:
    """统一小写 + NFC。端侧也按同样规则归一，否则查不到。"""
    return unicodedata.normalize('NFC', w).lower()


def is_word(tok: str) -> bool:
    """是否是「可查表」的词：至少含一个字母/表意文字，且不是纯标点。"""
    if not tok:
        return False
    return any(unicodedata.category(c)[0] in 'LN' for c in tok)


def build_espeak(lang: str) -> dict:
    """espeak-ng 系：逐词音素化。词与词之间不去重上下文（liaison 会丢一点，
    换来的是端侧零依赖——这是有意的取舍）。"""
    from misaki.espeak import EspeakG2P

    g = EspeakG2P(ESPEAK_LOCALE[lang])
    words = {}
    raw = top_n_list(lang, TOP_N[lang])
    for w in raw:
        w = norm(w.strip())
        if not is_word(w) or ' ' in w:
            continue
        try:
            ph, _ = g(w)
        except Exception:
            continue
        ph = (ph or '').strip()
        if ph:
            words[w] = ph
    return {'words': words}


def _en_value(v) -> str:
    """词典值有两种形态：纯字符串，或 {**POS**: 音素}（按词性分支，如 read/lead）。

    端侧没有词性标注，取 `DEFAULT`；没有 DEFAULT 就取第一个非空分支。
    """
    if isinstance(v, str):
        return v.strip()
    if isinstance(v, dict):
        if v.get('DEFAULT'):
            return str(v['DEFAULT']).strip()
        for k in v:
            if v[k]:
                return str(v[k]).strip()
    return ''


def build_en() -> dict:
    """英语优先用 misaki 自带词典（gold 优先于 silver），词频表里缺的再问 espeak。

    体积控制：**只铺 gold，不铺 silver**。silver 是模型预测出来的 9 万多条，
    多数是生僻词，端侧占内存却几乎用不到；gold 是人工校对的，读音更可信。
    常用词（词频 12 万）里 gold 没有的，用 espeak 补。
    """
    from misaki.espeak import EspeakG2P

    data_dir = os.path.join(SP, 'misaki', 'data')
    words = {}
    # 顺序：gb 先、us 后覆盖（默认走美音）。
    for f in ('gb_gold', 'us_gold'):
        p = os.path.join(data_dir, f + '.json')
        if not os.path.exists(p):
            continue
        for k, v in json.load(open(p, encoding='utf-8')).items():
            ph = _en_value(v)
            if ph:
                words[norm(k.strip())] = ph
    gold_n = len(words)

    g = EspeakG2P(ESPEAK_LOCALE['en'])
    missing = 0
    for w in top_n_list('en', TOP_N['en']):
        w = norm(w.strip())
        if not is_word(w) or ' ' in w or w in words:
            continue
        try:
            ph, _ = g(w)
        except Exception:
            continue
        ph = (ph or '').strip()
        if ph:
            words[w] = ph
            missing += 1
    print(f'    en: 词典 {len(words) - missing} + espeak 补 {missing}')
    return {'words': words}


def build_ja() -> dict:
    """日语：词表靠 JAG2P（分词 + 汉字读音），另存「假名表」和「单汉字读音」兜底。

    日语没有「字母」，端侧按最长匹配切词；切不出来的部分靠两级兜底：
      1. 假名 → 音素（这里生成的 kana 表，平/片假名都收）
      2. 单汉字 → 片假名读音（chars，再由 kana 表转音素）
    """
    from misaki.ja import JAG2P, M2P

    g = JAG2P()
    words = {}
    for w in top_n_list('ja', TOP_N['ja']):
        w = w.strip()
        if not is_word(w) or ' ' in w:
            continue
        try:
            ph, _ = g(w)
        except Exception:
            continue
        ph = (ph or '').strip()
        if ph:
            words[w] = ph

    # 假名 → 音素：M2P 只有片假名，平假名按 Unicode 位移 +0x60 补齐。
    kana = dict(M2P)
    for cp in range(0x3041, 0x3097):
        hira = chr(cp)
        kata = chr(cp + 0x60)
        if kata in M2P and hira not in kana:
            kana[hira] = M2P[kata]

    # 单汉字 → 片假名读音（用 pyopenjtalk 的 g2p 拿发音）
    import pyopenjtalk

    chars = {}
    for cp in range(0x4E00, 0xA000):
        ch = chr(cp)
        try:
            kat = pyopenjtalk.g2p(ch, kana=True)
        except Exception:
            continue
        kat = (kat or '').strip()
        if kat and kat != ch:
            chars[str(cp)] = kat
    print(f'    ja: 词 {len(words)} / 单汉字 {len(chars)} / 假名 {len(kana)}')
    return {'words': words, 'chars': chars, 'kana': kana}


def build_hi() -> dict:
    """印地语：词表走 espeak，另生成「天城文音节表」供 OOV 兜底。

    天城文是音节文字，单个辅音自带 inherent 'a'（क → kə），加上元音符（matra）
    就换元音（का → kaː），加 virama 就变成纯辅音（क् → k）。所以把
    「辅音 ×（无 matra / 各 matra / virama）」全排列生成一次，端侧就能按
    字符簇最长匹配拼出任何 OOV 词——比硬编码规则更贴近 espeak 的实际输出。
    """
    from misaki.espeak import EspeakG2P

    payload = build_espeak('hi')
    g = EspeakG2P(ESPEAK_LOCALE['hi'])

    consonants = 'कखगघङचछजझञटठडढणतथदधनपफबभमयरलवशषसहक़ख़ग़ज़ड़ढ़फ़य़'
    matras = ['', 'ा', 'ि', 'ी', 'ु', 'ू', 'ृ', 'े', 'ै', 'ो', 'ौ', 'ं', 'ँ']
    akshara = {}
    for c in consonants:
        for m in matras:
            s = c + m
            try:
                ph = (g(s)[0] or '').strip()
            except Exception:
                continue
            if ph:
                akshara[s] = ph
        try:  # 纯辅音（virama）
            ph = (g(c + '्')[0] or '').strip()
        except Exception:
            ph = ''
        if ph:
            akshara[c + '्'] = ph
    # 独立元音
    for v in 'अआइईउऊऋएऐओऔ':
        try:
            ph = (g(v)[0] or '').strip()
        except Exception:
            continue
        if ph:
            akshara[v] = ph
    print(f'    hi: 词 {len(payload["words"])} / 音节 {len(akshara)}')
    payload['akshara'] = akshara
    return payload


BUILDERS = {
    'en': build_en,
    'ja': build_ja,
    'es': lambda: build_espeak('es'),
    'fr': lambda: build_espeak('fr'),
    'it': lambda: build_espeak('it'),
    'pt': lambda: build_espeak('pt'),
    'hi': build_hi,
}


def main() -> None:
    langs = sys.argv[1:] or list(BUILDERS)
    os.makedirs(OUT_DIR, exist_ok=True)
    for lang in langs:
        if lang not in BUILDERS:
            print(f'skip unknown lang {lang}')
            continue
        print(f'[{lang}] building...')
        payload = BUILDERS[lang]()
        words = payload.get('words', {})
        payload.update({
            'lang': lang,
            'punct': PUNCT,
            'digits': DIGITS[lang],
            'maxWord': max((len(w) for w in words), default=1),
        })
        out = os.path.join(OUT_DIR, f'{lang}.json')
        with open(out, 'w', encoding='utf-8') as f:
            json.dump(payload, f, ensure_ascii=False, separators=(',', ':'))
        mb = os.path.getsize(out) / 1024 / 1024
        print(f'[{lang}] words={len(words)} chars={len(payload.get("chars", {}))} '
              f'maxWord={payload["maxWord"]} -> {out} ({mb:.2f} MB)')


if __name__ == '__main__':
    main()
