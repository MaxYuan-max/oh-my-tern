--!strict
-- Ctrl+Shift+Enter: split the focused pane using real terminal cols/rows and
-- split-tree chain awareness, equalizing when adding to a same-axis stack.
-- Native split commands preserve Tern's host, cwd and new-block preferences.
local Decide: any = require("./decide")

local EQUALIZE_TIMEOUT_MS = 2000
local DEFAULT_FILE_TREE_WIDTH = 260
local CHROME_HEIGHT_PX = 50
local CHROME_WIDTH_PX = 6

local function nonemptyEnv(name: string): string?
	local value = tern.getenv(name)
	return if value and value ~= "" then value else nil
end

local executable = nonemptyEnv("TERN_EXE") or "tern"
if executable == "tern" and tern.runtime.os == "macos" then
	local installed = "/Applications/Tern.app/Contents/MacOS/tern"
	if tern.fs.exists(installed) then
		executable = installed
	end
end

-- Window plugins run locally even when their focused pane is on a remote host.
-- Route the CLI through that local daemon and this window's key, not the pane's host.
local configDir = string.match(tern.plugin.data, "^(.*)[/\\][^/\\]+[/\\][^/\\]+$")
local daemonSocket = nonemptyEnv("TERN_DAEMON_SOCKET") or nonemptyEnv("TERN_PANE_SOCKET")
if not daemonSocket and configDir then
	daemonSocket = configDir .. "/daemon.sock"
end

-- Track which tab each tiled pane belongs to (excluding floating/parked panes)
-- so pane_closed knows the tab to rebalance even if focus fires before pane_closed.
local tiledPaneTab: { [number]: number } = {}

local function syncTiledPanes(cx: any, replace: boolean?)
	local ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok or type(panes) ~= "table" then
		return
	end
	if replace then
		tiledPaneTab = {}
	end
	for _, p in panes do
		if type(p) == "table" and type(p.pane) == "number" then
			if type(p.tab) == "number" and not p.floating and not p.parked then
				tiledPaneTab[p.pane] = p.tab
			else
				tiledPaneTab[p.pane] = nil
			end
		end
	end
end

-- Seed on hot reload too (window_start only runs once per window).
pcall(function()
	tern.timer(0, function(cx: any)
		if cx then
			syncTiledPanes(cx, true)
		end
	end)
end)

tern.on("window_start", function(cx: any)
	syncTiledPanes(cx, true)
end)

-- An intervening focus change cancels the asynchronous state read, even if
-- focus returns to the original pane before it completes.
local focusRevision = 0
tern.on("focus", function(_ev: any, cx: any)
	focusRevision += 1
	syncTiledPanes(cx)
end)

tern.on("tab_created", function(_ev: any, cx: any)
	syncTiledPanes(cx)
end)

tern.on("float_moved", function(_ev: any, cx: any)
	syncTiledPanes(cx)
end)

tern.on("session_ended", function(_ev: any, cx: any)
	syncTiledPanes(cx, true)
end)

type PendingEqualize = {
	tab: number,
	timer: any?,
}

local pendingEqualize: PendingEqualize? = nil

local function clearPendingEqualize()
	local current = pendingEqualize
	pendingEqualize = nil
	if current and current.timer then
		pcall(function()
			current.timer:cancel()
		end)
	end
end

local function scheduleEqualize(tab: number)
	clearPendingEqualize()
	local entry: PendingEqualize = { tab = tab, timer = nil }
	pendingEqualize = entry
	local ok, handle = pcall(function()
		return tern.timer(EQUALIZE_TIMEOUT_MS, function()
			if pendingEqualize == entry then
				pendingEqualize = nil
			end
		end)
	end)
	if ok then
		entry.timer = handle
	end
end

tern.on("pane_created", function(ev: any, cx: any)
	syncTiledPanes(cx)
	local pending = pendingEqualize
	if not pending then
		return
	end
	local tab = cx.session:tab_of(ev.pane)
	if tab == pending.tab then
		clearPendingEqualize()
		pcall(function()
			cx.layout:even(tab)
		end)
	end
end)

tern.on("pane_closed", function(ev: any, cx: any)
	local tab = tiledPaneTab[ev.pane]
	tiledPaneTab[ev.pane] = nil
	if tab ~= nil then
		local layout = cx.session:layout(tab)
		if layout and layout.root and Decide.count_leaves(layout.root) >= 2 then
			pcall(function()
				cx.layout:even(tab)
			end)
		end
	end
	syncTiledPanes(cx)
end)

tern.on("tab_closed", function(ev: any)
	if pendingEqualize and ev.tab == pendingEqualize.tab then
		clearPendingEqualize()
	end
	for pane, tab in tiledPaneTab do
		if tab == ev.tab then
			tiledPaneTab[pane] = nil
		end
	end
end)

local function readSetting(cx: any, key: string): any
	local ok, val = pcall(function()
		return cx.settings:get(key)
	end)
	return if ok then val else nil
