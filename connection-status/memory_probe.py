"""Read the selected host's RAM and top resident-memory processes without changing Tern panes."""
import argparse
import errno
import json
import heapq
import os
from pathlib import Path
import re
import select
import shlex
import signal
import struct
import subprocess
import sys
import time

SSH = ["/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
       "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=1"]
# window.luau gives a sample 10 s and can then only say that it timed out. One sample, a replaced
# session included, is answered within BUDGET seconds so that a failure still names its cause.
BUDGET = 9.0
# One local command: sysctl, vm_stat or ps.
ATTEMPT = 6.0
# A follower that is not asked any more ends itself, and with it the SSH session and the host's collector.
IDLE = 300.0
# A sample is a few KiB even with twenty long executable paths.
OUTPUT_LIMIT = 256 * 1024
# cgroup v1 writes "no limit" as a page-rounded signed 64-bit maximum.
UNLIMITED = 1 << 60
deadline = float("inf")


class Failure(Exception):
    """No reading. `reason` is the card's few words; kind, source and the other fields go to the log."""

    def __init__(self, kind, reason, source, **fields):
        super().__init__(reason)
        self.report = dict(fields, kind=kind, reason=reason, source=source)


def host_config():
    """This file is also piped to `python3 -` over SSH, so it must stand alone.

    The remote side only receives a target of "local" or "container" and never
    needs this file; the local side reads the installation's hosts.json.
    """
    path = Path(os.environ.get("CONNECTION_STATUS_CONFIG") or
                Path.home() / "Library/Application Support/Tern/plugin-data/connection-status/hosts.json")
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return {}


CONFIG = host_config()
# Names match TUNNEL_HOSTS in window.luau. Each entry names the SSH destination
# from the user's own SSH configuration and the memory accounting it uses:
# "container" reads its cgroup's own charge and limit, "linux" reads
# /proc/meminfo. Nothing is installed on the remote side.
TARGETS = {}
for _host in (CONFIG.get("hosts") or []):
    _memory = _host.get("memory") if isinstance(_host, dict) else None
    if isinstance(_memory, dict) and _memory.get("ssh") and _host.get("name"):
        TARGETS[str(_host["name"])] = (str(_memory["ssh"]), _memory.get("kind") or "linux")


def memory(used, total, scope):
    if type(used) is not int or type(total) is not int or used < 0 or total <= 0:
        raise ValueError("Invalid memory counters")
    # A lowered cgroup limit can temporarily be below its charged usage.
    return {"used_bytes": used, "total_bytes": total, "ratio": used / total,
            "scope": scope, "pressure": "unknown"}


def component(identifier, label, value, included):
    return {"id": identifier, "label": label, "bytes": value, "included": included}


def counter(text):
    value = text.strip()
    if not re.fullmatch(r"[0-9]+", value):
        raise ValueError("Invalid cgroup counter")
    return int(value)


