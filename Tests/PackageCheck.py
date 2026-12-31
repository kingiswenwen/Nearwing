"""Check the whole signed bundle, including Mach-O symbol and debug tables."""
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

from SparklePackage import LINKS, LOAD_PATH, check_framework, has_updates


def require(ok, hint):
    if not ok:
        raise SystemExit(hint)


def check_product_identity(metadata, bundle_name):
    development = metadata.get("NearwingDevelopment", False)
    require(type(development) is bool, "invalid channel")
    build = metadata.get("CFBundleVersion")
    version = metadata.get("CFBundleShortVersionString")
    require(isinstance(build, str) and re.fullmatch(r"[1-9][0-9]*", build), "invalid build")
    require(isinstance(version, str) and re.fullmatch(r"[0-9]+[.][0-9]+[.][0-9]+", version), "invalid version")
    short = f"Nearwing B{build}" if development else "Nearwing"
    full = f"邻翼远程 B{build} · Nearwing {version}" if development else "邻翼远程 Nearwing"
    expected = f"Nearwing-B{build}-{version}.app" if development else "Nearwing.app"
    require(bundle_name == expected and metadata.get("CFBundleName") == short
            and metadata.get("CFBundleDisplayName") == full, "unexpected bundle or display name")


def check_icons(resources, development, build=Path(".build")):
    # Finder and the Dock may select different representations of the app icon.
    expected = build / ("development/Resources" if development else "Nearwing.bundle/Contents/Resources")
    for icon in ("Assets.car", "Nearwing.icns"):
        require((resources / icon).read_bytes() == (expected / icon).read_bytes(),
                "wrong icon for distribution channel")


def check_release_signature(executable):
    # Inspect locally and never print the certificate holder's identity.
    details = subprocess.check_output(["codesign", "-dv", "--verbose=4", executable], stderr=subprocess.STDOUT)
    require(not any(line.startswith((b"Authority=Apple Development:", b"Authority=Mac Developer:"))
                    for line in details.splitlines()), "development certificate in release bundle")


