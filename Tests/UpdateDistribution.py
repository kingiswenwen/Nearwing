"""Fetch a pinned Sparkle binary and embed it only in update-enabled releases."""
import base64
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile


VERSION = "2.11.2"
SPARKLE = Path(".build/sparkle") / VERSION
SOURCE = f"https://github.com/sparkle-project/Sparkle/releases/download/{VERSION}/Sparkle-{VERSION}.tar.xz"
DIGEST = "5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528"
FEED_URL = "https://github.com/kingiswenwen/Nearwing/releases/latest/download/appcast.xml"
KEY_ACCOUNT = "com.nearwing.desktop.updates"
SETTINGS = {
    "SUFeedURL": FEED_URL,
    "SUEnableAutomaticChecks": True, "SUAutomaticallyUpdate": True, "SUScheduledCheckInterval": 21600,
    "SUEnableSystemProfiling": False, "SUShowReleaseNotes": False,
    "SUVerifyUpdateBeforeExtraction": True, "SURequireSignedFeed": True, "SURequireFeedBundleIdentifier": True,
    "SUSignedFeedFailureExpirationInterval": 0, "SUAllowsKeyRotationBeforeExtraction": False,
}


def validate_settings(info):
    if "NearwingDevelopment" in info or info.get("CFBundleIdentifier") != "com.nearwing.desktop":
        raise ValueError("Updates are only available for the release application")
    if "NearWingDistribution" in info and info["NearWingDistribution"] != "github":
        raise ValueError("Unknown update distribution")
    for name, value in SETTINGS.items():
        if type(info.get(name)) is not type(value) or info[name] != value:
            raise ValueError(f"Invalid update setting: {name}")
    if any(k.startswith("SU") and k not in SETTINGS and k != "SUPublicEDKey" for k in info):
        raise ValueError("Unexpected updater settings")
    key = info.get("SUPublicEDKey")
    if not isinstance(key, str) or len(key) != 44:
        raise ValueError("Expected an Ed25519 update verification key")
    raw = base64.b64decode(key, validate=True)
    if len(raw) != 32 or raw == bytes(32) or base64.b64encode(raw).decode() != key:
        raise ValueError("Invalid update verification key")


def run(*args):
    subprocess.run(args, check=True)


def prepare():
    # Verify the archive on every invocation, including builds using the cache.
    SPARKLE.mkdir(parents=True, exist_ok=True)
    if SPARKLE.resolve() != Path.cwd() / SPARKLE:
        raise ValueError("Unexpected Sparkle cache path")
    archive = SPARKLE / "release.tar.xz"
    with tempfile.TemporaryDirectory(dir=SPARKLE) as temp:
        staging = Path(temp)
        if not archive.exists():
            download = staging / "release.tar.xz"
            run("/usr/bin/curl", "--fail", "--silent", "--show-error", "--location", "--retry", "2",
                "--proto", "=https", "--proto-redir", "=https", "--output", download, SOURCE)
            if hashlib.sha256(download.read_bytes()).hexdigest() != DIGEST:
                raise ValueError("Sparkle download checksum mismatch")
            download.rename(archive)
        if archive.is_symlink() or hashlib.sha256(archive.read_bytes()).hexdigest() != DIGEST:
            raise ValueError("Sparkle cache checksum mismatch")
        run("/usr/bin/tar", "-xf", archive, "-C", staging, "./Sparkle.framework", "./LICENSE",
            "./bin/generate_appcast", "./bin/generate_keys", "./bin/sign_update")
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", staging / "Sparkle.framework")
        for name in ("bin", "Sparkle.framework", "LICENSE"):
            target = SPARKLE / name
            if target.is_symlink():
                raise ValueError("Unexpected Sparkle dependency link")
            if target.exists():
                target.rename(staging / ("old-" + name))
            (staging / name).rename(target)
    print("Verified Sparkle", VERSION, DIGEST)


