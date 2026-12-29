--!strict
-- Toggle the focused split pane as a centered 90% × 90% floating pane,
-- and automatically dock it back to its original split whenever focus
-- moves to another pane or tab.

type OriginSplit = {
	tab: number,
	target: number?,
	dir: ("left" | "right" | "up" | "down")?,
	ratio: number?,
	snap: any?,
}

local activeFloat: number? = nil
local activeOrigin: OriginSplit? = nil
local armed = false
local armTimer: any = nil

local function clearFloat()
	if armTimer then
		pcall(function()
			armTimer:cancel()
		end)
		armTimer = nil
	end
	activeFloat = nil
	activeOrigin = nil
	armed = false
end

local function countTiledLeaves(node: any): number
	if type(node) ~= "table" then
		return 0
	end
	if type(node.pane) == "number" then
		return 1
	end
	return countTiledLeaves(node[1]) + countTiledLeaves(node[2])
end

local function findLeafSibling(node: any, pane: number): (number?, ("left" | "right" | "up" | "down")?, number?)
	if type(node) ~= "table" or type(node.pane) == "number" then
		return nil, nil, nil
	end
	local first = node[1]
	local second = node[2]
	local ratio = if type(node.ratio) == "number" then node.ratio else nil
	if type(first) == "table" and first.pane == pane and type(second) == "table" and type(second.pane) == "number" then
		return second.pane, (if node.split == "down" then "up" else "left"), ratio
	end
	if type(second) == "table" and second.pane == pane and type(first) == "table" and type(first.pane) == "number" then
		return first.pane, (if node.split == "down" then "down" else "right"), ratio
	end
	local t1, d1, r1 = findLeafSibling(first, pane)
	if t1 then
		return t1, d1, r1
	end
	return findLeafSibling(second, pane)
end

local function findPairSplitId(node: any, a: number, b: number): number?
	if type(node) ~= "table" or type(node.pane) == "number" then
		return nil
	end
	local first = node[1]
	local second = node[2]
	local p1 = if type(first) == "table" then first.pane else nil
	local p2 = if type(second) == "table" then second.pane else nil
	if (p1 == a and p2 == b) or (p1 == b and p2 == a) then
		return if type(node.id) == "number" then node.id else nil
	end
	return findPairSplitId(first, a, b) or findPairSplitId(second, a, b)
end

local function captureOrigin(cx: any, tab: number?, tree: any, pane: number): OriginSplit?
	if not tab or not tree or not tree.root then
		return nil
	end
	local target, dir, ratio = findLeafSibling(tree.root, pane)
	if target and dir then
		return { tab = tab, target = target, dir = dir, ratio = ratio, snap = nil }
	end
	return { tab = tab, target = nil, dir = nil, ratio = nil, snap = cx.layout:snapshot() }
end

local function dockManaged(cx: any, pane: number, revealFocus: boolean)
	local origin = activeOrigin
	clearFloat()
	local info = cx.session:pane(pane)
	if not info or not info.floating then
		return
	end
	if origin and origin.target and origin.dir then
		local targetInfo = cx.session:pane(origin.target)
		local targetTab = if targetInfo and type(targetInfo.tab) == "number"
			then targetInfo.tab
			else cx.session:tab_of(origin.target)
		if targetInfo and not targetInfo.floating and targetTab == origin.tab then
			local ok = cx.layout:dock(pane, origin.target, origin.dir, { focus = revealFocus })
			if ok then
				if origin.ratio and math.abs(origin.ratio - 0.5) > 0.005 then
					local lay = cx.session:layout(origin.tab)
					local splitId = if lay and lay.root then findPairSplitId(lay.root, pane, origin.target) else nil
					if splitId then
						cx.layout:set_ratio(origin.tab, splitId, origin.ratio)
					end
				end
				return
			end
		end
	elseif origin and origin.snap then
		local cur = cx.session:focused()
		local ok = cx.layout:restore(origin.snap)
		if ok then
			if not revealFocus and cur and cur ~= pane then
				cx.layout:focus(cur)
			end
			return
		end
	end
	cx.layout:dock(pane, nil, nil, { focus = revealFocus })
end

tern.on("focus", function(ev: any, cx: any)
	local current = activeFloat
	if current == nil then
		return
	end
	local actual = cx.session:focused()
	local focused = if type(ev) == "table" and type(ev.pane) == "number" then ev.pane else actual
	if actual == current or focused == current then
		armed = true
		if armTimer then
			pcall(function()
				armTimer:cancel()
			end)
			armTimer = nil
		end
		return
	end
	if armed then
		dockManaged(cx, current, false)
	end
end)

tern.on("pane_closed", function(ev: any, _cx: any)
	if activeFloat ~= nil and type(ev) == "table" and ev.pane == activeFloat then
		clearFloat()
	end
end)

tern.on("float_moved", function(ev: any, _cx: any)
	if activeFloat ~= nil and type(ev) == "table" and ev.pane == activeFloat and ev.docked ~= nil then
		clearFloat()
	end
end)

tern.on("unload", function(_cx: any)
	clearFloat()
end)

tern.command({
	id = "toggle",
	title = "居中 90% 悬浮／放回原分屏",
	run = function(cx)
		local pane = cx.session:focused()
		if not pane then
			return
		end
		local info = cx.session:pane(pane)
		if activeFloat == pane then
			dockManaged(cx, pane, true)
			return
		end
		if info and info.floating then
			clearFloat()
			cx.layout:dock(pane, nil, nil, { focus = true })
			return
		end
		if activeFloat ~= nil then
			dockManaged(cx, activeFloat, false)
		end

		local tab = if info and type(info.tab) == "number" then info.tab else cx.session:tab_of(pane)
		local tree = if tab then cx.session:layout(tab) else nil
		if tree and countTiledLeaves(tree.root) < 2 then
			cx:toast("info", "当前标签页只有一个窗格", "需要先分屏（至少 2 个窗格）才能悬浮当前窗格")
			return
		end

		local origin = captureOrigin(cx, tab, tree, pane)
		armed = false
		local ok, err = cx.layout:float(pane, nil, "br", { focus = true, size = { 0.9, 0.9 } })
		if not ok then
			clearFloat()
			cx:toast("error", "无法悬浮当前窗格", tostring(err or "当前窗格不支持悬浮"))
			return
		end
		activeFloat = pane
		activeOrigin = origin
		cx.layout:focus(pane)
		armTimer = tern.timer(400, function(tcx)
			armTimer = nil
			if activeFloat ~= pane then
				return
			end
			local actual = if tcx then tcx.session:focused() else pane
			if actual ~= nil and actual ~= pane then
				dockManaged(tcx, pane, false)
			else
				armed = true
			end
		end)
	end,
})
