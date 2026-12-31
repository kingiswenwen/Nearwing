"""Only synthetic files in temporary directories. Never touch an installed app."""
import base64
import hashlib
import os
import plistlib
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase, main
from unittest.mock import patch
from zipfile import ZipFile, ZipInfo

from BundleArchive import publish_archive, archive_manifest, tree_manifest, verify_archive, publish_checked, check_output_directory
from PackageCheck import check_icons, check_product_identity, check_release_signature
from SparklePackage import FRAMEWORK, LINKS, has_updates, signing_team
from UpdateDistribution import SETTINGS, validate_settings


class DistributionTests(TestCase):
    def plan(self, *arguments, valid=True):
        # Ignore inherited MAKEFLAGS and channel overrides, including when
        # package-test is itself invoked as part of a private build.
        result = subprocess.run(["make", "-nB", *arguments], cwd=Path(__file__).resolve().parents[1],
                                env={"PATH": os.environ["PATH"]}, text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, valid, result.stderr)
        return result.stdout

    def test_updater_can_only_ship_with_a_signed_release(self):
        for flags in ([], ["NEARWING_PRIVATE_DEVELOPMENT=1"], ["NEARWING_CHANNEL=development"]):
            self.assertNotIn("-framework Sparkle", self.plan("package", *flags))
        signed = self.plan("package", "NEARWING_SIGN_IDENTITY=Distribution")
        self.assertIn("-D NEARWING_SPARKLE", signed)
        self.assertIn("UpdateDistribution.py embed", signed)
        self.assertNotIn("test-embed", signed)
        self.assertNotIn("NEARWING_UPDATE_SMOKE", signed)
        local = self.plan("update-check")
        self.assertIn("UpdateDistribution.py test-embed", local)
        self.assertNotIn("BundleArchive.py publish", local)
        self.plan("update-check", "package", valid=False)
        self.plan("update-check", "NEARWING_PRIVATE_DEVELOPMENT=1", valid=False)
        self.assertNotIn("swiftc", self.plan("update-feed"))

    def test_update_channel_requires_all_publication_settings(self):
        settings = dict(SETTINGS, CFBundleIdentifier="com.nearwing.desktop",
                        SUPublicEDKey=base64.b64encode(os.urandom(32)).decode())
        validate_settings(settings)
        for missing in settings:
            with self.subTest(missing=missing), self.assertRaises(ValueError):
                validate_settings({key: value for key, value in settings.items() if key != missing})
        for change in (dict(NearwingDevelopment=True), dict(SUEnableSystemProfiling=True),
                       dict(SURequireSignedFeed=1), dict(SUFeedURL="https://example.test/appcast.xml"),
                       dict(SUPublicEDKey="invalid"), dict(SUEnableJavaScript=True)):
            with self.assertRaises(ValueError):
                validate_settings(dict(settings, **change))

    def test_default_zip_and_dmg_use_the_unbadged_app(self):
        for target in ("package", "dmg"):
            commands = self.plan(target)
            self.assertIn("Tests/BundleArchive.py dist/release/NearWing.app", commands)
            if target == "dmg":
                self.assertIn("Tests/DiskImage.py dist/release/NearWing.app", commands)
            icons = ".build/Nearwing.bundle/Contents/Resources"
            self.assertIn(f"cp {icons}/Nearwing.icns {icons}/Assets.car ", commands)
            self.assertNotIn("BuildDevelopment.swift", commands)
            self.assertNotIn("PrivateSign.py", commands)
            self.assertNotRegex(commands, r"Near[Ww]ing-B[0-9]")

    def test_development_uses_the_shared_icon_with_separate_metadata_and_signing(self):
        for setting in ("NEARWING_PRIVATE_DEVELOPMENT=1", "NEARWING_CHANNEL=development"):
            commands = self.plan("package", setting)
            self.assertIn("Tests/BundleArchive.py dist/NearWing.app", commands)
            self.assertNotRegex(commands, r"Near[Ww]ing-B[0-9]")
            self.assertIn("App/BuildDevelopment.swift", commands)
            self.assertIn("cp .build/development/Info.plist ", commands)
            icons = ".build/Nearwing.bundle/Contents/Resources"
            self.assertIn(f"cp {icons}/Nearwing.icns {icons}/Assets.car ", commands)
            self.assertEqual(commands.count("actool --compile"), 1)
            self.assertNotIn("development/Resources", commands)
            self.assertNotIn("development/Nearwing.icon", commands)
            private = setting == "NEARWING_PRIVATE_DEVELOPMENT=1"
            self.assertEqual(commands.count("Tests/PrivateSign.py "), 2 if private else 0)
            if private:
                self.assertNotIn("codesign --force", commands)
        self.assertIn('test "development" = development', self.plan("deliver"))
        self.plan("package", "NEARWING_CHANNEL=release", "NEARWING_PRIVATE_DEVELOPMENT=1", valid=False)
        self.plan("package", "NEARWING_PRIVATE_DEVELOPMENT=yes", valid=False)

    def test_channel_output_directories_cannot_be_swapped(self):
        release = Path("dist/release/NearWing.app")
        private = Path("dist/NearWing.app")
        development = {"NearwingDevelopment": True}
        check_output_directory(release, {})
        check_output_directory(private, development)
        for path, info in ((release, development), (private, {}), (Path("dist/release/Nearwing.app"), {}),
                           (Path("dist/Nearwing-B38-0.17.2.app"), development)):
            with self.subTest(path=path), self.assertRaises(ValueError):
                check_output_directory(path, info)

    def test_development_script_only_generates_bundle_metadata(self):
        root = Path(__file__).resolve().parents[1]
        source = plistlib.loads((root / "App/Info.plist").read_bytes())
        check_product_identity(source, "NearWing.app")
        self.assertNotIn("NearwingDevelopment", source)
        with TemporaryDirectory() as temp:
            out = Path(temp) / "development"
            subprocess.run(["xcrun", "swift", "-swift-version", "6", "-warnings-as-errors",
                            "App/BuildDevelopment.swift", out], cwd=root, check=True)
            self.assertEqual(list(out.iterdir()), [out / "Info.plist"])
            development = plistlib.loads((out / "Info.plist").read_bytes())
            check_product_identity(development, "NearWing.app")
            self.assertEqual(development, dict(source, NearwingDevelopment=True))

    def test_stale_numbered_icon_resources_are_rejected_on_both_channels(self):
        with TemporaryDirectory() as temp:
            build = Path(temp)
            public = build / "Nearwing.bundle/Contents/Resources"
            private = build / "development/Resources"
            for folder, content in [(public, b"plain"), (private, b"numbered")]:
                folder.mkdir(parents=True)
                for icon in ("Assets.car", "Nearwing.icns"):
                    (folder / icon).write_bytes(content)
            for icon in ("Assets.car", "Nearwing.icns"):
                (build / icon).write_bytes(b"plain")
            check_icons(build, build)
            for icon in ("Assets.car", "Nearwing.icns"):
                (build / icon).write_bytes(b"numbered")
                with self.assertRaises(SystemExit):
                    check_icons(build, build)
                (build / icon).write_bytes(b"plain")
            with self.assertRaises(SystemExit):
                check_icons(private, build)

    def test_release_rejects_a_development_certificate(self):
        with patch("PackageCheck.subprocess.check_output") as codesign:
            for identity in (b"Signature=adhoc", b"Authority=Developer ID Application: Example"):
                codesign.return_value = identity
                check_release_signature("fixture")
            codesign.return_value = b"Executable=fixture\nAuthority=Apple Development: Example\n"
            with self.assertRaises(SystemExit):
                check_release_signature("fixture")


