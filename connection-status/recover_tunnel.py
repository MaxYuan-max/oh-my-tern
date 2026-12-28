"""Make sure the local SSH-framed UDP tunnel to a Tern host works: a healthy one is left alone, a broken one is rebuilt.

    recover_tunnel.py <name>   # a name from hosts.json

Exit status 0: Tern's doctor finds the tunnel answering and authenticates through it. Otherwise the reason is on
stderr and the exit status is 1. The plugin runs this before it connects a host from the palette, and for
"检查并恢复当前主机 SSH 隧道". SSH reaches these hosts only once the VPN is up, so before rebuilding anything this
checks that a fresh SSH login works, and changes nothing when it does not.
"""
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from typing import NamedTuple

import hosts_config

HOME = Path.home()
CONFIG = hosts_config.load()
STATE = hosts_config.data_dir()
SCRIPT = Path(os.path.expanduser(CONFIG.get("tunnel_script") or "~/src/tern-ssh-udp/tunnel.py"))
TERN = '/Applications/Tern.app/Contents/MacOS/tern'
# A fresh login the way the tunnel makes it: no connection sharing, nothing interactive.
SSH = ['/usr/bin/ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', 'ControlMaster=no',
       '-o', 'ControlPath=none', '-o', 'ControlPersist=no', '-o', 'ConnectTimeout=8']


class Tunnel(NamedTuple):
    host: str         # SSH destination the tunnel logs in to
    port: int         # local UDP port, on 127.0.0.1 and ::1
    target_host: str  # IPv4 host the SSH side sends the datagrams to (tunnel.py --target-host)
    files: str        # prefix of the log, pid and lock files in STATE
    doctor: str       # address `tern remote doctor` dials; pinned in Tern's known_hosts


class ExtraTunnel(NamedTuple):
    name: str         # companion tunnel label, e.g. "live-audio"
    host: str         # SSH destination the tunnel logs in to
    port: int         # local UDP port, on 127.0.0.1 and ::1
    target_host: str  # IPv4 host the SSH side sends the datagrams to
    target_port: int  # remote UDP port (tunnel.py --target)
    files: str        # prefix of the log, pid and lock files in STATE
    spares: int = 1
    keepalive: int = 5


# Keyed by the names of TUNNEL_HOSTS in window.luau. `host` is the SSH
# destination the tunnel logs in to; `files` prefixes its log, pid and lock
# files in STATE; `doctor` is the address `tern remote doctor` dials, pinned in
# Tern's known_hosts. All of it comes from the installation's hosts.json.
TUNNELS = {}
EXTRA_TUNNELS = {}
for _host in hosts_config.hosts(CONFIG):
    _name = str(_host["name"])
    _tunnel = _host.get("tunnel")
    if isinstance(_tunnel, dict):
        for _field in ('ssh', 'files', 'doctor'):
            if not isinstance(_tunnel.get(_field), str) or not _tunnel[_field]:
                raise ValueError('主机 %s 的 tunnel 缺少 %s' % (_name, _field))
        TUNNELS[_name] = Tunnel(
            _tunnel['ssh'], int(_host["port"]), str(_tunnel.get('target_host') or '127.0.0.1'),
            _tunnel['files'], _tunnel['doctor'])
    _extras = _host.get("extra_tunnels")
    if _extras is not None:
        if not isinstance(_extras, list):
            raise ValueError('主机 %s 的 extra_tunnels 必须是数组' % _name)
        _parsed = []
        for _idx, _item in enumerate(_extras):
            if not isinstance(_item, dict):
                raise ValueError('主机 %s 的 extra_tunnels[%d] 必须是对象' % (_name, _idx))
            _extra_name = _item.get('name')
            _extra_ssh = _item.get('ssh') or (_tunnel.get('ssh') if isinstance(_tunnel, dict) else None)
            _extra_files = _item.get('files')
            _extra_port = _item.get('port')
            _extra_target_port = _item.get('target_port', _extra_port)
            _extra_target_host = _item.get('target_host') or (
                _tunnel.get('target_host') if isinstance(_tunnel, dict) else None
            ) or '127.0.0.1'
            if not isinstance(_extra_name, str) or not _extra_name:
                raise ValueError('主机 %s 的 extra_tunnels[%d] 缺少 name' % (_name, _idx))
            if not isinstance(_extra_ssh, str) or not _extra_ssh:
                raise ValueError('主机 %s 的 extra_tunnels[%s] 缺少 ssh' % (_name, _extra_name))
            if not isinstance(_extra_files, str) or not _extra_files:
                raise ValueError('主机 %s 的 extra_tunnels[%s] 缺少 files' % (_name, _extra_name))
            if not isinstance(_extra_port, int) or not (0 < _extra_port < 65536):
                raise ValueError('主机 %s 的 extra_tunnels[%s] 端口无效' % (_name, _extra_name))
            if not isinstance(_extra_target_port, int) or not (0 < _extra_target_port < 65536):
                raise ValueError('主机 %s 的 extra_tunnels[%s] 目标端口无效' % (_name, _extra_name))
            _spares = _item.get('spares', 1)
            _keepalive = _item.get('keepalive', 5)
            _parsed.append(ExtraTunnel(
                _extra_name, _extra_ssh, _extra_port, str(_extra_target_host), _extra_target_port,
                _extra_files, int(_spares), int(_keepalive)))
        if _parsed:
            EXTRA_TUNNELS[_name] = _parsed


