-- Extract session resume commands, URLs/links, and file paths from terminal lines.
-- Compatible with both Tern's Luau VM and LuaJIT for unit tests.

local Extract = {}

local SCHEMES = {
	http = true,
	https = true,
	ssh = true,
	file = true,
	ws = true,
	wss = true,
	ftp = true,
}

local ROOT_DIRS = {
	tmp = true,
	etc = true,
	var = true,
	opt = true,
	usr = true,
	bin = true,
	sbin = true,
	dev = true,
	proc = true,
	sys = true,
	home = true,
	Users = true,
	Library = true,
	Applications = true,
	System = true,
	Volumes = true,
	private = true,
	nix = true,
	run = true,
	mnt = true,
	srv = true,
	root = true,
}

local REPO_DIRS = {
	src = true,
	lib = true,
	crates = true,
	tests = true,
	test = true,
	packages = true,
	apps = true,
	bin = true,
	scripts = true,
	docs = true,
	config = true,
	include = true,
	cmd = true,
	pkg = true,
	internal = true,
	dist = true,
	build = true,
	target = true,
	out = true,
}

local EXTENSIONS = {
	py = true, luau = true, lua = true, rs = true, ts = true, tsx = true,
	js = true, jsx = true, mjs = true, cjs = true, json = true, jsonl = true,
	toml = true, yaml = true, yml = true, md = true, txt = true, log = true,
	sh = true, bash = true, zsh = true, fish = true, c = true, cc = true,
	cpp = true, cxx = true, h = true, hpp = true, cu = true, cuh = true,
	sv = true, svh = true, v = true, vh = true, rdl = true, sql = true,
	db = true, sqlite = true, html = true, css = true, scss = true, xml = true,
	svg = true, png = true, jpg = true, jpeg = true, gif = true, webp = true,
	pdf = true, zip = true, tar = true, gz = true, tgz = true, xz = true,
	zst = true, deb = true, rpm = true, dmg = true, pkg = true, pcap = true,
	pklg = true, conf = true, ini = true, cfg = true, lock = true, patch = true,
	diff = true, proto = true, graphql = true, go = true, java = true,
	kt = true, swift = true, rb = true, pl = true, pm = true, zig = true,
	cmake = true, mk = true,
}

-- Extensions that also appear as domain TLDs: standalone filenames (without '/')
-- with these extensions must have only one dot (e.g. `run.sh`, not `example.com`).
local TLD_EXTENSIONS = {
	sh = true, rs = true, py = true, md = true, pl = true, js = true, ts = true,
	cc = true, zip = true, dev = true,
}

local DOTFILES = {
	[".zshrc"] = true,
	[".zprofile"] = true,
	[".zshenv"] = true,
	[".bashrc"] = true,
	[".bash_profile"] = true,
	[".gitconfig"] = true,
	[".gitignore"] = true,
	[".env"] = true,
}

local RESUME_SPECS = {
	{ pat = "()pi%s+%-%-session([=%s]+)", prefix = "pi --session " },
	{ pat = "()claude%s+%-%-resume([=%s]+)", prefix = "claude --resume " },
	{ pat = "()codex%s+resume([=%s]+)", prefix = "codex resume " },
	{ pat = "()codex%s+%-%-resume([=%s]+)", prefix = "codex resume " },
}

local function count_char(s, ch)
	local n = 0
	local b = string.byte(ch, 1)
	for i = 1, #s do
		if string.byte(s, i) == b then
			n = n + 1
		end
	end
	return n
end

local function overlaps(spans, s, e)
	for _, span in ipairs(spans) do
		if s <= span.e and e >= span.s then
			return true
		end
	end
	return false
end

