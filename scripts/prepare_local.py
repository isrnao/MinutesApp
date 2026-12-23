#!/usr/bin/python3
"""手元の依存だけで組み立てるパッケージを .mac-local に準備する。"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

from asset_check import check_files

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / ".mac-local"
PACKAGE = WORK / "package"
FLUID = ROOT / ".deps/fluidaudio-v0.18.0"
ASSETS = ROOT / ".deps/offline"


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for part in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(part)
    return digest.hexdigest()


LOCK = json.loads((ROOT / "scripts/local_assets.json").read_text())
VQE = "LocalVQE.xcframework"


def validate_assets():
    prefix = "offline/" + VQE + "/"
    files = {key[len(prefix):]: value for key, value in LOCK["sha256"].items() if key.startswith(prefix)}
    check_files(ASSETS / VQE, files)
    if checksum(ROOT / "Support/FluidAudio.swift") != LOCK["fluid_manifest_sha256"]:
        raise ValueError("FluidAudio のビルド定義が固定版と異なります")
    if source_hash(FLUID / "Sources") != LOCK["source_sha256"]:
        raise ValueError("FluidAudio v0.18.0 のソースが不足または不一致です。scripts/fetch_assets.py で用意してください")


def llama_dir(source=None):
    directory = ASSETS / "llama"
    if source is not None:
        directory = Path(source)
    elif not directory.exists() and not directory.is_symlink():
        directory = WORK / "transfer/llama"
    if not directory.is_dir():
        raise ValueError("llama-server " + LOCK["llama_build"] + " が必要です。scripts/fetch_assets.py で用意してください")
    check_files(directory, LOCK["llama_sha256"])
    if not os.access(directory / "llama-server", os.X_OK):
        raise ValueError("llama-server の実行権限がありません")
    return directory.resolve()


def source_hash(directory):
    if directory.is_symlink():
        raise ValueError(f"依存ソースのリンクは使えません　{directory}")
    digest = hashlib.sha256()
    for path in sorted(directory.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"依存ソースのリンクは使えません　{path}")
        if path.is_file() and not path.name.startswith("."):
            digest.update(path.relative_to(directory).as_posix().encode("utf-8") + b"\0")
            digest.update(bytes.fromhex(checksum(path)))
    return digest.hexdigest()


def link(target, source):
    if not source.is_dir():
        raise SystemExit(f"必要なディレクトリがありません　{source}")
    relative = os.path.relpath(source, target.parent)
    if target.is_symlink() and os.readlink(target) == relative:
        return
    if target.exists() or target.is_symlink():
        raise SystemExit(f"既存のリンクを確認してください　{target}")
    target.symlink_to(relative, target_is_directory=True)


def write_manifest(package, source):
    output = package / "Package.swift"
    if output.is_symlink() or list(package.glob("Package@swift-*.swift")):
        raise ValueError(f"別のビルド定義が存在します　{package}")
    if not output.exists() or output.read_bytes() != source.read_bytes():
        output.write_bytes(source.read_bytes())


def main():
    validate_assets()
    wrapper = ROOT / ".deps/swiftpm/fluidaudio"
    wrapper.mkdir(parents=True, exist_ok=True)
    link(wrapper / "Sources", FLUID / "Sources")
    write_manifest(wrapper, ROOT / "Support/FluidAudio.swift")
    (PACKAGE / ".deps").mkdir(parents=True, exist_ok=True)
    for name in ("Sources", "Tests"):
        link(PACKAGE / name, ROOT / name)
    link(PACKAGE / ".deps/swiftpm", wrapper.parent)
    link(PACKAGE / ".deps/offline", ASSETS)
    write_manifest(PACKAGE, ROOT / "Package.swift")
    (WORK / "cache").mkdir(exist_ok=True)
    (WORK / "enabled").touch()


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["--llama"]:
            print(llama_dir(os.getenv("MINUTES_LLAMA_DIR") or None))
        else:
            main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
