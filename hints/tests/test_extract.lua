local dir = debug.getinfo(1, "S").source:sub(2):match("^(.*)/tests/") or "."
local Extract = dofile(dir .. "/extract.luau")

local function assert_eq(actual, expected, msg)
	if actual ~= expected then
		error(string.format("%s: expected %q, got %q", msg or "assert_eq", tostring(expected), tostring(actual)), 2)
	end
end

local function values(items, kind)
	local out = {}
	for _, item in ipairs(items) do
		if not kind or item.kind == kind then
			table.insert(out, item.value)
		end
	end
	return out
end

local function assert_list(actual, expected, msg)
	assert_eq(#actual, #expected, (msg or "list") .. " length (" .. table.concat(actual, ", ") .. ")")
	for i = 1, #expected do
		assert_eq(actual[i], expected[i], (msg or "list") .. "[" .. i .. "]")
	end
end

-- 1. Session resume commands: pi --session, claude --resume, codex resume
do
	local text = table.concat({
		"To continue: pi --session 01a0a0de-5e40-766e-a1de-10e4b3fc10d9.",
		"Or run `claude --resume 9376bfb9-cd8f-4140-a621-6851927f390e`",
		'Named session: claude --resume "FD cov"',
		"Path session: ~/.pi/agent/bin/pi --session=/tmp/pi-e2e/session.jsonl --no-mcp",
		"Codex: codex resume 0196a1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b)",
		"Ignore prose: pi --session/claude --resume/codex resume and --resume=<value> or from-claude --resume foo",
	}, "\n")
	local got = values(Extract.from_text(text), "resume")
	assert_list(got, {
		"codex resume 0196a1b2-3c4d-7e8f-9a0b-1c2d3e4f5a6b",
		"pi --session /tmp/pi-e2e/session.jsonl",
		'claude --resume "FD cov"',
		"claude --resume 9376bfb9-cd8f-4140-a621-6851927f390e",
		"pi --session 01a0a0de-5e40-766e-a1de-10e4b3fc10d9",
	}, "resume extraction")
end

-- 2. Links / URLs with balanced parens, markdown, CJK punctuation, and no path double-extraction
do
	local text = table.concat({
		"See [docs](https://example.com/docs/guide?x=1&y=2)，以及 (http://127.0.0.1:8376/health).",
		"Wiki: https://en.wikipedia.org/wiki/Rust_(programming_language))",
		"Remote: ssh://build-box/home/user/.config/tern/settings.json;",
	}, "\n")
	local all = Extract.from_text(text)
	assert_list(values(all, "link"), {
		"ssh://build-box/home/user/.config/tern/settings.json",
		"https://en.wikipedia.org/wiki/Rust_(programming_language)",
		"https://example.com/docs/guide?x=1&y=2",
		"http://127.0.0.1:8376/health",
	}, "link extraction")
	-- URL internals must not be re-extracted as paths.
	assert_list(values(all, "path"), {}, "no duplicate path inside link")
end

-- 3. Paths and false-positive rejection (slash commands, fractions, model names, domains)
do
	local text = table.concat({
		"[Context]",
		"  .pi/agent/AGENTS.md",
		"[Prompts]",
		"  /council, /gather-context-and-clarify, /parallel-cleanup, /review-loop",
		"[Extensions]",
		"  @juicesharp/rpiv-todo, branch-minimap.ts, pi-background-tasks@latest:dist/extensions/background-tasks.js,",
		"  pi-intercom@0.18.1, pi-subagents:bundle",
		"Model: vendor/model-a · vendor/model-b",
		"Table: 37/40 | 40/40 | 30/578 | 1/0 | F4b/F6 | ctrl+c/ctrl+d | example.com | 10.0.0.9:8376 | /home/work/project/... | /home/work/project/.tmp/claude-... | /Users/example/src…",
		"Grep: src/tern-connection-status/window.luau:437:10:local state = 1 and tunnel.py:54:process",
		"Dirs: ~/Library/Logs/Tern/tern.log, ./scripts/run.sh, /home/work/project/module/src/core, hindsight-research/pilot-step2-results.md。",
	}, "\n")
	local got = values(Extract.from_text(text), "path")
	assert_list(got, {
		"~/Library/Logs/Tern/tern.log",
		"./scripts/run.sh",
		"/home/work/project/module/src/core",
		"hindsight-research/pilot-step2-results.md",
		"src/tern-connection-status/window.luau:437:10",
		"tunnel.py:54",
		"branch-minimap.ts",
		"dist/extensions/background-tasks.js",
		".pi/agent/AGENTS.md",
	}, "path extraction")
end

-- 4. Display width & screen coordinate extraction (with CJK wide chars and wrapping)
do
	assert_eq(Extract.display_width("hello"), 5, "ascii width")
	assert_eq(Extract.display_width("中文ab"), 6, "cjk+ascii width")
	local lines = {
		"普通行",
		"链接: https://github.com/stencil-hq/tern",
		"File: /Users/example/src/oh-my-tern/hints/window.luau:42",
	}
	local screen = Extract.from_screen(lines, 80)
	assert_eq(#screen, 2, "screen match count")
	-- Bottom-to-top: path on row 2, link on row 1
	assert_eq(screen[1].kind, "path", "first match is bottom path")
	assert_eq(screen[1].row, 2, "path visual row")
	assert_eq(screen[1].col, 6, "path visual col after 'File: '")
	assert_eq(screen[2].kind, "link", "second match is link")
	assert_eq(screen[2].row, 1, "link visual row")
	assert_eq(screen[2].col, 6, "link visual col after '链接: ' (2*2 + 2)")

	-- Wrapping: first line of 25 chars wraps to 2 visual rows at cols=20
	local wrapped = Extract.from_screen({
		string.rep("x", 25),
		"see https://example.com/a",
	}, 20)
	assert_eq(#wrapped, 1, "wrapped match count")
	assert_eq(wrapped[1].row, 2, "line 2 starts on visual row 2 after wrapped line 1")
	assert_eq(wrapped[1].col, 4, "col after 'see '")
	-- Powerline / Nerd Font PUA glyphs (U+E0B4, U+E0B6, U+F0000) are 1 cell wide, never triggering phantom wraps
	local p_left = "\238\130\182"  -- U+E0B6 
	local p_right = "\238\130\180" -- U+E0B4 
	local nf_v3 = "\243\176\137\139" -- U+F024B 󰉋 (4-byte PUA)
	assert_eq(Extract.display_width(p_left .. p_right .. nf_v3), 3, "PUA/NerdFont glyphs width 1")
	-- Exact 119-column Powerline prompt (reproduces real prompt layout)
	local p1 = "┌ @dev " .. string.rep("─", 47) .. p_left .. " 284h07m " .. p_right .. p_left .. " 23:33 " .. p_right .. p_left .. " /home/workspace/project_1/module/src/core " .. p_right
	assert_eq(Extract.display_width(p1), 119, "full-width powerline prompt exact cols")
	local p2 = "┌ @dev " .. string.rep("─", 58) .. p_left .. " 23:33 " .. p_right .. p_left .. " /home/workspace/project_1/module/src/core " .. p_right
	assert_eq(Extract.display_width(p2), 119, "second powerline prompt exact cols")
	local real_screen = Extract.from_screen({
		"vim '/home/workspace/project_1/module/src/core/components/engine/v5.0/sim/renderer/pipeline/buffer/APP_RENDER_BUF_h_snap.vx'",
		p1,
		"╰λ /h/w/p/m/s/c/components/5.0/sim/renderer/pipeline/APP_RENDER_BUF_x_dist.vx",
		p1,
		"╰λ",
		"buildLogDir src     ci.yml",
		p2,
		"╰λ",
	}, 119)
	-- Row 0-1: vim (2 rows), Row 2: p1, Row 3: /h/w/...vx, Row 4: p1, Row 5: ╰λ, Row 6: ci.yml, Row 7: p2
	assert_eq(#real_screen, 4, "4 unique matches on powerline screen")
	assert_eq(real_screen[1].value, "/home/workspace/project_1/module/src/core")
	assert_eq(real_screen[1].row, 7, "prompt path on exact row 7 (zero phantom wrap drift)")
	assert_eq(real_screen[1].col, 76, "prompt path exact col after 3 powerline caps")
	assert_eq(real_screen[2].value, "ci.yml")
	assert_eq(real_screen[2].row, 6, "ci.yml on exact row 6")
	assert_eq(real_screen[2].col, 20, "ci.yml exact col 20")
	assert_eq(real_screen[3].value, "/h/w/p/m/s/c/components/5.0/sim/renderer/pipeline/APP_RENDER_BUF_x_dist.vx")
	assert_eq(real_screen[3].row, 3, "shortened path on exact row 3")
	assert_eq(real_screen[3].col, 3, "shortened path col 3 after '╰λ '")
	assert_eq(real_screen[4].row, 0, "wrapped vim path starts at row 0")
	assert_eq(real_screen[4].col, 5, "wrapped vim path starts at col 5")
end

-- 5. Prefix-free home-row hint labels
do
	for _, n in ipairs({ 1, 5, 26, 27, 45, 100 }) do
		local labels = Extract.assign_labels(n)
		assert_eq(#labels, n, "label count for " .. n)
		local seen = {}
		for i = 1, #labels do
			local a = labels[i]
			assert(not seen[a], "duplicate label " .. a)
			seen[a] = true
			for j = 1, #labels do
				if i ~= j then
					local b = labels[j]
					assert(string.sub(b, 1, #a) ~= a, string.format("prefix collision: %q is prefix of %q (n=%d)", a, b, n))
				end
			end
		end
	end
	local five = Extract.assign_labels(5)
	assert_list(five, { "a", "s", "d", "f", "g" }, "home-row first 5 labels")
end

print("ALL TESTS PASSED")
