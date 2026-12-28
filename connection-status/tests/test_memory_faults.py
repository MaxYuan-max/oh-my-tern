"""Fault injection for the memory probe.

A probe that fails reports "unavailable" and what failed, never a zero or an earlier reading; an
optional part that fails keeps the reading already validated. The timeouts here are real ones, on
real child processes, with the budget shortened.
"""
import ast
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest.mock import patch

import hosts_fixture  # noqa: F401 — writes the generic hosts.json and sets its env vars

SOURCE = Path(__file__).resolve().parents[1] / "memory_probe.py"
GiB = 1024 ** 3
UNLIMITED = 9223372036854771712
STAT = "total_rss {}\ntotal_cache {}\ntotal_inactive_file {}\ntotal_swap 123\nhierarchical_memory_limit {}\n".format(
    3 * GiB, 2 * GiB, GiB, 8 * GiB)
# Stands in for ssh and the collector behind it: takes the collector's code from its input as the
# host's python3 would, then answers the requests that follow as the `mode` file says.
FAKE_SSH = r'''
import json, os, re, sys, time
state = os.environ["FAKE_SSH_STATE"]
calls = os.path.join(state, "calls")
count = int(open(calls).read()) + 1 if os.path.exists(calls) else 1
open(calls, "w").write(str(count))
mode = open(os.path.join(state, "mode")).read()
def say(value, **more):
    print(json.dumps(dict(value, **more)), flush=True)
if mode == "refused":
    sys.exit(255)
if mode == "garbage":
    print("Welcome to build-a\nnot json")
    sys.exit(0)
if mode == "flood":
    sys.stdout.write("x" * 300000 + "\n")
    sys.stdout.flush()
    time.sleep(30)
if mode == "banner":
    print("Welcome to build-a", flush=True)
sys.stdin.buffer.read(int(re.search(r"read\((\d+)\)", sys.argv[-1]).group(1)))
asked = 0
for line in iter(sys.stdin.buffer.readline, b""):
    seq, asked = line.decode().strip(), asked + 1
    reading = {"used_bytes": (count * 100 + asked) * 1024, "total_bytes": 1 << 30, "scope": "container-cache", "source": "cgroup"}
    complete = dict(reading, processes=[], process_count=0, apps=[])
    if mode == "stall" or (mode == "stall-once" and count == 1):
        time.sleep(30)
    elif mode == "stall-after-reading":
        say(reading, seq=seq)
        time.sleep(30)
    elif mode == "cut-off":
        say(reading, seq=seq)
        sys.stdout.write('{"used_bytes": 99, "seq": "%s", "proc' % seq)
        sys.stdout.flush()
        time.sleep(30)
    elif mode == "die-after-reading":
        say(reading, seq=seq)
        sys.exit(1)
    elif mode == "host-failure":
        say({"kind": "read", "reason": "无法读取 cgroup", "source": "cgroup", "detail": "EACCES"}, seq=seq, done=True)
    elif mode == "dies-on-second" and count == 1 and asked == 2:
        sys.exit(0)
    elif mode == "slow-second" and asked == 2:
        time.sleep(1.5)
        say(complete, seq=seq, done=True)
    else:
        say(reading, seq=seq)
        say(complete, seq=seq, done=True)
    if mode == "dies-between":
        sys.exit(0)
'''


def load(name="memory_probe_faults"):
    spec = importlib.util.spec_from_file_location(name, SOURCE)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


probe = load()


def container_root(root, used, limit, stat=STAT):
    """A /proc and a Docker-style mount that shows only the container's own memory cgroup."""
    proc = root / "proc"
    (proc / "self").mkdir(parents=True)
    (proc / "self/cgroup").write_text("10:memory:/docker/a\n9:cpu,cpuacct:/docker/a\n")
    (proc / "self/mountinfo").write_text(
        "12 10 0:3 /docker/a {} ro - cgroup cgroup rw,memory\n".format(root / "memory"))
    (root / "memory").mkdir()
    (root / "memory/memory.usage_in_bytes").write_text("{}\n".format(used))
    (root / "memory/memory.limit_in_bytes").write_text("{}\n".format(limit))
    if stat is not None:
        (root / "memory/memory.stat").write_text(stat)
    return proc


