"""Test a real Sparkle upgrade in disposable app bundles on loopback only."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import threading
import time
import uuid
from zipfile import ZipFile

from UpdateDistribution import SETTINGS, SPARKLE

ROOT = Path(__file__).resolve().parents[1]
SDK = ROOT / SPARKLE
APP = "UpgradeProbe"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(*args, data=None, timeout=90):
    return subprocess.run(args, input=data, capture_output=True,
                          timeout=timeout, check=True).stdout


def build(directory):
    executable = directory / APP
    run("xcrun", "swiftc", "-swift-version", "6", "-target", "arm64-apple-macosx14.0",
        "-parse-as-library", "-warnings-as-errors", "-F", SDK, "-framework", "Sparkle",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-D", "NEARWING_SPARKLE", "-D", "NEARWING_UPDATE_SMOKE",
        ROOT / "Sources/LingjuNative/UpdatePolicy.swift", ROOT / "App/NearwingUpdater.swift",
        ROOT / "Tests/UpdateSmoke.swift", "-o", executable)
    return executable


def package(directory, executable, version, identifier, public_key, base_url):
    bundle = directory / (APP + ".app")
    files = bundle / "Contents"
    (files / "MacOS").mkdir(parents=True)
    run("ditto", executable, files / "MacOS" / APP)
    run("ditto", SDK / "Sparkle.framework", files / "Frameworks/Sparkle.framework")
    metadata = {
        **SETTINGS,
        "CFBundleName": APP, "CFBundlePackageType": "APPL", "CFBundleIdentifier": identifier,
        "CFBundleExecutable": APP, "CFBundleVersion": str(version),
        "CFBundleShortVersionString": f"1.{version}", "LSMinimumSystemVersion": "14.0",
        "LSUIElement": True, "SUFeedURL": base_url + "/appcast.xml", "SUPublicEDKey": public_key,
    }
    (files / "Info.plist").write_bytes(plistlib.dumps(metadata))
    run("codesign", "--force", "--sign", "-", bundle)
    run("codesign", "--verify", "--deep", "--strict", bundle)
    return bundle


def updates(directory, bundle, identifier, secret, base_url, scenario):
    archive = directory / "update.zip"
    run("ditto", "-c", "-k", "--keepParent", "--norsrc", bundle, archive)
    # A one-byte edit to the comment preserves a valid ZIP of the same size.
    with ZipFile(archive, "a") as package_zip:
        package_zip.comment = b"fixture-A"
    signer = SDK / "bin/sign_update"
    signature = run(signer, "--ed-key-file", "-", "-p", archive, data=secret).decode().strip()
    feed = directory / "appcast.xml"
    feed.write_text(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><title>Upgrade probe</title><sparkle:bundleIdentifier>{identifier}</sparkle:bundleIdentifier>
<item><title>1.2</title><sparkle:version>2</sparkle:version><sparkle:shortVersionString>1.2</sparkle:shortVersionString>
<enclosure url="{base_url}/update.zip" length="{archive.stat().st_size}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
</item></channel></rss>
""", encoding="utf8")
    run(signer, "--ed-key-file", "-", feed, data=secret)
    xml, payload = feed.read_bytes(), archive.read_bytes()
    if scenario == "invalid-feed":
        require(b"1.2</title>" in xml, "Missing appcast title")
        xml = xml.replace(b"1.2</title>", b"1.3</title>")
    if scenario == "invalid-archive":
        require(payload.endswith(b"fixture-A"), "Missing archive comment")
        payload = payload[:-1] + b"B"
    return {"/appcast.xml": xml, "/update.zip": payload}


@contextmanager
def test_identifier():
    # The defaults daemon and helper process use per-bundle directories, even
    # when the app itself is in a temporary folder. Only retire this run's UUID.
    identifier = "test.nearwing.update.probe" + uuid.uuid4().hex
    cache = Path.home() / "Library/Caches" / identifier
    prefs = Path.home() / "Library/Preferences" / (identifier + ".plist")
    require(not any(p.exists() or p.is_symlink() for p in (cache, prefs)), "Existing test identifier")
    try:
        yield identifier
    finally:
        if prefs.is_file() and not prefs.is_symlink():
            run("/usr/bin/defaults", "delete", identifier)
            if prefs.is_file() and not plistlib.loads(prefs.read_bytes()):
                prefs.unlink()
        if cache.is_dir() and not cache.is_symlink():
            shutil.rmtree(cache)


def launch(bundle, scenario):
    return run(bundle / "Contents/MacOS" / APP, scenario, timeout=45).decode().strip()


def trial(executable, directory, scenario):
    requests = []

    class LocalUpdates(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.append(self.path)
            if self.path not in response:
                self.send_error(404)
                return
            body = response[self.path]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Content-Type", "application/xml" if self.path.endswith("xml") else "application/zip")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    with test_identifier() as identifier, ThreadingHTTPServer(("127.0.0.1", 0), LocalUpdates) as server:
        base_url = "http://127.0.0.1:" + str(server.server_port)
        # Temporary signing seed travels only over anonymous pipes, never via
        # arguments, files, logs or the publisher's Keychain.
        public, secret = run("xcrun", "swift", "-e",
                             "import CryptoKit; import Foundation; let k=Curve25519.Signing.PrivateKey(); "
                             "print(k.publicKey.rawRepresentation.base64EncodedString()); "
                             "print(k.rawRepresentation.base64EncodedString())").splitlines()
        old = package(directory / "installed", executable, 1, identifier, public.decode(), base_url)
        new = package(directory / "later", executable, 2, identifier, public.decode(), base_url)
        response = updates(directory, new, identifier, secret, base_url, scenario)
        del secret
        profile = old.parent / "settings.json"
        sample = b'{"offline":true}'
        profile.write_bytes(sample)
        info = old / "Contents/Info.plist"
        original = info.read_bytes()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = launch(old, scenario)
        finally:
            server.shutdown()
            thread.join()

        print(scenario, result, requests)
        expected_requests = ["/appcast.xml", "/update.zip"]
        if scenario == "valid":
            require(result == "ready", "Update was not staged while the old app ran")
            for _ in range(200):
                if info.exists() and plistlib.loads(info.read_bytes())["CFBundleVersion"] == "2":
                    break
                time.sleep(0.05)
            require(info.read_bytes() == (new / "Contents/Info.plist").read_bytes(), "Update not installed")
            require(launch(old, scenario) == "updated", "New application did not launch")
        else:
            if scenario in ("disabled", "offline", "notify-only"):
                expected_requests = []
                require(result == "idle", "Unexpected updater activity")
            else:
                if scenario == "invalid-feed":
                    expected_requests = ["/appcast.xml"]
                require("SUSparkleErrorDomain.3002" in result, "Expected Sparkle update validation failure")
            require(info.read_bytes() == original, "Unexpected change to installed app")
        require(expected_requests == requests, "Unexpected network requests")
        require(profile.read_bytes() == sample, "Settings changed")
        run("codesign", "--verify", "--deep", "--strict", old)
        print("PASS", scenario, "1 -> 2 on quit, relaunched" if scenario == "valid" else "retained 1")


def main():
    with tempfile.TemporaryDirectory(prefix="UpdateSmoke-") as scratch:
        directory = Path(scratch)
        executable = build(directory)
        for scenario in ("valid", "invalid-feed", "invalid-archive", "disabled", "offline", "notify-only"):
            trial(executable, directory / scenario, scenario)


if __name__ == "__main__":
    main()
