"""Restore configured localhost web forwards once per host connection."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest

SOURCE = Path(__file__).resolve().parents[1]
APP = Path("/Applications/Tern.app/Contents/MacOS/tern")
TERN = str(APP) if APP.is_file() else shutil.which("tern")
URL = "http://127.0.0.1:18240/#dispatch"


@unittest.skipUnless(sys.platform == "darwin" and TERN, "requires macOS Tern")
class WebForwardTests(unittest.TestCase):
    def test_restore_is_deduplicated_by_connection_and_preserves_host_focus(self):
        with TemporaryDirectory(prefix="tern-web-forward-test-") as directory:
            root = Path(directory)
            (root / "crates/tern/goldens").mkdir(parents=True)
            fixture = root / "crates/plugins/fixtures/connection-status"
            fixture.mkdir(parents=True)
            for helper in ("plugin.toml", "connect_ui.luau", "connect.css", "memory_probe.py", "path_probe.py", "recover_tunnel.py"):
                shutil.copyfile(SOURCE / helper, fixture / helper)
            (root / "hosts.json").write_text(json.dumps({"hosts": [{
                "name": "board-host",
                "address": "u@192.0.2.9:7709",
                "port": "7709",
                "web_forwards": [{"name": "Dispatch Board", "url": URL}],
            }]}))
            output = root / "web_forward_result.json"
            window_source = (SOURCE / "window.luau").read_text()
            window_source += '''
local fixtureOutput = __OUTPUT__
local fixtureUrl = __URL__
local previousHost: any = {
    id = 1, kind = "local", state = "connected", name = "local", address = "",
    sessions = {}, panes = { 99 },
}
local remoteHost: any = {
    id = 88, kind = "remote", state = "connected", name = "192.0.2.9",
    address = "u@192.0.2.9:7709", sessions = {}, panes = { 7 },
}
local currentHost = previousHost
local fixtureOps: { string } = {}
local fixtureCx: any = {
    hosts = {
        list = function(_self)
            return { previousHost, remoteHost }
        end,
        current = function(_self)
            return currentHost
        end,
        switch = function(_self, id)
            table.insert(fixtureOps, "switch:" .. tostring(id))
            currentHost = if id == remoteHost.id then remoteHost else previousHost
        end,
    },
    open = function(_self, url)
        table.insert(fixtureOps, "open:" .. url)
    end,
    toast = function(_self, level, text, sub)
        table.insert(fixtureOps, "toast:" .. level .. ":" .. text)
    end,
}
local function setSince(since)
    reading = {
        checked = tern.now(),
        labels = { ["192.0.2.9"] = {
            mode = "direct", addr = "192.0.2.9:7709", port = "7709", since = since,
        } },
        log = "/tmp/web-forward-fixture.log",
    }
end
local function attempt(since, force)
    setSince(since)
    fixtureOps = {}
    currentHost = previousHost
    local target = nil
    for _, candidate in TUNNEL_HOSTS do
        if candidate.name == "board-host" then target = candidate end
    end
    local count = restoreWebForwards(fixtureCx, target, remoteHost.id, force)
    return { count = count, ops = table.concat(fixtureOps, ","), current = currentHost.id }
end
tern.command({id="fixture-web-forwards",title="Web forward recovery fixture",run=function()
    tern.fs.write(fixtureOutput, tern.json.encode({
        first = attempt("connection-a", false),
        duplicate = attempt("connection-a", false),
        reconnected = attempt("connection-b", false),
        manual = attempt("connection-b", true),
    }))
end})
'''.replace("__OUTPUT__", json.dumps(str(output))).replace("__URL__", json.dumps(URL))
            (fixture / "window.luau").write_text(window_source)
            socket = root / "control.sock"
            environment = {k: v for k, v in os.environ.items() if not k.startswith("TERN_")}
            environment.update(
                TERN_CONFIG_DIR=str(root / "config"),
                TERN_DAEMON_SOCKET=str(root / "daemon.sock"),
                TERN_EXE=TERN,
                STENCIL_FIXTURE_ROOT=str(root / "crates/tern"),
                STENCIL_LOG_DIR=str(root / "logs"),
                CONNECTION_STATUS_CONFIG=str(root / "hosts.json"),
            )
            log_path = root / "serve.log"
            with log_path.open("w") as log:
                process = subprocess.Popen(
                    [TERN, "serve", "--control", str(socket), "--out", str(root / "shots")],
                    env=environment,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=subprocess.STDOUT,
                )

                def ctl(*arguments):
                    result = subprocess.run(
                        [TERN, "ctl", "--control", str(socket), *arguments],
                        env=environment,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                        universal_newlines=True,
                        timeout=12,
                        check=True,
                    )
                    answer = json.loads(result.stdout)
                    self.assertTrue(answer.get("ok"), answer)
                    return answer

                try:
                    deadline = time.monotonic() + 15
                    while not socket.exists():
                        self.assertIsNone(process.poll(), log_path.read_text())
                        if time.monotonic() >= deadline:
                            self.fail("Tern control socket did not arrive\n" + log_path.read_text())
                        time.sleep(0.05)
                    ctl("plugins", "load", str(fixture))
                    ctl("plugins", "run", "plugin.connection-status.fixture-web-forwards")
                    result = json.loads(output.read_text())
                    expected = f"switch:88,open:{URL},switch:1"
                    self.assertEqual(result["first"], {"count": 1, "ops": expected, "current": 1})
                    self.assertEqual(result["duplicate"], {"count": 0, "ops": "", "current": 1})
                    self.assertEqual(result["reconnected"], {"count": 1, "ops": expected, "current": 1})
                    self.assertEqual(result["manual"], {"count": 1, "ops": expected, "current": 1})
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                    if os.environ.get("WEB_FORWARD_LOG"):
                        print(log_path.read_text())


if __name__ == "__main__":
    unittest.main()
