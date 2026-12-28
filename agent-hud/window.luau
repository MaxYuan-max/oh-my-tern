--!strict
-- Agents 面板：基于 Tern 1.0.2 overlay.panel 的无 pane 常驻悬浮面板。
-- 数据来自 cx.agents:list()；点击行 → cx.layout:focus(pane) 跳转；"+ New agent" 启动新 agent。
local LEGACY_ABOUT = "agent-hud:floating agents panel"
local MOUNT_ID = "agents-hud"
local TICK_MS = 2000

---------------------------------------------------------------- data helpers

local function sanitize(s: any): string
	if type(s) ~= "string" then
		return tostring(s)
	end
	local cleaned = string.gsub(s, "%c", " ")
	cleaned = string.gsub(cleaned, "%s+", " ")
	return (string.gsub(cleaned, "^%s+", ""))
end

-- Approximate display width: ASCII = 1 column, other (mostly wide) = 2.
local function nextCharAt(s: string, i: number): (number, number)
	local byte = string.byte(s, i)
	if byte < 0x80 then
		return 1, 1
	elseif byte >= 0xC0 and byte < 0xE0 then
		return 2, 2
	elseif byte >= 0xE0 and byte < 0xF0 then
		return 3, 2
	elseif byte >= 0xF0 then
		return 4, 2
	end
	return 1, 1
end

local function widthOf(s: string): number
	local width = 0
	local i = 1
	while i <= #s do
		local size, w = nextCharAt(s, i)
		width += w
		i += size
	end
	return width
end

local function truncate(s: string, maxColumns: number): string
	if widthOf(s) <= maxColumns then
		return s
	end
	local out, column, i = {}, 0, 1
	while i <= #s do
		local size, w = nextCharAt(s, i)
		if column + w > maxColumns - 1 then
			break
		end
		table.insert(out, string.sub(s, i, i + size - 1))
		column += w
		i += size
	end
	return table.concat(out) .. "…"
end

local function fmtElapsed(ms: number): string
	local seconds = math.floor(math.max(0, ms) / 1000)
	if seconds < 90 then
		return tostring(seconds) .. "s"
	end
	local minutes = math.floor(seconds / 60)
	if minutes < 120 then
		return tostring(minutes) .. "m"
	end
	local hours = math.floor(minutes / 60)
	if hours < 48 then
		return string.format("%dh", hours)
	end
	return string.format("%dd", math.floor(hours / 24))
end

local function fmtAgo(ms: number): string
	return fmtElapsed(ms) .. " ago"
end

local function basename(path: string?): string
	if not path or path == "" then
		return ""
	end
	local clean = (string.gsub(path, "/+$", ""))
	return string.match(clean, "([^/]+)$") or clean
end

-------------------------------------------------------------- module state

local hudStats = { working = 0, done = 0, total = 0 }
local mounted = false

---------------------------------------------------------------- gathering

local function gather(cx: any): ({ any }, { [number]: any }, { [number]: any }, number?, number?, { [number]: string }, number?)
	local okAgents, agents = pcall(function()
		return cx.agents:list()
	end)
	if not okAgents or type(agents) ~= "table" then
		agents = {}
	end

	local panes: { [number]: any } = {}
	local okPanes, paneList = pcall(function()
		return cx.session:panes()
	end)
	if okPanes and type(paneList) == "table" then
		for _, pane in paneList do
			panes[pane.pane] = pane
		end
	end
	local tabs: { [number]: any } = {}
	local okTabs, tabList = pcall(function()
		return cx.session:tabs()
	end)
	if okTabs and type(tabList) == "table" then
		for _, tab in tabList do
			tabs[tab.id] = tab
		end
	end
	local focused = cx.session:focused()
	local focusedTab: number? = nil
	if focused then
		local okTab, tab = pcall(function()
			return cx.session:tab_of(focused)
		end)
		if okTab then
			focusedTab = tab
		end
	end
	local sessionNames: { [number]: string } = {}
	local currentSession: number? = nil
	local okSessions, sessionList = pcall(function()
		return cx.sessions:list()
	end)
	if okSessions and type(sessionList) == "table" then
		for _, session in sessionList do
			if type(session) == "table" and type(session.id) == "number" and type(session.name) == "string" then
				sessionNames[session.id] = session.name
				if session.current then
					currentSession = session.id
				end
			end
		end
	end
	return agents, panes, tabs, focused, focusedTab, sessionNames, currentSession
