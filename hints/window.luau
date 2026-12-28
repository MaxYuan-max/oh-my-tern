--!strict
local Extract: any = require("./extract")

local MOUNT_ID = "hints-modal"
local CELL_WIDTH_FACTOR = 0.60
local CELL_HEIGHT_FACTOR = 1.2692
local DEFAULT_FONT_SIZE = 13
local DEFAULT_PADDING_X = 10
local DEFAULT_PADDING_Y = 10
local STAGE_LEFT_PX = 1
local STAGE_TOP_PX = 40
local FALLBACK_VIEWPORT_W = 1280
local FALLBACK_VIEWPORT_H = 800

local TOAST_TITLES: { [string]: string } = {
	resume = "已复制 Resume 命令",
	link = "已复制链接",
	path = "已复制路径",
}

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

local configDir = string.match(tern.plugin.data, "^(.*)[/\\][^/\\]+[/\\][^/\\]+$")
local daemonSocket = nonemptyEnv("TERN_DAEMON_SOCKET") or nonemptyEnv("TERN_PANE_SOCKET")
if not daemonSocket and configDir then
	daemonSocket = configDir .. "/daemon.sock"
end

local modalOpen = false
local openRevision = 0
local sourcePane: number? = nil
local currentItems: { { value: string, kind: string, line: number } } = {}

local function readSetting(cx: any, key: string): any
	local ok, val = pcall(function()
		return cx.settings:get(key)
	end)
	return if ok then val else nil
end

local function applyAdjust(basePx: number, raw: any): number
	if type(raw) == "number" then
		return math.max(basePx * 0.5, math.min(basePx * 3.0, basePx + raw))
	end
	if type(raw) ~= "string" or raw == "" then
		return basePx
	end
	local pct = string.match(raw, "^%s*([+-]?%d+%.?%d*)%%%s*$")
	if pct then
		local n = tonumber(pct)
		if n then
			return math.max(basePx * 0.5, math.min(basePx * 3.0, basePx * (1.0 + n / 100.0)))
		end
	end
	local px = tonumber(raw)
	if px then
		return math.max(basePx * 0.5, math.min(basePx * 3.0, basePx + px))
	end
	return basePx
end

local function leafRectInTree(node: any, targetPane: number, x0: number, y0: number, w: number, h: number): (number?, number?, number?, number?)
	if type(node) ~= "table" then
		return nil, nil, nil, nil
	end
	if node.pane ~= nil then
		if node.pane == targetPane then
			return x0, y0, w, h
		end
		return nil, nil, nil, nil
	end
	local r = if type(node.ratio) == "number" and node.ratio > 0 and node.ratio < 1 then node.ratio else 0.5
	if node.split == "right" then
		local w1 = w * r
		local ax, ay, aw, ah = leafRectInTree(node[1], targetPane, x0, y0, w1, h)
		if ax then
			return ax, ay, aw, ah
		end
		return leafRectInTree(node[2], targetPane, x0 + w1, y0, w - w1, h)
	elseif node.split == "down" then
		local h1 = h * r
		local ax, ay, aw, ah = leafRectInTree(node[1], targetPane, x0, y0, w, h1)
		if ax then
			return ax, ay, aw, ah
		end
		return leafRectInTree(node[2], targetPane, x0, y0 + h1, w, h - h1)
	end
	return nil, nil, nil, nil
end

