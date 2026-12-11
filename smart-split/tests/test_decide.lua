local dir = debug.getinfo(1, "S").source:sub(2):match("^(.*)/tests/") or "."
local Decide = dofile(dir .. "/decide.luau")

local function assert_eq(actual, expected, msg)
	if actual ~= expected then
		error(string.format("%s: expected %s, got %s", msg or "assert_eq", tostring(expected), tostring(actual)), 2)
	end
end

local function assert_near(actual, expected, eps, msg)
	if math.abs(actual - expected) > (eps or 1e-6) then
		error(string.format("%s: expected ~%s, got %s", msg or "assert_near", tostring(expected), tostring(actual)), 2)
	end
end

-- Helper to simulate a sequence of smart-splits, always splitting the newly focused pane.
-- Maintains a realistic binary TabTree and equalizes on same-axis chains when decision.equalize is true.
local function equalize_tree(node)
	if node.pane ~= nil then
		return
	end
	equalize_tree(node[1])
	equalize_tree(node[2])
	local function slots(n, axis)
		if n.pane ~= nil or n.split ~= axis then
			return 1
		end
		return slots(n[1], axis) + slots(n[2], axis)
	end
	local s1 = slots(node[1], node.split)
	local s2 = slots(node[2], node.split)
	node.ratio = s1 / (s1 + s2)
end

local function split_leaf(node, target, axis, newPane)
	if node.pane ~= nil then
		if node.pane == target then
			return { split = axis, ratio = 0.5, [1] = { pane = target }, [2] = { pane = newPane } }, true
		end
		return node, false
	end
	local left, ok = split_leaf(node[1], target, axis, newPane)
	if ok then
		node[1] = left
		return node, true
	end
	local right, ok2 = split_leaf(node[2], target, axis, newPane)
	if ok2 then
		node[2] = right
		return node, true
	end
	return node, false
end

local function simulate(fullCols, fullRows, count)
	local root = { pane = 1 }
	local focused = 1
	local nextId = 2
	local actions = {}
	local eqs = {}
	for _ = 1, count do
		local tree = Decide.inspect_tree(root, focused)
		local paneCols = math.floor(fullCols * tree.leaf_w_share) - (tree.h_chain_slots > 1 and 1 or 0)
		local paneRows = math.floor(fullRows * tree.leaf_h_share) - (tree.v_chain_slots > 1 and 1 or 0)
		local decision = Decide.choose({ cols = paneCols, rows = paneRows, tree = tree, zoomed = false })
		table.insert(actions, decision.axis)
		table.insert(eqs, decision.equalize)
		root = split_leaf(root, focused, decision.axis, nextId)
		if decision.equalize then
			equalize_tree(root)
		end
		focused = nextId
		nextId = nextId + 1
	end
	return actions, eqs, root
end

