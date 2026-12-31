"""Strict exceptions for the one framework in a Sparkle-enabled release."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

from UpdateDistribution import SPARKLE, validate_settings

FRAMEWORK = "Frameworks/Sparkle.framework"
LOAD_PATH = "@rpath/Sparkle.framework/Versions/B/Sparkle"
LINKS = {f"{FRAMEWORK}/{leaf}": f"Versions/Current/{leaf}" for leaf in (
    "Headers", "Modules", "PrivateHeaders", "Resources", "Sparkle", "Autoupdate", "Updater.app", "XPCServices")}
LINKS[FRAMEWORK + "/Versions/Current"] = "B"
PROGRAMS = {"Versions/B/" + path for path in (
    "Sparkle", "Autoupdate", "Updater.app/Contents/MacOS/Updater",
    "XPCServices/Downloader.xpc/Contents/MacOS/Downloader",
    "XPCServices/Installer.xpc/Contents/MacOS/Installer")}


def has_updates(info):
    if not any(k.startswith("SU") for k in info):
        return False
    validate_settings(info)
    return True


def signing_team(program):
    details = subprocess.check_output(["codesign", "-dv", "--verbose=4", program],
                                      stderr=subprocess.STDOUT).splitlines()
    if b"Signature=adhoc" in details:
        return None
    team = next((line.partition(b"=")[2] for line in details if line.startswith(b"TeamIdentifier=")), None)
    if not team or team == b"not set" or not any(line.startswith(b"Authority=Developer ID Application:")
                                                 for line in details):
        raise ValueError("Expected a Developer ID Application signature")
    return team


def normalized_code(program, destination):
    # Re-signing can resize __LINKEDIT. Normalize signature allocation on
    # disposable copies first, then compare the unsigned Mach-O bytes.
    shutil.copyfile(program, destination)
    subprocess.run(["codesign", "--force", "--sign", "-", "--identifier", "compare", destination],
                   check=True, capture_output=True)
    subprocess.run(["codesign", "--remove-signature", destination], check=True, capture_output=True)
    return destination.read_bytes()


def check_framework(root):
    source = SPARKLE / "Sparkle.framework"
    embedded = root / FRAMEWORK
    license_path = "Resources/LICENSE-Sparkle"
    if (root / license_path).read_bytes() != (SPARKLE / "LICENSE").read_bytes():
        raise ValueError("Unexpected Sparkle license")
    if set((root / "Frameworks").iterdir()) != {embedded} or not embedded.is_dir():
        raise ValueError("Unexpected framework directory")
    # Make the checked-in release pin apply even after a cache modification.
    original = {p.relative_to(source).as_posix(): (hashlib.sha256(p.read_bytes()).hexdigest(),
                                                   bool(p.stat().st_mode & 0o111))
                for p in source.rglob("*") if not p.is_symlink() and p.is_file()}
    digest = hashlib.sha256(json.dumps(original, sort_keys=True).encode()).hexdigest()
    if digest != "76786697396d51e3ab6d98406207f91da693b5fd385659f85f695e9d19800e7b":
        raise ValueError("Unexpected source framework, expected Sparkle 2.11.2")
    # Deliberately exclude links from recursion and validate their raw targets.
    links = {p.relative_to(root).as_posix(): os.readlink(p) for p in embedded.rglob("*") if p.is_symlink()}
    if links != LINKS:
        raise ValueError("Unexpected Sparkle links")
    expected = set(original) | {str(Path(k).relative_to(FRAMEWORK)) for k in LINKS}
    expected.update(str(a) for k in original for a in Path(k).parents if a != Path("."))
    for folder in (source, embedded):
        if {p.relative_to(folder).as_posix() for p in folder.rglob("*")} != expected:
            raise ValueError("Unexpected Sparkle contents")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", embedded], check=True)
    team = signing_team(root / "MacOS/NearWing")
    if signing_team(root / "Helpers/lingju-transport") != team:
        raise ValueError("Mismatched transport signing identity")
    for name, (digest, executable) in original.items():
        path = embedded / name
        if not path.is_file() or executable != bool(path.stat().st_mode & 0o111):
            raise ValueError("Unexpected Sparkle file or mode")
        if name in PROGRAMS and signing_team(path) != team:
            raise ValueError("Mismatched Sparkle signing identity")
        if name.endswith("/_CodeSignature/CodeResources") or hashlib.sha256(path.read_bytes()).hexdigest() == digest:
            continue
        if name not in PROGRAMS:
            raise ValueError("Unexpected Sparkle resource")
        with TemporaryDirectory() as temp:
            if normalized_code(source / name, Path(temp) / "old") != normalized_code(path, Path(temp) / "new"):
                raise ValueError("Unexpected Sparkle executable")
    files = {f"{FRAMEWORK}/{path}" for path in original} | {license_path}
    if (root / "CodeResources").is_file():
        if not team:
            raise ValueError("Unexpected notarization ticket in an ad hoc build")
        subprocess.run(["xcrun", "stapler", "validate", root.parent], check=True, capture_output=True)
        files.add("CodeResources")
    return files, {embedded / program for program in PROGRAMS}
