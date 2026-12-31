"""Exercise upgrades with synthetic bundles. No Finder, Trash, or iCloud access."""
import hashlib
from pathlib import Path
import plistlib
import shutil
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

import Deliver


class Upgrade(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dist, self.apps, self.cloud = [self.root / d for d in ("dist", "apps", "temporary")]
        for folder in (self.dist, self.apps, self.cloud):
            folder.mkdir()
        for name in ("idle", "validate_bundle", "check_signature", "matches_prior_signing", "trash"):
            mock = patch.object(Deliver, name)
            self.addCleanup(mock.stop)
            mock.start()
        Deliver.matches_prior_signing.return_value = True
        Deliver.trash.side_effect = lambda paths: [p.rename(self.root / (p.parent.name + p.name)) for p in paths]
        self.old = self.bundle(self.apps, 71, numbered=True)
        self.installed = self.apps / "NearWing.app"
        self.link = self.dist / "最新版"
        self.link.symlink_to(self.old)
        self.archive = self.dist / "NearWing.zip"
        self.checksum = self.dist / "NearWing.zip.sha256"
        self.stage(72)
        self.previous = self.dist / "Nearwing-0.18.0-build71-macOS-arm64.zip"
        self.previous.write_bytes(b"prior")
        (self.cloud / self.previous.name).write_bytes(b"prior")

    def bundle(self, parent, number, version="0.18.0", numbered=False):
        path = parent / (f"Nearwing-B{number}-{version}.app" if numbered else "NearWing.app")
        executable = "Nearwing" if numbered else "NearWing"
        (path / "Contents/MacOS").mkdir(parents=True)
        (path / "Contents/MacOS" / executable).write_bytes(f"build {number}".encode())
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "com.nearwing.desktop", "CFBundleExecutable": executable,
            "CFBundleName": f"Nearwing B{number}" if numbered else "NearWing",
            "CFBundleDisplayName": f"邻翼远程 B{number} · Nearwing {version}" if numbered else "NearWing",
            "CFBundleVersion": str(number), "CFBundleShortVersionString": version,
            "NearwingDevelopment": True}))
        return path

    def stage(self, number, version="0.18.0"):
        self.new = self.bundle(self.dist, number, version)
        self.info = plistlib.loads((self.new / "Contents/Info.plist").read_bytes())
        with ZipFile(self.archive, "w") as z:
            for p in self.new.rglob("*"):
                if p.is_file():
                    z.write(p, p.relative_to(self.dist))
        digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.checksum.write_text(f"{digest}  {self.archive.name}\n")

    def deliver(self):
        Deliver.deliver(self.dist, self.apps, self.cloud, self.info)

    def denied(self):
        with self.assertRaises(ValueError):
            self.deliver()
        Deliver.trash.assert_not_called()
        self.assertTrue(self.old.exists() and self.previous.exists() and self.new.exists())
        self.assertEqual(self.link.readlink(), self.old)

    def test_upgrade_twice(self):
        keep = [self.cloud / "profile.lingju", self.dist / "notes.zip", self.apps / "Other.app"]
        prior = [self.dist / ("Nearwing-0.18.0-build71-" + suffix) for suffix in
                 ("macOS-arm64.zip.sha256", "macOS-arm64.dmg", "macOS-arm64.dmg.sha256", "Brand.zip")]
        for p in keep + prior:
            p.write_bytes(b"keep")
        self.assertEqual(Deliver.latest(self.dist, self.apps), self.old)
        self.assertEqual(Deliver.identify(self.old), 71)
        self.assertEqual(Deliver.PACKAGE.fullmatch(self.previous.name)[1], "71")
        self.deliver()
        self.deliver()
        self.assertEqual(Deliver.latest(self.dist, self.apps), self.installed)
        self.assertEqual(Deliver.identify(self.installed), 72)
        self.assertFalse(self.old.exists() or self.new.exists() or self.previous.exists())
        self.assertFalse((self.cloud / self.previous.name).exists())
        self.assertFalse(any(p.exists() for p in prior))
        self.assertTrue(all(p.read_bytes() == b"keep" for p in keep))
        self.assertEqual((self.cloud / self.archive.name).read_bytes(), self.archive.read_bytes())
        self.assertTrue(self.checksum.is_file())

    def prepare_next(self):
        self.deliver()
        self.cloud = self.root / "next"
        self.cloud.mkdir()
        self.stage(73, "0.18.1")
        Deliver.trash.reset_mock()
        Deliver.matches_prior_signing.reset_mock()

    def test_stable_name_upgrade_and_repeated_delivery(self):
        self.prepare_next()
        self.deliver()
        Deliver.matches_prior_signing.assert_called_with(self.installed, self.new)
        self.assertEqual(Deliver.latest(self.dist, self.apps), self.installed)
        self.assertEqual(Deliver.identify(self.installed), 73)
        retired = self.root / "distNearWing.app/Contents/Info.plist"
        self.assertEqual(plistlib.loads(retired.read_bytes())["CFBundleVersion"], "72")
        self.assertFalse(self.new.exists())
        self.deliver()
        self.assertEqual(list(self.apps.iterdir()), [self.installed])

    def test_same_build_identical_candidate_keeps_installed_app(self):
        self.deliver()
        original = self.installed.stat().st_ino
        shutil.copytree(self.installed, self.new)
        self.deliver()
        self.assertEqual(self.installed.stat().st_ino, original)
        self.assertFalse(self.new.exists())

    def test_install_verification_failure_restores_both_paths(self):
        verify = Deliver.verify_archive

        def fail_installed(archive, app):
            if app == self.installed:
                raise ValueError("simulated validation failure")
            return verify(archive, app)

        with patch.object(Deliver, "verify_archive", side_effect=fail_installed):
            self.denied()
        self.assertFalse(self.installed.exists())
        self.assertEqual(Deliver.identify(self.new), 72)
        self.assertEqual(Deliver.latest(self.dist, self.apps), self.old)
        self.assertFalse((self.cloud / self.archive.name).exists())

    def test_same_name_verification_failure_rolls_back_atomic_swap(self):
        self.prepare_next()
        original = self.installed.stat().st_ino

        def fail_after_swap(path):
            if path == self.installed and path.stat().st_ino != original:
                raise ValueError("simulated signature failure after swap")

        Deliver.check_signature.side_effect = fail_after_swap
        with self.assertRaisesRegex(ValueError, "after swap"):
            self.deliver()
        self.assertEqual(self.installed.stat().st_ino, original)
        self.assertEqual(Deliver.identify(self.installed), 72)
        self.assertEqual(Deliver.identify(self.new), 73)
        self.assertEqual(Deliver.latest(self.dist, self.apps), self.installed)
        self.assertFalse((self.cloud / self.archive.name).exists())
        Deliver.trash.assert_not_called()

    def test_same_name_changed_identity_preserves_previous_installation(self):
        self.prepare_next()
        Deliver.matches_prior_signing.return_value = False
        with self.assertRaises(ValueError):
            self.deliver()
        Deliver.trash.assert_not_called()
        self.assertEqual(Deliver.identify(self.installed), 72)
        self.assertEqual(Deliver.identify(self.new), 73)
        self.assertFalse((self.cloud / self.archive.name).exists())

    def test_changed_signing_identity_blocks_delivery_before_sync(self):
        Deliver.matches_prior_signing.return_value = False
        self.denied()
        self.assertFalse((self.cloud / self.archive.name).exists())

    def test_checksum(self):
        self.checksum.write_text("invalid")
        self.denied()

    def test_linked_checksum(self):
        original = self.root / "external"
        self.checksum.rename(original)
        self.checksum.symlink_to(original)
        self.denied()

    def test_mismatch(self):
        (self.new / "extra").touch()
        self.denied()

    def test_same_build_with_different_content(self):
        self.bundle(self.apps, 72)
        (self.installed / "extra").touch()
        self.denied()

    def test_wrong_version_in_signed_bundle(self):
        self.info["CFBundleShortVersionString"] = "0.18.1"
        self.denied()

    def test_newer_marketing_version(self):
        self.bundle(self.apps, 70, "0.19.0")
        self.denied()

    def test_busy(self):
        Deliver.idle.side_effect = ValueError("in use")
        self.denied()

    def test_newer(self):
        self.bundle(self.apps, 73)
        self.denied()
        with self.assertRaises(ValueError):
            Deliver.latest(self.dist, self.apps)

    def test_newer_numbered(self):
        self.bundle(self.apps, 73, numbered=True)
        self.denied()
        with self.assertRaises(ValueError):
            Deliver.latest(self.dist, self.apps)

    def test_cloud_conflict(self):
        conflict = self.cloud / self.archive.name
        conflict.write_bytes(b"other")
        self.denied()
        self.assertEqual(conflict.read_bytes(), b"other")

    def test_historical_zip_is_only_retired_if_identical(self):
        conflict = self.cloud / self.previous.name
        conflict.write_bytes(b"other")
        self.denied()
        self.assertEqual(conflict.read_bytes(), b"other")

    def test_unrelated(self):
        (self.old / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "other"}))
        self.denied()

    def test_unknown_stable_destination(self):
        self.installed.mkdir()
        self.denied()

    def test_destination_appearing_after_preflight_is_preserved(self):
        def changed():
            if Deliver.idle.call_count == 2:
                self.installed.mkdir()
                (self.installed / "other").write_bytes(b"keep")

        Deliver.idle.side_effect = changed
        self.denied()
        self.assertEqual((self.installed / "other").read_bytes(), b"keep")

    def test_changed_shortcut_after_swap_prevents_cleanup_and_rolls_back(self):
        self.prepare_next()
        foreign = self.apps / "Other.app"
        foreign.touch()

        def changed():
            if self.installed.exists() and Deliver.identify(self.installed) == 73:
                self.link.rename(self.root / "old-link")
                self.link.symlink_to(foreign)

        Deliver.idle.side_effect = changed
        with self.assertRaisesRegex(ValueError, "Shortcut changed"):
            self.deliver()
        self.assertEqual(self.link.readlink(), foreign)
        self.assertEqual(Deliver.identify(self.installed), 72)
        self.assertEqual(Deliver.identify(self.new), 73)
        Deliver.trash.assert_not_called()

    def test_stable_destination_must_be_private_and_correctly_named(self):
        info = self.bundle(self.apps, 70) / "Contents/Info.plist"
        original = plistlib.loads(info.read_bytes())
        for key, value in (("NearwingDevelopment", False), ("CFBundleIdentifier", "other"),
                           ("CFBundleName", "Nearwing"), ("CFBundleDisplayName", "Nearwing"),
                           ("CFBundleExecutable", "Nearwing")):
            with self.subTest(key=key):
                info.write_bytes(plistlib.dumps({**original, key: value}))
                self.denied()

    def test_old_version_must_match_name(self):
        info = self.old / "Contents/Info.plist"
        values = plistlib.loads(info.read_bytes())
        values["CFBundleVersion"] = "70"
        info.write_bytes(plistlib.dumps(values))
        self.denied()

    def test_link(self):
        (self.dist / "Nearwing-B21-0.12.0.app").symlink_to(self.old)
        self.denied()

    def test_linked_target(self):
        self.installed.symlink_to(self.old)
        self.denied()

    def test_foreign_latest_shortcut(self):
        foreign = self.apps / "Other.app"
        foreign.touch()
        self.link.unlink()
        self.link.symlink_to(foreign)
        with self.assertRaises(ValueError):
            self.deliver()
        with self.assertRaises(ValueError):
            Deliver.latest(self.dist, self.apps)
        self.assertEqual(self.link.readlink(), foreign)
        Deliver.trash.assert_not_called()


class SignatureContinuity(unittest.TestCase):
    def test_migrate_only_from_adhoc_and_verify_certificate_rule_on_update(self):
        with patch("Deliver.subprocess.check_output", return_value=b'# designated => cdhash H"ab"'):
            self.assertTrue(Deliver.matches_prior_signing("Nearwing-B39-0.17.2.app", "candidate"))
            for name in ("Nearwing-B71-0.18.0.app", "NearWing.app"):
                self.assertFalse(Deliver.matches_prior_signing(name, "candidate"))
        with patch("Deliver.subprocess.check_output",
                   return_value=b'designated => identifier "com.nearwing.desktop" and anchor apple generic'):
            with patch("Deliver.subprocess.run") as verify:
                verify.return_value.returncode = 1
                self.assertFalse(Deliver.matches_prior_signing("prior", "candidate"))
                self.assertTrue(verify.call_args.kwargs["input"].startswith(b"identifier"))
                verify.return_value.returncode = 0
                self.assertTrue(Deliver.matches_prior_signing("prior", "candidate"))
        with patch("Deliver.subprocess.check_output", return_value=b"unexpected"):
            self.assertFalse(Deliver.matches_prior_signing("prior", "candidate"))


if __name__ == "__main__":
    unittest.main()
