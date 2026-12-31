#!/usr/bin/env python3
"""架空会議04を繰り返した長い入力で、検証用 CLI の bench（解析全体）を監視しながら測る。

  python3 -B eval/long_meeting.py dist/local/candidate.XXXX <名前> --seconds 680 1800 3600 7200
  python3 -B eval/long_meeting.py dist/local/candidate.XXXX <名前> --seconds 165 --repeats 4 \\
      --arm base= --arm nomic='--no-mic'

- 入力は echo（40ms 遅れの相手の声をマイクに足す）、clean（元の2本）、remote（マイクを除外）。
- 170秒（末尾の無音を含む）を単位に繰り返し、指定の長さで切る。165秒だけは繰り返しも無音も足さない。
- 1件ずつ、短い長さから流す。期限は直前の長さの実測から決める。異常時はその試験を止め、長い条件へ進まない。
- 長い文字起こしは170秒ごとに分けて採点する。全文を一度に speakers.align へ渡さない（文字数の積のメモリを使う）。
- 出力は tmp/long/<名前>/。結果の JSON に本文は入れない。
"""
import argparse
import array
import collections
import hashlib
import json
import re
import shlex
import sys
import wave
from pathlib import Path

sys.dont_write_bytecode = True
import watch
from watch import status
from speakers import LINE, align, normalize

ROOT = Path(__file__).resolve().parents[1]
CASE = ROOT / "eval/fixtures/04_campaign_promo"
WORK = ROOT / "tmp/long"
RATE = 16000
BLOCK = 170
ORIGINAL = 165
FIRST_DEADLINE = 240
VARIANTS = ("echo", "clean", "remote")
BLOCK_BYTES = 1 << 20


def unit(variant, padded=True):
    """1回分の (相手側, マイク)。"""
    tracks = []
    for name in ("app", "mic"):
        with wave.open(str(CASE / (name + ".wav"))) as reader:
            if (reader.getframerate(), reader.getnchannels(), reader.getsampwidth()) != (RATE, 1, 2):
                raise SystemExit("架空会議の形式が想定と違います")
            tracks.append(array.array("h", reader.readframes(reader.getnframes())))
    app, mic = tracks
    if variant == "echo":
        # overlap/run.py と同じ加工。マイクを35%に下げ、40ms 遅れで相手の声の30%を足す。
        for i in range(640, min(len(mic), len(app) + 640)):
            mic[i] = min(32767, max(-32768, int(mic[i] * .35) + int(app[i - 640] * .3)))
    if padded:
        for data in tracks:
            data.extend(array.array("h", [0]) * (-len(data) % (10 * RATE)))
        if any(len(data) != BLOCK * RATE for data in tracks):
            raise SystemExit("繰り返しの単位が170秒になりません")
    return [data.tobytes() for data in tracks]


def prepare(dest, variant, seconds):
    """順に書き出す。長さ分の配列は作らない。"""
    dest.mkdir(parents=True)
    for name, data in zip(("app", "mic"), unit(variant, padded=seconds != ORIGINAL)):
        left = len(data) if seconds == ORIGINAL else seconds * RATE * 2
        with wave.open(str(dest / (name + ".wav")), "wb") as out:
            out.setparams((1, 2, RATE, 0, "NONE", ""))
            while left > 0:
                for start in range(0, min(left, len(data)), BLOCK_BYTES):
                    out.writeframesraw(data[start:min(start + BLOCK_BYTES, left, len(data))])
                left -= len(data)
    return dest


def lines(path):
    found = []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        match = LINE.match(line.strip())
        if match:
            clock = re.match(r"\[((?:\d+:)?\d{2}:\d{2})\]", line.strip())[1]
            at = 0
            for part in clock.split(":"):
                at = at * 60 + int(part)
            found.append((at, match[1], normalize(match[2], False)))
    return found


