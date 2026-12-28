"""Real-window behaviour of a memory probe that fails.

A failed probe measured nothing: the widget goes to "—" in the muted tone at once, never to an
empty or full meter and never back to the previous reading. Its card says why in a few words, and
Tern's log gets one specific line each time the failure changes.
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
# Stands in for memory_probe.py: what it answers is chosen by the `mode` file.
FIXTURE_PROBE = r'''
import json, os, signal, sys
from pathlib import Path
state = Path(__STATE__)
calls = state / "calls"
calls.write_text(str(int(calls.read_text()) + 1 if calls.exists() else 1))
mode = (state / "mode").read_text()
if mode == "timeout":
    print(json.dumps({"kind": "timeout", "reason": "SSH 读取超时", "source": "ssh", "attempts": 2, "elapsed_ms": 9001}))
    sys.exit(1)
if mode == "exit":
    print(json.dumps({"kind": "exit", "reason": "ssh 退出码 255", "source": "ssh", "code": 255, "elapsed_ms": 40}))
    sys.exit(1)
if mode == "killed":
    os.kill(os.getpid(), signal.SIGKILL)
if mode == "garbage":
    print("not json")
    sys.exit(0)
gib = 1024 ** 3
print(json.dumps({"used_bytes": 18 * gib, "total_bytes": 24 * gib, "available_bytes": 6 * gib, "scope": "system",
                  "platform": "darwin", "pressure": "normal", "source": "vm_stat", "elapsed_ms": 60,
                  "process_count": 0, "processes": [], "apps": [],
                  "breakdown": [{"id": "app", "label": "App", "bytes": 18 * gib, "included": True}]}))
'''


@unittest.skipUnless(sys.platform == "darwin" and TERN, "requires native macOS Tern")
class MemoryUnavailableTests(unittest.TestCase):
    def test_a_failed_probe_is_unavailable_says_why_and_is_logged_once_per_change(self):
        with TemporaryDirectory(prefix="tern-memory-unavailable-test-") as directory:
            root = Path(directory)
            (root / "crates/tern/goldens").mkdir(parents=True)
            fixture = root / "crates/plugins/fixtures/connection-status"
            fixture.mkdir(parents=True)
            for name in ("plugin.toml", "connect_ui.luau", "connect.css"):
                shutil.copyfile(SOURCE / name, fixture / name)
            state = root / "state"
            state.mkdir()
            (fixture / "memory_probe.py").write_text(FIXTURE_PROBE.replace("__STATE__", repr(str(state))))
            (root / "hosts.json").write_text(json.dumps({"hosts": []}))
            (fixture / "window.luau").write_text((SOURCE / "window.luau").read_text() + '''
tern.command({id="fixture-step",title="Fixture sample",run=function(cx)
    memoryAttempted = {}
    refresh(cx)
end})
''')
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

                def card_text():
                    return " | ".join(node.get("text") or "" for node in ctl("tree", card + " .wgc-k").get("nodes", []))

                def logged():
                    lines = []
                    for path in sorted((root / "logs").glob("*.log")):
                        lines += [line for line in path.read_text(errors="replace").splitlines()
                                  if "memory probe failed" in line]
                    return lines

                def sample(mode):
                    before = int((state / "calls").read_text()) if (state / "calls").exists() else 0
                    (state / "mode").write_text(mode)
                    ctl("plugins", "run", "plugin.connection-status.fixture-step")
                    wait_for(lambda: (state / "calls").exists() and int((state / "calls").read_text()) > before)

                try:
                    wait_for(socket.exists)
                    ctl("size", "480", "850")
                    ctl("reduce-motion", "on")
                    (state / "mode").write_text("timeout")
                    ctl("plugins", "load", str(fixture))
                    ctl("widgets", "set", "connection-status/memory@ring")

                    sample("timeout")
                    ctl("hover", widget)
                    wait_for(lambda: "内存不可用 · SSH 读取超时" in card_text())
                    self.assertIn("—", str(ctl("tree", widget)))
                    self.assertEqual(ctl("tree", widget + "[data-tone='muted']")["count"], 1)
                    wait_for(lambda: len(logged()) == 1)
                    for field in ("host=local", "kind=timeout", "source=ssh", "status=1", "attempts=2", "elapsed_ms=9001"):
                        self.assertIn(field, logged()[0])

                    # The same failure again changes nothing and is not logged again.
                    sample("timeout")
                    wait_for(lambda: "内存不可用 · SSH 读取超时" in card_text())
                    self.assertEqual(len(logged()), 1)

                    # A different failure is a different line, in the card and in the log.
                    sample("exit")
                    wait_for(lambda: "内存不可用 · ssh 退出码 255" in card_text())
                    wait_for(lambda: len(logged()) == 2)
                    for field in ("kind=exit", "source=ssh", "code=255"):
                        self.assertIn(field, logged()[1])

                    # A reading replaces the failure.
                    sample("ok")
                    wait_for(lambda: "75%" in str(ctl("tree", widget)))
                    self.assertEqual(ctl("tree", widget + "[data-tone='warn']")["count"], 1)

                    # The next failure does not leave that reading on screen, and is logged anew.
                    sample("killed")
                    wait_for(lambda: "75%" not in str(ctl("tree", widget)))
                    self.assertEqual(ctl("tree", widget + "[data-tone='muted']")["count"], 1)
                    ctl("hover", widget)
                    wait_for(lambda: "内存不可用 · 探针被终止" in card_text())
                    wait_for(lambda: len(logged()) == 3)
                    self.assertIn("kind=cancelled", logged()[2])

                    sample("garbage")
                    wait_for(lambda: "内存不可用 · 探针输出无效" in card_text())
                    wait_for(lambda: len(logged()) == 4)
                    self.assertIn("kind=invalid", logged()[3])
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                    if os.environ.get("MEMORY_UNAVAILABLE_LOG"):
                        print(log_path.read_text())
                        for path in sorted((root / "logs").glob("*")):
                            print("==", path, "==\n" + path.read_text(errors="replace")[-4000:])


if __name__ == "__main__":
    unittest.main()
