"""試験用の監視つき実行。親と子を同じ周期で測り、異常を見つけたら今回の試験だけを止める。

- 約20msごとに、親と子孫の footprint（proc_pid_rusage）を足す。別々の時刻のピークは足さない。
- 約0.4秒ごとに、録音・未完了の処理、メモリ圧迫、固定・圧縮メモリ、スワップを確かめる（overlap/run.py の status）。
- 記録するのは時刻とバイト数だけ。引数・本文・ファイル名は残さない。
"""
import ctypes
import json
import os
import re
import signal
import subprocess
import threading
import time
from pathlib import Path

import host_memory
from run_cases import require_idle

MIB = 1024**2

SWAPOUT_LIMIT = 64 * MIB
SWAP_USED_LIMIT = 128  # MiB
SAMPLE_SECONDS = .02
HOST_SECONDS = .4

_lib = ctypes.CDLL(None, use_errno=True)


class _Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


def status():
    require_idle()
    state = subprocess.check_output(
        ["/usr/sbin/sysctl", "vm.swapusage", "kern.memorystatus_vm_pressure_level"], text=True)
    pressure = int(state.splitlines()[-1].split()[-1])
    used = float(re.search(r"used\s*=\s*([0-9.]+)M", state)[1])
    report = subprocess.check_output(["/usr/bin/vm_stat"], text=True, timeout=2)
    snap = host_memory.parse_vm_stat(report)
    if snap:
        page = int(re.search(r"page size of (\d+) bytes", report)[1])
        for key in ("Pages wired down", "Pages free"):
            snap[key] = page * int(re.search(key + r":\s*(\d+)", report)[1])
    if pressure != 1 or snap is None:
        raise SystemExit("メモリ圧迫または計測不能のため中止")
    return used, snap


def _ticks_to_seconds():
    base = _Timebase()
    _lib.mach_timebase_info(ctypes.byref(base))
    return base.numer / base.denom / 1e9


TICK = _ticks_to_seconds()


def usage(pid):
    """RUSAGE_INFO_V4 から必要な値だけを読む。終わったプロセスは None。"""
    buffer = (ctypes.c_uint64 * 64)()
    if _lib.proc_pid_rusage(pid, 4, buffer) != 0:
        return None
    # 先頭16バイトはUUID。CPU時間の単位は mach の刻み。
    return dict(cpu=(buffer[2] + buffer[3]) * TICK, footprint=buffer[9], started=buffer[10],
                peak=max(buffer[30], buffer[9]))


def children(pid):
    found = (ctypes.c_int * 256)()
    count = _lib.proc_listchildpids(pid, found, ctypes.sizeof(found))
    return list(found[:max(0, min(count, 256))])


def process_name(pid):
    buffer = ctypes.create_string_buffer(256)
    return buffer.value.decode(errors="replace") if _lib.proc_name(pid, buffer, 256) > 0 else ""


def thermal_level():
    """0 が正常。読めなければ None。"""
    token, value = ctypes.c_int(), ctypes.c_uint64()
    if _lib.notify_register_check(b"com.apple.system.thermalpressurelevel", ctypes.byref(token)):
        return None
    try:
        return None if _lib.notify_get_state(token, ctypes.byref(value)) else int(value.value)
    finally:
        _lib.notify_cancel(token)


