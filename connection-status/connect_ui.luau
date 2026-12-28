--!strict
-- Bottom-docked glass host chooser modal for connection-status (`overlay.modal`).

type HostChoice = {
	index: number,
	label: string,
	detail: string,
	badge: string,
	tone: string,
	action: string,
	current: boolean,
}

local allItems: { HostChoice } = {}
local filtered: { HostChoice } = {}
local query = ""
local selectedPos = 1
local renderedCount = 0
local hasEmpty = false

local function matchesQuery(item: HostChoice, q: string): boolean
	if q == "" then
		return true
	end
	local hay = string.lower(item.label .. " " .. item.badge .. " " .. item.detail)
	for token in string.gmatch(string.lower(q), "%S+") do
		if not string.find(hay, token, 1, true) then
			return false
		end
	end
	return true
end

local function recomputeFiltered()
	filtered = {}
	for _, item in allItems do
		if matchesQuery(item, query) then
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

local function updateSelection(ui: PaneUI, prevPos: number)
	if prevPos >= 1 and prevPos <= renderedCount then
		local prevItem = filtered[prevPos]
		local cls = if prevItem and prevItem.current then "conn-row is-current" else "conn-row"
		ui.classes("row:" .. tostring(prevPos), cls)
	end
	if selectedPos >= 1 and selectedPos <= renderedCount then
		local item = filtered[selectedPos]
		local cls = if item and item.current then "conn-row is-current is-selected" else "conn-row is-selected"
		local rKey = "row:" .. tostring(selectedPos)
		ui.classes(rKey, cls)
		ui.scroll_into_view(rKey, "nearest")
	end
end

local function triggerPos(ui: PaneUI, pos: number)
	local item = filtered[pos]
	if not item then
		return
	end
	ui.send("pick", "click", tostring(item.index))
end

