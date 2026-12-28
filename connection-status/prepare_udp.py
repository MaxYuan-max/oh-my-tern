"""Prepare and authenticate an optional, source-limited UDP route for a host."""
import fcntl
import ipaddress
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time

import hosts_config

TERN = '/Applications/Tern.app/Contents/MacOS/tern'
SSH = ['/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
       '-o', 'UpdateHostKeys=no', '-o', 'ClearAllForwardings=yes', '-o', 'ControlMaster=no',
       '-o', 'ControlPath=none', '-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=5',
       '-o', 'ServerAliveCountMax=3']


def lookup(name):
    if not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_.-]*', name):
        raise ValueError('无效的主机名')
    entry = next((h for h in hosts_config.hosts(hosts_config.load()) if h['name'] == name), {})
    route = entry.get('udp_forward')
    if not isinstance(route, dict) or not isinstance(entry.get('tunnel'), dict):
        raise ValueError('没有配置独立 UDP 路径和备用隧道')
    endpoint = route['address'].rsplit('@', 1)[-1]
    ip, port = endpoint.split(':')
    target = entry['tunnel']
    relay_args = [route['host'], str(ipaddress.IPv4Address(ip)), str(int(port)),
                  str(ipaddress.IPv4Address(target['target_host'])), str(int(target['target_port']))]
    if not route['ssh'] or route['ssh'].startswith('-') or not route['identity'] or not target['doctor']:
        raise ValueError('UDP 路径配置不完整')
    if not all(0 < int(p) < 65536 for p in (relay_args[2], relay_args[4])) or relay_args[1:3] == relay_args[3:5]:
        raise ValueError('无效的 UDP 端口或目标')
    return route, endpoint, relay_args, target['doctor'].rsplit('@', 1)[-1]


def _timestamp():
    return time.strftime('%H:%M:%S')


def _read_worker_pid(state, name):
    pid_file = state / (name + '-udp.pid')
    if not pid_file.is_file():
        return None
    try:
        pid = int(pid_file.read_text().strip())
        if pid > 0:
            os.kill(pid, 0)
            return pid
    except (OSError, ValueError):
        return None
    return None


def _run_ssh_session(route, command, should_stop, should_restart):
    started = time.monotonic()
    with subprocess.Popen(SSH + [route['ssh'], command], stdin=subprocess.PIPE) as proc:
        next_beat = started
        try:
            while proc.poll() is None:
                now = time.monotonic()
                if should_stop() or (should_restart() and now - started >= 5):
                    proc.terminate()
                    break
                if now >= next_beat:
                    proc.stdin.write(b'\n')
                    proc.stdin.flush()
                    next_beat = now + 10
                try:
                    proc.wait(timeout=min(0.5, max(0.05, next_beat - time.monotonic())))
                except subprocess.TimeoutExpired:
                    continue
        except BrokenPipeError:
            pass
        finally:
            if proc.poll() is None:
                proc.terminate()
        rc = proc.wait()
    return rc, time.monotonic() - started


