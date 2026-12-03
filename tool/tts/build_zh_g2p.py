"""把中文音素化需要的全部数据预计算成一个 JSON，供 Dart 侧查表。

为什么不把 misaki 的规则（声母/韵母/声调表 + to_initials/to_finals）移植过去：
规则本身依赖 pypinyin 的切分细节，逐条对齐容易漏。这里直接在 Python 里调用
`lazy_pinyin(style=TONE3)` 得到与 misaki `word2ipa` 完全相同的中间结果，
再落成表——Dart 侧只剩「最长匹配 + 查表」。

产出 `assets/tts/zh_g2p.json`：
  chars: { "19968": "yi1", ... }            汉字码点 → tone3 拼音（多音逗号分隔，首个默认）
  words: { "一丁不识": "yi1,ding1,bu4,shi2" } 词 → 逐字 tone3（处理多音字）
  syll:  { "ni3": "ni↗", ... }              tone3 拼音 → IPA 音素串
  punct: { "，": ", ", ... }                 标点映射
  maxWord: 最长词长度（Dart 侧最长匹配用）
"""
import json
import os
import sys

SP = r'D:/AI/models/venvs/qwen_asr/Lib/site-packages'
sys.path.insert(0, SP)

from pypinyin import lazy_pinyin, Style  # noqa: E402
from misaki.zh import ZHG2P  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.normpath(os.path.join(HERE, '..', '..', 'assets', 'tts', 'zh_g2p.json'))

chars_raw = json.load(open(os.path.join(SP, 'pypinyin/pinyin_dict.json'), encoding='utf-8'))
words_raw = json.load(open(os.path.join(SP, 'pypinyin/phrases_dict.json'), encoding='utf-8'))


def to_tone3(text: str) -> list:
    return lazy_pinyin(text, style=Style.TONE3, neutral_tone_with_five=True)


chars = {}
syllables = set()
for cp in chars_raw:
    ch = chr(int(cp))
    if not ch.isprintable():
        continue
    syl = to_tone3(ch)
    if not syl or not syl[0]:
        continue
    chars[cp] = ','.join(syl)
    syllables.update(s for s in syl if s)

words = {}
max_word = 1
for w in words_raw:
    syl = to_tone3(w)
    if len(syl) != len(w) or any(not s for s in syl):
        continue
    words[w] = ','.join(syl)
    syllables.update(syl)
    max_word = max(max_word, len(w))

syll = {}
bad = []
for s in sorted(syllables):
    try:
        syll[s] = ZHG2P.py2ipa(s)
    except Exception as e:  # noqa: BLE001
        bad.append((s, str(e)))

punct = {
    '、': ', ', '，': ', ', '。': '. ', '．': '. ', '！': '! ', '：': ': ',
    '；': '; ', '？': '? ', '«': ' “', '»': '” ', '《': ' “', '》': '” ',
    '「': ' “', '」': '” ', '【': ' “', '】': '” ', '（': ' (', '）': ') ',
}

data = {'chars': chars, 'words': words, 'syll': syll, 'punct': punct, 'maxWord': max_word}
os.makedirs(os.path.dirname(OUT), exist_ok=True)
with open(OUT, 'w', encoding='utf-8') as f:
    json.dump(data, f, ensure_ascii=False, separators=(',', ':'))

print('chars', len(chars), 'words', len(words), 'syll', len(syll), 'maxWord', max_word)
print('bad', len(bad), bad[:5])
print('size', os.path.getsize(OUT))
