"""Real-window behaviour of a remote host's memory samples.

A remote host is sampled through one follower process that is asked again for every sample, so its
SSH session is made once. A follower that fails, ends or stops answering is unavailable, not a
reading, and the next sample starts a new one; a reload leaves none behind.
"""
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
APP_BINARY = Path("/Applications/Tern.app/Contents/MacOS/tern")
TERN = str(APP_BINARY) if APP_BINARY.is_file() else shutil.which("tern")
# Stands in for memory_probe.py: what it answers each request with is chosen by the `mode` file.
FIXTURE_PROBE = r'''
import json, os, sys, time
from pathlib import Path
state = Path(__STATE__)
def count(name):
    path = state / name
    value = int(path.read_text()) + 1 if path.exists() else 1
    path.write_text(str(value))
    return value
gib = 1024 ** 3
if sys.argv[1:] == ["local"]:
    # The window's own machine, before the fixture host takes the focused pane: sampled once per run, as before.
    print(json.dumps({"used_bytes": gib, "total_bytes": 2 * gib, "scope": "system", "source": "vm_stat", "processes": []}))
    sys.exit(0)
if sys.argv[1:] != ["--follow", "build-a"]:
    (state / "unexpected").write_text(repr(sys.argv))
    sys.exit(9)
count("spawns")
(state / "pid").write_text(str(os.getpid()))
for line in iter(sys.stdin.readline, ""):
    asked = count("asks")
    mode = (state / "mode").read_text()
    if mode == "stall":
        time.sleep(60)
    if mode == "exit":
        sys.exit(3)
    if mode == "timeout":
        print(json.dumps({"kind": "timeout", "reason": "SSH 读取超时", "source": "ssh", "attempts": 1, "elapsed_ms": 9002}), flush=True)
        continue
    print(json.dumps({"used_bytes": (asked % 20 + 1) * gib, "total_bytes": 32 * gib, "available_bytes": gib,
                      "scope": "system", "platform": "linux", "pressure": "unknown", "source": "meminfo",
                      "elapsed_ms": 230, "process_count": 0, "processes": [], "apps": [],
                      "breakdown": [{"id": "used", "label": "Used", "bytes": (asked % 20 + 1) * gib, "included": True}]}), flush=True)
'''
FIXTURE_LUA = '''
local __host = nil
local __original_update_hosts = updateHosts
updateHosts = function(cx)
    __original_update_hosts(cx)
    if __host then
        table.insert(hosts, __host)
        paneHosts[cx.session:focused()] = __host
    end
end
probe = function() end
MEMORY_WAIT_MS = 400
tern.command({id="fixture-step",title="Fixture sample",run=function(cx)
    __host = { id=4242, kind="remote", state="connected", name="fixture", address="user@build-a.localhost:18376", rtt_ms=200 }
    memoryAttempted = {}
    refresh(cx)
end})
'''


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


