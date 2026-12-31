"""Only synthetic files in temporary directories. Never touch an installed app."""
import hashlib
import plistlib
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase, main
from zipfile import ZipFile

from BundleArchive import archive_manifest, tree_manifest, verify_archive, publish_checked


class ArchiveTests(TestCase):
    def setUp(self):
        self.scratch = TemporaryDirectory()
        self.base = Path(self.scratch.name)
        self.root = self.base / "Nearwing.app"
        self.exe = self.root / "Contents/MacOS/Nearwing"
        self.exe.parent.mkdir(parents=True)
        self.exe.write_bytes(b"local fixture")
        self.exe.chmod(0o755)
        self.path = self.base / "release.zip"

    def tearDown(self):
        self.scratch.cleanup()

    def test_development_names_and_single_archive_root(self):
        from PackageCheck import check_product_identity
        info = {"CFBundleName": "Nearwing", "CFBundleDisplayName": "邻翼远程 Nearwing",
                "CFBundleVersion": "38", "CFBundleShortVersionString": "0.17.2"}
        check_product_identity(info, "Nearwing.app")
        info.update(NearwingDevelopment=True, CFBundleName="Nearwing B38",
                    CFBundleDisplayName="邻翼远程 B38 · Nearwing 0.17.2")
        name = "Nearwing-B38-0.17.2.app"
        check_product_identity(info, name)
        for wrong in ("Nearwing.app", "Nearwing-B37-0.17.2.app", "Nearwing 2.app"):
            with self.assertRaises(SystemExit):
                check_product_identity(info, wrong)
        with self.assertRaises(SystemExit):
            check_product_identity(dict(info, NearwingDevelopment=False), name)
        with ZipFile(self.path, "w") as output:
            output.write(self.exe, name + "/Contents/MacOS/Nearwing")
        root = self.root.rename(self.base / name)
        verify_archive(self.path, root)
        with ZipFile(self.path, "a") as output:
            output.write(root / "Contents/MacOS/Nearwing",
                         "Nearwing.app/Contents/extra")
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
            output.write(self.exe, "Nearwing.app/Contents/MacOS/Nearwing")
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
        for path in ("Nearwing.app/../other", "/Contents/unexpected", "notes.txt", "Nearwing.app/hidden\\path"):
            with ZipFile(self.path, "w") as output:
                output.writestr(path, b"x")
            with self.assertRaises(ValueError):
                archive_manifest(self.path)

    def test_rejects_case_collisions_on_mac_volumes(self):
        with ZipFile(self.path, "w") as output:
            output.writestr("Nearwing.app/Contents/Example", b"x")
            output.writestr("Nearwing.app/Contents/example", b"y")
        with self.assertRaises(ValueError):
            archive_manifest(self.path)


    def test_verified_candidate_replaces_only_its_own_app_and_preserves_previous(self):
        info = self.root / "Contents/Info.plist"
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.lingju.fixture"}))
        live = self.base / "dist/Nearwing.app"
        live_info = live / "Contents/Info.plist"
        live_info.parent.mkdir(parents=True)
        live_info.write_bytes(info.read_bytes())
        marker = live / "old"
        marker.write_bytes(b"old")
        publish_checked(self.root, live, lambda _: None)
        self.assertEqual((self.root / "old").read_bytes(), b"old")
        self.assertEqual((live / "Contents/MacOS/Nearwing").read_bytes(), b"local fixture")
        info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "other"}))
        with self.assertRaises(ValueError):
            publish_checked(self.root, live, lambda _: None)
        self.assertFalse((live / "old").exists())

    def test_migrate_preview_build_only_in_forward_direction(self):
        candidate = self.root / "Contents/Info.plist"
        candidate.write_bytes(plistlib.dumps({"CFBundleIdentifier": "com.nearwing.desktop"}))
        current = self.base / "dist/Nearwing.app"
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
        live = self.base / "result/Nearwing.app"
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