end

local MAX_SAFE_INT = 9007199254740992

local function resolveMetrics(cx: any, rawJson: string, state: any, layout: any, focused: number): any?
	local tree = if layout and layout.root then Decide.inspect_tree(layout.root, focused) else nil
	local zoomed = layout ~= nil and layout.zoomed == true

	-- Match focused pane ID as raw decimal text first so remote u64 IDs above 2^53 never collide.
	local rawCols, rawRows = Decide.find_focused_pane_cells(rawJson)
	if rawCols and rawRows then
		return {
			cols = rawCols,
			rows = rawRows,
			tree = tree,
			zoomed = zoomed,
		}
	end

	local stateFocusedId = if type(state.focused) == "table" then state.focused.id else nil
	if type(stateFocusedId) == "number" and stateFocusedId < MAX_SAFE_INT and type(state.panes) == "table" then
		for _, p in state.panes do
			if type(p) == "table" and p.id == stateFocusedId
				and type(p.cols) == "number" and p.cols > 0
				and type(p.rows) == "number" and p.rows > 0 then
				return {
					cols = p.cols,
					rows = p.rows,
					tree = tree,
					zoomed = zoomed,
				}
			end
		end
	end

	-- Non-terminal block (browser/file/git/canvas/etc.): estimate cells from viewport & tree shares.
	local viewport = state.viewport
	if type(viewport) ~= "table"
		or type(viewport[1]) ~= "number" or type(viewport[2]) ~= "number"
		or viewport[1] <= 0 or viewport[2] <= 0 then
		return nil
	end

	local tabW = viewport[1] - CHROME_WIDTH_PX
	if type(state.files) == "table" and state.files.shown == true then
		local sidebarW = readSetting(cx, "file_tree.width")
		if type(sidebarW) ~= "number" or sidebarW <= 0 then
			sidebarW = DEFAULT_FILE_TREE_WIDTH
		end
		tabW = math.max(100, tabW - sidebarW)
	end
	local tabH = math.max(100, viewport[2] - CHROME_HEIGHT_PX)

	local fontSize = if type(state.font) == "number" and state.font > 0
		then state.font
		else readSetting(cx, "font_size")
	local fullCols, fullRows = Decide.estimate_cells(
		tabW,
		tabH,
		fontSize,
		readSetting(cx, "adjust_cell_width"),
		readSetting(cx, "adjust_cell_height"),
		readSetting(cx, "padding_x"),
		readSetting(cx, "padding_y")
	)
	return {
		cols = fullCols,
		rows = fullRows,
		tree = tree,
		zoomed = true,
	}
end

local function smartSplit(cx: any)
	if not cx.session:focused() then
		cx:toast("info", "没有可分屏的窗格")
		return
	end
	if not daemonSocket then
		cx:toast("error", "智能分屏失败", "无法定位 Tern daemon")
		return
	end

	local revision = focusRevision
	local ok, failure = pcall(function()
		tern.process.run({ executable, "ctl", "state" }, {
			env = { TERN_PANE_SOCKET = daemonSocket, TERN_WINDOW_KEY = cx:window_key() },
			timeout_ms = 2000,
		}, function(result, currentCx)
			if not currentCx or revision ~= focusRevision then
				return
			end
			if result.status ~= 0 then
				currentCx:toast("error", "智能分屏失败", result.stderr)
				return
			end

			local decoded, state = pcall(tern.json.decode, result.stdout)
			if not decoded or type(state) ~= "table" or state.ok ~= true then
				currentCx:toast("error", "无法读取当前窗格尺寸")
				return
			end

			local focused = currentCx.session:focused()
			if not focused then
				return
			end
			local tab = currentCx.session:tab_of(focused)
			local layout = if tab then currentCx.session:layout(tab) else nil
			local metrics = resolveMetrics(currentCx, result.stdout, state, layout, focused)
			if not metrics then
				currentCx:toast("error", "无法读取当前窗格尺寸")
				return
			end

			local decision = Decide.choose(metrics)
			local shouldEqualize = decision.equalize and tab ~= nil
			local beforeLeaves = if shouldEqualize and layout and layout.root
				then Decide.count_leaves(layout.root)
				else 0

			if shouldEqualize and tab then
				scheduleEqualize(tab)
			end
			currentCx:command(decision.command)

			if shouldEqualize and tab then
				local afterLayout = currentCx.session:layout(tab)
				if afterLayout and Decide.count_leaves(afterLayout.root) > beforeLeaves then
					clearPendingEqualize()
					pcall(function()
						currentCx.layout:even(tab)
					end)
				end
			end
		end)
	end)
	if not ok then
		cx:toast("error", "智能分屏失败", tostring(failure))
	end
end

tern.command({
	id = "split",
	title = "智能分屏",
	available = function(cx)
		return cx.session:focused() ~= nil
	end,
	run = smartSplit,
})

tern.bind("ctrl+shift+enter", "plugin.smart-split.split")
