--!strict
local POLL_MS = 5000
local STALE_MS = 15000
local RTT_HISTORY = 60
local RTT_INTERVAL_MS = 10000
local RTT_MAX_MS = 600
-- Host names, addresses, tunnel summaries and endpoints belong to this installation, not to the plugin:
-- they live in plugin-data/connection-status/hosts.json (see hosts.example.json). An empty or missing file
-- leaves the plugin with no remote hosts rather than guessing one.
local HOST_CONFIG_PATH = (function(): string
	local configured = tern.getenv("CONNECTION_STATUS_CONFIG")
	if type(configured) == "string" and configured ~= "" then
		return configured
	end
	return tern.plugin.data .. "/hosts.json"
end)()
local hostConfig: any = nil
local hostConfigError: string? = nil
do
	if tern.fs.exists(HOST_CONFIG_PATH) then
		local ok, decoded = pcall(function()
			return tern.json.decode(tern.fs.read(HOST_CONFIG_PATH, 1048576))
		end)
		if ok and type(decoded) == "table" and type(decoded.hosts) == "table" then
			hostConfig = decoded
		elseif ok then
			hostConfigError = "hosts.json 缺少 hosts 数组"
		else
			hostConfigError = tostring(decoded)
		end
	end
end

-- Local SSH-framed UDP tunnels by loopback port, and what each reaches.
local SSH_TUNNELS: { [string]: string } = {}
-- Named tunnel entries, so the picker's loopback addresses never have to be typed or remembered.
-- `fallback`: a second pinned address of the same tunnel, dialed when the named entry itself is on the relay.
local TUNNEL_HOSTS: { any } = {}
if hostConfig then
	for _, entry in hostConfig.hosts do
		if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= ""
			and type(entry.address) == "string" and entry.address ~= "" then
			local port = tostring(entry.port or "")
			local tunnel = if type(entry.tunnel) == "table" then entry.tunnel else nil
			table.insert(TUNNEL_HOSTS, {
				name = entry.name,
				address = entry.address,
				fallback = if type(entry.fallback) == "string" and entry.fallback ~= "" then entry.fallback else nil,
				alias = if type(entry.alias) == "string" then entry.alias else "",
				port = port,
				endpoint = if type(entry.endpoint) == "string" then entry.endpoint else "",
				udp_address = if type(entry.udp_forward) == "table" and type(entry.udp_forward.address) == "string"
					and entry.udp_forward.address ~= "" then entry.udp_forward.address else nil,
				detail = if type(entry.detail) == "string" and entry.detail ~= "" then entry.detail
					else "SSH 隧道 → " .. entry.name,
				tunnel = tunnel,
				has_extra_tunnels = type(entry.extra_tunnels) == "table" and #entry.extra_tunnels > 0,
				web_forwards = if type(entry.web_forwards) == "table" then entry.web_forwards else {},
				failover = if type(entry.failover) == "table" then entry.failover else nil,
			})
			if port ~= "" then
				SSH_TUNNELS[port] = if tunnel and type(tunnel.summary) == "string" and tunnel.summary ~= ""
					then tunnel.summary
					else "本地 UDP " .. port .. " 经 SSH/TCP 转发；不是原生 UDP 直连。"
			end
		end
	end
end

-- The same machine may already be attached by tunnel name, by 127.0.0.1:port, or by endpoint ID.
local function sameTarget(address: string, target: any): boolean
	if address == target.address or address == target.udp_address then
		return true
	end
	if target.endpoint ~= "" and #address > #target.endpoint and string.sub(address, -#target.endpoint) == target.endpoint then
		return true
	end
	local hostPart, port = string.match(address, "([^@]+):(%d+)$")
	return target.port ~= "" and port == target.port and (hostPart == "127.0.0.1" or (target.alias ~= "" and hostPart == target.alias))
end

local function udpTargetFor(host: any): any
	if not host or host.kind ~= "remote" or type(host.address) ~= "string" then
		return nil
	end
	for _, target in TUNNEL_HOSTS do
		if target.udp_address and sameTarget(host.address, target) then
			return target
		end
	end
	return nil
end

local PROBE = tern.plugin.dir .. "/path_probe.py"
local MEMORY_PROBE = tern.plugin.dir .. "/memory_probe.py"
local hosts: { any } = {}
local paneHosts: { [number]: any } = {}
local labelCounts: { [string]: number } = {}
-- Latest log reading: { checked, labels, log } or { checked, reason }; cursor/labels: the last successful one.
local reading: any = nil
local cursor: any = nil
local labels: any = nil
local probing = false
local attempted = -math.huge
local memoryReadings: { [string]: any } = {}
local memoryProcessesExpanded: { [string]: boolean } = {}
local memoryBusy: { [string]: boolean } = {}
local memoryAttempted: { [string]: number } = {}
local refreshMemory: (any) -> ()

type RttRecord = { address: string?, samples: { number }, at: number }
local rttSamples: { [string]: RttRecord } = {}

-- Host ids stay stable across session switches; a changed address starts a new
-- history. Pane ids come from Tern unchanged, including remote panes' opaque ids.
local function rttKey(host: any): string?
	local id = host.id
	if type(id) == "number" then
		return "id:" .. tostring(id)
	end
	if type(host.address) == "string" and host.address ~= "" then
		return "addr:" .. host.address
	end
	return nil
end

local stateNames = {
	connecting = "连接中",
	reconnecting = "重连中",
	stalled = "连接停滞",
	verify = "待验证",
	failed = "连接失败",
}

-- Tern logs a remote host on thread `tern-remote-<label>`: an endpoint ID's first 10 hex digits and "…",
-- otherwise the address's host part.
local function logLabel(host: any): string?
	local address = host.address or ""
	local target = string.match(address, "@(.+)$") or address
	if #target == 64 and string.match(target, "^[0-9a-f]+$") then
		return string.sub(target, 1, 10) .. "…"
	end
	local name = string.match(target, "^%[(.+)%]:%d+$") or string.match(target, "^(.+):%d+$") or target
	return if name ~= "" then name else nil
end

local function updateHosts(cx: any)
	hosts = cx.hosts:list()
	paneHosts = {}
	labelCounts = {}
	local seen: { [string]: boolean } = {}
	for _, host in hosts do
		for _, pane in host.panes do
			paneHosts[pane] = host
		end
		local label = if host.kind == "remote" and host.state == "connected" then logLabel(host) else nil
		if label then
			labelCounts[label] = (labelCounts[label] or 0) + 1
		end
		if host.kind == "remote" then
			local key = rttKey(host)
			if key then
				seen[key] = true
				local record = rttSamples[key]
				if not record or record.address ~= host.address then
					rttSamples[key] = { address = host.address, samples = {}, at = 0 }
				end
			end
		end
	end
	for key in rttSamples do
		if not seen[key] then
			rttSamples[key] = nil
		end
	end
end

