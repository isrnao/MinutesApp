"""Mac App Store 版の設定、証明書とプロファイルの照合、混入の防止。"""
from argparse import Namespace
from datetime import datetime, timedelta, timezone
import hashlib
from pathlib import Path
import plistlib
import re
import shutil
import tempfile
import unittest
from unittest.mock import patch

import make_store as store

CERTIFICATE = b"certificate"
IDENTITY = hashlib.sha1(CERTIFICATE).hexdigest().upper()


def profile(**changes):
    return {
        "Entitlements": {"com.apple.application-identifier": "TEAM123456.com.gijineko",
                         "com.apple.developer.team-identifier": "TEAM123456"},
        "Platform": ["OSX"], "ExpirationDate": datetime.now() + timedelta(days=30),
        "DeveloperCertificates": [CERTIFICATE], **changes}


class Configuration(unittest.TestCase):
    info = plistlib.loads((store.ROOT / "Support/Info.plist").read_bytes())

    def test_store_info_replaces_the_local_identity(self):
        final, trial = (store.store_info(self.info, value, {"DTXcode": "2700"}) for value in (False, True))
        self.assertEqual(final["CFBundleIdentifier"], "com.gijineko")
        # 手元の試験が、提出する版のデータの場所や許可に触れない。
        self.assertEqual(trial["CFBundleIdentifier"], "com.gijineko.trial")
        self.assertEqual(final["LSMinimumSystemVersion"], "14.2")
        self.assertEqual(final["DTXcode"], "2700")
        self.assertTrue(final["LSUIElement"])
        for key in ("NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription", "LSApplicationCategoryType"):
            self.assertTrue(final[key])
        for key in ("MinutesPrivacyPolicyURL", "MinutesSupportURL"):
            self.assertTrue(final[key].startswith("https://gijineko.com/"))
        # 常用版の設定は変えない。
        self.assertEqual(self.info["CFBundleIdentifier"], "local.llm-minutes.app")
        self.assertNotIn("MinutesPrivacyPolicyURL", self.info)

    def test_linked_pages_exist_on_the_website(self):
        for key in ("privacy_policy", "support"):
            path = store.STORE[key].split("gijineko.com/")[1]
            self.assertTrue((store.ROOT / "website" / path / "index.html").is_file(), path)
        # データの消し方の案内が、提出する版の専用領域を指している。
        privacy = (store.ROOT / "website/privacy/local/index.html").read_text(encoding="utf-8")
        self.assertIn(f"~/Library/Containers/{store.STORE['bundle_id']}<", privacy)

    def test_finder_name_can_be_localized(self):
        for trial in (False, True):
            info = store.store_info(self.info, trial, {})
            self.assertEqual(info["CFBundleDisplayName"] + ".app", store.app_name(trial))

    def test_entitlements_stay_minimal(self):
        app, helper = (plistlib.loads((store.SUPPORT / f"{name}.entitlements").read_bytes()) for name in ("App", "Helper"))
        self.assertEqual(set(helper), {"com.apple.security.app-sandbox", "com.apple.security.inherit"})
        self.assertEqual(set(app), {"com.apple.security." + name for name in (
            "app-sandbox", "device.audio-input", "files.bookmarks.app-scope", "files.user-selected.read-write",
            "network.client", "network.server")})
        self.assertTrue(all(value is True for value in (*app.values(), *helper.values())))

    def test_command_line_tool_is_left_out(self):
        self.assertNotIn("minutes-asr", store.HELPERS)
        names = store.expected_files(Path("a.app"), {}, None)
        self.assertNotIn("Helpers/minutes-asr", names)
        self.assertIn("Resources/Models/checksums.json", names)
        self.assertNotIn("embedded.provisionprofile", names)


class Signing(unittest.TestCase):
    def test_only_store_certificates_are_accepted(self):
        kinds = ("Apple Distribution",)
        for name in ("Apple Development: Test", "Developer ID Application: Test", "MinutesApp Local Signing"):
            with self.assertRaises(ValueError):
                store.find_signer(IDENTITY, kinds, f'  1) {IDENTITY} "{name}"')
        name = "Apple Distribution: Test (TEAM123456)"
        self.assertEqual(store.find_signer(IDENTITY.lower(), kinds, f'  1) {IDENTITY} "{name}"'), name)
        with self.assertRaises(ValueError):
            store.find_signer("short", kinds, "")

    def test_profile_must_match_the_app_and_certificate(self):
        extra = store.check_profile(profile(), "com.gijineko", IDENTITY)
        self.assertEqual(extra["com.apple.application-identifier"], "TEAM123456.com.gijineko")
        wrong = {
            "一致しません": profile(Entitlements={"com.apple.application-identifier": "TEAM123456.com.other",
                                            "com.apple.developer.team-identifier": "TEAM123456"}),
            "Mac 用": profile(Platform=["iOS"]),
            "開発用": profile(ProvisionedDevices=["device"]),
            "直接配布用": profile(ProvisionsAllDevices=True),
            "期限": profile(ExpirationDate=datetime.now(timezone.utc).replace(tzinfo=None) - timedelta(days=1)),
            "署名証明書": profile(DeveloperCertificates=[b"other"]),
        }
        for message, value in wrong.items():
            with self.assertRaisesRegex(ValueError, message):
                store.check_profile(value, "com.gijineko", IDENTITY)

    def test_distribution_needs_every_credential(self):
        with patch.object(store.release, "run") as command, patch.object(store, "build_candidate") as build:
            args = Namespace(identity=IDENTITY, installer=None, profile=None)
            with self.assertRaisesRegex(ValueError, "3つ"):
                store.main(args)
            command.assert_not_called()
            build.assert_not_called()


