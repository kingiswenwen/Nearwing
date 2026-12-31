"""Validate a deployment .env and emit only public Lingju connection settings."""
import argparse
import base64
import ipaddress
import json
import math
import re
from pathlib import Path


def host(value):
    if value.startswith("[") and value.endswith("]") and "%" not in value:
        return "[" + str(ipaddress.IPv6Address(value[1:-1])) + "]"
    if re.fullmatch(r"[0-9.]+", value):
        return str(ipaddress.IPv4Address(value))
    if not 1 <= len(value) <= 253 or not all(
        re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
        for label in value.split(".")
    ):
        raise ValueError
    return value


def profile(path):
    # Only literal KEY=value assignments. Never source or evaluate a user's file.
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        name, sep, value = line.partition("=")
        if not sep or not re.fullmatch(r"RD_[A-Z_]+", name) or name in values:
            raise ValueError
        values[name] = value.strip()
    key = values["RD_PUBLIC_KEY"]
    raw = base64.b64decode(key, validate=True)
    if len(raw) != 32 or not any(raw) or base64.b64encode(raw).decode() != key:
        raise ValueError
    if not re.fullmatch(r"[^\s@]+@sha256:[a-f0-9]{64}", values["RD_IMAGE"]):
        raise ValueError
    if values["RD_FORCE_RELAY"] not in ("Y", "N") or values["RD_NETWORK"] not in ("none", "host"):
        raise ValueError
    for name in ("RD_RELAY_LIMIT", "RD_SESSION_LIMIT", "RD_SLOW_LIMIT", "RD_CPUS"):
        value = float(values.get(name) or values["RD_RELAY_LIMIT"])
        if not math.isfinite(value) or value <= 0:
            raise ValueError
    primary = int(values["RD_ID_PORT"])
    relay = int(values["RD_RELAY_PORT"])
    # hbbs also uses the prior TCP port and both programs listen on port + 2.
    ports = {primary - 1, primary, primary + 2, relay, relay + 2}
    if len(ports) != 5 or min(ports) < 1024 or max(ports) > 65535:
        raise ValueError
    # This template ships the classic OSS image. Its UDP registration
    # protocol has to be selected explicitly by the importing client.
    protocol = values.get("RD_DIRECTORY_PROTOCOL", "rustDeskOSS")
    if protocol not in ("rustDeskOSS", "secureTCP"):
        raise ValueError
    # Leave room for input, protocol overhead and short video bursts.
    kbps = values.get("RD_RELAY_VIDEO_KBPS", "auto")
    budget = min(float(values.get(k) or values["RD_RELAY_LIMIT"])
                 for k in ("RD_RELAY_LIMIT", "RD_SESSION_LIMIT"))
    if budget > 2 ** 20:
        raise ValueError
    ceiling = int(budget * 1024 * 1024 / 1000)
    cap = (int(ceiling * 0.70) // 50) * 50 if kbps == "auto" else int(kbps)
    if not 0 <= cap <= ceiling:
        raise ValueError
    return {"version": 1, "server": {
        **({"relayVideoKbps": cap} if cap else {}),
        **({"directoryProtocol": protocol} if protocol == "rustDeskOSS" else {}),
        "idServer": f"{host(values['RD_ID_HOST'])}:{primary}",
        "relayServer": f"{host(values['RD_RELAY_HOST'])}:{relay}",
        "publicKey": key,
    }}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("env", type=Path)
    args = parser.parse_args()
    try:
        result = profile(args.env)
    except (KeyError, ValueError, OSError):
        parser.error("请核对 .env 中的服务地址、端口、公钥、网络模式、镜像摘要和限速设置。")
    print(json.dumps(result, indent=2))
