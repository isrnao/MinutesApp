"""Mac App Store 版の設定、証明書とプロファイルの照合、混入の防止。"""
from argparse import Namespace
from datetime import datetime, timedelta, timezone
import hashlib
from pathlib import Path
import plistlib
import re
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

    def test_finder_name_can_be_localized(self):
        for trial in (False, True):
            info = store.store_info(self.info, trial, {})
            self.assertEqual(info["CFBundleDisplayName"] + ".app", store.app_name(trial))

    def test_entitlements_stay_minimal(self):
        app, helper = (plistlib.loads((store.SUPPORT / f"{name}.entitlements").read_bytes()) for name in ("App", "Helper"))
        self.assertEqual(set(helper), {"com.apple.security.app-sandbox", "com.apple.security.inherit"})
        self.assertTrue(app["com.apple.security.app-sandbox"])
        self.assertNotIn("com.apple.security.inherit", app)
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
        store.find_signer(IDENTITY.lower(), kinds, f'  1) {IDENTITY} "Apple Distribution: Test (TEAM123456)"')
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