class Submission(unittest.TestCase):
    """提出用の組み立て。証明書が無くても、署名の順序、権限、中身を確かめられるよう、外部のコマンドを置き換える。"""

    INSTALLER, INSTALLER_NAME = "E" * 40, "3rd Party Mac Developer Installer: Test (TEAM123456)"

    def test_package_is_signed_inside_out_and_contains_the_profile(self):
        calls, signed, packed = [], {}, {}

        def run(*args):
            calls.append([str(a) for a in args])
            if args[0] == "ditto":
                shutil.copytree(args[-2], args[-1])
            elif args[0] == "codesign" and "--entitlements" in args:
                signed[Path(args[-1])] = plistlib.loads(Path(args[args.index("--entitlements") + 1]).read_bytes())
                if args[-1].suffix == ".app":
                    (args[-1] / "Contents/_CodeSignature").mkdir()
                    (args[-1] / "Contents/_CodeSignature/CodeResources").touch()
            elif args[0] == "productbuild":
                app = args[args.index("--component") + 1]
                packed["names"] = {str(p.relative_to(app / "Contents")) for p in app.rglob("*") if p.is_file()}
                packed["info"] = plistlib.loads((app / "Contents/Info.plist").read_bytes())
                args[-1].write_bytes(b"package")

        def output(*args):
            if args[0] == "security":
                return (f'  1) {IDENTITY} "Apple Distribution: Test (TEAM123456)"\n'
                        f'  2) {self.INSTALLER} "{self.INSTALLER_NAME}"\n')
            calls.append([str(a) for a in args])
            return ""

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            contents = root / store.release.APP / "Contents"
            names = store.expected_files(None, {}, None) - {"Resources/PrivacyInfo.xcprivacy"}
            for name in {*names, "Helpers/minutes-asr"}:
                if not name.startswith(("Resources/Models/", "Resources/ja.lproj/")):
                    (contents / name).parent.mkdir(parents=True, exist_ok=True)
                    (contents / name).touch()
            (contents / "Info.plist").write_bytes((store.ROOT / "Support/Info.plist").read_bytes())
            provision = root / "store.provisionprofile"
            provision.write_bytes(plistlib.dumps(profile()))

            def copy_models(_, target):
                for name in (*store.release.manifest(), "checksums.json"):
                    (target / name).parent.mkdir(parents=True, exist_ok=True)
                    (target / name).touch()

            args = Namespace(identity=IDENTITY, installer=self.INSTALLER, profile=provision, candidate=root,
                             models=root, output=root / "out")
            with patch.multiple(store.release, run=run, output=output, copy_models=copy_models,
                                notice_files=lambda _: {}, haas_notices=lambda _: {}, inventory=lambda _: None,
                                check_models=lambda _: None, check_private_paths=lambda _: None), \
                    patch.object(store, "verify_frameworks"), \
                    patch.object(store, "toolchain", return_value={"DTXcode": "2700"}), \
                    patch.object(store, "signed_entitlements", lambda target: signed[target]), \
                    patch.object(store.subprocess, "check_output", lambda _: provision.read_bytes()), \
                    patch("builtins.print"):
                store.main(args)
            made = sorted(p.suffix for p in args.output.iterdir() if p.is_file())
            self.assertTrue((contents / "Helpers/minutes-asr").exists(), "元の候補は変えない")

        self.assertEqual(made, [".pkg", ".sha256"])
        self.assertIn("embedded.provisionprofile", packed["names"])
        self.assertIn("Resources/PrivacyInfo.xcprivacy", packed["names"])
        self.assertNotIn("Helpers/minutes-asr", packed["names"])
        self.assertEqual(packed["info"]["CFBundleIdentifier"], "com.gijineko")
        # App ID は本体だけに付ける。
        app_ids = {target.name: value.get("com.apple.application-identifier") for target, value in signed.items()}
        self.assertEqual(app_ids, {"Gijineko.app": "TEAM123456.com.gijineko", "speech": None, "llama-server": None})
        order = [Path(c[-1]) for c in calls if c[:2] == ["codesign", "--force"]]
        self.assertTrue(all(p.suffix == ".dylib" for p in order[:-3]))
        self.assertEqual([p.name for p in order[-3:]], ["speech", "llama-server", "Gijineko.app"])
        for call in calls:
            if call[:2] == ["codesign", "--force"] and not call[-1].endswith(".dylib"):
                self.assertIn("runtime", call)
        product = next(c for c in calls if c[0] == "productbuild")
        self.assertEqual(product[product.index("--sign") + 1], self.INSTALLER_NAME)


class Contents(unittest.TestCase):
    def test_unexpected_or_missing_files_stop_the_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Gijineko.app"
            for name in store.expected_files(app, {}, None):
                path = app / "Contents" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            store.check_contents(app, {}, None)
            extra = app / "Contents/Resources/secret.txt"
            extra.touch()
            with self.assertRaisesRegex(ValueError, "secret.txt"):
                store.check_contents(app, {}, None)
            extra.unlink()
            (app / "Contents/Resources/shared_models.json").unlink()
            with self.assertRaisesRegex(ValueError, "shared_models.json"):
                store.check_contents(app, {}, None)

    def test_package_is_not_started_without_space(self):
        # アプリ1つ分の空きでは足りない（productbuild が作業用に同じ大きさを使う）。
        usage = Namespace(free=7 * store.GIB)
        with patch.object(store.release, "run") as command, patch.object(store.shutil, "disk_usage", return_value=usage):
            with self.assertRaisesRegex(ValueError, "空き"):
                store.make_package(Path("a.app"), None, Path("a.pkg"), 5 * store.GIB)
            command.assert_not_called()


if __name__ == "__main__":
    unittest.main()
