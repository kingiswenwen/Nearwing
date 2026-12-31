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

from BundleArchive import check_signature, release_tag, validate_bundle, verify_archive

APP = re.compile(r"Nearwing-B([1-9]\d*)-(\d+\.\d+\.\d+)\.app")
PACKAGE = re.compile(r"Nearwing-\d+\.\d+\.\d+-build([1-9]\d*)-"
                     r"(?:macOS-arm64\.(?:zip|dmg)(?:\.sha256)?|Brand\.zip)")


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def idle():
    for name in ("Nearwing", "Lingju", "lingju-transport"):
        require(subprocess.run(["pgrep", "-x", name], stdout=subprocess.DEVNULL).returncode == 1,
                "Close Nearwing after ending any active session, then retry delivery")


def identify(path):
    match = APP.fullmatch(path.name)
    require(match and not path.is_symlink(), f"Unexpected app path: {path}")
    info = plistlib.loads((path / "Contents/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "com.nearwing.desktop"
            and info.get("CFBundleExecutable") == "Nearwing"
            and info.get("NearwingDevelopment") is True
            and release_tag(info) == f"{match[2]}-build{match[1]}", f"Unrecognized build: {path}")
    check_signature(path)
    return int(match[1])


def matches_prior_signing(old, new):
    # B39 and earlier were ad hoc. From the first certificate-signed
    # installation on, require the previous app's designated requirement.
    raw = subprocess.check_output(["codesign", "-d", "-r-", old], stderr=subprocess.STDOUT)
    rule = next((line.partition(b" => ")[2] for line in raw.splitlines()
                 if line.startswith((b"designated => ", b"# designated => "))), b"")
    if rule.startswith(b'cdhash H"'):
        return True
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
            require(not os.path.lexists(dest), "Destination changed during transfer")
            temp.rename(dest)
    require(not dest.is_symlink() and hashlib.sha256(dest.read_bytes()).hexdigest() == digest,
            "Different ZIP with the same build number. Increment CFBundleVersion")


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
    name = f"Nearwing-B{number}-{info['CFBundleShortVersionString']}.app"
    installed, candidate = apps / name, dist / name
    source = candidate if os.path.lexists(candidate) else installed
    require(identify(source) == number, "Unexpected build")
    validate_bundle(source)
    archive = dist / f"Nearwing-{tag}-macOS-arm64.zip"
    require(not archive.is_symlink(), "Expected a regular ZIP")
    digest = verify_archive(archive, source)
    require(archive.with_suffix(".zip.sha256").read_text().split() == [digest, archive.name],
            "Failed ZIP checksum")
    link = dist / "最新版"
    if os.path.lexists(link):
        require(link.is_symlink() and link.readlink().parent == apps
                and APP.fullmatch(link.readlink().name), "Refusing to overwrite an unrelated shortcut")

    # Only retire our numbered builds and exact copies of locally produced ZIPs.
    obsolete, synced = [], []
    for folder in (apps, dist):
        for path in folder.glob("Nearwing-B*.app"):
            if not APP.fullmatch(path.name):
                continue
            build = identify(path)
            require(build < number or path.name == name, "Cannot downgrade or reuse build number")
            if build < number:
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

    if os.path.lexists(installed):
        require(verify_archive(archive, installed) == digest, "Installed build differs")
        if source == candidate:
            obsolete.append(candidate)
    copy_zip(archive, cloud / archive.name, digest)
    idle()
    if not os.path.lexists(installed):
        candidate.rename(installed)
    require(identify(installed) == number and verify_archive(archive, installed) == digest,
            "Installed bundle changed")
    with tempfile.TemporaryDirectory(dir=dist) as scratch:
        pointer = Path(scratch) / "latest"
        pointer.symlink_to(installed)
        pointer.replace(link)
    idle()
    trash(synced)
    trash(obsolete)
    print("Verified", installed, digest, "retired", len(synced) + len(obsolete))


def latest(dist, apps):
    link = dist / "最新版"
    require(link.is_symlink() and link.readlink().parent == apps, "No verified installation")
    path = link.readlink()
    number = identify(path)
    for other in apps.glob("Nearwing-B*.app"):
        if APP.fullmatch(other.name) and other != path:
            require(identify(other) < number, "A newer installation needs verification")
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
