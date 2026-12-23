#!/usr/bin/python3
"""署名後のアプリから、開発機にしか存在しない依存が残っていないか検査する。"""
from pathlib import Path
import re
import subprocess
import sys

from prepare_local import LOCK


def verify(contents):
    frameworks = contents / "Frameworks"
    libraries = {frameworks / name for name in LOCK["llama_sha256"] if name.endswith(".dylib")}
    helpers = {contents / "Helpers" / name for name in ("minutes-asr", "llama-server", "speech")}
    if set(frameworks.iterdir()) != libraries or set((contents / "Helpers").iterdir()) != helpers:
        raise ValueError("ヘルパーまたはライブラリが固定版の構成と異なります")
    files = libraries | helpers | {contents / "MacOS/MinutesApp"}
    for file in sorted(files):
        if file.is_symlink() or not file.is_file():
            raise ValueError(f"バンドルに実体がありません　{file}")
        subprocess.run(["lipo", "-verify_arch", "arm64", file], check=True)
        commands = subprocess.check_output(["otool", "-arch", "arm64", "-l", file], text=True)
        # dylib 自身の識別子（LC_ID_DYLIB）はロード対象に含めない。
        dependencies = re.findall(
            r"cmd LC_(?:LOAD|LOAD_WEAK|REEXPORT|LOAD_UPWARD|LAZY_LOAD)_DYLIB\s+cmdsize \d+\s+name (.+?) \(offset",
            commands,
        )
        for dep in dependencies:
            if dep.startswith(("/usr/lib/", "/System/Library/")):
                continue
            if dep == "@executable_path/../Frameworks/" + Path(dep).name and frameworks / Path(dep).name in libraries:
                continue
            raise ValueError(f"同梱で解決できない参照　{file.name} → {dep}")
    print(f"arm64 とライブラリの参照を検証しました（{len(files)} ファイル）")


if __name__ == "__main__":
    try:
        verify(Path(sys.argv[1]) / "Contents")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