def embed(app, test=False, *, independent=False):
    if app.name != "NearWing.app" or app.parent.parent != Path(".build/verified") or app.resolve() != Path.cwd() / app:
        raise ValueError("Expected a fresh release staging directory")
    contents = app / "Contents"
    plist = contents / "Info.plist"
    info = plistlib.loads(plist.read_bytes())
    if ("NearwingDevelopment" in info or "NearWingDistribution" in info
            or info.get("CFBundleIdentifier") != "com.nearwing.desktop"):
        raise ValueError("Expected fresh public application metadata")
    info.update(SETTINGS)
    signing = os.environ.get("NEARWING_SIGN_IDENTITY") or "-"
    if independent:
        if test or signing != "-":
            raise ValueError("The GitHub channel requires a local signature and a publishing key")
        # An independent build has no Apple publisher identity. Always embed
        # the public key for the account that will sign the archive and feed.
        public = subprocess.check_output(
            [SPARKLE / "bin/generate_keys", "--account", KEY_ACCOUNT, "-p"], text=True)
        info["NearWingDistribution"] = "github"
    elif test:
        if signing != "-":
            raise ValueError("The local update test does not use any signing identities")
        # No private key leaves CryptoKit. This bundle is never distributed.
        public = subprocess.check_output(["xcrun", "swift", "-e",
            "import CryptoKit; import Foundation; "
            "print(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString())"], text=True)
    else:
        if signing == "-":
            raise ValueError("A Developer ID Application signing identity is required")
        from SparklePackage import signing_team
        if not signing_team(contents / "Helpers/lingju-transport"):
            raise ValueError("A Developer ID Application signing identity is required")
        public = os.environ.get("NEARWING_UPDATE_PUBLIC_KEY") or subprocess.check_output(
            [SPARKLE / "bin/generate_keys", "--account", KEY_ACCOUNT, "-p"], text=True)
    info["SUPublicEDKey"] = public.strip()
    validate_settings(info)
    path = contents / "Frameworks/Sparkle.framework"
    if path.parent.exists() or path.parent.is_symlink():
        raise ValueError("Refusing to reuse a framework directory")
    path.parent.mkdir()
    run("/usr/bin/ditto", SPARKLE / "Sparkle.framework", path)
    shutil.copyfile(SPARKLE / "LICENSE", contents / "Resources/LICENSE-Sparkle")
    # Sign from inside out. Keep Sparkle's original entitlements on its helpers.
    version = path / "Versions/B"
    if signing != "-":
        for binary in ("XPCServices/Downloader.xpc", "XPCServices/Installer.xpc", "Autoupdate", "Updater.app"):
            run("/usr/bin/codesign", "--force", "--sign", signing, "--options", "runtime", "--timestamp",
                "--preserve-metadata=entitlements", version / binary)
        run("/usr/bin/codesign", "--force", "--sign", signing, "--options", "runtime", "--timestamp", path)
    run("/usr/bin/codesign", "--verify", "--strict", "--deep", path)
    plist.write_bytes(plistlib.dumps(info, sort_keys=False))


if __name__ == "__main__":
    if sys.argv[1:] == ["prepare"]:
        prepare()
    elif len(sys.argv) == 3 and sys.argv[1] in ("embed", "github-embed", "test-embed"):
        embed(Path(sys.argv[2]), test=sys.argv[1] == "test-embed", independent=sys.argv[1] == "github-embed")
    elif len(sys.argv) == 3 and sys.argv[1] == "test-package":
        from BundleArchive import package
        candidate = Path(sys.argv[2])
        if (candidate.parent.parent != Path(".build/verified") or candidate.name != "NearWing.app"
                or candidate.resolve() != Path.cwd() / candidate):
            raise ValueError("Expected a disposable staged app")
        validate_settings(plistlib.loads((candidate / "Contents/Info.plist").read_bytes()))
        package(candidate)
    else:
        raise SystemExit("Use prepare, embed, github-embed, test-embed or test-package")