class Failure(Exception):
    """The tunnel cannot be made to work; the message says why."""


def parse_holders(output, port):
    """PIDs with a socket bound to UDP `port`, from `lsof -Fpn`; a client socket connected to it does not count."""
    pids, pid = set(), None
    for line in output.splitlines():
        if line.startswith('p'):
            pid = int(line[1:])
        elif line.startswith('n') and line[1:].split('->')[0].endswith(':%d' % port):
            pids.add(pid)
    return pids


def holders(port):
    result = subprocess.run(['/usr/sbin/lsof', '-nP', '-iUDP:%d' % port, '-Fpn'], capture_output=True, text=True)
    return parse_holders(result.stdout, port)


def option(argv, name, default=None):
    return argv[argv.index(name) + 1] if name in argv[:-1] else default


def is_ours(command, tunnel):
    """Whether `command` is this script's client for exactly this tunnel; nothing else is ever stopped."""
    argv = command.split()
    if str(SCRIPT) not in argv:
        return False
    rest = argv[argv.index(str(SCRIPT)) + 1:]
    return (rest[:1] == ['client'] and option(rest, '--host') == tunnel.host
            and option(rest, '--port') == str(tunnel.port)
            and option(rest, '--target-host', '127.0.0.1') == tunnel.target_host)


def _rest_after_script(command):
    marker = str(SCRIPT)
    pos = command.find(marker)
    if pos == -1:
        return None
    before_ok = pos == 0 or command[pos - 1].isspace()
    after_pos = pos + len(marker)
    after_ok = after_pos == len(command) or command[after_pos].isspace()
    if not (before_ok and after_ok):
        return None
    return command[after_pos:].split()


def is_ours_extra(command, extra):
    """Whether `command` is this script's client for exactly this companion UDP tunnel."""
    rest = _rest_after_script(command)
    if rest is None:
        return False
    return (rest[:1] == ['client'] and option(rest, '--host') == extra.host
            and option(rest, '--port') == str(extra.port)
            and option(rest, '--target-host', '127.0.0.1') == extra.target_host
            and option(rest, '--target', '8376') == str(extra.target_port))


def command_of(pid):
    result = subprocess.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'command='], capture_output=True, text=True)
    return result.stdout.strip()


def problems(output):
    """The failing lines of `tern remote doctor`, or the end of its output when none is marked."""
    lines = output.strip().splitlines()
    return '\n'.join([line for line in lines if line.startswith(('FAIL', 'skip', '失败', '跳过'))] or lines[-3:])


def doctor(tunnel):
    """(True, output) when the tunnel answers over UDP and Tern authenticates through it."""
    try:
        done = subprocess.run([TERN, 'remote', 'doctor', tunnel.doctor], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=20)
    except subprocess.TimeoutExpired:
        return False, 'tern remote doctor 20 秒内没有结束'
    return done.returncode == 0, (done.stdout + done.stderr).strip()


def ssh_login(tunnel):
    """(True, '') when a fresh non-interactive SSH login to the tunnel's host can run python3, else (False, why)."""
    try:
        done = subprocess.run(SSH + [tunnel.host, 'python3', '-c', 'pass'], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=20)
    except subprocess.TimeoutExpired:
        return False, '20 秒内没有登录成功'
    return done.returncode == 0, '\n'.join(done.stderr.strip().splitlines()[-3:])