def container_memory(usage_text, limit_text, stat_text=None):
    """Keep charged usage and report a working-set estimate when possible."""
    counters = {}
    keys = ("total_rss", "total_cache", "total_swap", "total_inactive_file", "hierarchical_memory_limit")
    for line in (stat_text or "").splitlines():
        fields = line.split()
        if len(fields) == 2 and fields[0] in keys and fields[1].isdecimal():
            counters[fields[0]] = int(fields[1])
    # An ancestor's limit binds this cgroup as well, even one above the visible mount;
    # memory.stat carries the tightest of them.
    limits = [limit for limit in (counter(limit_text), counters.get("hierarchical_memory_limit"))
              if limit is not None and limit < UNLIMITED]
    if not limits:
        # A cgroup without a limit has no total here; host MemTotal is not its quota.
        raise ValueError("No finite cgroup memory limit")
    sample = memory(counter(usage_text), min(limits), "container-cache")
    sample["platform"] = "linux"
    used, total = sample["used_bytes"], sample["total_bytes"]
    # This is remaining quota, not a claim about physically reclaimable memory.
    headroom = max(total - used, 0)
    sample["available_bytes"] = headroom

    # Match docker stats on cgroup v1. Charge and memory.stat come from separate
    # snapshots; when the subtraction isn't credible, leave the estimate absent.
    inactive_file = counters.get("total_inactive_file")
    if inactive_file is not None and inactive_file < used:
        sample["working_set_bytes"] = used - inactive_file
    parts = []
    for key, identifier, label in (("total_rss", "rss", "RSS"), ("total_cache", "cache", "Cache")):
        if key in counters:
            parts.append(component(identifier, label, counters[key], True))
    known = sum(part["bytes"] for part in parts)
    # The charge and memory.stat are separate snapshots; don't graph inconsistent totals.
    if parts and known <= used:
        parts.append(component("other", "Other", used - known, True))
    else:
        parts = [component("used", "Used", used, True)]
    sample["breakdown"] = parts + [component("headroom", "Headroom", headroom, False)]
    # Only a present cgroup counter is evidence of swap use; an absent one is not zero.
    if "total_swap" in counters:
        sample["swap_used_bytes"] = counters["total_swap"]
    # v1's memsw limit combines RAM and swap and is not a swap capacity.
    return sample


def linux_memory(text):
    counters = {}
    for line in text.splitlines():
        match = re.fullmatch(r"(MemTotal|MemAvailable|AnonPages|SwapTotal|SwapFree):\s+(\d+)\s+kB\s*", line)
        if match:
            counters[match[1]] = int(match[2]) * 1024
    available = counters["MemAvailable"]
    sample = memory(counters["MemTotal"] - available, counters["MemTotal"], "system")
    sample["platform"] = "linux"
    sample["available_bytes"] = available
    used = sample["used_bytes"]
    anonymous = counters.get("AnonPages")
    if anonymous is not None and anonymous <= used:
        parts = [component("anonymous", "Anonymous", anonymous, True),
                 component("other", "Other", used - anonymous, True)]
    else:
        parts = [component("used", "Used", used, True)]
    # Linux's cache counters overlap its MemAvailable estimate and are not stackable here.
    sample["breakdown"] = parts + [component("available", "Available", available, False)]
    if "SwapTotal" in counters:
        sample["swap_total_bytes"] = counters["SwapTotal"]
        if "SwapFree" in counters and counters["SwapFree"] <= counters["SwapTotal"]:
            sample["swap_used_bytes"] = counters["SwapTotal"] - counters["SwapFree"]
    return sample


def linux_psi(text):
    """Return valid host PSI 10-second stall percentages without inventing a level."""
    result = {}
    seen = set()
    for line in text.splitlines():
        fields = line.split()
        if not fields or fields[0] not in ("some", "full"):
            continue
        kind = fields[0]
        key = "pressure_{}_avg10".format(kind)
        if kind in seen:
            result.pop(key, None)
            continue
        seen.add(kind)
        values = [field[6:] for field in fields[1:] if field.startswith("avg10=")]
        if len(values) != 1 or not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?", values[0]):
            continue
        value = float(values[0])
        if value <= 100:
            result[key] = value
    return result


def macos_memory(total_text, vm_text):
    """Estimate used as app+wired+physical compressed; available is its complement."""
    page = re.search(r"page size of (\d+) bytes", vm_text)
    if not page or int(page[1]) <= 0:
        raise ValueError("vm_stat did not report its page size")
    page_size = int(page[1])
    counters = {key: int(value) for key, value in re.findall(
        r"^(Anonymous pages|Pages purgeable|Pages wired down|Pages occupied by compressor|File-backed pages):\s+(\d+)\.",
        vm_text, re.MULTILINE)}
    anonymous = counters["Anonymous pages"]
    purgeable = counters["Pages purgeable"]
    if purgeable > anonymous:
        raise ValueError("Inconsistent macOS purgeable pages")
    app = (anonymous - purgeable) * page_size
    wired = counters["Pages wired down"] * page_size
    compressed = counters["Pages occupied by compressor"] * page_size
    total = int(total_text.strip())
    used = app + wired + compressed
    if used > total:
        raise ValueError("Inconsistent macOS memory counters")
    sample = memory(used, total, "system")
    sample["platform"] = "darwin"
    available = total - used
    sample["available_bytes"] = available
    parts = [component("app", "App", app, True), component("wired", "Wired", wired, True),
             component("compressed", "Compressed", compressed, True)]
    if "File-backed pages" in counters:
        cached = (counters["File-backed pages"] + purgeable) * page_size
        # Cached is part of available, not another contribution to used or total.
        if cached <= available:
            parts.append(component("cached", "Cached", cached, False))
    sample["breakdown"] = parts
    return sample


