--!strict
-- Ctrl+Shift+Enter: split the focused pane using real terminal cols/rows and
-- split-tree chain awareness. Pane balancing is delegated to Tern's native
-- `balance_splits` setting (0.9.57+).
-- Native split commands preserve Tern's host, cwd and new-block preferences.
local Decide: any = require("./decide")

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

-- An intervening focus change cancels the asynchronous state read, even if
-- focus returns to the original pane before it completes.
local focusRevision = 0
tern.on("focus", function()
	focusRevision += 1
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
			currentCx:command(decision.command)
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
