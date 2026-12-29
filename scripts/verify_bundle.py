#!/usr/bin/python3
"""署名後のアプリから、開発機にしか存在しない依存が残っていないか検査する。"""
from pathlib import Path
import plistlib
import re
import subprocess
import sys

from prepare_local import LOCK


def unreadable_types(section):
    """型の表記（__swift5_typeref）から、macOS 14 が読めない nonisolated(nonsending) の関数型を返す。

    Swift 6.2 は配備先が macOS 14 でもこの表記を書き込み、画面を出すときなどに落ちる。6.4 は書き込まない。
    """
    # 0x01〜0x17 は、後ろに 4 バイトの相対参照が続く。参照の中の 0 を終わりと取り違えないよう先に置き換える。
    text = re.sub(rb"[\x01-\x17].{4}", b"#", section, flags=re.DOTALL)
    return sorted({name.decode("ascii", "replace") for name in text.split(b"\0")
                   if re.search(rb"Ya.*YC(?:c|X[A-Z])", name)})


def check_macos(file, commands, minimum):
    """最低の macOS で起動でき、型の表記も読めるかを確かめる。"""
    version = lambda text: tuple(map(int, (text + ".0").split(".")[:2]))
    required = re.findall(r"^\s*minos (\S+)", commands, re.MULTILINE)
    if not required or any(version(item) > version(minimum) for item in required):
        raise ValueError(f"macOS {minimum} で起動できません　{file.name}（{'・'.join(required) or '不明'}）")
    for size, offset in re.findall(
            r"sectname __swift5_typeref\s+segname \S+\s+addr \S+\s+size (\S+)\s+offset (\d+)", commands):
        start = int(offset)
        found = unreadable_types(file.read_bytes()[start:start + int(size, 16)])
        if found:
            raise ValueError(
                f"macOS 14 で落ちる型の表記があります　{file.name}（{'、'.join(found)}）。"
                "保持する async のクロージャに @MainActor か @concurrent を付けてください")


HELPERS = ("minutes-asr", "llama-server", "speech")


def verify(contents, names=HELPERS):
    frameworks = contents / "Frameworks"
    libraries = {frameworks / name for name in LOCK["llama_sha256"] if name.endswith(".dylib")}
    helpers = {contents / "Helpers" / name for name in names}
    if set(frameworks.iterdir()) != libraries or set((contents / "Helpers").iterdir()) != helpers:
        raise ValueError("ヘルパーまたはライブラリが固定版の構成と異なります")
    minimum = plistlib.loads((contents / "Info.plist").read_bytes())["LSMinimumSystemVersion"]
    files = libraries | helpers | {contents / "MacOS/MinutesApp"}
    for file in sorted(files):
        if file.is_symlink() or not file.is_file():
            raise ValueError(f"バンドルに実体がありません　{file}")
        subprocess.run(["lipo", file, "-verify_arch", "arm64"], check=True)
        commands = subprocess.check_output(["otool", "-arch", "arm64", "-l", file], text=True)
        check_macos(file, commands, minimum)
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
    print(f"arm64、最低の macOS、ライブラリの参照を検証しました（{len(files)} ファイル）")


if __name__ == "__main__":
    try:
        verify(Path(sys.argv[1]) / "Contents")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