local function trim_url(url)
	while #url > 0 do
		local last = string.sub(url, -1)
		if string.find(last, "^[.,;:!'%?]$") then
			if last == "?" and string.find(url, "?", 1, true) < #url then
				break
			end
			url = string.sub(url, 1, -2)
		elseif last == ")" and count_char(url, "(") < count_char(url, ")") then
			url = string.sub(url, 1, -2)
		elseif last == "]" and count_char(url, "[") < count_char(url, "]") then
			url = string.sub(url, 1, -2)
		elseif last == "}" and count_char(url, "{") < count_char(url, "}") then
			url = string.sub(url, 1, -2)
		else
			break
		end
	end
	return url
end

local function scan_resumes(line, spans, out)
	for _, spec in ipairs(RESUME_SPECS) do
		local init = 1
		while init <= #line do
			local s, sep, after = string.match(line, spec.pat .. "()", init)
			if not s then
				break
			end
			local prev = if_or(s > 1, string.sub(line, s - 1, s - 1), "")
			local bin_prefix = s > 4 and string.sub(line, s - 4, s - 1) == "bin/"
			if prev == "" or bin_prefix or not string.find(prev, "^[%w_%-./]$") then
				local first = string.sub(line, after, after)
				local arg, arg_e
				if first == '"' or first == "'" then
					local _, qe = string.find(line, "^" .. first .. "[^" .. first .. "\r\n]+" .. first, after)
					if qe then
						arg = string.sub(line, after, qe)
						arg_e = qe
					end
				else
					local _, te = string.find(line, "^[%w_~./][%w_%-./:~+@]*", after)
					if te then
						local token = string.sub(line, after, te)
						token = string.gsub(token, "[.,;:!?)%]}]+$", "")
						if #token >= 2 and not string.find(token, "^%-") and string.find(token, "[%d_%-./]") then
							arg = token
							arg_e = after + #token - 1
						end
					end
				end
				if arg and arg_e and not overlaps(spans, s, arg_e) then
					local item = { s = s, e = arg_e, value = spec.prefix .. arg, kind = "resume" }
					table.insert(spans, item)
					table.insert(out, item)
					init = arg_e + 1
				else
					init = after
				end
			else
				init = after
			end
		end
	end
end

-- Helper so we don't rely on Luau-only `if a then b else c` in LuaJIT tests.
function if_or(cond, a, b)
	if cond then
		return a
	end
	return b
end

