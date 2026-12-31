"""Build a drag-to-install disk image and inspect it without launching Finder."""
from contextlib import contextmanager
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

from ds_store import DSStore
from mac_alias import Alias

from BundleArchive import check_output_directory, check_signature, release_tag, tree_manifest
from PackageCheck import require, verify


BOUNDS = "{{180, 130}, {680, 404}}"
ART = ".background/Install.tiff"
ICON = "Contents/Resources/Nearwing.icns"


def run(*args):
    return subprocess.run(args, stdout=subprocess.PIPE, check=True, timeout=120).stdout


@contextmanager
def mounted(image, readonly):
    # Keep the mount point outside the directory that will be recursively
    # cleaned. Only unmount the image that we just attached.
    folder = Path(tempfile.mkdtemp(prefix="image-", dir=".build")).resolve()
    try:
        result = run("/usr/bin/hdiutil", "attach", image, "-mountpoint", folder,
                     "-readonly" if readonly else "-readwrite", "-owners", "off",
                     "-nobrowse", "-noautoopen", "-plist")
        entities = plistlib.loads(result)["system-entities"]
        require([e["mount-point"] for e in entities if e.get("mount-point")] == [str(folder)]
                and folder.is_mount(), "unexpected disk image mount")
        if readonly:
            require(os.statvfs(folder).f_flag & os.ST_RDONLY, "image must be inspected read-only")
        yield folder
    finally:
        if folder.is_mount():
            run("/usr/bin/hdiutil", "detach", folder)
        if folder.exists() and not folder.is_mount():
            folder.rmdir()


def layout(root, positions):
    image_alias = Alias.for_file(str(root / ART))
    # Finder must resolve the background relative to the recipient's disk
    # image, with no user-specific path from the build machine.
    image_alias.volume.posix_path = b"/Volumes/Nearwing"
    with DSStore.open(str(root / ".DS_Store"), "w+") as db:
        db["."]["bwsp"] = {
            "ShowStatusBar": False, "ShowToolbar": False, "ShowSidebar": False,
            "ShowPathbar": False, "ShowTabView": False, "ContainerShowSidebar": False,
            "WindowBounds": BOUNDS,
        }
        db["."]["icvp"] = {
            "viewOptionsVersion": 1, "arrangeBy": "none", "backgroundType": 2,
            "backgroundImageAlias": image_alias.to_bytes(), "showIconPreview": True,
            "iconSize": 112.0, "textSize": 14.0, "labelOnBottom": True, "showItemInfo": False,
            "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
            "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        }
        db["."]["vSrn"] = (b"long", 1)
        db["."]["vstl"] = (b"type", b"icnv")
        for item, pos in positions.items():
            db[item]["Iloc"] = pos


def check_layout(root, art, icon, positions):
    required = {*positions, ".background", ".VolumeIcon.icns", ".DS_Store", ".metadata_never_index"}
    system = {".Trashes", ".fseventsd", ".Spotlight-V100", ".TemporaryItems", ".DocumentRevisions-V100"}
    names = {item.name for item in root.iterdir()}
    require(required <= names <= required | system, "unexpected disk image contents")
    require(not any((root / n).is_symlink() for n in names - {"Applications"}), "unexpected link")
    require(os.readlink(root / "Applications") == "/Applications", "wrong Applications alias")
    require(list((root / ".background").iterdir()) == [root / ART]
            and not (root / ART).is_symlink() and (root / ART).read_bytes() == art, "bad background")
    require((root / ".VolumeIcon.icns").read_bytes() == icon, "bad volume icon")
    raw = (root / ".DS_Store").read_bytes()
    for path in ("/Users/", str(Path.home()), str(Path(".build").resolve())):
        require(not any(path.encode(codec) in raw for codec in ("utf-8", "utf-16-be", "utf-16-le")),
                "private path in Finder settings")
    with DSStore.open(str(root / ".DS_Store"), "r") as db:
        require(db["."]["bwsp"]["WindowBounds"] == BOUNDS, "wrong window size")
        require(db["."]["vstl"] == (b"type", b"icnv"), "Finder is not in icon view")
        prefs = db["."]["icvp"]
        require(prefs["backgroundType"] == 2 and prefs["arrangeBy"] == "none", "bad icon view")
        alias = Alias.from_bytes(prefs["backgroundImageAlias"])
        require(alias.volume.posix_path == "/Volumes/Nearwing"
                and alias.target.posix_path == "/" + ART, "bad image alias")
        for item, pos in positions.items():
            require(db[item]["Iloc"] == pos, "incorrect icon placement")


def build(app, artwork):
    check_output_directory(app)
    check_signature(app)
    verify(app)
    expected = tree_manifest(app)
    positions = {app.name: (174, 209), "Applications": (506, 209)}
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    version = release_tag(info)
    for program in ("MacOS/Nearwing", "Helpers/lingju-transport"):
        require(run("/usr/bin/lipo", "-archs", app / "Contents" / program).strip() == b"arm64",
                "unexpected architecture")
    final = app.parent / f"Nearwing-{version}-macOS-arm64.dmg"
    with tempfile.TemporaryDirectory(dir=".build") as temp:
        raw = Path(temp).resolve() / "staging.dmg"
        candidate = raw.with_name(final.name)
        run("/usr/bin/hdiutil", "create", "-size", "64m", "-fs", "HFS+", "-volname", "Nearwing", raw)
        with mounted(raw, False) as root:
            (root / ".metadata_never_index").touch()
            (root / ART).parent.mkdir()
            shutil.copyfile(artwork, root / ART)
            shutil.copyfile(app / ICON, root / ".VolumeIcon.icns")
            run("/usr/bin/xcrun", "SetFile", "-a", "C", root)
            run("/usr/bin/ditto", "--norsrc", "--noextattr", "--noacl", app, root / app.name)
            (root / "Applications").symlink_to("/Applications")
            layout(root, positions)
        run("/usr/bin/hdiutil", "convert", raw, "-format", "UDZO", "-imagekey", "zlib-level=9",
            "-o", candidate)
        run("/usr/bin/hdiutil", "verify", candidate)
        with mounted(candidate, True) as root:
            check_layout(root, artwork.read_bytes(), (app / ICON).read_bytes(), positions)
            installed = root / app.name
            require(tree_manifest(installed) == expected, "bundle changed in disk image")
            check_signature(installed)
            # Simulate a recipient's copy in a temporary folder, never /Applications.
            copied = Path(temp) / app.name
            run("/usr/bin/ditto", installed, copied)
            require(tree_manifest(copied) == expected, "drag-to-install copy differs")
            check_signature(copied)
            verify(copied)
        digest = hashlib.sha256(candidate.read_bytes()).hexdigest()
        checksum = candidate.with_suffix(".dmg.sha256")
        checksum.write_text(f"{digest}  {final.name}\n", encoding="ascii")
        os.replace(candidate, final)
        os.replace(checksum, final.with_suffix(".dmg.sha256"))
    print("Verified", final, digest)


if __name__ == "__main__":
    build(Path(sys.argv[1]), Path(sys.argv[2]))