def verify(bundle):
    root = bundle / "Contents"
    app = root / "MacOS/Nearwing"
    helper = root / "Helpers/lingju-transport"
    require(root.is_dir() and not root.is_symlink(), "unexpected Contents path")
    # Reject links before reading metadata or following any file path.
    entries = list(root.rglob("*"))
    links = {p.relative_to(root).as_posix(): os.readlink(p) for p in entries if p.is_symlink()}
    require(not links or (bundle.name == "Nearwing.app" and links == LINKS),
            "unexpected symlink in app bundle")
    metadata = plistlib.loads((root / "Info.plist").read_bytes())
    require(metadata["CFBundleExecutable"] == app.name, "unexpected entry point")
    require(metadata["LSMinimumSystemVersion"] == "14.0", "unexpected deployment target")
    require(metadata["CFBundleIdentifier"] == "com.nearwing.desktop", "unexpected app identity change")
    require(not metadata.get("CFBundleURLTypes") and not metadata.get("UTImportedTypeDeclarations"),
            "unexpected external activation mechanism")
    types = metadata.get("UTExportedTypeDeclarations", [])
    docs = metadata.get("CFBundleDocumentTypes", [])
    require(len(types) == 1 and len(docs) == 1, "expected the .lingju profile type only")
    uti = "local.lingju.server-profile"
    require(types[0]["UTTypeIdentifier"] == uti and types[0]["UTTypeConformsTo"] == ["public.json"]
            and types[0]["UTTypeTagSpecification"] == {"public.filename-extension": ["lingju"]},
            "unexpected server profile type")
    require(docs[0]["CFBundleTypeRole"] == "Viewer" and docs[0]["LSItemContentTypes"] == [uti]
            and "CFBundleTypeExtensions" not in docs[0], "do not claim general JSON files")
    check_product_identity(metadata, bundle.name)
    development = metadata.get("NearwingDevelopment", False)
    updating = has_updates(metadata)
    require(updating == bool(links) == (root / "Frameworks").is_dir(), "wrong updater layout")
    check_icons(root / "Resources", development)
    require(types[0]["UTTypeDescription"] == docs[0]["CFBundleTypeName"] ==
            "邻翼远程 Nearwing 服务器配置", "inconsistent document branding")
    require("邻翼远程" in metadata.get("NSScreenCaptureUsageDescription", ""),
            "missing product name in the capture disclosure")
    require(metadata.get("CFBundleIconFile") == metadata.get("CFBundleIconName") == "Nearwing",
            "macOS app icon registration missing")
    require((root / "Resources/Nearwing.icns").read_bytes().startswith(b"icns"), "bad app icon")
    require((root / "Resources/Assets.car").stat().st_size > 1024, "missing icon catalog")
    for image in ("Nearwing-Wordmark", "Nearwing-Status"):
        vector = (root / ("Resources/" + image + ".svg")).read_text()
        require("<path " in vector and "href=" not in vector and "<script" not in vector,
                "brand art must use local geometry")
    profile = json.loads((root / "Resources/Defaults.json").read_bytes())
    require(not profile.get("server") and not profile.get("deviceName"), "non-empty default identity")
    if int(metadata["CFBundleVersion"]) >= 68:
        require(profile.get("automaticUpdates") is True, "missing automatic update preference")
    require(profile["connection"]["strategy"] == "preferDirect"
            and profile["connection"]["proxy"] == "direct"
            and not profile["connection"]["socks5"], "unexpected network preset")
    require(not any(profile["access"].values()), "unexpected default access")
    require(profile["access"].get("autoClipboard") is False and profile["access"].get("pairedAudio") is False,
            "desktop sharing preferences missing")
    require(profile["display"].get("h264LowLatency") is True, "missing H.264 preference")
    require(profile["display"].get("smoothPlayback") is False, "new profiles must start with immediate presentation")
    peers = json.loads((root / "Resources/PeerDefaults.json").read_bytes())
    require(peers == {"version": 1, "family": "ipv4", "privateOnly": True, "address": "", "remotePort": "", "localPort": "",
                      "testOnly": True, "testMinutes": 5, "input": False, "resolution": "p1080"},
            "unexpected direct mode defaults")
    host = json.loads((root / "Resources/HostDefaults.json").read_bytes())
    require(host == {"version": 1, "mode": "ask", "input": False, "resume": False,
                     "resolution": "automatic", "keepAwake": False,
                     "exchange": {"clipboard": False, "files": False, "audio": False, "autoClipboard": False,
                                  "unattendedAudio": False}}, "incoming access defaults changed")
    require("NSMicrophoneUsageDescription" not in metadata and "NSCameraUsageDescription" not in metadata,
            "unexpected microphone or camera usage declaration")
    require(metadata.get("NSScreenCaptureUsageDescription") and metadata.get("NSAudioCaptureUsageDescription"),
            "missing desktop sharing disclosures")
    require(not metadata.get("LSUIElement") and not metadata.get("LSBackgroundOnly"),
            "sharing must keep a normal visible application")
    require(not (root / "Library/LaunchAgents").exists() and not (root / "Library/LaunchDaemons").exists(),
            "unexpected background services")
    library = Path(".build/sdk-check/libs/hbb_common/src/config.rs").read_text()
    default_key = re.search(r'pub const RS_PUB_KEY[^\n]+?"([^"]+)"', library)
    require(default_key, "check upstream public key declaration")
    forbidden = {
        "old Chinese name": tuple(name.encode(encoding) for name in ("灵聚", "衔光燕", "邻屏")
                                  for encoding in ("utf-8", "utf-16le")),
        "local build path": (b"/Users/", b"/opt/homebrew/", str(Path.home()).encode()),
        "built-in directory": (b"rs-ny.rustdesk.com", b"stun:stun.", b".nip.io:", default_key[1].encode()),
        "test resource": (b"lingju-bridge-smoke", b"id.example.test", b"only-a-test",
                          b"local-fixture", b"synthetic fixture", b"lj_fixture_", b"Only-in-memory-fixture-",
                          b"private.example.test", b"saltForTest", b"HostBridgeSmoke", b"standby.example.test",
                          b"NearwingPeerCheck", b"PeerSmoke", b"mac.example.test", b"NW_LAB",
                          b"OutputProbe", b"LayerReadback", b"LINGJU_SMOOTH_PLAYBACK", b"LJ_TIMELINE", b"LJ_PROBE_WINDOW", b"LINGJU_OUTPUT_PROBE",
                          b"DeliveryMeasurement", b"LJ_PACING_PROBE", b"EntryTrace", b"LJ_PREPARE",
                          b"StandbyRig", b"lingju-standby-smoke", b"LJ_TRIAL_CODEC", b"LJ_TRIAL_WIDTH",
                          b"LJ_COMPLETION", b"LJ_PRIORITY", b"LINGJU_HOST_FRAMES", b"Lingju.fixtureTime"),
    }
    # Only the signed executables, fixed public resources and signature
    # belong in a distributable app. Never package a test or saved profile.
    allowed = {"Info.plist", "MacOS/Nearwing", "Helpers/lingju-transport", "_CodeSignature/CodeResources"}
    allowed.update("Resources/" + name for name in (
        "Defaults.json","HostDefaults.json","PeerDefaults.json", "Nearwing.icns", "Assets.car", "Nearwing-Wordmark.svg", "Nearwing-Status.svg", "LICENCE",
        "LICENSE-libvpx","LICENSE-libaom","LICENSE-libyuv","PATENTS-libvpx","PATENTS-libaom","PATENTS-libyuv"))
    executables = {app, helper}
    if updating:
        files, programs = check_framework(root)
        allowed.update(files)
        executables.update(programs)
    actual = {p.relative_to(root).as_posix() for p in entries if not p.is_symlink() and p.is_file()}
    require(allowed == actual, "unexpected bundle file or missing required resource")
    for path in entries:
        if path.is_symlink() or path.is_dir():
            continue
        require(path.is_file(), "unexpected special file")
        require(path.suffix not in {".mobileprovision", ".p12", ".pem", ".sh", ".scpt", ".command"},
                "unexpected private material or installer")
        require(not (path.stat().st_mode & 0o111) or path in executables, "unexpected executable")
        data = path.read_bytes()
        for kind, markers in forbidden.items():
            require(not any(marker in data for marker in markers), f"{path.name} contains {kind}")
    for executable in (app, helper):
        if not development:
            check_release_signature(executable)
        linked = subprocess.check_output(["otool", "-L", str(executable)], text=True)
        require(not any(lib in linked.lower() for lib in ("flutter", "sciter", "dartvm", "electron", "webkit")),
                "unexpected UI runtime")
        libraries = [p.strip().split(" (compatibility version")[0] for p in linked.splitlines()[1:]]
        use_framework = updating and executable == app
        require((LOAD_PATH in libraries) == use_framework, "unexpected updater linkage")
        require(all(p == LOAD_PATH or p.startswith(("/System/Library/", "/usr/lib/", "@rpath/libswift"))
                    for p in libraries), f"{executable.name} links a non-system library")
        if use_framework:
            commands = subprocess.check_output(["otool", "-l", executable], text=True)
            paths = re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+?) \(offset", commands)
            # swiftc may also emit the system Swift runtime search path.
            framework_paths = [path for path in paths if path != "/usr/lib/swift"]
            require(len(framework_paths) == 1 and framework_paths[0] in
                    ("@executable_path/../Frameworks", "@loader_path/../Frameworks"),
                    "unexpected framework search path")
    short = (2).to_bytes(4, "big")
    for args in ([], ["--host"]):
        for payload in (b"", bytes(4), (8193 if args else 4097).to_bytes(4, "big"), short + b"{}", short + b"{"):
            process = subprocess.run([str(helper), *args], input=payload, capture_output=True, timeout=5, env={})
            require(process.returncode == 0 and not process.stdout and not process.stderr, "invalid IPC handling")
    print("Package check OK: offline viewer and host, bundle bytes, linked runtimes and 10 invalid IPC requests")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
