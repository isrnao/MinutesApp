#!/usr/bin/python3
"""検証済みの候補を別の場所に複製し、ZIP またはモデル込みのディスクイメージにする。通常はローカルの予行演習のみ。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import unicodedata

from asset_check import check_files
from verify_haas import FILES as HAAS
from prepare_local import ROOT, LOCK, FLUID, checksum
from verify_bundle import verify as verify_frameworks

APP = "MinutesApp.app"
BUNDLE = "local.llm-minutes.app"
MENU_STATES = ("Idle", "Watching", "Recording", "Processing", "Diarizing", "AwaitingNames", "Writing", "PermissionMissing")
ICONS = ("AppIcon.icns", "MenuFrames.json") + tuple(
    f"Menu{state}{kind}.png" for state in MENU_STATES for kind in ("Template", "Template@2x", "Frames"))
NOTICES = {
    "MinutesApp-LICENSE.txt": ROOT / "LICENSE",
    "THIRD_PARTY_NOTICES.md": ROOT / "THIRD_PARTY_NOTICES.md",
    "FluidAudio-LICENSE": FLUID / "LICENSE",
    "LocalVQE-LICENSE.txt": ROOT / "Support/LocalVQE-LICENSE.txt",
    "llama.cpp-LICENSE": ROOT / "Support/llama.cpp-LICENSE",
    "fastcluster-LICENSE.md": FLUID / "ThirdPartyLicenses/fastcluster-LICENSE.md",
    "vbx-LICENSE.md": FLUID / "ThirdPartyLicenses/vbx-LICENSE.md",
    "meeting-transcriber-LICENSE.txt": ROOT / "Support/meeting-transcriber-LICENSE.txt",
}
# 上流から取り寄せて Support/ に置く原文。値は上流の Git の blob ID。そろうまで配布用の作成はできない。
UPSTREAM_NOTICES = {
    "CC-BY-4.0.txt": "176bb6930255c9859428728b4b5bdeb2ee40ae21",  # FluidInference/speaker-diarization-coreml LICENSE
    "cpp-httplib-LICENSE.txt": "3e5ed359a2bb16f52c383745c25f14bb7a81c9e4",  # llama.cpp b13030 vendor/cpp-httplib/LICENSE
    "llama-ui-LICENSES.txt": "82b3a93c196c757f963707333d3447f92faf1341",  # scripts/collect_ui_licenses.py の出力（llama.cpp b13030）
    "nlohmann-json-LICENSE.txt": "b5a10275c1cdff6d2d1b4d84f51922d42499dec5",  # llama.cpp b13030 licenses/LICENSE-jsonhpp
    "BoringSSL-LICENSE.txt": "37a5b7439bf6d245179326da069fa561e20067ef",  # google/boringssl 0.20261105.0 LICENSE
    "OpenMDW-1.1.txt": "ec297ac5456384786644013ec196da33b916be97",  # OpenMDW/OpenMDW 1.1/LICENSE.OpenMDW-1.1
}
MODELS = "Models"
LICENSES = "ライセンス"
GUIDE = "はじめに.html"
REHEARSAL = "MinutesApp-REHEARSAL-DO-NOT-DISTRIBUTE"
PERSONAL = "MinutesApp-personal"


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT)


def run(*args):
    subprocess.run(args, check=True)


def check_identity(fingerprint, identities):
    if not re.fullmatch("[0-9A-Fa-f]{40}", fingerprint):
        raise ValueError("署名証明書の SHA-1 指紋を指定してください")
    if not any(re.search(r'\b' + fingerprint.upper() + r' "Developer ID Application: ', line)
               for line in identities.splitlines()):
        raise ValueError("一致する有効な Developer ID Application 署名鍵がありません")


def notice_files(distribution):
    """同梱するライセンスの原文。配布用は 1 つでも欠けたら止める。"""
    files, missing = dict(NOTICES), []
    for name, blob in UPSTREAM_NOTICES.items():
        path = ROOT / "Support" / name
        if not path.exists():
            missing.append(name)
            continue
        data = path.read_bytes()
        if hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest() != blob:
            raise ValueError(f"ライセンスの原文が固定版と一致しません　{name}")
        files[name] = path
    if missing and distribution:
        raise ValueError("配布に必要なライセンスの原文がありません　" + "、".join(missing))
    if missing:
        print("注意　配布までに用意するライセンスの原文　" + "、".join(missing))
    return files


def haas_notices(app):
    """speech.cpp と ggml の原文。inventory で照合した候補の中から、ライセンスのフォルダにも写す。"""
    return {name: app / "Contents/Resources" / name for name in HAAS if name.endswith("-LICENSE.txt")}


def check_private_paths(app):
    """ビルドした Mac のユーザー名やフォルダ名を、受け取る人に渡さない。"""
    private = str(Path.home()).encode()
    for path in app.rglob("*"):
        if path.is_file() and private in path.read_bytes():
            raise ValueError(f"ビルドした Mac のパスが埋め込まれています　{path.relative_to(app)}")


def hide_build_folder(binary):
    """speech のエラー表示用に残る、ビルド元のフォルダ名を同じ長さで置き換える。署名の前に使う。

    固定ハッシュの原本は変えず、渡すための複製だけを直す。文字列の位置と長さが変わらないので動作は同じ。
    """
    data = binary.read_bytes()
    clean = re.sub(rb"/Users/[^/\0]+/(?:[^\0]*?/)?src/", lambda m: b"/speech.cpp".ljust(len(m[0]), b"/"), data)
    if clean != data:
        binary.write_bytes(clean)


def guide(personal):
    """受け取る人向けの説明。公証の有無で違う所だけ、印の付いた片方を残す。"""
    html = (ROOT / "Support" / GUIDE).read_text(encoding="utf-8")
    keep, drop = ("本人用", "配布用") if personal else ("配布用", "本人用")
    html = re.sub(f"<!--{drop}-->\n.*?<!--/{drop}-->\n", "", html, flags=re.S)
    html = re.sub(f"<!--/?{keep}-->\n", "", html)
    if "<!--" in html:
        raise ValueError("説明の印が正しく閉じていません")
    return html


def inventory(app, notices=()):
    """アプリ以外のデータやリンクを署名・公証に持ち込まない。"""
    expected = {"Contents/" + p for p in (
        "Info.plist", "_CodeSignature/CodeResources", "MacOS/MinutesApp", "Helpers/llama-server",
        "Helpers/minutes-asr", "Helpers/speech", "Resources/ja_v4.md", "Resources/shared_models.json")}
    expected.update("Contents/Resources/" + name for name in ICONS)
    expected.update("Contents/Frameworks/" + k for k in LOCK["llama_sha256"] if k.endswith(".dylib"))
    expected.update("Contents/Resources/" + k for k in HAAS if k != "speech")
    expected.update("Contents/Resources/Licenses/" + k for k in notices)
    folders = {str(p) for name in expected for p in Path(name).parents}
    if app.is_symlink() or not app.is_dir():
        raise ValueError("候補の実体を指定してください")
    seen = set()
    for path in app.rglob("*"):
        name = str(path.relative_to(app))
        if path.is_symlink() or (path.is_dir() and name not in folders):
            raise ValueError("候補内にリンクまたは想定外のフォルダがあります")
        if not path.is_dir():
            if name not in expected or not path.is_file():
                raise ValueError("候補内に想定外のファイルがあります")
            seen.add(name)
    if seen != expected:
        raise ValueError("配布に必要なファイルが不足しています")
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != BUNDLE or info.get("CFBundleExecutable") != "MinutesApp":
        raise ValueError("アプリの識別子が一致しません")
    if any(info.get(key) != "議事ねこ" for key in ("CFBundleName", "CFBundleDisplayName")):
        raise ValueError("アプリの表示名が一致しません")
    if info.get("CFBundleIconFile") != "AppIcon.icns":
        raise ValueError("アプリアイコンの指定が一致しません")
    check_files(contents / "Resources", {name: checksum(ROOT / "Support/Icons" / name) for name in ICONS}, exact=False)
    check_files(contents / "Resources", {k: h for k, h in HAAS.items() if k != "speech"}, exact=False)
    if checksum(contents / "Resources/shared_models.json") != "3dededc9904af62a1b6ce1818b174a7cd7d886f6cad432b85fb9670f70439b9e":
        raise ValueError("専用モデルの検査一覧が一致しません")
    if (contents / "Resources/ja_v4.md").read_bytes() != (ROOT / "Sources/MinutesRuntime/Resources/ja_v4.md").read_bytes():
        raise ValueError("テンプレートがソースと一致しません")


def sign_and_test(app, identity, notices):
    contents = app / "Contents"
    folder = contents / "Resources/Licenses"
    folder.mkdir()
    for name, path in notices.items():
        shutil.copyfile(path, folder / name)
    # 移行用に所有者のみに制限した実行権を、配布用コピーで整える。
    for p in [app, *app.rglob("*")]:
        p.chmod(0o755 if p.is_dir() or p.parent.name in ("Helpers", "MacOS", "Frameworks") else 0o644)
    # デバッグ用の記号表には、ビルドした Mac のフォルダ名が入る。
    for name in ("MacOS/MinutesApp", "Helpers/minutes-asr"):
        run("strip", "-S", contents / name)
    hide_build_folder(contents / "Helpers/speech")
    options = ["codesign", "--force", "--sign", identity or "-", "--timestamp" if identity else "--timestamp=none"]
    for lib in sorted((contents / "Frameworks").glob("*.dylib")):
        run(*options, lib)
    for name, identifier in (("speech", "local.llm-minutes.speech"), ("minutes-asr", "local.llm-minutes.asr"), ("llama-server", "local.llm-minutes.llama")):
        # 簡易署名には Team ID がなく、独自 dylib を読むサーバーの実測には本署名が必要。
        runtime = ["--options", "runtime"] if identity or name != "llama-server" else []
        run(*options, *runtime, "--identifier", identifier, contents / "Helpers" / name)
    run(*options, "--options", "runtime", "--identifier", BUNDLE,
        "--entitlements", ROOT / "Support/MinutesApp.entitlements", app)
    check_app(app, bool(identity), notices)


def check_app(app, distribution, notices):
    inventory(app, notices)
    check_private_paths(app)
    run("codesign", "--verify", "--strict", "--deep", app)
    contents = app / "Contents"
    for target in (app, contents / "Helpers/speech", contents / "Helpers/minutes-asr", contents / "Helpers/llama-server"):
        details = output("codesign", "-dvvv", target)
        if ((distribution or target.name != "llama-server") and "runtime" not in details) or (distribution and (
                "Authority=Developer ID Application:" not in details or "Timestamp=" not in details)):
            raise ValueError("署名、タイムスタンプまたは Hardened Runtime を確認してください")
    for path in (contents / "MacOS/MinutesApp", *list((contents / "Helpers").iterdir())):
        if path.stat().st_mode & 0o555 != 0o555:
            raise ValueError("実行権が不足しています")
    verify_frameworks(contents)
    run(contents / "Helpers/llama-server", "--version")
    run(contents / "Helpers/minutes-asr", "version")


def zip_app(app, target):
    run("ditto", "-c", "-k", "--keepParent", "--sequesterRsrc", app, target)


def manifest():
    return json.loads((ROOT / "Sources/MinutesRuntime/Resources/shared_models.json").read_bytes())


def check_models(folder):
    expected = manifest()
    check_files(folder, expected, extra={"checksums.json"})
    if json.loads((folder / "checksums.json").read_text()) != expected:
        raise ValueError("モデルのハッシュ一覧が固定版と一致しません")


def copy_models(source, target):
    """使うモデルだけを写す。専用領域に旧モデルが残っていても、渡すものには入れない。"""
    expected = manifest()
    if json.loads((source / "checksums.json").read_text()) != expected:
        raise ValueError("モデルのハッシュ一覧が固定版と一致しません")
    check_files(source, expected, exact=False)
    for name in expected:
        (target / name).parent.mkdir(parents=True, exist_ok=True)
        run("ditto", "--clone", "--noextattr", "--noacl", "--norsrc", source / name, target / name)
    (target / "checksums.json").write_text(json.dumps(expected, sort_keys=True))


def stage_image(app, models, notices, html, folder):
    """受け取る人が見る構成を作る。モデルは APFS の複製を使い、空き容量を二重に使わない。"""
    folder.mkdir()
    copy_models(models, folder / MODELS)
    for path in [folder / MODELS, *(folder / MODELS).rglob("*")]:
        path.chmod(0o755 if path.is_dir() else 0o644)
    app.rename(folder / APP)
    (folder / "Applications").symlink_to("/Applications")
    (folder / LICENSES).mkdir()
    for name, path in notices.items():
        shutil.copyfile(path, folder / LICENSES / name)
    (folder / GUIDE).write_text(html, encoding="utf-8")


def make_image(folder, target):
    size = sum(p.stat().st_size for p in folder.rglob("*") if p.is_file() and not p.is_symlink())
    if shutil.disk_usage(target.parent).free < size + 2 * 1024**3:
        raise ValueError(f"ディスクイメージの作成には約 {size / 1e9 + 2:.0f} GB の空き容量が必要です")
    run("hdiutil", "create", "-quiet", "-srcfolder", folder, "-volname", "MinutesApp",
        "-fs", "HFS+", "-format", "ULFO", target)


def check_image(image, distribution, notices, mount):
    """受け取る人と同じ経路で、ディスクイメージの中のアプリとモデルを確かめる。"""
    mount.mkdir()
    run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mount, image)
    try:
        # HFS+ は濁点を分けて保存するため、名前をそろえてから比べる。
        names = {unicodedata.normalize("NFC", p.name) for p in mount.iterdir() if not p.name.startswith(".")}
        if names != {APP, "Applications", MODELS, LICENSES, GUIDE}:
            raise ValueError("ディスクイメージの構成が想定と異なります")
        check_app(mount / APP, distribution, notices)
        check_models(mount / MODELS)
        # 設定画面の取り込みと同じ Swift の検査を、イメージの一番上を選んだ場合で通す。
        run(mount / APP / "Contents/Helpers/minutes-asr", "verify-models", mount)
        if distribution:
            run("xcrun", "stapler", "validate", mount / APP)
            run("spctl", "--assess", "--type", "execute", "--verbose=2", mount / APP)
    finally:
        run("hdiutil", "detach", "-quiet", mount)


def notarize(target, profile):
    response = json.loads(output("xcrun", "notarytool", "submit", target, "--keychain-profile",
                                 profile, "--wait", "--output-format", "json"))
    print("公証の受付番号", response["id"], flush=True)
    if response["status"] != "Accepted":
        raise ValueError("公証が承認されなかったため配布用のファイルを作りません")


def package(args):
    destination = args.destination.absolute()
    if os.path.lexists(destination):
        raise ValueError("新しい出力フォルダを指定してください")
    real, personal = args.notarize, args.personal
    if personal and (real or not args.models):
        raise ValueError("本人用は公証と同時に指定できません。--models も必要です")
    if real:
        if not args.identity or not args.profile:
            raise ValueError("配布には Developer ID の指紋と公証用キーチェーンプロファイル名が必要です")
        check_identity(args.identity, output("security", "find-identity", "-v", "-p", "codesigning"))
    elif args.identity or args.profile:
        raise ValueError("予行演習と本人用では証明書とプロファイルを指定しないでください")
    inventory(args.app)
    notices = {**notice_files(real or personal), **haas_notices(args.app)}
    run("codesign", "--verify", "--strict", "--deep", args.app)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        work = Path(temp)
        app = work / APP
        out = work / "output"
        out.mkdir()
        run("ditto", "--noextattr", "--noacl", "--norsrc", args.app, app)
        inventory(app)
        sign_and_test(app, args.identity, notices)
        if real:
            submission = work / "submit.zip"
            zip_app(app, submission)
            notarize(submission, args.profile)
            submission.unlink()
            run("xcrun", "stapler", "staple", app)
        name = PERSONAL if personal else "MinutesApp" if real else REHEARSAL
        archive = out / (name + (".dmg" if args.models else ".zip"))
        if args.models:
            html = guide(personal)
            stage_image(app, args.models, notices, html, work / "image")
            make_image(work / "image", archive)
            if real:
                run("codesign", "--sign", args.identity, "--timestamp", archive)
                notarize(archive, args.profile)
                run("xcrun", "stapler", "staple", archive)
                run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature",
                    "--verbose=2", archive)
            check_image(archive, real, notices, work / "mount")
        else:
            zip_app(app, archive)
            expanded = work / "expanded"
            run("ditto", "-x", "-k", archive, expanded)
            check_app(expanded / APP, real, notices)
            if real:
                run("xcrun", "stapler", "validate", expanded / APP)
                run("spctl", "--assess", "--type", "execute", "--verbose=2", expanded / APP)
        if personal:
            (out / GUIDE).write_text(html, encoding="utf-8")
        elif not real:
            (out / "配布不可.txt").write_text("簡易署名の検証専用です。サーバーの Hardened Runtime は本署名時に検証します。配布・常用版との入れ替えは行わないでください。\n")
        (out / (archive.name + ".sha256")).write_text(checksum(archive) + "  " + archive.name + "\n")
        out.rename(destination)
        print("配布用" if real else "本人の別の Mac 用" if personal else "予行演習（配布不可）", destination / archive.name)


if __name__ == "__main__":
    # Anaconda などにある同名の lipo・otool を使わない。
    os.environ["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--models", type=Path, help="専用モデル v3 のフォルダ。指定するとモデル込みの .dmg を作る")
    parser.add_argument("--personal", action="store_true", help="公証なしで、本人の別の Mac に入れる .dmg を作る。--models が必要")
    parser.add_argument("--notarize", action="store_true", help="署名したアプリと .dmg を Apple へ送信して公証する")
    parser.add_argument("--identity", help="Developer ID Application 証明書の SHA-1 指紋")
    parser.add_argument("--profile", help="notarytool 用に保存済みのキーチェーンプロファイル名")
    try:
        package(parser.parse_args())
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
