"""No live GitHub writes, signing, notarization or private profiles in these tests."""
import base64
import hashlib
import json
import os
from pathlib import Path
import tempfile
from unittest import TestCase, main
from unittest.mock import patch

import PublicRelease as public


class ReleaseTests(TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.commit = "3" * 40
        self.tag = "v0.18.0-build73"
        self.repo = dict(full_name=public.REPO, archived=False, private=False, permissions={"push": True})
        self.files = public.FILES
        for name in public.GITHUB_FILES:
            (self.folder / name).write_text("test " + name)
        self.draft = True
        self.events = []

    def api(self, endpoint):
        if not endpoint:
            return self.repo
        if endpoint.startswith("/commits/"):
            return {"sha": self.commit}
        if endpoint == "/releases/latest":
            return {"tag_name": self.tag}
        if endpoint.startswith("/git/matching-refs/"):
            return []
        self.fail(endpoint)

    def gh(self, command, tag, *args):
        self.assertEqual(tag, self.tag)
        self.events.append(command)
        if command == "create":
            self.assertIn("--draft", args)
            self.assertIn(self.commit, args)
            self.assertEqual(set(args[args.index("--notes")+2:]), {str(self.folder / name) for name in self.files})
        elif command == "view":
            return json.dumps(dict(tagName=tag, isDraft=self.draft, isPrerelease=False,
                                   targetCommitish=self.commit, assets=[dict(name=n) for n in self.files]))
        elif command == "download":
            dest = Path(args[args.index("--dir") + 1])
            for name in self.files:
                self.assertIn(name, args)
                (dest / name).write_text("test " + name)
        elif command == "edit":
            self.assertIn("--draft=false", args)
            self.assertIn("--latest", args)
            self.draft = False
        else:
            self.fail(command)

    def publish(self):
        with patch.object(public, "gh", self.gh), patch.object(public, "api", self.api), \
                patch.object(public, "source_commit", return_value=self.commit), \
                patch.object(public, "read", return_value="[[]]"):
            public.publish(self.folder, self.commit, self.tag)

    def test_first_release_only_publishes_after_roundtrip(self):
        (self.folder / "private.zip").write_text("unrelated")
        self.publish()
        self.assertEqual(self.events, ["create", "view", "download", "edit", "view", "download"])

    def test_changed_or_incomplete_release_stays_a_draft(self):
        for name in public.FILES:
            with self.subTest(name=name):
                (self.folder / name).write_text("changed")
                with self.assertRaisesRegex(ValueError, "download differs"):
                    self.publish()
                self.assertNotIn("edit", self.events)
                (self.folder / name).write_text("test " + name)

    def test_wrong_target_or_extra_asset_never_goes_live(self):
        original = self.gh
        for fault in ("target", "assets"):
            def altered(command, *args):
                result = original(command, *args)
                if command != "view":
                    return result
                view = json.loads(result)
                if fault == "target":
                    view["targetCommitish"] = "other"
                else:
                    view["assets"].append({"name": "other.zip"})
                return json.dumps(view)

            with patch.object(self, "gh", altered), self.assertRaises(ValueError):
                self.publish()
            self.assertNotIn("edit", self.events)

    def test_refuse_same_build_and_downgrades_even_across_marketing_versions(self):
        for tag in [self.tag, "v0.17.0-build74"]:
            records = [[dict(tag_name=tag, draft=True, prerelease=False)]]
            with patch.object(public, "api", self.api), patch.object(public, "read", return_value=json.dumps(records)), \
                    self.assertRaisesRegex(ValueError, "higher build"):
                public.check_remote(self.commit, self.tag)

    def test_private_or_wrong_repository_and_stale_source_stop_before_upload(self):
        for wrong in (dict(private=True), dict(full_name="someone/else"), dict(archived=True),
                      dict(permissions={"push": False})):
            with patch.dict(self.repo, wrong), self.assertRaises(ValueError):
                self.publish()
        self.assertEqual(self.events, [])
        with patch.object(public, "api", self.api), self.assertRaisesRegex(ValueError, "Push"):
            public.check_remote("0" * 40, self.tag)

    def test_existing_feed_must_verify_with_the_same_publishing_key(self):
        history = [[dict(tag_name="v0.18.0-build72", draft=False, prerelease=False)]]
        with patch.object(public, "api", self.api), patch.object(public, "read", return_value=json.dumps(history)), \
                patch.object(public, "gh"), patch.object(public.feed, "tool", side_effect=ValueError("wrong key")), \
                self.assertRaisesRegex(ValueError, "wrong key"):
            public.check_remote(self.commit, self.tag)

    def test_only_developer_id_is_accepted_for_notarization(self):
        developer = '  1) ' + 'A' * 40 + ' "Developer ID Application: Example"'
        personal = '  2) ' + 'B' * 40 + ' "Apple Development: Example"'
        with patch.dict(os.environ, {}, clear=True), patch.object(public, "read", return_value=personal), \
                self.assertRaisesRegex(ValueError, "Developer ID"):
            public.signing_identity()
        with patch.dict(os.environ, {}, clear=True), patch.object(public, "read", return_value=personal + "\n" + developer):
            self.assertEqual(public.signing_identity(), "A" * 40)

    def test_rejected_notarization_cannot_generate_an_update(self):
        with patch.object(public.subprocess, "run"), patch.object(public, "bundle_info", return_value={"SUPublicEDKey": "test"}), \
                patch.object(public, "validate_settings"), patch.object(public, "verify_archive"), \
                patch.object(public, "validate_bundle"), patch.object(Path, "is_file", return_value=True), \
                patch.object(public.feed, "check_distribution"), patch.object(public, "read", return_value='{"status":"Invalid"}'), \
                patch.object(public, "package") as pack, patch.object(public.feed, "generate") as generate, \
                self.assertRaisesRegex(ValueError, "Notarization"):
            public.build("test", "test", "test")
        pack.assert_not_called()
        generate.assert_not_called()

    def test_wrong_key_cannot_establish_a_new_channel(self):
        data = os.urandom(32)
        with patch.object(public, "PUBLISHER", hashlib.sha256(data).hexdigest()):
            public.verify_key(base64.b64encode(data))
            with self.assertRaisesRegex(ValueError, "Wrong publishing"):
                public.verify_key(base64.b64encode(os.urandom(32)))

    def test_github_build_uses_real_key_without_apple_or_notarization(self):
        with patch.object(public.subprocess, "run") as run, \
                patch.object(public, "bundle_info", return_value={"SUPublicEDKey": "key"}), \
                patch.object(public, "validate_settings"), patch.object(public, "verify_archive"), \
                patch.object(public, "validate_bundle"), patch.object(Path, "is_file", return_value=True), \
                patch.object(public.feed, "check_distribution") as validate, patch.object(public, "read") as apple, \
                patch.object(public, "package") as pack, patch.object(public.feed, "generate") as generate:
            public.build(None, "key", None, independent=True)
            self.assertEqual([step.args[0] for step in run.call_args_list],
                             [["make", "package"], ["make", "release-dmg"]])
            env = run.call_args_list[0].kwargs["env"]
            self.assertEqual(env["NEARWING_GITHUB_BUILD"], "1")
            self.assertNotIn("NEARWING_SIGN_IDENTITY", env)
            self.assertNotIn("NEARWING_UPDATE_PUBLIC_KEY", env)
            self.assertTrue(validate.call_args.kwargs["independent"])
            apple.assert_not_called()
            pack.assert_not_called()
            generate.assert_called_once_with(independent=True)

    def test_independent_release_notes_disclose_distribution(self):
        self.files = public.GITHUB_FILES
        with patch.object(public, "gh", wraps=self.gh) as run, patch.object(public, "api", self.api), \
                patch.object(public, "source_commit", return_value=self.commit), \
                patch.object(public, "read", return_value="[[]]"):
            public.publish(self.folder, self.commit, self.tag, independent=True)
        args = run.call_args_list[0].args
        notes = args[args.index("--notes")+1]
        self.assertIn("未经 Apple 公证", notes)
        self.assertIn(f"/releases/download/{self.tag}/NearWing.dmg)", notes)
        self.assertNotIn("下载 **NearWing.zip**", notes)
        self.assertIn("NearWing.zip", public.release_notes(self.tag, False))
        self.assertNotIn("NearWing.dmg", public.release_notes(self.tag, False))
        self.assertEqual(len(self.files), 5)

    def test_github_rechecks_both_dmg_assets_before_publishing(self):
        self.files = public.GITHUB_FILES
        for name in ("NearWing.dmg", "NearWing.dmg.sha256"):
            (self.folder / name).write_text("changed")
            with self.subTest(name=name), patch.object(public, "gh", self.gh), patch.object(public, "api", self.api), \
                    patch.object(public, "source_commit", return_value=self.commit), \
                    patch.object(public, "read", return_value="[[]]"), self.assertRaisesRegex(ValueError, "download differs"):
                public.publish(self.folder, self.commit, self.tag, independent=True)
            self.assertNotIn("edit", self.events)
            (self.folder / name).write_text("test " + name)

    def test_github_snapshot_checks_matching_image_and_receipt(self):
        metadata = dict(SUPublicEDKey="key", CFBundleVersion="73", CFBundleShortVersionString="0.18.0")
        digest = hashlib.sha256((self.folder / "NearWing.dmg").read_bytes()).hexdigest()
        receipt = self.folder / "NearWing.dmg.sha256"
        (self.folder / "NearWing.zip.sha256").write_text("digest  NearWing.zip\n")
        with tempfile.TemporaryDirectory() as tmp, patch.object(public.feed, "RELEASE", self.folder), \
                patch.object(public, "bundle_info", return_value=metadata), patch.object(public, "check_output_directory"), \
                patch.object(public, "validate_settings"), patch.object(public.feed, "check_distribution"), \
                patch.object(public.feed, "check_feed"), patch.object(public, "verify_archive", return_value="digest"), \
                patch.object(public.subprocess, "run") as verify:
            folder = Path(tmp)
            with self.assertRaisesRegex(ValueError, "disk image checksum"):
                public.snapshot(folder, self.tag, "key", independent=True)
            verify.assert_not_called()
            receipt.write_text(f"{digest}  NearWing.dmg\n")
            public.snapshot(folder, self.tag, "key", independent=True)
            verify.assert_called_once_with(["make", "verify-release-dmg",
                                            f"DMG_FILE={folder.resolve() / 'NearWing.dmg'}"], check=True)
            self.assertEqual({p.name for p in folder.iterdir()}, set(public.GITHUB_FILES))
            receipt.unlink()
            with self.assertRaisesRegex(ValueError, "Missing"):
                public.snapshot(folder, self.tag, "key", independent=True)

    def test_check_never_builds_or_publishes(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(public, "read"), \
                patch.object(public, "source_commit", return_value=self.commit), \
                patch.object(public, "signing_identity"), patch.object(public, "update_key"), \
                patch.object(public, "check_remote"), patch.object(public, "build") as build, \
                patch.object(public, "publish") as upload, patch("builtins.print"):
            public.main("check")
        build.assert_not_called()
        upload.assert_not_called()

    def test_private_switch_rejected_before_any_action(self):
        with patch.dict(os.environ, {"NEARWING_PRIVATE_DEVELOPMENT": "1"}), \
                patch.object(public, "read") as run, self.assertRaisesRegex(ValueError, "retired"):
            public.main("publish")
        run.assert_not_called()


if __name__ == "__main__":
    main()
