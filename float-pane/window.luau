--!strict
-- Toggle the focused split pane as a centered 90% × 90% floating pane.
-- Each tab keeps its own floating pane across tab/session/host switches;
-- moving focus to another pane within the same tab automatically docks it
-- back to its original split.

type OriginSplit = {
	tab: number,
	target: number?,
	dir: ("left" | "right" | "up" | "down")?,
	ratio: number?,
	snap: any?,
}

type ManagedFloat = {
	pane: number,
	tab: number,
	origin: OriginSplit?,
	armed: boolean,
	armTimer: any,
}

local managedByTab: { [number]: ManagedFloat } = {}
local tabByPane: { [number]: number } = {}

local function cancelTimer(entry: ManagedFloat)
	if entry.armTimer then
		pcall(function()
			entry.armTimer:cancel()
		end)
		entry.armTimer = nil
	end
end

local function clearPane(pane: number)
	local tab = tabByPane[pane]
	if tab == nil then
		return
	end
	tabByPane[pane] = nil
	local entry = managedByTab[tab]
	if entry and entry.pane == pane then
		cancelTimer(entry)
		managedByTab[tab] = nil
	end
end

local function clearAll()
	for _, entry in managedByTab do
		cancelTimer(entry)
	end
	table.clear(managedByTab)
	table.clear(tabByPane)
end

local function hasOtherManaged(excludeTab: number): boolean
	for tab, _ in managedByTab do
		if tab ~= excludeTab then
			return true
		end
	end
	return false
end

local function paneTab(cx: any, pane: number?, info: any?): number?
	if not pane then
		return nil
	end
	local pi = info or cx.session:pane(pane)
	if pi and type(pi.tab) == "number" then
		return pi.tab
	end
	local tab = cx.session:tab_of(pane)
	return if type(tab) == "number" then tab else nil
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
	local tab = tabByPane[pane]
	local entry = if tab ~= nil then managedByTab[tab] else nil
	local origin = if entry and entry.pane == pane then entry.origin else nil
	clearPane(pane)
	local info = cx.session:pane(pane)
	if not info or not info.floating then
		return
	end
	if origin and origin.target and origin.dir then
		local targetInfo = cx.session:pane(origin.target)
		local targetTab = paneTab(cx, origin.target, targetInfo)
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
	elseif origin and origin.snap and not hasOtherManaged(origin.tab) then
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
	local actual = cx.session:focused()
	local focused = if type(ev) == "table" and type(ev.pane) == "number" then ev.pane else actual
	local targetPane = actual or focused
	if not targetPane then
		return
	end
	local tab = paneTab(cx, targetPane, nil)
	if tab == nil then
		return
	end
	local entry = managedByTab[tab]
	if not entry then
		return
	end
	if actual == entry.pane or focused == entry.pane then
		entry.armed = true
		cancelTimer(entry)
		return
	end
	if entry.armed then
		dockManaged(cx, entry.pane, false)
	end
end)

tern.on("pane_closed", function(ev: any, _cx: any)
	if type(ev) == "table" and type(ev.pane) == "number" then
		clearPane(ev.pane)
	end
end)

tern.on("float_moved", function(ev: any, _cx: any)
	if type(ev) == "table" and type(ev.pane) == "number" and ev.docked ~= nil then
		clearPane(ev.pane)
	end
end)

tern.on("unload", function(_cx: any)
	clearAll()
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
		if tabByPane[pane] ~= nil then
			dockManaged(cx, pane, true)
			return
		end
		if info and info.floating then
			cx.layout:dock(pane, nil, nil, { focus = true })
			return
		end

		local tab = paneTab(cx, pane, info)
		if tab ~= nil and managedByTab[tab] then
			dockManaged(cx, managedByTab[tab].pane, false)
		end

		local tree = if tab then cx.session:layout(tab) else nil
		if tree and countTiledLeaves(tree.root) < 2 then
			cx:toast("info", "当前标签页只有一个窗格", "需要先分屏（至少 2 个窗格）才能悬浮当前窗格")
			return
		end

		local origin = captureOrigin(cx, tab, tree, pane)
		local ok, err = cx.layout:float(pane, nil, "br", { focus = true, size = { 0.9, 0.9 } })
		if not ok then
			cx:toast("error", "无法悬浮当前窗格", tostring(err or "当前窗格不支持悬浮"))
			return
		end

		if tab ~= nil then
			local entry: ManagedFloat = {
				pane = pane,
				tab = tab,
				origin = origin,
				armed = false,
				armTimer = nil,
			}
			managedByTab[tab] = entry
			tabByPane[pane] = tab
			entry.armTimer = tern.timer(400, function(tcx)
				entry.armTimer = nil
				if managedByTab[tab] ~= entry then
					return
				end
				local actual = if tcx then tcx.session:focused() else pane
				local actualTab = if tcx and actual then paneTab(tcx, actual, nil) else tab
				if actual ~= nil and actual ~= pane and actualTab == tab then
					dockManaged(tcx, pane, false)
				else
					entry.armed = true
				end
			end)
		end

		cx.layout:focus(pane)
	end,
})
