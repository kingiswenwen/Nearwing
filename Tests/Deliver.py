"""Explicit development delivery only. Ordinary builds never install or sync."""
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile

from BundleArchive import check_signature, publish_checked, release_tag, validate_bundle, verify_archive

PRODUCT = "NearWing.app"
ARCHIVE = "NearWing.zip"
# Keep the exact historical patterns for migration and cleanup only.
APP = re.compile(r"Nearwing-B([1-9]\d*)-(\d+\.\d+\.\d+)\.app")
PACKAGE = re.compile(r"Nearwing-\d+\.\d+\.\d+-build([1-9]\d*)-"
                     r"(?:macOS-arm64\.(?:zip|dmg)(?:\.sha256)?|Brand\.zip)")


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def entry(path):
    """Track the actual directory entry, including an untrusted symlink."""
    try:
        item = path.lstat()
    except FileNotFoundError:
        return None
    return item.st_dev, item.st_ino


def idle():
    for name in ("NearWing", "Nearwing", "Lingju", "lingju-transport"):
        require(subprocess.run(["pgrep", "-x", name], stdout=subprocess.DEVNULL).returncode == 1,
                "Close NearWing after ending any active session, then retry delivery")


def signed_release(path):
    match = APP.fullmatch(path.name)
    # A case-insensitive volume may resolve NearWing.app to a public Nearwing.app.
    require((match or path.name == PRODUCT) and path.is_dir() and not path.is_symlink()
            and path.name in os.listdir(path.parent), f"Unexpected app path: {path}")
    metadata = path / "Contents/Info.plist"
    require(not metadata.parent.is_symlink() and metadata.is_file() and not metadata.is_symlink(),
            f"Missing or linked metadata: {path}")
    info = plistlib.loads(metadata.read_bytes())
    require(isinstance(info, dict) and info.get("CFBundleIdentifier") == "com.nearwing.desktop"
            and info.get("NearwingDevelopment") is True, f"Unrecognized development app: {path}")
    tag = release_tag(info)
    if match:
        require(info.get("CFBundleExecutable") == "Nearwing" and tag == f"{match[2]}-build{match[1]}",
                f"Unrecognized numbered build: {path}")
    else:
        require(all(info.get(key) == "NearWing" for key in
                    ("CFBundleExecutable", "CFBundleName", "CFBundleDisplayName")), f"Unrecognized build: {path}")
    check_signature(path)
    return int(info["CFBundleVersion"]), info["CFBundleShortVersionString"]


def identify(path):
    return signed_release(path)[0]


def older(previous, current):
    return (previous[0] < current[0]
            and tuple(map(int, previous[1].split("."))) <= tuple(map(int, current[1].split("."))))


def matches_prior_signing(old, new):
    # B39 and earlier were ad hoc. From the first certificate-signed
    # installation on, require the previous app's designated requirement.
    raw = subprocess.check_output(["codesign", "-d", "-r-", old], stderr=subprocess.STDOUT)
    rule = next((line.partition(b" => ")[2] for line in raw.splitlines()
                 if line.startswith((b"designated => ", b"# designated => "))), b"")
    if rule.startswith(b'cdhash H"'):
        numbered = APP.fullmatch(Path(old).name)
        return bool(numbered and int(numbered[1]) < 40)
    if not rule:
        return False
    return subprocess.run(["codesign", "--verify", "--strict", "-R", "-", new],
                          input=rule, capture_output=True).returncode == 0


def copy_zip(source, dest, digest):
    if not os.path.lexists(dest):
        with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
            temp = Path(scratch) / source.name
            shutil.copyfile(source, temp)
            require(hashlib.sha256(temp.read_bytes()).hexdigest() == digest, "ZIP transfer failed")
            # The temporary folder is on the same volume. Never replace a
            # pre-existing entry, even if it appeared during the transfer.
            os.link(temp, dest)
    require(dest.is_file() and not dest.is_symlink() and dest.name in os.listdir(dest.parent)
            and hashlib.sha256(dest.read_bytes()).hexdigest() == digest,
            "Different or unrecognized ZIP in the delivery folder")


def trash(paths):
    if paths:
        subprocess.run(["/usr/bin/trash", "-s", *paths], check=True)
        require(all(not os.path.lexists(p) for p in paths), "Incomplete cleanup. Retry delivery")


