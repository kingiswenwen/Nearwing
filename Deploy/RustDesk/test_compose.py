"""Dry-render only. Never contact the Docker daemon or a real server."""
import base64
import json
import sys
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent
KEY = base64.b64encode(bytes(range(32))).decode("ascii")


def render(**values):
    with tempfile.TemporaryDirectory() as tmp:
        env = Path(tmp) / "test.env"
        params = dict(line.split("=", 1) for line in (ROOT / ".env.example").read_text().splitlines()
                      if line.startswith("RD_"))
        params.update(values)
        env.write_text("".join(f"{k}={v}\n" for k, v in params.items()))
        return subprocess.run(
            ["docker", "compose", "--env-file", str(env), "-f", str(ROOT / "compose.yaml"),
             "config", "--format", "json"], text=True, capture_output=True, check=False,
            env={k: v for k, v in os.environ.items() if not k.startswith("RD_")}
        )


class ServerPlan(unittest.TestCase):
    def test_missing_address_or_key_fails_closed(self):
        self.assertNotEqual(render(RD_PUBLIC_KEY=KEY).returncode, 0)
        self.assertNotEqual(render(RD_RELAY_HOST="relay.example.test").returncode, 0)

    def test_address_and_ports_are_per_installation(self):
        result = render(RD_PUBLIC_KEY=KEY, RD_RELAY_HOST="relay.example.test",
                        RD_ID_PORT="32116", RD_RELAY_PORT="32117")
        self.assertEqual(result.returncode, 0, result.stderr)
        services = json.loads(result.stdout)["services"]
        self.assertEqual(set(services), {"hbbs", "hbbr"})
        self.assertEqual(services["hbbs"]["command"],
                         ["hbbs", "-p", "32116", "-k", "_", "-r", "relay.example.test:32117"])
        self.assertEqual(services["hbbr"]["command"], ["hbbr", "-p", "32117", "-k", KEY])
        self.assertEqual(services["hbbs"]["environment"]["ALWAYS_USE_RELAY"], "N")
        self.assertEqual(services["hbbs"]["environment"]["HOME"], "/data")
        self.assertEqual(services["hbbs"]["environment"]["XDG_CONFIG_HOME"], "/data/.config")
        self.assertNotIn("volumes", services["hbbr"])
        for service in services.values():
            self.assertIn("@sha256:", service["image"])
            self.assertTrue(service["read_only"])
            self.assertNotIn("ports", service)
            self.assertEqual(service["network_mode"], "none")
            self.assertEqual(service["cap_drop"], ["ALL"])

    def test_host_network_is_explicit_and_relay_has_a_budget(self):
        result = render(RD_PUBLIC_KEY=KEY, RD_RELAY_HOST="relay.example.test",
                        RD_NETWORK="host", RD_RELAY_LIMIT="1.25")
        self.assertEqual(result.returncode, 0, result.stderr)
        services = json.loads(result.stdout)["services"]
        for service in services.values():
            self.assertEqual(service["network_mode"], "host")
        for name in ("TOTAL_BANDWIDTH", "SINGLE_BANDWIDTH", "LIMIT_SPEED"):
            self.assertEqual(services["hbbr"]["environment"][name], "1.25")


    def test_client_export_never_embeds_operational_details(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "install.env"
            base = (ROOT / ".env.example").read_text().replace("RD_ID_HOST=", "RD_ID_HOST=desk.example.test")
            base = base.replace("RD_RELAY_HOST=", "RD_RELAY_HOST=relay.example.test")
            def export(data):
                path.write_text(data)
                return subprocess.run([sys.executable, str(ROOT / "server_profile.py"), str(path)],
                                      capture_output=True, text=True)
            valid = base.replace("RD_PUBLIC_KEY=", "RD_PUBLIC_KEY=" + KEY)
            result = export(valid)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout), {"version": 1, "server": {
                "idServer": "desk.example.test:21116", "relayServer": "relay.example.test:21117",
                "directoryProtocol": "rustDeskOSS", "relayVideoKbps": 900,
                "publicKey": KEY,
            }})
            strict = export(valid.replace("rustDeskOSS", "secureTCP"))
            self.assertNotIn("directoryProtocol", json.loads(strict.stdout)["server"])
            custom = export(valid.replace("KBPS=auto", "KBPS=700"))
            self.assertEqual(json.loads(custom.stdout)["server"]["relayVideoKbps"], 700)
            uncapped = export(valid.replace("KBPS=auto", "KBPS=0"))
            self.assertNotIn("relayVideoKbps", json.loads(uncapped.stdout)["server"])
            for invalid in [base, valid.replace("rustDeskOSS", "auto"), valid.replace("KBPS=auto", "KBPS=2000"), valid.replace("21117", "21116"),
                            valid.replace("21117", "21118"), valid.replace("21116", "65536"),
                            valid.replace("desk.example.test", "user:password@example.test"),
                            valid.replace(KEY, base64.b64encode(bytes(range(64))).decode()),
                            valid.replace("1.25", "0")]:
                result = export(invalid)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")
                self.assertNotIn(KEY, result.stderr)


if __name__ == "__main__":
    unittest.main()