class Sampler(threading.Thread):
    """親と子孫の現在値を同じ周期で読む。子は pid と起動時刻の組で区別する。"""

    def __init__(self, pid, stages=None):
        super().__init__(daemon=True)
        self.pid, self.stages = pid, stages
        self.began = time.monotonic()
        self.done = threading.Event()
        self.samples = []  # (経過秒, 親, 子の合計)
        self.members = {}  # (pid, 起動時刻) → 記録
        self.events = []   # (経過秒, 出来事)
        self.error = None
        self.parent_cpu = 0.0
        self._read = 0

    def now(self):
        return time.monotonic() - self.began

    def run(self):
        try:
            while not self.done.is_set():
                self.sample()
                self.done.wait(SAMPLE_SECONDS)
        except Exception as error:  # 監視が落ちたまま試験を続けない
            self.error = error

    def descendants(self):
        found, queue = [], [self.pid]
        while queue:
            kids = children(queue.pop())
            found += kids
            queue += kids
        return found

    def sample(self):
        at = self.now()
        own = usage(self.pid)
        total = 0
        alive = set()
        for pid in self.descendants():
            value = usage(pid)
            if value is None:
                continue
            key = (pid, value["started"])
            alive.add(key)
            member = self.members.get(key)
            if member is None:
                name = process_name(pid)
                member = self.members[key] = dict(name=name, start=at, peak=0, byte_seconds=0.0, last=at)
                self.events.append((at, name + ":start"))
            member["byte_seconds"] += value["footprint"] * (at - member["last"])
            member.update(last=at, cpu=value["cpu"], peak=max(member["peak"], value["footprint"]))
            total += value["footprint"]
        for key, member in self.members.items():
            if key not in alive and "end" not in member:
                member["end"] = at
                self.events.append((at, member["name"] + ":end"))
        if own is not None:
            self.samples.append((at, own["footprint"], total))
            self.parent_cpu = own["cpu"]
        self.read_stages(at)

    def read_stages(self, at):
        """製品が書く工程の記録を、書かれた時刻つきで拾う。工程名だけを使う。"""
        if self.stages is None or not self.stages.exists() or self.stages.stat().st_size == self._read:
            return
        with self.stages.open("rb") as log:
            log.seek(self._read)
            for line in log:
                if not line.endswith(b"\n"):
                    break
                self._read += len(line)
                self.events.append((at, json.loads(line)["stage"] + ":recorded"))


def phases(samples, host, events, total):
    """出来事で区切り、区間ごとの最大を出す。どの工程で増えたかを見るため。"""
    edges = [(0.0, "begin")] + sorted(events) + [(total, "exit")]
    rows = []
    for (start, name), (end, following) in zip(edges, edges[1:]):
        inside = [s for s in samples if start <= s[0] < end]
        around = [h for h in host if start <= h["at"] < end]
        if end - start < .05:
            continue
        rows.append(dict(
            start=round(start, 2), end=round(end, 2), after=name, until=following,
            sum_peak=max((p + c for _, p, c in inside), default=None),
            parent_peak=max((p for _, p, _ in inside), default=None),
            parent_last=inside[-1][1] if inside else None,
            wired_peak=max((h["wired"] for h in around), default=None),
            compressed_peak=max((h["compressed"] for h in around), default=None),
            free_min=min((h["free"] for h in around), default=None)))
    return rows


def _alive(key):
    value = usage(key[0])
    return value is not None and value["started"] == key[1]


def stop(process, members):
    """今回の試験の親と、監視中に見つけた子だけを止める。Foundation の子は別のプロセス群に入ることがある。"""
    if process.poll() is None:
        try:
            os.killpg(process.pid, signal.SIGTERM)
            process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
        except ProcessLookupError:
            process.wait()
    for signal_number, grace in ((signal.SIGTERM, 4), (signal.SIGKILL, 4)):
        left = [key for key in members if _alive(key)]
        for pid, _ in left:
            try:
                os.kill(pid, signal_number)
            except ProcessLookupError:
                pass
        limit = time.monotonic() + grace
        while left and time.monotonic() < limit:
            time.sleep(.05)
            left = [key for key in left if _alive(key)]
        if not left:
            return
    raise SystemExit("試験の子プロセスを停止できません")


def host_row(at, used, snap):
    return dict(at=round(at, 2), swap_used_mib=used, swapouts=snap["Swapouts"], wired=snap["Pages wired down"],
                compressed=snap["Pages occupied by compressor"], free=snap["Pages free"])


