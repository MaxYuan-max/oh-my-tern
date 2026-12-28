--!strict
-- Dual-mode UI bundle for hints mounted into `overlay.modal`:
--   1. `overlay` (A1): Kitty-style in-place screen badges painted on a full-viewport canvas
--      with zero-modifier single-key jump (`a-z`), Shift+key open/run, Space action cycling,
--      and `/` to jump seamlessly into list/search mode.
--   2. `list` (B): Home-row single-key + searchable modal card (also used as automatic fallback
--      for TSP surfaces, scrolled-back panes, and non-terminal blocks).

type HintSeg = {
	x: number,
	y: number,
	w: number,
	h: number,
}

type HintItem = {
	index: number,
	label: string,
	value: string,
	kind: string,
	line: number,
	onScreen: boolean,
	x: number?,
	y: number?,
	w: number?,
	h: number?,
	segs: { HintSeg },
}

local TABS: { { id: string, label: string } } = {
	{ id = "all", label = "全部" },
	{ id = "resume", label = "Resume" },
	{ id = "link", label = "链接" },
	{ id = "path", label = "路径" },
}

local ACTIONS: { { id: string, label: string, icon: string } } = {
	{ id = "copy", label = "复制", icon = "copy" },
	{ id = "paste", label = "写入终端", icon = "corner-down-right" },
	{ id = "open", label = "打开 / 执行", icon = "open" },
}

local KIND_META: { [string]: { badge: string, icon: string, openIcon: string, openTitle: string, wash: string, washHot: string, line: string } } = {
	resume = {
		badge = "RESUME",
		icon = "terminal",
		openIcon = "play",
		openTitle = "在终端执行 (⌘↵)",
		wash = "#f9731626",
		washHot = "#f9731648",
		line = "#f97316",
	},
	link = {
		badge = "LINK",
		icon = "link",
		openIcon = "open",
		openTitle = "打开链接 (⌘↵)",
		wash = "#38bdf826",
		washHot = "#38bdf848",
		line = "#38bdf8",
	},
	path = {
		badge = "PATH",
		icon = "file",
		openIcon = "open",
		openTitle = "打开文件 (⌘↵)",
		wash = "#22c55e24",
		washHot = "#22c55e46",
		line = "#22c55e",
	},
}

local LETTERS = "abcdefghijklmnopqrstuvwxyz"

local allItems: { HintItem } = {}
local filtered: { HintItem } = {}
local counts: { [string]: number } = { all = 0, resume = 0, link = 0, path = 0 }
local paneBounds: { x: number, y: number, w: number, h: number }? = nil
local mode: string = "overlay"
local hasOverlay = false
local activeAction: string = "copy"
local typedPrefix: string = ""
local hoveredIndex: number? = nil
local activeTab = "all"
local query = ""
local selectedPos = 1
local renderedCount = 0
local hasEmpty = false

local function matchesQuery(value: string, q: string): boolean
	if q == "" then
		return true
	end
	local lower = string.lower(value)
	for token in string.gmatch(string.lower(q), "%S+") do
		if not string.find(lower, token, 1, true) then
			return false
		end
	end
	return true
end

local function recomputeFiltered()
	filtered = {}
	for _, item in allItems do
		if (activeTab == "all" or item.kind == activeTab) and matchesQuery(item.value, query) then
			table.insert(filtered, item)
		end
	end
	if #filtered == 0 then
		selectedPos = 0
	elseif selectedPos < 1 then
		selectedPos = 1
	elseif selectedPos > #filtered then
		selectedPos = #filtered
	end
end

local function triggerItem(ui: PaneUI, action: string, item: HintItem?)
	if not item then
		return
	end
	ui.send("act", "click", action .. ":" .. tostring(item.index))
end

local function triggerPos(ui: PaneUI, action: string, pos: number)
	triggerItem(ui, action, filtered[pos])
end

---------------------------------------------------------- HUD & Canvas (A1)