def stop(pids, port):
    """SIGTERM the tunnels (each ends its own SSH children) and wait for the port; False when it stays held."""
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 10
    while holders(port):
        if time.monotonic() > deadline:
            return False
        time.sleep(.2)
    return True


def start(tunnel):
    """A detached tunnel client with three spare SSH logins and a 5 s SSH keepalive."""
    argv = ['/usr/bin/python3', '-u', str(SCRIPT), 'client', '--host', tunnel.host, '--port', str(tunnel.port),
            '--target-host', tunnel.target_host, '--spares', '3', '--keepalive', '5']
    with open(STATE / (tunnel.files + '.log'), 'ab', buffering=0) as log:
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                   start_new_session=True, close_fds=True)
    (STATE / (tunnel.files + '.pid')).write_text('%d\n' % process.pid)
    return process


def start_extra(extra):
    """A detached companion tunnel client (e.g. Pi /live WebRTC UDP)."""
    argv = ['/usr/bin/python3', '-u', str(SCRIPT), 'client', '--host', extra.host, '--port', str(extra.port),
            '--target-host', extra.target_host, '--target', str(extra.target_port),
            '--spares', str(extra.spares), '--keepalive', str(extra.keepalive)]
    with open(STATE / (extra.files + '.log'), 'ab', buffering=0) as log:
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                   start_new_session=True, close_fds=True)
    (STATE / (extra.files + '.pid')).write_text('%d\n' % process.pid)
    return process


def log_tail(tunnel):
    with open(STATE / (tunnel.files + '.log'), 'rb') as stream:
        stream.seek(0, os.SEEK_END)
        stream.seek(max(0, stream.tell() - 2000))
        return '\n'.join(stream.read().decode(errors='replace').strip().splitlines()[-3:])


def wait_until_answering(tunnel, process, seconds=45):
    """Polls the doctor: the spare SSH logins need a few seconds, so the first tries can fail. (ok, detail)."""
    deadline = time.monotonic() + seconds
    while True:
        if process.poll() is not None:
            return False, '隧道进程已退出（状态 %s）\n%s' % (process.returncode, log_tail(tunnel))
        ok, output = doctor(tunnel)
        if ok:
            return True, ''
        if time.monotonic() > deadline:
            return False, problems(output)
        time.sleep(2)


def wait_until_bound(extra, process, seconds=8):
    """Waits until the companion tunnel process binds its local UDP port and stays running."""
    deadline = time.monotonic() + seconds
    while True:
        if process.poll() is not None:
            return False, '附加隧道进程已退出（状态 %s）\n%s' % (process.returncode, log_tail(extra))
        if process.pid in holders(extra.port):
            return True, ''
        if time.monotonic() > deadline:
            return False, '附加隧道启动后 8 秒内未监听 UDP %d\n%s' % (extra.port, log_tail(extra))
        time.sleep(.2)


def ensure_extra(host_name, extra, restart=False, verified_ssh=None):
    """Ensure one companion UDP tunnel is listening; leaves an already-running tunnel untouched unless `restart`."""
    if not SCRIPT.is_file():
        raise Failure('找不到已验证的隧道脚本：' + str(SCRIPT))
    STATE.mkdir(parents=True, exist_ok=True)
    lock = open(STATE / (extra.files + '-recovery.lock'), 'w')
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Failure('另一个 %s/%s 附加隧道操作正在运行' % (host_name, extra.name))
        running = set()
        for pid in holders(extra.port):
            command = command_of(pid)
            if not command:
                continue
            if not is_ours_extra(command, extra):
                raise Failure('附加隧道 %s 端口 %d 被其他程序占用（PID %d）；未停止任何程序'
                              % (extra.name, extra.port, pid))
            running.add(pid)
        if running and not restart:
            return '%s/%s 附加隧道已运行（UDP %d，PID %s）' % (
                host_name, extra.name, extra.port, ','.join(str(p) for p in sorted(running)))
        if verified_ssh is None or extra.host not in verified_ssh:
            reachable, why = ssh_login(extra)
            if not reachable:
                raise Failure('无法 SSH 登录 %s；未启动 %s/%s 附加隧道。\n%s'
                              % (extra.host, host_name, extra.name, why))
            if verified_ssh is not None:
                verified_ssh.add(extra.host)
        if running and not stop(running, extra.port):
            raise Failure('旧 %s/%s 附加隧道未释放端口 %d；没有强制终止' % (host_name, extra.name, extra.port))
        process = start_extra(extra)
        bound, detail = wait_until_bound(extra, process)
        if not bound:
            raise Failure('%s/%s 附加隧道启动失败（PID %d）；日志 %s\n%s'
                          % (host_name, extra.name, process.pid, STATE / (extra.files + '.log'), detail))
        return '%s/%s 附加隧道已%s（UDP %d → %s:%d，PID %d）' % (
            host_name, extra.name, '重建' if running else '启动',
            extra.port, extra.target_host, extra.target_port, process.pid)
    finally:
        lock.close()


