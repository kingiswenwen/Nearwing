"""Publish a verified NearWing update to the repository that the app checks."""
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

import UpdateFeed as feed
from BundleArchive import bundle_info, check_output_directory, package, release_tag, validate_bundle, verify_archive
from UpdateDistribution import FEED_URL, KEY_ACCOUNT, SPARKLE, prepare, validate_settings

REPO = "kingiswenwen/Nearwing"
# Pin the public key fingerprint across builds, including on a new publishing Mac.
PUBLISHER = "28ce8d3be14f6209961a5ff326057eec828dc90d38ead6437dee5d4d0040849f"
FILES = ("NearWing.zip", "NearWing.zip.sha256", "appcast.xml")
GITHUB_FILES = FILES + ("NearWing.dmg", "NearWing.dmg.sha256")
TAG = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+-build([1-9][0-9]*)")
INSTALL = "下载 **NearWing.zip**，用 NearWing.zip.sha256 核对文件，解压后将 NearWing.app 放入「应用程序」。"
NOTES = """NearWing 适用于 Apple 芯片的 Mac，要求 macOS 14 或更高版本。

{install}

旧版用户请先结束会话并正常退出。请保留原有配置、收藏和钥匙串。请仅在你拥有或获准使用的设备上操作。

以后可选择「NearWing → 检查更新…」。配置服务器并开启自动更新后，软件会在后台检查并下载签名更新，正常退出时安装。旧私测版需先手动换装一次。"""
INDEPENDENT_NOTE = """

**GitHub 独立版**使用本机签名，未使用 Apple Developer ID，未经 Apple 公证。macOS 可能阻止首次打开，升级后也可能需要重新授予录屏、键鼠或钥匙串访问权限。请遵守设备管理策略。应用内更新使用固定的 Sparkle 发布公钥验证更新清单和安装包。"""


def release_notes(tag, independent):
    if not independent:
        return NOTES.format(install=INSTALL)
    url = f"https://github.com/{REPO}/releases/download/{tag}/NearWing.dmg"
    instructions = f"""## [下载 NearWing.dmg]({url})

打开 DMG，把左侧的 NearWing 拖到右侧的「应用程序」文件夹，推出磁盘映像后从「应用程序」打开。可下载 [DMG 校验文件]({url}.sha256) 核对 SHA-256。ZIP 供应用内更新使用，手动安装只需下载 DMG。"""
    return NOTES.format(install=instructions) + INDEPENDENT_NOTE


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read(*args):
    result = subprocess.run(args, capture_output=True, text=True)
    # Avoid exposing account details and tool diagnostics in release logs.
    require(result.returncode == 0, f"{Path(args[0]).name} {args[1]} failed")
    return result.stdout.strip()


def gh(*args):
    return read("gh", "release", *args, "--repo", "github.com/" + REPO)


def api(path):
    return json.loads(read("gh", "api", "--hostname", "github.com", "repos/" + REPO + path))


def source_commit():
    require(read("git", "branch", "--show-current") == "main" and
            not read("git", "status", "--porcelain"), "Commit the release changes on a clean main branch first")
    return read("git", "rev-parse", "HEAD")


def check_remote(commit, tag):
    require(FEED_URL == f"https://github.com/{REPO}/releases/latest/download/appcast.xml",
            "Configured feed and release repository differ")
    repo = api("")
    require(repo["full_name"] == REPO and not repo["private"] and not repo["archived"]
            and repo["permissions"]["push"], "Check GitHub repository and publishing access")
    require(api("/commits/main")["sha"] == commit, "Push this commit to GitHub main first")
    require(not api("/git/matching-refs/tags/" + tag), "This release tag already exists")
    # GitHub can have unpublished drafts. Never replace one, even on a retry.
    releases = json.loads(read("gh", "api", "--hostname", "github.com", "--paginate", "--slurp",
                               f"repos/{REPO}/releases?per_page=100"))
    for page in releases:
        for version in page:
            match = TAG.fullmatch(version["tag_name"])
            if match:
                require(int(match[1]) < int(TAG.fullmatch(tag)[1]), "Use a higher build number")
            elif not version["prerelease"] and not version["draft"]:
                raise ValueError("Review the existing unrecognized public release before publishing")
    if any(not item["draft"] and not item["prerelease"] for page in releases for item in page):
        # Key rotation is disabled in the app. A different key would strand existing clients.
        latest = api("/releases/latest")["tag_name"]
        require(TAG.fullmatch(latest), "Unexpected latest release")
        with tempfile.TemporaryDirectory() as scratch:
            gh("download", latest, "--pattern", "appcast.xml", "--dir", scratch)
            feed.tool(SPARKLE / "bin/sign_update", "--account", KEY_ACCOUNT, "--verify",
                      Path(scratch) / "appcast.xml")