def macos_pressure(text):
    # kern.memorystatus_vm_pressure_level uses Darwin's dispatch pressure flags.
    return {"1": "normal", "2": "warning", "4": "critical"}.get(text.strip(), "unknown")


def macos_swap(data):
    # sysctl -b vm.swapusage exposes xsw_usage in bytes, without display rounding.
    layout = "=QQQII"
    if len(data) != struct.calcsize(layout):
        raise ValueError("Invalid macOS swap counters")
    total, _available, used, _page_size, _encrypted = struct.unpack(layout, data)
    if used > total:
        raise ValueError("Invalid macOS swap counters")
    return {"swap_used_bytes": used, "swap_total_bytes": total}


def ended(name, status):
    return "{} 被信号 {} 终止".format(name, -status) if status < 0 else "{} 退出码 {}".format(name, status)


def execute(argv, source=None):
    """Run one read-only command inside the budget: its exit status, its output, and whether the deadline ended it."""
    limit = min(ATTEMPT, deadline - time.monotonic())
    if limit <= 0:
        return None, b"", True
    name = Path(argv[0]).name
    try:
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL if source is None else subprocess.PIPE,
                                   stdout=subprocess.PIPE)
    except OSError as error:
        raise Failure("spawn", "无法启动 " + name, name, detail=errno.errorcode.get(error.errno, "?"))
    expired = False
    with process:
        try:
            stdout, _ = process.communicate(None if source is None else source.encode(), timeout=limit)
        except subprocess.TimeoutExpired:
            expired = True
            process.kill()
            try:
                # What it wrote before the deadline may already hold a validated reading.
                stdout, _ = process.communicate(timeout=0.5)
            except subprocess.TimeoutExpired:
                stdout = b""
    if len(stdout) > OUTPUT_LIMIT:
        raise Failure("output", name + " 输出超限", name)
    return process.returncode, stdout, expired


def run(argv, source=None, binary=False):
    status, stdout, expired = execute(argv, source)
    name = Path(argv[0]).name
    if expired:
        raise Failure("timeout", name + " 超时", name)
    if status:
        raise Failure("exit", ended(name, status), name, code=status)
    return stdout if binary else stdout.decode("utf-8", "replace")


def memory_cgroup(text):
    for line in text.splitlines():
        fields = line.split(":", 2)
        if len(fields) == 3 and "memory" in fields[1].split(",") and fields[2].startswith("/"):
            return fields[2].rstrip("/") or "/"
    raise ValueError("Memory cgroup is not readable")


def in_cgroup(path, parent):
    return path == parent or path.startswith(parent.rstrip("/") + "/")


def container_directories(root=Path("/proc")):
    """Locate this process's cgroup-v1 memory directory, including bind-mounted roots, most specific first."""
    group = memory_cgroup((root / "self/cgroup").read_text())
    candidates = []
    for line in (root / "self/mountinfo").read_text().splitlines():
        before, separator, after = line.partition(" - ")
        left, right = before.split(), after.split()
        if not separator or len(left) < 5 or len(right) < 3 or right[0] != "cgroup":
            continue
        if "memory" not in right[2].split(","):
            continue
        unescape = lambda value: re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), value)
        mount_root = unescape(left[3]).rstrip("/") or "/"
        mount_point = unescape(left[4])
        if not mount_root.startswith("/") or not mount_point.startswith("/") or not in_cgroup(group, mount_root):
            continue
        relative = group[len(mount_root.rstrip("/")):].lstrip("/")
        candidates.append((len(mount_root), Path(mount_point) / relative))
    if not candidates:
        raise ValueError("Memory cgroup mount is not readable")
    return [path for _, path in sorted(candidates, key=lambda candidate: candidate[0], reverse=True)]


