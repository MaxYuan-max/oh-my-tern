"""End-to-end isolated Tern tests for float-pane."""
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


class _IsolatedTern:
    def __init__(self, root: Path):
        self.root = root
        self.socket = root / "control.sock"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("TERN_")}
        self.env.update(
            TERN_CONFIG_DIR=str(root / "config"),
            TERN_DAEMON_SOCKET=str(root / "daemon.sock"),
            STENCIL_LOG_DIR=str(root / "logs"),
        )
        self.log_path = root / "serve.log"
        self._log = None
        self.proc = None

    def __enter__(self):
        self._log = self.log_path.open("w")
        self.proc = subprocess.Popen(
            [TERN, "serve", "--control", str(self.socket), "--out", str(self.root / "shots")],
            env=self.env,
            stdin=subprocess.DEVNULL,
            stdout=self._log,
            stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + 15
        while not self.socket.exists():
            if self.proc.poll() is not None:
                raise RuntimeError("tern serve exited early:\n" + self.log_path.read_text())
            if time.monotonic() >= deadline:
                raise RuntimeError("control socket timeout:\n" + self.log_path.read_text())
            time.sleep(0.05)
        return self

    def __exit__(self, *_exc):
        try:
            self.ctl("quit")
        except Exception:
            pass
        if self.proc:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        if self._log:
            self._log.close()

    def ctl(self, *args):
        res = subprocess.run(
            [TERN, "ctl", "--control", str(self.socket), *args],
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=12,
            check=True,
        )
        data = json.loads(res.stdout)
        if not data.get("ok"):
            raise AssertionError(f"ctl {args} failed: {data}")
        return data


@unittest.skipUnless(sys.platform == "darwin" and TERN, "requires macOS Tern")
class FloatPaneTests(unittest.TestCase):
    def test_toggle_centered_90_percent_and_dock_back(self):
        with TemporaryDirectory(prefix="tern-float-toggle-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1280", "800")
                app.ctl("reduce-motion", "on")
                app.ctl("split", "right")
                app.ctl("wait", "200")
                before = app.ctl("state")
                right_id = before["focused"]["id"]
                before_cols = {p["id"]: (p["cols"], p["rows"]) for p in before["panes"]}

                app.ctl("plugins", "load", str(SOURCE))
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "400")

                floated = app.ctl("state")
                self.assertEqual(floated["focused"]["id"], right_id)
                self.assertEqual(len(floated["pips"]), 1)
                self.assertEqual(floated["pips"][0]["id"], right_id)
                self.assertEqual(floated["pips"][0]["mode"], "focus")

                stage = app.ctl("tree", ".tn-stage")["nodes"][0]["rect"]
                nodes = app.ctl("tree", "section.tn-pane.pip.pip-focus")["nodes"]
                self.assertEqual(len(nodes), 1)
                x, y, w, h = nodes[0]["rect"]
                self.assertAlmostEqual(w / stage[2], 0.9, delta=0.01)
                self.assertAlmostEqual(h / stage[3], 0.9, delta=0.01)
                self.assertAlmostEqual((x - stage[0]) / stage[2], 0.05, delta=0.01)
                self.assertAlmostEqual((y - stage[1]) / stage[3], 0.05, delta=0.01)

                after_cols = {p["id"]: (p["cols"], p["rows"]) for p in floated["panes"]}
                self.assertGreater(after_cols[right_id][0], before_cols[right_id][0] + 30)

                # Toggle off: docks back to original split and keeps focus.
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "300")
                docked = app.ctl("state")
                self.assertEqual(docked["pips"], [])
                self.assertEqual(docked["focused"]["id"], right_id)
                restored_cols = {p["id"]: (p["cols"], p["rows"]) for p in docked["panes"]}
                self.assertEqual(restored_cols, before_cols)

    def test_focus_switch_auto_docks_and_native_pip_glance_stays_native(self):
        with TemporaryDirectory(prefix="tern-float-autodock-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1280", "800")
                app.ctl("reduce-motion", "on")
                left_id = app.ctl("state")["focused"]["id"]
                app.ctl("split", "right")
                app.ctl("wait", "200")
                before = app.ctl("state")
                right_id = before["focused"]["id"]
                before_cols = {p["id"]: (p["cols"], p["rows"]) for p in before["panes"]}

                app.ctl("plugins", "load", str(SOURCE))
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual(len(app.ctl("state")["pips"]), 1)

                # Moving focus to the sibling pane auto-docks without stealing focus.
                app.ctl("focus", "left")
                app.ctl("wait", "350")
                after = app.ctl("state")
                self.assertEqual(after["pips"], [])
                self.assertEqual(after["focused"]["id"], left_id)
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in after["panes"]},
                    before_cols,
                )

                # Native PiP glance remains a small native corner PiP.
                app.ctl("focus", "right")
                app.ctl("wait", "150")
                self.assertEqual(app.ctl("state")["focused"]["id"], right_id)
                app.ctl("pip", "float", "br")
                app.ctl("wait", "350")
                glance_state = app.ctl("state")
                self.assertEqual(len(glance_state["pips"]), 1)
                self.assertEqual(glance_state["pips"][0]["mode"], "glance")
                glance_nodes = app.ctl("tree", "section.tn-pane.pip")["nodes"]
                self.assertEqual(len(glance_nodes), 1)
                gx, _gy, gw, _gh = glance_nodes[0]["rect"]
                self.assertLess(gw, 700.0)
                self.assertGreater(gx, 400.0)

                # Focusing native terminal PiP uses centered 90%, and unfocusing returns to glance (not dock).
                stage = app.ctl("tree", ".tn-stage")["nodes"][0]["rect"]
                app.ctl("pip", "focus")
                app.ctl("wait", "350")
                focus_nodes = app.ctl("tree", "section.tn-pane.pip.pip-focus")["nodes"]
                self.assertEqual(len(focus_nodes), 1)
                fx, fy, fw, fh = focus_nodes[0]["rect"]
                self.assertAlmostEqual(fw / stage[2], 0.9, delta=0.01)
                self.assertAlmostEqual(fh / stage[3], 0.9, delta=0.01)
                self.assertAlmostEqual((fx - stage[0]) / stage[2], 0.05, delta=0.01)
                self.assertAlmostEqual((fy - stage[1]) / stage[3], 0.05, delta=0.01)

                app.ctl("focus", "left")
                app.ctl("wait", "350")
                unfocused_native = app.ctl("state")
                self.assertEqual(len(unfocused_native["pips"]), 1)
                self.assertEqual(unfocused_native["pips"][0]["mode"], "glance")

    def test_static_css_avoids_full_document_restyle_on_toggle(self):
        with TemporaryDirectory(prefix="tern-float-perf-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1264", "1882")
                app.ctl("reduce-motion", "off")
                app.ctl("style", "dock")
                for _ in range(3):
                    app.ctl("split", "down")
                    app.ctl("split", "down")
                    app.ctl("plugins", "run", "new_tab")
                app.ctl("split", "down")
                app.ctl("split", "down")
                app.ctl("wait", "300")
                app.ctl("plugins", "load", str(SOURCE))
                app.ctl("wait", "200")

                app.ctl("perf", "on")
                app.ctl("perf", "mark")
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                perf_open = app.ctl("perf", "since")

                app.ctl("perf", "mark")
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                perf_close = app.ctl("perf", "since")

                self.assertLess(perf_open["restyled"]["max"], 250)
                self.assertLess(perf_close["restyled"]["max"], 250)

    def test_switch_tab_session_and_host_keeps_floats_independently(self):
        with TemporaryDirectory(prefix="tern-float-persist-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1280", "800")
                app.ctl("reduce-motion", "on")
                app.ctl("split", "right")
                app.ctl("wait", "200")
                tab1_float = app.ctl("state")["focused"]["id"]
                app.ctl("plugins", "load", str(SOURCE))

                # 1. Float in Tab 1, switch to Tab 2, float independently in Tab 2.
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual([p["id"] for p in app.ctl("state")["pips"]], [tab1_float])

                app.ctl("plugins", "run", "new_tab")
                app.ctl("wait", "250")
                self.assertEqual(app.ctl("state")["pips"], [])
                app.ctl("split", "down")
                app.ctl("wait", "200")
                tab2_float = app.ctl("state")["focused"]["id"]
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual([p["id"] for p in app.ctl("state")["pips"]], [tab2_float])

                # Return to Tab 1: Tab 1's float is still centered 90% & focused!
                app.ctl("plugins", "run", "previous_tab")
                app.ctl("wait", "250")
                st_t1 = app.ctl("state")
                self.assertTrue(st_t1["tabs"][0]["active"])
                self.assertEqual(st_t1["focused"]["id"], tab1_float)
                self.assertEqual([(p["id"], p["mode"]) for p in st_t1["pips"]], [(tab1_float, "focus")])
                stage = app.ctl("tree", ".tn-stage")["nodes"][0]["rect"]
                fx, fy, fw, fh = app.ctl("tree", "section.tn-pane.pip.pip-focus")["nodes"][0]["rect"]
                self.assertAlmostEqual(fw / stage[2], 0.9, delta=0.01)
                self.assertAlmostEqual(fh / stage[3], 0.9, delta=0.01)
                self.assertAlmostEqual((fx - stage[0]) / stage[2], 0.05, delta=0.01)
                self.assertAlmostEqual((fy - stage[1]) / stage[3], 0.05, delta=0.01)

                # Moving focus inside Tab 1 auto-docks Tab 1 ONLY; Tab 2's float stays intact!
                app.ctl("focus", "left")
                app.ctl("wait", "300")
                self.assertEqual(app.ctl("state")["pips"], [])

                app.ctl("plugins", "run", "next_tab")
                app.ctl("wait", "250")
                st_t2 = app.ctl("state")
                self.assertTrue(st_t2["tabs"][1]["active"])
                self.assertEqual(st_t2["focused"]["id"], tab2_float)
                self.assertEqual([(p["id"], p["mode"]) for p in st_t2["pips"]], [(tab2_float, "focus")])

                # 2. Switch to Session B: hidden while in Session B, restored instantly when returning to Session A!
                app.ctl("plugins", "run", "new_session")
                app.ctl("wait", "250")
                self.assertEqual(app.ctl("state")["pips"], [])

                app.ctl("plugins", "run", "previous_tab_across_sessions")
                app.ctl("wait", "250")
                st_back_sess = app.ctl("state")
                self.assertEqual(st_back_sess["focused"]["id"], tab2_float)
                self.assertEqual([(p["id"], p["mode"]) for p in st_back_sess["pips"]], [(tab2_float, "focus")])

                # 3. Switch to Remote Host, float there, switch away and back: remote float stays 90% & focused!
                app.ctl("remote", "loopback", "user@remote-test:7709")
                app.ctl("wait", "300")
                self.assertEqual(app.ctl("state")["pips"], [])
                app.ctl("split", "down")
                app.ctl("wait", "200")
                remote_float = app.ctl("state")["focused"]["id"]
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual([(p["id"], p["mode"]) for p in app.ctl("state")["pips"]], [(remote_float, "focus")])

                app.ctl("plugins", "run", "previous_tab_across_sessions")
                app.ctl("wait", "250")
                self.assertEqual(app.ctl("state")["pips"], [])

                app.ctl("plugins", "run", "next_tab_across_sessions")
                app.ctl("wait", "250")
                st_rem_back = app.ctl("state")
                self.assertEqual(st_rem_back["focused"]["id"], remote_float)
                self.assertEqual([(p["id"], p["mode"]) for p in st_rem_back["pips"]], [(remote_float, "focus")])

    def test_single_pane_guard_and_nested_three_pane_restore(self):
        with TemporaryDirectory(prefix="tern-float-nested-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1280", "800")
                app.ctl("reduce-motion", "on")
                app.ctl("plugins", "load", str(SOURCE))

                # Single pane: refuses cleanly without creating a pip.
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "200")
                self.assertEqual(app.ctl("state")["pips"], [])
                self.assertEqual(len(app.ctl("state")["panes"]), 1)

                # Nested 3-pane split: Left | (Top-Right / Bottom-Right).
                app.ctl("split", "right")
                app.ctl("wait", "150")
                top_right = app.ctl("state")["focused"]["id"]
                app.ctl("split", "down")
                app.ctl("wait", "200")
                before = app.ctl("state")
                bottom_right = before["focused"]["id"]
                before_cols = {p["id"]: (p["cols"], p["rows"]) for p in before["panes"]}

                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual(len(app.ctl("state")["pips"]), 1)
                self.assertEqual(app.ctl("state")["focused"]["id"], bottom_right)

                app.ctl("focus", "up")
                app.ctl("wait", "350")
                after = app.ctl("state")
                self.assertEqual(after["pips"], [])
                self.assertEqual(after["focused"]["id"], top_right)
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in after["panes"]},
                    before_cols,
                )

    def test_remote_high_rtt_dock_layout_and_window_blur(self):
        with TemporaryDirectory(prefix="tern-float-remote-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1264", "1882")
                app.ctl("reduce-motion", "off")
                app.ctl("style", "dock")
                app.ctl("remote", "loopback", "user@remote-test:7709")
                app.ctl("remote", "rtt", "remote-test", "240")
                app.ctl("wait", "300")
                app.ctl("split", "down")
                app.ctl("split", "down")
                app.ctl("wait", "300")

                app.ctl("plugins", "load", str(SOURCE))
                target_id = app.ctl("state")["focused"]["id"]
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "500")

                stage = app.ctl("tree", ".tn-stage")["nodes"][0]["rect"]
                nodes = app.ctl("tree", "section.tn-pane.pip.pip-focus")["nodes"]
                self.assertEqual(len(nodes), 1)
                x, y, w, h = nodes[0]["rect"]
                self.assertAlmostEqual(w / stage[2], 0.9, delta=0.01)
                self.assertAlmostEqual(h / stage[3], 0.9, delta=0.01)
                self.assertAlmostEqual((x - stage[0]) / stage[2], 0.05, delta=0.01)
                self.assertAlmostEqual((y - stage[1]) / stage[3], 0.05, delta=0.01)

                # OS window blur must keep the floating pane centered.
                app.ctl("window-focus", "off")
                app.ctl("wait", "250")
                st_blur = app.ctl("state")
                self.assertEqual(len(st_blur["pips"]), 1)
                self.assertEqual(st_blur["pips"][0]["id"], target_id)
                app.ctl("window-focus", "on")
                app.ctl("wait", "200")

                # Clicking outside auto-docks back to 3 panes.
                app.ctl("click", "20", "40")
                app.ctl("wait", "350")
                st_after = app.ctl("state")
                self.assertEqual(st_after["pips"], [])
                self.assertEqual(len(st_after["panes"]), 3)
                self.assertNotEqual(st_after["focused"]["id"], target_id)

    def test_two_pane_vertical_split_restores_exact_direction_order_and_ratio(self):
        with TemporaryDirectory(prefix="tern-float-vsplit-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1264", "1882")
                app.ctl("reduce-motion", "on")
                top_id = app.ctl("state")["focused"]["id"]
                app.ctl("split", "down")
                app.ctl("wait", "200")
                bottom_id = app.ctl("state")["focused"]["id"]
                # Make split asymmetric (top smaller than bottom) to verify ratio restoration too.
                app.ctl("focus", "up")
                app.ctl("wait", "150")
                app.ctl("plugins", "run", "shrink_pane")
                app.ctl("plugins", "run", "shrink_pane")
                app.ctl("wait", "200")
                before = app.ctl("state")
                before_cols = {p["id"]: (p["cols"], p["rows"]) for p in before["panes"]}
                self.assertEqual(before["focused"]["id"], top_id)
                self.assertGreater(before_cols[top_id][0], 120)
                self.assertEqual(before_cols[top_id][0], before_cols[bottom_id][0])
                self.assertLess(before_cols[top_id][1], before_cols[bottom_id][1])

                app.ctl("plugins", "load", str(SOURCE))
                # 1. Float top pane and toggle back: must stay vertical with exact rows & order.
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual(len(app.ctl("state")["pips"]), 1)
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                after_top = app.ctl("state")
                self.assertEqual(after_top["pips"], [])
                self.assertEqual(after_top["focused"]["id"], top_id)
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in after_top["panes"]},
                    before_cols,
                )
                # Confirm top pane is still physically above bottom pane.
                app.ctl("focus", "down")
                app.ctl("wait", "150")
                self.assertEqual(app.ctl("state")["focused"]["id"], bottom_id)

                # 2. Float bottom pane and auto-dock by focusing up: must stay vertical & keep focus on top.
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                self.assertEqual(len(app.ctl("state")["pips"]), 1)
                app.ctl("focus", "up")
                app.ctl("wait", "350")
                after_bottom = app.ctl("state")
                self.assertEqual(after_bottom["pips"], [])
                self.assertEqual(after_bottom["focused"]["id"], top_id)
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in after_bottom["panes"]},
                    before_cols,
                )

    def test_three_pane_top_over_horizontal_pair_restores_exact_tree(self):
        with TemporaryDirectory(prefix="tern-float-subtree-") as tmp:
            with _IsolatedTern(Path(tmp)) as app:
                app.ctl("size", "1264", "1882")
                app.ctl("reduce-motion", "on")
                top_id = app.ctl("state")["focused"]["id"]
                app.ctl("split", "down")
                app.ctl("wait", "150")
                bl_id = app.ctl("state")["focused"]["id"]
                app.ctl("split", "right")
                app.ctl("wait", "200")
                app.ctl("focus", "up")
                app.ctl("wait", "150")
                before = app.ctl("state")
                before_cols = {p["id"]: (p["cols"], p["rows"]) for p in before["panes"]}
                self.assertEqual(before["focused"]["id"], top_id)

                # Also create a second tab beforehand so we can test tab-switch auto-dock.
                app.ctl("plugins", "run", "new_tab")
                app.ctl("wait", "150")
                app.ctl("plugins", "run", "previous_tab")
                app.ctl("wait", "150")

                app.ctl("plugins", "load", str(SOURCE))
                # Toggle float & dock back: must restore Top / (BL | BR).
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                after_toggle = app.ctl("state")
                self.assertEqual(after_toggle["pips"], [])
                self.assertEqual(after_toggle["focused"]["id"], top_id)
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in after_toggle["panes"]},
                    before_cols,
                )

                # Auto-dock via focusing BL: must restore Top / (BL | BR) without stealing focus from BL.
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                app.ctl("focus", "down")
                app.ctl("wait", "350")
                after_focus = app.ctl("state")
                self.assertEqual(after_focus["pips"], [])
                self.assertEqual(after_focus["focused"]["id"], bl_id)
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in after_focus["panes"]},
                    before_cols,
                )

                # Switching to Tab 2 hides Tab 1's float; returning to Tab 1 keeps it centered 90% until docked.
                app.ctl("focus", "up")
                app.ctl("wait", "150")
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                app.ctl("plugins", "run", "next_tab")
                app.ctl("wait", "300")
                st_tab2 = app.ctl("state")
                self.assertTrue(st_tab2["tabs"][1]["active"])
                self.assertEqual(st_tab2["pips"], [])
                app.ctl("plugins", "run", "previous_tab")
                app.ctl("wait", "250")
                st_tab1 = app.ctl("state")
                self.assertTrue(st_tab1["tabs"][0]["active"])
                self.assertEqual([(p["id"], p["mode"]) for p in st_tab1["pips"]], [(top_id, "focus")])
                app.ctl("plugins", "run", "plugin.float-pane.toggle")
                app.ctl("wait", "350")
                st_restored = app.ctl("state")
                self.assertEqual(st_restored["pips"], [])
                self.assertEqual(
                    {p["id"]: (p["cols"], p["rows"]) for p in st_restored["panes"]},
                    before_cols,
                )


if __name__ == "__main__":
    unittest.main()