def vm_stat():
    return ("Mach Virtual Memory Statistics: (page size of 4096 bytes)\nAnonymous pages: 6.\nPages purgeable: 0.\n"
            "Pages wired down: 2.\nPages occupied by compressor: 1.\nFile-backed pages: 1.\n")


class RemoteFaultTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory(prefix="memory-faults-")
        self.addCleanup(directory.cleanup)
        self.state = Path(directory.name)
        (self.state / "ssh.py").write_text(FAKE_SSH)
        for patcher in (patch.object(probe, "SSH", [sys.executable, str(self.state / "ssh.py")]),
                        patch.object(probe, "BUDGET", 1.0),
                        patch.dict(os.environ, {"FAKE_SSH_STATE": str(self.state)})):
            patcher.start()
            self.addCleanup(patcher.stop)

    def mode(self, mode):
        (self.state / "mode").write_text(mode)
        if (self.state / "calls").exists():
            (self.state / "calls").unlink()

    def sample(self, mode):
        self.mode(mode)
        return probe.probe("build-a")

    def failure(self, mode):
        with self.assertRaises(probe.Failure) as failed:
            self.sample(mode)
        self.assertNotIn("used_bytes", failed.exception.report)
        return failed.exception.report

    def host(self, mode):
        self.mode(mode)
        host = probe.Remote("build-a", "container")
        self.addCleanup(host.close)

        def sample():
            with patch.object(probe, "deadline", time.monotonic() + probe.BUDGET):
                return host.sample()
        return sample

    def calls(self):
        return int((self.state / "calls").read_text())

    def test_a_late_required_reading_is_a_timeout_within_the_budget(self):
        started = time.monotonic()
        report = self.failure("stall")
        self.assertLess(time.monotonic() - started, 1.0 + 1)
        self.assertEqual((report["kind"], report["source"]), ("timeout", "ssh"))

    def test_a_session_is_kept_and_every_sample_over_it_is_a_new_reading(self):
        sample = self.host("ok")
        readings = [sample() for _ in range(3)]
        self.assertEqual(self.calls(), 1)
        self.assertEqual([reading["used_bytes"] for reading in readings], [101 * 1024, 102 * 1024, 103 * 1024])
        for reading in readings:
            self.assertEqual(reading["processes"], [])
            for absent in ("seq", "done", "attempts", "process_reason"):
                self.assertNotIn(absent, reading)

    def test_a_session_that_is_slow_once_is_asked_again_and_its_late_answer_is_not_the_next_one(self):
        sample = self.host("slow-second")
        self.assertEqual(sample()["used_bytes"], 101 * 1024)
        with self.assertRaises(probe.Failure) as failed:
            sample()
        self.assertEqual((failed.exception.report["kind"], failed.exception.report["attempts"]), ("timeout", 1))
        self.assertEqual(sample()["used_bytes"], 103 * 1024)
        self.assertEqual(self.calls(), 1)

    def test_a_session_that_stays_silent_is_replaced_after_its_second_late_sample(self):
        sample = self.host("stall-once")
        for _ in range(2):
            with self.assertRaises(probe.Failure) as failed:
                sample()
            self.assertEqual(failed.exception.report["kind"], "timeout")
            self.assertEqual(self.calls(), 1)
        self.assertEqual(sample()["used_bytes"], 201 * 1024)
        self.assertEqual(self.calls(), 2)

    def test_a_kept_session_that_breaks_is_replaced_once_within_the_same_sample(self):
        sample = self.host("dies-on-second")
        self.assertEqual(sample()["used_bytes"], 101 * 1024)
        reading = sample()
        self.assertEqual((reading["used_bytes"], reading["attempts"]), (201 * 1024, 2))
        self.assertEqual(self.calls(), 2)

    def test_a_session_that_ended_between_samples_is_replaced_without_a_failure(self):
        sample = self.host("dies-between")
        self.assertEqual(sample()["used_bytes"], 101 * 1024)
        time.sleep(0.3)
        reading = sample()
        self.assertEqual(reading["used_bytes"], 201 * 1024)
        self.assertNotIn("attempts", reading)

    def test_a_late_process_inventory_keeps_the_validated_reading(self):
        sample = self.sample("stall-after-reading")
        self.assertEqual(self.calls(), 1)
        self.assertEqual((sample["used_bytes"], sample["total_bytes"], sample["source"]), (101 * 1024, 1 << 30, "cgroup"))
        self.assertEqual(sample["process_reason"], "进程列表超时")
        for absent in ("processes", "apps", "process_count", "attempts", "seq"):
            self.assertNotIn(absent, sample)

    def test_a_line_cut_off_at_the_deadline_is_not_a_reading(self):
        self.assertEqual(self.sample("cut-off")["used_bytes"], 101 * 1024)

    def test_a_collector_that_dies_after_the_reading_keeps_it(self):
        sample = self.sample("die-after-reading")
        self.assertEqual(self.calls(), 1)
        self.assertEqual(sample["used_bytes"], 101 * 1024)
        self.assertEqual(sample["process_reason"], "进程列表读取失败")

    def test_exit_status_unparsable_and_oversized_output_are_told_apart_and_not_retried(self):
        for mode, kind, fields in (("refused", "exit", {"code": 255, "source": "ssh"}),
                                   ("garbage", "invalid", {"source": "ssh"}), ("flood", "output", {})):
            with self.subTest(mode=mode):
                report = self.failure(mode)
                self.assertEqual(self.calls(), 1)
                self.assertEqual(report["kind"], kind)
                self.assertEqual({key: report[key] for key in fields}, fields)
                self.assertNotIn("attempts", report)

    def test_a_login_banner_before_the_sample_is_ignored(self):
        self.assertEqual(self.sample("banner")["used_bytes"], 101 * 1024)

    def test_the_hosts_own_failure_is_passed_on_with_its_source_and_its_session_is_kept(self):
        sample = self.host("host-failure")
        for _ in range(2):
            with self.assertRaises(probe.Failure) as failed:
                sample()
            report = failed.exception.report
            self.assertEqual((report["kind"], report["source"], report["reason"], report["detail"]),
                             ("read", "cgroup", "无法读取 cgroup", "EACCES"))
        self.assertEqual(self.calls(), 1)