local function scan_links(line, spans, out)
	local init = 1
	while init <= #line do
		local s, e, scheme = string.find(line, "([%a][%w+.-]*)://", init)
		if not s then
			break
		end
		local lower = string.lower(scheme)
		local prev = if_or(s > 1, string.sub(line, s - 1, s - 1), "")
		if SCHEMES[lower] and (prev == "" or not string.find(prev, "^[%w_]$")) then
			local cur = e + 1
			while cur <= #line do
				local b = string.byte(line, cur)
				-- Printable ASCII 0x21..0x7E excluding < > " ' `
				if b < 33 or b > 126 or b == 34 or b == 39 or b == 60 or b == 62 or b == 96 then
					break
				end
				cur = cur + 1
			end
			local raw_url = string.sub(line, s, cur - 1)
			local url = trim_url(raw_url)
			local url_e = s + #url - 1
			local rest = string.sub(url, #scheme + 4)
			if #rest >= 2 and string.find(rest, "^[%w%[/~.]") and not overlaps(spans, s, url_e) then
				local item = { s = s, e = url_e, value = url, kind = "link" }
				table.insert(spans, item)
				table.insert(out, item)
			end
			init = cur
		else
			init = e + 1
		end
	end
end

local function has_known_extension(base)
	local name, ext = string.match(base, "([^/]+)%.([%a][%w]*)$")
	if not name or not ext then
		return false, nil
	end
	local lower = string.lower(ext)
	return EXTENSIONS[lower] == true, lower
end

local function valid_relative_slashes(base)
	local slashes = 0
	for part in string.gmatch(base, "[^/]+") do
		if string.find(part, "^%d+$") or not string.find(part, "^[%w_.@~]") then
			return false, 0
		end
		slashes = slashes + 1
	end
	return slashes >= 2, slashes - 1
end

local function parse_path_candidate(raw)
	-- Reject ellipsized/truncated paths like `/home/work/project/...` or `claude-...`
	-- before stripping trailing punctuation, so they never turn into a parent directory.
	if string.find(raw, "...", 1, true) then
		return nil
	end
	-- Trim a single trailing sentence punctuation mark.
	raw = string.gsub(raw, "[.,;:]$", "")
	raw = string.gsub(raw, "^[:+]+", "")
	if #raw < 2 or string.find(raw, "^%-") or string.find(raw, "%.%.$") then
		return nil
	end
	-- If `prefix:path` where `prefix` has no '/' and `path` has '/', take `path`
	-- (e.g. `pi-background-tasks@latest:dist/extensions/foo.js` or `host:/path/to/file`).
	local prefix, after_prefix = string.match(raw, "^([^/:]+):(.+)$")
	if prefix and after_prefix and prefix ~= "~" and prefix ~= "." and prefix ~= ".." then
		if string.find(after_prefix, "/", 1, true) then
			raw = after_prefix
		end
	end

	-- Separate `base` and optional `:line[:col]` suffix.
	local base = raw
	local suffix = ""
	local colon = string.find(raw, ":", 1, true)
	if colon then
		base = string.sub(raw, 1, colon - 1)
		local rest = string.sub(raw, colon + 1)
		local l, c = string.match(rest, "^(%d+):(%d+)$")
		if not l then
			l, c = string.match(rest, "^(%d+):(%d+):.*$")
		end
		if l and c then
			suffix = ":" .. l .. ":" .. c
		else
			local l1 = string.match(rest, "^(%d+)$") or string.match(rest, "^(%d+):.*$")
			if l1 then
				suffix = ":" .. l1
			end
		end
	end

	-- Strip trailing `/` or `.` from `base`.
	base = string.gsub(base, "[/.]+$", "")
	if #base < 2 or not string.find(base, "[%a]") then
		return nil
	end
	if string.find(base, "//", 1, true) or string.find(base, "...", 1, true) then
		return nil
	end
	-- `~` is only valid at index 1 as `~/...`.
	local tilde = string.find(base, "~", 1, true)
	if tilde and (tilde ~= 1 or string.sub(base, 2, 2) ~= "/") then
		return nil
	end

	-- 1. Explicit prefix: `/`, `~/`, `./`, `../`
	if string.find(base, "^~/") or string.find(base, "^%.?%./") then
		if not string.find(base, "[%w_]") then
			return nil
		end
		return base .. suffix
	end
	if string.sub(base, 1, 1) == "/" then
		local first_seg, more = string.match(base, "^/([^/]+)(/.*)$")
		if first_seg and more then
			if string.find(first_seg, "^%d+$") then
				return nil
			end
			return base .. suffix
		end
		local single = string.match(base, "^/([%w_%-.]+)$")
		if single and (ROOT_DIRS[single] or has_known_extension(base)) then
			return base .. suffix
		end
		return nil
	end

	-- 2. Relative path containing `/`
	if string.find(base, "/", 1, true) then
		local ok, slash_count = valid_relative_slashes(base)
		if not ok then
			return nil
		end
		local has_ext = has_known_extension(base)
		local first_dir = string.match(base, "^([^/]+)/")
		if has_ext or string.sub(base, 1, 1) == "." or (first_dir and REPO_DIRS[first_dir] and slash_count >= 1) then
			return base .. suffix
		end
		return nil
	end

	-- 3. Standalone filename (no `/`)
	if DOTFILES[base] then
		return base .. suffix
	end
	if string.sub(base, 1, 1) == "." or string.find(base, "@", 1, true) then
		return nil
	end
	local has_ext, ext = has_known_extension(base)
	if not has_ext then
		return nil
	end
	if TLD_EXTENSIONS[ext] and count_char(base, ".") > 1 then
		return nil
	end
	-- Reject version strings like `v1.2.3.txt` or numeric prefixes.
	local stem = string.match(base, "^(.+)%.[%a][%w]*$")
	if not stem or not string.find(stem, "[%a]") or string.find(stem, "^v?%d+[.%d]*$") then
		return nil
	end
	return base .. suffix
end

local function scan_paths(line, spans, out)
	local init = 1
	while init <= #line do
		local s, e = string.find(line, "[%w_%-./~+@:]+", init)
		if not s then
			break
		end
		if not overlaps(spans, s, e) then
			-- Skip tokens immediately followed by UTF-8 ellipsis `…` (\226\128\166).
			if string.sub(line, e + 1, e + 3) ~= "\226\128\166" then
				local raw = string.sub(line, s, e)
				local parsed = parse_path_candidate(raw)
				if parsed then
					local item = { s = s, e = e, value = parsed, kind = "path" }
					table.insert(spans, item)
					table.insert(out, item)
				end
			end
		end
		init = e + 1
	end
end

-- Terminal cell width following Kitty / Unicode East Asian Width rules:
-- 0 for controls, combining marks, format/ZWJ and variation selectors;
-- 2 for East Asian wide/fullwidth and emoji presentation;
-- 1 for everything else (including Box Drawing, Powerline & Nerd Font PUA U+E000..U+F8FF and U+F0000..U+FFFFD).
local function cp_width(cp)
	if cp < 0x20 or (cp >= 0x7F and cp < 0xA0) then
		return 0
	end
	if cp < 0x300 then
		if cp == 0xAD then
			return 0
		end
		return 1
	end
	-- Combining marks, format chars, variation selectors
	if (cp >= 0x0300 and cp <= 0x036F)
		or (cp >= 0x1160 and cp <= 0x11FF)
		or (cp >= 0x1AB0 and cp <= 0x1AFF)
		or (cp >= 0x1DC0 and cp <= 0x1DFF)
		or (cp >= 0x200B and cp <= 0x200F)
		or (cp >= 0x202A and cp <= 0x202E)
		or (cp >= 0x2060 and cp <= 0x206F)
		or (cp >= 0x20D0 and cp <= 0x20FF)
		or (cp >= 0xFE00 and cp <= 0xFE0F)
		or (cp >= 0xFE20 and cp <= 0xFE2F)
		or cp == 0xFEFF
		or (cp >= 0xE0100 and cp <= 0xE01EF)
	then
		return 0
	end
	-- East Asian Wide / Fullwidth
	if (cp >= 0x1100 and cp <= 0x115F)
		or cp == 0x2329 or cp == 0x232A
		or (cp >= 0x2E80 and cp <= 0x303E)
		or (cp >= 0x3040 and cp <= 0xA4CF)
		or (cp >= 0xA960 and cp <= 0xA97F)
		or (cp >= 0xAC00 and cp <= 0xD7A3)
		or (cp >= 0xF900 and cp <= 0xFAFF)
		or (cp >= 0xFE10 and cp <= 0xFE19)
		or (cp >= 0xFE30 and cp <= 0xFE6F)
		or (cp >= 0xFF01 and cp <= 0xFF60)
		or (cp >= 0xFFE0 and cp <= 0xFFE6)
		or (cp >= 0x20000 and cp <= 0x3FFFD)
	then
		return 2
	end
	-- Emoji presentation & Regional Indicators (explicitly excludes PUA U+E000..U+F8FF & U+F0000..U+10FFFF)
	if (cp >= 0x1F1E6 and cp <= 0x1F1FF)
		or (cp >= 0x1F300 and cp <= 0x1FAFF)
		or cp == 0x231A or cp == 0x231B
		or (cp >= 0x23E9 and cp <= 0x23EC)
		or cp == 0x23F0 or cp == 0x23F3
		or cp == 0x25FD or cp == 0x25FE
		or cp == 0x2614 or cp == 0x2615
		or (cp >= 0x2648 and cp <= 0x2653)
		or cp == 0x267F or cp == 0x2693 or cp == 0x26A1
		or cp == 0x26AA or cp == 0x26AB
		or cp == 0x26BD or cp == 0x26BE
		or cp == 0x26C4 or cp == 0x26C5
		or cp == 0x26CE or cp == 0x26D4 or cp == 0x26EA
		or cp == 0x26F2 or cp == 0x26F3 or cp == 0x26F5 or cp == 0x26FA or cp == 0x26FD
		or cp == 0x2705 or cp == 0x270A or cp == 0x270B or cp == 0x2728
		or cp == 0x274C or cp == 0x274E
		or (cp >= 0x2753 and cp <= 0x2755) or cp == 0x2757
		or (cp >= 0x2795 and cp <= 0x2797)
		or cp == 0x27B0 or cp == 0x27BF
		or cp == 0x2B1B or cp == 0x2B1C or cp == 0x2B50 or cp == 0x2B55
	then
		return 2
	end
	return 1
end

local function decode_utf8(s, i)
	local b = string.byte(s, i)
	if not b then
		return 0, i + 1
	end
	if b < 0x80 then
		return b, i + 1
	elseif b >= 0xC0 and b < 0xE0 then
		local b2 = string.byte(s, i + 1) or 0x80
		return (b - 0xC0) * 64 + (b2 - 0x80), i + 2
	elseif b >= 0xE0 and b < 0xF0 then
		local b2 = string.byte(s, i + 1) or 0x80
		local b3 = string.byte(s, i + 2) or 0x80
		return (b - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80), i + 3
	elseif b >= 0xF0 and b < 0xF8 then
		local b2 = string.byte(s, i + 1) or 0x80
		local b3 = string.byte(s, i + 2) or 0x80
		local b4 = string.byte(s, i + 3) or 0x80
		return (b - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80), i + 4
	end
	return 0, i + 1
end

function Extract.display_width(s, end_byte)
	local limit = end_byte or #s
	if limit > #s then
		limit = #s
	end
	local width = 0
	local last_w = 0
	local i = 1
	while i <= limit do
		local cp, next_i = decode_utf8(s, i)
		if cp == 0xFE0F and last_w == 1 then
			width = width + 1
			last_w = 2
		elseif cp == 0xFE0E and last_w == 2 then
			width = width - 1
			last_w = 1
		else
			local w = cp_width(cp)
			width = width + w
			if w > 0 then
				last_w = w
			end
		end
		i = next_i
	end
	return width
end

-- Simulates terminal line wrapping for `line` at `cols`, returning total visual
-- rows consumed and a function/lookup for `(row_offset, col)` at a byte offset.
local function wrap_position(line, end_byte, cols)
	local limit = end_byte or #line
	if limit > #line then
		limit = #line
	end
	local row = 0
	local col = 0
	local last_w = 0
	local i = 1
	while i <= limit do
		local cp, next_i = decode_utf8(line, i)
		local w
		if cp == 0xFE0F and last_w == 1 then
			w = 1
			last_w = 2
		elseif cp == 0xFE0E and last_w == 2 then
			if col > 0 then
				col = col - 1
			end
			w = 0
			last_w = 1
		else
			w = cp_width(cp)
			if w > 0 then
				last_w = w
			end
		end
		if w > 0 then
			if cols and cols > 0 then
				if col + w > cols then
					row = row + 1
					col = w
				else
					col = col + w
				end
			else
				col = col + w
			end
		end
		i = next_i
	end
	return row, col
end

-- Home-row-first Kitty/Vimium hint alphabet (26 lowercase ASCII letters).
local HINT_ALPHABET = "asdfghjklqwertyuiopzxcvbnm"

-- Generates `count` prefix-free lowercase hint labels.
function Extract.assign_labels(count)
	local labels = {}
	if not count or count <= 0 then
		return labels
	end
	local n = #HINT_ALPHABET
	if count <= n then
		for i = 1, count do
			labels[i] = string.sub(HINT_ALPHABET, i, i)
		end
		return labels
	end

	-- Reserve `k` letters from the tail of the alphabet as 2-letter prefixes so
	-- `(n - k) + k * n >= count`, guaranteeing no label is a prefix of another.
	local k = math.ceil((count - n) / (n - 1))
	if k > n then
		k = n
	end
	local singles = n - k
	for i = 1, singles do
		labels[#labels + 1] = string.sub(HINT_ALPHABET, i, i)
		if #labels >= count then
			return labels
		end
	end
	for p = singles + 1, n do
		local first = string.sub(HINT_ALPHABET, p, p)
		for j = 1, n do
			labels[#labels + 1] = first .. string.sub(HINT_ALPHABET, j, j)
			if #labels >= count then
				return labels
			end
		end
	end
	-- For > n*n items, extend with 3-letter codes under the final prefix.
	local extra_idx = 1
	while #labels < count do
		local a = math.floor((extra_idx - 1) / n) % n + 1
		local b = ((extra_idx - 1) % n) + 1
		labels[#labels + 1] = string.sub(HINT_ALPHABET, n, n)
			.. string.sub(HINT_ALPHABET, a, a)
			.. string.sub(HINT_ALPHABET, b, b)
		extra_idx = extra_idx + 1
	end
	return labels
end

function Extract.from_line(line)
	local spans = {}
	local out = {}
	scan_resumes(line, spans, out)
	scan_links(line, spans, out)
	scan_paths(line, spans, out)
	table.sort(out, function(a, b)
		return a.s < b.s
	end)
	return out
end

-- Scans lines from bottom (most recent) to top, deduplicating by exact value.
function Extract.from_lines(lines)
	local seen = {}
	local items = {}
	for i = #lines, 1, -1 do
		local line = lines[i]
		if type(line) == "string" and #line > 0 then
			local matches = Extract.from_line(line)
			for _, m in ipairs(matches) do
				if not seen[m.value] then
					seen[m.value] = true
					local col = (m.s > 1) and Extract.display_width(line, m.s - 1) or 0
					local len = Extract.display_width(m.value)
					table.insert(items, { value = m.value, kind = m.kind, line = i, col = col, len = len })
				end
			end
		end
	end
	return items
end

-- Like from_lines, but tracks 0-based visual `(row, col)` accounting for terminal wrapping at `cols`.
function Extract.from_screen(lines, cols)
	local row_starts = {}
	local cur_row = 0
	for i = 1, #lines do
		row_starts[i] = cur_row
		local line = lines[i]
		if type(line) == "string" and #line > 0 and type(cols) == "number" and cols > 0 then
			local end_row = wrap_position(line, #line, cols)
			cur_row = cur_row + end_row + 1
		else
			cur_row = cur_row + 1
		end
	end

	local seen = {}
	local items = {}
	for i = #lines, 1, -1 do
		local line = lines[i]
		if type(line) == "string" and #line > 0 then
			local matches = Extract.from_line(line)
			for _, m in ipairs(matches) do
				if not seen[m.value] then
					seen[m.value] = true
					local row_off, col = 0, 0
					if m.s > 1 then
						row_off, col = wrap_position(line, m.s - 1, cols)
						if type(cols) == "number" and cols > 0 and col >= cols then
							row_off = row_off + 1
							col = 0
						end
					end
					local len = Extract.display_width(m.value)
					table.insert(items, {
						value = m.value,
						kind = m.kind,
						line = i,
						row = row_starts[i] + row_off,
						col = col,
						len = len,
					})
				end
			end
		end
	end
	return items
end

function Extract.from_text(text)
	local lines = {}
	for line in string.gmatch(text .. "\n", "([^\r\n]*)\r?\n") do
		table.insert(lines, line)
	end
	return Extract.from_lines(lines)
end

return Extract
