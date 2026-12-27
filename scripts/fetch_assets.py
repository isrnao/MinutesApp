#!/usr/bin/python3
"""組み立てに要る依存とモデルを取得し、固定したハッシュと照合して .deps/ に置く。

  scripts/fetch_assets.py               # すべて（約6GB）
  scripts/fetch_assets.py --skip-models # 組み立てに要るものだけ（約0.7GB）
  scripts/fetch_assets.py --list        # 取得元と大きさを表示するだけ

- 途中で止めても、もう一度流せば続きから取得する。照合できたものは取り直さない。
- 音声認識のワーカー speech は、固定したソースからこの Mac で組み立てる（CMake が要る）。
- アプリはこの処理を行わない。通信するのは、このスクリプトを流したときだけ。
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

from asset_check import check_files
from prepare_local import ASSETS, FLUID, LOCK, ROOT, VQE, WORK, checksum, llama_dir, source_hash
from verify_haas import BUILT, FILES as HAAS, PINNED

DOWNLOADS = WORK / "downloads"
MODELS = ROOT / ".deps/models-v3"
HAAS_DIR = ASSETS / "haas15"
HAAS_MODEL = "Haas-629M-ja-v1.5-Q8_0.gguf"
ECHO = "localvqe-v1.4-aec-200K-f32.gguf"
CALIBRATION = "voice/calibration.bin"
GITHUB = "https://github.com/"
HUB = "https://huggingface.co/"
NEMOTRON = HUB + "FluidInference/nemotron-3-diarization-coreml/resolve/25a90f97f254428d4b30374b76af9c74fdee8327/"

CAMP = HUB + "FluidInference/campplus-coreml/resolve/f316edbc70d9023a94aaf8965538aba4330dc28e/"
WE = HUB + "FluidInference/speaker-diarization-coreml/resolve/7eab74f3463c736418d0eb10296261ae581146c9/"

# 名前: (取得元, SHA-256, バイト数)。None は、展開した中身で照合する。
ARCHIVES = {
    "fluidaudio.tar.gz": (GITHUB + f"FluidInference/FluidAudio/archive/{LOCK['fluidAudioCommit']}.tar.gz", None, None),
    "LocalVQE.xcframework.zip": (
        GITHUB + "pasrom/localvqe-xcframework/releases/download/1.0.3/LocalVQE.xcframework.zip",
        "15a7503e7d764012ee955ba04cef78a0b24f8d51856fc85b96d9be49d38624ba", 855_002),
    "llama.tar.gz": (
        GITHUB + "ggml-org/llama.cpp/releases/download/b13030/llama-b13030-bin-macos-arm64.tar.gz",
        "0cb651f80c1dbc149292790f7f530b28083bbee1b1c0b5a55077f6a8a650bd98", 17_195_387),
    "speech-src.tar.gz": (
        GITHUB + "nyosegawa/speech.cpp/archive/780b1c32a06b094d4085ed9bee25951651f50a84.tar.gz",
        "114789b9c99ba96f11e9c408a147c628188f995c0ba3b79e53a54f22550e9b86", None),
    "ggml-src.tar.gz": (
        GITHUB + "nyosegawa/ggml/archive/2e0321200c448d94b3528ff69e432125967a8430.tar.gz",
        "a3f6c98374cc0a2ccb006998fb07e1ad905d955f860c7355d897c43fc0e1ee14", None),
}
HAAS_SOURCE = (HUB + "sakasegawa/Haas-ja-v1.5-GGUF/resolve/49b03ef0ac04da29405bbab3d19248ffc8a51acf/" + HAAS_MODEL,
               PINNED[HAAS_MODEL], 683_840_800)


def model_sources():
    """専用モデル（声の補正係数はリポジトリの Models/ にある）。ハッシュはアプリの検査一覧と同じもの。"""
    from package_release import manifest
    hashes = manifest()
    urls = {
        "gemma-4-E4B-it-Q4_K_M.gguf": (HUB + "unsloth/gemma-4-E4B-it-GGUF/resolve/"
                                       "bfc15c382204943c3a8fff0c750b94ae2364d7a3/gemma-4-E4B-it-Q4_K_M.gguf", 4_977_171_584),
        ECHO: (GITHUB + "pasrom/localvqe-xcframework/releases/download/model-v1.4-aec-200K/" + ECHO, 2_924_224),
    }
    for name in hashes:
        if name.startswith("nemotron/"):
            urls[name] = (NEMOTRON + name.split("/", 1)[1], None)
        elif name.startswith("voice/") and name != CALIBRATION:
            path = name.removeprefix("voice/")
            urls[name] = ((WE if path.startswith("wespeaker_v2.mlmodelc/") else CAMP) + path, None)
    return {name: (url, hashes[name], size) for name, (url, size) in urls.items()}


def download(target, url, expected, size):
    """続きから取得し、照合できたものだけを正式な名前にする。"""
    if target.is_file() and (expected is None or checksum(target) == expected):
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    part = target.with_name(target.name + ".part")
    print(f"取得　{target.name}" + (f"（{size / 1e6:,.0f} MB）" if size else ""), flush=True)
    if size is None or not part.is_file() or part.stat().st_size != size:
        subprocess.run(["/usr/bin/curl", "--fail", "--location", "--proto", "=https", "--retry", "3",
                        "--continue-at", "-" if size else "0", "--progress-bar", "--output", part, url], check=True)
    if expected is not None and checksum(part) != expected:
        part.unlink()
        raise ValueError(f"取得したファイルが固定したハッシュと一致しません　{url}")
    part.replace(target)
    return target


def archive(name):
    return download(DOWNLOADS / name, *ARCHIVES[name])


def valid(check):
    try:
        check()
        return True
    except (OSError, ValueError):
        return False


def publish(folder, target):
    """確かめたフォルダを置く。中身の違うものが既にあれば、消さずに止める。"""
    if target.exists() or target.is_symlink():
        raise ValueError(f"固定版と異なるファイルが既にあります。確かめてから、別の場所へ移してください　{target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(folder), str(target))


def check_source():
    if not (FLUID / "LICENSE").is_file() or source_hash(FLUID / "Sources") != LOCK["source_sha256"]:
        raise ValueError("FluidAudio のソースが不足または不一致です")


def place_fluid(source, work):
    subprocess.run(["/usr/bin/tar", "-xzf", source, "--strip-components=1", "-C", work], check=True)
    if source_hash(work / "Sources") != LOCK["source_sha256"]:
        raise ValueError("FluidAudio のソースが固定版と一致しません")
    kept = work / "kept"
    kept.mkdir()
    for name in ("Sources", "LICENSE", "ThirdPartyLicenses"):
        (work / name).rename(kept / name)
    publish(kept, FLUID)


def vqe_files():
    prefix = "offline/" + VQE + "/"
    return {k[len(prefix):]: v for k, v in LOCK["sha256"].items() if k.startswith(prefix)}


def place_vqe(source, work):
    files = vqe_files()
    kept = work / VQE
    with zipfile.ZipFile(source) as bundle:
        for name in files:
            target = kept / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(bundle.read(f"{VQE}/{name}"))
    check_files(kept, files)
    publish(kept, ASSETS / VQE)


def place_llama(source, work):
    """使うファイルだけを、リンクをたどった実体で取り出す。"""
    kept = work / "llama"
    kept.mkdir()
    with tarfile.open(source) as bundle:
        members = {Path(m.name).name: m for m in bundle.getmembers() if not m.isdir()}
        for name in LOCK["llama_sha256"]:
            if name not in members:
                raise ValueError(f"llama.cpp の配布物に必要なファイルがありません　{name}")
            with bundle.extractfile(members[name]) as stream:
                (kept / name).write_bytes(stream.read())
    (kept / "llama-server").chmod(0o755)
    llama_dir(kept)
    publish(kept, ASSETS / "llama")


def find_cmake():
    cmake = os.getenv("CMAKE") or shutil.which("cmake") or shutil.which("cmake", path="/opt/homebrew/bin:/usr/local/bin")
    if not cmake:
        raise ValueError("CMake が必要です。cmake.org か Homebrew（brew install cmake）で入れるか、CMAKE で場所を指定してください")
    return cmake


def build_speech(work):
    """固定したソースから作る。フォルダ名を実行ファイルに残さず、macOS 14 でも起動できる形にする。"""
    cmake = find_cmake()
    source, build = work / "src", work / "build"
    for name, folder in (("speech-src.tar.gz", source), ("ggml-src.tar.gz", source / "ggml")):
        folder.mkdir(exist_ok=True)
        subprocess.run(["/usr/bin/tar", "-xzf", archive(name), "--strip-components=1", "-C", folder], check=True)
    print("組み立て　speech（1〜数分）", flush=True)
    flag = f"-ffile-prefix-map={work}=/speech.cpp"
    log = WORK / "speech-build.log"
    with log.open("wb") as out:
        for args in (["-S", source, "-B", build, "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_DEPLOYMENT_TARGET=14.0",
                      "-DGGML_METAL=ON", "-DGGML_METAL_EMBED_LIBRARY=ON",
                      f"-DCMAKE_C_FLAGS={flag}", f"-DCMAKE_CXX_FLAGS={flag}"],
                     ["--build", build, "--target", "speech-cli", "-j", os.getenv("MINUTES_BUILD_JOBS", "4")]):
            if subprocess.run([cmake, *args], stdout=out, stderr=subprocess.STDOUT).returncode:
                raise ValueError(f"speech を組み立てられませんでした。記録　{log}")
    return build / "speech", source


def place_speech(work):
    for name in ("speech-LICENSE.txt", "ggml-LICENSE.txt", "speech"):
        if (HAAS_DIR / name).exists():
            raise ValueError(f"固定版と異なるファイルが既にあります。確かめてから、別の場所へ移してください　{HAAS_DIR / name}")
    binary, source = build_speech(work)
    HAAS_DIR.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source / "LICENSE", HAAS_DIR / "speech-LICENSE.txt")
    shutil.copyfile(source / "ggml/LICENSE", HAAS_DIR / "ggml-LICENSE.txt")
    shutil.copyfile(binary, HAAS_DIR / "speech")
    (HAAS_DIR / "speech").chmod(0o755)
    BUILT.write_text(checksum(HAAS_DIR / "speech") + "\n")


def speech_ready():
    expected = BUILT.read_text().strip() if BUILT.is_file() else HAAS["speech"]
    names = {**{k: v for k, v in PINNED.items() if k.endswith("-LICENSE.txt")}, "speech": expected}
    check_files(HAAS_DIR, names, exact=False)


def place_models():
    for name, item in model_sources().items():
        download(MODELS / name, *item)
    shutil.copyfile(ROOT / "Models" / CALIBRATION, MODELS / CALIBRATION)
    from package_release import manifest
    check_files(MODELS, manifest(), exact=False)


def listing(skip_models):
    items = {**ARCHIVES, HAAS_MODEL: HAAS_SOURCE, **({} if skip_models else model_sources())}
    for name, (url, _, size) in items.items():
        print(f"{name}\t{f'{size / 1e6:,.0f} MB' if size else '-'}\t{url}")


def main():
    parser = argparse.ArgumentParser(description="依存とモデルを取得して照合する")
    parser.add_argument("--skip-models", action="store_true", help="議事録・話者分離などの専用モデルを取得しない")
    parser.add_argument("--list", action="store_true", help="取得元を表示して終わる")
    args = parser.parse_args()
    if args.list:
        return listing(args.skip_models)
    need = 6 if args.skip_models else 12
    if shutil.disk_usage(ROOT).free < need * 1e9:
        raise ValueError(f"約 {need} GB の空き容量が必要です")
    WORK.mkdir(exist_ok=True)
    ready = valid(speech_ready)
    if not ready:
        find_cmake()  # 大きな取得の前に、足りない道具を知らせる。
    steps = [
        (valid(check_source), "fluidaudio.tar.gz", place_fluid),
        (valid(lambda: check_files(ASSETS / VQE, vqe_files())), "LocalVQE.xcframework.zip", place_vqe),
        (valid(llama_dir), "llama.tar.gz", place_llama),
    ]
    for done, name, place in steps:
        if not done:
            with tempfile.TemporaryDirectory(dir=WORK) as tmp:
                place(archive(name), Path(tmp))
    if not ready:
        with tempfile.TemporaryDirectory(dir=WORK) as tmp:
            place_speech(Path(tmp).resolve())
    download(HAAS_DIR / HAAS_MODEL, *HAAS_SOURCE)
    if not args.skip_models:
        place_models()
        echo = ASSETS / ECHO
        if not echo.exists():
            shutil.copyfile(MODELS / ECHO, echo)
    print("依存をそろえました。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
