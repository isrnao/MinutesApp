#!/usr/bin/python3
"""Mac App Store 版を作る。モデルを同梱し、サンドボックスの権限で署名する。常用版（dist/local）は変えない。

  scripts/make_store.py                手元で試す版（識別子に .trial が付く。提出できない）
  scripts/make_store.py --identity <SHA-1> --installer <SHA-1> --profile <ファイル>
                                       提出用の .pkg（Apple への送信はしない）
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

import package_release as release
from prepare_local import LOCK, ROOT, checksum
from verify_bundle import verify as verify_frameworks
from verify_haas import FILES as HAAS

STORE = json.loads((ROOT / "scripts/store.json").read_text(encoding="utf-8"))
SUPPORT = ROOT / "Support/Store"
# コマンド版（minutes-asr）はアプリから使わないので、ストア版には入れない。
HELPERS = {"speech": "speech", "llama-server": "llama"}
LOCAL_SIGNING = "MinutesApp Local Signing"
DEFAULT_MODELS = Path.home() / "Library/Application Support/MinutesApp/Models/v3"
GIB = 1024**3


def toolchain():
    """Xcode が書き込むものと同じ、組み立てた環境の記録。"""
    text = lambda *args: subprocess.check_output(args, text=True).strip()
    xcode, build = re.findall(r"^(?:Xcode|Build version) (\S+)$", text("xcodebuild", "-version"), re.MULTILINE)
    major, minor, patch = (list(map(int, xcode.split("."))) + [0, 0])[:3]
    sdk = text("xcrun", "--sdk", "macosx", "--show-sdk-version")
    sdk_build = text("xcrun", "--sdk", "macosx", "--show-sdk-build-version")
    return {
        "BuildMachineOSBuild": text("sw_vers", "-buildVersion"),
        "DTCompiler": "com.apple.compilers.llvm.clang.1_0",
        "DTPlatformBuild": sdk_build, "DTPlatformName": "macosx", "DTPlatformVersion": sdk,
        "DTSDKBuild": sdk_build, "DTSDKName": "macosx" + sdk,
        "DTXcode": f"{major:02d}{minor}{patch}", "DTXcodeBuild": build,
    }


def store_info(info, trial, tools):
    """常用版の Info.plist から、ストア版の Info.plist を作る。"""
    suffix = " 試験版" if trial else ""
    return {
        **info, **tools,
        "CFBundleIdentifier": STORE["bundle_id"] + (STORE["trial_suffix"] if trial else ""),
        # Finder は、ファイル名と一致する名前だけを ja.lproj の名前に置き換えて表示する。
        "CFBundleName": STORE["file_name"], "CFBundleDisplayName": STORE["file_name"] + suffix,
        "LSHasLocalizedDisplayName": True,
        "CFBundleSupportedPlatforms": ["MacOSX"],
        "LSMinimumSystemVersion": STORE["minimum_macos"],
        "LSApplicationCategoryType": STORE["category"],
        "MinutesPrivacyPolicyURL": STORE["privacy_policy"], "MinutesSupportURL": STORE["support"],
    }


def together(*jobs):
    """互いに関係のない処理を同時に進める。1つでも失敗すれば止める。"""
    with ThreadPoolExecutor(max_workers=4) as pool:
        for done in [pool.submit(job) for job in jobs]:
            done.result()


def app_name(trial):
    return STORE["file_name"] + (" 試験版" if trial else "") + ".app"


def find_signer(fingerprint, kinds, identities):
    """指紋の一致する、提出に使える種類の証明書だけを受け付け、その名前を返す。"""
    if not re.fullmatch("[0-9A-Fa-f]{40}", fingerprint):
        raise ValueError("証明書の SHA-1 指紋を指定してください")
    names = re.findall(r"\b" + fingerprint.upper() + r' "([^"]+)"', identities)
    names = [name for name in names if name.startswith(tuple(kind + ": " for kind in kinds))]
    if not names:
        raise ValueError(f"指紋の一致する有効な証明書がありません（{'、'.join(kinds)}）")
    return names[0]


def local_signer():
    text = release.output("security", "find-identity", "-p", "codesigning")
    found = set(re.findall(r'\b([0-9A-F]{40}) "' + LOCAL_SIGNING + '"', text))
    if len(found) != 1:
        raise ValueError(f"署名鍵「{LOCAL_SIGNING}」を1つに決められません（scripts/setup_signing.sh）")
    return found.pop()


def check_profile(profile, bundle_id, identity, now=None):
    """提出用のプロファイルかを確かめ、アプリの署名に足す権限を返す。"""
    entitlements = profile.get("Entitlements", {})
    app_id = entitlements.get("com.apple.application-identifier", "")
    team = entitlements.get("com.apple.developer.team-identifier", "")
    if not team or app_id != f"{team}.{bundle_id}":
        raise ValueError(f"プロファイルのアプリ ID が {bundle_id} と一致しません（{app_id or '不明'}）")
    if "OSX" not in profile.get("Platform", []):
        raise ValueError("Mac 用のプロファイルではありません")
    if "ProvisionedDevices" in profile or profile.get("ProvisionsAllDevices"):
        raise ValueError("Mac App Store 用のプロファイルではありません（開発用または直接配布用です）")
    if profile["ExpirationDate"].replace(tzinfo=timezone.utc) <= (now or datetime.now(timezone.utc)):
        raise ValueError("プロファイルの期限が切れています")
    prints = {hashlib.sha1(data).hexdigest().upper() for data in profile.get("DeveloperCertificates", [])}
    if identity.upper() not in prints:
        raise ValueError("プロファイルに、指定した署名証明書が入っていません")
    return {"com.apple.application-identifier": app_id, "com.apple.developer.team-identifier": team}


def expected_files(app, notices, profile):
    """入っていてよいファイルの一覧。これと1つでも違えば止める。"""
    names = {"Info.plist", "_CodeSignature/CodeResources", "MacOS/MinutesApp"}
    names |= {"Helpers/" + name for name in HELPERS}
    names |= {"Frameworks/" + name for name in LOCK["llama_sha256"] if name.endswith(".dylib")}
    names |= {"Resources/" + name for name in (
        "ja_v4.md", "shared_models.json", "PrivacyInfo.xcprivacy", "ja.lproj/InfoPlist.strings", *release.ICONS,
        *(name for name in HAAS if name != "speech"))}
    names |= {"Resources/Licenses/" + name for name in notices}
    names |= {"Resources/Models/" + name for name in (*release.manifest(), "checksums.json")}
    if profile:
        names.add("embedded.provisionprofile")
    return names


def check_contents(app, notices, profile):
    contents = app / "Contents"
    paths = list(app.rglob("*"))
    if any(p.is_symlink() for p in paths):
        raise ValueError("アプリの中にリンクがあります")
    found = {str(p.relative_to(contents)) for p in paths if p.is_file()}
    expected = expected_files(app, notices, profile)
    if found != expected:
        raise ValueError("ストア版の構成が想定と異なります　" + "、".join(sorted(found ^ expected)[:10]))


def signed_entitlements(target):
    data = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", target], check=True,
                          capture_output=True).stdout
    return plistlib.loads(data) if data else {}


def build_candidate():
    """常用版と同じ手順で候補を作る。常用版は置き換えない。"""
    env = {**os.environ, "MINUTES_CANDIDATE_ONLY": "1", "MINUTES_REQUIRE_SIGNING": "1"}
    result = subprocess.run([ROOT / "scripts/make_app.sh", "release"], env=env, text=True, stdout=subprocess.PIPE)
    print(result.stdout, end="", flush=True)
    result.check_returncode()
    return Path(re.findall(r"^検証用　(.+)$", result.stdout, re.MULTILINE)[-1])


def assemble(source, app, models, trial, notices, profile):
    """候補を複製し、ストア版の中身にする。まだ署名しない。"""
    contents = app / "Contents"
    release.run("codesign", "--verify", "--deep", "--strict", source)
    release.run("ditto", "--clone", "--noextattr", "--noacl", "--norsrc", source, app)
    release.inventory(app)
    shutil.rmtree(contents / "_CodeSignature")
    (contents / "Helpers/minutes-asr").unlink()
    resources = contents / "Resources"
    (resources / "Licenses").mkdir()
    for name, path in notices.items():
        shutil.copyfile(path, resources / "Licenses" / name)
    shutil.copyfile(SUPPORT / "PrivacyInfo.xcprivacy", resources / "PrivacyInfo.xcprivacy")
    info = store_info(plistlib.loads((contents / "Info.plist").read_bytes()), trial, toolchain())
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    (resources / "ja.lproj").mkdir()
    name = STORE["name"] + (" 試験版" if trial else "")
    (resources / "ja.lproj/InfoPlist.strings").write_text(
        f'CFBundleDisplayName = "{name}";\nCFBundleName = "{name}";\n', encoding="utf-8")
    # デバッグ用の記号表とエラー表示に残る、ビルドした Mac のフォルダ名を消す。モデルを入れる前に全体を調べる。
    release.run("strip", "-S", contents / "MacOS/MinutesApp")
    release.hide_build_folder(contents / "Helpers/speech")
    release.check_private_paths(app)
    release.copy_models(models, resources / "Models")
    if profile:
        shutil.copyfile(profile, contents / "embedded.provisionprofile")
    # 取得した素材に付いた印は ditto では落ちない。複製からだけ外す（元のファイルは変えない）。
    release.run("xattr", "-dr", "com.apple.quarantine", app)
    # 管理者だけが読めるファイルがあると、提出の検査で止まる。
    for path in [app, *app.rglob("*")]:
        program = path.parent.name in ("Helpers", "MacOS", "Frameworks")
        path.chmod(0o755 if path.is_dir() or program else 0o644)
    return info


def sign(app, info, identity, extra, distribution, work):
    """内側から順に署名する。子のプログラムの権限は app-sandbox と inherit だけにする。"""
    contents = app / "Contents"
    base = ["codesign", "--force", "--sign", identity]
    libraries = sorted((contents / "Frameworks").glob("*.dylib"))
    # codesign は、置き換えのたびに1行ずつ知らせる。失敗したときだけ出力を見せる。
    together(*(lambda lib=lib: release.output(*base, lib) for lib in libraries))
    # 注記の入った原本は、そのまま渡さず書き直す。
    entitlements = {**plistlib.loads((SUPPORT / "App.entitlements").read_bytes()), **extra}
    files = {"app": work / "app.entitlements", "helper": work / "helper.entitlements"}
    files["app"].write_bytes(plistlib.dumps(entitlements))
    files["helper"].write_bytes(plistlib.dumps(plistlib.loads((SUPPORT / "Helper.entitlements").read_bytes())))
    for name, suffix in HELPERS.items():
        # 手元の署名には Team ID が無く、Hardened Runtime では独自の dylib を読めない。
        runtime = ["--options", "runtime"] if distribution or name != "llama-server" else []
        release.run(*base, *runtime, "--identifier", f"{info['CFBundleIdentifier']}.{suffix}",
                    "--entitlements", files["helper"], contents / "Helpers" / name)
    release.run(*base, "--options", "runtime", "--identifier", info["CFBundleIdentifier"],
                "--entitlements", files["app"], app)
    return entitlements


def check_app(app, info, entitlements, notices, profile):
    contents = app / "Contents"
    check_contents(app, notices, profile)
    together(lambda: release.run("codesign", "--verify", "--deep", "--strict", app),
             lambda: release.check_models(contents / "Resources/Models"),
             lambda: verify_frameworks(contents, tuple(HELPERS)))
    if signed_entitlements(app) != entitlements:
        raise ValueError("アプリの権限が想定と異なります")
    helper = plistlib.loads((SUPPORT / "Helper.entitlements").read_bytes())
    for name in HELPERS:
        if signed_entitlements(contents / "Helpers" / name) != helper:
            raise ValueError(f"子のプログラムの権限が想定と異なります　{name}")
    if any(path.stat().st_mode & 0o444 != 0o444 for path in app.rglob("*")):
        raise ValueError("ほかの利用者が読めないファイルがあります")
    if "com.apple.quarantine" in release.output("xattr", "-r", app):
        raise ValueError("ダウンロードの印（com.apple.quarantine）が付いたファイルがあります")
    size = sum(p.stat().st_size for p in app.rglob("*") if p.is_file())
    print(f"{info['CFBundleIdentifier']} {info['CFBundleShortVersionString']}（{info['CFBundleVersion']}）"
          f"、{size / 1e9:.1f} GB")
    return size


def make_package(app, installer, target, size):
    """installer は証明書の名前。productbuild の説明にあるのは名前での指定だけで、指紋は使えると書かれていない。"""
    # モデルは圧縮が効かず、できあがりはアプリとほぼ同じ大きさ。productbuild は作業用にもう1つ分を使う。
    free, needed = shutil.disk_usage(target.parent).free, 2 * size + GIB
    if free < needed:
        raise ValueError(f"パッケージの作成には約 {needed / 1e9:.0f} GB の空きが必要です（今は {free / 1e9:.0f} GB）")
    signing = ["--sign", installer] if installer else []
    release.run("productbuild", *signing, "--component", app, "/Applications", target)
    if installer:
        release.run("pkgutil", "--check-signature", target)


def main(args):
    distribution = bool(args.identity)
    if any((args.identity, args.installer, args.profile)) and not all((args.identity, args.installer, args.profile)):
        raise ValueError("提出用には --identity、--installer、--profile の3つが必要です")
    extra, installer = {}, None
    if distribution:
        find_signer(args.identity, ("Apple Distribution", "3rd Party Mac Developer Application"),
                    release.output("security", "find-identity", "-v", "-p", "codesigning"))
        installer = find_signer(args.installer, ("3rd Party Mac Developer Installer", "Mac Installer Distribution"),
                                release.output("security", "find-identity", "-v"))
        data = subprocess.check_output(["security", "cms", "-D", "-i", args.profile])
        extra = check_profile(plistlib.loads(data), STORE["bundle_id"], args.identity)
    identity = args.identity or local_signer()
    destination = args.output.absolute()
    if os.path.lexists(destination):
        raise ValueError(f"出力先が既にあります　{destination}")
    source = args.candidate or build_candidate()
    try:
        destination.parent.mkdir(parents=True, exist_ok=True)
        notices = {**release.notice_files(True), **release.haas_notices(source / release.APP)}
        with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
            work = Path(temp)
            out = work / "output"
            out.mkdir()
            app = out / app_name(not distribution)
            info = assemble(source / release.APP, app, args.models, not distribution, notices, args.profile)
            entitlements = sign(app, info, identity, extra, distribution, work)
            size = check_app(app, info, entitlements, notices, args.profile)
            if distribution:
                package = out / f"{STORE['file_name']}-{info['CFBundleVersion']}.pkg"
                make_package(app, installer, package, size)
                (out / (package.name + ".sha256")).write_text(f"{checksum(package)}  {package.name}\n")
            out.rename(destination)
    finally:
        # 自分で作った候補だけを片付ける。
        if not args.candidate:
            shutil.rmtree(source)
    print("提出用" if distribution else "手元で試す版（提出できない）", destination)


if __name__ == "__main__":
    # Anaconda などにある同名の道具を使わない。
    os.environ["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--identity", help="アプリの署名に使う Apple Distribution 証明書の SHA-1 指紋")
    parser.add_argument("--installer", help="パッケージの署名に使う Mac Installer Distribution 証明書の SHA-1 指紋")
    parser.add_argument("--profile", type=Path, help="Mac App Store 用のプロビジョニングプロファイル")
    parser.add_argument("--models", type=Path, default=DEFAULT_MODELS, help="専用モデル v3 のフォルダ")
    parser.add_argument("--candidate", type=Path, help="組み立て済みの候補のフォルダ。省くと作り直す")
    parser.add_argument("--output", type=Path, default=ROOT / "dist/store" / datetime.now().strftime("%Y%m%d-%H%M%S"),
                        help="出力先（新しいフォルダ）")
    try:
        main(parser.parse_args())
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
