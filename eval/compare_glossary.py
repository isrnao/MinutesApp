#!/usr/bin/env python3
"""Nano の実出力（架空会議）から、用語集の渡し方ごとに議事録を作って比べる。

  python3 -B eval/compare_glossary.py --label r1 --arms none replace proposed:g20 --cases 01_poc_kickoff --repeats 3
  python3 -B eval/compare_glossary.py --grade tmp/eval/glossary_r1        # 保存した本文の採点だけをやり直す

- 生成は CLI の regenerate を使う（製品と同じ依頼文の組み立て・サーバーの設定・排他）。用語集はテンプレートに差し込む。
- arm は「none」「replace（文字列置換）」「review:<用語集>（読みで候補を出し LLM が判定。CLI の --glossary）」「<書き方>:<用語集>（依頼文に差し込む）」。書き方は eval/glossary/prompts/<名前>.txt。
  先頭行の `@位置` が差し込む場所（top=先頭、rules=「出力の構成」の前、end=「文字起こし:」の直前、after=文字起こしの後）。`{TERMS}` に一覧が入る。
- 議事録の見出しより前に書かれた行（「用語の補正:」の宣言）は、採点の前に外す。原文は .raw.md に残す。
- 入力は eval/glossary/nano/、正解表は eval/glossary/spec.json、出力は tmp/eval/glossary_<label>/。
"""
import argparse
import json
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
import host_memory
from run_cases import BINARY, CASES, FIXTURES, ROOT, require_idle
from scoring import score, strip_full_transcript

DATA = ROOT / "eval/glossary"
SPEC = json.loads((DATA / "spec.json").read_bytes())
TEMPLATE = (ROOT / "Sources/MinutesRuntime/Resources/ja_v4.md").read_text(encoding="utf-8")
ANCHORS = {"rules": "# 出力の構成（見出しは変えない）", "end": "---\n文字起こし:"}


def entries(name):
    return json.loads((DATA / f"{name}.json").read_bytes())["entries"]


def render(items, style):
    if style == "block":
        return "\n\n".join(f"- {x['term']}" + (f"\n  {x['note']}" if x["note"] else "") for x in items)
    return "\n".join(f"- {x['term']}" + (f": {x['note']}" if x["note"] else "") for x in items)


def template_for(arm):
    """テンプレートと、文字起こしの後ろに足す文。"""
    if ":" not in arm or arm.startswith("review:"):
        return TEMPLATE, ""
    prompt, name = arm.split(":")
    head, text = (DATA / "prompts" / f"{prompt}.txt").read_text(encoding="utf-8").split("\n", 1)
    position, _, style = head.lstrip("@").partition(" ")
    block = text.replace("{TERMS}", render(entries(name), style or "line")).strip() + "\n\n"
    if position == "top":
        return block + TEMPLATE, ""
    if position == "after":
        return TEMPLATE, "\n\n---\n（文字起こしはここまで）\n\n" + block
    anchor = ANCHORS[position]
    assert TEMPLATE.count(anchor) == 1
    return TEMPLATE.replace(anchor, block + anchor), ""


def replaced(text):
    table = dict(SPEC["rules"])
    pattern = "|".join(re.escape(k) for k in sorted(table, key=lambda k: (-len(k), k)))
    return re.sub(pattern, lambda m: table[m[0]], text)


def grade(case, body, glossary=None):
    spec = json.loads((FIXTURES / case / "case.json").read_bytes())
    spec["transcript"] = (FIXTURES / case / "transcript.txt").read_text(encoding="utf-8")
    checks, nodate = score(spec, body)
    states = {}
    for t in SPEC["terms"].get(case, []):
        good = re.search(t.get("ok") or SPEC["official"].get(t["term"], re.escape(t["term"])), body)
        states[t["term"]] = ("wrong" if re.search(t["wrong"], body) else "ok" if good
                             else "missing" if t.get("must") else "absent")
    spoken = set(SPEC["spoken"][case])
    # 会議に出ていない登録語が本文に現れた数（混入）。用語集なしの条件でも同じ一覧で数える。
    intrusions = [k for k, p in SPEC["official"].items() if k not in spoken and re.search(p, body)]
    kept = {k["name"]: not re.search(k["bad"], body) and bool(re.search(k["ok"], body)) for k in SPEC["keep"].get(case, [])}
    leaks = [p for p in SPEC["note_leak"] if re.search(p, body)] if case != "07_exhibition_prep" else []
    return dict(terms=states, intrusions=intrusions, kept=kept, leaks=leaks, passed=sum(ok for _, ok in checks), total=len(checks),
                passed_nodate=sum(ok for _, ok in nodate), total_nodate=len(nodate), failed=[n for n, ok in checks if not ok])