-- Keep one point per host every 10 s, independent of the 5 s refresh timer.
-- Missing estimates stay gaps; they are not zero-RTT samples.
local function sampleRtt(now: number)
	for _, host in hosts do
		if host.kind == "remote" and host.state == "connected" and type(host.rtt_ms) == "number" then
			local key = rttKey(host)
			local record = if key then rttSamples[key] else nil
			if record and (#record.samples == 0 or now - record.at >= RTT_INTERVAL_MS) then
				table.insert(record.samples, math.clamp(host.rtt_ms / RTT_MAX_MS, 0, 1))
				if #record.samples > RTT_HISTORY then
					table.remove(record.samples, 1)
				end
				record.at = now
			end
		end
	end
end

-- Tern's live RTT of the host's connection.
local function latency(host: any): string
	if host.kind == "remote" and host.state == "connected" and host.rtt_ms then
		return string.format("%.0f ms", host.rtt_ms)
	end
	return "延迟未知"
end

local function unknown(result: any, reason: string): any
	result.mode, result.label, result.tone, result.reason = "unknown", "路径未知", "warn", reason
	return result
end

local function view(host: any): any
	local result: any = { host = host.name, state = host.state, address = host.address, rtt_ms = host.rtt_ms }
	if host.kind == "local" then
		result.mode, result.label, result.tone = "local", "本机", "muted"
		result.reason = "该 pane 属于本机；其中手动运行的 ssh 不属于 Tern remote 连接。"
		return result
	end
	if host.state ~= "connected" then
		result.mode, result.label = "unknown", stateNames[host.state] or "未连接"
		result.tone = if host.state == "failed" then "error" else "warn"
		result.reason = if host.detail then host.detail.error else "连接尚未就绪"
		return result
	end
	local label = logLabel(host)
	if not label then
		return unknown(result, "主机地址无法对应 Tern 日志线程")
	end
	if (labelCounts[label] or 0) > 1 then
		return unknown(result, "多个已连接主机共用日志线程 tern-remote-" .. label .. "，无法区分")
	end
	if not reading then
		return unknown(result, "尚未读取 Tern 日志")
	end
	result.checked_age_ms = math.max(0, tern.now() - reading.checked)
	if result.checked_age_ms > STALE_MS then
		return unknown(result, "日志证据已过期，等待刷新")
	end
	if reading.reason then
		return unknown(result, reading.reason)
	end
	local way = reading.labels[label]
	if type(way) ~= "table" then
		return unknown(result, "当前 Tern 进程日志中没有该主机的连接记录")
	end
	result.since, result.log = way.since, reading.log
	if way.mode == "loopback" then
		local reason = SSH_TUNNELS[way.port]
		result.mode, result.tone, result.path = "ssh", "accent", "over UDP to " .. way.addr
		result.label = if reason then "SSH隧道" else "本地转发"
		result.reason = reason or ("经本机回环 UDP 入口 " .. way.addr .. "；不是原生 UDP 直连。")
	elseif way.mode == "direct" then
		result.mode, result.label, result.tone, result.path = "direct", "UDP直连", "ok", way.addr
		result.reason = (if way.upgraded then "已从中继升级为原生 UDP 直连 " else "按地址经 UDP 直连 ") .. way.addr
		for _, target in TUNNEL_HOSTS do
			if target.udp_address == host.address then
				result.label = "UDP转发"
				result.reason = "经 " .. way.addr .. " 转发 UDP 数据，不经 SSH/TCP。"
				break
			end
		end
	elseif way.mode == "relay" then
		result.mode, result.label, result.tone, result.path = "relay", "中继", "warn", way.relay
		result.reason = "经中继 " .. way.relay
	else
		return unknown(result, "该连接的日志没有 way= 选路字段")
	end
	return result
end

local function status(cx: any): { any }
	updateHosts(cx)
	local rows = {}
	for _, host in hosts do
		table.insert(rows, view(host))
	end
	return rows
end

-- Widgets are cached per pane input, but hosts, RTT and readings change outside it: redraw after each update.
-- Only from timers, events, commands and process callbacks (a formatter calling refresh raises).
local function redraw()
	local ok, failure = pcall(tern.chrome.refresh)
	if not ok then
		tern.log.warn("connection-status: widget refresh failed:", failure)
	end
end

-- Callbacks waiting for a log reading that starts after they registered.
local waiters: { (any) -> () } = {}
local autoUpgradeUdp: ((any) -> ())? = nil

-- Reads new lines of this Tern process's log; one probe at a time, at most once per poll unless forced.
local function probe(force: boolean?)
	-- The probe is stopped after 8 s: a flag older than that was left by a call that Tern ended before it finished.
	if (probing and tern.now() - attempted < 9000) or (not force and tern.now() - attempted < POLL_MS - 100) then
		return
	end
	probing = true
	attempted = tern.now()
	local notify = waiters
	waiters = {}
	local function finish(cx: any)
		probing = false
		redraw()
		for _, waiter in notify do
			waiter(cx)
		end
		if cx and reading and not reading.reason and autoUpgradeUdp then
			autoUpgradeUdp(cx)
		end
		if cx and #waiters > 0 then
			probe(true)
		end
	end
	local request = tern.json.encode({ cursor = cursor or {}, labels = labels or {} })
	local ok, failure = pcall(function()
		tern.process.run({ "/usr/bin/python3", PROBE }, { stdin = request, timeout_ms = 8000 }, function(process, cx)
			local decoded, answer = pcall(tern.json.decode, process.stdout)
			if process.status == 0 and decoded and type(answer) == "table" and type(answer.labels) == "table" then
				cursor, labels = answer.cursor, answer.labels
				reading = { checked = tern.now(), labels = answer.labels, log = answer.log }
			else
				local reason = if process.timed_out then "读取 Tern 日志超时"
					elseif decoded and type(answer) == "table" and type(answer.reason) == "string" then answer.reason
					else (string.gsub(process.stderr or "", "%s+$", ""))
				reading = { checked = tern.now(), reason = string.sub(if reason ~= "" then reason else "读取 Tern 日志失败", 1, 300) }
			end
			finish(cx)
		end)
	end)
	if not ok then
		reading = { checked = tern.now(), reason = tostring(failure) }
		finish(nil)
	end
end

-- Runs `fn` with a fresh cx (nil when the probe could not start) after a reading that starts from now.
local function afterReading(fn: (any) -> ())
	table.insert(waiters, fn)
	probe(true)
end

local tick: (any) -> ()
local pollTimer: any = nil
local polled = -math.huge

local function armPoll()
	if pollTimer then
		pollTimer:cancel()
	end
	polled = tern.now()
	pollTimer = tern.timer(POLL_MS, tick)
end

local EXTRA_CHECK_COOLDOWN_MS = 60000
local extraEnsuring: { [string]: boolean } = {}
local extraCheckedAt: { [string]: number } = {}

local function ensureExtraTunnels(cx: any, target: any, silent: boolean, restart: boolean?)
	if not target or not target.has_extra_tunnels then
		return
	end
	local name = target.name
	if extraEnsuring[name] then
		if not silent then
			cx:toast("info", "正在检查 " .. name .. " 附加隧道", "请等待上一次操作完成")
		end
		return
	end
	local now = tern.now()
	if silent and not restart and now - (extraCheckedAt[name] or -math.huge) < EXTRA_CHECK_COOLDOWN_MS then
		return
	end
	extraEnsuring[name] = true
	extraCheckedAt[name] = now
	local argv = { "/usr/bin/python3", tern.plugin.dir .. "/recover_tunnel.py", "--extra" }
	if restart then
		table.insert(argv, "--restart")
	end
	table.insert(argv, name)
	if not silent then
		cx:toast("info", "正在检查 " .. name .. " 附加隧道", "已运行时不重启，未运行时自动启动")
	end
	local ok = pcall(function()
		tern.process.run(argv, { timeout_ms = 30000 }, function(result, currentCx)
			extraEnsuring[name] = false
			if not currentCx or silent then
				return
			end
			local output = if result.timed_out then "附加隧道检查超时，已被终止" else string.sub(result.stdout .. result.stderr, 1, 1200)
			currentCx:toast(if result.status == 0 then "success" else "error", if result.status == 0 then "附加隧道可用" else "附加隧道未就绪", output)
		end)
	end)
	if not ok then
		extraEnsuring[name] = false
	end
end

local function ensureConnectedExtraTunnels(cx: any)
	for _, target in TUNNEL_HOSTS do
		if target.has_extra_tunnels then
			for _, host in hosts do
				if host.kind == "remote" and host.state == "connected" and sameTarget(host.address or "", target) then
					ensureExtraTunnels(cx, target, true, false)
					break
				end
			end
		end
	end
end

local function refresh(cx: any)
	-- Whatever asked for this refresh, a poll that has stopped starts again with it.
	if tern.now() - polled > POLL_MS * 2 then
		armPoll()
	end
	updateHosts(cx)
	sampleRtt(tern.now())
	refreshMemory(cx)
	ensureConnectedExtraTunnels(cx)
	redraw()
	for _, host in hosts do
		if host.kind == "remote" and host.state == "connected" then
			probe()
			return
		end
	end
end

-- Tern ends a callback that runs over its budget where it stands. Armed after the work, the next
-- poll was lost with one slow refresh, and with it all polling until the plugin was reloaded.
tick = function(cx: any)
	armPoll()
	if cx then
		refresh(cx)
	end
end


local function showDetails(cx: any)
	updateHosts(cx)
	local pane = cx.session:focused()
	local host = if pane then paneHosts[pane] else nil
	if not host then
		cx:toast("info", "连接方式", "当前 pane 不属于已知主机")
		return
	end
	local info = view(host)
	local title = host.name .. " · " .. info.label
	if host.kind == "remote" then
		title ..= " · " .. latency(host)
	end
	local detail = info.reason or "尚未获得选路证据"
	if info.since then
		detail ..= "；" .. (string.match(info.since, "T(%d+:%d+:%d+)") or info.since) .. " 起"
	end
	cx:toast(if info.mode == "unknown" then "info" else "success", title, detail)
end

tern.command({
	id = "details",
	title = "查看当前连接方式",
	-- Palette-only visibility: the action stays dispatchable by keybind/action.
	available = function(_cx) return false end,
	run = function(cx)
		-- Always on a fresh reading. A probe that cannot start answers with no cx; `cx` is only live until run returns.
		local sync = true
		afterReading(function(freshCx)
			local live = freshCx or (if sync then cx else nil)
			if live then
				showDetails(live)
			end
		end)
		sync = false
	end,
})

-- recover_tunnel.py leaves a healthy tunnel alone and rebuilds a broken one, after checking that SSH reaches the
-- host (that needs the VPN). Exit status 0: Tern authenticates through the tunnel. One run per tunnel at a time.
local RECOVER_TIMEOUT_MS = 120000
local recovering: { [string]: boolean } = {}

-- Calls `done(ok, output, cx)` when the check of tunnel `name` (a TUNNEL_HOSTS name) has ended.
local function recoverTunnel(cx: any, name: string, done: (boolean, string, any) -> ())
	if recovering[name] then
		cx:toast("info", "正在检查 " .. name .. " 隧道", "请等待上一次操作完成")
		return
	end
	recovering[name] = true
	cx:toast("info", "正在检查 " .. name .. " SSH 隧道", "健康时不重启；故障时重建并验证，通常十几秒")
	tern.process.run({ "/usr/bin/python3", tern.plugin.dir .. "/recover_tunnel.py", name }, { timeout_ms = RECOVER_TIMEOUT_MS }, function(result, currentCx)
		recovering[name] = false
		if not currentCx then
			return
		end
		local output = if result.timed_out then "检查超时，已被终止；已启动的隧道仍在运行，请稍后再试" else string.sub(result.stdout .. result.stderr, 1, 1200)
		done(result.status == 0, output, currentCx)
	end)
end

tern.command({
	id = "recover-ssh",
	title = "检查并恢复当前主机 SSH 隧道",
	available = function(_cx) return false end,
	run = function(cx)
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		local target = nil
		if host then
			for _, candidate in TUNNEL_HOSTS do
				if candidate.tunnel and sameTarget(host.address or "", candidate) then
					target = candidate
				end
			end
		end
		if not target then
			cx:toast("info", "当前主机没有 SSH 隧道", if host then host.name else "没有聚焦的 pane")
			return
		end
		recoverTunnel(cx, target.name, function(ok, output, currentCx)
			currentCx:toast(if ok then "success" else "error", if ok then "SSH 隧道可用" else "隧道恢复未通过验证", output)
		end)
	end,
})

tern.command({
	id = "recover-extra-tunnels",
	title = "检查并恢复当前主机附加隧道",
	available = function(_cx) return false end,
	run = function(cx)
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		local target = nil
		if host then
			for _, candidate in TUNNEL_HOSTS do
				if candidate.has_extra_tunnels and sameTarget(host.address or "", candidate) then
					target = candidate
				end
			end
		end
		if not target then
			cx:toast("info", "当前主机没有附加隧道", if host then host.name else "没有聚焦的 pane")
			return
		end
		ensureExtraTunnels(cx, target, false, false)
	end,
})

tern.command({
	id = "hosts-config",
	title = "查看主机配置状态",
	available = function(_cx) return false end,
	run = function(cx)
		if hostConfigError then
			cx:toast("error", "主机配置无法读取", HOST_CONFIG_PATH .. "\n" .. hostConfigError)
		elseif #TUNNEL_HOSTS == 0 then
			cx:toast("info", "尚未配置远端主机", HOST_CONFIG_PATH .. "\n参考插件目录的 hosts.example.json")
		else
			local names = {}
			for _, target in TUNNEL_HOSTS do
				table.insert(names, target.name)
			end
			cx:toast("success", "主机配置已加载", HOST_CONFIG_PATH .. "\n" .. table.concat(names, " · "))
		end
	end,
})

-- Tunnel entries come from hosts.json above; `recover-ssh` works on the focused pane's tunnel.
local function attachedTo(cx: any, target: any): { any }
	updateHosts(cx)
	local found = {}
	for _, host in hosts do
		if host.kind == "remote" and sameTarget(host.address or "", target) then
			table.insert(found, host)
		end
	end
	return found
end

-- The configured tunnel name for any address of that machine, else Tern's host name.
local function displayName(host: any): string
	if host.kind == "local" then
		return "本机"
	end
	for _, target in TUNNEL_HOSTS do
		if sameTarget(host.address or "", target) then
			return target.name
		end
	end
	return host.name
end

-- Canonical machine keys keep a late sample from one host out of another host's widget.
local function memoryKey(host: any): string?
	if host.kind == "local" then
		return "local"
	end
	for _, target in TUNNEL_HOSTS do
		if sameTarget(host.address or "", target) then
			return target.name
		end
	end
	return nil
end

local function currentMemory(host: any): any
	local key = memoryKey(host)
	local sample = if key then memoryReadings[key] else nil
	if host.state ~= "connected" or not sample or not sample.text or tern.now() - sample.checked > STALE_MS then
		return nil
	end
	return sample
end

-- A probe that failed measured nothing: the widget shows "—", and its card says why in a few words.
local function memoryUnavailable(host: any): string
	local key = memoryKey(host)
	if not key or host.state ~= "connected" then
		return "内存不可用"
	end
	local failed = memoryReadings[key]
	if failed and failed.reason and tern.now() - failed.checked <= STALE_MS then
		return "内存不可用 · " .. failed.reason
	end
	-- Neither a reading nor a failure lately: none has come back yet, or none is being taken.
	return "内存不可用 · 等待采样"
end

local function memoryBytes(bytes: number): string
	return if bytes >= 1073741824 then string.format("%.1f GB", bytes / 1073741824)
		elseif bytes >= 1048576 then string.format("%.0f MB", bytes / 1048576)
		elseif bytes >= 1024 then string.format("%.0f KB", bytes / 1024)
		else string.format("%.0f B", bytes)
end

local MEMORY_CARD = ".wgc[data-widget='connection-status/memory']"
-- Rows Tern generates from a card-less widget's `title` (the unavailable fallback).
local MEMORY_TITLE_ROW = MEMORY_CARD .. " .wgc-sec > .wgc-row"
local MEMORY_COLORS = {
	"rgb(from var(--t1) r g b / 78%)",
	"rgb(from var(--t1) r g b / 52%)",
	"rgb(from var(--t1) r g b / 32%)",
	"rgb(from var(--t1) r g b / 15%)",
	"rgb(from var(--t1) r g b / 8%)",
}

local function memoryNumber(value: any): number?
	return if type(value) == "number" and value == value and value >= 0 and value < math.huge then value else nil
end

local function memoryText(value: any, fallback: string): string
	return if type(value) == "string" and value ~= "" then (string.gsub(value, "%c", " ")) else fallback
end

local function memoryPressureStyle(pressure: any, someValue: any, fullValue: any): (string, string)
	local levels: { [string]: { string } } = {
		normal = { "正常", "var(--ok)" },
		warning = { "偏高", "var(--warn)" },
		critical = { "严重", "var(--bad)" },
		unknown = { "未知", "var(--t3)" },
	}
	local level = if type(pressure) == "string" then levels[pressure] or levels.unknown else levels.unknown
	local label = "● " .. level[1]
	local some = memoryNumber(someValue)
	local full = memoryNumber(fullValue)
	if level == levels.unknown and some and some <= 100 then
		label = string.format("PSI %.2f%%", some)
		if full and full <= 100 then
			label ..= string.format(" · full %.2f%%", full)
		end
	end
	return label, level[2]
end

local function memoryColor(index: number): string
	return MEMORY_COLORS[math.min(index, #MEMORY_COLORS)]
end

local function memoryPartColor(index: number, part: any): string
	-- Cached files have their own muted segment on macOS. Unused system
	-- memory and remaining container quota are track, not occupied memory.
	if not part.included and part.id ~= "cached" then
		return "var(--l1)"
	end
	return memoryColor(index)
end

-- The collector's categories are disjoint; excluded categories are outside charged/used memory.
local function memoryBreakdown(answer: any, used: number, total: number): { any }
	local parts = {}
	local included, excluded = 0, 0
	if type(answer) ~= "table" then
		return parts
	end
	for _, part in answer do
		if type(part) ~= "table" then
			return {}
		end
		local bytes = memoryNumber(part.bytes)
		if not bytes or type(part.included) ~= "boolean" or type(part.label) ~= "string" or part.label == "" then
			return {}
		end
		table.insert(parts, { id = part.id, label = memoryText(part.label, "—"), bytes = bytes, included = part.included })
		if part.included then
			included += bytes
		else
			excluded += bytes
		end
	end
	if included > used or excluded > math.max(0, total - used) then
		return {}
	end
	if #parts > 0 and included < used then
		table.insert(parts, { label = "未分类", bytes = used - included, included = true })
	end
	return parts
end

local function memorySplit(parts: { any }, used: number, total: number): string
	local stops = {}
	local offset = 0
	local function segment(bytes: number, color: string)
		local from = math.clamp(offset / total * 100, 0, 100)
		offset += bytes
		local to = math.clamp(offset / total * 100, 0, 100)
		if to > from then
			table.insert(stops, string.format("%s %.4f%%, %s %.4f%%", color, from, color, to))
		end
	end
	if #parts == 0 then
		segment(used, memoryColor(1))
	else
		-- Keep all used segments before the disjoint categories outside used.
		for index, part in parts do
			if part.included then
				segment(part.bytes, memoryPartColor(index, part))
			end
		end
		for index, part in parts do
			if not part.included then
				segment(part.bytes, memoryPartColor(index, part))
			end
		end
	end
	local endPercent = math.clamp(offset / total * 100, 0, 100)
	table.insert(stops, string.format("var(--l1) %.4f%%, var(--l1) 100%%", endPercent))
	return "linear-gradient(to right, " .. table.concat(stops, ", ") .. ")"
end

-- One native widget card serves both hover and click-to-pin. The card API
-- yields real label/text nodes; CSS places each row, so the layout no longer
-- depends on generated title text or character-width guesses.
local MEMORY_ROW = MEMORY_CARD .. " .wgc-plugin-rows > .wgc-plugin-row"

tern.css("memory-card", [[
.wgc[data-widget='connection-status/memory'] {
	position: relative;
	width: 320px;
	max-width: calc(100vw - 24px);
	max-height: calc(100vh - 32px);
	overflow-y: auto;
	scrollbar-width: none;
}
.wgc[data-widget='connection-status/memory'] .wgc-head {
	min-height: 38px;
}
.wgc[data-widget='connection-status/memory'] .wgc-sec {
	display: grid;
	grid-template-columns: repeat(4, minmax(0, 1fr));
	column-gap: 6px;
	padding-top: 0;
	border-top: 0;
}
.wgc[data-widget='connection-status/memory'] .wgc-sec > .wgc-row {
	grid-column: 1 / 5;
	min-width: 0;
}
.wgc[data-widget='connection-status/memory'] .wgc-plugin-row {
	padding: 0;
	background: transparent;
}
.wgc[data-widget='connection-status/memory'] .wgc-plugin-row .wgc-k {
	max-width: none;
}
]])

local function memoryRowRule(rules: { string }, index: number, declarations: string)
	table.insert(rules, MEMORY_ROW .. ":nth-child(" .. tostring(index) .. ") { " .. declarations .. " }")
end

local function memoryCellRule(rules: { string }, index: number, selector: string, declarations: string)
	table.insert(rules, MEMORY_ROW .. ":nth-child(" .. tostring(index) .. ") " .. selector .. " { " .. declarations .. " }")
end

local function memoryCssString(text: string): string
	return '"' .. (string.gsub(text, '[\\"]', "\\%0")) .. '"'
end

-- Card rows are bounded at 200 characters. Cut on a UTF-8 boundary so a long
-- process name cannot fail the JSON reply.
local function memoryClip(text: string, limit: number): string
	if #text <= limit then
		return text
	end
	local cut = limit - 1
	while cut > 0 and not utf8.len(string.sub(text, 1, cut)) do
		cut -= 1
	end
	return string.sub(text, 1, cut) .. "…"
end

local function memoryCard(key: string, sample: any): ({ any }, string)
	local pressure, pressureColor = memoryPressureStyle(sample.pressure, sample.pressure_some_avg10, sample.pressure_full_avg10)
	local rows: { any } = {}
	local rules: { string } = {}
	local function push(row: any): number
		table.insert(rows, row)
		return #rows
	end
	local function style(index: number, declarations: string)
		memoryRowRule(rules, index, declarations)
	end
	local function cell(index: number, selector: string, declarations: string)
		memoryCellRule(rules, index, selector, declarations)
	end
	local function hide(index: number)
		cell(index, ".wgc-k", "display: none;")
		cell(index, ".wgc-v", "display: none;")
	end
	local function divider(name: string): number
		local index = push({ id = name, text = "" })
		style(index, "grid-column: 1 / 5; height: 1px; min-height: 1px; line-height: 1px; margin: 8px -12px 0; background: var(--l1);")
		hide(index)
		return index
	end
	local function heading(name: string, label: string, text: string): number
		local index = push({ id = name, label = label, text = text })
		style(index, "grid-column: 1 / 5; align-items: center; min-height: 18px; line-height: 18px; margin-top: 8px; margin-bottom: 2px;")
		cell(index, ".wgc-k", "flex: none; font: 550 11.5px/16px var(--sans); color: var(--t3);")
		cell(index, ".wgc-v", "flex: 1; overflow: visible; text-align: right; font: 400 11px/16px var(--mono); font-variant-numeric: tabular-nums; color: var(--t4);")
		return index
	end

	-- Pressure badge: an absolute row escapes the scrolling section and sits in
	-- the 38px header band (10px down, 12px from the right), like the built-in.
	local pressureRow = push({ id = "pressure", label = pressure, text = "" })
	style(pressureRow, "position: absolute; top: 10px; right: 12px; width: max-content; height: 20px; min-height: 20px; padding: 0 7px; border-radius: 999px; background: var(--l1); line-height: 20px;")
	cell(pressureRow, ".wgc-k", "flex: none; overflow: visible; white-space: nowrap; font-size: 10px; color: " .. pressureColor .. ";")

	-- Remote identity stays visible; "已用" is implied by the summary below.
	local subtitle: string? = nil
	if key ~= "local" then
		subtitle = key .. (if sample.scope == "container-cache" then " · 含缓存" else "")
	end
	local subtitleRow = push({ id = "subtitle", label = if subtitle then memoryClip(subtitle, 200) else "", text = "" })
	if subtitle then
		style(subtitleRow, "grid-column: 1 / 5; align-items: center; min-height: 16px; line-height: 16px; margin-bottom: 2px;")
		cell(subtitleRow, ".wgc-k", "flex: none; font: 400 11.5px/16px var(--sans); color: var(--t3);")
	else
		style(subtitleRow, "display: none;")
	end

	-- Native summary baseline: large used number, small unit/capacity, and
	-- available memory right-aligned in the non-interactive action button.
	local usedNumber, usedUnit = string.match(memoryBytes(sample.used_bytes), "^(%S+)%s+(.+)$")
	local capacity = string.gsub(memoryBytes(sample.total_bytes), "%.0 ", " ")
	local available = memoryNumber(sample.available_bytes)
	local availableLabel = if sample.scope == "container-cache" then "headroom" else "available"
	local availableText = (if available then memoryBytes(available) else "—") .. " " .. availableLabel
	local summaryRow = push({
		id = "summary",
		label = usedNumber or "—",
		text = (usedUnit or "B") .. " of " .. capacity,
		actions = { { id = "noop", label = availableText } },
	})
	style(summaryRow, "grid-column: 1 / 5; display: flex; align-items: baseline; gap: 6px; min-height: 28px; line-height: 28px; margin-top: 2px;")
	cell(summaryRow, ".wgc-k", "flex: none; overflow: visible; white-space: nowrap; font: 550 24px/28px var(--sans); font-variant-numeric: tabular-nums; letter-spacing: -0.03em; color: var(--t1);")
	cell(summaryRow, ".wgc-v", "flex: none; min-width: 0; overflow: visible; text-align: left; white-space: nowrap; font: 400 11.5px/20px var(--sans); font-variant-numeric: tabular-nums; color: var(--t3);")
	cell(summaryRow, ".wgc-btn", "margin-left: auto; height: auto; padding: 0; border: 0; border-radius: 0; background: none; font: 400 11.5px/20px var(--sans); font-variant-numeric: tabular-nums; color: var(--t3); pointer-events: none;")
	table.insert(rules, "@media (max-width: 359px) { " .. MEMORY_ROW .. ":nth-child(" .. tostring(summaryRow) .. ") { flex-wrap: wrap; } "
		.. MEMORY_ROW .. ":nth-child(" .. tostring(summaryRow) .. ") .wgc-btn { margin-left: 0; width: 100%; text-align: right; } }")

	-- Segmented bar: App, Wired, Compressed, Cached (Linux: Used, Free).
	local parts = memoryBreakdown(sample.breakdown, sample.used_bytes, sample.total_bytes)
	if sample.platform == "linux" and sample.scope == "system" then
		parts = { { id = "used", label = "Used", bytes = sample.used_bytes, included = true } }
		if available and available <= math.max(0, sample.total_bytes - sample.used_bytes) then
			table.insert(parts, { id = "available", label = "Free", bytes = available, included = false })
		end
	end
	local bar = push({ id = "bar", text = "" })
	style(bar, "grid-column: 1 / 5; height: 8px; min-height: 8px; line-height: 8px; margin: 10px 0 8px; border-radius: 3px; overflow: hidden; box-shadow: inset 0 0 0 0.5px var(--l2); background: " .. memorySplit(parts, sample.used_bytes, sample.total_bytes) .. ";")
	hide(bar)

	-- Four fixed legend slots keep row indices stable; unused slots are hidden.
	local slots: { any } = {}
	for index, part in parts do
		slots[index] = part
	end
	if #slots == 0 then
		slots[1] = { placeholder = true, label = "分项 —" }
	end
	for slot = 1, 4 do
		local part = slots[slot]
		local index = push({
			id = "legend-" .. tostring(slot),
			label = if part then memoryClip(memoryText(part.label, "—"), 200) else "",
			text = if part and not part.placeholder then memoryBytes(part.bytes) else "",
		})
		if not part then
			style(index, "display: none;")
		elseif part.placeholder then
			style(index, "grid-column: 1 / 5; align-items: center; height: 20px; min-height: 20px; line-height: 20px;")
			cell(index, ".wgc-k", "flex: none; font: 400 11.5px/20px var(--sans); color: var(--t3);")
			cell(index, ".wgc-v", "display: none;")
		else
			local left = slot % 2 == 1
			style(index, "grid-column: " .. (if left then "1 / 3" else "3 / 5") .. "; align-items: center; gap: 6px; height: 20px; min-height: 20px; line-height: 20px; "
				.. (if left then "margin-right: 5px;" else "margin-left: 5px;"))
			cell(index, ".wgc-k", "flex: 1; font: 400 12px/16px var(--sans); color: var(--t3);")
			cell(index, ".wgc-v", "flex: none; font: 400 11.5px/20px var(--sans); font-variant-numeric: tabular-nums; color: var(--t1);")
			local outline = if not part.included and part.id ~= "cached" then "box-shadow: inset 0 0 0 0.5px var(--l3);" else ""
			table.insert(rules, MEMORY_ROW .. ":nth-child(" .. tostring(index) .. ")::before { content: ''; flex: none; width: 8px; height: 8px; border-radius: 2px; background: " .. memoryPartColor(slot, part) .. "; " .. outline .. " }")
		end
	end

	-- No history chart: swap sits directly below the breakdown.
	local function amountRow(id: string, label: string, text: string)
		local index = push({ id = id, label = label, text = text })
		style(index, "grid-column: 1 / 5; align-items: baseline; min-height: 22px; line-height: 22px;")
		cell(index, ".wgc-k", "flex: 1; font: 400 12px/22px var(--sans); color: var(--t3);")
		cell(index, ".wgc-v", "flex: none; font: 400 11.5px/22px var(--mono); font-variant-numeric: tabular-nums; color: var(--t1); text-align: right;")
	end
	local swapUsed, swapTotal = memoryNumber(sample.swap_used_bytes), memoryNumber(sample.swap_total_bytes)
	local swap = if not swapUsed and not swapTotal then "—"
		else (if swapUsed then memoryBytes(swapUsed) else "—") .. " of " .. (if swapTotal then memoryBytes(swapTotal) else "—")
	amountRow("swap", "Swap used", swap)

	if sample.scope == "container-cache" then
		-- Use the spacer's row slot so the expanded card still fits 32 rows.
		-- Keep the charged summary, bar and quota headroom above unmodified.
		local workingSet = sample.working_set_bytes
		local estimate = if workingSet then memoryBytes(workingSet) .. " · "
			.. memoryBytes(math.max(sample.total_bytes - workingSet, 0)) .. " 可用" else "—"
		amountRow("working-set", "工作集（估算）", estimate)
	else
		local spacer = push({ id = "spacer", text = "" })
		style(spacer, "grid-column: 1 / 5; height: 6px; min-height: 6px; line-height: 6px;")
		hide(spacer)
	end

	local processesExpanded = memoryProcessesExpanded[key] == true
	local count = memoryNumber(sample.process_count)
	if count and count ~= math.floor(count) then
		count = nil
	end

	-- Top apps: bundle-grouped, name bright with a dim count, then the RSS
	-- gauge and value. Expansion replaces this block so the footer stays in the
	-- 32-row card budget.
	if not processesExpanded then
		divider("divider")
		local appsHeader = heading("apps", "Top apps", if count then tostring(count) .. " processes" else "—")
		local apps = {}
		if type(sample.apps) == "table" then
			for _, app in sample.apps do
				if #apps == 5 then break end
				if type(app) == "table" then
					local rss, appCount = memoryNumber(app.rss_bytes), memoryNumber(app.count)
					if rss and appCount and appCount > 0 and appCount == math.floor(appCount) and type(app.name) == "string" and app.name ~= "" then
						table.insert(apps, { name = memoryClip(memoryText(app.name, "—"), 190), rss_bytes = rss, count = appCount })
					end
				end
			end
		end
		local largest = 0
		for _, app in apps do
			largest = math.max(largest, app.rss_bytes)
		end
		if #apps == 0 then
			local empty = push({ id = "apps-empty", label = if count == 0 and type(sample.apps) == "table" then "没有可读进程" else "—", text = "" })
			style(empty, "grid-column: 1 / 5; align-items: center; min-height: 22px; line-height: 22px;")
			cell(empty, ".wgc-k", "flex: none; font: 400 11.5px/22px var(--sans); color: var(--t3);")
			cell(empty, ".wgc-v", "display: none;")
		else
			for index, app in apps do
				local appRow = push({ id = "app-" .. tostring(index), label = app.name, text = memoryBytes(app.rss_bytes) })
				style(appRow, "grid-column: 1 / 5; position: relative; align-items: center; min-height: 22px; line-height: 22px;")
				cell(appRow, ".wgc-k", "flex: 1; min-width: 0; font: 400 12px/22px var(--sans); color: var(--t1);")
				if app.count > 1 then
					table.insert(rules, MEMORY_ROW .. ":nth-child(" .. tostring(appRow) .. ") .wgc-k::after { content: " .. memoryCssString(" ×" .. tostring(app.count)) .. "; font: 400 11px/22px var(--mono); color: var(--t4); }")
				end
				cell(appRow, ".wgc-v", "flex: none; width: 50px; overflow: visible; text-align: right; font: 400 11.5px/22px var(--sans); font-variant-numeric: tabular-nums; color: var(--t1);")
				local percent = if largest > 0 then math.clamp(app.rss_bytes / largest * 100, 0, 100) else 0
				table.insert(rules, MEMORY_ROW .. ":nth-child(" .. tostring(appRow) .. ")::after { content: ''; position: absolute; right: 56px; top: 50%; width: 48px; height: 4px; margin-top: -2px; border-radius: 999px; background: linear-gradient(to right, rgb(from var(--t1) r g b / 55%) 0 "
					.. string.format("%.3f", percent) .. "%, var(--l1) " .. string.format("%.3f", percent) .. "% 100%); }")
			end
		end
	end

	-- Process detail is real per-host state. Remote cards keep the folded
	-- heading; local cards hide it until the palette command asks for details.
	if key ~= "local" or processesExpanded then
		local processes = {}
		if type(sample.processes) == "table" then
			for _, process in sample.processes do
				if #processes == 20 then break end
				if type(process) == "table" then
					local pid, rss = memoryNumber(process.pid), memoryNumber(process.rss_bytes)
					if pid and pid > 0 and pid == math.floor(pid) and rss then
						table.insert(processes, process)
					end
				end
			end
		end
		divider("divider-processes")
		local shown = math.min(#processes, 18)
		local processCount = if type(sample.processes) ~= "table" then "—"
			elseif processesExpanded then tostring(shown) .. (if count then " / " .. tostring(count) else "")
			elseif count then tostring(#processes) .. " / " .. tostring(count) else tostring(#processes)
		local actions = { { id = "toggle-processes", label = if processesExpanded then "收起" else "展开" } }
		local processHeader = push({ id = "processes", label = "进程", text = processCount, actions = actions })
		style(processHeader, "grid-column: 1 / 5; align-items: center; min-height: 18px; line-height: 18px; margin-top: 8px; margin-bottom: 2px;")
		cell(processHeader, ".wgc-k", "flex: none; font: 550 11.5px/16px var(--sans); color: var(--t3);")
		cell(processHeader, ".wgc-v", "flex: 1; overflow: visible; text-align: right; margin-right: 6px; font: 400 11px/16px var(--mono); font-variant-numeric: tabular-nums; color: var(--t4);")
		cell(processHeader, ".wgc-btn", "height: 20px; min-height: 20px; padding: 0 7px; border: 0; border-radius: 5px; background: var(--l1); font: 500 10.5px/20px var(--sans); color: var(--t2);")
		if processesExpanded then
			if #processes == 0 then
				local empty = push({ id = "processes-empty", label = if type(sample.processes) == "table" then "没有可读进程" else memoryText(sample.process_reason, "进程不可用"), text = "" })
				style(empty, "grid-column: 1 / 5; align-items: center; min-height: 22px; line-height: 22px;")
				cell(empty, ".wgc-k", "flex: none; font: 400 10.5px/22px var(--sans); color: var(--t4);")
				cell(empty, ".wgc-v", "display: none;")
			else
				-- One row per process; 18 rows keep a remote card at the 32-row cap.
				for index = 1, shown do
					local process = processes[index]
					local processRow = push({
						id = "process-" .. tostring(index),
						label = memoryClip(memoryText(process.name, "—"), 100),
						text = string.format("PID %.0f · %s", process.pid, memoryBytes(process.rss_bytes)),
					})
					style(processRow, "grid-column: 1 / 5; align-items: center; min-height: 22px; line-height: 22px;")
					cell(processRow, ".wgc-k", "flex: 1; min-width: 0; font: 400 11.5px/22px var(--sans); color: var(--t1);")
					cell(processRow, ".wgc-v", "flex: none; font: 400 10.5px/22px var(--mono); font-variant-numeric: tabular-nums; color: var(--t4); text-align: right;")
				end
				local total = if count then count elseif type(sample.processes) == "table" then #sample.processes else shown
				local remaining = math.max(0, total - shown)
				if remaining > 0 then
					local more = push({ id = "more", label = string.format("还有 %.0f 个进程", remaining), text = "" })
					style(more, "grid-column: 1 / 5; align-items: center; min-height: 18px; line-height: 18px;")
					cell(more, ".wgc-k", "flex: none; font: 400 10.5px/18px var(--sans); color: var(--t4);")
					cell(more, ".wgc-v", "display: none;")
				end
			end
		end
	end

	-- Full-width divider, 40px band and the native activity mark on the right.
	local footer = push({
		id = "footer",
		label = string.format("Updated every %g s", POLL_MS / 1000),
		text = "",
		actions = { { id = "task-manager", label = "Task manager" } },
	})
	style(footer, "grid-column: 1 / 5; display: flex; align-items: center; gap: 8px; min-height: 40px; line-height: 16px; margin: 8px -12px -8px; padding: 7px 14px 8px 12px; border-top: 1px solid var(--l1);")
	cell(footer, ".wgc-k", "flex: 1; font: 400 11.5px/16px var(--sans); color: var(--t3);")
	cell(footer, ".wgc-v", "display: none;")
	cell(footer, ".wgc-btn", "display: inline-flex; align-items: center; gap: 5px; height: 24px; min-height: 24px; padding: 0; border: 0; background: none; font: 500 12px/16px var(--sans); color: var(--t2);")
	local function activityIcon(color: string): string
		return tern.base64.encode("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16'><path d='M1.75 8.5h2.5l1.75-4.75 3 8.5 1.75-3.75h3.5' fill='none' stroke='" .. color .. "' stroke-width='1.45' stroke-linecap='round' stroke-linejoin='round'/></svg>")
	end
	table.insert(rules, MEMORY_ROW .. ":nth-child(" .. tostring(footer) .. ") .wgc-btn::before { content: ''; flex: none; width: 13px; height: 13px; background-image: url(\"data:image/svg+xml;base64," .. activityIcon("#adb1b9") .. "\"); background-size: 100% 100%; background-repeat: no-repeat; }")
	table.insert(rules, "@media (prefers-color-scheme: light) { " .. MEMORY_ROW .. ":nth-child(" .. tostring(footer) .. ") .wgc-btn::before { background-image: url(\"data:image/svg+xml;base64," .. activityIcon("#5e626b") .. "\"); } }")

	return rows, table.concat(rules, "\n")
end

-- Card-less fallback (no focused host or no sample): style the title's three
-- lines as host, pressure badge and reason.
local memoryDefaultCss = string.format([[
%s:first-child { grid-row: 1; grid-column: 1 / 3; }
%s:last-child { grid-row: 2; grid-column: 1 / 5; }
%s:nth-child(2) { grid-row: 1; grid-column: 3 / 5; justify-self: end; align-self: center; padding: 0 7px; min-height: 20px; line-height: 20px; border-radius: 999px; background: var(--l1); }
%s:nth-child(2) .wgc-k { flex: none; overflow: visible; white-space: nowrap; font-size: 10px; color: var(--t3); }
]], MEMORY_TITLE_ROW, MEMORY_TITLE_ROW, MEMORY_TITLE_ROW, MEMORY_TITLE_ROW)
local memoryAppliedCss: string? = nil
local function applyMemoryStyle(style: string)
	if style ~= memoryAppliedCss then
		tern.css("memory-data", style)
		memoryAppliedCss = style
	end
end

-- Dynamic styles belong to the window, so resolve the current focus every time they change.
local function syncMemoryStyle(cx: any)
	local focused = cx.session:focused()
	local host = if focused then paneHosts[focused] else nil
	local sample = if host then currentMemory(host) else nil
	applyMemoryStyle(if sample then sample.css else memoryDefaultCss)
end
applyMemoryStyle(memoryDefaultCss)


local function nonemptyMemoryEnv(name: string): string?
	local value = tern.getenv(name)
	return if value ~= "" then value else nil
end

local memoryControl = nonemptyMemoryEnv("TERN_EXE") or "tern"
if memoryControl == "tern" and tern.runtime.os == "macos" then
	local installed = "/Applications/Tern.app/Contents/MacOS/tern"
	if tern.fs.exists(installed) then
		memoryControl = installed
	end
end
local memoryConfig = string.match(tern.plugin.data, "^(.*)[/\\][^/\\]+[/\\][^/\\]+$")
local memorySocket = nonemptyMemoryEnv("TERN_DAEMON_SOCKET") or nonemptyMemoryEnv("TERN_PANE_SOCKET")
	or (if memoryConfig then memoryConfig .. "/daemon.sock" else nil)

-- Palette access pins the same native card as clicking the widget; nothing is typed into a pane.
local function showMemoryCard(cx: any)
	if not memorySocket then
		cx:toast("error", "内存卡片未打开", "无法定位本机 Tern daemon")
		return
	end
	local ok, failure = pcall(function()
		tern.process.run({ memoryControl, "ctl", "widgets", "card", "connection-status/memory" }, {
			env = { TERN_PANE_SOCKET = memorySocket, TERN_WINDOW_KEY = cx:window_key() },
			timeout_ms = 2000,
		}, function(result, currentCx)
			if not currentCx then
				return
			end
			local decoded, answer = pcall(tern.json.decode, result.stdout)
			local success = result.status == 0 and decoded and type(answer) == "table" and answer.ok == true
			local reason = if result.timed_out then "打开内存卡片超时"
				elseif decoded and type(answer) == "table" and answer.error then tostring(answer.error)
				else result.stderr
			if not success then
				currentCx:toast("error", "内存卡片未打开", reason)
			end
		end)
	end)
	if not ok then
		cx:toast("error", "内存卡片未打开", tostring(failure))
	end
end

local function retireMemoryPanels(cx: any)
	-- Remove only this plugin's obsolete 1.12.x detail canvases, including restored remote replicas.
	for _, canvas in cx.canvas:list() do
		if canvas.owner == tern.plugin.id and string.match(canvas.about, "^内存详情：[%w%-]+$") then
			local info = cx.session:pane(canvas.pane)
			local live = if info and info.block == "tern.canvas" then cx.canvas:get(canvas.pane) else nil
			if live and live.owner == tern.plugin.id and live.about == canvas.about then
				cx.layout:close(canvas.pane)
			end
		end
	end
end

local function memorySample(key: string, answer: any): any
	local used, total = memoryNumber(answer.used_bytes), memoryNumber(answer.total_bytes)
	if not used or not total or total == 0 then
		return nil
	end
	local workingSet = if answer.scope == "container-cache" then memoryNumber(answer.working_set_bytes) else nil
	if workingSet and workingSet > used then
		workingSet = nil
	end
	-- The widget's text, meter and tone use the same estimate. The card's
	-- charged breakdown still uses used_bytes and available_bytes from the probe.
	local ratio = (workingSet or used) / total
	local sample = {
		checked = tern.now(),
		used_bytes = used,
		total_bytes = total,
		available_bytes = answer.available_bytes,
		working_set_bytes = workingSet,
		text = string.format("%.0f%%", ratio * 100),
		ratio = ratio,
		scope = answer.scope,
		platform = answer.platform,
		breakdown = answer.breakdown,
		pressure = answer.pressure,
		pressure_some_avg10 = answer.pressure_some_avg10,
		pressure_full_avg10 = answer.pressure_full_avg10,
		swap_used_bytes = answer.swap_used_bytes,
		swap_total_bytes = answer.swap_total_bytes,
		apps = answer.apps,
		processes = if type(answer.processes) == "table" then answer.processes else nil,
		process_count = answer.process_count,
		process_reason = answer.process_reason,
	}
	sample.card, sample.css = memoryCard(key, sample)
	return sample
end

-- What failed, where and for how long goes to Tern's log, once each time a host's failure changes.
local memoryFailures: { [string]: string } = {}
local function memoryFailure(key: string, process: any, report: any): any
	local kind: string, reason: string
	if process.timed_out then
		kind, reason = "timeout", "探针超时"
	elseif type(report.reason) == "string" and report.reason ~= "" then
		kind, reason = memoryText(report.kind, "failed"), memoryClip(memoryText(report.reason, ""), 120)
	elseif process.status == 0 then
		kind, reason = "invalid", "探针输出无效"
	elseif process.status == -1 then
		kind, reason = "cancelled", "探针被终止"
	else
		kind, reason = "exit", "探针退出码 " .. tostring(process.status)
	end
	local source = memoryText(report.source, "probe")
	local signature = kind .. "/" .. source .. "/" .. reason
	if memoryFailures[key] ~= signature then
		memoryFailures[key] = signature
		local function field(value: any): string
			return if value == nil then "-" else tostring(value)
		end
		tern.log.warn(string.format("connection-status: memory probe failed: host=%s kind=%s source=%s status=%s code=%s attempts=%s elapsed_ms=%s detail=%s",
			key, kind, source, field(process.status), field(report.code), field(report.attempts),
			field(report.elapsed_ms), memoryText(report.detail, "-")))
	end
	return { checked = tern.now(), reason = reason }
end

local function memoryAnswer(key: string, process: any, output: string, cx: any)
	local decoded, answer = pcall(tern.json.decode, output)
	local sample = if process.status == 0 and decoded and type(answer) == "table" then memorySample(key, answer) else nil
	if sample then
		memoryReadings[key] = sample
		memoryFailures[key] = nil
	else
		memoryReadings[key] = memoryFailure(key, process, if decoded and type(answer) == "table" then answer else {})
	end
	if cx then
		updateHosts(cx)
		syncMemoryStyle(cx)
	end
	redraw()
end

-- A remote host is sampled through a follower: one probe process that keeps its SSH session and the
-- host's collector between samples, and answers each line written to it with one sample. Starting a
-- session, a shell and python3 for every sample took longer than a sample may on a loaded host.
local MEMORY_WAIT_MS = 10000
local memoryFollowers: { [string]: any } = {}

local function followMemory(key: string): any
	local follower: any = {}
	follower.child = tern.process.spawn({ "/usr/bin/python3", MEMORY_PROBE, "--follow", key }, {
		stdout = function(line, cx)
			if memoryFollowers[key] == follower and follower.asked then
				follower.asked = nil
				memoryAnswer(key, { status = 0 }, line, cx)
			end
		end,
		exit = function(result, cx)
			if memoryFollowers[key] ~= follower then
				return
			end
			memoryFollowers[key] = nil
			-- A follower that was idle ends itself with status 0; only a failed one owes an explanation.
			if follower.asked and result.status ~= 0 then
				memoryAnswer(key, { status = result.status }, "", cx)
			end
		end,
	})
	memoryFollowers[key] = follower
	return follower
end

local function sampleMemory(host: any)
	local key = memoryKey(host)
	local now = tern.now()
	if not key or host.state ~= "connected" then
		return
	end
	local follower = memoryFollowers[key]
	if follower and follower.asked and now - follower.asked > MEMORY_WAIT_MS then
		-- The follower answers within its own budget, failures included: one that has not is stuck.
		memoryFollowers[key] = nil
		pcall(function()
			follower.child:kill("kill")
		end)
		memoryReadings[key] = memoryFailure(key, { timed_out = true }, {})
		redraw()
		follower = nil
	end
	-- A sample is over within its wait: a busy flag older than that was left by a call that Tern ended before it finished.
	local waited = now - (memoryAttempted[key] or -math.huge)
	if (memoryBusy[key] and waited < MEMORY_WAIT_MS + 1000) or (follower and follower.asked) or waited < POLL_MS - 100 then
		return
	end
	memoryAttempted[key] = now
	local ok, failure = pcall(function()
		if key == "local" then
			memoryBusy[key] = true
			tern.process.run({ "/usr/bin/python3", MEMORY_PROBE, key }, { timeout_ms = MEMORY_WAIT_MS }, function(process, cx)
				memoryBusy[key] = nil
				memoryAnswer(key, process, process.stdout, cx)
			end)
			return
		end
		follower = follower or followMemory(key)
		if not pcall(function()
			follower.child:write("\n")
		end) then
			-- It ended and its exit has not been heard yet: that is no failure of this sample.
			follower = followMemory(key)
			follower.child:write("\n")
		end
		follower.asked = now
	end)
	if not ok then
		memoryBusy[key] = nil
		if follower and memoryFollowers[key] == follower then
			memoryFollowers[key] = nil
			pcall(function()
				follower.child:kill("kill")
			end)
		end
		memoryReadings[key] = memoryFailure(key, {}, { kind = "spawn", reason = "无法启动探针", detail = tostring(failure) })
		redraw()
	end
end

refreshMemory = function(cx: any)
	retireMemoryPanels(cx)
	local focused = cx.session:focused()
	local host = if focused then paneHosts[focused] else nil
	if host then
		sampleMemory(host)
	end
	syncMemoryStyle(cx)
end


tern.command({
	id = "memory-details",
	title = "查看内存占用",
	available = function(_cx) return false end,
	run = function(cx)
		showMemoryCard(cx)
	end,
})

tern.command({
	id = "memory-processes",
	title = "展开／收起内存进程",
	available = function(_cx) return false end,
	run = function(cx)
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		local key = if host then memoryKey(host) else nil
		local sample = if host then currentMemory(host) else nil
		if not key or not sample then
			cx:toast("info", "进程详情不可用", "当前主机还没有有效的内存样本")
			return
		end
		memoryProcessesExpanded[key] = not memoryProcessesExpanded[key]
		sample.card, sample.css = memoryCard(key, sample)
		syncMemoryStyle(cx)
		redraw()
		showMemoryCard(cx)
	end,
})


local function onRelay(host: any): boolean
	return host.state == "connected" and view(host).mode == "relay"
end

local function brief(info: any): string
	return info.label .. (if info.rtt_ms then string.format(" · %.0f ms", info.rtt_ms) else "")
end

-- Calls `done(info, cx)` once the log shows how host `id` is connected (info nil: the host is gone),
-- trying up to `attempts` readings a second apart while the way is still unknown or stale.
local function awaitWay(id: number, attempts: number, done: (any, any) -> (), staleSince: string?)
	afterReading(function(cx)
		if not cx then
			return
		end
		updateHosts(cx)
		local info = nil
		for _, host in hosts do
			if host.id == id then
				info = view(host)
			end
		end
		local stale = staleSince ~= nil and info ~= nil and info.since == staleSince
		if info and (info.mode == "unknown" or stale) and attempts > 1 then
			tern.timer(1000, function()
				awaitWay(id, attempts - 1, done, staleSince)
			end)
			return
		end
		done(info, cx)
	end)
end

-- Tern raises for a host it cannot show or drop (a failed one, say): report it instead of failing the hook.
local function hostOp(cx: any, title: string, op: () -> ()): boolean
	local ok, failure = pcall(op)
	if not ok then
		cx:toast("error", title, tostring(failure))
	end
	return ok
end

-- Tern drops its localhost forwards when the owning host disconnects. Opening the configured link again
-- recreates the forward through Tern's native remote-link path. cx:open uses the focused pane's host, so
-- switch there first and put the previous host back afterwards when this was a background recovery.
local webForwardRestores: { [string]: string } = {}
local function restoreWebForwards(cx: any, target: any, hostId: number, force: boolean?): number
	local configured = target.web_forwards
	if type(configured) ~= "table" or #configured == 0 then
		return 0
	end
	updateHosts(cx)
	local host = nil
	for _, candidate in hosts do
		if candidate.id == hostId and candidate.kind == "remote" and candidate.state == "connected" then
			host = candidate
			break
		end
	end
	if not host then
		return 0
	end
	local info = view(host)
	local since = if type(info.since) == "string" then info.since else ""
	if since == "" and not force then
		return 0
	end
	local signature = tostring(host.id) .. "|" .. (if since ~= "" then since else "manual")
	local pending = {}
	for _, forward in configured do
		if type(forward) == "table" and type(forward.url) == "string" and string.match(forward.url, "^http://") then
			local key = target.name .. "|" .. forward.url
			if force or webForwardRestores[key] ~= signature then
				table.insert(pending, forward)
			end
		end
	end
	if #pending == 0 then
		return 0
	end
	local previous = cx.hosts:current()
	local switched = previous ~= nil and previous.id ~= host.id
	if switched and not hostOp(cx, target.name .. " 无法切换到网页转发主机", function()
		cx.hosts:switch(host.id)
	end) then
		return 0
	end
	local restored = 0
	for _, forward in pending do
		local ok, failure = pcall(function()
			cx:open(forward.url)
		end)
		if ok then
			webForwardRestores[target.name .. "|" .. forward.url] = signature
			restored += 1
		else
			cx:toast("error", target.name .. " 网页转发恢复失败", tostring(failure))
		end
	end
	if switched and previous then
		pcall(function()
			cx.hosts:switch(previous.id)
		end)
	end
	return restored
end

tern.command({
	id = "recover-web-forwards",
	title = "恢复当前主机网页端口转发",
	available = function(_cx) return false end,
	run = function(cx)
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		local target = nil
		if host then
			for _, candidate in TUNNEL_HOSTS do
				if type(candidate.web_forwards) == "table" and #candidate.web_forwards > 0
					and sameTarget(host.address or "", candidate) then
					target = candidate
				end
			end
		end
		if not target or not host or host.state ~= "connected" then
			cx:toast("info", "当前主机没有网页端口转发配置", if host then host.name else "没有聚焦的 pane")
			return
		end
		local restored = restoreWebForwards(cx, target, host.id, true)
		if restored > 0 then
			cx:toast("success", target.name .. " 已请求恢复网页转发", string.format("通过 Tern 重新打开 %d 个 localhost 链接", restored))
		end
	end,
})

-- Dials `address`; only once the log shows the new connection off the relay does it switch there and
-- disconnect `replace` (the relay connections to the same machine).
local function dial(cx: any, target: any, address: string, replace: { any })
	local kept = if #replace > 0 then "；原中继连接未断开" else ""
	cx:toast("info", "正在连接 " .. target.name, "经 SSH 隧道 " .. address .. (if #replace > 0 then "；确认不走中继后再断开中继连接" else ""))
	cx.hosts:add(address):next(function(added, err, addedCx)
		if not addedCx then
			return
		end
		if err or not added then
			addedCx:toast("error", target.name .. " 连接失败", tostring(err or "没有返回主机") .. kept)
			return
		end
		for _, old in replace do
			if old.id == added.id then
				addedCx:toast("error", target.name .. " 未重连", "Tern 把 " .. address .. " 并入了原来的中继连接" .. kept)
				return
			end
		end
		awaitWay(added.id, 4, function(info, doneCx)
			if not info then
				doneCx:toast("error", target.name .. " 新连接已断开", "请重试" .. kept)
				return
			end
			if info.mode == "relay" and #replace > 0 then
				hostOp(doneCx, target.name .. " 无法断开新连接", function()
					doneCx.hosts:disconnect(added.id)
				end)
				doneCx:toast("error", target.name .. " 隧道没有先应答", "新连接也走了中继，已断开它，保留原连接；检查／恢复 SSH 隧道后再试")
				return
			end
			if not hostOp(doneCx, target.name .. " 无法切换到新连接", function()
				doneCx.hosts:switch(added.id)
			end) then
				return
			end
			if info.mode == "unknown" then
				doneCx:toast("info", target.name .. " 已连接", "日志未确认新连接的方式：" .. info.reason .. kept)
				return
			end
			local dropped = 0
			for _, old in replace do
				if hostOp(doneCx, target.name .. " 无法断开中继连接", function()
					doneCx.hosts:disconnect(old.id)
				end) then
					dropped += 1
				end
			end
			restoreWebForwards(doneCx, target, added.id, false)
			local detail = if #replace > 0 then string.format("已断开 %d 条中继连接，远端程序继续运行", dropped) else info.reason
			doneCx:toast(if info.mode == "relay" then "info" else "success", target.name .. " · " .. brief(info), detail)
		end)
	end)
end

-- Connects `target` through its tunnel. Dialing a dead tunnel falls back to the relay and looks like a success,
-- so the tunnel is checked first (`checked`: it was, just now, and works).
local function connectTarget(cx: any, target: any, checked: boolean)
	local relayed = {}
	local pending = nil
	for _, host in attachedTo(cx, target) do
		if host.address == target.udp_address then
			continue -- Legacy fallback must not select a failed UDP forward or its relay path.
		end
		if onRelay(host) then
			table.insert(relayed, host)
		elseif host.state == "connected" then
			ensureExtraTunnels(cx, target, true, false)
			hostOp(cx, target.name .. " 无法切换", function()
				cx.hosts:switch(host.id)
			end)
			return
		else
			pending = pending or host
		end
	end
	if not checked and target.tunnel then
		-- SSH reaches tunneled hosts only with the VPN up: without it the check says so and changes nothing.
		recoverTunnel(cx, target.name, function(ok, output, doneCx)
			if not ok then
				doneCx:toast("error", target.name .. " 隧道不可用，未连接", output)
				return
			end
			-- The check took seconds: decide again on a fresh reading.
			afterReading(function(freshCx)
				if freshCx then
					connectTarget(freshCx, target, true)
				end
			end)
		end)
		return
	end
	if #relayed == 0 then
		if pending and pending.state ~= "failed" then
			-- An active attempt is already dialing; only show it.
			hostOp(cx, target.name .. " · " .. view(pending).label, function()
				cx.hosts:switch(pending.id)
			end)
			return
		end
		if pending then
			-- `hosts:add` reuses a failed attachment without dialing again. Forget only
			-- that failed attachment first; the remote daemon and its programs stay alive.
			if not hostOp(cx, target.name .. " 无法重置失败连接", function()
				cx.hosts:disconnect(pending.id)
			end) then
				return
			end
		end
		dial(cx, target, target.address, {})
		return
	end
	-- Tern keeps one host per address, so when the named tunnel entry itself fell back to the relay,
	-- dial the tunnel's other pinned address.
	local address = target.address
	for _, host in relayed do
		if host.address == target.address then
			address = target.fallback
		end
	end
	if not address then
		cx:toast("error", target.name .. " 未重连", target.address .. " 本身正走中继，且没有备用地址；未断开")
		return
	end
	dial(cx, target, address, relayed)
end

local UDP_AUTO_BASE_MS = 30000
local UDP_AUTO_MAX_MS = 300000
local udpPreparing: { [string]: boolean } = {}
local udpAutoAttempted: { [string]: number } = {}
local udpAutoCooldown: { [string]: number } = {}
local udpAutoLastSince: { [string]: string } = {}

local function udpVerified(target: any, info: any): boolean
	local address = target.udp_address
	if not address or not info or info.mode ~= "direct" then
		return false
	end
	local endpoint = string.match(address, "@(.+)$") or address
	local ip, port = string.match(endpoint, "^([%d.]+):(%d+)$")
	local mapped = if ip and port then "[::ffff:" .. ip .. "]:" .. port else nil
	return info.path == endpoint or info.path == mapped
end

local function resetUdpBackoff(name: string)
	udpAutoCooldown[name] = nil
	udpAutoAttempted[name] = nil
end

local function noteUdpFailure(name: string)
	local prev = udpAutoCooldown[name]
	udpAutoCooldown[name] = if prev then math.min(prev * 2, UDP_AUTO_MAX_MS) else UDP_AUTO_BASE_MS
	udpAutoAttempted[name] = tern.now()
end

local function runPrepareUdp(name: string, done: (any, any) -> ())
	tern.process.run({ "/usr/bin/python3", tern.plugin.dir .. "/prepare_udp.py", name }, { timeout_ms = 45000 }, done)
end

local function deferMs(ms: number, fn: (any) -> ())
	tern.timer(ms, fn)
end

local function connectPreferred(cx: any, target: any, silent: boolean?)
	local address = target.udp_address
	if not address then
		if not silent then
			connectTarget(cx, target, false)
		end
		return
	end
	local function verified(info: any): boolean
		return udpVerified(target, info)
	end
	local function finish(doneCx: any, id: number, shouldSwitch: boolean): boolean
		if shouldSwitch and not hostOp(doneCx, target.name .. " 无法切换到 UDP", function() doneCx.hosts:switch(id) end) then
			return false
		end
		for _, other in attachedTo(doneCx, target) do
			if other.id ~= id and (other.address == target.address or other.address == target.fallback) then
				hostOp(doneCx, target.name .. " 无法收起旧连接", function() doneCx.hosts:disconnect(other.id) end)
			end
		end
		restoreWebForwards(doneCx, target, id, false)
		return true
	end
	for _, host in attachedTo(cx, target) do
		if host.address == address and verified(view(host)) then
			resetUdpBackoff(target.name)
			if not silent then
				ensureExtraTunnels(cx, target, true, false)
				finish(cx, host.id, true)
			end
			return
		end
	end
	if udpPreparing[target.name] then
		if not silent then
			cx:toast("info", "仍在检查 " .. target.name .. " 的 UDP 路径")
		end
		return
	end
	local function fallback(currentCx: any, why: string)
		udpPreparing[target.name] = nil
		noteUdpFailure(target.name)
		redraw()
		if not silent then
			currentCx:toast("info", target.name .. " 的 UDP 路径未通过，改用备用连接", why)
			connectTarget(currentCx, target, false)
		end
	end
	udpPreparing[target.name] = true
	udpAutoAttempted[target.name] = tern.now()
	redraw()
	if not silent then
		cx:toast("info", "正在验证 " .. target.name .. " 的 UDP 转发", "保留现有连接，验证后才切换")
	end
	local ok, failure = pcall(function()
		runPrepareUdp(target.name, function(process, readyCx)
			if not readyCx then
				udpPreparing[target.name] = nil
				return
			end
			if process.status ~= 0 then
				fallback(readyCx, string.sub(process.stderr or "", 1, 700))
				return
			end
			updateHosts(readyCx)
			local focused = readyCx.session:focused()
			local focusedHost = if focused then paneHosts[focused] else nil
			local wasOnTarget = focusedHost ~= nil and type(focusedHost.address) == "string" and sameTarget(focusedHost.address, target)
			local staleSameAddr: any = nil
			for _, host in attachedTo(readyCx, target) do
				if host.address == address then
					if verified(view(host)) then
						udpPreparing[target.name] = nil
						resetUdpBackoff(target.name)
						redraw()
						if not silent then
							ensureExtraTunnels(readyCx, target, true, false)
							finish(readyCx, host.id, true)
						end
						return
					end
					staleSameAddr = host
				end
			end
			local staleSince: string? = nil
			local disconnectedStale = false
			local function dialUdp(dialCx: any)
				if not dialCx then
					udpPreparing[target.name] = nil
					return
				end
				dialCx.hosts:add(address):next(function(added, err, addedCx)
					if not addedCx then
						udpPreparing[target.name] = nil
						return
					end
					if not added or err then
						if disconnectedStale and #attachedTo(addedCx, target) == 0 then
							pcall(function() addedCx.hosts:add(target.address) end)
						end
						fallback(addedCx, tostring(err or "没有返回主机"))
						return
					end
					awaitWay(added.id, 5, function(info, doneCx)
						udpPreparing[target.name] = nil
						if verified(info) and finish(doneCx, added.id, not silent or wasOnTarget) then
							resetUdpBackoff(target.name)
							ensureExtraTunnels(doneCx, target, true, false)
							redraw()
							doneCx:toast("success", target.name .. " · UDP转发", if silent then "已自动切回 UDP（SSH 隧道仍保留备用）" else "SSH 隧道仍可用作备用")
						else
							noteUdpFailure(target.name)
							redraw()
							if not disconnectedStale and added.address == address then
								hostOp(doneCx, target.name .. " 无法收起未验证的连接", function() doneCx.hosts:disconnect(added.id) end)
							elseif disconnectedStale and wasOnTarget then
								pcall(function() doneCx.hosts:switch(added.id) end)
							end
							if not silent then
								doneCx:toast("info", target.name .. " 的 UDP 路径未通过，改用备用连接", "新连接未确认走指定的 UDP 地址")
								connectTarget(doneCx, target, false)
							end
						end
					end, staleSince)
				end)
			end
			if staleSameAddr then
				local oldInfo = view(staleSameAddr)
				staleSince = if type(oldInfo.since) == "string" then oldInfo.since else nil
				local label = logLabel(staleSameAddr)
				if label then
					if labels then labels[label] = nil end
					if reading and reading.labels then reading.labels[label] = nil end
				end
				-- `hosts:add` reuses an existing attachment without redialing, even if it fell back to SSH/relay.
				-- Now that prepare_udp.py has verified the UDP endpoint, drop the stale attachment so Tern redials UDP.
				disconnectedStale = hostOp(readyCx, target.name .. " 无法重置旧连接", function()
					readyCx.hosts:disconnect(staleSameAddr.id)
				end)
				if disconnectedStale then
					deferMs(250, dialUdp)
					return
				end
			end
			dialUdp(readyCx)
		end)
	end)
	if not ok then
		fallback(cx, tostring(failure))
	end
end

autoUpgradeUdp = function(cx: any)
	if not reading or reading.reason then
		return
	end
	local now = tern.now()
	for _, target in TUNNEL_HOSTS do
		if not target.udp_address then
			continue
		end
		local hasDirect = false
		local fallbackHost: any = nil
		local fallbackInfo: any = nil
		for _, host in attachedTo(cx, target) do
			if host.state == "connected" then
				local info = view(host)
				if udpVerified(target, info) then
					hasDirect = true
					break
				elseif info.mode == "ssh" or info.mode == "relay" then
					fallbackHost = host
					fallbackInfo = info
				end
			end
		end
		if hasDirect then
			resetUdpBackoff(target.name)
			udpAutoLastSince[target.name] = nil
		elseif fallbackHost and fallbackInfo and not udpPreparing[target.name] then
			local since = if type(fallbackInfo.since) == "string" then fallbackInfo.since else ""
			if since ~= "" and udpAutoLastSince[target.name] ~= since then
				udpAutoLastSince[target.name] = since
				resetUdpBackoff(target.name)
			end
			local cooldown = udpAutoCooldown[target.name] or 0
			if now - (udpAutoAttempted[target.name] or -math.huge) >= cooldown then
				connectPreferred(cx, target, true)
			end
		end
	end
end

local CONNECT_MOUNT_ID = "connect-picker"
local connectModalOpen = false
local connectChoices: { any } = {}

local function closeConnectOverlay()
	if not connectModalOpen then
		connectChoices = {}
		return
	end
	connectModalOpen = false
	connectChoices = {}
	pcall(tern.ui.unmount, CONNECT_MOUNT_ID)
end

local function applyHostChoice(currentCx: any, choice: any)
	if not currentCx or not choice then
		return
	end
	if choice.host_id then
		hostOp(currentCx, "无法切换到本机", function()
			currentCx.hosts:switch(choice.host_id)
		end)
		return
	end
	local target = nil
	for _, candidate in TUNNEL_HOSTS do
		if candidate.name == choice.target_name then
			target = candidate
		end
	end
	if not target then
		return
	end
	-- Decide on a fresh reading, not the list's snapshot.
	afterReading(function(freshCx)
		if freshCx then
			connectPreferred(freshCx, target)
		end
	end)
end

tern.command({
	id = "connect",
	title = "连接主机（本机 / 已配置远端）",
	run = function(cx)
		if connectModalOpen then
			closeConnectOverlay()
			return
		end
		local current = cx.hosts:current()
		updateHosts(cx)
		local items: { any } = {}
		local uiItems: { any } = {}
		for _, host in hosts do
			if host.kind == "local" then
				local isCurrent = host.id == current.id
				local idx = #items + 1
				table.insert(items, { label = "本机", detail = "本地 · 选择后切换", group = "主机", host_id = host.id, current = isCurrent })
				table.insert(uiItems, {
					index = idx,
					label = "本机",
					detail = "本地 · 选择后切换",
					badge = "本地",
					tone = "ok",
					action = if isCurrent then "当前" else "切换",
					current = isCurrent,
				})
			end
		end
		for _, target in TUNNEL_HOSTS do
			-- Same priority as connectTarget: a connected non-relay host, then relay ones, then unready ones.
			local connected, relayed, pending = nil, nil, nil
			local isCurrent = false
			for _, host in attachedTo(cx, target) do
				isCurrent = isCurrent or host.id == current.id
				if onRelay(host) then
					relayed = relayed or host
				elseif host.state == "connected" then
					connected = connected or host
				else
					pending = pending or host
				end
			end
			local state = if target.udp_address then "优先 UDP 转发 · SSH 隧道备用"
				elseif connected then brief(view(connected)) .. " · 选择后切换"
				elseif relayed then "中继 · " .. latency(relayed) .. " · 选择后" .. (if target.tunnel then "检查隧道，换到隧道并断开中继" else "直连并断开中继")
				elseif pending then view(pending).label .. (if pending.state == "failed" then " · 选择后重连" else " · 选择后切换")
				elseif target.tunnel then "未连接 · 选择后检查隧道并连接"
				else "未连接 · 选择后直连"
			local badge = if connected then brief(view(connected))
				elseif relayed then "中继 · " .. latency(relayed)
				elseif pending then view(pending).label
				else "未连接"
			local tone = if connected then "ok"
				elseif relayed then "warn"
				elseif pending then (if pending.state == "failed" then "error" else "warn")
				else "muted"
			local actionLabel = if isCurrent then "当前"
				elseif connected then "切换"
				elseif relayed then "切换直连"
				elseif pending and pending.state == "failed" then "重连"
				elseif pending then "切换"
				else "连接"
			-- Way and RTT first: the picker cuts the dim detail off at the row's end.
			local idx = #items + 1
			table.insert(items, { label = target.name, detail = state .. " · " .. target.detail, group = "主机", target_name = target.name, current = isCurrent })
			table.insert(uiItems, {
				index = idx,
				label = target.name,
				detail = state .. " · " .. target.detail,
				badge = badge,
				tone = tone,
				action = actionLabel,
				current = isCurrent,
			})
		end
		if tern.ui and tern.ui.mount then
			connectChoices = items
			local okMount = pcall(tern.ui.mount, CONNECT_MOUNT_ID, {
				ui = "connect",
				slot = "overlay.modal",
				model = { items = uiItems },
				event = function(ev: any, eventCx: any)
					if type(ev) ~= "table" then
						return
					end
					if ev.key == "close" then
						closeConnectOverlay()
						return
					end
					if ev.key == "pick" then
						local idx = tonumber(ev.value)
						local choice = if idx then connectChoices[idx] else nil
						closeConnectOverlay()
						applyHostChoice(eventCx, choice)
					end
				end,
				closed = function(_reason: string, _failErr: string?)
					connectModalOpen = false
					connectChoices = {}
				end,
			})
			if okMount then
				connectModalOpen = true
				return
			end
			connectChoices = {}
		end
		cx:pick({ items = items, placeholder = "选择主机…", action = "切换" }):next(function(choice, err, currentCx)
			if not currentCx then
				return
			end
			if err then
				currentCx:toast("error", "连接主机失败", err)
				return
			end
			applyHostChoice(currentCx, choice)
		end)
	end,
})

local FAILOVER_SCRIPT = tern.plugin.dir .. "/failover_host.py"
local FAILOVER_TIMEOUT_MS = 130000
local failoverBusy: { [string]: boolean } = {}
local snapshotBusy: { [string]: boolean } = {}

local function failoverTargets(): { any }
	local out: { any } = {}
	for _, target in TUNNEL_HOSTS do
		if type(target.failover) == "table" then
			table.insert(out, target)
		end
	end
	return out
end

local function runFailover(cx: any, target: any, sshSpec: string)
	if failoverBusy[target.name] then
		cx:toast("info", "正在切机恢复 " .. target.name, "请等待上一次切机操作完成")
		return
	end
	failoverBusy[target.name] = true
	cx:toast("info", "正在切机恢复 " .. target.name, "目标 " .. sshSpec .. "；启动远端服务并从 NFS 快照恢复，通常需 10–30 秒")
	local oldAttachments = attachedTo(cx, target)
	local oldAddress = target.address
	tern.process.run(
		{ "/usr/bin/python3", FAILOVER_SCRIPT, "failover", target.name, sshSpec },
		{ timeout_ms = FAILOVER_TIMEOUT_MS },
		function(result, doneCx)
			failoverBusy[target.name] = nil
			if not doneCx then
				return
			end
			if result.timed_out then
				doneCx:toast("error", target.name .. " 切机恢复超时", "请检查目标容器网络与日志后重试")
				return
			end
			if result.status ~= 0 then
				local detail = string.sub((result.stderr or "") .. (result.stdout or ""), 1, 900)
				doneCx:toast("error", target.name .. " 切机恢复失败", detail)
				return
			end
			local okDecode, payload = pcall(tern.json.decode, result.stdout or "")
			if not okDecode or type(payload) ~= "table" or type(payload.address) ~= "string" or payload.address == "" then
				doneCx:toast("error", target.name .. " 切机返回异常", string.sub(result.stdout or "", 1, 500))
				return
			end
			target.address = payload.address
			if type(payload.ip) == "string" and payload.ip ~= "" then
				target.alias = payload.ip
			end
			if type(payload.port) == "string" and payload.port ~= "" then
				target.port = payload.port
			end
			if type(payload.endpoint) == "string" and payload.endpoint ~= "" then
				target.endpoint = payload.endpoint
			end
			local oldFollower = memoryFollowers[target.name]
			if oldFollower then
				memoryFollowers[target.name] = nil
				pcall(function()
					oldFollower.child:kill("kill")
				end)
			end
			memoryReadings[target.name] = nil
			memoryAttempted[target.name] = nil
			local summary = if type(payload.summary) == "string" and payload.summary ~= "" then payload.summary else ("已恢复到 " .. payload.address)
			doneCx.hosts:add(payload.address):next(function(added, addErr, addedCx)
				if not addedCx then
					return
				end
				if addErr or not added then
					addedCx:toast("info", target.name .. " 已切机恢复，请手动连接", payload.address .. "\n" .. tostring(addErr or summary))
					return
				end
				hostOp(addedCx, target.name .. " 无法切换到新主机", function()
					addedCx.hosts:switch(added.id)
				end)
				if oldAddress ~= payload.address then
					for _, old in oldAttachments do
						if old.id ~= added.id and old.state ~= "connected" then
							pcall(function()
								addedCx.hosts:disconnect(old.id)
							end)
						end
					end
				end
				addedCx:toast("success", target.name .. " 切机恢复完成", summary .. "\n" .. payload.address)
				probe(true)
			end)
		end
	)
end

local function pickFailoverDestination(cx: any, target: any)
	local items: { any } = {}
	local candidates = if type(target.failover) == "table" and type(target.failover.candidates) == "table"
		then target.failover.candidates
		else {}
	for _, cand in candidates do
		if type(cand) == "table" and type(cand.ssh) == "string" and cand.ssh ~= "" then
			local label = if type(cand.label) == "string" and cand.label ~= "" then cand.label else cand.ssh
			local detail = if type(cand.detail) == "string" and cand.detail ~= "" then cand.detail else cand.ssh
			table.insert(items, { label = label, detail = detail, group = "备用容器", ssh = cand.ssh })
		end
	end
	table.insert(items, { label = "输入其他 SSH 地址…", detail = "例如 ssh://user@host:port 或 ~/.ssh/config 别名", group = "自定义", custom = true })
	cx:pick({ items = items, placeholder = "选择 " .. target.name .. " 切机目标容器…", action = "切机恢复" }):next(function(choice, err, nextCx)
		if not nextCx or err or not choice then
			if nextCx and err then
				nextCx:toast("error", "选择切机目标失败", tostring(err))
			end
			return
		end
		if choice.custom then
			nextCx:prompt({ placeholder = "ssh://user@host:port 或 SSH 别名", action = "切机恢复" }):next(function(text, promptErr, promptCx)
				if not promptCx or promptErr then
					return
				end
				local trimmed = if type(text) == "string" then string.match(text, "^%s*(.-)%s*$") else ""
				if trimmed and trimmed ~= "" then
					runFailover(promptCx, target, trimmed)
				end
			end)
			return
		end
		if type(choice.ssh) == "string" and choice.ssh ~= "" then
			runFailover(nextCx, target, choice.ssh)
		end
	end)
end

local function runSnapshotSave(cx: any, target: any)
	if snapshotBusy[target.name] then
		cx:toast("info", "正在保存 " .. target.name .. " 会话快照", "请等待上一次操作完成")
		return
	end
	snapshotBusy[target.name] = true
	cx:toast("info", "正在保存 " .. target.name .. " 会话快照", "写入共享 NFS")
	tern.process.run(
		{ "/usr/bin/python3", FAILOVER_SCRIPT, "snapshot", target.name },
		{ timeout_ms = 30000 },
		function(result, doneCx)
			snapshotBusy[target.name] = nil
			if not doneCx then
				return
			end
			if result.timed_out then
				doneCx:toast("error", target.name .. " 快照保存超时", "请检查远端 SSH 连通性")
				return
			end
			if result.status ~= 0 then
				doneCx:toast("error", target.name .. " 快照保存失败", string.sub((result.stderr or "") .. (result.stdout or ""), 1, 800))
				return
			end
			local okDecode, payload = pcall(tern.json.decode, result.stdout or "")
			local detail = if okDecode and type(payload) == "table" and type(payload.summary) == "string"
				then payload.summary
				else string.sub(result.stdout or "", 1, 500)
			doneCx:toast("success", target.name .. " 会话快照已保存", detail)
		end
	)
end

tern.command({
	id = "failover",
	title = "切机恢复会话（从 NFS 快照）",
	run = function(cx)
		local targets = failoverTargets()
		if #targets == 0 then
			cx:toast("info", "尚未配置切机恢复", "请在 " .. HOST_CONFIG_PATH .. " 中为主机添加 failover 配置")
			return
		end
		if #targets == 1 then
			pickFailoverDestination(cx, targets[1])
			return
		end
		local items: { any } = {}
		for _, t in targets do
			table.insert(items, { label = t.name, detail = t.address, group = "主机", target = t })
		end
		cx:pick({ items = items, placeholder = "选择要切机恢复的主机…", action = "下一步" }):next(function(choice, err, nextCx)
			if nextCx and not err and choice and choice.target then
				pickFailoverDestination(nextCx, choice.target)
			end
		end)
	end,
})

tern.command({
	id = "snapshot-save",
	title = "立即保存会话快照（NFS）",
	run = function(cx)
		local targets = failoverTargets()
		if #targets == 0 then
			cx:toast("info", "尚未配置会话快照", "请在 " .. HOST_CONFIG_PATH .. " 中为主机添加 failover 配置")
			return
		end
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		if host and type(host.address) == "string" then
			for _, t in targets do
				if sameTarget(host.address, t) then
					runSnapshotSave(cx, t)
					return
				end
			end
		end
		if #targets == 1 then
			runSnapshotSave(cx, targets[1])
			return
		end
		local items: { any } = {}
		for _, t in targets do
			table.insert(items, { label = t.name, detail = t.address, group = "主机", target = t })
		end
		cx:pick({ items = items, placeholder = "选择要保存快照的主机…", action = "保存快照" }):next(function(choice, err, nextCx)
			if nextCx and not err and choice and choice.target then
				runSnapshotSave(nextCx, choice.target)
			end
		end)
	end,
})

tern.carly.export("status", {
	sig = "status() -> {ConnectionStatus}",
	doc = "读取当前窗口每个主机的连接方式、RTT和实际选路证据；不更改连接。",
}, function(cx)
	return status(cx)
end)

-- Widget bar entry (palette › Edit widgets…): `connection-status/rtt`.
-- Formatters see only the focused pane; its host comes from updateHosts. Like
-- the standalone host-latency widget, it hides on local panes and keeps a
-- 10-minute RTT history.
tern.chrome.widget("rtt", {
	name = "连接方式",
	icon = "gauge",
	description = "当前 pane 的连接方式（直连 / SSH隧道 / 中继）与 RTT；保留 10 分钟曲线，悬停查看，点击固定卡片",
	styles = { "text", "graph", "bar", "ring" },
	render = function(pane)
		if not pane then
			return nil
		end
		local host = paneHosts[pane.pane]
		if not host or host.kind ~= "remote" then
			return nil
		end
		local info = view(host)
		local rttText = if type(host.rtt_ms) == "number" then string.format("%.0fms", host.rtt_ms) else nil
		local rttTone = if type(host.rtt_ms) ~= "number" then "muted"
			elseif host.rtt_ms < 300 then "success"
			elseif host.rtt_ms < 600 then "warn"
			else "error"
		local shortWay = if info.label == "SSH隧道" then "SSH"
			elseif info.label == "本地转发" then "转发"
			elseif info.label == "UDP直连" or info.label == "UDP转发" then "UDP"
			elseif info.label == "路径未知" then "未知"
			else info.label
		local text, tone = shortWay, "muted"
		if host.state ~= "connected" then
			text = info.label
			tone = if host.state == "failed" then "error" else "warn"
		else
			text = if rttText then (shortWay .. " " .. rttText) else shortWay
			if info.mode == "relay" then
				tone = if rttTone == "error" then "error" else "warn"
			elseif rttText then
				tone = rttTone
			elseif info.mode == "unknown" then
				tone = "warn"
			else
				tone = "muted"
			end
		end
		local key = rttKey(host)
		local record = if key then rttSamples[key] else nil
		local card: { any } = {
			{ id = "host", label = "主机", text = displayName(host) },
		}
		if host.state ~= "connected" then
			table.insert(card, {
				id = "refresh",
				label = "状态",
				text = info.label,
				tone = if host.state == "failed" then "error" else "warn",
				actions = { { id = "refresh", label = "刷新" } },
			})
		else
			local wayTone = if info.mode == "direct" then "ok"
				elseif info.mode == "ssh" then "ok"
				else "warn"
			local udpTarget = udpTargetFor(host)
			local wayActions = if udpTarget and info.mode ~= "direct"
				then { { id = "switch-udp", label = if udpPreparing[udpTarget.name] then "切换中…" else "切 UDP" } }
				else nil
			table.insert(card, { id = "way", label = "方式", text = info.label, tone = wayTone, actions = wayActions })
			table.insert(card, {
				id = "refresh",
				label = "延迟",
				text = rttText or "测量中",
				tone = if not rttText then "muted" elseif rttTone == "success" then "ok" else rttTone,
				actions = { { id = "refresh", label = "刷新" } },
			})
		end
		return {
			text = text,
			tone = tone,
			card = card,
			value = if type(host.rtt_ms) == "number" then math.clamp(host.rtt_ms / RTT_MAX_MS, 0, 1) else nil,
			series = if record then record.samples else nil,
		}
	end,
})

-- Native meters use --wg-fill independently of the label's tone; keep both on theme colors.
tern.css("memory-colors", [[
.wg[data-widget='connection-status/memory'][data-tone='ok'] { --wg-fill: var(--ok); }
.wg[data-widget='connection-status/memory'][data-tone='warn'] { --wg-fill: var(--warn); }
.wg[data-widget='connection-status/memory'][data-tone='error'] { --wg-fill: var(--bad); }
.wg[data-widget='connection-status/rtt'][data-tone='success'] { --wg-fill: var(--ok); }
.wg[data-widget='connection-status/rtt'][data-tone='warn'] { --wg-fill: var(--warn); }
.wg[data-widget='connection-status/rtt'][data-tone='warn'] :is(.wg-ico, .wg-v) { color: var(--warn-ink, var(--warn)); }
.wg[data-widget='connection-status/rtt'][data-tone='error'] { --wg-fill: var(--bad); }
.wg[data-widget='connection-status/rtt'][data-tone='error'] :is(.wg-ico, .wg-v) { color: var(--bad-ink, var(--bad)); }
]])

tern.chrome.widget("memory", {
	name = "内存",
	icon = "ram",
	description = "当前主机内存与进程占用；悬停查看，点击固定卡片",
	styles = { "ring", "bar", "text" },
	render = function(pane)
		local host = if pane then paneHosts[pane.pane] else nil
		if not host then
			return nil
		end
		local sample = currentMemory(host)
		return {
			text = if sample then sample.text else "—",
			value = if sample then math.clamp(sample.ratio, 0, 1) else nil,
			tone = if not sample then "muted"
				elseif sample.ratio >= 0.9 then "error"
				elseif sample.ratio >= 0.7 then "warn"
				else "ok",
			card = if sample then sample.card else nil,
			title = if sample then nil else memoryText(displayName(host), "未知主机") .. "\n● 未知\n" .. memoryUnavailable(host),
		}
	end,
})

-- Card buttons: the process heading toggles details in place; the footer
-- opens Tern's own Task Manager block. Rebuild the card before refreshing so
-- a pinned or hovered card shows the new row set immediately.
tern.on("widget_action", function(event, cx)
	if event.widget == "rtt" and event.row == "way" and event.act == "switch-udp" then
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		local target = udpTargetFor(host)
		if target then
			connectPreferred(cx, target, false)
		end
		return true
	end
	if event.widget == "rtt" and event.row == "refresh" and event.act == "refresh" then
		updateHosts(cx)
		sampleRtt(tern.now())
		probe(true)
		redraw()
		return true
	end
	if event.widget ~= "memory" then
		return false
	end
	if event.act == "toggle-processes" then
		updateHosts(cx)
		local focused = cx.session:focused()
		local host = if focused then paneHosts[focused] else nil
		local key = if host then memoryKey(host) else nil
		local sample = if host then currentMemory(host) else nil
		if key and sample then
			memoryProcessesExpanded[key] = not memoryProcessesExpanded[key]
			sample.card, sample.css = memoryCard(key, sample)
			syncMemoryStyle(cx)
			redraw()
		end
		return true
	elseif event.act == "task-manager" then
		cx:command("new_task_manager_block")
		return true
	elseif event.act == "noop" then
		return true
	end
	return false
end)

for _, event in { "focus", "pane_created", "pane_closed", "tab_created", "tab_closed" } do
	tern.on(event, function(_event, cx)
		refresh(cx)
	end)
end
tern.on("window_start", function(cx)
	refresh(cx)
end)
tern.on("unload", function()
	-- A follower would end by itself when its input closes; ending it here frees its SSH session at once.
	for _, follower in memoryFollowers do
		pcall(function()
			follower.child:kill()
		end)
	end
end)
tern.timer(0, tick)
