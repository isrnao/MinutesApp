"""台本と認識結果の対応文字で、話者ラベルごとの多数決による一致率を集計する。"""
import collections
from pathlib import Path
import re, unicodedata

# 句読点・記号・空白
PUNCT = re.compile(r"[\s、。，．,.!?！？「」『』（）()\[\]【】…・〜~ー－—\-:：;；\"'“”‘’]")
# 消してよい言いよどみ。長いものから順に消す
FILLERS = ["えーっと", "えーと", "えっと", "ええと", "えー", "あのー", "あのぉ", "そのー", "うーん", "んー", "あー", "まあ"]
# 伸ばしたフィラーの書き方の揺れ（「えーー」が「ええええ」や「AA」になる）。2 文字以上続くときだけ
FILLER_VARIANTS = re.compile(r"[えぇ]{2,}|[あぁ]{3,}|A{2,}")
# 句読点を外した後にもう一度消す崩れた書き方（「A、A」「A0」「OO」「おお」など。読み上げの伸ばしたフィラーで出る）
FILLER_ARTIFACTS = re.compile(r"[AO][AO0]+|[えぇ]{2,}|[あぁ]{3,}|[おぉ]{2,}")
HALLUCINATIONS = ["ご視聴ありがとうございました"]


def normalize(s, drop_fillers=False, drop_hallucinations=True):
    s = unicodedata.normalize("NFKC", s)
    if drop_hallucinations:
        for h in HALLUCINATIONS:
            s = s.replace(h, "")
    if drop_fillers:
        # 「ー」を消す前に消す。句読点と組みになったものだけでなく、単独のものも消す
        for f in FILLERS:
            s = s.replace(f, "")
        s = FILLER_VARIANTS.sub("", s)
    s = PUNCT.sub("", s)
    if drop_fillers:
        s = FILLER_ARTIFACTS.sub("", s)
    return s


def align(ref, hyp):
    """編集距離と、操作の列（'=' 'S' 'D' 'I'）を返す。"""
    n, m = len(ref), len(hyp)
    # 長い会議でも動くように、1 行ずつ持つ
    back = [bytearray(m + 1) for _ in range(n + 1)]
    prev = list(range(m + 1))
    for j in range(1, m + 1):
        back[0][j] = 3
    for i in range(1, n + 1):
        cur = [i] + [0] * m
        back[i][0] = 2
        ri = ref[i - 1]
        for j in range(1, m + 1):
            sub = prev[j - 1] + (ri != hyp[j - 1])
            dele = prev[j] + 1
            ins = cur[j - 1] + 1
            best = min(sub, dele, ins)
            cur[j] = best
            back[i][j] = 1 if best == sub else (2 if best == dele else 3)
        prev = cur
    ops, i, j = [], n, m
    while i or j:
        b = back[i][j]
        if b == 1:
            ops.append("=" if ref[i - 1] == hyp[j - 1] else "S"); i -= 1; j -= 1
        elif b == 2:
            ops.append("D"); i -= 1
        else:
            ops.append("I"); j -= 1
    return prev[m], ops[::-1]


LINE = re.compile(r"^\[(?:\d+:)?\d{2}:\d{2}\]\s*([^:：]+?)\s*[:：]\s*(.*)$")
def labelled_chars(path):
    chars, labels = [], []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        m = LINE.match(line.strip())
        if not m:
            continue
        text = normalize(m.group(2), False)
        chars.extend(text)
        labels.extend([m.group(1)] * len(text))
    return "".join(chars), labels


def recognition_score(ref_path, hyp_path):
    ref, ref_lab = labelled_chars(ref_path)
    hyp, hyp_lab = labelled_chars(hyp_path)
    errors, ops = align(ref, hyp)
    pairs = collections.Counter()
    i = j = 0
    for op in ops:
        if op == "=":
            pairs[(ref_lab[i], hyp_lab[j])] += 1
        if op in "=SD":
            i += 1
        if op in "=SI":
            j += 1
    best = {}
    for (r, h), n in pairs.items():
        if n > best.get(h, ("", 0))[1]:
            best[h] = (r, n)
    total = sum(pairs.values())
    good = sum(n for (r, h), n in pairs.items() if best[h][0] == r)
    return good, total, len({r for r, _ in pairs}), len(best), errors, len(ref), ops.count("D")


def campaign_checks(path):
    """架空会議04で、文字誤り率だけでは見えない用語と発言者の違いを調べる。"""
    lines = [m.groups() for line in Path(path).read_text(encoding="utf-8").splitlines()
             if (m := LINE.match(line.strip()))]
    text = [normalize(body).casefold() for _, body in lines]

    def one_speaker(phrase):
        matches = [label for (label, _), body in zip(lines, text) if phrase in body]
        return matches[0] if len(matches) == 1 else None

    decision = one_speaker("今日は保留")
    response = one_speaker("承知しました")
    return {
        "store_pop": any("店頭のpop" in body or "店頭のポップ" in body for body in text),
        "separate_reply": decision is not None and response is not None and decision != response,
    }


def speaker_score(ref_path, hyp_path):
    return recognition_score(ref_path, hyp_path)[:4]


