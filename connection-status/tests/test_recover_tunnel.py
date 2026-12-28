import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import hosts_fixture  # noqa: F401 — writes the generic hosts.json and sets its env vars

spec = importlib.util.spec_from_file_location("recover_tunnel", Path(__file__).resolve().parents[1] / "recover_tunnel.py")
recover = importlib.util.module_from_spec(spec)
spec.loader.exec_module(recover)

RAW = recover.TUNNELS["build-a"]
MAXY = recover.TUNNELS["linux-b"]
PYTHON = "/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"


def client(*arguments):
    return " ".join([PYTHON, "-u", str(recover.SCRIPT), "client", *arguments])


class OwnTunnelTests(unittest.TestCase):
    def test_config_builds_one_tunnel_per_entry(self):
        self.assertEqual(RAW, recover.Tunnel("build-a", 18376, "127.0.0.1", "a-tunnel", "user@build-a.localhost:18376"))
        self.assertEqual(MAXY, recover.Tunnel("build-a", 28377, "10.0.0.9", "b-tunnel", "user@linux-b.localhost:28377"))

    def test_a_tunnel_started_without_target_host_reaches_loopback(self):
        self.assertTrue(recover.is_ours(client("--host", "build-a", "--port", "18376", "--spares", "3", "--keepalive", "5"), RAW))

    def test_the_second_tunnel_is_told_apart_by_its_target_host(self):
        other = client("--host", "build-a", "--port", "28377", "--target-host", "10.0.0.9", "--spares", "3")
        self.assertTrue(recover.is_ours(other, MAXY))
        self.assertFalse(recover.is_ours(other.replace("10.0.0.9", "10.0.0.10"), MAXY))
        self.assertFalse(recover.is_ours(client("--host", "build-a", "--port", "28377"), MAXY))

    def test_nothing_else_is_taken_for_the_tunnel(self):
        ours = client("--host", "build-a", "--port", "18376")
        for other in (
            ours.replace("18376", "183760"),
            ours.replace("--host build-a", "--host build-a2"),
            ours.replace(" client ", " remote "),
            ours.replace(str(recover.SCRIPT), "/tmp/tunnel.py"),
            "/usr/bin/ssh -N -L 18376:127.0.0.1:8376 build-a",
        ):
            self.assertFalse(recover.is_ours(other, RAW), other)


class HolderTests(unittest.TestCase):
    def test_only_sockets_bound_to_the_port_hold_it(self):
        listing = "\n".join([
            "p2494", "f9", "n127.0.0.1:62486->127.0.0.1:18376",  # Tern's own client socket, connected to the tunnel
            "p31954", "f3", "n127.0.0.1:18376", "f4", "n[::1]:18376",
            "p777", "f5", "n*:18376",
            "p888", "f6", "n127.0.0.1:18377",
        ])
        self.assertEqual(recover.parse_holders(listing, 18376), {31954, 777})

    def test_a_port_nobody_uses_has_no_holder(self):
        self.assertEqual(recover.parse_holders("", 18376), set())


class ExtraTunnelTests(unittest.TestCase):
    EXTRA = recover.ExtraTunnel("live-audio", "build-a", 48376, "10.0.0.9", 48376, "b-live", 1, 5)

    def test_is_ours_extra_requires_matching_host_port_target_host_and_target_port(self):
        ours = client("--host", "build-a", "--port", "48376", "--target-host", "10.0.0.9", "--target", "48376", "--spares", "1")
        self.assertTrue(recover.is_ours_extra(ours, self.EXTRA))
        for other in (
            ours.replace("--target 48376", "--target 8376"),
            ours.replace("--target 48376", ""),
            ours.replace("--port 48376", "--port 48377"),
            ours.replace("--target-host 10.0.0.9", "--target-host 10.0.0.10"),
            ours.replace("--host build-a", "--host build-b"),
            "/usr/bin/nc -ul 48376",
        ):
            self.assertFalse(recover.is_ours_extra(other, self.EXTRA), other)

    def test_ensure_extra_keeps_existing_tunnel_without_ssh_login(self):
        fake_script = Path(__file__)
        ours = " ".join([PYTHON, "-u", str(fake_script), "client",
                         "--host", "build-a", "--port", "48376", "--target-host", "10.0.0.9", "--target", "48376"])
        with mock.patch.object(recover, "holders", return_value={4242}), \
             mock.patch.object(recover, "command_of", return_value=ours), \
             mock.patch.object(recover, "ssh_login") as ssh_mock, \
             mock.patch.object(recover, "start_extra") as start_mock, \
             mock.patch.object(recover, "SCRIPT", fake_script):
            msg = recover.ensure_extra("linux-b", self.EXTRA)
        self.assertIn("已运行", msg)
        self.assertIn("4242", msg)
        ssh_mock.assert_not_called()
        start_mock.assert_not_called()

    def test_ensure_extra_refuses_unknown_port_holder(self):
        with mock.patch.object(recover, "holders", return_value={9999}), \
             mock.patch.object(recover, "command_of", return_value="/usr/bin/other-daemon"), \
             mock.patch.object(recover, "SCRIPT", Path(__file__)):
            with self.assertRaises(recover.Failure) as ctx:
                recover.ensure_extra("linux-b", self.EXTRA)
        self.assertIn("其他程序占用", str(ctx.exception))

    def test_extra_tunnels_config_is_parsed_with_tunnel_defaults(self):
        with tempfile.TemporaryDirectory(prefix="extra-tunnel-cfg-") as tmp:
            cfg = Path(tmp) / "hosts.json"
            data = Path(tmp) / "data"
            data.mkdir()
            cfg.write_text(json.dumps({
                "version": 1,
                "hosts": [{
                    "name": "box",
                    "address": "u@box.localhost:28377",
                    "port": "28377",
                    "tunnel": {
                        "ssh": "jump",
                        "target_host": "10.0.0.9",
                        "target_port": 8376,
                        "files": "box-ssh",
                        "doctor": "u@box.localhost:28377",
                    },
                    "extra_tunnels": [{
                        "name": "live-audio",
                        "port": 48376,
                        "files": "box-live",
                    }],
                }],
            }))
            env = dict(os.environ, CONNECTION_STATUS_CONFIG=str(cfg), CONNECTION_STATUS_DATA=str(data))
            probe = subprocess.run(
                [sys.executable, "-c",
                 "import json, sys; sys.path.insert(0, sys.argv[1]); import recover_tunnel as r; "
                 "print(json.dumps({k: [e._asdict() for e in v] for k, v in r.EXTRA_TUNNELS.items()}))",
                 str(Path(__file__).resolve().parents[1])],
                env=env, capture_output=True, text=True, check=True,
            )
            parsed = json.loads(probe.stdout)
            self.assertEqual(parsed, {
                "box": [{
                    "name": "live-audio",
                    "host": "jump",
                    "port": 48376,
                    "target_host": "10.0.0.9",
                    "target_port": 48376,
                    "files": "box-live",
                    "spares": 1,
                    "keepalive": 5,
                }],
            })


if __name__ == "__main__":
    unittest.main()