local function renderList(ui: PaneUI)
	ui.remove("rows")
	if hasEmpty then
		ui.remove("empty")
		hasEmpty = false
	end

	ui.text("match-count", string.format("%d / %d", #filtered, #allItems))
	ui.el("rows", "list", "div")
	ui.classes("rows", "conn-rows")
	renderedCount = #filtered

	if #filtered == 0 then
		ui.el("empty", "list", "div")
		ui.classes("empty", "conn-empty")
		ui.text("empty", if query ~= "" then "没有匹配的主机" else "没有可切换的主机")
		hasEmpty = true
		return
	end

	for pos, item in filtered do
		local p = tostring(pos)
		local rKey = "row:" .. p
		ui.el(rKey, "rows", "div")
		local cls = "conn-row"
		if item.current then
			cls ..= " is-current"
		end
		if pos == selectedPos then
			cls ..= " is-selected"
		end
		ui.classes(rKey, cls)
		ui.attr(rKey, "title", item.detail)
		ui.bind(rKey, "click")

		local numKey = "rnum:" .. p
		ui.el(numKey, rKey, "span")
		ui.classes(numKey, "conn-num")
		ui.text(numKey, if pos <= 9 then tostring(pos) else "·")

		local dotKey = "rdot:" .. p
		ui.el(dotKey, rKey, "span")
		ui.classes(dotKey, "conn-dot tone-" .. item.tone)

		local mainKey = "rmain:" .. p
		ui.el(mainKey, rKey, "div")
		ui.classes(mainKey, "conn-main")

		local topKey = "rtop:" .. p
		ui.el(topKey, mainKey, "div")
		ui.classes(topKey, "conn-top")

		local nameKey = "rname:" .. p
		ui.el(nameKey, topKey, "span")
		ui.classes(nameKey, "conn-name")
		ui.text(nameKey, item.label)

		if item.current then
			local curKey = "rcur:" .. p
			ui.el(curKey, topKey, "span")
			ui.classes(curKey, "conn-cur")
			ui.text(curKey, "当前")
		end

		if item.badge ~= "" then
			local badgeKey = "rbadge:" .. p
			ui.el(badgeKey, topKey, "span")
			ui.classes(badgeKey, "conn-badge tone-" .. item.tone)
			ui.text(badgeKey, item.badge)
		end

		local detKey = "rdet:" .. p
		ui.el(detKey, mainKey, "div")
		ui.classes(detKey, "conn-detail")
		ui.text(detKey, item.detail)

		local actKey = "ract:" .. p
		ui.el(actKey, rKey, "span")
		ui.classes(actKey, "conn-act")
		ui.text(actKey, item.action)
	end
end

local function bindShortcuts(ui: PaneUI, target: string)
	ui.shortcut(target, "down", "next")
	ui.shortcut(target, "ctrl+n", "next")
	ui.shortcut(target, "up", "prev")
	ui.shortcut(target, "ctrl+p", "prev")
	ui.shortcut(target, "enter", "pick")
	for i = 1, 9 do
		local n = tostring(i)
		ui.shortcut(target, "cmd+" .. n, "quick:" .. n)
		ui.shortcut(target, "ctrl+" .. n, "quick:" .. n)
	end
end

local function loadModel(ui: PaneUI, data: any)
	allItems = {}
	if type(data) == "table" and type(data.items) == "table" then
		for i, raw in data.items do
			if type(raw) == "table" then
				table.insert(allItems, {
					index = if type(raw.index) == "number" then raw.index else i,
					label = tostring(raw.label or ""),
					detail = tostring(raw.detail or ""),
					badge = tostring(raw.badge or ""),
					tone = tostring(raw.tone or "muted"),
					action = tostring(raw.action or "切换"),
					current = raw.current == true,
				})
			end
		end
	end
	query = ""
	selectedPos = 1
	recomputeFiltered()
	renderList(ui)
end

return {
	mount = function(ui: PaneUI, data: any)
		ui.el("root", "", "div")
		ui.classes("root", "conn-root")
		ui.bind("root", "dismiss")

		ui.el("backdrop", "root", "div")
		ui.classes("backdrop", "conn-backdrop")
		ui.bind("backdrop", "click")

		ui.el("card", "backdrop", "section")
		ui.classes("card", "conn-card")
		ui.attr("card", "role", "dialog")
		ui.attr("card", "aria-label", "连接主机")
		ui.attr("card", "tabindex", "-1")
		bindShortcuts(ui, "card")

		ui.el("head", "card", "div")
		ui.classes("head", "conn-head")

		ui.el("search-ic", "head", "span")
		ui.classes("search-ic", "conn-search-ic")
		ui.icon("search-ic", "search")

		ui.el("q", "head", "input")
		ui.classes("q", "conn-input")
		ui.attr("q", "type", "text")
		ui.attr("q", "placeholder", "选择主机…")
		ui.attr("q", "aria-label", "筛选主机")
		ui.bind("q", "input")
		bindShortcuts(ui, "q")

		ui.el("match-count", "head", "span")
		ui.classes("match-count", "conn-count")

		ui.el("close", "head", "button")
		ui.classes("close", "conn-close")
		ui.attr("close", "title", "关闭 (Esc)")
		ui.attr("close", "aria-label", "关闭")
		ui.icon("close", "x")
		ui.bind("close", "click")

		ui.el("list", "card", "div")
		ui.classes("list", "conn-list")

		ui.el("rows", "list", "div")
		ui.classes("rows", "conn-rows")

		ui.el("foot", "card", "div")
		ui.classes("foot", "conn-foot")

		local legends = {
			{ "↑/↓", "选择" },
			{ "↵", "切换" },
			{ "⌘1-9", "快选" },
			{ "Esc", "取消" },
		}
		for i, pair in legends do
			local legKey = "leg:" .. tostring(i)
			ui.el(legKey, "foot", "span")
			ui.classes(legKey, "conn-leg")
			local kKey = legKey .. ":k"
			ui.el(kKey, legKey, "span")
			ui.classes(kKey, "conn-key")
			ui.text(kKey, pair[1])
			local lKey = legKey .. ":l"
			ui.el(lKey, legKey, "span")
			ui.text(lKey, pair[2])
		end

		loadModel(ui, data)
		ui.after(0, function(u: PaneUI)
			u.layer("root", "modal", { trap = "modal", focus = "q" })
		end, "root")
	end,

	update = function(ui: PaneUI, data: any)
		loadModel(ui, data)
		ui.focus("q")
	end,

	event = function(ui: PaneUI, ev: PaneEvent)
		if ev.ev == "dismiss" and ev.key == "root" then
			ui.send("close", "dismiss", "")
			return
		end

		if ev.ev == "click" then
			if ev.key == "backdrop" or ev.key == "close" then
				ui.send("close", "click", "")
				return
			end
			local rowPos = string.match(ev.key, "^row:(%d+)$")
			if rowPos then
				local p = tonumber(rowPos)
				if p then
					triggerPos(ui, p)
				end
			end
			return
		end

		if ev.ev == "input" and ev.key == "q" then
			query = ev.value or ""
			selectedPos = 1
			recomputeFiltered()
			renderList(ui)
			return
		end

		if ev.ev == "shortcut" then
			local act = ev.value or ""
			if act == "next" then
				if #filtered > 0 then
					local prev = selectedPos
					selectedPos = if selectedPos >= #filtered then 1 else selectedPos + 1
					updateSelection(ui, prev)
				end
			elseif act == "prev" then
				if #filtered > 0 then
					local prev = selectedPos
					selectedPos = if selectedPos <= 1 then #filtered else selectedPos - 1
					updateSelection(ui, prev)
				end
			elseif act == "pick" then
				triggerPos(ui, selectedPos)
			else
				local quickStr = string.match(act, "^quick:(%d+)$")
				if quickStr then
					local idx = tonumber(quickStr)
					if idx and idx >= 1 and idx <= #filtered then
						triggerPos(ui, idx)
					end
				end
			end
		end
	end,
}