def deliver(dist, apps, cloud, info):
    for folder in (dist, apps, cloud):
        require(folder.is_dir() and not folder.is_symlink(), f"Missing or linked directory: {folder}")
    require(len({p.resolve() for p in (dist, apps, cloud)}) == 3, "Overlapping delivery paths")
    idle()
    tag = release_tag(info)
    number = int(info["CFBundleVersion"])
    release = number, info["CFBundleShortVersionString"]
    installed, candidate = apps / PRODUCT, dist / PRODUCT
    existing = entry(installed)
    source = candidate if os.path.lexists(candidate) else installed
    require(signed_release(source) == release, "Unexpected version or build")
    validate_bundle(source)
    archive = dist / ARCHIVE
    checksum = archive.with_suffix(".zip.sha256")
    for path in (archive, checksum):
        require(path.is_file() and not path.is_symlink() and path.name in os.listdir(dist),
                f"Missing or linked package file: {path}")
    digest = verify_archive(archive, source)
    require(checksum.read_text().split() == [digest, archive.name], "Failed ZIP checksum")
    link = dist / "最新版"
    shortcut = entry(link)
    if shortcut is not None:
        require(link.is_symlink() and link.readlink().parent == apps and link.exists()
                and (link.readlink().name == PRODUCT or APP.fullmatch(link.readlink().name)),
                "Refusing to overwrite an unrelated shortcut")

    # Only retire verified installations and exact copies of locally produced ZIPs.
    obsolete, synced = [], []
    replacing = False
    if existing is not None and source == candidate:
        prior = signed_release(installed)
        if prior == release:
            require(verify_archive(archive, installed) == digest, "Installed build differs")
        else:
            require(older(prior, release), "Cannot downgrade or reuse build number")
            require(matches_prior_signing(installed, source),
                    "Signing identity changed. Preserve the installed app and its permissions")
            replacing = True
        # After a swap the old app occupies the staging path. For an
        # identical rebuild, retire the redundant candidate without swapping.
        obsolete.append(candidate)
    for folder in (apps, dist):
        for path in folder.glob("Nearwing-B*.app"):
            if not APP.fullmatch(path.name):
                continue
            require(older(signed_release(path), release), "Cannot downgrade or reuse build number")
            if folder == apps:
                require(matches_prior_signing(path, source),
                        "Signing identity changed. Preserve the installed app and its permissions")
            obsolete.append(path)
    for folder in (dist, cloud):
        for path in folder.iterdir():
            match = PACKAGE.fullmatch(path.name)
            if not match or (folder == cloud and not path.name.endswith("-macOS-arm64.zip")):
                continue
            require(path.is_file() and not path.is_symlink(), "Unexpected package path")
            if int(match[1]) >= number:
                require(path.name.startswith(f"Nearwing-{tag}-"), "Conflicting or newer release")
            elif folder == cloud:
                original = dist / path.name
                require(original.is_file() and not original.is_symlink()
                        and original.read_bytes() == path.read_bytes(), "Unrecognized cloud ZIP")
                synced.append(path)
            else:
                obsolete.append(path)

    retiring = {path: entry(path) for path in obsolete + synced}
    if replacing:
        retiring[candidate] = existing
    destination = cloud / archive.name
    if os.path.lexists(destination):
        copy_zip(archive, destination, digest)

    def validate(path):
        require(signed_release(path) == release and verify_archive(archive, path) == digest,
                "Installed bundle changed")
        if path == candidate:
            require(entry(installed) == existing, "Installation changed during delivery")
            return
        validate_bundle(installed)
        idle()
        require(entry(link) == shortcut, "Shortcut changed during delivery")
        require(all(identity is not None and entry(p) == identity for p, identity in retiring.items()),
                "An item marked for retirement changed during delivery")
        copy_zip(archive, destination, digest)
        with tempfile.TemporaryDirectory(dir=dist) as scratch:
            pointer = Path(scratch) / "latest"
            pointer.symlink_to(installed)
            pointer.replace(link)

    idle()
    if replacing or existing is None:
        # publish_checked atomically exchanges same-name installations and
        # restores the original on any post-install verification failure.
        publish_checked(candidate, installed, validate)
    else:
        validate(installed)
    trash(synced)
    trash(obsolete)
    print("Verified", installed, digest, "retired", len(synced) + len(obsolete))


def latest(dist, apps):
    link = dist / "最新版"
    require(link.is_symlink() and link.readlink().parent == apps, "No verified installation")
    path = link.readlink()
    release = signed_release(path)
    for other in apps.iterdir():
        if other != path and (other.name == PRODUCT or APP.fullmatch(other.name)):
            require(older(signed_release(other), release), "A newer installation needs verification")
    return path


if __name__ == "__main__":
    root, applications = Path.cwd() / "dist", Path.home() / "Applications"
    if sys.argv[1:] == ["latest"]:
        print(latest(root, applications))
    elif sys.argv[1:] == ["deliver"]:
        directory = os.environ.get("NEARWING_ZIP_DIR", "")
        require(Path(directory).is_absolute(), "Set NEARWING_ZIP_DIR to the approved private ZIP folder")
        deliver(root, applications, Path(directory), plistlib.loads(Path("App/Info.plist").read_bytes()))
    else:
        raise SystemExit("Expected deliver or latest")