local function fallbackGeometry(cx: any, pane: number): any
	local fontSize = readSetting(cx, "font_size")
	local size = if type(fontSize) == "number" and fontSize > 0 then fontSize else DEFAULT_FONT_SIZE
	local padX = readSetting(cx, "padding_x")
	local padY = readSetting(cx, "padding_y")
	local px = if type(padX) == "number" and padX >= 0 then padX else DEFAULT_PADDING_X
	local py = if type(padY) == "number" and padY >= 0 then padY else DEFAULT_PADDING_Y
	local cellW = applyAdjust(size * CELL_WIDTH_FACTOR, readSetting(cx, "adjust_cell_width"))
	local cellH = applyAdjust(size * CELL_HEIGHT_FACTOR, readSetting(cx, "adjust_cell_height"))

	local stageW = FALLBACK_VIEWPORT_W - STAGE_LEFT_PX * 2
	local stageH = FALLBACK_VIEWPORT_H - STAGE_TOP_PX - 1
	local bx, by, bw, bh = STAGE_LEFT_PX, STAGE_TOP_PX, stageW, stageH

	local tab = cx.session:tab_of(pane)
	local layout = if tab then cx.session:layout(tab) else nil
	if layout and not layout.zoomed and layout.root then
		local lx, ly, lw, lh = leafRectInTree(layout.root, pane, STAGE_LEFT_PX, STAGE_TOP_PX, stageW, stageH)
		if lx and ly and lw and lh then
			bx, by, bw, bh = lx, ly, lw, lh
		end
	end

	local gridX = bx + px
	local gridY = by + py
	local usableW = math.max(cellW, bw - px * 2)
	local usableH = math.max(cellH, bh - py * 2)
	local cols = math.max(1, math.floor(usableW / cellW))
	local rows = math.max(1, math.floor(usableH / cellH))
	return {
		x = gridX,
		y = gridY,
		w = usableW,
		h = usableH,
		cols = cols,
		rows = rows,
		cellW = cellW,
		cellH = cellH,
		estimated = true,
	}
end

local function findFocusedPaneCells(rawJson: string): (number?, number?)
	local focusedId = string.match(rawJson, '"focused"%s*:%s*{[^{}]*"id"%s*:%s*(%d+)')
	if not focusedId then
		return nil, nil
	end
	local panesBody = string.match(rawJson, '"panes"%s*:%s*%[([^%]]*)%]')
	if not panesBody then
		return nil, nil
	end
	for entry in string.gmatch(panesBody, "{[^}]*}") do
		local id = string.match(entry, '"id"%s*:%s*(%d+)')
		if id == focusedId then
			local cols = tonumber(string.match(entry, '"cols"%s*:%s*(%d+)'))
			local rows = tonumber(string.match(entry, '"rows"%s*:%s*(%d+)'))
			if cols and cols > 0 and rows and rows > 0 then
				return cols, rows
			end
		end
	end
	return nil, nil
end

