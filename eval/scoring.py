"""架空会議用。タスクの期限と次回日程は、それぞれ記載場所と合わせて検査する。"""
import re

SECTION_KEYS = {
    "summary": r"Summary|概要|要約",
    "participants": r"Participants|参加者|出席者",
    "topics": r"Topics|議題|議論|討議",
    "decisions": r"Decisions|決定",
    "tasks": r"Tasks|タスク|宿題|アクション|ToDo|TODO",
    "open": r"Open Questions|未決|持ち越し|保留|課題",
}


def sections(md):
    """'## 見出し' ごとに本文を切り出し、SECTION_KEYS のキーに割り当てる。"""
    out = {}
    parts = re.split(r"(?m)^##\s+(?!#)", md)
    for part in parts[1:]:
        head, _, body = part.partition("\n")
        for key, pat in SECTION_KEYS.items():
            if key not in out and re.search(pat, head, re.I):
                out[key] = body
                break
    return out


DATE_VALUE = re.compile(
    r"(?<![\d/])(?:(?P<year>\d{4})\s*(?:年|[-/])\s*)?"
    r"(?P<month>\d{1,2})\s*(?:月|[-/])\s*(?P<day>\d{1,2})(?![\d/])\s*日?"
)


def dates(text):
    """年の明示があれば年も照合する。日付ごとに一度だけ数える。"""
    return [tuple(int(x) if x else None for x in m.groups()) for m in DATE_VALUE.finditer(text)]


def date_matches(value, expected):
    year, month, day = value
    return (year or expected[0], month, day) == expected


def task_date_status(spec, text):
    """同じ行の期限欄だけを確認する。欠落と誤りを分け、別のタスクの日付で合格させない。"""
    expected = tuple(map(int, spec["date"].split("-")))
    results = []
    for line in text.splitlines():
        cells = [v.strip() for v in line.strip().strip("|").split("|")]
        if len(cells) != 4 or not re.search(spec["task"], cells[0], re.I):
            continue
        values = dates(cells[2])
        if "要確認" in cells[2] or not values:
            results.append("unresolved")
        elif all(date_matches(value, expected) for value in values):
            results.append("correct")
        else:
            results.append("wrong")
    return next((s for s in ("wrong", "unresolved", "correct") if s in results), "missing")


def next_meeting_status(spec, text):
    """次回日程を記した文を検査する。ほかのタスクや段落の日付を拾わない。"""
    expected = tuple(map(int, spec["date"].split("-")))
    results = []
    for match in re.finditer(r"次回(?!まで|以降|に持ち越)[^\n。|]*", text):
        clause = match[0]
        values = dates(clause)
        if "要確認" in clause:
            results.append("unresolved")
        elif values:
            results.append("correct" if all(date_matches(v, expected) for v in values) else "wrong")
        elif re.search(r"(?:今週|来週|再来週|[月火水木金土日]曜|未定)", clause):
            results.append("unresolved")
    return next((s for s in ("wrong", "unresolved", "correct") if s in results), "missing")


def _check(spec, md, secs):
    text = secs.get(spec["section"], "") if spec.get("section") else md
    t = spec["type"]
    if t == "any":
        return any(re.search(p, text, re.I) for p in spec["patterns"])
    if t == "all":
        return all(re.search(p, text, re.I) for p in spec["patterns"])
    if t == "none":
        return not any(re.search(p, text, re.I) for p in spec["patterns"])
    if t == "near":
        a, b, w = spec["a"], spec["b"], spec.get("window", 60)
        return re.search(rf"(?:{a})[\s\S]{{0,{w}}}(?:{b})|(?:{b})[\s\S]{{0,{w}}}(?:{a})", text, re.I) is not None
    if t == "lines_without":
        return not any(re.search(spec["match"], ln, re.I) and not re.search(spec["unless"], ln, re.I)
                       for ln in text.splitlines())
    if t == "task_date":
        return task_date_status(spec, text) == "correct"
    if t == "next_meeting":
        return next_meeting_status(spec, text) == "correct"
    if t == "dates_subset":
        allowed = [tuple(map(int, d.split("-"))) for d in spec["allowed"]]
        return all(any(date_matches(value, d) for d in allowed) for value in dates(text))
    raise ValueError(t)


def format_checks(md, transcript):
    secs = sections(md)
    utter = sorted((ln.split(": ", 1)[-1] for ln in transcript.splitlines() if ": " in ln), key=len, reverse=True)
    long_utter = [u[:25] for u in utter[:5] if len(u) >= 25]
    return [
        ("形式: 6つの見出しがそろっている", all(k in secs for k in SECTION_KEYS)),
        ("形式: <think> が本文に混入していない", "<think>" not in md and "</think>" not in md),
        ("形式: 前置きなしで # から始まる", md.lstrip().startswith("#")),
        ("形式: 文字起こしを丸写ししていない", not any(u in md for u in long_utter)),
        ("形式: 中国語が混入していない", CHINESE_LEAK.search(md) is None),
    ]


# 日本語では使わない簡体字と、文末の「了」（「決定了」など）。完了・終了・未了・了解・了承などは除く。
CHINESE_LEAK = re.compile(r"[这们么吗说时议决认确问关进还对开设计选择项负责请]|(?<![完終修満魅校投読未])了(?![解承見])")


def score_body(case, md):
    secs = sections(md)
    res = format_checks(md, case["transcript"])
    res += [(c["name"], bool(_check(c, md, secs))) for c in case["checks"]]
    return res

DATE_CHECK = re.compile(r"→\s*20\d\d|→2027|誤った日付|次回")


def strip_full_transcript(md):
    # 後ろの見出しは、前の版の出力を採点し直すとき。
    return re.split(r"\n-{3,}\s*\n+## (?:文字起こし全文|Full Transcript)", md)[0]


def score(case, md):
    checks = score_body(case, strip_full_transcript(md))
    nodate = [(n, ok) for n, ok in checks if not DATE_CHECK.search(n)]
    return checks, nodate


