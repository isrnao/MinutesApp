"""評価の前後だけ Mac 全体の累積値を読む。プロセス名やファイル名は収集しない。"""
import re
import subprocess


def parse_vm_stat(text):
    size = re.search(r"page size of (\d+) bytes", text)
    if not size or int(size[1]) <= 0:
        return None
    fields = dict(re.findall(r"^([^:\n]+):\s*(\d+)\.?\s*$", text, re.M))
    names = ("Pageins", "Swapins", "Swapouts", "Pages occupied by compressor")
    if any(name not in fields for name in names):
        return None
    return {name: int(fields[name]) * int(size[1]) for name in names}


def snapshot():
    try:
        result = subprocess.run(["/usr/bin/vm_stat"], capture_output=True, text=True, timeout=2, check=True)
        return parse_vm_stat(result.stdout)
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return None


def difference(before, after):
    """増分の単位はバイト。欠測やカウンターの巻き戻りはゼロと区別する。"""
    if before is None or after is None:
        return None
    totals = {key.lower() + "_bytes": after[key] - before[key] for key in ("Pageins", "Swapins", "Swapouts")}
    if any(value < 0 for value in totals.values()):
        return None
    return dict(totals, compressed_before_bytes=before["Pages occupied by compressor"],
                compressed_after_bytes=after["Pages occupied by compressor"])
