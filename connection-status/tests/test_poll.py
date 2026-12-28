"""Real-window behaviour of the plugin's 5 s poll when Tern stops one of its refreshes.

Tern ends a callback that runs over its budget where it stands, so nothing after the slow part
runs. The poll has to be armed before its work, or one slow refresh ends the polling until the
plugin is reloaded; any later refresh also arms a poll that is overdue, and never a second one.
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
# Counts the timers the plugin has pending. Headless windows do not fire them, so the poll's own
# callback is run from a command, which has the same 50 ms budget.
PRELUDE = '''
local __native = tern
local __timers = { armed = 0, pending = 0, fired = 0 }
local tern = setmetatable({timer=function(ms, fn)
    __timers.armed += 1
    __timers.pending += 1
    local live = true
    local function settle()
        if live then
            live = false
            __timers.pending -= 1
        end
    end
    local handle = __native.timer(ms, function(cx)
        settle()
        __timers.fired += 1
        fn(cx)
    end)
    return { cancel = function()
        settle()
        handle:cancel()
    end }
end}, {__index=__native})
'''
FIXTURE_LUA = '''
local __stall = false
local __original_refresh = refresh
refresh = function(cx)
    if __stall then
        __stall = false
        local started = __native.now()
        while __native.now() - started < 300 do end
    end
    __original_refresh(cx)
end
tern.command({id="fixture-overrun",title="A poll whose refresh runs over its budget",run=function(cx)
    __stall = true
    tick(cx)
end})
tern.command({id="fixture-lost",title="A poll that is gone",run=function()
    if pollTimer then pollTimer:cancel() end
    polled = -math.huge
end})
tern.command({id="fixture-refresh",title="A refresh from an event",run=function(cx)
    refresh(cx)
end})
tern.command({id="fixture-write",title="Write the timer counts",run=function()
    tern.fs.write(__OUTPUT__ .. "/timers.json", tern.json.encode(__timers))
end})
'''


@unittest.skipUnless(sys.platform == "darwin" and TERN, "requires native macOS Tern")
class PollTests(unittest.TestCase):
    def test_a_refresh_stopped_over_its_budget_does_not_end_the_poll(self):
        with TemporaryDirectory(prefix="tern-poll-test-") as directory:
            root = Path(directory)
            (root / "crates/tern/goldens").mkdir(parents=True)
            fixture = root / "crates/plugins/fixtures/connection-status"
            fixture.mkdir(parents=True)
            for name in ("plugin.toml", "connect_ui.luau", "connect.css"):
                shutil.copyfile(SOURCE / name, fixture / name)
            (fixture / "memory_probe.py").write_text(
                'import json\nprint(json.dumps({"used_bytes": 1, "total_bytes": 2, "scope": "system", "processes": []}))\n')
            (root / "hosts.json").write_text(json.dumps({"hosts": []}))
            window_source = (SOURCE / "window.luau").read_text()
            self.assertTrue(window_source.startswith("--!strict"))
            (fixture / "window.luau").write_text(
                window_source.replace("--!strict", "--!strict\n" + PRELUDE, 1)
                + FIXTURE_LUA.replace("__OUTPUT__", json.dumps(str(root))))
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
                            self.fail("poll state did not arrive\n" + log_path.read_text())
                        if socket.exists():
                            ctl("wait", "50")
                        time.sleep(0.05)

                def command(name):
                    ctl("plugins", "run", "plugin.connection-status." + name)

                def timers():
                    command("fixture-write")
                    return json.loads((root / "timers.json").read_text())

                def stopped():
                    return [line for path in (root / "logs").glob("*.log")
                            for line in path.read_text(errors="replace").splitlines()
                            if "exceeded its budget" in line and "fixture-overrun" in line]

                try:
                    wait_for(socket.exists)
                    ctl("size", "480", "400")
                    ctl("plugins", "load", str(fixture))
                    loaded = wait_for(lambda: timers()["fired"] >= 1 and timers())
                    self.assertEqual(loaded["pending"], 1)

                    # Tern stops the refresh 300 ms into a 50 ms budget; the poll was armed before it.
                    command("fixture-overrun")
                    wait_for(stopped)
                    after = timers()
                    self.assertEqual(after["armed"], loaded["armed"] + 1)
                    self.assertEqual(after["pending"], 1)

                    # A poll that is gone all the same is armed again by the next refresh, once.
                    command("fixture-lost")
                    self.assertEqual(timers()["pending"], 0)
                    command("fixture-refresh")
                    self.assertEqual(timers()["pending"], 1)
                    command("fixture-refresh")
                    self.assertEqual(timers()["pending"], 1)
                finally:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        process.kill()
                    if os.environ.get("POLL_LOG"):
                        print(log_path.read_text())


if __name__ == "__main__":
    unittest.main()