def container_files(root=Path("/proc")):
    """Open this process's cgroup-v1 charge, limit and memory.stat (None if it cannot be opened), to be read again and again.

    On a loaded host every lookup of a path under the cgroup mount has taken up to 2 s. Reading an
    open file again takes none, so the directory is looked up once and the files stay open.
    """
    error = None
    for directory in container_directories(root):
        files = []
        try:
            handle = os.open(str(directory), os.O_RDONLY)
            try:
                for name in ("memory.usage_in_bytes", "memory.limit_in_bytes", "memory.stat"):
                    try:
                        descriptor = os.open(name, os.O_RDONLY, dir_fd=handle)
                        try:
                            files.append(open(descriptor, "rb", buffering=0))
                        except OSError:
                            os.close(descriptor)
                            raise
                    except OSError:
                        if name != "memory.stat":
                            raise
                        files.append(None)
                return files
            finally:
                os.close(handle)
        except OSError as failure:
            error = failure
            for stream in files:
                stream.close()
    raise error


def reread(stream):
    return os.pread(stream.fileno(), 1 << 16, 0).decode()


def container_sample(emit, files):
    """Read this process's own cgroup: no helper program, no CPU counters and no sampling wait.

    The charge and the limit are the reading. memory.stat refines it (an ancestor's tighter limit, the
    breakdown, the working set), so the reading is reported first and outlives a memory.stat that cannot be read.
    """
    usage, limit = reread(files[0]), reread(files[1])
    try:
        emit(container_memory(usage, limit))
    except ValueError:
        # No limit of its own: only memory.stat can still name an ancestor's.
        pass
    try:
        stat = reread(files[2]) if files[2] else None
    except (OSError, ValueError):
        stat = None
    return container_memory(usage, limit, stat)


def top_processes(rows):
    return heapq.nlargest(20, rows, key=lambda row: (row["rss_bytes"], -row["pid"])), len(rows)


def process_identity(row, macos):
    """Return a display-aggregation key, not proof of executable identity."""
    path = row.get("path", "")
    if not macos:
        # Top apps is a program-name view, not an executable-identity index.
        # In particular, pi and node can use the very same executable, while
        # /proc/<pid>/comm still distinguishes them. Keep exe (including a
        # " (deleted)" suffix) in the raw process record, not the app label.
        name = row.get("name", "")
        if name:
            return ("program", name), name
        return ("pid", row["pid"]), Path(path).name or str(row["pid"])
    if macos and path.startswith("/"):
        parts = Path(path).parts
        for index, part in enumerate(parts):
            if part.lower().endswith(".app") and len(part) > 4:
                bundle = str(Path(*parts[:index + 1]))
                return ("bundle", bundle), part[:-4]
        # CLI tools like opencode: the same program name may live in several
        # paths (app bundle, ~/.opencode/bin, …). Group by program name, not
        # by the literal executable path.
        name = Path(path).name
        if name:
            return ("program", name), name
    # `ps comm` without a path (e.g. `opencode` vs `/path/to/opencode`): group
    # by the bare program name so a main process and its children merge.
    if path:
        return ("program", Path(path).name), Path(path).name
    name = row.get("name", "")
    if name:
        return ("program", name), name
    # A process name alone cannot establish that two executables are the same.
    return ("pid", row["pid"]), Path(row["name"]).name or row["name"]