class ArchiveTests(TestCase):
    def setUp(self):
        self.scratch = TemporaryDirectory()
        self.base = Path(self.scratch.name)
        self.root = self.base / "NearWing.app"
        self.exe = self.root / "Contents/MacOS/NearWing"
        self.exe.parent.mkdir(parents=True)
        self.exe.write_bytes(b"local fixture")
        self.exe.chmod(0o755)
        self.path = self.base / "NearWing.zip"

    def tearDown(self):
        self.scratch.cleanup()

    def add_framework_links(self):
        settings = dict(SETTINGS, CFBundleIdentifier="com.nearwing.desktop",
                        SUPublicEDKey=base64.b64encode(bytes(range(32))).decode())
        (self.root / "Contents/Info.plist").write_bytes(plistlib.dumps(settings))
        for name, value in LINKS.items():
            path = self.root / "Contents" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.symlink_to(value)
        version = self.root / "Contents" / FRAMEWORK / "Versions/B"
        version.mkdir()
        for name in ("Sparkle", "Autoupdate", "Headers/test.h", "Modules/test", "PrivateHeaders/test.h",
                     "Resources/test", "Updater.app/Contents/test", "XPCServices/test"):
            (version / name).parent.mkdir(parents=True, exist_ok=True)
            (version / name).write_bytes(b"fixture")
        return settings

    def test_update_zip_preserves_only_the_exact_framework_links(self):
        self.add_framework_links()
        subprocess.run(["ditto", "-c", "-k", "--norsrc", "--keepParent", self.root, self.path], check=True)
        verify_archive(self.path, self.root)
        extracted = self.base / "copy"
        subprocess.run(["ditto", "-x", "-k", self.path, extracted], check=True)
        verify_archive(self.path, extracted / self.root.name)
        (extracted / self.root.name / "Contents" / FRAMEWORK / "Versions/B/Sparkle").unlink()
        with self.assertRaises(ValueError):
            tree_manifest(extracted / self.root.name)
        link = self.root / "Contents" / FRAMEWORK / "Versions/Current"
        link.unlink()
        with self.assertRaises(ValueError):
            tree_manifest(self.root)
        link.symlink_to("../../../elsewhere")
        with self.assertRaises(ValueError):
            tree_manifest(self.root)

    def test_framework_links_cannot_be_attached_to_offline_or_development_builds(self):
        settings = self.add_framework_links()
        for info in ({}, dict(settings, NearwingDevelopment=True), dict(settings, SURequireSignedFeed=False),
                     dict(settings, SUFeedURL="https://other.example.test/appcast.xml")):
            (self.root / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            with self.assertRaises(ValueError):
                tree_manifest(self.root)
        self.assertFalse(has_updates({}))

    def test_unsafe_framework_zip_entries_are_rejected_before_extraction(self):
        name = "NearWing.app/Contents/" + FRAMEWORK
        for entry, value in (("Versions/Current", b"../outside"), ("Headers", b"/tmp"),
                             ("Unknown", b"Versions/Current/Unknown")):
            link = ZipInfo(name + "/" + entry)
            link.external_attr = 0o120755 << 16
            with ZipFile(self.path, "w") as archive:
                archive.writestr(link, value)
            with self.assertRaises(ValueError):
                archive_manifest(self.path)
        for path in ("Resources/extra", "versions/CURRENT/extra", "updater.app/Contents/extra"):
            with ZipFile(self.path, "w") as archive:
                archive.writestr(name + "/" + path, b"fixture")
            with self.assertRaises(ValueError):
                archive_manifest(self.path)

    def test_updater_signing_team_rejects_missing_or_development_identity(self):
        with patch("SparklePackage.subprocess.check_output") as describe:
            describe.return_value = b"Signature=adhoc"
            self.assertIsNone(signing_team(self.exe))
            describe.return_value = b"Authority=Developer ID Application: Example\nTeamIdentifier=EXAMPLE"
            self.assertEqual(signing_team(self.exe), b"EXAMPLE")
            for invalid in (b"", b"Authority=Apple Development: Example\nTeamIdentifier=EXAMPLE",
                            b"Authority=Developer ID Application: Example\nTeamIdentifier=not set"):
                describe.return_value = invalid
                with self.assertRaises(ValueError):
                    signing_team(self.exe)

    def test_stable_identity_on_both_channels(self):
        info = {"CFBundleName": "NearWing", "CFBundleDisplayName": "NearWing", "CFBundleExecutable": "NearWing",
                "CFBundleVersion": "72", "CFBundleShortVersionString": "0.18.0"}
        for settings in (info, dict(info, NearwingDevelopment=True)):
            check_product_identity(settings, "NearWing.app")
            for wrong in ("Nearwing.app", "Nearwing-B72-0.18.0.app", "NearWing 2.app"):
                with self.subTest(wrong=wrong), self.assertRaises(SystemExit):
                    check_product_identity(settings, wrong)
            for key in ("CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"):
                for wrong in ("Nearwing", "NearWing B72", "邻翼远程 NearWing"):
                    with self.subTest(key=key, wrong=wrong), self.assertRaises(SystemExit):
                        check_product_identity({**settings, key: wrong}, "NearWing.app")
        for bad_marker in (False, 1, "true"):
            with self.assertRaises(SystemExit):
                check_product_identity(dict(info, NearwingDevelopment=bad_marker), "NearWing.app")

    def test_historical_numbered_archive_remains_verifiable_but_cannot_mix_roots(self):
        root = self.base / "Nearwing-B38-0.17.2.app"
        binary = root / "Contents/MacOS/Nearwing"
        binary.parent.mkdir(parents=True)
        binary.write_bytes(b"legacy fixture")
        binary.chmod(0o755)
        with ZipFile(self.path, "w") as output:
            output.write(binary, binary.relative_to(self.base))
        verify_archive(self.path, root)
        with ZipFile(self.path, "a") as output:
            output.write(self.exe, "NearWing.app/Contents/extra")
        with self.assertRaises(ValueError):
            archive_manifest(self.path)

    def test_same_marketing_version_keeps_both_builds_and_rejects_path_parts(self):
        from BundleArchive import release_tag
        info = {"CFBundleShortVersionString": "0.17.2", "CFBundleVersion": "35"}
        before = release_tag(info)
        info["CFBundleVersion"] = "36"
        self.assertNotEqual(before, release_tag(info))
        self.assertEqual(release_tag(info), "0.17.2-build36")
        for invalid in ["", "../36", "36/other", "36.1", None]:
            info["CFBundleVersion"] = invalid
            with self.assertRaises(ValueError):
                release_tag(info)

    def test_requires_byte_identical_files_and_executable_modes(self):
        with ZipFile(self.path, "w") as output:
            output.write(self.exe, "NearWing.app/Contents/MacOS/NearWing")
        expected = tree_manifest(self.root)
        self.assertEqual(archive_manifest(self.path), expected)
        self.assertEqual(verify_archive(self.path, self.root), hashlib.sha256(self.path.read_bytes()).hexdigest())
        self.exe.chmod(0o644)
        with self.assertRaises(ValueError):
            verify_archive(self.path, self.root)
        self.exe.chmod(0o755)
        self.exe.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            verify_archive(self.path, self.root)

    def test_rejects_links_and_unexpected_paths(self):
        (self.root / "link").symlink_to(self.exe)
        with self.assertRaises(ValueError):
            tree_manifest(self.root)
        for path in ("NearWing.app/../other", "/Contents/unexpected", "notes.txt", "NearWing.app/hidden\\path"):
            with ZipFile(self.path, "w") as output:
                output.writestr(path, b"x")
            with self.assertRaises(ValueError):
                archive_manifest(self.path)

    def test_rejects_case_collisions_on_mac_volumes(self):
        with ZipFile(self.path, "w") as output:
            output.writestr("NearWing.app/Contents/Example", b"x")
            output.writestr("NearWing.app/Contents/example", b"y")
        with self.assertRaises(ValueError):
            archive_manifest(self.path)


    def test_stable_installers_preserve_unrecognized_files_and_changed_checksums(self):
        for name in ("NearWing.zip", "NearWing.dmg"):
            current = self.base / name
            checksum = self.base / (name + ".sha256")
            candidate = self.base / "stage" / name
            candidate.parent.mkdir(exist_ok=True)
            candidate.write_bytes(b"new")
            digest = hashlib.sha256(b"new").hexdigest()
            current.write_bytes(b"old")
            with self.assertRaises(ValueError):
                publish_archive(candidate, current, digest)
            checksum.write_text(f"{digest}  {name}\n")
            with self.assertRaises(ValueError):
                publish_archive(candidate, current, digest)
            self.assertEqual(current.read_bytes(), b"old")
            checksum.write_text(f"{hashlib.sha256(b'old').hexdigest()}  {name}\n")
            publish_archive(candidate, current, digest)
            self.assertEqual(current.read_bytes(), b"new")
            self.assertEqual(checksum.read_text().split(), [digest, name])

    def test_stable_installer_swap_rolls_back_on_checksum_error(self):
        from BundleArchive import exchange
        candidate = self.base / "stage/NearWing.zip"
        candidate.parent.mkdir()
        candidate.write_bytes(b"new")
        self.path.write_bytes(b"old")
        checksum = self.path.with_suffix(".zip.sha256")
        old = f"{hashlib.sha256(b'old').hexdigest()}  {self.path.name}\n"
        checksum.write_text(old)

        def fail_second(left, right):
            if right == checksum:
                raise OSError("simulated checksum write failure")
            exchange(left, right)

        with patch("BundleArchive.exchange", side_effect=fail_second), self.assertRaises(OSError):
            publish_archive(candidate, self.path, hashlib.sha256(b"new").hexdigest())
        self.assertEqual(self.path.read_bytes(), b"old")
        self.assertEqual(checksum.read_text(), old)

    def test_verified_candidate_replaces_only_its_own_app_and_preserves_previous(self):
        info = self.root / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.lingju.fixture"}))
        live = self.base / "dist/NearWing.app"
        live_info = live / "Contents/Info.plist"
        live_info.parent.mkdir(parents=True)
        live_info.write_bytes(info.read_bytes())
        marker = live / "old"
        marker.write_bytes(b"old")
        publish_checked(self.root, live, lambda _: None)
        self.assertEqual((self.root / "old").read_bytes(), b"old")
        self.assertEqual((live / "Contents/MacOS/NearWing").read_bytes(), b"local fixture")
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "other"}))
        with self.assertRaises(ValueError):
            publish_checked(self.root, live, lambda _: None)
        self.assertFalse((live / "old").exists())

    def test_migrate_preview_build_only_in_forward_direction(self):
        candidate = self.root / "Contents/Info.plist"
        candidate.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.nearwing.desktop"}))
        current = self.base / "dist/NearWing.app"
        old = current / "Contents/Info.plist"
        old.parent.mkdir(parents=True)
        old.write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.lingju.settings-preview"}))
        publish_checked(self.root, current, lambda _: None)
        self.assertEqual(plistlib.loads(old.read_bytes())["CFBundleIdentifier"], "com.nearwing.desktop")
        with self.assertRaises(ValueError):
            publish_checked(self.root, current, lambda _: None)

    def test_failure_before_or_after_rename_preserves_the_previous_version(self):
        info = self.root / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.lingju.fixture"}))
        live = self.base / "result/NearWing.app"
        live_info = live / "Contents/Info.plist"
        live_info.parent.mkdir(parents=True)
        live_info.write_bytes(info.read_bytes())
        old = live / "old"
        old.write_bytes(b"old")
        for failure in (self.root, live):
            def check(path):
                if path == failure:
                    raise ValueError("simulated validation failure")
            with self.assertRaises(ValueError):
                publish_checked(self.root, live, check)
            self.assertEqual(old.read_bytes(), b"old")
            self.assertEqual(self.exe.read_bytes(), b"local fixture")

if __name__ == "__main__":
    main()
