"""モデルや実会議にアクセスせず、架空会議と比較集計を検査する。"""
import io
import json
import tempfile
import unittest
import wave
from contextlib import redirect_stdout, redirect_stderr
from pathlib import Path
from unittest.mock import patch

import host_memory
import long_meeting
import run_cases
import watch
from speakers import campaign_checks, recognition_score
from scoring import score


HAS_AUDIO = all((run_cases.FIXTURES / name / (track + ".wav")).is_file()
                for name in run_cases.CASES[:4] for track in ("app", "mic", "mix"))
NEEDS_AUDIO = unittest.skipUnless(HAS_AUDIO, "先に make_dual_audio.py --fixtures で音声を作る")


class LongMeetingTests(unittest.TestCase):
    """長時間試験の入力・監視・区切り採点。モデルは使わない。"""

    IDLE = (100.0, {"Pageins": 0, "Swapins": 0, "Swapouts": 0, "Pages occupied by compressor": 5,
                    "Pages wired down": 7, "Pages free": 9})

    @NEEDS_AUDIO
    def test_input_is_cut_at_the_requested_length(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = long_meeting.prepare(Path(tmp) / "a", "echo", 200)
            with wave.open(str(folder / "mic.wav")) as mic, wave.open(str(folder / "app.wav")) as app:
                self.assertEqual((mic.getnframes(), app.getnframes()), (200 * 16000, 200 * 16000))
                data = mic.readframes(mic.getnframes())
            head = data[:30 * 32000]
            self.assertEqual(head, data[170 * 32000:])
            short = long_meeting.prepare(Path(tmp) / "b", "clean", long_meeting.ORIGINAL)
            source = long_meeting.CASE / "app.wav"
            with wave.open(str(short / "app.wav")) as copied, wave.open(str(source)) as original:
                self.assertEqual(copied.readframes(10**7), original.readframes(10**7))

    def test_blocks_are_scored_with_one_speaker_mapping(self):
        text = (long_meeting.CASE / "transcript.txt").read_text(encoding="utf-8")
        shifted = []
        for block in range(3):
            for line in text.splitlines():
                minute, second = map(int, line[1:6].split(":"))
                # 台本の時刻は音声より長い目安なので、1回分の170秒に収める。
                at = int((minute * 60 + second) * .85) + 170 * block
                shifted.append(f"[{at // 60:02d}:{at % 60:02d}]" + line[7:])
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "long.txt"
            path.write_text("\n".join(shifted), encoding="utf-8")
            result = long_meeting.grade(path, 600)
            self.assertEqual((result["blocks"], result["character_errors"], result["block_errors"]), (3, 0, [0, 0, 0]))
            self.assertEqual(result["speaker_correct"], result["speaker_total"])
            # 2つ目の区切りだけラベルが入れ替わると、全体の対応では誤りになる。
            lines = text.count("\n") + (not text.endswith("\n"))
            middle = [s.replace("自分:", "X:").replace("木村:", "自分:").replace("X:", "木村:")
                      for s in shifted[lines:2 * lines]]
            path.write_text("\n".join(shifted[:lines] + middle + shifted[2 * lines:]), encoding="utf-8")
            swapped = long_meeting.grade(path, 600)
            self.assertEqual(swapped["character_errors"], 0)
            self.assertLess(swapped["speaker_correct"], swapped["speaker_total"])

    def test_report_after_library_messages(self):
        self.assertEqual(long_meeting.read_report("読み込み {x}\n{\n \"state\": \"done\"\n}\n".encode()), {"state": "done"})
        with self.assertRaises(SystemExit):
            long_meeting.read_report(b"none")

    def test_monitor_records_child_and_output(self):
        code = "import subprocess; subprocess.run(['/bin/sleep', '0.4']); print('x' * 200000)"
        with patch.object(watch, "status", return_value=self.IDLE), tempfile.TemporaryDirectory() as tmp:
            done, record = watch.run(["/usr/bin/python3", "-c", code], 20, trace=Path(tmp) / "trace.json")
            self.assertIsNone(json.loads((Path(tmp) / "trace.json").read_text())["stopped"])
        self.assertEqual((done.returncode, len(done.stdout)), (0, 200001))
        self.assertIn("sleep", [c["name"] for c in record["children"]])
        self.assertGreaterEqual(record["sum_peak"], record["parent_peak"])
        self.assertEqual(record["host"]["swapouts_bytes"], 0)

    def stopped(self, states, deadline=20):
        """親が止まり、別のプロセス群にいる子も残らないことを確かめる。"""
        code = "import subprocess; p = subprocess.Popen(['/bin/sleep', '30'], start_new_session=True); print(p.pid, flush=True); p.wait()"
        found = []
        original = watch.stop

        def stop(process, members):
            found.extend(members)
            original(process, members)

        with patch.object(watch, "status", side_effect=states), patch.object(watch, "stop", side_effect=stop):
            with self.assertRaises(SystemExit) as raised:
                watch.run(["/usr/bin/python3", "-c", code], deadline)
        self.assertTrue(found)
        self.assertFalse([key for key in found if watch._alive(key)])
        return str(raised.exception)

    def test_swap_growth_pressure_and_deadline_stop_only_this_trial(self):
        used, snap = self.IDLE
        idle = [self.IDLE] * 3
        self.assertIn("スワップアウト", self.stopped(idle + [(used, dict(snap, Swapouts=64 * 1024**2))]))
        self.assertIn("スワップの使用量", self.stopped(idle + [(used + 128, snap)]))

        def pressure():
            yield from idle
            raise SystemExit("メモリ圧迫")
        self.assertIn("メモリ圧迫", self.stopped(pressure()))

        def forever():
            while True:
                yield self.IDLE
        self.assertIn("期限", self.stopped(forever(), deadline=1))


class EvaluationTests(unittest.TestCase):
    def test_host_memory_counters(self):
        def sample(size, reads, compressed):
            return host_memory.parse_vm_stat(
                f"Mach Virtual Memory Statistics: (page size of {size} bytes)\n"
                f"Pageins:  {reads}.\nSwapins: 12.\nSwapouts: 1.\nPages occupied by compressor: {compressed}.\n")
        for size in (4096, 16384):
            first, second = sample(size, 10, 4), sample(size, 13, 2)
            self.assertEqual(host_memory.difference(first, second), dict(
                pageins_bytes=3*size, swapins_bytes=0, swapouts_bytes=0,
                compressed_before_bytes=4*size, compressed_after_bytes=2*size))
            self.assertIsNone(host_memory.difference(second, first))

    def test_host_memory_missing(self):
        self.assertIsNone(host_memory.parse_vm_stat("page size of 16384 bytes\nPageins: 12."))
        self.assertIsNone(host_memory.difference(None, None))
        with patch("host_memory.subprocess.run", side_effect=PermissionError):
            self.assertIsNone(host_memory.snapshot())

    def test_reference_speakers(self):
        counts = []
        for name in run_cases.CASES[:4]:
            case = run_cases.FIXTURES / name
            result = run_cases.quality(case, case / "reference.txt")
            self.assertTrue(result["matches_reference"])
            counts.append((result["speaker_correct"], result["speaker_total"]))
        self.assertEqual(counts, [(1347, 1656), (501, 501), (474, 693), (972, 1033)])

    def test_deadlines_are_bound_to_the_task(self):
        from scoring import task_date_status
        check = dict(task="初稿", date="2026-12-18")
        other = "| 見積 | 乙 | 2026-12-18 | 中 |"
        for value, result in [
            ("来週金曜（2026-12-18）", "correct"), ("12月18日", "correct"), ("12/18", "correct"),
            ("来週金曜（2026-12-11）", "wrong"), ("2027-12-18", "wrong"), ("12/18と12/11", "wrong"),
            ("未定", "unresolved"), ("要確認", "unresolved"), ("来週金曜", "unresolved"),
        ]:
            self.assertEqual(task_date_status(check, f"| 初稿 | 甲 | {value} | 高 |\n{other}"), result)
        self.assertEqual(task_date_status(check, other), "missing")

    def test_next_meeting_is_checked_separately(self):
        from scoring import next_meeting_status
        check = dict(date="2026-12-14")
        for clause, status in [
            ("次回までに整理する。", "missing"),
            ("次回の予定を決定。納品日は12月14日。", "missing"),
            ("次回は来週月曜。", "unresolved"),
            ("次回は来週月曜（2026-12-14）。", "correct"),
            ("次回会議は12月14日。次回は2027-12-14。", "wrong"),
        ]:
            self.assertEqual(next_meeting_status(check, clause + "\n| 初稿 | 甲 | 12/14 | 高 |"), status)

    def test_exclude_full_transcript(self):
        case = {"transcript": "", "checks": [
            {"type": "any", "name": "決定", "patterns": ["決定済み"]}]}
        for heading in ("文字起こし全文", "Full Transcript"):
            checks, _ = score(case, f"# 会議\n---\n## {heading}\n決定済み")
            self.assertFalse(dict(checks)["決定"])

    def test_character_deletion_affects_cer_even_if_speaker_is_correct(self):
        with tempfile.TemporaryDirectory() as tmp:
            reference, hypothesis = Path(tmp) / "r.txt", Path(tmp) / "h.txt"
            reference.write_text("[00:00] A: あいうえお")
            hypothesis.write_text("[00:00] B: あいえお")
            self.assertEqual(recognition_score(reference, hypothesis), (4, 4, 1, 1, 1, 5, 1))

    def test_campaign_checks_terms_and_response(self):
        case = run_cases.FIXTURES / "04_campaign_promo"
        self.assertEqual(campaign_checks(case / "transcript.txt"), {"store_pop": True, "separate_reply": True})
        with tempfile.TemporaryDirectory() as work:
            text = Path(work) / "test.txt"
            text.write_text("[00:01] A: 店頭のトップ。今日は保留です。承知しました。")
            self.assertEqual(campaign_checks(text), {"store_pop": False, "separate_reply": False})
            text.write_text("[00:01] A: 店頭のポップ。今日は保留です。\n[00:02] B: 承知しました。")
            self.assertEqual(campaign_checks(text), {"store_pop": True, "separate_reply": True})
            text.write_text("[00:01] A: 今日は保留です。")
            self.assertFalse(campaign_checks(text)["separate_reply"])

    @NEEDS_AUDIO
    def test_inputs(self):
        name = run_cases.CASES[0]
        self.assertEqual(run_cases.inputs(name, None, 0)[0], "--audio")
        self.assertEqual(run_cases.inputs(name, "", 0.25)[-1], "0.25")
        with self.assertRaises(ValueError):
            run_cases.inputs(name, "../", 0)


    def test_busy(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(Path, "home", return_value=Path(tmp)):
            run_cases.require_idle()
            data = Path(tmp) / "Library/Application Support/MinutesApp"
            data.mkdir(parents=True)
            (data / "jobs.json").write_text('{"jobs":[{}]}')
            with self.assertRaises(SystemExit):
                run_cases.require_idle()


class VoiceAndSummaryTests(unittest.TestCase):
    def speaker(self, name, vector, **extra):
        return dict(name=name, embeddings=[vector], centroidSampleCount=1, **extra)


    def test_long_summary_separates_the_first_run(self):
        import long_summary
        def row(repeat, elapsed):
            return dict(seconds=165, variant="echo", arm="t2", repeat=repeat, first=repeat == 0, cpu_seconds=1,
                        sha256="a" * 64, stages=dict(analysisElapsed=elapsed, diarizing=1, voiceEmbeddings=1),
                        echo={}, warnings=[], grade=dict(blocks=1, block_errors=[0]),
                        watch=dict(sum_peak=3e6, parent_peak=2e6, child_peak=1e6, mb_seconds=1, wired=[1, 2, 1],
                                   compressed=[1, 1, 1], free_min=1, swap_used_mib=[5, 5, 5], thermal=0, phases={},
                                   children=[dict(name="speech", seconds=2, mb_seconds=4)],
                                   host=dict(swapouts_bytes=0, swapins_bytes=0, pageins_bytes=0)))
        [found] = long_summary.summarize([row(0, 30), row(1, 10), row(2, 12), row(3, 11)])
        self.assertEqual((found["first"]["analysisElapsed"], found["median"]["analysisElapsed"]), (30, 11))
        self.assertEqual((found["runs"], found["transcripts"], found["median"]["child_mb_seconds"]), (4, ["a" * 16], 4))
        self.assertNotIn("block_errors", found["grade"])
        self.assertIsNone(long_summary.summarize([row(0, 30)])[0]["median"])


if __name__ == "__main__":
    unittest.main()
