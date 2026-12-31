"""Prepare a signed update from the final NearWing ZIP for one explicit channel. Never upload."""
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

from BundleArchive import check_output_directory, release_tag, validate_bundle, verify_archive
from SparklePackage import signing_team
from UpdateDistribution import FEED_URL, KEY_ACCOUNT, SPARKLE, prepare, validate_settings

RELEASE = Path("dist/release")
SP = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
# Apple's Developer ID Application designated requirement (TN3127).
DEVELOPER_ID = ("=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists "
                "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists")


def require(ok, error):
    if not ok:
        raise ValueError(error)


def tool(*args):
    # Keep identity details, signing tool output and local paths out of build logs.
    result = subprocess.run(args, capture_output=True)
    require(result.returncode == 0, f"{Path(args[0]).name} failed. Check signing and notarization.")
    return result.stdout


def check_channel(info, independent):
    validate_settings(info)
    require(type(independent) is bool and ("NearWingDistribution" in info) == independent,
            "Application distribution does not match the requested update channel")


def check_distribution(app, *, stapled=True, independent=False):
    check_channel(plistlib.loads((app / "Contents/Info.plist").read_bytes()), independent)
    targets = (app, app / "Contents/Helpers/lingju-transport")
    if independent:
        # Both Mach-O signatures must be valid ad hoc signatures. Publisher
        # authentication is provided by the mandatory signed Sparkle feed and ZIP.
        for target in targets:
            require(signing_team(target) is None, "Expected ad hoc signatures for GitHub distribution")
            tool("/usr/bin/codesign", "--verify", "--strict", "--deep", target)
        return
    team = signing_team(app)
    require(team and re.fullmatch(rb"[A-Z0-9]{10}", team),
            "A Developer ID Application signature is required for public updates")
    requirement = DEVELOPER_ID + f' and certificate leaf[subject.OU] = "{team.decode()}"'
    for target in targets:
        tool("/usr/bin/codesign", "--verify", "--strict", "--deep", "-R", requirement, target)
    if stapled:
        tool("/usr/bin/xcrun", "stapler", "validate", app)


def download_prefix(info):
    return FEED_URL.removesuffix("latest/download/appcast.xml") + f"download/v{release_tag(info)}/"


def check_feed(path, archive, info):
    signer = SPARKLE / "bin/sign_update"
    tool(signer, "--account", KEY_ACCOUNT, "--verify", path)
    channels = ET.parse(path).getroot().findall("channel")
    require(len(channels) == 1, "Expected one update channel")
    channel = channels[0]
    require([e.text for e in channel.findall(SP + "bundleIdentifier")] == [info["CFBundleIdentifier"]],
            "Feed identifier mismatch")
    items = channel.findall("item")
    require(len(items) == 1, "Expected exactly one current release")
    item = items[0]
    for tag, key in (("version", "CFBundleVersion"), ("shortVersionString", "CFBundleShortVersionString"),
                     ("minimumSystemVersion", "LSMinimumSystemVersion")):
        require([e.text for e in item.findall(SP + tag)] == [info[key]], "Feed version mismatch")
    files = item.findall(".//enclosure")
    require(len(files) == 1, "Expected a single full update")
    record = files[0]
    require(record.get("url") == download_prefix(info) + archive.name
            and record.get("length") == str(archive.stat().st_size), "Feed URL or size mismatch")
    signature = record.get(SP + "edSignature")
    require(signature, "Missing ZIP signature")
    tool(signer, "--account", KEY_ACCOUNT, "--verify", archive, signature)


def generate(*, independent=False):
    app = RELEASE / "NearWing.app"
    require(app.is_dir() and not app.is_symlink() and not RELEASE.is_symlink() and not RELEASE.parent.is_symlink(),
            "Missing or linked public NearWing.app")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    check_output_directory(app, info)
    check_channel(info, independent)
    tag = release_tag(info)
    require(tag == release_tag(plistlib.loads(Path("App/Info.plist").read_bytes())), "Stale release build")
    archive = RELEASE / "NearWing.zip"
    checksum = archive.with_suffix(".zip.sha256")
    for path in (archive, checksum):
        require(path.is_file() and not path.is_symlink(), "Missing or linked release archive/checksum")
    output = RELEASE / "appcast.xml"
    require(not output.is_symlink(), "Refusing a linked update feed")
    digest = verify_archive(archive, app)
    require(checksum.read_text().split() == [digest, archive.name], "Check the final ZIP checksum")

    # generate_appcast may change older files in its input directory. Give it
    # only a snapshot of this verified ZIP, never the actual release folder.
    with tempfile.TemporaryDirectory(dir=RELEASE) as scratch:
        staging = Path(scratch)
        copy = staging / archive.name
        shutil.copyfile(archive, copy)
        require(verify_archive(copy, app) == digest, "Archive changed during staging")
        with tempfile.TemporaryDirectory() as extracted:
            tool("/usr/bin/ditto", "-x", "-k", copy, extracted)
            installed = Path(extracted) / app.name
            require(verify_archive(copy, installed) == digest, "Unexpected extracted contents")
            check_distribution(installed, independent=independent)
            prepare()
            validate_bundle(installed)

        # -p is lookup-only. Never create, replace or export a publishing key.
        key = tool(SPARKLE / "bin/generate_keys", "--account", KEY_ACCOUNT, "-p")
        require(key.strip() == info["SUPublicEDKey"].encode("ascii"), "Wrong update signing key")
        tool(SPARKLE / "bin/generate_appcast", "--account", KEY_ACCOUNT,
             "--maximum-deltas", "0", "--download-url-prefix", download_prefix(info), staging)
        feed = staging / "appcast.xml"
        require(feed.is_file() and not feed.is_symlink(), "Missing generated appcast")
        check_feed(feed, copy, info)
        require(archive.read_bytes() == copy.read_bytes() and verify_archive(archive, app) == digest,
                "Release changed while signing")
        os.replace(feed, output)
    print(f"Verified {output} for v{tag}, {archive.name}, SHA-256 {digest}")


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--github"]):
        raise SystemExit("Use UpdateFeed.py [--github]")
    try:
        generate(independent=sys.argv[1:] == ["--github"])
    except (ValueError, OSError, subprocess.CalledProcessError, ET.ParseError) as error:
        raise SystemExit(str(error)) from None