def grouped_processes(rows, macos=False):
    groups = {}
    for row in rows:
        key, name = process_identity(row, macos)
        if key not in groups:
            groups[key] = {"name": name, "rss_bytes": 0, "count": 0, "pid": row["pid"]}
        group = groups[key]
        group["rss_bytes"] += row["rss_bytes"]
        group["count"] += 1
        group["pid"] = min(group["pid"], row["pid"])
    names = {}
    for group in groups.values():
        names[group["name"]] = names.get(group["name"], 0) + 1
    apps = []
    for group in groups.values():
        pid = group.pop("pid")
        # Only disambiguate when two different identities share a display name.
        if names[group["name"]] > 1:
            group["name"] = "{} (PID {})".format(group["name"], pid)
        apps.append(group)
    # RSS can include shared pages in several processes; it is not a partition of used RAM.
    return sorted(apps, key=lambda group: (-group["rss_bytes"], group["name"]))[:5]


def summarize_processes(rows, macos=False):
    apps = grouped_processes(rows, macos)
    selected, count = top_processes(rows)
    return selected, count, apps


def linux_processes(root=Path("/proc"), container=False):
    group = memory_cgroup((root / "self/cgroup").read_text()) if container else None
    page_size = os.sysconf("SC_PAGE_SIZE")
    rows = []
    for entry in root.iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            if group is not None and not in_cgroup(memory_cgroup((entry / "cgroup").read_text()), group):
                continue
            rss = int((entry / "statm").read_text().split()[1]) * page_size
            name = (entry / "comm").read_text().strip()
            if not name or rss < 0:
                continue
            try:
                path = os.readlink(str(entry / "exe"))
            except OSError:
                path = ""
            rows.append({"pid": int(entry.name), "name": name, "rss_bytes": rss, "path": path})
        except (OSError, ValueError, IndexError):
            # A process may exit or be unreadable during the snapshot; never substitute host-wide data.
            continue
    return summarize_processes(rows)


def macos_processes(text):
    rows = []
    for line in text.splitlines():
        fields = line.strip().split(None, 2)
        if len(fields) != 3:
            continue
        try:
            pid, rss = int(fields[0]), int(fields[1])
        except ValueError:
            continue
        executable = fields[2]
        if pid > 0 and rss >= 0:
            rows.append({"pid": pid, "name": Path(executable).name, "rss_bytes": rss * 1024,
                         "path": executable if executable.startswith("/") else ""})
    return summarize_processes(rows, macos=True)


class Session:
    """An SSH session with the collector on a host, kept open so that a sample costs one round trip."""

    def __init__(self, destination, collector):
        # The configured Linux hosts include Python 3.6; keep the streamed collector compatible.
        code = Path(__file__).read_bytes()
        # One SSH session collects totals and processes on the same machine, with no remote installation:
        # python3 takes this file from the connection and then reads its requests from it.
        start = 'import sys;exec(compile(sys.stdin.buffer.read({}),"memory_probe","exec"))'.format(len(code))
        argv = SSH + [destination, "python3 -c {} --serve {}".format(shlex.quote(start), shlex.quote(collector))]
        try:
            self.process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        except OSError as error:
            raise Failure("spawn", "无法启动 ssh", "ssh", detail=errno.errorcode.get(error.errno, "?"))
        os.set_blocking(self.process.stdin.fileno(), False)
        self.unsent, self.unread, self.asked = code, b"", 0
        self.answered = self.late = False

    def ask(self, limit):
        """Request one sample and wait up to `limit` seconds: its newest line, and "done", "late" or "ended"."""
        self.asked += 1
        self.unsent += b"%d\n" % self.asked
        until, newest, received = time.monotonic() + limit, {}, 0
        stdin, stdout = self.process.stdin.fileno(), self.process.stdout.fileno()
        while True:
            while b"\n" in self.unread:
                line, self.unread = self.unread.split(b"\n", 1)
                try:
                    value = json.loads(line.decode("utf-8", "replace"))
                except ValueError:
                    # A login banner is not an answer.
                    continue
                # Nor is a line of an earlier request that was given up.
                if isinstance(value, dict) and value.get("seq") == str(self.asked):
                    newest = value
                    if value.get("done"):
                        return newest, "done"
            wait = until - time.monotonic()
            if wait <= 0:
                return newest, "late"
            readable, writable, _ = select.select([stdout], [stdin] if self.unsent else [], [], wait)
            if writable:
                try:
                    self.unsent = self.unsent[os.write(stdin, self.unsent):]
                except BlockingIOError:
                    pass
                except OSError:
                    # The connection is gone; reading finds its end.
                    self.unsent = b""
            if readable:
                data = os.read(stdout, 1 << 16)
                if not data:
                    return newest, "ended"
                received += len(data)
                if received > OUTPUT_LIMIT:
                    raise Failure("output", "ssh 输出超限", "ssh")
                self.unread += data

    def close(self):
        self.process.kill()
        with self.process:
            pass