class ContainerFaultTests(unittest.TestCase):
    def files(self, proc):
        files = probe.container_files(proc)
        self.addCleanup(lambda: [stream.close() for stream in files if stream])
        return files

    def test_a_broken_old_helper_is_never_started(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bin").mkdir()
            for helper in (root / "bin/container-usage", root / "configured-helper"):
                helper.write_text("#!/bin/sh\ntouch '{}'\nexit 7\n".format(root / "helper-ran"))
                helper.chmod(0o755)
            config = root / "hosts.json"
            config.write_text(json.dumps({"container_usage": str(root / "configured-helper"), "hosts": []}))
            container_root(root, 6 * GiB, 8 * GiB)
            with patch.dict(os.environ, {"CONNECTION_STATUS_CONFIG": str(config), "HOME": str(root)}):
                fresh = load("memory_probe_broken_helper")
                with patch.object(fresh, "container_directories", return_value=[root / "memory"]), \
                     patch.object(fresh, "linux_processes", return_value=([], 0, [])), \
                     patch.object(subprocess, "Popen", side_effect=AssertionError("started a program")):
                    sample = fresh.probe("container")
            self.assertEqual((sample["used_bytes"], sample["total_bytes"], sample["working_set_bytes"]),
                             (6 * GiB, 8 * GiB, 5 * GiB))
            self.assertEqual(sample["source"], "cgroup")
            self.assertFalse((root / "helper-ran").exists())

    def test_the_files_are_looked_up_once_and_read_again_for_every_sample(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            files = self.files(container_root(root, 6 * GiB, 8 * GiB))
            with patch.object(probe.os, "open", side_effect=AssertionError("looked a path up again")), \
                 patch.object(probe.Path, "read_text", autospec=True, side_effect=AssertionError("looked a path up again")):
                self.assertEqual(probe.container_sample(lambda sample: None, files)["used_bytes"], 6 * GiB)
                (root / "memory/memory.usage_in_bytes").write_text("{}\n".format(7 * GiB))
                sample = probe.container_sample(lambda sample: None, files)
            self.assertEqual((sample["used_bytes"], sample["working_set_bytes"]), (7 * GiB, 6 * GiB))

    def test_the_reading_is_reported_before_memory_stat_and_outlives_its_loss(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            proc = container_root(root, 6 * GiB, 8 * GiB)
            stages = []
            sample = probe.container_sample(stages.append, self.files(proc))
            self.assertEqual([(stage["used_bytes"], stage["total_bytes"]) for stage in stages], [(6 * GiB, 8 * GiB)])
            self.assertNotIn("working_set_bytes", stages[0])
            self.assertEqual((sample["working_set_bytes"], sample["swap_used_bytes"]), (5 * GiB, 123))
            (root / "memory/memory.stat").unlink()
            files = self.files(proc)
            self.assertIsNone(files[2])
            sample = probe.container_sample(stages.append, files)
            self.assertEqual((sample["used_bytes"], sample["total_bytes"], sample["available_bytes"]),
                             (6 * GiB, 8 * GiB, 2 * GiB))
            self.assertEqual([part["id"] for part in sample["breakdown"]], ["used", "headroom"])
            for absent in ("working_set_bytes", "swap_used_bytes"):
                self.assertNotIn(absent, sample)

    def test_a_limit_that_only_an_ancestor_sets_comes_from_memory_stat(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            proc = container_root(root, GiB, UNLIMITED, "hierarchical_memory_limit {}\n".format(4 * GiB))
            stages = []
            self.assertEqual(probe.container_sample(stages.append, self.files(proc))["total_bytes"], 4 * GiB)
            self.assertEqual(stages, [])

    def test_a_missing_or_invalid_required_counter_is_unavailable_not_zero_or_host_memory(self):
        cases = (("memory.usage_in_bytes", None, "read", "ENOENT"),
                 ("memory.limit_in_bytes", None, "read", "ENOENT"),
                 ("memory.usage_in_bytes", "unknown\n", "invalid", "Invalid cgroup counter"),
                 ("memory.limit_in_bytes", "{}\n".format(UNLIMITED), "invalid", "No finite cgroup memory limit"))
        for name, content, kind, detail in cases:
            with self.subTest(name=name, content=content), TemporaryDirectory() as directory:
                root = Path(directory)
                container_root(root, 6 * GiB, 8 * GiB, stat="total_rss 5\n")
                if content is None:
                    (root / "memory" / name).unlink()
                else:
                    (root / "memory" / name).write_text(content)
                with patch.object(probe, "container_directories", return_value=[root / "memory"]), \
                     patch.object(probe, "linux_processes", side_effect=AssertionError("inventory without a reading")), \
                     patch.object(probe, "execute", side_effect=AssertionError("ran a program")), \
                     self.assertRaises(probe.Failure) as failed:
                    probe.probe("container")
                report = failed.exception.report
                self.assertEqual((report["kind"], report["source"], report["detail"]), (kind, "cgroup", detail))
                self.assertNotIn("used_bytes", report)


class BudgetTests(unittest.TestCase):
    def test_a_spent_budget_starts_nothing(self):
        with patch.object(probe, "deadline", time.monotonic() - 1), \
             patch.object(subprocess, "Popen", side_effect=AssertionError("started a program")):
            self.assertEqual(probe.execute(["/usr/bin/true"]), (None, b"", True))
            with self.assertRaises(probe.Failure) as failed:
                probe.run(["/usr/bin/true"])
        self.assertEqual(failed.exception.report["kind"], "timeout")

    def test_timeout_exit_status_signal_and_a_missing_program_are_told_apart(self):
        python = [sys.executable, "-c"]
        cases = ((python + ["import time; time.sleep(30)"], "timeout", {}),
                 (python + ["import sys; sys.exit(7)"], "exit", {"code": 7}),
                 (python + ["import os, signal; os.kill(os.getpid(), signal.SIGKILL)"], "exit", {"code": -9}),
                 (["/nonexistent/memory-helper"], "spawn", {"detail": "ENOENT", "source": "memory-helper"}))
        with patch.object(probe, "ATTEMPT", 0.5), patch.object(probe, "deadline", float("inf")):
            for argv, kind, fields in cases:
                with self.subTest(kind=kind, fields=fields):
                    with self.assertRaises(probe.Failure) as failed:
                        probe.run(argv)
                    report = failed.exception.report
                    self.assertEqual(report["kind"], kind)
                    self.assertEqual({key: report[key] for key in fields}, fields)
            self.assertEqual(probe.run(python + ["print('ok')"]), "ok\n")
            self.assertEqual(probe.run(python + ["print('ok')"], binary=True), b"ok\n")

    def test_macos_optional_timeouts_keep_the_validated_reading(self):
        def fake_run(argv, source=None, binary=False):
            if argv[-1] == "hw.memsize":
                return str(10 * 4096)
            if argv == ["/usr/bin/vm_stat"]:
                return vm_stat()
            name = Path(argv[0]).name
            raise probe.Failure("timeout", name + " 超时", name)
        with patch.object(probe.sys, "platform", "darwin"), patch.object(probe, "run", side_effect=fake_run):
            sample = probe.probe("local")
        self.assertEqual((sample["used_bytes"], sample["total_bytes"], sample["source"]), (9 * 4096, 10 * 4096, "vm_stat"))
        self.assertEqual(sample["pressure"], "unknown")
        self.assertEqual(sample["process_reason"], "ps 超时")
        for absent in ("swap_used_bytes", "swap_total_bytes", "processes", "apps"):
            self.assertNotIn(absent, sample)

    def test_a_required_macos_read_that_times_out_is_unavailable_and_not_repeated(self):
        def fake_run(argv, source=None, binary=False):
            if argv[-1] == "hw.memsize":
                return str(10 * 4096)
            raise probe.Failure("timeout", "vm_stat 超时", "vm_stat")
        with patch.object(probe.sys, "platform", "darwin"), patch.object(probe, "run", side_effect=fake_run) as run, \
             self.assertRaises(probe.Failure) as failed:
            probe.probe("local")
        self.assertEqual(run.call_count, 2)
        self.assertEqual((failed.exception.report["kind"], failed.exception.report["source"]), ("timeout", "vm_stat"))


class CollectorTests(unittest.TestCase):
    def test_the_host_answers_every_request_and_starts_over_after_a_failure(self):
        opened = []

        class Sampler:
            def __init__(self, target):
                opened.append(target)
                if len(opened) == 1:
                    raise probe.Failure("read", "无法读取 cgroup", "cgroup", detail="ENOENT")

            def take(self, emit):
                emit({"used_bytes": 1})
                return {"used_bytes": 1, "processes": []}

            def close(self):
                opened.append("closed")

        answers = []
        with patch.object(probe, "Sampler", Sampler):
            probe.serve("container", [b"1\n", b"2\n", b"3\n"], answers.append)
        self.assertEqual(answers, [
            {"kind": "read", "reason": "无法读取 cgroup", "source": "cgroup", "detail": "ENOENT", "seq": "1", "done": True},
            {"used_bytes": 1, "seq": "2"}, {"used_bytes": 1, "processes": [], "seq": "2", "done": True},
            {"used_bytes": 1, "seq": "3"}, {"used_bytes": 1, "processes": [], "seq": "3", "done": True},
        ])
        self.assertEqual(opened, ["container", "container"])

    def test_the_collector_starts_from_its_code_on_the_connection_and_then_reads_requests(self):
        code = SOURCE.read_bytes()
        start = 'import sys;exec(compile(sys.stdin.buffer.read({}),"memory_probe","exec"))'.format(len(code))
        result = subprocess.run([sys.executable, "-c", start, "--serve", "local"], input=code + b"1\n2\n",
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        lines = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([line["seq"] for line in lines if line.get("done")], ["1", "2"])
        for line in lines:
            self.assertIn("used_bytes", line)
        self.assertNotIn("processes", lines[0])
        self.assertIn("processes", lines[-1])

    def test_the_collector_parses_as_python_3_6(self):
        # It is sent to python3 on hosts that still run 3.6.
        ast.parse(SOURCE.read_text(), feature_version=(3, 6))


class FollowerTests(unittest.TestCase):
    def test_every_request_is_answered_with_one_line_until_requests_stop(self):
        samples = iter([{"used_bytes": 1}, probe.Failure("timeout", "SSH 读取超时", "ssh", attempts=1), {"used_bytes": 3}])
        closed = []

        class Remote:
            def __init__(self, destination, kind):
                self.arguments = (destination, kind)

            def sample(self):
                value = next(samples)
                if isinstance(value, Exception):
                    raise value
                return value

            def close(self):
                closed.append(self.arguments)

        requests = iter([True, True, True, False])
        answers = []
        with patch.object(probe, "Remote", Remote):
            probe.follow("build-a", lambda: next(requests), answers.append)
        self.assertEqual([answer.get("used_bytes") for answer in answers], [1, None, 3])
        self.assertEqual((answers[1]["kind"], answers[1]["source"], answers[1]["attempts"]), ("timeout", "ssh", 1))
        for answer in answers:
            self.assertIsInstance(answer["elapsed_ms"], int)
        self.assertEqual(closed, [("build-a", "container")])

    def lines(self, *arguments, stdin=b""):
        result = subprocess.run([sys.executable, str(SOURCE), *arguments], input=stdin, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=30)
        return result.returncode, [json.loads(line) for line in result.stdout.splitlines()]

    def test_a_follower_ends_with_its_input_and_answers_an_unconfigured_host_with_a_failure(self):
        status, lines = self.lines("--follow", "removed-host", stdin=b"\n\n")
        self.assertEqual(status, 0)
        self.assertGreaterEqual(len(lines), 1)
        for line in lines:
            self.assertEqual((line["kind"], line["source"], line["detail"]), ("config", "config", "removed-host"))
            self.assertNotIn("used_bytes", line)

    def test_a_follower_that_is_told_to_stop_closes_its_session_and_exits_cleanly(self):
        process = subprocess.Popen([sys.executable, str(SOURCE), "--follow", "removed-host"], stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        with process:
            process.stdin.write(b"\n")
            process.stdin.flush()
            self.assertEqual(json.loads(process.stdout.readline())["kind"], "config")
            process.send_signal(signal.SIGTERM)
            self.assertEqual(process.wait(timeout=10), 0)

    def test_a_single_sample_is_one_line_with_its_kind_source_and_elapsed_time(self):
        status, lines = self.lines("removed-host")
        self.assertEqual((status, len(lines)), (1, 1))
        self.assertEqual((lines[0]["kind"], lines[0]["source"], lines[0]["detail"]), ("config", "config", "removed-host"))
        self.assertIsInstance(lines[0]["elapsed_ms"], int)
        status, lines = self.lines("local")
        self.assertEqual((status, len(lines)), (0, 1))
        self.assertIn("processes", lines[0])
        self.assertIsInstance(lines[0]["elapsed_ms"], int)


if __name__ == "__main__":
    unittest.main()
