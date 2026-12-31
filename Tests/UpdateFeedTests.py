"""Exercise the release gate with isolated fixtures, without a publishing identity."""
import base64
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
from unittest import TestCase, main, skipUnless
from unittest.mock import patch
from zipfile import ZipFile

import UpdateFeed as feed
from UpdateDistribution import SETTINGS

BIN = feed.SPARKLE.resolve() / "bin"


class UpdateFeedTests(TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(temp.name)
        self.info = dict(SETTINGS, CFBundleName="NearWing", CFBundleDisplayName="NearWing", CFBundlePackageType="APPL",
                         CFBundleIdentifier="com.nearwing.desktop", CFBundleExecutable="NearWing",
                         CFBundleShortVersionString="0.18.0", CFBundleVersion="72", LSMinimumSystemVersion="14.0",
                         SUPublicEDKey=base64.b64encode(os.urandom(32)).decode())
        self.app = feed.RELEASE / "NearWing.app"
        self.plist = self.app / "Contents/Info.plist"
        self.plist.parent.mkdir(parents=True)
        Path("App").mkdir()
        Path("App/Info.plist").write_bytes(plistlib.dumps(self.info))
        self.archive = feed.RELEASE / "NearWing.zip"
        self.checksum = self.archive.with_suffix(".zip.sha256")
        self.output = feed.RELEASE / "appcast.xml"
        self.output.write_bytes(b"previous")
        self.package()

    def package(self):
        self.plist.write_bytes(plistlib.dumps(self.info))
        with ZipFile(self.archive, "w") as z:
            z.write(self.plist, "NearWing.app/Contents/Info.plist")
            z.writestr("NearWing.app/Contents/MacOS/NearWing", b"fixture")
        binary = self.app / "Contents/MacOS/NearWing"
        binary.parent.mkdir(exist_ok=True)
        binary.write_bytes(b"fixture")
        self.checksum.write_text(hashlib.sha256(self.archive.read_bytes()).hexdigest() + "  " + self.archive.name)

    def test_rejects_private_or_unsigned_channel_before_key_lookup(self):
        for change in (dict(NearwingDevelopment=True), dict(SUFeedURL="https://other.example.test/feed"),
                       dict(SURequireSignedFeed=False), dict(SURequireFeedBundleIdentifier=False),
                       dict(SUVerifyUpdateBeforeExtraction=False), dict(CFBundleVersion="71")):
            with self.subTest(change=change), patch.object(feed, "tool") as run:
                self.plist.write_bytes(plistlib.dumps(dict(self.info, **change)))
                with self.assertRaises(ValueError):
                    feed.generate()
                run.assert_not_called()
                self.assertEqual(self.output.read_bytes(), b"previous")

    def test_modified_app_or_checksum_cannot_replace_feed(self):
        with patch.object(feed, "tool") as run:
            self.checksum.write_text("changed")
            with self.assertRaisesRegex(ValueError, "checksum"):
                feed.generate()
            self.package()
            (self.app / "Contents/MacOS/NearWing").write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "differ"):
                feed.generate()
            run.assert_not_called()
            self.assertEqual(self.output.read_bytes(), b"previous")

    def test_ad_hoc_or_unnotarized_zip_never_reaches_signing(self):
        with patch.object(feed, "signing_team", return_value=None), patch.object(feed, "prepare") as prepare:
            with self.assertRaisesRegex(ValueError, "Developer ID"):
                feed.generate()
            prepare.assert_not_called()
        with patch.object(feed, "signing_team", return_value=b"EXAMPLE123"), \
                patch.object(feed, "tool", side_effect=[b"", b"", ValueError("stapler")]) as run:
            with self.assertRaisesRegex(ValueError, "stapler"):
                feed.check_distribution(self.app)
            self.assertIn(self.app / "Contents/Helpers/lingju-transport", run.call_args_list[1].args)
            # A literal requirement passed to codesign must start with "=".
            requirement = run.call_args_list[0].args[-2]
            self.assertIn("EXAMPLE123", requirement)
            subprocess.run(["/usr/bin/csreq", "-r", requirement, "-t"], capture_output=True, check=True)
            self.assertIn("validate", run.call_args_list[-1].args)
            self.assertEqual(self.output.read_bytes(), b"previous")

    def test_key_mismatch_stops_before_signing(self):
        real_tool = feed.tool

        def mock_key(program, *args):
            return real_tool(program, *args) if program == "/usr/bin/ditto" else b"wrong"

        with patch.object(feed, "check_distribution"), patch.object(feed, "prepare"), \
                patch.object(feed, "validate_bundle"), patch.object(feed, "tool", side_effect=mock_key) as run:
            with self.assertRaisesRegex(ValueError, "signing key"):
                feed.generate()
            self.assertEqual(run.call_args_list[-1].args,
                             (feed.SPARKLE / "bin/generate_keys", "--account", feed.KEY_ACCOUNT, "-p"))
            self.assertEqual(self.output.read_bytes(), b"previous")

    @skipUnless((BIN / "generate_appcast").is_file(), "Run make sparkle first for the integration case")
    def test_sparkle_signs_only_current_archive_and_rejects_tampering(self):
        # Use a fresh in-memory key and isolate Sparkle's extraction cache.
        keys = subprocess.check_output(["xcrun", "swift", "-e",
            "import CryptoKit; import Foundation; let k = Curve25519.Signing.PrivateKey(); "
            "FileHandle.standardOutput.write(k.rawRepresentation + k.publicKey.rawRepresentation)"])
        self.assertEqual(len(keys), 64)
        self.info["SUPublicEDKey"] = base64.b64encode(keys[32:]).decode()
        self.package()
        original_tool = feed.tool
        unrelated = feed.RELEASE / "other.zip"
        unrelated.write_bytes(b"leave intact")

        def sign_locally(program, *args):
            if program == "/usr/bin/ditto":
                return original_tool(program, *args)
            self.assertEqual(args[:2], ("--account", feed.KEY_ACCOUNT))
            if program.name == "generate_keys":
                self.assertEqual(args[2:], ("-p",))
                return self.info["SUPublicEDKey"].encode()
            self.assertIn(program.name, ("generate_appcast", "sign_update"))
            result = subprocess.run([BIN / program.name, "--ed-key-file", "-", *args[2:]],
                                    env=dict(os.environ, CFFIXED_USER_HOME=os.getcwd()),
                                    capture_output=True, input=base64.b64encode(keys[:32]))
            if result.returncode:
                raise ValueError(f"{program.name} failed")
            return result.stdout

        with patch.object(feed, "check_distribution"), patch.object(feed, "prepare"), \
                patch.object(feed, "validate_bundle"), patch.object(feed, "tool", sign_locally):
            with patch("builtins.print"):
                feed.generate()
            self.assertIn("https://github.com/kingiswenwen/Nearwing/releases/download/v0.18.0-build72/NearWing.zip",
                          self.output.read_text())
            self.assertEqual(unrelated.read_bytes(), b"leave intact")
            for change in (dict(CFBundleIdentifier="different"), dict(CFBundleVersion="73")):
                with self.assertRaisesRegex(ValueError, "mismatch"):
                    feed.check_feed(self.output, self.archive, dict(self.info, **change))
            content = self.archive.read_bytes()
            self.archive.write_bytes(b"X" + content[1:])
            with self.assertRaisesRegex(ValueError, "sign_update failed"):
                feed.check_feed(self.output, self.archive, self.info)
            self.archive.write_bytes(content)
            self.output.write_bytes(self.output.read_bytes().replace(b"NearWing.zip", b"Untrusted.zip"))
            with self.assertRaisesRegex(ValueError, "sign_update failed"):
                feed.check_feed(self.output, self.archive, self.info)


if __name__ == "__main__":
    main()
