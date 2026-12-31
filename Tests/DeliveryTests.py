"""Exercise upgrades with synthetic bundles. No Finder, Trash, or iCloud access."""
import hashlib
from pathlib import Path
import plistlib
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
        self.dist, self.apps, self.cloud = [self.root / d for d in ("dist", "apps", "cloud")]
        for folder in (self.dist, self.apps, self.cloud):
            folder.mkdir()
        for name in ("idle", "validate_bundle", "check_signature", "matches_prior_signing", "trash"):
            mock = patch.object(Deliver, name)
            self.addCleanup(mock.stop)
            mock.start()
        Deliver.trash.side_effect = lambda paths: [p.rename(self.root / (p.parent.name + p.name)) for p in paths]
        self.old = self.bundle(self.apps, 38)
        self.link = self.dist / "最新版"
        self.link.symlink_to(self.old)
        self.new = self.bundle(self.dist, 39)
        self.info = plistlib.loads((self.new / "Contents/Info.plist").read_bytes())
        self.archive = self.dist / "Nearwing-0.17.2-build39-macOS-arm64.zip"
        with ZipFile(self.archive, "w") as z:
            p = self.new / "Contents/Info.plist"
            z.write(p, p.relative_to(self.dist))
        digest = hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.archive.with_suffix(".zip.sha256").write_text(f"{digest}  {self.archive.name}\n")
        self.previous = self.dist / self.archive.name.replace("build39", "build38")
        self.previous.write_bytes(b"prior")
        (self.cloud / self.previous.name).write_bytes(b"prior")

    def bundle(self, parent, number):
        path = parent / f"Nearwing-B{number}-0.17.2.app"
        (path / "Contents").mkdir(parents=True)
        (path / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "com.nearwing.desktop", "CFBundleExecutable": "Nearwing",
            "CFBundleVersion": str(number), "CFBundleShortVersionString": "0.17.2",
            "NearwingDevelopment": True}))
        return path

    def deliver(self):
        Deliver.deliver(self.dist, self.apps, self.cloud, self.info)

    def denied(self):
        with self.assertRaises(ValueError):
            self.deliver()
        Deliver.trash.assert_not_called()
        self.assertTrue(self.old.exists() and self.previous.exists())
        self.assertEqual(self.link.resolve(), self.old.resolve())

    def test_upgrade_twice(self):
        keep = [self.cloud / "profile.lingju", self.dist / "notes.zip", self.apps / "Other.app"]
        for p in keep:
            p.write_bytes(b"keep")
        self.deliver()
        self.deliver()
        self.assertEqual(Deliver.latest(self.dist, self.apps), self.apps / self.new.name)
        self.assertFalse(self.old.exists() or self.new.exists() or self.previous.exists())
        self.assertFalse((self.cloud / self.previous.name).exists())
        self.assertTrue(all(p.read_bytes() == b"keep" for p in keep))
        self.assertEqual((self.cloud / self.archive.name).read_bytes(), self.archive.read_bytes())

    def test_changed_signing_identity_blocks_delivery_before_sync(self):
        Deliver.matches_prior_signing.return_value = False
        self.denied()
        self.assertFalse((self.cloud / self.archive.name).exists())

    def test_checksum(self):
        self.archive.with_suffix(".zip.sha256").write_text("invalid")
        self.denied()

    def test_mismatch(self):
        (self.new / "extra").touch()
        self.denied()

    def test_busy(self):
        Deliver.idle.side_effect = ValueError("in use")
        self.denied()

    def test_newer(self):
        self.bundle(self.apps, 40)
        self.denied()
        with self.assertRaises(ValueError):
            Deliver.latest(self.dist, self.apps)

    def test_cloud_conflict(self):
        (self.cloud / self.archive.name).write_bytes(b"other")
        self.denied()

    def test_unrelated(self):
        (self.old / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "other"}))
        self.denied()

    def test_link(self):
        (self.dist / "Nearwing-B21-0.12.0.app").symlink_to(self.old)
        self.denied()


class SignatureContinuity(unittest.TestCase):
    def test_migrate_only_from_adhoc_and_verify_certificate_rule_on_update(self):
        with patch("Deliver.subprocess.check_output", return_value=b'# designated => cdhash H"ab"'):
            self.assertTrue(Deliver.matches_prior_signing("prior", "candidate"))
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
