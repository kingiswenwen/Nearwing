"""Package a verified, local arm64 build. No installation, upload or notarization."""
import ctypes
import hashlib
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import unicodedata
from zipfile import ZipFile

from PackageCheck import verify
from SparklePackage import FRAMEWORK, LINKS, has_updates


# A symlink and a regular file containing the same target bytes must never
# compare equal. Only the canonical layout of the release framework is valid.
APP_LINKS = {f"NearWing.app/Contents/{name}": target.encode() for name, target in LINKS.items()}


def link_record(name, data):
    if APP_LINKS.get(name) != data:
        raise ValueError("Unexpected link or target")
    return "symlink", data


def validate_links(manifest, links, read_info):
    if not links:
        return
    if links != APP_LINKS.keys():
        raise ValueError("Incomplete Sparkle links")
    for path in links:
        if path.endswith("/Versions/Current"):
            continue
        target = f"NearWing.app/Contents/{FRAMEWORK}/Versions/B/{PurePosixPath(path).name}"
        if target not in manifest and not any(file.startswith(target + "/") for file in manifest):
            raise ValueError("Missing Sparkle link destination")
    metadata = "NearWing.app/Contents/Info.plist"
    if metadata not in manifest or not has_updates(plistlib.loads(read_info(metadata))):
        raise ValueError("Unexpected Sparkle links in offline application")


def file_record(data, mode):
    return hashlib.sha256(data).hexdigest(), bool(mode & 0o111)


def valid_bundle_name(name):
    return name == "NearWing.app" or bool(re.fullmatch(
        r"Nearwing-B[1-9][0-9]*-[0-9]+[.][0-9]+[.][0-9]+[.]app", name))


def tree_manifest(app):
    if not valid_bundle_name(app.name) or not app.is_dir() or app.is_symlink():
        raise ValueError("Expected the local app bundle")
    manifest = {}
    links = set()
    for child in sorted(app.rglob("*")):
        name = child.relative_to(app.parent).as_posix()
        if child.is_symlink():
            manifest[name] = link_record(name, os.fsencode(os.readlink(child)))
            links.add(name)
            continue
        if child.is_dir():
            continue
        if not child.is_file():
            raise ValueError("Unexpected special file")
        manifest[name] = file_record(child.read_bytes(), child.stat().st_mode)
    validate_links(manifest, links, lambda name: (app.parent / name).read_bytes())
    if not manifest:
        raise ValueError("Empty app")
    return manifest


def archive_manifest(path):
    seen = set()
    links = set()
    reserved = {item.casefold() for item in APP_LINKS}
    bundle_root = None
    manifest = {}
    with ZipFile(path) as archive:
        for entry in archive.infolist():
            item = PurePosixPath(entry.filename)
            normalized = unicodedata.normalize("NFC", entry.filename.rstrip("/")).casefold()
            if bundle_root is None and item.parts:
                bundle_root = item.parts[0]
            if (not item.parts or not valid_bundle_name(item.parts[0]) or item.parts[0] != bundle_root
                    or ".." in item.parts
                    or "\\" in entry.filename or item.as_posix() != entry.filename.rstrip("/")
                    or normalized in seen or entry.orig_filename != entry.filename
                    or any(str(parent) in reserved for parent in PurePosixPath(normalized).parents)):
                raise ValueError("Archive contains an unexpected or duplicate name")
            seen.add(normalized)
            mode = entry.external_attr >> 16
            if stat.S_ISLNK(mode):
                if entry.is_dir() or entry.file_size > 64:
                    raise ValueError("Invalid framework link")
                manifest[item.as_posix()] = link_record(item.as_posix(), archive.read(entry))
                links.add(item.as_posix())
            elif stat.S_IFMT(mode) not in (0, stat.S_IFDIR if entry.is_dir() else stat.S_IFREG):
                raise ValueError("Archive contains an unexpected file type")
            elif not entry.is_dir():
                manifest[item.as_posix()] = file_record(archive.read(entry), mode)
        validate_links(manifest, links, archive.read)
    return manifest


def verify_archive(zip_path, app):
    if archive_manifest(zip_path) != tree_manifest(app):
        raise ValueError("The archive and signed bundle differ")
    return hashlib.sha256(zip_path.read_bytes()).hexdigest()


def check_signature(app):
    subprocess.run(["codesign", "--verify", "--strict", "--deep", str(app)], check=True)


def release_tag(info):
    version = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Unexpected version")
    if not isinstance(build, str) or not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("Unexpected build number")
    return f"{version}-build{build}"


