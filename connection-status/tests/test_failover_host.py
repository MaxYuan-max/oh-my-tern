"""Unit tests for failover_host.py and command registration in window.luau."""
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

SOURCE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SOURCE))
import failover_host


class FailoverHostTests(unittest.TestCase):
    def _write_config(self, root: Path) -> Path:
        cfg = root / "hosts.json"
        cfg.write_text(json.dumps({
            "version": 1,
            "hosts": [
                {
                    "name": "box-a",
                    "address": "alice@container-xterm-1.example:7709",
                    "alias": "192.0.2.21",
                    "port": "7709",
                    "endpoint": "01" + "a" * 64,
                    "detail": "UDP 7709 直连（跨 VPN）",
                    "failover": {
                        "profile": "box-a",
                        "port": 7709,
                        "snap_script": "~/.local/bin/tern-session-snap",
                        "candidates": [
                            {"label": "xterm-2", "ssh": "ssh://alice@container-xterm-2.example:2222"},
                        ],
                    },
                    "memory": {"ssh": "box-a-ssh", "kind": "container"},
                },
                {
                    "name": "box-b",
                    "address": "alice@box-b.example:8376",
                    "alias": "192.0.2.22",
                    "port": "8376",
                },
            ],
        }), encoding="utf-8")
        return cfg

    def test_host_tag_and_ssh_validation(self):
        self.assertEqual(failover_host.host_tag("dev-container-xterm-2.example.com"), "xterm2")
        self.assertEqual(failover_host.host_tag("dev-host.example.com"), "devhost")
        self.assertEqual(failover_host.validate_ssh_spec("  ssh://alice@host:2222  "), "ssh://alice@host:2222")
        for bad in ("", "   ", "-oProxyCommand=bad", "alice@host extra"):
            with self.assertRaises(ValueError):
                failover_host.validate_ssh_spec(bad)

    def test_lookup_host_requires_failover_config(self):
        with TemporaryDirectory(prefix="tern-failover-cfg-") as directory:
            cfg = self._write_config(Path(directory))
            prev = os.environ.get("CONNECTION_STATUS_CONFIG")
            os.environ["CONNECTION_STATUS_CONFIG"] = str(cfg)
            try:
                meta = failover_host.lookup_host("box-a")
                self.assertEqual(meta["profile"], "box-a")
                self.assertEqual(meta["port"], 7709)
                self.assertEqual(meta["user"], "alice")
                self.assertEqual(meta["ssh_source"], "box-a-ssh")
                with self.assertRaises(ValueError):
                    failover_host.lookup_host("box-b")
                with self.assertRaises(ValueError):
                    failover_host.lookup_host("missing")
            finally:
                if prev is None:
                    os.environ.pop("CONNECTION_STATUS_CONFIG", None)
                else:
                    os.environ["CONNECTION_STATUS_CONFIG"] = prev

    def test_update_hosts_json_and_tern_hosts(self):
        with TemporaryDirectory(prefix="tern-failover-upd-") as directory:
            root = Path(directory)
            cfg = self._write_config(root)
            hosts_file = root / "hosts"
            hosts_file.write_text(
                "# header\n"
                "alice@container-xterm-1.example:7709\tbox-a\n"
                "alice@box-b.example:8376\tbox-b\n",
                encoding="utf-8",
            )
            new_ep = "01" + "b" * 64
            addr = failover_host.update_hosts_json(
                "box-a", "alice", "container-xterm-2.example", "192.0.2.2", 7709,
                new_ep, "ssh://alice@container-xterm-2.example:2222", config_file=cfg,
            )
            self.assertEqual(addr, "alice@container-xterm-2.example:7709")
            updated = json.loads(cfg.read_text(encoding="utf-8"))
            box_a = updated["hosts"][0]
            self.assertEqual(box_a["address"], addr)
            self.assertEqual(box_a["alias"], "192.0.2.2")
            self.assertEqual(box_a["endpoint"], new_ep)
            self.assertEqual(box_a["memory"]["ssh"], "ssh://alice@container-xterm-2.example:2222")
            self.assertEqual(len(box_a["failover"]["candidates"]), 1)
            self.assertEqual(updated["hosts"][1]["name"], "box-b")

            failover_host.update_tern_hosts("box-a", addr, hosts_file=hosts_file)
            lines = hosts_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(lines, [
                "# header",
                "alice@container-xterm-2.example:7709\tbox-a",
                "alice@box-b.example:8376\tbox-b",
            ])

            failover_host.update_tern_hosts("box-c", "alice@box-c.example:7709", hosts_file=hosts_file)
            self.assertEqual(
                hosts_file.read_text(encoding="utf-8").splitlines()[-1],
                "alice@box-c.example:7709\tbox-c",
            )

    def test_save_snapshot_and_failover_orchestration(self):
        with TemporaryDirectory(prefix="tern-failover-run-") as directory:
            root = Path(directory)
            cfg = self._write_config(root)
            prev_cfg = os.environ.get("CONNECTION_STATUS_CONFIG")
            prev_dir = os.environ.get("TERN_CONFIG_DIR")
            os.environ["CONNECTION_STATUS_CONFIG"] = str(cfg)
            os.environ["TERN_CONFIG_DIR"] = str(root / "tern")
            try:
                ssh_calls = []
                local_calls = []
                new_ep = "01" + "c" * 64

                def fake_ssh(spec, script, timeout=45):
                    ssh_calls.append((spec, script))
                    if " save --profile " in script:
                        return "updated: 9 panes"
                    if "SNAP_OK=" in script:
                        return "FQDN=container-xterm-2.example\nIP=192.0.2.2\nSNAP_OK=yes\n"
                    if "--dry-run" in script:
                        return "tab 1: 2 panes"
                    if "remote host-key" in script:
                        self.assertIn("ss -uln", script)
                        self.assertIn('runtime_dir="/tmp/tern-$(id -u)"', script)
                        self.assertIn('socket_path="$runtime_dir/daemon.sock"', script)
                        self.assertIn("unset XDG_STATE_HOME", script)
                        self.assertNotIn("export XDG_STATE_HOME", script)
                        self.assertIn("export SHELL=/bin/bash", script)
                        self.assertIn('rm -f "${socket_path}.held"', script)
                        return "fingerprint SHA256:AAAA1111bbbb2222\nendpoint " + new_ep + "\n"
                    if " restore " in script:
                        self.assertIn('sock="/tmp/tern-$(id -u)/daemon.sock"', script)
                        self.assertIn("unset XDG_STATE_HOME", script)
                        self.assertIn("export SHELL=/bin/bash", script)
                        return "restored 9 panes across 5 tabs"
                    raise AssertionError("unexpected ssh script: " + script)

                def fake_local(cmd, timeout=30):
                    local_calls.append(cmd)
                    return "ok\n"

                snap = failover_host.save_snapshot("box-a", run_ssh=fake_ssh)
                self.assertTrue(snap["ok"])
                self.assertEqual(snap["summary"], "updated: 9 panes")
                self.assertEqual(ssh_calls[0][0], "box-a-ssh")

                dry = failover_host.failover_host(
                    "box-a", "ssh://alice@container-xterm-2.example:2222",
                    dry_run=True, run_ssh=fake_ssh, run_local=fake_local,
                )
                self.assertTrue(dry["dry_run"])
                self.assertEqual(dry["address"], "alice@container-xterm-2.example:7709")
                self.assertEqual(local_calls, [])

                res = failover_host.failover_host(
                    "box-a", "ssh://alice@container-xterm-2.example:2222",
                    dry_run=False, run_ssh=fake_ssh, run_local=fake_local,
                )
                self.assertTrue(res["ok"])
                self.assertEqual(res["address"], "alice@container-xterm-2.example:7709")
                self.assertEqual(res["endpoint"], new_ep)
                self.assertEqual(res["summary"], "restored 9 panes across 5 tabs")
                trust_targets = [c[3] for c in local_calls if c[1:3] == ["remote", "trust"]]
                self.assertEqual(
                    trust_targets,
                    ["container-xterm-2.example:7709", "192.0.2.2:7709", new_ep],
                )
                doctor_cmds = [c for c in local_calls if c[1:3] == ["remote", "doctor"]]
                self.assertEqual(len(doctor_cmds), 1)
                self.assertEqual(doctor_cmds[0][3], "alice@container-xterm-2.example:7709")

                hosts_text = (root / "tern/hosts").read_text(encoding="utf-8")
                self.assertIn("alice@container-xterm-2.example:7709\tbox-a", hosts_text)
            finally:
                if prev_cfg is None:
                    os.environ.pop("CONNECTION_STATUS_CONFIG", None)
                else:
                    os.environ["CONNECTION_STATUS_CONFIG"] = prev_cfg
                if prev_dir is None:
                    os.environ.pop("TERN_CONFIG_DIR", None)
                else:
                    os.environ["TERN_CONFIG_DIR"] = prev_dir


if __name__ == "__main__":
    unittest.main()
