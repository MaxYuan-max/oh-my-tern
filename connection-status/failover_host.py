"""Save NFS session snapshots and fail over a Tern host onto another container.

Configured per-installation in `hosts.json` under a host entry's optional
`failover` object (see `hosts.example.json`). Emits a single JSON object on
stdout so `window.luau` can act on the new address directly.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

import hosts_config

TERN = "/Applications/Tern.app/Contents/MacOS/tern"
SSH_BASE = [
    "/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
    "-o", "StrictHostKeyChecking=accept-new",
]


def tern_config_dir():
    override = os.environ.get("TERN_CONFIG_DIR")
    if override:
        return Path(override).expanduser()
    return Path.home() / "Library/Application Support/Tern"


def host_tag(fqdn):
    short = fqdn.split(".")[0].lower()
    match = re.search(r"xterm-(\d+)$", short)
    if match:
        return "xterm" + match.group(1)
    return re.sub(r"[^a-z0-9]+", "", short) or "host"


def validate_ssh_spec(spec):
    if not isinstance(spec, str) or not spec.strip():
        raise ValueError("SSH 目标不能为空")
    value = spec.strip()
    if value.startswith("-") or any(ch.isspace() for ch in value):
        raise ValueError("无效的 SSH 目标：" + value)
    return value


def lookup_host(name):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", name):
        raise ValueError("无效的主机名")
    config = hosts_config.load()
    entry = next((h for h in hosts_config.hosts(config) if h["name"] == name), None)
    if not isinstance(entry, dict):
        raise ValueError("hosts.json 中找不到主机：" + name)
    failover = entry.get("failover")
    if not isinstance(failover, dict):
        raise ValueError("主机 %s 没有配置 failover" % name)
    profile = str(failover.get("profile") or name)
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", profile):
        raise ValueError("无效的快照 profile：" + profile)
    port = int(failover.get("port") or entry.get("port") or 7709)
    if not (0 < port < 65536):
        raise ValueError("无效的 UDP 端口：%s" % port)
    snap_script = str(failover.get("snap_script") or "~/.local/bin/tern-session-snap")
    user = str(entry["address"]).split("@", 1)[0] if "@" in str(entry["address"]) else os.environ.get("USER", "root")
    if not re.fullmatch(r"[a-zA-Z0-9_.-]+", user):
        raise ValueError("无效的远端用户名：" + user)
    ssh_source = failover.get("ssh") or (entry.get("memory") or {}).get("ssh") or ""
    return {
        "entry": entry,
        "failover": failover,
        "profile": profile,
        "port": port,
        "snap_script": snap_script,
        "user": user,
        "ssh_source": str(ssh_source),
    }


def _run(cmd, timeout=30):
    res = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=timeout)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()
        raise RuntimeError(detail or ("命令失败（状态 %d）" % res.returncode))
    return res.stdout


def _ssh(spec, script, timeout=45):
    return _run(SSH_BASE + [validate_ssh_spec(spec), script], timeout=timeout)


def _remote_snap_expr(snap_script):
    if snap_script.startswith("~/"):
        return '"$HOME/"' + shlex.quote(snap_script[2:])
    return shlex.quote(snap_script)


def update_hosts_json(host_name, user, fqdn, ip, port, endpoint_id, ssh_spec, config_file=None):
    path = Path(config_file) if config_file else hosts_config.config_path()
    data = json.loads(path.read_text(encoding="utf-8"))
    address = "%s@%s:%d" % (user, fqdn, port)
    updated = False
    for entry in data.get("hosts", []):
        if entry.get("name") == host_name:
            entry["address"] = address
            entry["alias"] = ip
            entry["port"] = str(port)
            if endpoint_id:
                entry["endpoint"] = endpoint_id
            entry["detail"] = "UDP %d 直连（跨 VPN）" % port
            memory = entry.setdefault("memory", {})
            memory["ssh"] = ssh_spec
            memory.setdefault("kind", "container")
            updated = True
            break
    if not updated:
        raise ValueError("hosts.json 中找不到主机：" + host_name)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(tmp, path)
    return address


def update_tern_hosts(host_name, address, hosts_file=None):
    path = Path(hosts_file) if hosts_file else (tern_config_dir() / "hosts")
    lines = path.read_text(encoding="utf-8").splitlines() if path.is_file() else []
    out = []
    replaced = False
    for line in lines:
        if not line.strip() or line.strip().startswith("#"):
            out.append(line)
            continue
        parts = line.split("\t", 1)
        label = parts[1].strip() if len(parts) == 2 else ""
        if label == host_name:
            if not replaced:
                out.append("%s\t%s" % (address, host_name))
                replaced = True
            continue
        out.append(line)
    if not replaced:
        out.append("%s\t%s" % (address, host_name))
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text("\n".join(out) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def save_snapshot(host_name, run_ssh=_ssh):
    meta = lookup_host(host_name)
    ssh_target = validate_ssh_spec(meta["ssh_source"])
    snap_cmd = _remote_snap_expr(meta["snap_script"])
    out = run_ssh(
        ssh_target,
        "%s save --profile %s" % (snap_cmd, shlex.quote(meta["profile"])),
        timeout=25,
    ).strip()
    return {
        "ok": True,
        "host": host_name,
        "profile": meta["profile"],
        "summary": out or ("已保存 %s 快照" % meta["profile"]),
    }


def failover_host(host_name, ssh_spec, dry_run=False, force=False, run_ssh=_ssh, run_local=_run):
    meta = lookup_host(host_name)
    spec = validate_ssh_spec(ssh_spec)
    profile = meta["profile"]
    port = meta["port"]
    user = meta["user"]
    snap_cmd = _remote_snap_expr(meta["snap_script"])

    probe_script = "\n".join([
        "set -euo pipefail",
        'echo "FQDN=$(hostname -f)"',
        r"""echo "IP=$(ip -4 route get 10.0.0.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')" """,
        'echo "SNAP_OK=$(test -f "$HOME/.config/tern-snapshots/%s.latest.json" && echo yes || echo no)"' % profile,
    ])
    probe = run_ssh(spec, probe_script, timeout=15)
    kv = dict(line.split("=", 1) for line in probe.splitlines() if "=" in line)
    fqdn = kv.get("FQDN", "").strip()
    ip = kv.get("IP", "").strip()
    if not fqdn or not ip:
        raise RuntimeError("无法获取目标主机的 FQDN 或 IP")
    if kv.get("SNAP_OK") != "yes":
        raise RuntimeError("目标主机 NFS 上找不到快照：~/.config/tern-snapshots/%s.latest.json" % profile)

    tag = host_tag(fqdn)
    config_dir = '"$HOME/.config/tern-%s"' % tag
    state_home = '"$HOME/.local/state-%s"' % tag
    log_dir = '"$HOME/.local/state-%s/tern/logs"' % tag
    runtime_dir = '"/tmp/tern-$(id -u)"'
    sock = '"/tmp/tern-$(id -u)/daemon.sock"'
    address = "%s@%s:%d" % (user, fqdn, port)

    if dry_run:
        preview = run_ssh(spec, "%s restore %s --dry-run" % (snap_cmd, shlex.quote(profile)), timeout=20).strip()
        return {
            "ok": True,
            "dry_run": True,
            "host": host_name,
            "address": address,
            "fqdn": fqdn,
            "ip": ip,
            "summary": preview,
        }

    # 1. Start isolated tern remote serve + daemon on target container
    template_cfg = str(meta["failover"].get("settings_template") or "~/.config/tern/settings.json")
    template_expr = '"$HOME/"' + shlex.quote(template_cfg[2:]) if template_cfg.startswith("~/") else shlex.quote(template_cfg)
    boot_script = "\n".join([
        "set -euo pipefail",
        "config_dir=" + config_dir,
        "state_home=" + state_home,
        "log_dir=" + log_dir,
        "runtime_dir=" + runtime_dir,
        'socket_path="$runtime_dir/daemon.sock"',
        'tern_bin="$HOME/.local/bin/tern"',
        'mkdir -p "$config_dir" "$log_dir" "$runtime_dir"',
        'if [ -L "$runtime_dir" ] || [ ! -d "$runtime_dir" ] || [ ! -O "$runtime_dir" ]; then',
        '  echo "refusing: $runtime_dir is not a directory owned by $(id -un)" >&2; exit 1',
        "fi",
        'chmod 700 "$config_dir" "$state_home" "$runtime_dir"',
        'rm -f "${socket_path}.held"',
        'if [ ! -f "$config_dir/settings.json" ] && [ -f %s ]; then cp %s "$config_dir/settings.json"; fi' % (template_expr, template_expr),
        "unset XDG_STATE_HOME",
        'if [ -x /bin/bash ]; then export SHELL=/bin/bash; fi',
        'export TERN_CONFIG_DIR="$config_dir"',
        'export TERN_DAEMON_SOCKET="$socket_path"',
        'export STENCIL_LOG_DIR="$log_dir"',
        'if ! pgrep -u "$(id -un)" -f "tern remote serve .*--state-dir $config_dir" >/dev/null; then',
        '  if ss -uln 2>/dev/null | grep -Eq "[:.]%d([[:space:]]|$)"; then' % port,
        '    echo "目标主机的 UDP %d 端口已被其他进程占用，请先释放或选择其他备用容器" >&2; exit 3' % port,
        "  fi",
        '  setsid nohup "$tern_bin" remote serve --user --state-dir "$config_dir" --listen 0.0.0.0:%d </dev/null >>"$log_dir/serve.out" 2>&1 &' % port,
        "  sleep 2",
        "fi",
        'if ! pgrep -u "$(id -un)" -f "tern daemon --socket $socket_path" >/dev/null; then',
        '  rm -f "$socket_path"',
        '  setsid nohup "$tern_bin" daemon --socket "$socket_path" </dev/null >>"$log_dir/daemon.out" 2>&1 &',
        "  for _ in $(seq 1 30); do",
        '    TERN_PANE_SOCKET="$socket_path" TERN_DAEMON_SOCKET="$socket_path" "$tern_bin" ls --json >/dev/null 2>&1 && break',
        "    sleep 0.2",
        "  done",
        "fi",
        '"$tern_bin" remote host-key --state-dir "$config_dir"',
    ])
    hk_out = run_ssh(spec, boot_script, timeout=35)
    fp_match = re.search(r"SHA256:[A-Za-z0-9+/=]+", hk_out)
    ep_match = re.search(r"\b(01[0-9a-f]{64})\b", hk_out)
    if not fp_match:
        raise RuntimeError("无法读取新主机的 Tern 指纹：\n" + hk_out.strip()[:300])
    fingerprint = fp_match.group(0)
    endpoint_id = ep_match.group(1) if ep_match else ""

    # 2. Restore snapshot into target's isolated daemon & start periodic snapshot daemon
    force_flag = " --force" if force else ""
    restore_script = (
        "set -euo pipefail\n"
        "unset XDG_STATE_HOME\n"
        "if [ -x /bin/bash ]; then export SHELL=/bin/bash; fi\n"
        "sock=" + sock + "\n"
        "log_dir=" + log_dir + "\n"
        '%s restore %s --socket "$sock"%s\n'
        'setsid nohup %s daemon --profile %s --socket "$sock" --interval 120 </dev/null >>"$log_dir/snapshot.log" 2>&1 &\n'
    ) % (
        snap_cmd, shlex.quote(profile), force_flag,
        snap_cmd, shlex.quote(profile),
    )
    restore_out = run_ssh(spec, restore_script, timeout=65).strip()

    # 3. Pin host key on Mac & verify direct UDP via tern remote doctor
    trust_targets = ["%s:%d" % (fqdn, port), "%s:%d" % (ip, port)]
    if endpoint_id:
        trust_targets.append(endpoint_id)
    for target_addr in trust_targets:
        run_local([TERN, "remote", "trust", target_addr, fingerprint], timeout=10)

    run_local([TERN, "remote", "doctor", address], timeout=20)

    # 4. Update Mac hosts.json & Tern/hosts atomically
    update_hosts_json(host_name, user, fqdn, ip, port, endpoint_id, spec)
    update_tern_hosts(host_name, address)

    return {
        "ok": True,
        "host": host_name,
        "address": address,
        "fqdn": fqdn,
        "ip": ip,
        "port": str(port),
        "endpoint": endpoint_id,
        "ssh": spec,
        "summary": restore_out or ("已切机恢复到 %s" % fqdn),
    }


def main():
    parser = argparse.ArgumentParser(description="Tern connection-status NFS snapshot & failover helper")
    sub = parser.add_subparsers(dest="cmd")

    p_snap = sub.add_parser("snapshot")
    p_snap.add_argument("host")

    p_fail = sub.add_parser("failover")
    p_fail.add_argument("host")
    p_fail.add_argument("ssh_spec")
    p_fail.add_argument("--dry-run", action="store_true")
    p_fail.add_argument("--force", action="store_true")

    args = parser.parse_args()
    if not args.cmd:
        sys.stderr.write("用法：failover_host.py snapshot <host> | failover <host> <ssh_spec>\n")
        return 2
    try:
        if args.cmd == "snapshot":
            result = save_snapshot(args.host)
        else:
            result = failover_host(args.host, args.ssh_spec, dry_run=args.dry_run, force=args.force)
        print(json.dumps(result, ensure_ascii=False))
        return 0
    except Exception as err:
        sys.stderr.write(str(err) + "\n")
        return 1


if __name__ == "__main__":
    sys.exit(main())