def run(command, deadline, stages=None, trace=None):
    """(CompletedProcess, 記録) を返す。中止したときは子を片付けてから SystemExit。

    stages: 製品が書く processing_times.jsonl の場所。trace: 1秒ごとに間引いた推移の保存先（新規）。
    """
    used, before = status()
    thermal = [thermal_level()]
    process = subprocess.Popen([str(c) for c in command], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True)
    sampler = Sampler(process.pid, stages)
    host = [host_row(0, used, before)]
    output = {}

    def drain(key, stream):
        output[key] = stream.read()

    readers = [threading.Thread(target=drain, args=pair, daemon=True)
               for pair in (("stdout", process.stdout), ("stderr", process.stderr))]
    reason = None
    try:
        for reader in readers:
            reader.start()
        sampler.start()
        while True:
            try:
                process.wait(timeout=HOST_SECONDS)
            except subprocess.TimeoutExpired:
                pass
            level, snap = status()
            host.append(host_row(sampler.now(), level, snap))
            if snap["Swapouts"] - before["Swapouts"] >= SWAPOUT_LIMIT:
                reason = "スワップアウトが上限まで増えました"
            elif level - used >= SWAP_USED_LIMIT:
                reason = "スワップの使用量が上限まで増えました"
            elif sampler.error is not None:
                reason = "プロセスの監視に失敗しました"
            if reason or process.returncode is not None:
                break
            if sampler.now() > deadline:
                reason = "試験の期限を過ぎました"
                break
    except SystemExit as error:
        # 録音・処理の開始、メモリ圧迫、計測不能。
        reason = str(error)
        raise
    finally:
        elapsed = sampler.now()
        sampler.done.set()
        if sampler.ident is not None:
            sampler.join(timeout=2)
        stop(process, list(sampler.members))
        for reader in readers:
            if reader.ident is not None:
                reader.join(timeout=5)
        if trace is not None:
            _save_trace(trace, sampler, host, reason)
    if reason:
        raise SystemExit(reason + "（今回の試験だけを止めました）")
    if len(sampler.samples) < 2:
        raise SystemExit("プロセスの計測値がありません")
    record = summarize(sampler, host, elapsed)
    record["host"] = host_memory.difference(before, snap)
    record["thermal"] = [thermal[0], thermal_level()]
    if record["host"] is None:
        raise SystemExit("Mac 全体の計測値に欠落があります")
    done = subprocess.CompletedProcess(command, process.returncode, output.get("stdout", b""), output.get("stderr", b""))
    return done, record


def summarize(sampler, host, elapsed):
    samples = sampler.samples
    area = sum((p + c) * (b[0] - a[0]) for a, b in zip(samples, samples[1:]) for p, c in [a[1:]])
    kids = [dict(name=m["name"], start=round(m["start"], 2), seconds=round(m.get("end", elapsed) - m["start"], 2),
                 peak=m["peak"], mb_seconds=round(m["byte_seconds"] / 1e6, 1), cpu_seconds=round(m.get("cpu", 0), 2))
            for m in sampler.members.values()]
    return dict(
        wall=round(elapsed, 3), samples=len(samples), parent_cpu=round(sampler.parent_cpu, 2),
        sum_peak=max(p + c for _, p, c in samples), parent_peak=max(p for _, p, _ in samples),
        child_peak=max(c for _, _, c in samples), mb_seconds=round(area / 1e6, 1), children=kids,
        wired=[host[0]["wired"], max(h["wired"] for h in host), host[-1]["wired"]],
        compressed=[host[0]["compressed"], max(h["compressed"] for h in host), host[-1]["compressed"]],
        free_min=min(h["free"] for h in host),
        swap_used_mib=[host[0]["swap_used_mib"], max(h["swap_used_mib"] for h in host), host[-1]["swap_used_mib"]],
        events=[(round(at, 2), name) for at, name in sorted(sampler.events)],
        phases=phases(samples, host, sampler.events, elapsed))


def _save_trace(path, sampler, host, reason):
    seconds = {}
    for at, parent, child in sampler.samples:
        row = seconds.setdefault(int(at), [0, 0, 0])
        row[0], row[1], row[2] = max(row[0], parent), max(row[1], child), max(row[2], parent + child)
    with Path(path).open("x") as out:
        json.dump(dict(stopped=reason, columns=["second", "parent_max", "child_max", "sum_max"],
                       processes=[[k, *v] for k, v in sorted(seconds.items())], host=host,
                       events=sorted(sampler.events)), out)