class Remote:
    """A host's samples over SSH, over a session that is kept from one sample to the next."""

    def __init__(self, destination, kind):
        self.destination, self.collector = destination, "container" if kind == "container" else "local"
        self.session = None

    def sample(self):
        session, self.session = self.session, None
        if session and session.process.poll() is not None:
            # It ended between samples, which says nothing about this one.
            session.close()
            session = None
        for attempt in (1, 2):
            session = session or Session(self.destination, self.collector)
            try:
                answer, state = session.ask(deadline - time.monotonic())
            except Failure:
                session.close()
                raise
            answer.pop("seq", None)
            reading, reason = "used_bytes" in answer, isinstance(answer.get("reason"), str)
            if state == "done" and (reading or reason):
                del answer["done"]
                session.answered, session.late, self.session = True, False, session
                if reason:
                    raise passed_on(answer)
                if attempt > 1:
                    answer["attempts"] = attempt
                return answer
            status = None
            if state == "late" and not session.late:
                # Slow is not broken, and a new session would have to start from nothing: this one is asked once more.
                session.late, self.session = True, session
            else:
                if state == "ended":
                    try:
                        status = session.process.wait(timeout=1)
                    except subprocess.TimeoutExpired:
                        pass
                session.close()
            if reading:
                # The reading was validated before the deadline or the failure; only the inventory is missing.
                answer["process_reason"] = "进程列表超时" if state == "late" else "进程列表读取失败"
                return answer
            if state == "late":
                raise Failure("timeout", "SSH 读取超时", "ssh", attempts=attempt)
            if session.answered and attempt == 1:
                # Reading is idempotent: a kept session that broke is replaced once, within this sample.
                session = None
                continue
            # A session of this sample ended: the host answered or SSH gave up, and asking again would end the same way.
            if reason:
                raise passed_on(answer)
            if status:
                raise Failure("exit", ended("ssh", status), "ssh", code=status)
            raise Failure("invalid", "远端输出无法解析", "ssh")

    def close(self):
        if self.session:
            self.session.close()
            self.session = None


def passed_on(answer):
    return Failure(str(answer.get("kind") or "remote")[:20], answer["reason"][:120],
                   str(answer.get("source") or "ssh")[:20], detail=str(answer.get("detail") or "")[:200])


def checked(source, read):
    try:
        return read()
    except OSError as error:
        raise Failure("read", "无法读取 " + source, source, detail=errno.errorcode.get(error.errno, "?"))
    except (ValueError, KeyError) as error:
        raise Failure("invalid", source + " 读数无效", source, detail=" ".join(str(error).split())[:200])