local function parseLiveGeometry(cx: any, dumpStdout: string, stateStdout: string): (any?, boolean)
	local okDump, dump = pcall(tern.json.decode, dumpStdout)
	if not okDump or type(dump) ~= "table" or dump.ok ~= true or type(dump.elements) ~= "table" then
		return nil, false
	end

	local gridRect: any = nil
	local pbarsRect: any = nil
	local dockRects: { { number } } = {}
	local cursorRect: any = nil
	local scrolledBack = false

	for _, el in dump.elements do
		if type(el) == "table" and type(el.path) == "string" then
			local path = el.path
			local rect = el.rect
			local hasRect = type(rect) == "table"
				and type(rect[1]) == "number" and type(rect[2]) == "number"
				and type(rect[3]) == "number" and type(rect[4]) == "number"
			if string.find(path, "tv-back", 1, true) then
				if el.visible == true then
					scrolledBack = true
				end
			elseif string.find(path, "tv-grid", 1, true) and not string.find(path, "tv-grid>", 1, true) then
				if el.visible == true and hasRect and rect[3] > 0 and rect[4] > 0 then
					gridRect = rect
				end
			elseif string.find(path, "tv-pbars", 1, true) then
				if el.visible == true and hasRect and rect[4] > 0 then
					pbarsRect = rect
				end
			elseif string.find(path, "tv-dock", 1, true) then
				if hasRect and rect[3] > 0 then
					table.insert(dockRects, rect)
				end
			elseif string.find(path, "tv-cursor", 1, true) then
				if el.visible == true and hasRect and rect[4] > 0 then
					cursorRect = rect
				end
			end
		end
	end

	if scrolledBack then
		return nil, true
	end
	if not gridRect then
		return nil, false
	end

	local dockRect: any = nil
	for _, r in dockRects do
		if math.abs(r[1] - gridRect[1]) < 2 and r[2] >= gridRect[2] and r[2] <= gridRect[2] + gridRect[4] + 2 then
			dockRect = r
			break
		end
	end

	local cols, rows = findFocusedPaneCells(stateStdout)
	if not cols or not rows then
		local okState, state = pcall(tern.json.decode, stateStdout)
		if okState and type(state) == "table" and type(state.focused) == "table" and type(state.panes) == "table" then
			local fid = state.focused.id
			for _, p in state.panes do
				if type(p) == "table" and p.id == fid and type(p.cols) == "number" and type(p.rows) == "number" then
					cols, rows = p.cols, p.rows
					break
				end
			end
		end
	end
	if not cols or not rows or cols <= 0 or rows <= 0 then
		return nil, false
	end

	local padX = readSetting(cx, "padding_x")
	local padY = readSetting(cx, "padding_y")
	local px = if type(padX) == "number" and padX >= 0 then padX else DEFAULT_PADDING_X
	local py = if type(padY) == "number" and padY >= 0 then padY else DEFAULT_PADDING_Y

	local cellH = if pbarsRect then pbarsRect[4] / rows
		elseif cursorRect then cursorRect[4]
		else math.max(8, (gridRect[4] - py) / rows)
	local usableW = if dockRect then dockRect[3] else math.max(16, gridRect[3] - px)
	local cellW = usableW / cols

	return {
		x = gridRect[1],
		y = gridRect[2],
		w = usableW,
		h = rows * cellH,
		cols = cols,
		rows = rows,
		cellW = cellW,
		cellH = cellH,
		estimated = false,
	}, false
end

local function readPaneScreen(cx: any, pane: number): ({ string }, boolean)
	local lines: { string } = {}
	local isPlainTerminal = false
	local opts = { as = "table", lines = 200, max_chars = 64000, scrollback = false }
	local ok, read = pcall(function()
		return cx.session:read(pane, opts)
	end)
	if ok and type(read) == "table" then
		local kind = read.kind
		if (kind == "terminal" or kind == "agent") and not read.surface and (read.more or 0) == 0 then
			isPlainTerminal = true
		end
		if type(read.lines) == "table" then
			for _, line in read.lines do
				if type(line) == "string" then
					table.insert(lines, line)
				end
			end
		end
		if type(read.text) == "string" and read.text ~= "" then
			for line in string.gmatch(read.text .. "\n", "([^\r\n]*)\r?\n") do
				table.insert(lines, line)
			end
		end
		if type(read.path) == "string" and read.path ~= "" then
			table.insert(lines, read.path)
		end
		if type(read.url) == "string" and read.url ~= "" then
			table.insert(lines, read.url)
		end
	end
	if #lines == 0 or (ok and type(read) == "table" and read.surface) then
		isPlainTerminal = false
		local okText, text = pcall(function()
			return cx.session:read(pane, { as = "text", lines = 200, max_chars = 64000, scrollback = false })
		end)
		if okText and type(text) == "string" and text ~= "" then
			for line in string.gmatch(text .. "\n", "([^\r\n]*)\r?\n") do
				table.insert(lines, line)
			end
		end
	end
	return lines, isPlainTerminal
end

local function closeModal()
	modalOpen = false
	sourcePane = nil
	currentItems = {}
	pcall(tern.ui.unmount, MOUNT_ID)
end

local function resolveTargetPane(cx: any, preferred: number?): number?
	if preferred then
		local ok, info = pcall(function()
			return cx.session:pane(preferred)
		end)
		if ok and info then
			return preferred
		end
	end
	return cx.session:focused()
end