end

local function tickFirstSeen(pane: number): number
	local seen: { [string]: number } = tern.kv.get("agent-hud.first-seen") or {}
	local key = tostring(pane)
	local at = seen[key]
	if not at then
		at = tern.now()
		seen[key] = at
		tern.kv.set("agent-hud.first-seen", seen)
	end
	return at
end

local function pruneFirstSeen(live: { [number]: boolean })
	local seen: { [string]: number } = tern.kv.get("agent-hud.first-seen") or {}
	local changed = false
	for key in seen do
		if not live[tonumber(key) or -1] then
			seen[key] = nil
			changed = true
		end
	end
	if changed then
		tern.kv.set("agent-hud.first-seen", seen)
	end
end

local function finishedRecord(pane: any): { result: string, at: number }?
	if type(pane) ~= "number" then
		return nil
	end
	local records: { [string]: any } = tern.kv.get("agent-hud.finished") or {}
	local record = records[tostring(pane)]
	if type(record) == "table" and type(record.at) == "number" then
		return record
	end
	return nil
end

local function recordFinished(pane: number, result: string)
	local records: { [string]: any } = tern.kv.get("agent-hud.finished") or {}
	records[tostring(pane)] = { result = result, at = tern.now() }
	-- Keep the store bounded; oldest records drop first.
	local entries = {}
	for key, record in records do
		table.insert(entries, { key = key, at = type(record) == "table" and record.at or 0 })
	end
	if #entries > 128 then
		table.sort(entries, function(a, b)
			return a.at < b.at
		end)
		for i = 1, #entries - 128 do
			records[entries[i].key] = nil
		end
	end
	tern.kv.set("agent-hud.finished", records)
end

-------------------------------------------------------------- model building

local SECTIONS: { { key: string, label: string } } = {
	{ key = "working", label = "Working" },
	{ key = "waiting_input", label = "Waiting on you" },
	{ key = "done", label = "Done" },
	{ key = "idle", label = "Idle" },
}

local function agentIcon(agent: any): (string?, string)
	local program = type(agent.program) == "string" and agent.program or ""
	if program == "" then
		local command = type(agent.command) == "string" and agent.command or ""
		local first = string.match(command, "^%S+") or ""
		program = basename(first)
	end
	program = string.lower(program)
	if program == "pi" or program == "omp" or program == "pi-mono" or string.find(program, "omp", 1, true) then
		return "pi-mark", "π"
	elseif string.find(program, "claude", 1, true) then
		return "app-claude", "C"
	elseif string.find(program, "codex", 1, true) then
		return "app-codex", "X"
	elseif string.find(program, "hermes", 1, true) then
		return "app-hermes", "H"
	end
	local firstLetter = string.match(program, "[%w]")
	if not firstLetter then
		return nil, "◆"
	end
	return nil, string.upper(firstLetter)
end

local function secondLine(agent: any, title: string): string
	local stripped = string.match(title, "^[%S]- %- (.+)$")
	if stripped and stripped ~= "" then
		return stripped
	end
	local cwd = type(agent.cwd) == "string" and agent.cwd or ""
	if cwd ~= "" then
		return basename(cwd)
	end
	return sanitize(agent.model or "")
end