def ensure_all_extras(host_name, restart=False, verified_ssh=None, strict=True):
    """Ensure every configured companion UDP tunnel for `host_name`."""
    extras = EXTRA_TUNNELS.get(host_name, [])
    if not extras:
        return []
    messages = []
    seen_ssh = set(verified_ssh) if verified_ssh else set()
    for extra in extras:
        try:
            messages.append(ensure_extra(host_name, extra, restart=restart, verified_ssh=seen_ssh))
        except Failure as failure:
            if strict:
                raise
            messages.append('附加隧道 %s 警告：%s' % (extra.name, failure))
    return messages


def ensure(name, tunnel):
    """What was done, as a message; raises Failure when the tunnel does not end up working."""
    if not SCRIPT.is_file():
        raise Failure('找不到已验证的隧道脚本：' + str(SCRIPT))
    STATE.mkdir(parents=True, exist_ok=True)
    lock = open(STATE / (tunnel.files + '-recovery.lock'), 'w')
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Failure('另一个 %s 隧道操作正在运行' % name)
        running = set()
        for pid in holders(tunnel.port):
            command = command_of(pid)
            if not command:
                continue  # exited meanwhile
            if not is_ours(command, tunnel):
                raise Failure('端口 %d 被其他程序占用（PID %d）；未停止任何程序' % (tunnel.port, pid))
            running.add(pid)
        if running and doctor(tunnel)[0]:
            primary = '%s 隧道正常，Tern 认证通过；未重启，也未中断现有连接。' % name
            extras = ensure_all_extras(name, verified_ssh={tunnel.host}, strict=False)
            return '\n'.join([primary, *extras])
        reachable, why = ssh_login(tunnel)
        if not reachable:
            raise Failure('无法 SSH 登录 %s；请确认 VPN 已连接。没有改动现有隧道。\n%s' % (tunnel.host, why))
        if running and not stop(running, tunnel.port):
            raise Failure('旧隧道未释放端口；没有强制终止')
        process = start(tunnel)
        time.sleep(.5)
        answering, detail = wait_until_answering(tunnel, process)
        if not answering:
            raise Failure('隧道已启动（PID %d），但没有通过 Tern 认证；日志 %s\n%s'
                          % (process.pid, STATE / (tunnel.files + '.log'), detail))
        primary = '%s SSH 隧道已%s并通过 Tern 认证；PID %d' % (name, '重建' if running else '启动', process.pid)
        extras = ensure_all_extras(name, verified_ssh={tunnel.host}, strict=False)
        return '\n'.join([primary, *extras])
    finally:
        lock.close()


if __name__ == '__main__':
    args = sys.argv[1:]
    extra_only = False
    restart_extra = False
    while args and args[0].startswith('--'):
        flag = args.pop(0)
        if flag == '--extra':
            extra_only = True
        elif flag == '--restart':
            restart_extra = True
        else:
            sys.exit('未知参数：' + flag)
    valid = sorted(set(TUNNELS) | set(EXTRA_TUNNELS)) if extra_only else list(TUNNELS)
    if len(args) != 1 or args[0] not in valid:
        usage = '用法：recover_tunnel.py [--extra [--restart]] ' + ' | '.join(valid)
        sys.exit(usage)
    target_name = args[0]
    try:
        if extra_only:
            lines = ensure_all_extras(target_name, restart=restart_extra, strict=True)
            print('\n'.join(lines) if lines else '%s 没有配置附加隧道' % target_name)
        else:
            print(ensure(target_name, TUNNELS[target_name]))
    except Failure as failure:
        sys.exit(str(failure))