def grade(transcript, seconds):
    """170秒ごとに台本と照合し、話者の対応は会議全体で1つに決める。途中で切れた最後の区切りは数えない。"""
    reference = lines(CASE / "transcript.txt")
    ref = "".join(text for _, _, text in reference)
    ref_labels = [who for _, who, text in reference for _ in text]
    blocks = collections.defaultdict(list)
    for at, who, text in lines(transcript):
        blocks[at // BLOCK].append((who, text))
    whole = 1 if seconds == ORIGINAL else seconds // BLOCK
    errors, pairs, per_block = 0, collections.Counter(), []
    for index in range(whole):
        hyp = "".join(text for _, text in blocks[index])
        labels = [who for who, text in blocks[index] for _ in text]
        wrong, ops = align(ref, hyp)
        errors += wrong
        per_block.append(wrong)
        i = j = 0
        for op in ops:
            if op == "=":
                pairs[ref_labels[i], labels[j]] += 1
            i += op in "=SD"
            j += op in "=SI"
    best = {}
    for (who, label), count in pairs.items():
        if count > best.get(label, ("", 0))[1]:
            best[label] = (who, count)
    correct = sum(count for (who, label), count in pairs.items() if best[label][0] == who)
    return dict(blocks=whole, character_errors=errors, reference_characters=len(ref) * whole,
                block_errors=per_block, speaker_correct=correct, speaker_total=sum(pairs.values()), labels=len(best))


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def read_report(output):
    """LocalVQE が JSON の前に書く行を読み飛ばす。"""
    text = output.decode()
    found = re.search(r"(?m)^\{", text)
    if not found:
        raise SystemExit("bench の結果を読み取れません")
    return json.JSONDecoder().raw_decode(text[found.start():])[0]


def measure(binary, source, dest, variant, seconds, extra, deadline):
    """1件を流す。dest は新規。"""
    dest.mkdir(parents=True)
    command = [binary, "bench", "--json", "--title", "long", "--app", source / "app.wav", "--mic", source / "mic.wav",
               "--mic-delay", "0", "--out", dest / "out", "--data", dest / "data", *extra]
    if variant == "remote":
        command.append("--no-mic")
    done, record = watch.run(command, deadline, stages=dest / "data/processing_times.jsonl", trace=dest / "trace.json")
    if done.returncode:
        raise SystemExit(f"bench が失敗しました（終了コード {done.returncode}）")
    report = read_report(done.stdout)
    if report["state"] != "done" or not report.get("transcriptPath"):
        raise SystemExit("文字起こしが完了しませんでした")
    row = dict(variant=variant, seconds=seconds, deadline=deadline, sha256=digest(report["transcriptPath"]),
               stages=report["stages"], echo=report["echo"], warnings=report["warnings"],
               reported_peak=report["peakFootprintBytes"], reported_worker_peak=report.get("workerPeakBytes"),
               grade=grade(report["transcriptPath"], seconds), watch=record)
    voices = dest / "data/voices.json"
    if voices.is_file():
        row["voices_sha256"] = digest(voices)
    return row


def brief(row):
    stages, seen = row["stages"], row["watch"]
    wait = stages.get("asrMicrophoneWait")
    return (f"{row['arm']} {row['variant']} {row['seconds']}s #{row['repeat']}: 解析 {stages['analysisElapsed']:.1f}s"
            f" 補正 {stages.get('echoCancelling', 0):.1f} 待ち {wait or 0:.1f}"
            f" 話者 {stages['diarizing']:.1f}(声 {stages.get('voiceEmbeddings', 0):.1f})"
            f" 親子ピーク {seen['sum_peak']/1e6:.0f}MB 親 {seen['parent_peak']/1e6:.0f} CPU {row['cpu_seconds']:.0f}s"
            f" 固定 {seen['wired'][0]/1e9:.2f}→{seen['wired'][1]/1e9:.2f}GB"
            f" スワップアウト {seen['host']['swapouts_bytes']/1e6:.1f}MB 警告 {len(row['warnings'])}"
            f" 誤り {row['grade']['character_errors']}/{row['grade']['reference_characters']}"
            f" 話者 {row['grade']['speaker_correct']}/{row['grade']['speaker_total']} {row['sha256'][:8]}")


def parse_arm(text):
    name, separator, options = text.partition("=")
    if not separator or not re.fullmatch(r"[a-zA-Z0-9_-]+", name):
        raise argparse.ArgumentTypeError("名前=bench の追加の引数 の形で指定してください")
    return name, shlex.split(options)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("package", type=Path, nargs="+", help="検証用の候補。複数なら版の比較")
    parser.add_argument("label")
    parser.add_argument("--seconds", type=int, nargs="+", default=[680])
    parser.add_argument("--variants", nargs="+", choices=VARIANTS, default=["echo", "clean"])
    parser.add_argument("--arm", type=parse_arm, action="append", help="名前=追加の引数。比べる条件だけを変える")
    parser.add_argument("--repeats", type=int, default=1)
    parser.add_argument("--deadline", type=int, help="最初の長さの期限（秒）")
    args = parser.parse_args()
    if not re.fullmatch("[a-zA-Z0-9_-]+", args.label) or args.repeats < 1:
        parser.error("保存名と反復回数を確認してください")
    if sorted(set(args.seconds)) != args.seconds or min(args.seconds) < ORIGINAL or max(args.seconds) > 7200:
        parser.error("長さは165〜7200秒を短い順に指定してください")
    local = (ROOT / "dist/local").resolve()
    binaries = [p.resolve() / "bin/minutes" for p in args.package]
    if not all(b.is_file() and b.is_relative_to(local) for b in binaries):
        parser.error("dist/local の検証用パッケージを指定してください")
    arms = [(name, options, binaries[0]) for name, options in args.arm or [("base", [])]]
    arms += [(f"package{i}", [], b) for i, b in enumerate(binaries[1:], 1)]
    if len({name for name, _, _ in arms}) != len(arms):
        parser.error("条件の名前が重なっています")
    status()
    dest = WORK / args.label
    dest.mkdir(parents=True)
    (dest / "conditions.json").write_text(json.dumps(dict(
        binaries={name: digest(b) for name, _, b in arms}, arms={name: options for name, options, _ in arms},
        seconds=args.seconds, variants=args.variants, repeats=args.repeats), ensure_ascii=False, indent=1))
    deadlines = {}
    with (dest / "results.jsonl").open("x") as log:
        for index, seconds in enumerate(args.seconds):
            for variant in args.variants:
                source = prepare(dest / "input" / f"{variant}-{seconds}", variant, seconds)
                walls = []
                for repeat in range(args.repeats):
                    for turn in range(len(arms)):
                        name, options, binary = arms[(turn + repeat) % len(arms)]
                        limit = args.deadline or FIRST_DEADLINE
                        if index:
                            # 直前の長さの最長の実測に、長さの比と余裕の2倍を掛ける。
                            previous = args.seconds[index - 1]
                            limit = int(deadlines[variant] * seconds / previous * 2) + 30
                        run = dest / "runs" / f"{variant}-{seconds}-{name}-{repeat}"
                        row = measure(binary, source, run, variant, seconds, options, limit)
                        row.update(arm=name, repeat=repeat, first=repeat == 0,
                                   cpu_seconds=row["watch"]["parent_cpu"] + sum(
                                       c["cpu_seconds"] for c in row["watch"]["children"]))
                        walls.append(row["watch"]["wall"])
                        print(json.dumps(row, ensure_ascii=False), file=log, flush=True)
                        print(brief(row), flush=True)
                deadlines[variant] = max(walls)
                for name in ("app", "mic"):
                    (source / (name + ".wav")).unlink()  # この試験で作った入力。120分では1組460MBになる
    return 0


if __name__ == "__main__":
    sys.exit(main())