def run(binary, arm, case, dest, repeat):
    require_idle()
    meeting = json.loads((FIXTURES / case / "case.json").read_bytes())
    clock = meeting["time"] if re.fullmatch(r"\d\d:\d\d", meeting["time"]) else "15:00"
    text = (DATA / "nano" / f"{case}.txt").read_text(encoding="utf-8")
    with tempfile.TemporaryDirectory(prefix="minutes-glossary-") as tmp:
        tmp = Path(tmp)
        template, tail = template_for(arm)
        (tmp / "in.txt").write_text((replaced(text) if arm == "replace" else text) + tail, encoding="utf-8")
        (tmp / "template.md").write_text(template, encoding="utf-8")
        command = [binary, "regenerate", "--transcript", tmp / "in.txt", "--out", tmp, "--template", tmp / "template.md",
                   "--date", f"{meeting['date']}T{clock}:00+09:00", "--json"]
        # 指定しないとアプリの用語集が使われるので、ほかの条件では必ず none にする。
        command += ["--glossary", DATA / f"{arm.split(':')[1]}.json" if arm.startswith("review:") else "none"]
        before, start = host_memory.snapshot(), time.monotonic()
        result = subprocess.run(command, capture_output=True)
        wall = time.monotonic() - start
        # 後ろは、前の版と比べるときの出力先。
        files = [f for folder in ("議事録", "protocols") for f in (tmp / folder).glob("*.md")]
        if result.returncode or len(files) != 1:
            raise SystemExit(f"{arm} {case} の生成に失敗しました: {result.stderr.decode(errors='replace')[:300]}")
        raw = strip_full_transcript(files[0].read_text(encoding="utf-8"))
    heading = re.search(r"(?m)^# ", raw)
    body = raw[heading.start():] if heading else raw
    name = f"{arm.replace(':', '-')}__{case}__{repeat}"
    (dest / f"{name}.md").write_text(body, encoding="utf-8")
    if body != raw:
        (dest / f"{name}.raw.md").write_text(raw, encoding="utf-8")
    memory = host_memory.difference(before, host_memory.snapshot()) or {}
    row = dict(arm=arm, case=case, repeat=repeat, wall=wall, corrections=result.stderr.decode(errors="replace").strip(), characters=len(body), swapouts=memory.get("swapouts_bytes"), **json.loads(result.stdout))
    with (dest / "runs.jsonl").open("a", encoding="utf-8") as out:
        print(json.dumps(row, ensure_ascii=False), file=out)
    return row, body


def report(dest):
    rows = [json.loads(line) for line in (dest / "runs.jsonl").read_text(encoding="utf-8").splitlines()]
    for r in rows:
        r.update(grade(r["case"], (dest / f"{r['arm'].replace(':', '-')}__{r['case']}__{r['repeat']}.md").read_text(encoding="utf-8")))
    for arm in dict.fromkeys(r["arm"] for r in rows):
        group = [r for r in rows if r["arm"] == arm]
        states = [s for r in group for s in r["terms"].values() if s != "absent"]
        kept = [v for r in group for v in r["kept"].values()]
        print(f"\n■ {arm}　{len(group)}回")
        print(f"  用語 {states.count('ok')}/{len(states)}（誤認のまま {states.count('wrong')}、出ない {states.count('missing')}）"
              f"　紛らわしい語の維持 {sum(kept)}/{len(kept)}　混入 {sum(len(r['intrusions']) for r in group)}　補足の漏れ {sum(len(r['leaks']) for r in group)}")
        print(f"  採点 {sum(r['passed'] for r in group)}/{sum(r['total'] for r in group)}　日付以外 {sum(r['passed_nodate'] for r in group)}/{sum(r['total_nodate'] for r in group)}"
              f"　最初の出力 中央値 {statistics.median(r['llmFirstContent'] for r in group):.1f}秒　以後 {statistics.median(r['llmRemaining'] for r in group):.1f}秒　字数 {statistics.median(r['characters'] for r in group):.0f}"
              f"　用語の判定 {statistics.median(r.get('llmReview', 0) for r in group):.1f}秒　全体 {statistics.median(r['wall'] for r in group):.1f}秒")
        for case in dict.fromkeys(r["case"] for r in group):
            sub = [r for r in group if r["case"] == case]
            terms = {t: "/".join(r["terms"][t] for r in sub) for t in sub[0]["terms"]}
            bad = {t: v for t, v in terms.items() if set(v.split("/")) - {"ok", "absent"}}
            lost = [k for r in sub for k, v in r["kept"].items() if not v]
            print(f"    {case}: 採点 {'/'.join(str(r['passed']) for r in sub)} of {sub[0]['total']}　用語の失敗 {bad or 'なし'}"
                  f"　混入 {[i for r in sub for i in r['intrusions']]}　維持の失敗 {lost}　漏れ {[i for r in sub for i in r['leaks']]}")
            for line in dict.fromkeys(r.get("corrections", "") for r in sub):
                if line:
                    print(f"      {line}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--label")
    parser.add_argument("--grade", type=Path)
    parser.add_argument("--arms", nargs="+", default=["none"])
    parser.add_argument("--cases", nargs="+", choices=CASES, default=CASES[:6])
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--binary", type=Path, default=BINARY)
    args = parser.parse_args()
    if args.grade:
        return report(args.grade)
    if not args.label or not re.fullmatch(r"[a-zA-Z0-9_-]+", args.label):
        parser.error("英数字のラベルを指定してください")
    for arm in args.arms:
        template_for(arm)
    dest = ROOT / "tmp/eval" / f"glossary_{args.label}"
    dest.mkdir(parents=True)
    # 時間帯の偏りを避けるため、条件を会議ごとに交互に流す。
    for repeat in range(args.repeats):
        for case in args.cases:
            for i in range(len(args.arms)):
                arm = args.arms[(i + repeat) % len(args.arms)]
                row, _ = run(args.binary, arm, case, dest, repeat)
                print(f"{repeat} {case} {arm} {row['wall']:.0f}s", flush=True)
    report(dest)


if __name__ == "__main__":
    main()
