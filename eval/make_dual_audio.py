#!/usr/bin/env python3
"""架空の会議の台本から、2 本の録音（相手側 _app とマイク _mic）を作る。

  python3 eval/make_dual_audio.py 01_poc_kickoff                       # エコーもずれも無し
  python3 eval/make_dual_audio.py --echo 0.3 --mic-delay 0.5 01_poc_kickoff
  python3 eval/make_dual_audio.py --fixtures                           # 評価の入力になる WAV を台本の横に作る

- eval/fixtures/ の架空台本を使い、macOS の say と afconvert で生成する。
- 台本の最初の話者を「自分」（マイク側）にし、ほかの話者を相手側に置く。2 本は同じ時刻の上に並べる。
- --echo: 相手の声を、この倍率・40ms 遅れでマイクに足す（スピーカーで聞いた会議の真似）。
- --fixtures: 足りない app.wav・mic.wav・mix.wav だけを eval/fixtures/<会議>/ に作る（Git に入れない）。既にあるものは変えない。
  読み上げの声は macOS の版で変わるので、採点の値はほかの Mac とそのまま比べられない。
- --mic-delay: マイクの録音が、この秒数だけ遅れて始まったことにする（マイクの先頭を削る）。minutes run の --mic-delay に同じ値を渡す。
- 出力は tmp/dual_audio/<会議>[_<印>]_app.wav・_mic.wav（Git に入れない）。
"""
import argparse, array, os, re, subprocess, tempfile, wave
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "eval/fixtures"
LINE = re.compile(r"^\[(?:\d+:)?\d{2}:\d{2}\]\s*([^:：]+?)\s*[:：]\s*(.+)$")
VOICES = [(1.00, 200), (0.80, 185), (1.20, 210), (0.68, 190), (1.32, 195)]
GAP = 0.45
RATE = 16000


def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL)


def speak(job):
    """1 発言を読み上げ、16kHz・16bit の標本にする。"""
    tmp, i, text, pitch, wpm = job
    raw, shifted, seg = (os.path.join(tmp, f"{i:03d}_{n}.wav") for n in ("raw", "shift", "16k"))
    run("say", "-v", "Kyoko", "-r", str(round(wpm / pitch)), "--file-format=WAVE",
        "--data-format=LEI16@22050", "-o", raw, text)
    with wave.open(raw, "rb") as r:
        params, data = r.getparams(), r.readframes(r.getnframes())
    with wave.open(shifted, "wb") as w:
        w.setnchannels(params.nchannels)
        w.setsampwidth(params.sampwidth)
        w.setframerate(round(params.framerate * pitch))
        w.writeframes(data)
    run("afconvert", shifted, seg, "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1")
    with wave.open(seg, "rb") as r:
        return array.array("h", r.readframes(r.getnframes()))


def synthesize(lines):
    """発言ごとの標本と話者。読み上げは 4 つずつ並べる。"""
    speakers = {}
    for spk, _ in lines:
        speakers.setdefault(spk, len(speakers))
    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(4) as pool:
        jobs = [(tmp, i, text, *VOICES[speakers[spk] % len(VOICES)]) for i, (spk, text) in enumerate(lines)]
        return [(spk, samples) for (spk, _), samples in zip(lines, pool.map(speak, jobs))]


def write(path, samples):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(samples.tobytes())


def script_lines(case):
    text = (FIXTURES / case / "transcript.txt").read_text(encoding="utf-8")
    return [m.groups() for m in (LINE.match(l.strip()) for l in text.splitlines()) if m]


def tracks(lines):
    """同じ時刻の上に並べた、相手側とマイクの標本。"""
    segments = synthesize(lines)
    gap = int(RATE * GAP)
    total = sum(len(s) + gap for _, s in segments)
    app, mic = array.array("h", bytes(2 * total)), array.array("h", bytes(2 * total))
    pos = 0
    for spk, s in segments:
        target = mic if spk == lines[0][0] else app
        target[pos:pos + len(s)] = s
        pos += len(s) + gap
    return app, mic


def make_fixtures():
    for folder in sorted(p for p in FIXTURES.iterdir() if (p / "transcript.txt").is_file()):
        missing = [n for n in ("app", "mic", "mix") if not (folder / f"{n}.wav").exists()]
        if missing:
            app, mic = tracks(script_lines(folder.name))
            # 話す時刻が重ならないので、足すだけで割れない。
            made = {"app": app, "mic": mic, "mix": array.array("h", (a + m for a, m in zip(app, mic)))}
            for name in missing:
                write(str(folder / f"{name}.wav"), made[name])
        print(folder.name, "作成 " + "・".join(missing) if missing else "作成済み")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("case", nargs="?", choices=sorted(p.name for p in FIXTURES.iterdir() if p.is_dir()))
    ap.add_argument("--echo", type=float, default=0.0)
    ap.add_argument("--mic-delay", type=float, default=0.0)
    ap.add_argument("--fixtures", action="store_true")
    a = ap.parse_args()
    if a.fixtures:
        return make_fixtures()
    if a.case is None:
        ap.error("会議の名前か --fixtures を指定してください")
    lines = script_lines(a.case)
    me = lines[0][0]
    app, mic = tracks(lines)
    total = len(app)
    if a.echo > 0:
        lag = int(RATE * 0.04)
        for i in range(lag, total):
            mixed = mic[i] + int(app[i - lag] * a.echo)
            mic[i] = max(-32768, min(32767, mixed))
    cut = int(RATE * a.mic_delay)
    mic = mic[cut:]
    tag = ("_echo" if a.echo else "") + (f"_d{a.mic_delay:g}" if a.mic_delay else "")
    outdir = os.path.join(ROOT, "tmp", "dual_audio")
    os.makedirs(outdir, exist_ok=True)
    base = os.path.join(outdir, a.case + tag)
    write(base + "_app.wav", app)
    write(base + "_mic.wav", mic)
    print(f"{base}_app.wav / _mic.wav: 自分={me}, 発言 {len(lines)}, {total / RATE:.0f} 秒, "
          f"エコー {a.echo}, マイクの遅れ {a.mic_delay} 秒")


if __name__ == "__main__":
    main()
