"""Sign only a staged private development build with a local Apple Development identity."""
from pathlib import Path
import re
import subprocess
import sys


def sign(path):
    staged = Path(".build/verified")
    app = path if path.suffix == ".app" else path.parents[2]
    if (app.parent != staged or not re.fullmatch(r"Nearwing-B[1-9]\d*-\d+\.\d+\.\d+\.app", app.name)
            or path not in (app, app / "Contents/Helpers/lingju-transport")
            or path.resolve() != path.absolute()):
        raise ValueError("Refusing to sign outside a staged private Nearwing build")
    listing = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True)
    matches = re.findall(r'\) ([0-9A-Fa-f]{40}) "Apple Development:', listing)
    if len(matches) != 1:
        raise ValueError("Expected one valid Apple Development signing identity")
    # Only the public certificate goes into the signature. No key export.
    result = subprocess.run(["codesign", "--force", "--sign", matches[0], "--timestamp=none",
                             "--options", "runtime", path], capture_output=True)
    if result.returncode:
        raise RuntimeError("Apple Development signing failed. Check access in the local login keychain.")
    subprocess.run(["codesign", "--verify", "--strict", "--deep", path], check=True)
    requirement = subprocess.check_output(["codesign", "-d", "-r-", path], stderr=subprocess.STDOUT)
    if b"anchor apple generic" not in requirement or b"cdhash H" in requirement:
        raise ValueError("Expected an Apple certificate requirement independent of the build hash")
    print("Verified Apple Development signature and certificate requirement:", path.name)


if __name__ == "__main__":
    sign(Path(sys.argv[1]))