local function executeAction(cx: any, action: string, idx: number)
	local item = currentItems[idx]
	local preferred = sourcePane
	closeModal()
	if not item then
		return
	end
	if action == "copy" then
		cx:copy(item.value)
		cx:toast("success", TOAST_TITLES[item.kind] or "已复制", item.value)
		return
	end
	if action == "paste" then
		local target = resolveTargetPane(cx, preferred)
		if not target then
			cx:toast("error", "写入失败", "未找到目标终端窗格")
			return
		end
		local ok, err = pcall(function()
			cx:run(target, item.value)
		end)
		if ok then
			cx:toast("info", "已写入终端", item.value)
		else
			cx:toast("error", "写入终端失败", tostring(err))
		end
		return
	end
	if action == "open" then
		if item.kind == "resume" then
			local target = resolveTargetPane(cx, preferred)
			if not target then
				cx:toast("error", "执行失败", "未找到目标终端窗格")
				return
			end
			local ok, err = pcall(function()
				cx:run(target, item.value .. "\r")
			end)
			if ok then
				cx:toast("success", "已执行 Resume 命令", item.value)
			else
				cx:toast("error", "执行 Resume 命令失败", tostring(err))
			end
			return
		end
		local ok, err = pcall(function()
			cx:open(item.value)
		end)
		if not ok then
			cx:toast("error", "打开失败", tostring(err))
		end
	end
end