local function assert_list(actual, expected, msg)
	assert_eq(#actual, #expected, msg .. " length")
	for i = 1, #expected do
		assert_eq(actual[i], expected[i], msg .. "[" .. i .. "]")
	end
end

-- 1. 16:9 portrait (1080x1920 and 1080x1820 at font 19 + 5%): 1->2 down, 2->3 down+eq, 3->4 right (no eq)
do
	local acts, eqs = simulate(92, 73, 4)
	assert_list(acts, { "down", "down", "right", "down" }, "16:9 portrait 1080x1920")
	assert_list(eqs, { false, true, false, false }, "16:9 portrait 1080x1920 eq")

	local acts2, eqs2 = simulate(92, 69, 4)
	assert_list(acts2, { "down", "down", "right", "down" }, "16:9 portrait 1080x1820")
	assert_list(eqs2, { false, true, false, false }, "16:9 portrait 1080x1820 eq")
end

-- 2. 3:2 portrait (1280x1920, 1280x1820, 1280x1750 at font 19 + 5%): 1->2 down, 2->3 down+eq, 3->4 right (no eq)
do
	local acts, eqs = simulate(110, 73, 4)
	assert_list(acts, { "down", "down", "right", "down" }, "3:2 portrait 1280x1920")
	assert_list(eqs, { false, true, false, false }, "3:2 portrait 1280x1920 eq")

	local acts2, eqs2 = simulate(110, 69, 4)
	assert_list(acts2, { "down", "down", "right", "down" }, "3:2 portrait 1280x1820")
	assert_list(eqs2, { false, true, false, false }, "3:2 portrait 1280x1820 eq")

	local acts3, eqs3 = simulate(110, 66, 4)
	assert_list(acts3, { "down", "down", "right", "down" }, "3:2 portrait 1280x1750")
	assert_list(eqs3, { false, true, false, false }, "3:2 portrait 1280x1750 eq")
end

-- 3. 16:9 landscape (1920x1080 and 1920x1000 at font 19): right -> down -> right
do
	local acts, eqs = simulate(166, 40, 3)
	assert_list(acts, { "right", "down", "right" }, "16:9 landscape 1920x1080")
	assert_list(eqs, { false, false, false }, "16:9 landscape 1920x1080 eq")

	local acts2 = simulate(166, 37, 3)
	assert_list(acts2, { "right", "down", "right" }, "16:9 landscape 1920x1000")
end

-- 4. 3:2 landscape (1920x1280 at font 19): right -> down -> right
do
	local acts = simulate(166, 48, 3)
	assert_list(acts, { "right", "down", "right" }, "3:2 landscape 1920x1280")
end

-- 5. MacBook 14" (1512x982 at font 19): right -> down -> right
do
	local acts = simulate(131, 37, 3)
	assert_list(acts, { "right", "down", "right" }, "MBP 14")
end

-- 6. Ultrawide (3440x1440 at font 19): 3 equal columns then down
do
	local acts, eqs = simulate(300, 55, 4)
	assert_list(acts, { "right", "right", "down", "right" }, "Ultrawide 3440x1440")
	assert_list(eqs, { false, true, false, false }, "Ultrawide 3440x1440 eq")
end

-- 7. Tree inspection on mixed layout: [R1 / [R2a | R2b] / R3]
do
	local root = {
		split = "down",
		ratio = 1 / 3,
		[1] = { pane = 1 },
		[2] = {
			split = "down",
			ratio = 0.5,
			[1] = {
				split = "right",
				ratio = 0.5,
				[1] = { pane = 2 },
				[2] = { pane = 3 },
			},
			[2] = { pane = 4 },
		},
	}
	assert_eq(Decide.count_leaves(root), 4, "leaf count")

	local t1 = Decide.inspect_tree(root, 1)
	assert_eq(t1.v_chain_slots, 3, "R1 v_chain_slots")
	assert_eq(t1.h_chain_slots, 1, "R1 h_chain_slots")
	assert_near(t1.v_chain_share, 1 / 3, 1e-6, "R1 v_chain_share")
	assert_near(t1.v_chain_total_h_share, 1.0, 1e-6, "R1 v_chain_total_h_share")

	local t2 = Decide.inspect_tree(root, 2)
	assert_eq(t2.h_chain_slots, 2, "R2a h_chain_slots")
	assert_eq(t2.v_chain_slots, 1, "R2a v_chain_slots")
	assert_near(t2.leaf_w_share, 0.5, 1e-6, "R2a leaf_w_share")
	assert_near(t2.leaf_h_share, 1 / 3, 1e-6, "R2a leaf_h_share")
	assert_near(t2.h_chain_total_w_share, 1.0, 1e-6, "R2a h_chain_total_w_share")
	assert_near(t2.v_chain_total_h_share, 1 / 3, 1e-6, "R2a v_chain_total_h_share")

	-- Focusing R1 (110x24) in a 3-row portrait stack should split right without equalizing
	local d1 = Decide.choose({ cols = 110, rows = 24, tree = t1, zoomed = false })
	assert_eq(d1.command, "split_right", "R1 split_right")
	assert_eq(d1.equalize, false, "R1 no equalize")
end

-- 8. Zoomed pane inside a 3-row portrait stack still sees its unzoomed tree share
do
	local root = {
		split = "down",
		ratio = 1 / 3,
		[1] = { pane = 1 },
		[2] = {
			split = "down",
			ratio = 0.5,
			[1] = { pane = 2 },
			[2] = { pane = 3 },
		},
	}
	local t2 = Decide.inspect_tree(root, 2)
	-- While zoomed, state reports full-tab 110x73
	local d = Decide.choose({ cols = 110, rows = 73, tree = t2, zoomed = true })
	assert_eq(d.command, "split_right", "zoomed 3rd row splits right")
	assert_eq(d.equalize, false, "zoomed 3rd row no equalize")
end

-- 9. Manual unequal 2-row stack [A 70% / B 30%] on portrait: splitting B still knows total chain height -> down + equalize
do
	local root = {
		split = "down",
		ratio = 0.7,
		[1] = { pane = 1 },
		[2] = { pane = 2 },
	}
	local t2 = Decide.inspect_tree(root, 2)
	local d = Decide.choose({ cols = 110, rows = 21, tree = t2, zoomed = false })
	assert_eq(d.command, "split_down", "manual 70/30 portrait B splits down")
	assert_eq(d.equalize, true, "manual 70/30 portrait B equalizes to thirds")
end

-- 10. Non-terminal estimation & adjust_cell_height parsing
do
	assert_near(Decide.apply_adjust(20, "5%"), 21.0, 1e-6, "5% adjust")
	assert_near(Decide.apply_adjust(20, "+3"), 23.0, 1e-6, "+3px adjust")
	assert_near(Decide.apply_adjust(20, ""), 20.0, 1e-6, "empty adjust")

	local cols, rows = Decide.estimate_cells(1274, 1870, 19, "", "5%", 4, 4)
	assert_eq(cols >= 108 and cols <= 114, true, "estimated 3:2 portrait cols=" .. tostring(cols))
	assert_eq(rows >= 72 and rows <= 76, true, "estimated 3:2 portrait rows=" .. tostring(rows))
end

-- 11. Floating pane (missing from tiled root) degrades gracefully
do
	local root = { pane = 1 }
	assert_eq(Decide.inspect_tree(root, 999), nil, "floating pane nil tree")
	local d = Decide.choose({ cols = 110, rows = 24, tree = nil, zoomed = false })
	assert_eq(d.command, "split_right", "floating wide pane splits right")
	assert_eq(d.equalize, false, "floating pane never equalizes")
end

-- 12. Raw JSON focused pane extraction distinguishes remote 64-bit IDs above 2^53
do
	-- In IEEE-754 double, 2305843009213693954 and 2305843009213693957 are identical!
	local raw = '{"ok":true,"focused":{"id":2305843009213693957,"label":"pdx"},"panes":[{"id":2305843009213693954,"cols":110,"rows":73},{"id":2305843009213693957,"cols":54,"rows":24}]}'
	local c, r = Decide.find_focused_pane_cells(raw)
	assert_eq(c, 54, "remote u64 cols")
	assert_eq(r, 24, "remote u64 rows")

	-- Focused is null -> nil, nil
	local c2, r2 = Decide.find_focused_pane_cells('{"ok":true,"focused":null,"panes":[{"id":2,"cols":110,"rows":73}]}')
	assert_eq(c2, nil, "null focused cols")
	assert_eq(r2, nil, "null focused rows")

	-- Non-terminal focused pane missing from panes list -> nil, nil
	local c3, r3 = Decide.find_focused_pane_cells('{"ok":true,"focused":{"id":99,"label":"Browser"},"panes":[{"id":2,"cols":110,"rows":73}]}')
	assert_eq(c3, nil, "non-terminal cols")
	assert_eq(r3, nil, "non-terminal rows")
end

print("ALL TESTS PASSED")