class Sampler:
    """One machine's samples. What can stay open between them is opened here, once."""

    def __init__(self, target):
        self.container = target == "container"
        self.macos = not self.container and sys.platform == "darwin"
        self.source = "cgroup" if self.container else "vm_stat" if self.macos else "meminfo"
        self.files = checked(self.source, container_files) if self.container else []

    def required(self, validated):
        if self.container:
            # Do not substitute host MemTotal or a working-set estimate if this cgroup cannot be read.
            return container_sample(validated, self.files)
        if self.macos:
            return macos_memory(run(["/usr/sbin/sysctl", "-n", "hw.memsize"]), run(["/usr/bin/vm_stat"]))
        return linux_memory(Path("/proc/meminfo").read_text())

    def take(self, emit=lambda sample: None):
        def validated(sample):
            sample["source"] = self.source
            emit(sample)

        sample = checked(self.source, lambda: self.required(validated))
        validated(sample)
        if self.macos:
            try:
                sample["pressure"] = macos_pressure(run(["/usr/sbin/sysctl", "-n", "kern.memorystatus_vm_pressure_level"]))
            except Failure:
                pass
            try:
                sample.update(macos_swap(run(["/usr/sbin/sysctl", "-b", "vm.swapusage"], binary=True)))
            except (Failure, ValueError):
                pass
        elif not self.container:
            try:
                sample.update(linux_psi(Path("/proc/pressure/memory").read_text()))
            except (OSError, UnicodeError):
                # PSI may be unavailable; host pressure categories remain unknown.
                pass
        try:
            if self.macos:
                rows, count, apps = macos_processes(run(["/bin/ps", "-ww", "-axo", "pid=,rss=,comm="]))
            else:
                rows, count, apps = linux_processes(container=self.container)
            sample.update(processes=rows, process_count=count, apps=apps)
        except (Failure, OSError, ValueError) as error:
            # A process-list failure does not invalidate independently measured RAM totals.
            sample["process_reason"] = str(error)[:300]
        return sample

    def close(self):
        for stream in self.files:
            if stream:
                stream.close()


def probe(target):
    global deadline
    deadline = time.monotonic() + BUDGET
    if target not in TARGETS and target not in ("local", "container"):
        # A host that vanished from the config must not silently sample this
        # machine and report its memory under the other host's name.
        raise Failure("config", "未配置内存采样", "config", detail=target)
    source = Remote(*TARGETS[target]) if target in TARGETS else Sampler(target)
    try:
        return source.sample() if target in TARGETS else source.take()
    finally:
        source.close()


def serve(target, requests, answer):
    """On the host: one sample for every request line, with python3 and the files it reads kept between them."""
    sampler = None
    for line in requests:
        seq = line.decode("ascii", "replace").strip()

        def say(value, **more):
            answer(dict(value, seq=seq, **more))

        try:
            sampler = sampler or Sampler(target)
            say(sampler.take(say), done=True)
        except Failure as failure:
            # What was kept open may be what failed: the next request starts over.
            if sampler:
                sampler.close()
                sampler = None
            say(failure.report, done=True)


def follow(target, requests, answer):
    """One sample of a configured host for every request, over a session kept between them, until requests stop."""
    global deadline
    host = Remote(*TARGETS[target]) if target in TARGETS else None
    try:
        while requests():
            started = time.monotonic()
            deadline = started + BUDGET
            try:
                if not host:
                    raise Failure("config", "未配置内存采样", "config", detail=target)
                sample = host.sample()
            except Failure as failure:
                sample = failure.report
            answer(dict(sample, elapsed_ms=round((time.monotonic() - started) * 1000)))
    finally:
        if host:
            host.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--follow", action="store_true",
                      help="answer every line of input with one sample, over an SSH session kept between them; "
                           "ends when input ends or stays quiet")
    mode.add_argument("--serve", action="store_true", help="the host's end of that session")
    args = parser.parse_args()

    def say(answer):
        print(json.dumps(answer), flush=True)

    if args.serve:
        def requests():
            while True:
                # A session that stopped asking, or whose connection died without a word, does not keep this process.
                signal.alarm(int(IDLE))
                line = sys.stdin.buffer.readline()
                if not line:
                    return
                yield line

        serve(args.target, requests(), say)
    elif args.follow:
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        follow(args.target, lambda: bool(select.select([0], [], [], IDLE)[0] and os.read(0, 4096)), say)
    else:
        started = time.monotonic()
        try:
            sample, status = probe(args.target), 0
        except Failure as failure:
            sample, status = failure.report, 1
        say(dict(sample, elapsed_ms=round((time.monotonic() - started) * 1000)))
        sys.exit(status)
