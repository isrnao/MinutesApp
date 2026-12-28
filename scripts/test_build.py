"""ビルド入力の検証、混入防止、書き出しの再現性。"""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from prepare_local import checksum, llama_dir, source_hash


class BuildKit(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.server = self.root / "llama-server"
        self.server.write_bytes(b"server")
        self.server.chmod(0o755)
        lock = patch("prepare_local.LOCK", {"llama_sha256": {"llama-server": checksum(self.server)}})
        self.addCleanup(lock.stop)
        lock.start()

    def test_corrupt_or_missing(self):
        self.assertEqual(llama_dir(self.root), self.root.resolve())
        self.server.write_bytes(b"bad")
        with self.assertRaises(ValueError):
            llama_dir(self.root)
        self.server.unlink()
        with self.assertRaises(ValueError):
            llama_dir(self.root)

    def test_unexpected_library(self):
        (self.root / "extra.dylib").touch()
        with self.assertRaises(ValueError):
            llama_dir(self.root)

    def test_permission(self):
        self.server.chmod(0o644)
        with self.assertRaises(ValueError):
            llama_dir(self.root)

    def test_link(self):
        (self.root / "link").symlink_to(self.server)
        with self.assertRaises(ValueError):
            source_hash(self.root)


class OldMacOS(unittest.TestCase):
    """macOS 14 で落ちるものを、新しい macOS での組み立て時に見つける。"""

    def test_unreadable_types(self):
        from verify_bundle import unreadable_types
        # 順に、付け忘れ、@concurrent、@MainActor、型つきの throws（参照の中に 0 を含む）、Optional。
        section = b"\0".join([
            b"SbyYaYbYCc", b"SbyYaYbc", b"SaySSGyYaYbScMYcc", b"S2iYaYb\x01\0\0\x10\0YKYCc", b"ySiYaYCcSg", b""])
        self.assertEqual(unreadable_types(section), ["S2iYaYb#YKYCc", "SbyYaYbYCc", "ySiYaYCcSg"])
        self.assertEqual(unreadable_types(b"7MyYCclass_YaC\0SbyYaYbc\0"), [])

    def test_minimum_version(self):
        from verify_bundle import check_macos
        file = Path("speech")  # Swift の節が無ければ、中身は読まない。
        for minos in ("13.3", "14.0"):
            check_macos(file, f"    minos {minos}\n", "14.0")
        for commands in ("    minos 14.4\n", "    minos 26.0\n", ""):
            with self.assertRaises(ValueError):
                check_macos(file, commands, "14.0")


class Fetch(unittest.TestCase):
    """取得したものの展開と照合。通信はしない。"""

    def setUp(self):
        import fetch_assets
        self.fetch = fetch_assets
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.work = self.root / "work"
        self.work.mkdir()

    def replace(self, **values):
        for name, value in values.items():
            item = patch.object(self.fetch, name, value)
            self.addCleanup(item.stop)
            item.start()

    def test_only_https_and_pinned_sources(self):
        items = {**self.fetch.ARCHIVES, "haas": self.fetch.HAAS_SOURCE, **self.fetch.model_sources()}
        for name, (url, digest, _) in items.items():
            self.assertTrue(url.startswith("https://"), name)
            self.assertNotIn("/main/", url)
            if name != "fluidaudio.tar.gz":
                self.assertRegex(digest, "^[0-9a-f]{64}$")

    def test_every_model_has_a_source(self):
        from package_release import manifest
        fetched = set(self.fetch.model_sources())
        bundled = {self.fetch.CALIBRATION}
        self.assertEqual(fetched | bundled, set(manifest()))
        self.fetch.check_files(self.fetch.ROOT / "Models", {k: manifest()[k] for k in bundled})

    def test_verified_file_is_not_downloaded_again(self):
        target = self.root / "a.bin"
        target.write_bytes(b"ok")
        with patch("fetch_assets.subprocess.run", side_effect=AssertionError):
            self.fetch.download(target, "https://example.invalid/a", checksum(target), 2)

    def test_mismatch_is_not_published(self):
        target = self.root / "a.bin"

        def curl(args, check):
            Path(args[args.index("--output") + 1]).write_bytes(b"bad")

        with patch("fetch_assets.subprocess.run", side_effect=curl), patch("builtins.print"):
            with self.assertRaisesRegex(ValueError, "一致しません"):
                self.fetch.download(target, "https://example.invalid/a", "0" * 64, 3)
        self.assertEqual([p.name for p in self.root.iterdir()], ["work"])

    def test_existing_folder_is_kept(self):
        target = self.root / "kept"
        target.mkdir()
        (target / "mine").touch()
        with self.assertRaisesRegex(ValueError, "既にあります"):
            self.fetch.publish(self.work, target)
        self.assertTrue((target / "mine").exists())

    def test_llama_links_become_files(self):
        import hashlib
        import io
        import tarfile
        archive = self.root / "llama.tar.gz"
        with tarfile.open(archive, "w:gz") as bundle:
            for name in ("llama-server", "libx.1.2.dylib", "unused"):
                item = tarfile.TarInfo("build/bin/" + name)
                item.size = len(name)
                bundle.addfile(item, io.BytesIO(name.encode()))
            link = tarfile.TarInfo("build/bin/libx.dylib")
            link.type, link.linkname = tarfile.SYMTYPE, "libx.1.2.dylib"
            bundle.addfile(link)
        digest = lambda s: hashlib.sha256(s.encode()).hexdigest()
        lock = {"llama_sha256": {"llama-server": digest("llama-server"), "libx.dylib": digest("libx.1.2.dylib")}}
        self.replace(LOCK=lock, ASSETS=self.root / "offline")
        with patch("prepare_local.LOCK", lock):
            self.fetch.place_llama(archive, self.work)
        placed = self.root / "offline/llama"
        self.assertEqual({p.name for p in placed.iterdir()}, {"llama-server", "libx.dylib"})
        self.assertFalse((placed / "libx.dylib").is_symlink())

    def test_vqe_takes_only_pinned_files(self):
        import hashlib
        import zipfile
        archive = self.root / "vqe.zip"
        with zipfile.ZipFile(archive, "w") as bundle:
            bundle.writestr("LocalVQE.xcframework/Info.plist", "x")
            bundle.writestr("LocalVQE.xcframework/../../escape", "x")
        lock = {"sha256": {"offline/LocalVQE.xcframework/Info.plist": hashlib.sha256(b"x").hexdigest()}}
        self.replace(LOCK=lock, ASSETS=self.root / "offline")
        self.fetch.place_vqe(archive, self.work)
        placed = self.root / "offline/LocalVQE.xcframework"
        self.assertEqual([p.name for p in placed.rglob("*")], ["Info.plist"])


class Assets(unittest.TestCase):
    def test_menu_animation_frames_match_website(self):
        import json
        import struct
        from xml.etree import ElementTree
        from package_release import MENU_STATES
        from prepare_local import ROOT

        icons = ROOT / "Support/Icons"
        times = json.loads((icons / "MenuFrames.json").read_text())
        self.assertEqual(set(times), {f"Menu{state}Template" for state in MENU_STATES})
        for state in MENU_STATES:
            with self.subTest(state=state):
                name = f"Menu{state}Template"
                durations = times[name]
                self.assertGreater(len(durations), 1)
                self.assertTrue(all(0.02 <= t <= 10 for t in durations))
                art = ElementTree.parse(ROOT / "website/assets" / f"{name}.svg").getroot()
                self.assertAlmostEqual(sum(durations), float(art.attrib["data-duration"]), places=5)
                sheet = (icons / f"Menu{state}Frames.png").read_bytes()
                width = 80 if state == "Recording" else 40
                self.assertEqual(struct.unpack(">II", sheet[16:24]), (width, 36 * len(durations)))


    @unittest.skipUnless(Path("/usr/bin/sips").exists(), "macOS の画像検査")
    def test_menu_icons_are_twenty_by_eighteen_points(self):
        from itertools import product
        import subprocess
        from prepare_local import ROOT
        # AppKit はピクセル数だけでなく PNG の解像度からも表示寸法を決める。
        from package_release import MENU_STATES
        self.assertEqual(len(set(MENU_STATES)), 8)
        for state, (suffix, scale) in product(MENU_STATES, (("", 1), ("@2x", 2))):
            path = ROOT / "Support/Icons" / f"Menu{state}Template{suffix}.png"
            info = subprocess.check_output(
                ["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", "-g", "dpiWidth", "-g", "dpiHeight",
                 "-g", "hasAlpha", path], text=True)
            values = dict(line.strip().split(": ", 1) for line in info.splitlines()[1:])
            self.assertEqual(values["hasAlpha"], "yes")
            for axis, points in (("Width", 20), ("Height", 18)):
                self.assertEqual(int(values["pixel" + axis]), points * scale)
                self.assertAlmostEqual(float(values["dpi" + axis]), 72 * scale, delta=0.05)

    def test_finder_metadata_is_ignored_but_extra_files_are_not(self):
        from asset_check import check_files
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "a").write_bytes(b"a")
            files = {"a": checksum(folder / "a")}
            (folder / ".DS_Store").touch()
            check_files(folder, files)
            (folder / "extra").touch()
            with self.assertRaises(ValueError):
                check_files(folder, files)