def keep_running(name, route, relay_args, state=None, run_session=_run_ssh_session, sleep_fn=time.sleep):
    state = hosts_config.data_dir() if state is None else Path(state)
    state.mkdir(parents=True, exist_ok=True)
    lock_path = state / (name + '-udp-worker.lock')
    pid_path = state / (name + '-udp.pid')
    with lock_path.open('a') as worker_lock:
        try:
            fcntl.flock(worker_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        pid_path.write_text(str(os.getpid()) + '\n')
        source = Path(__file__).with_name('udp_relay.py').read_text()
        command = ' '.join(shlex.quote(word) for word in ['python3', '-u', '-c', source] + relay_args)
        stop_requested = False
        wake_requested = False

        def stop(_signum, _frame):
            nonlocal stop_requested
            stop_requested = True

        def wake(_signum, _frame):
            nonlocal wake_requested
            wake_requested = True

        prev_term = signal.signal(signal.SIGTERM, stop)
        prev_int = signal.signal(signal.SIGINT, stop)
        prev_usr1 = signal.signal(signal.SIGUSR1, wake)
        backoff = 2.0
        try:
            while not stop_requested:
                wake_requested = False
                rc, ran = run_session(route, command, lambda: stop_requested, lambda: wake_requested)
                if stop_requested:
                    break
                if rc == 0 and ran >= 550 and not wake_requested:
                    print('[%s] UDP relay idle exit; worker stopping' % _timestamp(), flush=True)
                    break
                if wake_requested:
                    backoff = 2.0
                    continue
                backoff = 2.0 if ran >= 30 else min(backoff * 2, 15.0)
                print('[%s] UDP worker exited (rc=%s), retrying in %.0fs' % (_timestamp(), rc, backoff), flush=True)
                deadline = time.monotonic() + backoff
                while not stop_requested and not wake_requested and time.monotonic() < deadline:
                    sleep_fn(min(0.25, max(0.01, deadline - time.monotonic())))
                if wake_requested:
                    backoff = 2.0
        finally:
            signal.signal(signal.SIGTERM, prev_term)
            signal.signal(signal.SIGINT, prev_int)
            signal.signal(signal.SIGUSR1, prev_usr1)
            try:
                if pid_path.is_file() and pid_path.read_text().strip() == str(os.getpid()):
                    pid_path.unlink()
            except OSError:
                pass
    return 0


def read_pins(path, address):
    if not path.is_file():
        return set()
    return {words[1] for line in path.read_text().splitlines()
            if len(words := line.split()) >= 2 and words[0] == address}


def authenticated(output, endpoint, identity):
    source = endpoint.split(':', 1)[0]
    ok = r'(?:ok|正常)'
    return bool(
        re.search(r'^' + ok + r'\s+udp\s+' + re.escape(endpoint)
                  + r'(?:\s+answers over UDP\b|\s+的\s*UDP\s+\d+\s*端口有响应)', output, re.M)
        and re.search(r'^' + ok + r'\s+host key\s+.*(?:\bis the one pinned\b|中固定的密钥一致)', output, re.M)
        and re.search(r'^' + ok + r'\s+auth\s+.*\bfrom ' + re.escape(source)
                      + r' as ' + re.escape(identity) + r'\s*$', output, re.M)
    )


def probe(route, endpoint, env):
    try:
        result = subprocess.run([TERN, 'remote', 'doctor', route['address']], capture_output=True,
                                text=True, stdin=subprocess.DEVNULL, env=env, timeout=10)
    except subprocess.TimeoutExpired:
        return False, 'Tern UDP 验证超时'
    output = result.stdout + result.stderr
    status = '\n'.join(line for line in output.splitlines() if line.startswith(('FAIL', '失败')))
    return bool(authenticated(output, endpoint, route['identity'])), status or '未验证到指定跳板的 UDP 认证'


def _log_has_ready(log_path, start_pos):
    if not log_path.is_file():
        return False
    try:
        with log_path.open('rb') as stream:
            size = stream.seek(0, os.SEEK_END)
            stream.seek(start_pos if start_pos <= size else 0)
            return b'UDP ready on ' in stream.read()
    except OSError:
        return False


def prepare(name, route, endpoint, reference):
    config = Path(os.environ.get('TERN_CONFIG_DIR') or Path.home() / 'Library/Application Support/Tern')
    known = config / 'known_hosts'
    pins = read_pins(known, reference)
    if len(pins) != 1 or not next(iter(pins)).startswith('SHA256:'):
        raise ValueError('找不到备用 Tern 地址已固定的唯一指纹')
    pin = next(iter(pins))
    actual = read_pins(known, endpoint)
    if actual and actual != {pin}:
        raise ValueError('UDP 地址的已保存指纹不同，未更改信任')
    state = hosts_config.data_dir()
    state.mkdir(parents=True, exist_ok=True)
    log_path = state / (name + '-udp.log')
    with (state / (name + '-udp.lock')).open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with tempfile.TemporaryDirectory(prefix='udp-check-', dir=str(state)) as scratch:
            trusted = Path(scratch) / 'known_hosts'
            trusted.write_text('%s %s\n' % (endpoint, pin))
            trusted.chmod(0o600)
            env = dict(os.environ, TERN_CONFIG_DIR=scratch)  # No relay endpoint pin: require the direct path.
            ready, detail = probe(route, endpoint, env)
            worker = None
            try:
                if not ready:
                    existing_pid = _read_worker_pid(state, name)
                    start_pos = log_path.stat().st_size if existing_pid and log_path.is_file() else 0
                    if existing_pid:
                        try:
                            os.kill(existing_pid, signal.SIGUSR1)
                        except OSError:
                            existing_pid = None
                    if not existing_pid:
                        start_pos = 0
                        with log_path.open('w') as log:
                            worker = subprocess.Popen(
                                [sys.executable, '-u', str(Path(__file__).resolve()), name, '--worker'],
                                stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
                    ready_deadline = time.monotonic() + 8.0
                    while time.monotonic() < ready_deadline:
                        if worker is not None and worker.poll() is not None:
                            raise ValueError('UDP 转发未启动；请查看 ' + str(log_path))
                        if _log_has_ready(log_path, start_pos):
                            break
                        time.sleep(0.25)
                    for attempt in range(2):
                        if worker is not None and worker.poll() is not None:
                            raise ValueError('UDP 转发未启动；请查看 ' + str(log_path))
                        ready, detail = probe(route, endpoint, env)
                        if ready:
                            break
                        if attempt == 0:
                            time.sleep(0.8)
                if not ready:
                    raise ValueError(detail)
                latest = read_pins(known, endpoint)
                if latest and latest != {pin}:
                    raise ValueError('UDP 地址的指纹在验证期间改变，未覆盖')
                if not latest:
                    subprocess.run([TERN, 'remote', 'trust', endpoint, pin], stdin=subprocess.DEVNULL,
                                   capture_output=True, timeout=5, check=True)
                return '经 %s 的 UDP 已通过 Tern 认证' % endpoint
            except Exception:
                if worker is not None and worker.poll() is None:
                    worker.terminate()
                raise


if __name__ == '__main__':
    try:
        if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != '--worker'):
            sys.exit('用法：prepare_udp.py HOST')
        name = sys.argv[1]
        route, endpoint, relay_args, reference = lookup(name)
        if len(sys.argv) == 3:
            sys.exit(keep_running(name, route, relay_args))
        print(prepare(name, route, endpoint, reference))
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as e:
        sys.exit(str(e))