local function mountPicker(cx: any, pane: number, lines: { string }, mode: string, geom: any?)
	local cols = if geom and type(geom.cols) == "number" then geom.cols else nil
	local matches = if geom then Extract.from_screen(lines, cols) else Extract.from_lines(lines)
	if #matches == 0 then
		cx:toast("info", "未找到可提取内容", "当前屏幕没有匹配的路径、链接或 Resume 命令")
		return
	end

	local labels = Extract.assign_labels(#matches)
	local items = tern.json.array({})
	local counts = { all = #matches, resume = 0, link = 0, path = 0 }
	currentItems = {}

	local visibleOnScreen = 0
	for i, m in matches do
		counts[m.kind] = (counts[m.kind] or 0) + 1
		currentItems[i] = { value = m.value, kind = m.kind, line = m.line }

		local onScreen = false
		local x: number? = nil
		local y: number? = nil
		local w: number? = nil
		local h: number? = nil
		local segs = tern.json.array({})
		if geom and type(m.row) == "number" and type(m.col) == "number"
			and m.row >= 0 and m.row < geom.rows then
			onScreen = true
			visibleOnScreen += 1
			x = geom.x + m.col * geom.cellW
			y = geom.y + m.row * geom.cellH
			h = geom.cellH

			local remaining = math.max(1, m.len or 1)
			local segRow = m.row
			local segCol = m.col
			while remaining > 0 and segRow < geom.rows do
				local avail = math.max(1, geom.cols - segCol)
				local take = math.min(remaining, avail)
				local sx = geom.x + segCol * geom.cellW
				local sy = geom.y + segRow * geom.cellH
				local sw = take * geom.cellW
				if w == nil then
					w = sw
				end
				table.insert(segs, { x = sx, y = sy, w = sw, h = geom.cellH })
				remaining -= take
				segRow += 1
				segCol = 0
			end
		end

		table.insert(items, {
			index = i,
			label = labels[i],
			value = m.value,
			kind = m.kind,
			line = m.line,
			onScreen = onScreen,
			x = x,
			y = y,
			w = w,
			h = h,
			segs = segs,
		})
	end

	local effectiveMode = if mode == "overlay" and geom and visibleOnScreen > 0 then "overlay" else "list"
	sourcePane = pane

	local okMount, err = pcall(tern.ui.mount, MOUNT_ID, {
		slot = "overlay.modal",
		model = {
			mode = effectiveMode,
			hasOverlay = (geom ~= nil and visibleOnScreen > 0),
			geom = geom,
			items = items,
			counts = counts,
		},
		event = function(ev: any, eventCx: any)
			if type(ev) ~= "table" then
				return
			end
			if ev.key == "close" then
				closeModal()
				return
			end
			if ev.key == "act" and type(ev.value) == "string" then
				local action, idxStr = string.match(ev.value, "^([a-z]+):(%d+)$")
				local idx = tonumber(idxStr)
				if action and idx then
					executeAction(eventCx, action, idx)
				end
			end
		end,
		closed = function(reason: string, failErr: string?)
			modalOpen = false
			sourcePane = nil
			currentItems = {}
			if reason == "failed" then
				tern.log.warn("hints: overlay failed:", tostring(failErr))
			end
		end,
	})
	if not okMount then
		modalOpen = false
		sourcePane = nil
		currentItems = {}
		cx:toast("error", "屏幕提取面板未打开", tostring(err))
		return
	end
	modalOpen = true
end

local function pickHints(cx: any)
	if modalOpen then
		closeModal()
		return
	end
	local pane = cx.session:focused()
	if not pane then
		cx:toast("info", "屏幕提取", "当前没有聚焦的 pane")
		return
	end

	local lines, isPlainTerminal = readPaneScreen(cx, pane)
	if #lines == 0 then
		cx:toast("info", "未找到可提取内容", "当前屏幕没有匹配的路径、链接或 Resume 命令")
		return
	end

	if not isPlainTerminal then
		mountPicker(cx, pane, lines, "list", nil)
		return
	end

	-- Query exact rendered terminal grid geometry from the live window when daemon.sock is available.
	if daemonSocket and tern.fs.exists(daemonSocket) then
		openRevision += 1
		local rev = openRevision
		local env = { TERN_PANE_SOCKET = daemonSocket, TERN_WINDOW_KEY = cx:window_key() }
		local dumpOut: string? = nil
		local stateOut: string? = nil
		local pending = 2

		local function finish(currentCx: any)
			if not currentCx or rev ~= openRevision or modalOpen then
				return
			end
			local liveGeom, scrolledBack = parseLiveGeometry(currentCx, dumpOut or "", stateOut or "")
			if scrolledBack then
				mountPicker(currentCx, pane, lines, "list", nil)
			elseif liveGeom then
				mountPicker(currentCx, pane, lines, "overlay", liveGeom)
			else
				mountPicker(currentCx, pane, lines, "overlay", fallbackGeometry(currentCx, pane))
			end
		end

		local okDump = pcall(function()
			tern.process.run({
				executable, "ctl", "dump",
				".tn-pane.on:not(.off) .tv-grid, .tn-pane.on:not(.off) .tv-pbars, .tn-pane.on:not(.off) .tv-dock, .tn-pane.on:not(.off) .tv-cursor, .tn-pane.on:not(.off) .tv-back",
			}, { env = env, timeout_ms = 600 }, function(res, currentCx)
				dumpOut = if res and res.status == 0 then res.stdout else ""
				pending -= 1
				if pending == 0 then
					finish(currentCx)
				end
			end)
		end)
		local okState = pcall(function()
			tern.process.run({ executable, "ctl", "state" }, { env = env, timeout_ms = 600 }, function(res, currentCx)
				stateOut = if res and res.status == 0 then res.stdout else ""
				pending -= 1
				if pending == 0 then
					finish(currentCx)
				end
			end)
		end)
		if okDump and okState then
			return
		end
	end

	mountPicker(cx, pane, lines, "overlay", fallbackGeometry(cx, pane))
end

tern.on("focus", function()
	openRevision += 1
end)

tern.command({
	id = "pick",
	title = "提取屏幕内容（路径／链接／Resume）",
	icon = "search",
	run = pickHints,
})

tern.bind("ctrl+shift+h", "plugin.hints.pick")

tern.carly.export("extract", {
	sig = "extract() -> {HintItem}",
	doc = "提取当前聚焦 pane 中的路径、链接和 pi/claude/codex 恢复命令（从下往上按最近出现排序）。",
}, function(cx)
	local pane = cx.session:focused()
	if not pane then
		return {}
	end
	local lines = readPaneScreen(cx, pane)
	return Extract.from_lines(lines)
end)
