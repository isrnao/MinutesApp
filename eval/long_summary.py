#!/usr/bin/env python3
"""long_meeting.py の結果を、条件ごとに「初回」と「2周目からの中央値」に分けて表示する。

  python3 -B eval/long_summary.py tmp/long/<名前>/results.jsonl [--save tmp/<名前>.json]

時間は秒、メモリは十進 MB。--save は架空会議の条件と指標だけを残す（パスや本文は入れない）。
"""
import argparse
import json
from pathlib import Path
from statistics import median

STAGES = ("analysisElapsed", "transcribing", "echoCancelling", "asrLoad", "asrInference", "asrMicrophoneWait",
          "echoOverlap", "diarizing", "nemotronLoad", "nemotronInference", "voiceEmbeddings", "voiceLoad",
          "voicePrepare", "voiceInference", "voiceFirstInference", "audioLoad", "echoCheck")


def figures(row):
    """1件の指標。無い工程は入れない。"""
    seen = row["watch"]
    speech = [c for c in seen["children"] if c["name"] == "speech"]
    values = {key: row["stages"][key] for key in STAGES if key in row["stages"]}
    values.update(
        cpu=row["cpu_seconds"], sum_peak=seen["sum_peak"] / 1e6, parent_peak=seen["parent_peak"] / 1e6,
        child_peak=seen["child_peak"] / 1e6, mb_seconds=seen["mb_seconds"],
        child_seconds=sum(c["seconds"] for c in speech), child_mb_seconds=sum(c["mb_seconds"] for c in speech),
        wired_rise=(seen["wired"][1] - seen["wired"][0]) / 1e6,
        compressed_rise=(seen["compressed"][1] - seen["compressed"][0]) / 1e6, free_min=seen["free_min"] / 1e6,
        swapouts=seen["host"]["swapouts_bytes"] / 1e6, swapins=seen["host"]["swapins_bytes"] / 1e6,
        pageins=seen["host"]["pageins_bytes"] / 1e6, swap_used_rise_mib=seen["swap_used_mib"][1] - seen["swap_used_mib"][0])
    return values


def middle(rows):
    values = [figures(row) for row in rows]
    return {key: round(median(v[key] for v in values), 3) for key in values[0] if all(key in v for v in values)}


def summarize(rows):
    groups = {}
    for row in rows:
        groups.setdefault((row["seconds"], row["variant"], row["arm"]), []).append(row)
    result = []
    for (seconds, variant, arm), group in groups.items():
        later = [row for row in group if not row["first"]]
        result.append(dict(
            seconds=seconds, variant=variant, arm=arm, runs=len(group),
            first=middle(group[:1]), median=middle(later) if later else None,
            elapsed=[round(row["stages"]["analysisElapsed"], 3) for row in group],
            transcripts=sorted({row["sha256"][:16] for row in group}),
            voices=sorted({row["voices_sha256"][:16] for row in group if "voices_sha256" in row}),
            cancellation=sorted({str(row["echo"].get("cancellation")) for row in group}),
            warnings=sum(len(row["warnings"]) for row in group), thermal=[row["watch"]["thermal"] for row in group],
            windows=[row["stages"][f"voiceWindowCount{i}"] for row in group[:1] for i in range(4)
                     if f"voiceWindowCount{i}" in row["stages"]],
            grade={k: v for k, v in group[0]["grade"].items() if k != "block_errors"}, phases=group[0]["watch"]["phases"]))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("files", type=Path, nargs="+")
    parser.add_argument("--save", type=Path)
    args = parser.parse_args()
    rows = [json.loads(line) for path in args.files for line in path.read_text().splitlines()]
    result = summarize(rows)
    for item in result:
        for kind in ("first", "median"):
            v = item[kind]
            if v is None:
                continue
            print(f"{item['seconds']}s {item['variant']} {item['arm']} {'初回' if kind == 'first' else '以後'}"
                  f" 解析 {v['analysisElapsed']:.2f} 補正 {v.get('echoCancelling', 0):.2f} 待ち {v.get('asrMicrophoneWait', 0):.2f}"
                  f" CPU {v['cpu']:.1f} 話者 {v['diarizing']:.2f} 声 {v['voiceEmbeddings']:.2f}"
                  f" 親子 {v['sum_peak']:.0f} 親 {v['parent_peak']:.0f} 子の占有 {v['child_mb_seconds']:.0f}MB秒"
                  f" 固定+{v['wired_rise']:.0f} 圧縮+{v['compressed_rise']:.0f} スワップアウト {v['swapouts']:.1f}")
        print(f"    文字起こし {len(item['transcripts'])}種 声 {len(item['voices'])}種 判定 {item['cancellation']}"
              f" 警告 {item['warnings']} 各回 {item['elapsed']}")
    if args.save:
        args.save.parent.mkdir(parents=True, exist_ok=True)
        with args.save.open("x", encoding="utf-8") as out:
            json.dump(result, out, ensure_ascii=False, indent=1)


if __name__ == "__main__":
    main()