local function updateHudBar(ui: PaneUI)
	for _, act in ACTIONS do
		local cls = if act.id == activeAction then "hints-mode-btn is-active" else "hints-mode-btn"
		ui.classes("hud:act:" .. act.id, cls)
	end

	local preview = ""
	if typedPrefix ~= "" then
		preview = "前缀: " .. string.upper(typedPrefix) .. "_"
	elseif hoveredIndex then
		for _, item in allItems do
			if item.index == hoveredIndex then
				preview = "[" .. item.label .. "] " .. item.value
				break
			end
		end
	else
		preview = string.format("屏幕 %d 项", #allItems)
	end
	ui.text("hud:status", preview)
end

local function renderCanvas(ui: PaneUI)
	local draw: { { any } } = {}
	local occupied: { { x1: number, y1: number, x2: number, y2: number } } = {}
	local matchBoxes: { { id: number, x1: number, y1: number, x2: number, y2: number } } = {}

	local function overlapsAny(boxes: { any }, x1: number, y1: number, x2: number, y2: number, skipId: number?): boolean
		for _, b in boxes do
			if (skipId == nil or b.id ~= skipId) and x1 < b.x2 and x2 > b.x1 and y1 < b.y2 and y2 > b.y1 then
				return true
			end
		end
		return false
	end

	local paneLeft = if paneBounds then math.max(2, paneBounds.x - 4) else 2
	local paneTop = if paneBounds then math.max(2, paneBounds.y - 2) else 2
	local paneRight = if paneBounds then paneBounds.x + paneBounds.w + 4 else 100000

	for _, item in allItems do
		if item.onScreen and item.x and item.y and item.w and item.h then
			local segs = if #item.segs > 0 then item.segs else { { x = item.x, y = item.y, w = math.max(item.w, 12), h = item.h } }
			for _, seg in segs do
				table.insert(matchBoxes, {
					id = item.index,
					x1 = seg.x,
					y1 = seg.y + 1,
					x2 = seg.x + math.max(seg.w, 12),
					y2 = seg.y + seg.h - 1,
				})
			end
		end
	end

	-- Draw highlights/underlines first, then badges on top so badges are never obscured.
	local badges: { { any } } = {}
	for _, item in allItems do
		if item.onScreen and item.x and item.y and item.w and item.h then
			local label = item.label
			local prefixOk = typedPrefix == "" or string.sub(label, 1, #typedPrefix) == typedPrefix
			local isHover = hoveredIndex == item.index
			local meta = KIND_META[item.kind] or KIND_META.path
			local hitId = tostring(item.index)

			local x = item.x
			local y = item.y
			local w = math.max(item.w, 24)
			local h = item.h
			local segs = if #item.segs > 0 then item.segs else { { x = x, y = y, w = w, h = h } }

			if prefixOk then
				-- Match highlight wash + crisp colored bottom underline across every wrapped segment.
				for _, seg in segs do
					local sw = math.max(seg.w, 12)
					table.insert(draw, {
						"rect", seg.x - 1, seg.y, sw + 2, seg.h,
						fill = if isHover then meta.washHot else meta.wash,
						stroke = if isHover then meta.line else nil,
						width = if isHover then 1.5 else 0,
						radius = 3,
						hit = hitId,
					})
					table.insert(draw, {
						"rect", seg.x, seg.y + seg.h - 2, sw, 2,
						fill = meta.line,
						radius = 1,
						hit = hitId,
					})
				end

				-- Place the keycap badge OUTSIDE the matched text (left -> right -> above) so it never hides characters.
				local fontSize = math.max(10.5, math.min(14.5, math.floor(h * 0.62)))
				local badgeH = math.max(14, math.floor(h * 0.78))
				local badgeW = math.max(15, math.floor(#label * (fontSize * 0.62) + 8))
				local lastSeg = segs[#segs]

				local candidates = {
					-- 1. Left of match start (keeps matched text 100% uncovered)
					{ bx = x - badgeW - 3, by = y + (h - badgeH) * 0.5, checkText = true },
					-- 2. Right of match end (when match starts at column 0)
					{ bx = lastSeg.x + math.max(lastSeg.w, 12) + 3, by = lastSeg.y + (lastSeg.h - badgeH) * 0.5, checkText = true },
					-- 3. Floating cleanly just above the start of the match
					{ bx = math.max(paneLeft, x - 1), by = y - badgeH - 1, checkText = true },
					-- 4. Left of match allowing slight overlap with prompt/gutter text if tight
					{ bx = x - badgeW - 2, by = y + (h - badgeH) * 0.5, checkText = false },
				}

				local badgeX: number? = nil
				local badgeY: number? = nil
				for _, c in candidates do
					local inBounds = c.bx >= paneLeft and (c.bx + badgeW) <= paneRight and c.by >= paneTop
					if inBounds
						and not overlapsAny(occupied, c.bx, c.by + 1, c.bx + badgeW, c.by + badgeH - 1, nil)
						and (not c.checkText or not overlapsAny(matchBoxes, c.bx, c.by + 1, c.bx + badgeW, c.by + badgeH - 1, nil))
					then
						badgeX = c.bx
						badgeY = c.by
						break
					end
				end
				if not badgeX or not badgeY then
					badgeX = math.max(2, x - 1)
					badgeY = y + (h - badgeH) * 0.5
				end
				table.insert(occupied, { x1 = badgeX, y1 = badgeY + 1, x2 = badgeX + badgeW, y2 = badgeY + badgeH - 1 })

				local bgFill = if isHover then "#ffd452" else "#f5b82e"
				local borderInk = if isHover then "#ffffff" else "#1c160899"
				local textInk = "#141008"

				-- Subtle drop shadow for crisp separation on both light and dark terminals.
				table.insert(badges, {
					"rect", badgeX, badgeY + 1.5, badgeW, badgeH,
					fill = "#00000040",
					radius = 4.5,
				})
				table.insert(badges, {
					"rect", badgeX, badgeY, badgeW, badgeH,
					fill = bgFill,
					stroke = borderInk,
					width = if isHover then 1.5 else 1,
					radius = 4.5,
					hit = hitId,
				})

				local textW = #label * (fontSize * 0.62)
				local tx = badgeX + (badgeW - textW) * 0.5
				local baselineY = badgeY + badgeH * 0.5 + fontSize * 0.34
				if typedPrefix ~= "" and #label > #typedPrefix then
					local pre = string.sub(label, 1, #typedPrefix)
					local rest = string.sub(label, #typedPrefix + 1)
					local preW = #pre * (fontSize * 0.62)
					table.insert(badges, {
						"text", tx, baselineY, pre,
						size = fontSize,
						weight = 600,
						ink = "#14100866",
						hit = hitId,
					})
					table.insert(badges, {
						"text", tx + preW, baselineY, rest,
						size = fontSize,
						weight = 800,
						ink = textInk,
						hit = hitId,
					})
				else
					table.insert(badges, {
						"text", tx, baselineY, label,
						size = fontSize,
						weight = 800,
						ink = textInk,
						hit = hitId,
					})
				end
			else
				-- Dim non-matching items while narrowing a 2-letter prefix.
				for _, seg in segs do
					table.insert(draw, {
						"rect", seg.x, seg.y, math.max(seg.w, 12), seg.h,
						fill = "#88888814",
						radius = 3,
					})
				end
			end
		end
	end

	for _, b in badges do
		table.insert(draw, b)
	end

	ui.canvas("stage-canvas", draw)
	updateHudBar(ui)
end

---------------------------------------------------------- List Modal (B)

local function updateTabClasses(ui: PaneUI)
	for _, tab in TABS do
		local c = counts[tab.id] or 0
		ui.text("tab:" .. tab.id .. ":c", tostring(c))
		local cls = if tab.id == activeTab then "hints-tab is-active" else "hints-tab"
		if c == 0 and tab.id ~= "all" then
			cls ..= " is-empty"
		end
		ui.classes("tab:" .. tab.id, cls)
	end
end

local function updateSelection(ui: PaneUI, prevPos: number)
	if prevPos >= 1 and prevPos <= renderedCount then
		ui.classes("row:" .. tostring(prevPos), "hints-row")
	end
	if selectedPos >= 1 and selectedPos <= renderedCount then
		local rKey = "row:" .. tostring(selectedPos)
		ui.classes(rKey, "hints-row is-selected")
		ui.scroll_into_view(rKey, "nearest")
	end
end

local function renderList(ui: PaneUI)
	ui.remove("rows")
	if hasEmpty then
		ui.remove("empty")
		hasEmpty = false
	end

	ui.text("match-count", string.format("%d / %d", #filtered, #allItems))
	updateTabClasses(ui)

	ui.el("rows", "list", "div")
	ui.classes("rows", "hints-rows")
	renderedCount = #filtered

	if #filtered == 0 then
		ui.el("empty", "list", "div")
		ui.classes("empty", "hints-empty")
		ui.text("empty", if query ~= "" then "没有匹配筛选条件的结果" else "该分类下没有提取项")
		hasEmpty = true
		return
	end

	for pos, item in filtered do
		local p = tostring(pos)
		local rKey = "row:" .. p
		ui.el(rKey, "rows", "div")
		ui.classes(rKey, if pos == selectedPos then "hints-row is-selected" else "hints-row")

		local mainKey = "rmain:" .. p
		ui.el(mainKey, rKey, "div")
		ui.classes(mainKey, "hints-rmain")
		ui.attr(mainKey, "title", item.value)
		ui.bind(mainKey, "click")

		local kbdKey = "rkbd:" .. p
		ui.el(kbdKey, mainKey, "span")
		ui.classes(kbdKey, "hints-num")
		ui.text(kbdKey, item.label)

		local meta = KIND_META[item.kind] or KIND_META.path
		local pillKey = "rpill:" .. p
		ui.el(pillKey, mainKey, "span")
		ui.classes(pillKey, "hints-kind kind-" .. item.kind)

		local picKey = "rpic:" .. p
		ui.el(picKey, pillKey, "span")
		ui.classes(picKey, "hints-kind-ic")
		ui.icon(picKey, meta.icon)

		local ptxtKey = "rptxt:" .. p
		ui.el(ptxtKey, pillKey, "span")
		ui.text(ptxtKey, meta.badge)

		local valKey = "rval:" .. p
		ui.el(valKey, mainKey, "span")
		ui.classes(valKey, "hints-val")
		ui.text(valKey, item.value)

		local actsKey = "racts:" .. p
		ui.el(actsKey, rKey, "div")
		ui.classes(actsKey, "hints-acts")

		local copyKey = "act:copy:" .. p
		ui.el(copyKey, actsKey, "button")
		ui.classes(copyKey, "hints-act")
		ui.attr(copyKey, "title", "复制 (↵)")
		ui.attr(copyKey, "aria-label", "复制")
		ui.icon(copyKey, "copy")
		ui.bind(copyKey, "click")

		local pasteKey = "act:paste:" .. p
		ui.el(pasteKey, actsKey, "button")
		ui.classes(pasteKey, "hints-act")
		ui.attr(pasteKey, "title", "写入终端 (⌃↵)")
		ui.attr(pasteKey, "aria-label", "写入终端")
		ui.icon(pasteKey, "corner-down-right")
		ui.bind(pasteKey, "click")

		local openKey = "act:open:" .. p
		ui.el(openKey, actsKey, "button")
		ui.classes(openKey, "hints-act")
		ui.attr(openKey, "title", meta.openTitle)
		ui.attr(openKey, "aria-label", meta.openTitle)
		ui.icon(openKey, meta.openIcon)
		ui.bind(openKey, "click")
	end

	if selectedPos >= 1 then
		ui.scroll_into_view("row:" .. tostring(selectedPos), "nearest")
	end
end

local function stepTab(ui: PaneUI, delta: number)
	local cur = 1
	for i, tab in TABS do
		if tab.id == activeTab then
			cur = i
			break
		end
	end
	for _ = 1, #TABS do
		cur = ((cur - 1 + delta) % #TABS) + 1
		local candidate = TABS[cur].id
		if candidate == "all" or (counts[candidate] or 0) > 0 then
			activeTab = candidate
			break
		end
	end
	selectedPos = 1
	recomputeFiltered()
	renderList(ui)
end

---------------------------------------------------------- Mode & Key Handling

local function applyMode(ui: PaneUI, focusTarget: boolean)
	if mode == "overlay" and hasOverlay then
		ui.classes("overlay-root", "hints-overlay")
		ui.classes("backdrop", "hints-backdrop is-hidden")
		renderCanvas(ui)
		if focusTarget then
			ui.focus("overlay-root")
		end
	else
		mode = "list"
		ui.classes("overlay-root", "hints-overlay is-hidden")
		ui.classes("backdrop", "hints-backdrop")
		ui.classes("back-overlay", if hasOverlay then "hints-back-btn" else "hints-back-btn is-hidden")
		renderList(ui)
		if focusTarget then
			ui.focus("q")
		end
	end
end

local function handleHintLetter(ui: PaneUI, ch: string, altAction: boolean)
	local candidate = typedPrefix .. ch
	local exact: HintItem? = nil
	local prefixCount = 0
	for _, item in allItems do
		if item.onScreen then
			if item.label == candidate then
				exact = item
				prefixCount += 1
				break
			elseif string.sub(item.label, 1, #candidate) == candidate then
				prefixCount += 1
			end
		end
	end

	if exact then
		local act = if altAction
			then (if activeAction == "open" then "paste" else "open")
			else activeAction
		triggerItem(ui, act, exact)
		return
	end

	if prefixCount > 0 then
		typedPrefix = candidate
		renderCanvas(ui)
	elseif typedPrefix ~= "" then
		-- Invalid continuation: reset prefix and check as a fresh first letter.
		typedPrefix = ""
		handleHintLetter(ui, ch, altAction)
	end
end

local function bindOverlayShortcuts(ui: PaneUI, target: string)
	for i = 1, #LETTERS do
		local ch = string.sub(LETTERS, i, i)
		ui.shortcut(target, ch, "hint:" .. ch)
		ui.shortcut(target, "shift+" .. ch, "alt:" .. ch)
	end
	ui.shortcut(target, "space", "act:cycle")
	ui.shortcut(target, "1", "act:set:copy")
	ui.shortcut(target, "2", "act:set:paste")
	ui.shortcut(target, "3", "act:set:open")
	ui.shortcut(target, "/", "view:list")
	ui.shortcut(target, "backspace", "hint:back")
end

local function bindListShortcuts(ui: PaneUI, target: string)
	ui.shortcut(target, "down", "next")
	ui.shortcut(target, "ctrl+n", "next")
	ui.shortcut(target, "up", "prev")
	ui.shortcut(target, "ctrl+p", "prev")
	ui.shortcut(target, "page_down", "pgdn")
	ui.shortcut(target, "page_up", "pgup")
	ui.shortcut(target, "enter", "act:copy")
	ui.shortcut(target, "ctrl+enter", "act:paste")
	ui.shortcut(target, "cmd+enter", "act:open")
	ui.shortcut(target, "ctrl+right", "tab:next")
	ui.shortcut(target, "ctrl+]", "tab:next")
	ui.shortcut(target, "ctrl+left", "tab:prev")
	ui.shortcut(target, "ctrl+[", "tab:prev")
	for i = 1, 9 do
		local n = tostring(i)
		ui.shortcut(target, "cmd+" .. n, "quick:" .. n)
		ui.shortcut(target, "ctrl+" .. n, "quick:" .. n)
	end
end

local function loadModel(ui: PaneUI, data: any)
	allItems = {}
	counts = { all = 0, resume = 0, link = 0, path = 0 }
	paneBounds = nil
	mode = "list"
	hasOverlay = false
	activeAction = "copy"
	typedPrefix = ""
	hoveredIndex = nil
	activeTab = "all"
	query = ""
	selectedPos = 1

	if type(data) == "table" then
		if type(data.geom) == "table"
			and type(data.geom.x) == "number" and type(data.geom.y) == "number"
			and type(data.geom.w) == "number" and type(data.geom.h) == "number" then
			paneBounds = { x = data.geom.x, y = data.geom.y, w = data.geom.w, h = data.geom.h }
		end
		hasOverlay = data.hasOverlay == true
		if data.mode == "overlay" and hasOverlay then
			mode = "overlay"
		end
		if type(data.items) == "table" then
			for _, item in data.items do
				if type(item) == "table" and type(item.value) == "string" then
					local segs: { HintSeg } = {}
					if type(item.segs) == "table" then
						for _, s in item.segs do
							if type(s) == "table" and type(s.x) == "number" and type(s.y) == "number"
								and type(s.w) == "number" and type(s.h) == "number" then
								table.insert(segs, { x = s.x, y = s.y, w = s.w, h = s.h })
							end
						end
					end
					table.insert(allItems, {
						index = tonumber(item.index) or (#allItems + 1),
						label = tostring(item.label or ""),
						value = item.value,
						kind = tostring(item.kind or "path"),
						line = tonumber(item.line) or 0,
						onScreen = item.onScreen == true,
						x = if type(item.x) == "number" then item.x else nil,
						y = if type(item.y) == "number" then item.y else nil,
						w = if type(item.w) == "number" then item.w else nil,
						h = if type(item.h) == "number" then item.h else nil,
						segs = segs,
					})
				end
			end
		end
		if type(data.counts) == "table" then
			counts.all = tonumber(data.counts.all) or #allItems
			counts.resume = tonumber(data.counts.resume) or 0
			counts.link = tonumber(data.counts.link) or 0
			counts.path = tonumber(data.counts.path) or 0
		else
			counts.all = #allItems
		end
	end

	recomputeFiltered()
	applyMode(ui, false)
end

return {
	mount = function(ui: PaneUI, data: any)
		ui.el("root", "", "div")
		ui.classes("root", "hints-root")
		ui.bind("root", "dismiss")

		-- Mode A1: Full-viewport in-place Kitty overlay + floating bottom HUD pill.
		ui.el("overlay-root", "root", "div")
		ui.classes("overlay-root", "hints-overlay")
		ui.attr("overlay-root", "tabindex", "-1")
		ui.attr("overlay-root", "role", "dialog")
		ui.attr("overlay-root", "aria-label", "屏幕快速跳转")
		bindOverlayShortcuts(ui, "overlay-root")

		ui.el("stage-canvas", "overlay-root", "div")
		ui.classes("stage-canvas", "hints-canvas")
		ui.bind("stage-canvas", "click")

		ui.el("hud", "overlay-root", "div")
		ui.classes("hud", "hints-hud")

		ui.el("hud:modes", "hud", "div")
		ui.classes("hud:modes", "hints-hud-modes")
		for idx, act in ACTIONS do
			local bKey = "hud:act:" .. act.id
			ui.el(bKey, "hud:modes", "button")
			ui.classes(bKey, "hints-mode-btn")
			ui.bind(bKey, "click")

			local nKey = bKey .. ":n"
			ui.el(nKey, bKey, "span")
			ui.classes(nKey, "hints-mode-num")
			ui.text(nKey, tostring(idx))

			local icKey = bKey .. ":i"
			ui.el(icKey, bKey, "span")
			ui.classes(icKey, "hints-mode-ic")
			ui.icon(icKey, act.icon)

			local lbKey = bKey .. ":l"
			ui.el(lbKey, bKey, "span")
			ui.text(lbKey, act.label)
		end

		ui.el("hud:sep1", "hud", "span")
		ui.classes("hud:sep1", "hints-hud-sep")

		ui.el("hud:status", "hud", "span")
		ui.classes("hud:status", "hints-hud-status")

		ui.el("hud:sep2", "hud", "span")
		ui.classes("hud:sep2", "hints-hud-sep")

		ui.el("hud:tips", "hud", "div")
		ui.classes("hud:tips", "hints-hud-tips")
		local hudTips = {
			{ "a-z", "直选" },
			{ "⇧+键", "打开" },
			{ "Space", "切动作" },
		}
		for i, pair in hudTips do
			local tk = "ht:" .. tostring(i)
			ui.el(tk, "hud:tips", "span")
			ui.classes(tk, "hints-leg")
			ui.el(tk .. ":k", tk, "span")
			ui.classes(tk .. ":k", "hints-key")
			ui.text(tk .. ":k", pair[1])
			ui.el(tk .. ":l", tk, "span")
			ui.text(tk .. ":l", pair[2])
		end

		ui.el("hud:list", "hud", "button")
		ui.classes("hud:list", "hints-hud-btn")
		ui.attr("hud:list", "title", "切换到列表搜索 (/)")
		ui.bind("hud:list", "click")
		ui.el("hud:list:k", "hud:list", "span")
		ui.classes("hud:list:k", "hints-key")
		ui.text("hud:list:k", "/")
		ui.el("hud:list:l", "hud:list", "span")
		ui.text("hud:list:l", "列表")

		ui.el("hud:close", "hud", "button")
		ui.classes("hud:close", "hints-close")
		ui.attr("hud:close", "title", "退出 (Esc)")
		ui.attr("hud:close", "aria-label", "关闭")
		ui.icon("hud:close", "x")
		ui.bind("hud:close", "click")

		-- Mode B: Centered glass search/list modal (also fallback for TSP / scrolled / non-terminal).
		ui.el("backdrop", "root", "div")
		ui.classes("backdrop", "hints-backdrop is-hidden")
		ui.bind("backdrop", "click")

		ui.el("card", "backdrop", "section")
		ui.classes("card", "hints-card")
		ui.attr("card", "role", "dialog")
		ui.attr("card", "aria-label", "屏幕提取")
		ui.attr("card", "tabindex", "-1")
		bindListShortcuts(ui, "card")

		ui.el("head", "card", "div")
		ui.classes("head", "hints-head")

		ui.el("search-ic", "head", "span")
		ui.classes("search-ic", "hints-search-ic")
		ui.icon("search-ic", "search")

		ui.el("q", "head", "input")
		ui.classes("q", "hints-input")
		ui.attr("q", "type", "text")
		ui.attr("q", "placeholder", "搜索路径、链接或 Resume…")
		ui.attr("q", "aria-label", "筛选提取内容")
		ui.bind("q", "input")
		bindListShortcuts(ui, "q")

		ui.el("match-count", "head", "span")
		ui.classes("match-count", "hints-count")

		ui.el("back-overlay", "head", "button")
		ui.classes("back-overlay", "hints-back-btn is-hidden")
		ui.attr("back-overlay", "title", "返回屏幕就地标签")
		ui.text("back-overlay", "就地标签")
		ui.bind("back-overlay", "click")

		ui.el("close", "head", "button")
		ui.classes("close", "hints-close")
		ui.attr("close", "title", "关闭 (Esc)")
		ui.attr("close", "aria-label", "关闭")
		ui.icon("close", "x")
		ui.bind("close", "click")

		ui.el("tabs", "card", "div")
		ui.classes("tabs", "hints-tabs")
		for _, tab in TABS do
			local tKey = "tab:" .. tab.id
			ui.el(tKey, "tabs", "button")
			ui.classes(tKey, "hints-tab")
			ui.bind(tKey, "click")

			local tlKey = tKey .. ":l"
			ui.el(tlKey, tKey, "span")
			ui.text(tlKey, tab.label)

			local tcKey = tKey .. ":c"
			ui.el(tcKey, tKey, "span")
			ui.classes(tcKey, "hints-tab-c")
		end

		ui.el("list", "card", "div")
		ui.classes("list", "hints-list")

		ui.el("rows", "list", "div")
		ui.classes("rows", "hints-rows")

		ui.el("foot", "card", "div")
		ui.classes("foot", "hints-foot")

		local legends = {
			{ "↵", "复制" },
			{ "⌃↵", "写入终端" },
			{ "⌘↵", "打开 / 执行" },
			{ "⌘1-9", "快选" },
			{ "⌃←/→", "分类" },
			{ "Esc", "关闭" },
		}
		for i, pair in legends do
			local lgKey = "lg:" .. tostring(i)
			ui.el(lgKey, "foot", "span")
			ui.classes(lgKey, "hints-leg")
			ui.el(lgKey .. ":k", lgKey, "span")
			ui.classes(lgKey .. ":k", "hints-key")
			ui.text(lgKey .. ":k", pair[1])
			ui.el(lgKey .. ":l", lgKey, "span")
			ui.text(lgKey .. ":l", pair[2])
		end

		loadModel(ui, data)
		local initialFocus = if mode == "overlay" then "overlay-root" else "q"
		ui.after(0, function(u: PaneUI)
			u.layer("root", "modal", { trap = "modal", focus = initialFocus })
		end, "root")
	end,
	update = function(ui: PaneUI, data: any)
		loadModel(ui, data)
	end,
	event = function(ui: PaneUI, ev: PaneEvent)
		if ev.ev == "dismiss" and ev.key == "root" then
			ui.send("close", "click", "")
			return
		end

		-- Canvas hit-testing & hover events in Mode A1.
		if ev.key == "stage-canvas" then
			if ev.ev == "hover" then
				local idx = tonumber(ev.value)
				if idx ~= hoveredIndex then
					hoveredIndex = idx
					renderCanvas(ui)
				end
				return
			end
			if ev.ev == "hit" then
				local idx = tonumber(ev.value)
				if idx then
					for _, item in allItems do
						if item.index == idx then
							triggerItem(ui, activeAction, item)
							return
						end
					end
				end
				return
			end
			if ev.ev == "click" and (ev.value == nil or ev.value == "") then
				ui.send("close", "click", "")
				return
			end
		end

		if ev.ev == "input" and ev.key == "q" then
			query = tostring(ev.value or "")
			selectedPos = 1
			recomputeFiltered()
			renderList(ui)
			return
		end

		if ev.ev == "shortcut" then
			local act = tostring(ev.value or "")
			-- Mode A1 shortcuts
			local ch = string.match(act, "^hint:([a-z])$")
			if ch then
				handleHintLetter(ui, ch, false)
				return
			end
			local altCh = string.match(act, "^alt:([a-z])$")
			if altCh then
				handleHintLetter(ui, altCh, true)
				return
			end
			if act == "hint:back" then
				if typedPrefix ~= "" then
					typedPrefix = string.sub(typedPrefix, 1, #typedPrefix - 1)
					renderCanvas(ui)
				end
				return
			end
			if act == "act:cycle" then
				if activeAction == "copy" then
					activeAction = "paste"
				elseif activeAction == "paste" then
					activeAction = "open"
				else
					activeAction = "copy"
				end
				updateHudBar(ui)
				return
			end
			local setAct = string.match(act, "^act:set:([a-z]+)$")
			if setAct then
				activeAction = setAct
				updateHudBar(ui)
				return
			end
			if act == "view:list" then
				mode = "list"
				typedPrefix = ""
				applyMode(ui, true)
				return
			end

			-- Mode B shortcuts
			if act == "next" and #filtered > 0 then
				local prev = selectedPos
				selectedPos = (selectedPos % #filtered) + 1
				updateSelection(ui, prev)
			elseif act == "prev" and #filtered > 0 then
				local prev = selectedPos
				selectedPos = ((selectedPos - 2) % #filtered) + 1
				updateSelection(ui, prev)
			elseif act == "pgdn" and #filtered > 0 then
				local prev = selectedPos
				selectedPos = math.min(#filtered, selectedPos + 6)
				updateSelection(ui, prev)
			elseif act == "pgup" and #filtered > 0 then
				local prev = selectedPos
				selectedPos = math.max(1, selectedPos - 6)
				updateSelection(ui, prev)
			elseif act == "act:copy" then
				triggerPos(ui, "copy", selectedPos)
			elseif act == "act:paste" then
				triggerPos(ui, "paste", selectedPos)
			elseif act == "act:open" then
				triggerPos(ui, "open", selectedPos)
			elseif act == "tab:next" then
				stepTab(ui, 1)
			elseif act == "tab:prev" then
				stepTab(ui, -1)
			else
				local qn = string.match(act, "^quick:(%d+)$")
				if qn then
					local pos = tonumber(qn)
					if pos then
						triggerPos(ui, "copy", pos)
					end
				end
			end
			return
		end

		if ev.ev == "click" then
			if ev.key == "close" or ev.key == "hud:close" or (ev.key == "backdrop" and ev.target == "backdrop") then
				ui.send("close", "click", "")
				return
			end
			if ev.key == "hud:list" then
				mode = "list"
				typedPrefix = ""
				applyMode(ui, true)
				return
			end
			if ev.key == "back-overlay" and hasOverlay then
				mode = "overlay"
				typedPrefix = ""
				applyMode(ui, true)
				return
			end
			local hudAct = string.match(ev.key, "^hud:act:([a-z]+)$")
			if hudAct then
				activeAction = hudAct
				updateHudBar(ui)
				ui.focus("overlay-root")
				return
			end
			local tabId = string.match(ev.key, "^tab:([a-z]+)$")
			if tabId then
				activeTab = tabId
				selectedPos = 1
				recomputeFiltered()
				renderList(ui)
				ui.focus("q")
				return
			end
			local action, posStr = string.match(ev.key, "^act:([a-z]+):(%d+)$")
			if action and posStr then
				local pos = tonumber(posStr)
				if pos then
					triggerPos(ui, action, pos)
				end
				return
			end
			local mainPosStr = string.match(ev.key, "^rmain:(%d+)$")
			if mainPosStr then
				local pos = tonumber(mainPosStr)
				if pos then
					triggerPos(ui, "copy", pos)
				end
			end
		end
	end,
}