@unittest.skipUnless(sys.platform == "darwin" and TERN, "requires native macOS Tern")
class MemoryFollowerTests(unittest.TestCase):
    def test_a_remote_host_is_sampled_through_one_follower_that_is_replaced_when_it_fails(self):
        with TemporaryDirectory(prefix="tern-memory-follower-test-") as directory:
            root = Path(directory)
            (root / "crates/tern/goldens").mkdir(parents=True)
            fixture = root / "crates/plugins/fixtures/connection-status"
            fixture.mkdir(parents=True)
            for name in ("plugin.toml", "connect_ui.luau", "connect.css"):
                shutil.copyfile(SOURCE / name, fixture / name)
            state = root / "state"
            state.mkdir()
            (state / "mode").write_text("ok")
            (fixture / "memory_probe.py").write_text(FIXTURE_PROBE.replace("__STATE__", repr(str(state))))
            (root / "hosts.json").write_text(json.dumps({"hosts": [{
                "name": "build-a", "address": "user@build-a.localhost:18376", "alias": "build-a.localhost",
                "port": "18376", "endpoint": "", "memory": {"ssh": "build-a", "kind": "linux"}}]}))
            window_source = (SOURCE / "window.luau").read_text() + FIXTURE_LUA
            (fixture / "window.luau").write_text(window_source)
            socket = root / "control.sock"
            environment = {k: v for k, v in os.environ.items() if not k.startswith("TERN_")}
            environment.update(TERN_CONFIG_DIR=str(root / "config"), TERN_DAEMON_SOCKET=str(root / "daemon.sock"),
                               TERN_EXE=TERN, STENCIL_FIXTURE_ROOT=str(root / "crates/tern"),
                               STENCIL_LOG_DIR=str(root / "logs"),
                               CONNECTION_STATUS_CONFIG=str(root / "hosts.json"))
            log_path = root / "serve.log"
            with log_path.open("w") as log:
                process = subprocess.Popen([TERN, "serve", "--control", str(socket), "--out", str(root / "shots")],
                                           env=environment, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)

                def ctl(*arguments):
                    result = subprocess.run([TERN, "ctl", "--control", str(socket), *arguments], env=environment,
                                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True,
                                            timeout=12, check=True)
                    answer = json.loads(result.stdout)
                    self.assertTrue(answer.get("ok"), answer)
                    return answer

                def wait_for(predicate):
                    deadline = time.monotonic() + 15
                    while True:
                        answer = predicate()
                        if answer:
                            return answer
                        self.assertIsNone(process.poll(), log_path.read_text())
                        if time.monotonic() >= deadline:
                            self.fail("memory widget state did not arrive\n" + log_path.read_text())
                        if socket.exists():
                            ctl("wait", "50")
                        time.sleep(0.05)

                widget = ".wg[data-widget='connection-status/memory']"
                card = ".wgc[data-widget='connection-status/memory']"

                def number(name):
                    return int((state / name).read_text()) if (state / name).exists() else 0

                def shown():
                    return (ctl("tree", widget).get("nodes") or [{}])[0].get("text")

                def card_text():
                    return " | ".join(node.get("text") or "" for node in ctl("tree", card + " .wgc-k").get("nodes", []))

                def logged():
                    return [line for path in sorted((root / "logs").glob("*.log"))
                            for line in path.read_text(errors="replace").splitlines() if "memory probe failed" in line]

                def step(mode):
                    asks = number("asks")
                    (state / "mode").write_text(mode)
                    ctl("plugins", "run", "plugin.connection-status.fixture-step")
                    return wait_for(lambda: number("asks") > asks and number("asks"))

                def reading(asked):
                    return "{:.0f}%".format((asked % 20 + 1) / 32 * 100)

                try:
                    wait_for(socket.exists)
                    ctl("size", "480", "850")
                    ctl("reduce-motion", "on")
                    ctl("plugins", "load", str(fixture))
                    ctl("widgets", "set", "connection-status/memory@ring")

                    # Every sample asks the same follower again, and shows that answer.
                    for _ in range(3):
                        asked = step("ok")
                        wait_for(lambda: shown() == reading(number("asks")))
                    self.assertGreaterEqual(asked, 3)
                    self.assertEqual(number("spawns"), 1)
                    first = number("pid")
                    self.assertEqual(logged(), [])

                    # A failure the follower reports is unavailable with its reason; the follower stays.
                    step("timeout")
                    ctl("hover", widget)
                    wait_for(lambda: "内存不可用 · SSH 读取超时" in card_text())
                    self.assertEqual(shown(), "—")
                    self.assertEqual(ctl("tree", widget + "[data-tone='muted']")["count"], 1)
                    wait_for(lambda: len(logged()) == 1)
                    for field in ("host=build-a", "kind=timeout", "source=ssh", "attempts=1", "elapsed_ms=9002"):
                        self.assertIn(field, logged()[0])
                    step("ok")
                    wait_for(lambda: shown() == reading(number("asks")))
                    self.assertEqual((number("spawns"), number("pid")), (1, first))

                    # A follower that ends while it is being asked is a failure, and the next sample starts another.
                    step("exit")
                    wait_for(lambda: "内存不可用 · 探针退出码 3" in card_text())
                    wait_for(lambda: len(logged()) == 2)
                    self.assertIn("kind=exit", logged()[1])
                    step("ok")
                    wait_for(lambda: shown() == reading(number("asks")))
                    self.assertEqual(number("spawns"), 2)

                    # One that stops answering is ended after the wait, reported, and replaced.
                    stuck = number("pid")
                    step("stall")
                    (state / "mode").write_text("ok")
                    time.sleep(0.6)
                    ctl("plugins", "run", "plugin.connection-status.fixture-step")
                    wait_for(lambda: len(logged()) == 3)
                    for field in ("kind=timeout", "source=probe"):
                        self.assertIn(field, logged()[2])
                    wait_for(lambda: number("spawns") == 3 and shown() == reading(number("asks")))
                    wait_for(lambda: not alive(stuck))

                    # A reload ends the follower instead of leaving it beside the next one.
                    last = number("pid")
                    self.assertTrue(alive(last))
                    (fixture / "window.luau").write_text(window_source + "\n")
                    ctl("plugins", "load", str(fixture))
                    wait_for(lambda: not alive(last))
                    self.assertFalse((state / "unexpected").exists())
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                    if os.environ.get("MEMORY_FOLLOWER_LOG"):
                        print(log_path.read_text())


if __name__ == "__main__":
    unittest.main()
