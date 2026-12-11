-- Split direction & same-axis equalization decisions from terminal cells and TabTree.
-- Compatible with both Tern's Luau VM and LuaJIT for unit tests.

local Decide = {}

Decide.MIN_COLS = 72
Decide.MIN_ROWS = 20
Decide.IDEAL_COLS = 80
Decide.IDEAL_ROWS = 24
Decide.FALLBACK_COL_ROW_RATIO = 3.0

local CELL_WIDTH_FACTOR = 0.60
local CELL_HEIGHT_FACTOR = 1.26
local DEFAULT_FONT_SIZE = 13

local function validRatio(value)
	if type(value) == "number" and value > 0 and value < 1 then
		return value
	end
	return 0.5
end

local function axisSlotCount(node, axis)
	if type(node) ~= "table" or node.pane ~= nil or node.split ~= axis then
		return 1
	end
	return axisSlotCount(node[1], axis) + axisSlotCount(node[2], axis)
end

local function findPath(node, targetPane, path)
	if type(node) ~= "table" then
		return false
	end
	if node.pane ~= nil then
		return node.pane == targetPane
	end
	if node[1] ~= nil then
		path[#path + 1] = { node = node, side = 1 }
		if findPath(node[1], targetPane, path) then
			return true
		end
		path[#path] = nil
	end
	if node[2] ~= nil then
		path[#path + 1] = { node = node, side = 2 }
		if findPath(node[2], targetPane, path) then
			return true
		end
		path[#path] = nil
	end
	return false
end

function Decide.count_leaves(node)
	if type(node) ~= "table" then
		return 0
	end
	if node.pane ~= nil then
		return 1
	end
	return Decide.count_leaves(node[1]) + Decide.count_leaves(node[2])
end

function Decide.inspect_tree(root, targetPane)
	if type(root) ~= "table" or targetPane == nil then
		return nil
	end
	local path = {}
	if not findPath(root, targetPane, path) then
		return nil
	end

	local leafW, leafH = 1.0, 1.0
	for i = 1, #path do
		local step = path[i]
		local r = validRatio(step.node.ratio)
		local share = (step.side == 1) and r or (1.0 - r)
		if step.node.split == "right" then
			leafW = leafW * share
		elseif step.node.split == "down" then
			leafH = leafH * share
		end
	end

	local function chainInfo(axis, leafShare)
		local startIdx = #path + 1
		while startIdx > 1 and path[startIdx - 1].node.split == axis do
			startIdx = startIdx - 1
		end
		if startIdx > #path then
			return 1, 1.0, leafShare
		end
		local slots = axisSlotCount(path[startIdx].node, axis)
		local shareInChain = 1.0
		for i = startIdx, #path do
			local step = path[i]
			local r = validRatio(step.node.ratio)
			shareInChain = shareInChain * ((step.side == 1) and r or (1.0 - r))
		end
		return slots, shareInChain, leafShare / shareInChain
	end

	local hSlots, hShare, hTotal = chainInfo("right", leafW)
	local vSlots, vShare, vTotal = chainInfo("down", leafH)
	return {
		leaf_w_share = leafW,
		leaf_h_share = leafH,
		h_chain_slots = hSlots,
		h_chain_share = hShare,
		h_chain_total_w_share = hTotal,
		v_chain_slots = vSlots,
		v_chain_share = vShare,
		v_chain_total_h_share = vTotal,
	}
end

function Decide.apply_adjust(basePx, raw)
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

function Decide.estimate_cells(rectW, rectH, fontSize, adjustW, adjustH, paddingX, paddingY)
	local size = (type(fontSize) == "number" and fontSize > 0) and fontSize or DEFAULT_FONT_SIZE
	local padX = (type(paddingX) == "number" and paddingX >= 0) and paddingX or 4
	local padY = (type(paddingY) == "number" and paddingY >= 0) and paddingY or 4
	local cellW = Decide.apply_adjust(size * CELL_WIDTH_FACTOR, adjustW)
	local cellH = Decide.apply_adjust(size * CELL_HEIGHT_FACTOR, adjustH)
	local usableW = math.max(cellW, rectW - padX * 2)
	local usableH = math.max(cellH, rectH - padY * 2)
	return math.max(1, math.floor(usableW / cellW)), math.max(1, math.floor(usableH / cellH))
end

function Decide.find_focused_pane_cells(rawJson)
	if type(rawJson) ~= "string" then
		return nil, nil
	end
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

function Decide.choose(metrics)
	local cols = metrics.cols
	local rows = metrics.rows
	local tree = metrics.tree
	local zoomed = metrics.zoomed == true

	local kH, kV = 1, 1
	local paneCols, paneRows = cols, rows
	local wChain, hChain = cols, rows

	if type(tree) == "table" then
		kH = tree.h_chain_slots or 1
		kV = tree.v_chain_slots or 1
		if zoomed then
			paneCols = cols * (tree.leaf_w_share or 1.0)
			paneRows = rows * (tree.leaf_h_share or 1.0)
			wChain = cols * (tree.h_chain_total_w_share or 1.0)
			hChain = rows * (tree.v_chain_total_h_share or 1.0)
		else
			local hShare = tree.h_chain_share or 1.0
			local vShare = tree.v_chain_share or 1.0
			if hShare > 0 then
				wChain = cols / hShare
			end
			if vShare > 0 then
				hChain = rows / vShare
			end
		end
	end

	local nextCols = math.floor((wChain - 1) / (kH + 1))
	local nextRows = math.floor((hChain - 1) / (kV + 1))

	local canRight = nextCols >= Decide.MIN_COLS
	local canDown = nextRows >= Decide.MIN_ROWS
	local axis

	if canDown and not canRight then
		axis = "down"
	elseif canRight and not canDown then
		axis = "right"
	elseif canRight and canDown then
		local scoreRight = nextCols / Decide.IDEAL_COLS
		local scoreDown = nextRows / Decide.IDEAL_ROWS
		axis = (scoreRight >= scoreDown) and "right" or "down"
	else
		local ratio = paneCols / math.max(paneRows, 1)
		axis = (ratio >= Decide.FALLBACK_COL_ROW_RATIO) and "right" or "down"
	end

	local equalize = (axis == "down" and kV >= 2) or (axis == "right" and kH >= 2)
	return {
		axis = axis,
		command = (axis == "down") and "split_down" or "split_right",
		equalize = equalize,
		next_cols = nextCols,
		next_rows = nextRows,
	}
end

return Decide