local function buildRow(
	agent: any,
	pane: any,
	tabs: { [number]: any },
	focused: number?,
	focusedTab: number?,
	sessionNames: { [number]: string },
	currentSession: number?
): { [string]: any }
	local paneTitle = type(pane) == "table" and type(pane.title) == "string" and pane.title or nil
	local title = sanitize(paneTitle or agent.command or ("agent " .. tostring(agent.pane)))
	local line1 = truncate(title, 36)
	local line2 = truncate(sanitize(secondLine(agent, title)), 44)
	local record = finishedRecord(agent.pane)
	local dot = agent.state
	local elapsed
	if agent.state == "working" or agent.state == "waiting_input" then
		if type(pane) == "table" and type(pane.running) == "table" and type(pane.running.ms) == "number" and pane.running.ms > 0 then
			elapsed = fmtElapsed(pane.running.ms)
		else
			elapsed = fmtElapsed(tern.now() - tickFirstSeen(agent.pane))
		end
	elseif (agent.state == "idle" and record ~= nil) or agent.state == "exited" then
		dot = "done"
		elapsed = if record then fmtAgo(tern.now() - record.at) else ""
	else
		dot = "idle"
		elapsed = fmtElapsed(tern.now() - tickFirstSeen(agent.pane))
	end
	local location = "Elsewhere"
	local tabId = type(pane) == "table" and pane.tab or nil
	if focusedTab and tabId == focusedTab then
		location = "Here"
	elseif type(tabId) == "number" then
		local tab = tabs[tabId]
		location = if tab and type(tab.position) == "number" then "Tab " .. tostring(tab.position) else "Tab"
	end
	local agentSession = type(agent.session) == "number" and agent.session or nil
	if currentSession and agentSession and agentSession ~= currentSession then
		location = location .. " · " .. (sessionNames[agentSession] or "session")
	end
	local iconName, glyph = agentIcon(agent)
	return {
		pane = agent.pane,
		iconName = iconName or "",
		glyph = glyph,
		dot = dot,
		line1 = line1,
		line2 = line2,
		elapsed = elapsed,
		location = location,
		title = if type(agent.cwd) == "string" and agent.cwd ~= "" then agent.cwd else title,
		focused = focused ~= nil and agent.pane == focused,
	}
end

local function buildModel(cx: any): { [string]: any }
	local agents, panes, tabs, focused, focusedTab, sessionNames, currentSession = gather(cx)
	local groups: { [string]: { any } } = {}
	for _, section in SECTIONS do
		groups[section.key] = {}
	end
	for _, agent in agents do
		if type(agent) == "table" then
			local bucket: string? = nil
			if agent.state == "working" or agent.state == "waiting_input" then
				bucket = agent.state
			elseif agent.state == "idle" or agent.state == "exited" then
				local record = finishedRecord(agent.pane)
				if record or agent.state == "exited" then
					bucket = "done"
				else
					bucket = "idle"
				end
			end
			if bucket then
				table.insert(groups[bucket], agent)
			end
		end
	end
	for key, bucket in groups do
		if key == "done" then
			table.sort(bucket, function(a, b)
				local ra, rb = finishedRecord(a.pane), finishedRecord(b.pane)
				return (ra and ra.at or 0) > (rb and rb.at or 0)
			end)
		else
			table.sort(bucket, function(a, b)
				local pa, pb = panes[a.pane], panes[b.pane]
				local ra = if pa and type(pa.running) == "table" and type(pa.running.ms) == "number" then pa.running.ms else -1
				local rb = if pb and type(pb.running) == "table" and type(pb.running.ms) == "number" then pb.running.ms else -1
				return ra > rb
			end)
		end
	end

	local visible = 0
	for _, bucket in groups do
		visible += #bucket
	end
	local working = #groups.working
	local done = #groups.done
	local total = visible

	local livePanes: { [number]: boolean } = {}
	for _, bucket in groups do
		for _, agent in bucket do
			if type(agent.pane) == "number" then
				livePanes[agent.pane] = true
			end
		end
	end
	pcall(pruneFirstSeen, livePanes)

	hudStats.working = working
	hudStats.done = done
	hudStats.total = total

	local sections = tern.json.array({})
	for _, section in SECTIONS do
		local bucket = groups[section.key]
		if #bucket > 0 then
			local rows = tern.json.array({})
			for _, agent in bucket do
				table.insert(rows, buildRow(agent, panes[agent.pane], tabs, focused, focusedTab, sessionNames, currentSession))
			end
			table.insert(sections, {
				key = section.key,
				label = section.label,
				count = #bucket,
				rows = rows,
			})
		end
	end

	local fillWork = if total > 0 then math.clamp(working / total, 0, 1) else 0
	local fillDone = if total > 0 then math.clamp(done / total, 0, 1) else 0

	return {
		working = working,
		done = done,
		total = total,
		fillWork = fillWork,
		fillDone = fillDone,
		sections = sections,
	}
end

------------------------------------------------------------ overlay handling

local function closeLegacyCanvas(cx: any)
	local ok, list = pcall(function()
		return cx.canvas:list()
	end)
	if not ok or type(list) ~= "table" then
		return
	end
	for _, canvas in list do
		if canvas.owner == tern.plugin.id and canvas.about == LEGACY_ABOUT then
			pcall(function()
				cx.layout:close(canvas.pane)
			end)
		end
	end
end

local function closeHud()
	mounted = false
	pcall(tern.ui.unmount, MOUNT_ID)