def signing_identity():
    identities = re.findall(r'^\s*\d+\) ([0-9A-Fa-f]{40}) "(Developer ID Application: [^"]+)"',
                            read("security", "find-identity", "-v", "-p", "codesigning"), re.M)
    selected = os.environ.get("NEARWING_SIGN_IDENTITY")
    matches = [key for key, label in identities if not selected or selected in (key, label)]
    require(len(matches) == 1, "One Developer ID Application identity with a private key is required")
    return matches[0]


def update_key():
    prepare()
    try:
        key = feed.tool(SPARKLE / "bin/generate_keys", "--account", KEY_ACCOUNT, "-p").decode().strip()
    except ValueError:
        raise ValueError("No accessible Sparkle signing key. Restore the existing key, or run make update-key for the first release.") from None
    require(key and key == os.environ.get("NEARWING_UPDATE_PUBLIC_KEY", key),
            "Use the existing Sparkle publishing key for this app")
    verify_key(key)
    return key


def verify_key(key):
    public = base64.b64decode(key, validate=True)
    require(len(public) == 32 and hashlib.sha256(public).hexdigest() == PUBLISHER,
            "Wrong publishing key. Restore the original Sparkle signing identity")


def build(identity, key, profile, *, independent=False):
    env = os.environ.copy()
    for name in ("MAKEFLAGS", "MFLAGS", "MAKEOVERRIDES", "GNUMAKEFLAGS", "MAKELEVEL"):
        env.pop(name, None)
    if independent:
        require(not identity and not profile, "Independent releases do not submit to Apple")
        env.pop("NEARWING_SIGN_IDENTITY", None)
        env.pop("NEARWING_UPDATE_PUBLIC_KEY", None)
        env["NEARWING_GITHUB_BUILD"] = "1"
    else:
        env.update(NEARWING_SIGN_IDENTITY=identity, NEARWING_UPDATE_PUBLIC_KEY=key,
                   NEARWING_GITHUB_BUILD="0")
    subprocess.run(["make", "package"], env=env, check=True)
    app = feed.RELEASE / "NearWing.app"
    archive = feed.RELEASE / FILES[0]
    info = bundle_info(app)
    check_output_directory(app, info)
    validate_settings(info)
    require(info["SUPublicEDKey"] == key, "Wrong update key in the built application")
    require(archive.is_file() and not archive.is_symlink(), "Expected a regular release ZIP")
    validate_bundle(app)
    verify_archive(archive, app)
    if independent:
        feed.check_distribution(app, independent=True)
        feed.generate(independent=True)
        # Reuse the signed update payload. The ordinary dmg target would rebuild it.
        subprocess.run(["make", "release-dmg"], env=env, check=True)
        return
    feed.check_distribution(app, stapled=False)
    response = json.loads(read("xcrun", "notarytool", "submit", archive, "--keychain-profile", profile,
                               "--wait", "--no-progress", "--output-format", "json"))
    require(response.get("status") == "Accepted", "Notarization was not accepted. Check notarytool history")
    read("xcrun", "stapler", "staple", app)
    feed.check_distribution(app)
    # Re-archive the stapled bytes without recompiling or re-signing.
    package(app)
    feed.generate()


