#!/usr/bin/env python3
"""同梱の架空会議を順に処理する。入力は eval/fixtures、出力は tmp/eval のみ。"""
import argparse
import json
import math
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
import host_memory
from scoring import score
from speakers import campaign_checks, recognition_score

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "eval/fixtures"
CASES = sorted(p.name for p in FIXTURES.iterdir() if (p / "case.json").is_file())
LOCAL = ROOT / "dist/local/bin/minutes"
BINARY = LOCAL if LOCAL.is_file() else ROOT / ".build/release/minutes"


def require_idle():
    """録音・処理中のアプリがあれば測定しない。同じメモリを取り合うほかのアプリも確かめる。"""
    data = Path.home() / "Library/Application Support/MinutesApp"
    queue = data.parent / "MeetingTranscriber/ipc/pipeline_queue.json"
    if queue.exists() and any(j["state"] in {"waiting", "transcribing", "diarizing", "generatingProtocol"}
                              for j in json.loads(queue.read_bytes())):
        raise SystemExit("ほかの議事録アプリが処理中です")
    jobs = data / "jobs.json"
    # 後ろは前の版の目印。
    if (jobs.exists() and json.loads(jobs.read_bytes())["jobs"]) or any(
            any((data / "recordings-staging").glob("*" + end)) for end in ("_録音中.marker", "_recording.marker")):
        raise SystemExit("録音や未完了の処理があるので測定を止めました")


def inputs(name, dual, delay):
    case = FIXTURES / name
    if dual is None:
        return ["--audio", case / "mix.wav"]
    if not re.fullmatch(r"[a-zA-Z0-9_.-]*", dual):
        raise ValueError("音声の印を確認してください")
    base = ROOT / "tmp/dual_audio"
    paths = [base / f"{name}{dual}_{track}.wav" if dual or not (case / f"{track}.wav").exists()
             else case / f"{track}.wav" for track in ("app", "mic")]
    if not all(p.is_file() for p in paths):
        raise SystemExit("先に make_dual_audio.py で指定した架空録音を用意してください")
    return ["--app", paths[0], "--mic", paths[1], "--mic-delay", str(delay)]


def quality(case, transcript, md="", reference=True):
    spec = json.loads((case / "case.json").read_bytes())
    spec["transcript"] = (case / "transcript.txt").read_text(encoding="utf-8")
    checks, nodate = score(spec, md) if md else ([], [])
    good, count, _, labels, errors, length, deletions = recognition_score(case / "transcript.txt", transcript)
    if not count:
        raise ValueError("一致する文字がなく採点できません")
    ref = case / "reference.txt"
    checks_asr = campaign_checks(transcript) if case.name == "04_campaign_promo" else {}
    return dict(asr_checks=checks_asr, character_errors=errors, reference_characters=length, deletions=deletions, cer=errors/length,
                speaker_correct=good, speaker_total=count, labels=labels,
                matches_reference=(ref.read_bytes() == transcript.read_bytes()
                                   if reference and ref.is_file() else None),
                passed=sum(ok for _, ok in checks), total=len(checks),
                passed_nodate=sum(ok for _, ok in nodate), total_nodate=len(nodate),
                failed=[label for label, ok in checks if not ok])


def run_one(args, name, dest):
    require_idle()
    command = [args.binary, "bench" if args.bench else "run", "--json", "--title", name,
               "--out", dest / "out", "--data", dest / "data"]
    if args.models:
        command.extend(["--models", args.models])
    command.extend(inputs(name, args.dual, args.mic_delay))
    before = host_memory.snapshot()
    start = time.monotonic()
    result = subprocess.run(command, capture_output=True, timeout=args.timeout)
    wall = time.monotonic() - start
    memory = host_memory.difference(before, host_memory.snapshot())
    if result.returncode:
        raise SystemExit(f"{name} の処理失敗（終了コード {result.returncode}）")
    report = json.loads(result.stdout)
    if report["state"] != "done" or not report.get("transcriptPath"):
        raise SystemExit("文字起こしが完了しませんでした")
    transcript = dest / f"{name}.txt"
    shutil.copyfile(report["transcriptPath"], transcript)
    md = ""
    if report.get("protocolPath"):
        document = dest / f"{name}.md"
        shutil.copyfile(report["protocolPath"], document)
        md = document.read_text(encoding="utf-8")
    row = quality(FIXTURES / name, transcript, md, reference=args.dual is None)
    row.update(case=name, wall_s=wall, host_memory=memory, state=report["state"],
               stages=report["stages"], warnings=report["warnings"], peak_bytes=report["peakFootprintBytes"],
               generated=bool(md.strip()), echo=report["echo"])
    with (dest / "summary.jsonl").open("a", encoding="utf-8") as out:
        print(json.dumps(row, ensure_ascii=False), file=out)
    print(f"{name} {wall:.1f}s 話者 {row['speaker_correct']/row['speaker_total']:.1%} "
          f"CER {row['cer']:.1%} 削除 {row['deletions']} 基準一致 {row['matches_reference']} 議事録 {row['passed_nodate']}/{row['total_nodate']} "
          f"警告 {len(report['warnings'])}", flush=True)
    return not report["warnings"] and (args.bench or row["generated"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--label", required=True)
    parser.add_argument("--bench", action="store_true")
    parser.add_argument("--dual", help="2本の音声を選ぶ。標準は空文字、生成した音声は _echo_d0.5 など")
    parser.add_argument("--mic-delay", type=float, default=0.0)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--models", type=Path)
    parser.add_argument("--timeout", type=int, default=3600)
    parser.add_argument("cases", nargs="+", choices=CASES)
    args = parser.parse_args()
    if args.binary is None:
        args.binary = BINARY
    if not args.binary.is_file() or args.timeout < 1 or not math.isfinite(args.mic_delay):
        parser.error("実行ファイルと制限時間を確認してください")
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", args.label) or len(set(args.cases)) != len(args.cases):
        parser.error("ラベルに英数字・ハイフン・下線を使い、ケースの重複を避けてください")
    dest = ROOT / "tmp/eval" / args.label
    if dest.exists():
        parser.error("測定済みです。別のラベルを指定してください")
    require_idle()
    dest.mkdir(parents=True)
    ok = True
    for name in args.cases:
        ok = run_one(args, name, dest) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