class Distribution(unittest.TestCase):
    def test_identity_must_be_developer_id(self):
        from package_release import check_identity
        fingerprint = "F" * 40
        for kind in ["Apple Development", "MinutesApp Local Signing", "Developer ID Installer"]:
            with self.assertRaises(ValueError):
                check_identity(fingerprint, f'  1) {fingerprint} "{kind}: Test"')
        check_identity(fingerprint, f'  1) {fingerprint} "Developer ID Application: Test"')
        with self.assertRaises(ValueError):
            check_identity("invalid", "")

    def test_extra_files_rejected_before_signing(self):
        from package_release import inventory
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "MinutesApp.app"
            app.mkdir()
            path = app / "secret.txt"
            path.touch()
            with self.assertRaisesRegex(ValueError, "想定外"):
                inventory(app)
            path.unlink()
            (app / "Contents").symlink_to(Path(tmp))
            with self.assertRaisesRegex(ValueError, "リンク"):
                inventory(app)

    def test_notarization_cannot_fall_back(self):
        from argparse import Namespace
        from package_release import package
        with tempfile.TemporaryDirectory() as tmp, patch("package_release.run") as command:
            args = Namespace(destination=Path(tmp) / "out", identity=None, profile=None, notarize=True, models=None,
                             personal=False)
            with self.assertRaises(ValueError):
                package(args)
            args.notarize, args.profile = False, "example"
            with self.assertRaises(ValueError):
                package(args)
            command.assert_not_called()
            self.assertFalse(args.destination.exists())


    def test_distribution_requires_every_notice(self):
        import package_release as release
        with tempfile.TemporaryDirectory() as tmp, patch.object(release, "ROOT", Path(tmp)):
            support = Path(tmp) / "Support"
            support.mkdir()
            with patch.object(release, "UPSTREAM_NOTICES", {"a.txt": "ce013625030ba8dba906f756967f9e9ca394464a"}):
                with self.assertRaisesRegex(ValueError, "a.txt"):
                    release.notice_files(True)
                # 予行演習は、足りないものを知らせて続ける。
                self.assertEqual(release.notice_files(False), release.NOTICES)
                (support / "a.txt").write_text("hello\n")
                self.assertIn("a.txt", release.notice_files(True))
                (support / "a.txt").write_text("changed\n")
                with self.assertRaisesRegex(ValueError, "一致しません"):
                    release.notice_files(False)

    def test_every_listed_license_is_bundled(self):
        import re
        import package_release as release
        text = (release.ROOT / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
        rows = [line.split("|")[-2] for line in text.splitlines() if line.startswith("| [")]
        listed = {name for cell in rows for name in re.findall(r"`([^`]+)`", cell)}
        self.assertIn("speech-LICENSE.txt", listed)
        bundled = {*release.NOTICES, *release.UPSTREAM_NOTICES, *release.haas_notices(Path("MinutesApp.app"))}
        self.assertEqual(listed - bundled, set())

    def test_ui_licenses_follow_the_bundled_server(self):
        import collect_ui_licenses as ui
        import fetch_assets
        # llama.cpp の版だけを上げて、画面のライセンスを集め直し忘れたら止める。
        self.assertTrue(any(f"/{ui.TAG}/" in item[0] for item in fetch_assets.ARCHIVES.values()))
        text = (ui.Path(ui.__file__).parents[1] / "Support/llama-ui-LICENSES.txt").read_text()
        self.assertIn(f"llama.cpp {ui.TAG}", text)
        self.assertIn("ggml-org grants everyone permission", text)

    def test_ui_dependencies_use_the_nearest_version(self):
        import collect_ui_licenses as ui
        lock = {
            "node_modules/a": {"version": "1", "dependencies": {"b": "*"}},
            "node_modules/a/node_modules/b": {"version": "2", "dependencies": {"c": "*"}},
            "node_modules/b": {"version": "1"},
            "node_modules/c": {"version": "3"},
            "node_modules/local": {"link": True},
        }
        self.assertEqual(ui.closure(lock, {"a", "local", "missing"}), [("a", "1"), ("b", "2"), ("c", "3")])
        text = ui.render([("a 1", "MIT\n"), ("b 2", "MIT"), ("c 3", "ISC")])
        self.assertEqual(text.count("MIT"), 1)

    def test_personal_needs_models_and_excludes_notarization(self):
        from argparse import Namespace
        from package_release import package
        with tempfile.TemporaryDirectory() as tmp, patch("package_release.run") as command:
            for models, notarize in ((None, False), (Path(tmp), True)):
                args = Namespace(destination=Path(tmp) / "out", identity=None, profile=None, notarize=notarize,
                                 models=models, personal=True)
                with self.assertRaisesRegex(ValueError, "本人用"):
                    package(args)
            command.assert_not_called()

    def test_guide_keeps_only_one_audience(self):
        from package_release import guide
        personal, public = guide(True), guide(False)
        for html in (personal, public):
            self.assertNotIn("<!--", html)
            self.assertIn("「検証済み」と出たら", html)
        self.assertIn("このまま開く", personal)
        self.assertIn("ほかの人には渡さないでください", personal)
        self.assertNotIn("Dock には出ず", personal)
        self.assertIn("Dock には出ず", public)
        self.assertNotIn("本人の別の Mac", public)
        self.assertNotIn("このまま開く", public)

    def notarized(self, statuses):
        """外部のコマンドを置き換え、配布用の処理の順序だけを確かめる。"""
        from argparse import Namespace
        import json
        import package_release as release
        calls = []
        replies = iter(statuses)

        def run(*args):
            calls.append([str(a) for a in args])
            if args[0] == "ditto" and "-c" not in args:
                Path(args[-1]).mkdir()
            elif args[:2] == ("ditto", "-c") or args[:2] == ("hdiutil", "create"):
                Path(args[-1]).write_bytes(b"archive")

        def output(*args):
            if args[0] == "security":
                return "  1) " + "F" * 40 + ' "Developer ID Application: Test"'
            calls.append([str(a) for a in args])
            return json.dumps({"id": "test", "status": next(replies)})

        with tempfile.TemporaryDirectory() as tmp, patch.object(release, "run", run), \
                patch.object(release, "output", output), patch.object(release, "inventory"), \
                patch.object(release, "sign_and_test"), patch.object(release, "notice_files", return_value={}), \
                patch.object(release, "stage_image", lambda app, models, notices, html, folder: folder.mkdir()), \
                patch.object(release, "check_image") as check:
            args = Namespace(app=Path(tmp) / "MinutesApp.app", destination=Path(tmp) / "out", identity="F" * 40,
                             profile="example", notarize=True, models=Path(tmp) / "v2", personal=False)
            error = None
            try:
                release.package(args)
            except ValueError as reason:
                error = reason
            made = sorted(p.name for p in args.destination.iterdir()) if args.destination.exists() else []
            return calls, made, error, check.called

    def test_app_and_image_are_both_notarized(self):
        calls, made, error, checked = self.notarized(["Accepted", "Accepted"])
        self.assertIsNone(error)
        self.assertTrue(checked)
        self.assertEqual(made, ["MinutesApp.dmg", "MinutesApp.dmg.sha256"])
        steps = [(c[1], Path(c[3]).name) if c[0] == "xcrun" else (c[0], Path(c[-1]).name)
                 for c in calls if c[0] in ("xcrun", "hdiutil", "spctl") or "--timestamp" in c]
        self.assertEqual(steps, [
            ("notarytool", "submit.zip"), ("stapler", "MinutesApp.app"), ("hdiutil", "MinutesApp.dmg"),
            ("codesign", "MinutesApp.dmg"), ("notarytool", "MinutesApp.dmg"), ("stapler", "MinutesApp.dmg"),
            ("spctl", "MinutesApp.dmg")])

    def test_rejected_notarization_leaves_nothing(self):
        for statuses in (["Invalid"], ["Accepted", "Invalid"]):
            _, made, error, checked = self.notarized(statuses)
            self.assertIn("公証", str(error))
            self.assertEqual(made, [])
            self.assertFalse(checked)

    def test_home_path_is_rejected(self):
        from package_release import check_private_paths
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "binary"
            file.write_bytes(b"\0/usr/lib/libSystem.B.dylib\0")
            check_private_paths(Path(tmp))
            file.write_bytes(b"\0" + str(Path.home()).encode() + b"/notes\0")
            with self.assertRaisesRegex(ValueError, "binary"):
                check_private_paths(Path(tmp))

    def test_build_folder_is_hidden_without_moving_anything(self):
        from package_release import hide_build_folder
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / "speech"
            # ビルドした Mac と、配布物を作る Mac のユーザー名が違っても隠す。
            before = b"\0/usr/lib/x\0/Users/someone/work/v15/src/ggml/src/ops.cpp\0next\0"
            file.write_bytes(before)
            hide_build_folder(file)
            after = file.read_bytes()
            self.assertEqual(len(after), len(before))
            self.assertNotIn(b"someone", after)
            self.assertNotIn(b"v15", after)
            self.assertTrue(after.startswith(b"\0/usr/lib/x\0/speech.cpp/"))
            self.assertTrue(after.endswith(b"/ggml/src/ops.cpp\0next\0"))
            file.write_bytes(b"\0/Users/a/src/b.c\0")
            hide_build_folder(file)
            self.assertEqual(file.read_bytes(), b"\0/speech.cpp//b.c\0")

    def test_legacy_models_are_left_out(self):
        import json
        import package_release as release
        with tempfile.TemporaryDirectory() as tmp:
            source, target = Path(tmp) / "v2", Path(tmp) / "Models"
            (source / "cohere").mkdir(parents=True)
            (source / "nested").mkdir()
            (source / "nested/a.bin").write_bytes(b"model")
            (source / "cohere/old.bin").write_bytes(b"old")
            used = {"nested/a.bin": checksum(source / "nested/a.bin")}
            pack = dict(used, **{"cohere/old.bin": checksum(source / "cohere/old.bin")})
            with patch.object(release, "manifest", return_value=used):
                # 旧モデルを含む一覧は v3 として扱わない。未記載の余分な重みも配布しない。
                (source / "checksums.json").write_text(json.dumps(pack))
                with self.assertRaises(ValueError):
                    release.copy_models(source, target / "old")
                (source / "checksums.json").write_text(json.dumps(used))
                release.copy_models(source, target / "new")
                release.check_models(target / "new")
                self.assertFalse((target / "new" / "cohere").exists())
                self.assertTrue((source / "cohere/old.bin").exists())
                (source / "nested/a.bin").write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, "SHA-256"):
                    release.copy_models(source, target / "bad")
                self.assertFalse((target / "bad").exists())

    def test_models_must_match_the_fixed_pack(self):
        import package_release as release
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "a.bin").write_bytes(b"model")
            pack = {"a.bin": checksum(folder / "a.bin")}
            with patch.object(release, "manifest", return_value=pack):
                (folder / "checksums.json").write_text("{}")
                with self.assertRaisesRegex(ValueError, "ハッシュ一覧"):
                    release.check_models(folder)
                import json
                (folder / "checksums.json").write_text(json.dumps(pack))
                release.check_models(folder)
                (folder / "extra.txt").touch()
                with self.assertRaises(ValueError):
                    release.check_models(folder)


if __name__ == "__main__":
    unittest.main()
