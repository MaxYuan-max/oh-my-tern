--!strict
-- Pure UI bundle for agent-hud mounted into `overlay.panel`.
local BAR_W = 336
local BAR_H = 3

local lastSignature = ""
local rowNodes: { [string]: boolean } = {}
local hasEmpty = false

local DOT_CLASS: { [string]: string } = {
	working = "ahud-live",
	waiting_input = "ahud-live ahud-wait",
	done = "ahud-live ahud-done",
	idle = "ahud-live ahud-idle",
}

local function signatureOf(data: any): string
	local parts = {}
	local sections = if type(data.sections) == "table" then data.sections else {}
	for _, sec in sections do
		table.insert(parts, "S:" .. tostring(sec.key))
		local rows = if type(sec.rows) == "table" then sec.rows else {}
		for _, row in rows do
			table.insert(parts, "R:" .. tostring(row.pane) .. ":" .. tostring(row.iconName or ""))
		end
	end
	return table.concat(parts, "|")
end

local function drawBar(ui: PaneUI, fillWork: number, fillDone: number)
	local items: { { any } } = {
		{ "rect", 0, 0, BAR_W, BAR_H, radius = 1.5, fill = "--fill-2" },
	}
	local wWork = math.clamp(fillWork, 0, 1) * BAR_W
	local wDone = math.clamp(fillDone, 0, 1 - math.clamp(fillWork, 0, 1)) * BAR_W
	if wWork > 0.5 then
		table.insert(items, { "rect", 0, 0, wWork, BAR_H, radius = 1.5, fill = "--accent" })
	end
	if wDone > 0.5 then
		table.insert(items, { "rect", wWork, 0, wDone, BAR_H, radius = 1.5, fill = "--ok" })
	end
	ui.canvas("bar", items)
end

local function updateRowValues(ui: PaneUI, row: any)
	local id = tostring(row.pane)
	local rKey = "row:" .. id
	ui.classes(rKey, if row.focused then "ahud-row is-focused" else "ahud-row")
	ui.attr(rKey, "title", tostring(row.title or ""))
	ui.classes("rdot:" .. id, DOT_CLASS[tostring(row.dot)] or "ahud-live ahud-idle")
	if not row.iconName or row.iconName == "" then
		ui.text("rglyph:" .. id, tostring(row.glyph or "◆"))
	end
	ui.text("rl1:" .. id, tostring(row.line1 or ""))
	ui.text("rl2:" .. id, tostring(row.line2 or ""))
	ui.text("rel:" .. id, tostring(row.elapsed or ""))
	ui.text("rloc:" .. id, tostring(row.location or ""))
end

local function rebuildBody(ui: PaneUI, data: any)
	ui.remove("sections")
	rowNodes = {}
	if hasEmpty then
		ui.remove("empty")
		hasEmpty = false
	end

	local sections = if type(data.sections) == "table" then data.sections else {}
	ui.el("sections", "body", "div")
	ui.classes("sections", "ahud-sections")

	if #sections == 0 then
		ui.el("empty", "body", "div")
		ui.classes("empty", "ahud-empty")
		ui.text("empty", "没有运行中的 agent")
		hasEmpty = true
		return
	end

	for _, sec in sections do
		local sKey = "sec:" .. tostring(sec.key)
		ui.el(sKey, "sections", "div")
		ui.classes(sKey, "ahud-sec")

		local slKey = sKey .. ":l"
		ui.el(slKey, sKey, "span")
		ui.text(slKey, tostring(sec.label or ""))

		local scKey = sKey .. ":c"
		ui.el(scKey, sKey, "span")
		ui.text(scKey, tostring(sec.count or 0))

		local lKey = "list:" .. tostring(sec.key)
		ui.el(lKey, "sections", "div")
		ui.classes(lKey, "ahud-list")

		local rows = if type(sec.rows) == "table" then sec.rows else {}
		for _, row in rows do
			local id = tostring(row.pane)
			local rKey = "row:" .. id
			ui.el(rKey, lKey, "div")
			ui.bind(rKey, "click")
			rowNodes[rKey] = true

			local icKey = "ric:" .. id
			ui.el(icKey, rKey, "div")
			ui.classes(icKey, "ahud-ic")

			local gKey = "rglyph:" .. id
			ui.el(gKey, icKey, "span")
			ui.classes(gKey, "ahud-glyph")
			if type(row.iconName) == "string" and row.iconName ~= "" then
				ui.icon(gKey, row.iconName)
			else
				ui.text(gKey, tostring(row.glyph or "◆"))
			end

			local dKey = "rdot:" .. id
			ui.el(dKey, icKey, "span")

			local mKey = "rmain:" .. id
			ui.el(mKey, rKey, "div")
			ui.classes(mKey, "ahud-main")

			ui.el("rl1:" .. id, mKey, "div")
			ui.classes("rl1:" .. id, "ahud-l1")

			ui.el("rl2:" .. id, mKey, "div")
			ui.classes("rl2:" .. id, "ahud-l2")

			local rtKey = "rright:" .. id
			ui.el(rtKey, rKey, "div")
			ui.classes(rtKey, "ahud-right")

			ui.el("rel:" .. id, rtKey, "div")
			ui.classes("rel:" .. id, "ahud-elapsed")

			ui.el("rloc:" .. id, rtKey, "div")
			ui.classes("rloc:" .. id, "ahud-loc")

			updateRowValues(ui, row)
		end
	end