def package(app):
    check_signature(app)
    verify(app)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    release_tag(info)
    for item in ("MacOS/NearWing", "Helpers/lingju-transport"):
        arch = subprocess.check_output(["lipo", "-archs", str(app / "Contents" / item)], text=True).strip()
        if arch != "arm64":
            raise ValueError("Only Apple Silicon packages are supported")
    final = app.parent / "NearWing.zip"
    with tempfile.TemporaryDirectory(dir=".build") as scratch:
        candidate = Path(scratch) / final.name
        subprocess.run(["ditto", "-c", "-k", "--keepParent", "--norsrc",
                        str(app), str(candidate)], check=True)
        digest = verify_archive(candidate, app)
        unpack = Path(scratch) / "verify"
        subprocess.run(["ditto", "-x", "-k", str(candidate), str(unpack)], check=True)
        extracted = unpack / app.name
        if tree_manifest(extracted) != tree_manifest(app):
            raise ValueError("Extracted package differs")
        check_signature(extracted)
        verify(extracted)
        publish_archive(candidate, final, digest)
    print("Verified", final, digest)


def publish_archive(candidate, final, digest):
    """Replace only a matching output pair and restore it if the second write fails."""
    if final.name not in ("NearWing.zip", "NearWing.dmg") or candidate.name != final.name:
        raise ValueError("Unexpected installer name")
    checksum = final.with_name(final.name + ".sha256")
    pending = candidate.with_name(checksum.name)
    pending.write_text(f"{digest}  {final.name}\n", encoding="ascii")
    if os.path.lexists(final) or os.path.lexists(checksum):
        for path in (final, checksum):
            if path.is_symlink() or not path.is_file() or path.name not in os.listdir(path.parent):
                raise ValueError("Unexpected or incomplete previous installer")
        if checksum.read_text().split() != [hashlib.sha256(final.read_bytes()).hexdigest(), final.name]:
            raise ValueError("Previous installer differs from its recorded checksum")
        exchange(candidate, final)
        try:
            exchange(pending, checksum)
        except BaseException:
            exchange(candidate, final)
            raise
    else:
        os.link(candidate, final)
        try:
            os.link(pending, checksum)
        except BaseException:
            if candidate.samefile(final):
                final.unlink()
            raise


def exchange(left, right):
    # Darwin's RENAME_SWAP, from sys/stdio.h. Both trees must be on the
    # same volume. Fail without deleting the existing app on other filesystems.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(left), os.fsencode(right), 0x00000002):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def publish_checked(candidate, current, validate):
    if not valid_bundle_name(candidate.name) or current.name != candidate.name:
        raise ValueError("Unexpected app name")
    if candidate.is_symlink() or current.is_symlink() or current.parent.is_symlink():
        raise ValueError("The app and output directory must not be symlinks")
    validate(candidate)
    current.parent.mkdir(parents=True, exist_ok=True)
    replacing = current.exists()
    if replacing:
        def bundle_id(path):
            return plistlib.loads((path / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
        old, new = bundle_id(current), bundle_id(candidate)
        upgrading_preview = (old, new) == ("local.lingju.settings-preview", "com.nearwing.desktop")
        if current.samefile(candidate) or (old != new and not upgrading_preview):
            raise ValueError("Refusing to replace an unrelated app")
        exchange(candidate, current)
    else:
        os.rename(candidate, current)
    try:
        validate(current)
    except BaseException:
        if replacing:
            exchange(candidate, current)
        else:
            os.rename(current, candidate)
        raise


def validate_bundle(path):
    check_signature(path)
    verify(path)


def bundle_info(app):
    return plistlib.loads((app / "Contents/Info.plist").read_bytes())


def check_output_directory(target, info):
    # Both channels install under the same name. Bind their output roots
    # to the signed channel marker, never to the spelling of the filename.
    if target.name != "NearWing.app" or ("NearwingDevelopment" in info and info["NearwingDevelopment"] is not True):
        raise ValueError("Unexpected application name or development marker")
    expected = Path("dist") if info.get("NearwingDevelopment") else Path("dist/release")
    if target.parent != expected or Path("dist").is_symlink() or expected.is_symlink():
        raise ValueError("Unexpected output directory for this distribution channel")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "publish":
        source, target = Path(sys.argv[2]), Path(sys.argv[3])
        check_output_directory(target, bundle_info(source))
        publish_checked(source, target, validate_bundle)
    elif len(sys.argv) == 2:
        target = Path(sys.argv[1])
        check_output_directory(target, bundle_info(target))
        package(target)
    else:
        raise SystemExit("Expected a local bundle or publish <candidate> <target>")