def snapshot(folder, tag, key, *, independent=False):
    app = feed.RELEASE / "NearWing.app"
    info = bundle_info(app)
    check_output_directory(app, info)
    validate_settings(info)
    feed.check_distribution(app, independent=independent)
    require(tag == "v" + release_tag(info) and info["SUPublicEDKey"] == key,
            "Release version or update key changed")
    for name in (GITHUB_FILES if independent else FILES):
        path = feed.RELEASE / name
        require(path.is_file() and not path.is_symlink(), "Missing or linked release file")
        shutil.copyfile(path, folder / name)
    archive = folder / FILES[0]
    digest = verify_archive(archive, app)
    require((folder / FILES[1]).read_bytes() == f"{digest}  {FILES[0]}\n".encode(),
            "Unexpected checksum contents")
    feed.check_feed(folder / FILES[2], archive, info)
    if independent:
        image = folder / "NearWing.dmg"
        checksum = hashlib.sha256(image.read_bytes()).hexdigest()
        require((folder / "NearWing.dmg.sha256").read_bytes() == f"{checksum}  {image.name}\n".encode(),
                "Unexpected disk image checksum")
        subprocess.run(["make", "verify-release-dmg", f"DMG_FILE={image.resolve()}"], check=True)
    return digest


def verify_download(folder, tag, draft, files=FILES):
    details = json.loads(gh("view", tag, "--json", "tagName,isDraft,isPrerelease,assets,targetCommitish"))
    require(details["tagName"] == tag and details["isDraft"] is draft and not details["isPrerelease"],
            "Unexpected GitHub release state")
    require(sorted(item["name"] for item in details["assets"]) == sorted(files), "Unexpected release assets")
    with tempfile.TemporaryDirectory() as scratch:
        gh("download", tag, "--dir", scratch, *[x for name in files for x in ("--pattern", name)])
        for name in files:
            require((Path(scratch) / name).read_bytes() == (folder / name).read_bytes(),
                    f"GitHub download differs: {name}")
    return details


def publish(folder, commit, tag, *, independent=False):
    require(source_commit() == commit, "Local source changed while preparing the release")
    check_remote(commit, tag)
    files = GITHUB_FILES if independent else FILES
    gh("create", tag, "--draft", "--target", commit, "--title", f"NearWing {tag}",
       "--notes", release_notes(tag, independent), *[str(folder / name) for name in files])
    # A failure before edit leaves a draft, never a partial automatic update.
    draft = verify_download(folder, tag, True, files)
    require(draft["targetCommitish"] == commit and api("/commits/main")["sha"] == commit,
            "Draft or GitHub branch changed")
    require(not api("/git/matching-refs/tags/" + tag), "Release tag appeared during upload")
    gh("edit", tag, "--draft=false", "--latest")
    require(api("/releases/latest")["tag_name"] == tag and api("/commits/" + tag)["sha"] == commit,
            "Check the published tag and latest release")
    verify_download(folder, tag, False, files)


def main(action):
    require(os.environ.get("NEARWING_CHANNEL", "release") == "release" and
            os.environ.get("NEARWING_PRIVATE_DEVELOPMENT", "0") == "0", "Private distribution is retired")
    info = plistlib.loads(Path("App/Info.plist").read_bytes())
    tag = "v" + release_tag(info)
    commit = source_commit()
    channel = os.environ.get("NEARWING_DISTRIBUTION", "github")
    require(channel in ("github", "developer-id"), "Select github or developer-id")
    independent = channel == "github"
    identity = profile = None
    if independent:
        require(os.environ.get("NEARWING_SIGN_IDENTITY", "") in ("", "-"),
                "Select developer-id explicitly to use an Apple signing identity")
    else:
        identity = signing_identity()
        profile = os.environ.get("NEARWING_NOTARY_PROFILE", "NearWing")
        try:
            read("xcrun", "notarytool", "history", "--keychain-profile", profile, "--output-format", "json")
        except ValueError:
            raise ValueError("Check the notarytool Keychain profile configured with NEARWING_NOTARY_PROFILE") from None
    key = update_key()
    check_remote(commit, tag)
    print(f"Ready for {REPO} {tag} at {commit} ({channel})", flush=True)
    if action == "check":
        return
    require(action == "publish", "Use check or publish")
    build(identity, key, profile, independent=independent)
    with tempfile.TemporaryDirectory() as scratch:
        folder = Path(scratch)
        digest = snapshot(folder, tag, key, independent=independent)
        publish(folder, commit, tag, independent=independent)
    print(f"Verified https://github.com/{REPO}/releases/tag/{tag} SHA-256 {digest}")


if __name__ == "__main__":
    if sys.argv[1:] not in (["check"], ["publish"]):
        raise SystemExit("Expected check or publish")
    try:
        main(sys.argv[1])
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError, ET.ParseError) as error:
        raise SystemExit(str(error)) from None