end

local newAgent: (cx: any) -> ()

local function refreshHud(cx: any)
	local okModel, model = pcall(buildModel, cx)
	if not okModel then
		tern.log.warn("agent-hud: gather failed:", tostring(model))
		return
	end
	if mounted then
		local okUpdate, err = pcall(tern.ui.update, MOUNT_ID, model)
		if not okUpdate then
			mounted = false
			tern.log.warn("agent-hud: update failed:", tostring(err))
		end
	end
end

local function openHud(cx: any)
	closeLegacyCanvas(cx)
	local okModel, model = pcall(buildModel, cx)
	if not okModel then
		cx:toast("error", "Agents 面板未打开", tostring(model))
		return
	end
	local okMount, err = pcall(tern.ui.mount, MOUNT_ID, {
		slot = "overlay.panel",
		model = model,
		event = function(ev: any, eventCx: any)
			if type(ev) ~= "table" then
				return
			end
			if ev.key == "close" then
				closeHud()
			elseif ev.key == "go" then
				local pane = tonumber(ev.value)
				if pane then
					pcall(function()
						eventCx.layout:focus(pane)
					end)
				end
				refreshHud(eventCx)
			elseif ev.key == "new" then
				newAgent(eventCx)
			end
		end,
		closed = function(reason: string, failErr: string?)
			mounted = false
			if reason == "failed" then
				tern.log.warn("agent-hud: overlay failed:", tostring(failErr))
			end
		end,
	})
	if not okMount then
		mounted = false
		cx:toast("error", "Agents 面板未打开", tostring(err))
		return
	end
	mounted = true
end

local function toggleHud(cx: any)
	if mounted then
		closeHud()
		return
	end
	openHud(cx)
end

--------------------------------------------------------------- commands

newAgent = function(cx: any)
	local focused = cx.session:focused()
	local cwd: string? = nil
	if focused then
		local ok, info = pcall(function()
			return cx.session:pane(focused)
		end)
		if ok and type(info) == "table" and type(info.cwd) == "string" and info.cwd ~= "" then
			cwd = info.cwd
		end
	end
	cwd = cwd or tern.getenv("HOME") or "/"
	cx:prompt({ placeholder = "让 agent 做什么…", action = "Start" }):next(function(text, err, currentCx)
		if not currentCx then
			return
		end
		if err or type(text) ~= "string" or sanitize(text) == "" then
			return
		end
		local ok, failure = pcall(function()
			return currentCx.agents:start({ prompt = text, cwd = cwd })
		end)
		if ok then
			currentCx:toast("success", "已启动 agent", cwd)
			refreshHud(currentCx)
		else
			currentCx:toast("error", "启动 agent 失败", tostring(failure))
		end
	end)
end

tern.command({
	id = "toggle",
	title = "Agents 面板",
	icon = "sparkle",
	available = function(_cx)
		return false
	end,
	run = toggleHud,
})

---------------------------------------------------------------- events

tern.on("window_start", function(cx: any)
	closeLegacyCanvas(cx)
end)

tern.on("agent_finished", function(ev: any, cx: any)
	if type(ev) == "table" and type(ev.pane) == "number" and type(ev.result) == "string" then
		pcall(recordFinished, ev.pane, ev.result)
	end
	refreshHud(cx)
	pcall(tern.chrome.refresh)
end)

for _, event in { "agent_state", "pane_created", "pane_closed", "focus" } do
	tern.on(event, function(_ev, cx)
		refreshHud(cx)
		pcall(tern.chrome.refresh)
	end)
end

local function tick(cx: any?)
	if cx then
		refreshHud(cx)
		pcall(tern.chrome.refresh)
	end
	tern.timer(TICK_MS, tick)
end
tern.timer(0, tick)

---------------------------------------------------------------- widget

tern.chrome.widget("agents", {
	name = "Agents 面板",
	description = "运行中的 agent 数量；点击打开或关闭右上角常驻悬浮面板",
	icon = "sparkle",
	styles = { "text" },
	render = function(_pane)
		local working = hudStats.working
		return {
			text = tostring(working) .. " working",
			tone = if working > 0 then "warn" else "muted",
			title = string.format("%d 个 agent 在工作，%d 个已完成 — 点击打开或关闭悬浮面板", working, hudStats.done),
			command = "plugin.agent-hud.toggle",
		}
	end,
})