end

local function applyModel(ui: PaneUI, data: any)
	local working = tonumber(data.working) or 0
	local done = tonumber(data.done) or 0
	local total = tonumber(data.total) or 0

	ui.text("head-count", tostring(total))
	drawBar(ui, tonumber(data.fillWork) or 0, tonumber(data.fillDone) or 0)
	ui.classes("wd", if working > 0 then "ahud-wd" else "ahud-wd ahud-wd-off")
	ui.text("wtxt", tostring(working) .. " working")
	ui.text("dtxt", tostring(done) .. " done")

	local sig = signatureOf(data)
	if sig ~= lastSignature then
		lastSignature = sig
		rebuildBody(ui, data)
	else
		local sections = if type(data.sections) == "table" then data.sections else {}
		for _, sec in sections do
			ui.text("sec:" .. tostring(sec.key) .. ":c", tostring(sec.count or 0))
			local rows = if type(sec.rows) == "table" then sec.rows else {}
			for _, row in rows do
				updateRowValues(ui, row)
			end
		end
	end
end

return {
	mount = function(ui: PaneUI, data: any)
		ui.el("card", "", "section")
		ui.classes("card", "ahud")

		ui.el("head", "card", "div")
		ui.classes("head", "ahud-head")

		ui.el("head-ic", "head", "span")
		ui.classes("head-ic", "ahud-sparkle")
		ui.icon("head-ic", "sparkle")

		ui.el("head-title", "head", "span")
		ui.classes("head-title", "ahud-title")
		ui.text("head-title", "Agents")

		ui.el("head-count", "head", "span")
		ui.classes("head-count", "ahud-count")

		ui.el("close", "head", "button")
		ui.classes("close", "ahud-close")
		ui.attr("close", "title", "关闭面板")
		ui.attr("close", "aria-label", "关闭面板")
		ui.icon("close", "x")
		ui.bind("close", "click")

		ui.el("bar", "card", "div")
		ui.classes("bar", "ahud-bar")

		ui.el("summary", "card", "div")
		ui.classes("summary", "ahud-working")

		ui.el("wd", "summary", "span")
		ui.el("wtxt", "summary", "span")
		ui.el("dd", "summary", "span")
		ui.classes("dd", "ahud-dd")
		ui.el("dtxt", "summary", "span")

		ui.el("body", "card", "div")
		ui.classes("body", "ahud-body")

		ui.el("sections", "body", "div")
		ui.classes("sections", "ahud-sections")

		ui.el("foot", "card", "div")
		ui.classes("foot", "ahud-foot")

		ui.el("hint", "foot", "span")
		ui.classes("hint", "ahud-hint")
		ui.text("hint", "点击跳转 · 跨 Tab 常驻")

		ui.el("new", "foot", "button")
		ui.classes("new", "ahud-new")
		ui.bind("new", "click")

		ui.el("new-ic", "new", "span")
		ui.classes("new-ic", "ahud-new-ic")
		ui.icon("new-ic", "plus")

		ui.el("new-txt", "new", "span")
		ui.text("new-txt", "New agent")

		lastSignature = "__init__"
		applyModel(ui, data or {})
	end,
	update = function(ui: PaneUI, data: any)
		applyModel(ui, data or {})
	end,
	event = function(ui: PaneUI, ev: PaneEvent)
		if ev.ev ~= "click" then
			return
		end
		if ev.key == "close" then
			ui.send("close", "click", "")
		elseif ev.key == "new" then
			ui.send("new", "click", "")
		elseif rowNodes[ev.key] then
			local paneStr = string.match(ev.key, "^row:(%d+)$")
			if paneStr then
				ui.send("go", "click", paneStr)
			end
		end
	end,
}
