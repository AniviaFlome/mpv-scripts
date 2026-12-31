local mp = require("mp")
local util = require("util")
local cache = require("cache")
local providers = require("providers")

local M = {}

local opts = nil
local tl = {
	entries = {},
	cur = 1,
	queue = {},
	head = 1,
	active = 0,
	inflight = {},
	quota_until = {},
	loading = false,
	loaded_sig = nil,
	gen = 0,
	ffmpeg_path = false,
	debounce = nil,
	raw_content = nil,
	raw_ext = nil,
	style = nil,
	style_gen = nil,
}

function M.init(o)
	opts = o
end

local function parse_timestamp(s)
	local h, m, rest = s:match("(%d+):(%d+):([%d.,]+)")
	if not h then
		m, rest = s:match("^(%d+):([%d.,]+)$")
		if not m then
			return nil
		end
		h = 0
	end
	local sec, frac = rest:match("^(%d+)[.,]?(%d*)$")
	if not sec then
		return nil
	end
	frac = frac or ""
	return (tonumber(h) or 0) * 3600
		+ (tonumber(m) or 0) * 60
		+ (tonumber(sec) or 0)
		+ (tonumber(frac) or 0) / (10 ^ #frac)
end

local function strip_bom(content)
	if type(content) == "string" and content:sub(1, 3) == "\239\187\191" then
		return content:sub(4)
	end
	return content
end

local function parse_ass_content(content)
	content = strip_bom(content)
	local entries = {}
	for line in content:gmatch("[^\r\n]+") do
		local start_s, tail = line:match("^Dialogue:%s*[^,]*,(%d+:%d%d:[%d.,]+),(.*)$")
		if start_s then
			for _ = 1, 7 do
				tail = tail:match("^[^,]*,(.*)$") or ""
			end
			entries[#entries + 1] = { start = parse_timestamp(start_s) or 0, text = util.clean_subtitle_text(tail) }
		end
	end
	return entries
end

local function parse_srt_content(content)
	content = strip_bom(content)
	local entries = {}
	local pending_start, buf = nil, {}
	local function flush()
		if pending_start and #buf > 0 then
			entries[#entries + 1] = { start = pending_start, text = util.clean_subtitle_text(table.concat(buf, " ")) }
		end
		pending_start, buf = nil, {}
	end
	for line in (content .. "\n"):gmatch("([^\r\n]*)\r?\n") do
		local start_s = line:match("(%d+:%d%d:[%d.,]+)%s*-->") or line:match("(%d+:[%d.,]+)%s*-->")
		if start_s then
			flush()
			pending_start = parse_timestamp(start_s) or 0
		elseif line:match("^%s*$") then
			flush()
		elseif pending_start then
			buf[#buf + 1] = line
		end
	end
	flush()
	return entries
end

function M.parse_subtitle_content(content, ext)
	ext = (ext or ""):lower()
	if ext == "ass" or ext == "ssa" then
		return parse_ass_content(content)
	end
	return parse_srt_content(content)
end

function M.finalize_entries(entries)
	table.sort(entries, function(a, b)
		return a.start < b.start
	end)
	local out, last = {}, nil
	for _, e in ipairs(entries) do
		if e.text ~= "" and e.text ~= last and not e.text:match("^[%d%p%s]+$") then
			out[#out + 1] = e
			last = e.text
		end
	end
	return out
end

function M.parse_ass_style(content)
	content = strip_bom(content)
	local playres_y, playres_x
	local section = nil
	local format_fields = nil
	local styles = {}
	local style_counts = {}
	for line in content:gmatch("[^\r\n]+") do
		local l = util.trim(line)
		local sec = l:match("^%[([^%]]*)%]$")
		if sec then
			section = sec:lower()
			format_fields = nil
		elseif section == "script info" then
			local k, v = l:match("^([^:;]+):%s*(.-)$")
			if k then
				k = k:lower():gsub("%s", "")
				if k == "playresy" then
					playres_y = tonumber(v)
				elseif k == "playresx" then
					playres_x = tonumber(v)
				end
			end
		elseif section == "v4+ styles" or section == "v4 styles" then
			if l:match("^Format:") then
				format_fields = util.split_csv(l:sub(8))
				for i, f in ipairs(format_fields) do
					format_fields[i] = f:lower():gsub("%s", "")
				end
			elseif l:match("^Style:") and format_fields then
				local vals = util.split_csv(l:sub(7))
				local m = {}
				for i, f in ipairs(format_fields) do
					m[f] = vals[i]
				end
				if m.name and m.name ~= "" then
					styles[m.name:lower()] = {
						font = m.fontname or "sans-serif",
						fontsize = tonumber(m.fontsize) or 48,
						bold = tonumber(m.bold) or 0,
						italic = tonumber(m.italic) or 0,
						spacing = tonumber(m.spacing) or 0,
						align = tonumber(m.alignment) or 2,
						margin_l = tonumber(m.marginl) or 10,
						margin_r = tonumber(m.marginr) or 10,
						margin_v = tonumber(m.marginv) or 10,
						color_primary = m.primarycolour,
						color_outline = m.outlinecolour,
						color_back = m.backcolour,
						outline = tonumber(m.outline) or 2,
						shadow = tonumber(m.shadow) or 0,
					}
				end
			end
		elseif section == "events" then
			local st = l:match("^Dialogue:%s*[^,]*,[^,]*,[^,]*,([^,]*)")
			if st then
				st = util.trim(st):lower()
				style_counts[st] = (style_counts[st] or 0) + 1
			end
		end
	end
	local best_name, best_n = nil, -1
	for name, n in pairs(style_counts) do
		if styles[name] then
			local better = false
			if best_name == nil or n > best_n then
				better = true
			elseif n == best_n then
				if name == "default" and best_name ~= "default" then
					better = true
				elseif best_name ~= "default" and name < best_name then
					better = true
				end
			end
			if better then
				best_name, best_n = name, n
			end
		end
	end
	local s = (best_name and styles[best_name]) or styles["default"]
	if not s then
		s = {
			font = "sans-serif",
			fontsize = 48,
			bold = 0,
			italic = 0,
			spacing = 0,
			align = 2,
			margin_l = 10,
			margin_r = 10,
			margin_v = 10,
		}
	end
	s.playres_y = (type(playres_y) == "number" and playres_y > 0) and playres_y or 288
	s.playres_x = (type(playres_x) == "number" and playres_x > 0) and playres_x or nil
	s.source = "ass"
	local function ass_alpha_color(v, def_color, def_alpha)
		local hex = type(v) == "string" and v:match("^&H([%x]+)$")
		if not hex then
			return def_color, def_alpha
		end
		hex = hex:upper()
		if hex:len() < 8 then
			hex = string.rep("0", 8 - hex:len()) .. hex
		end
		local a = tonumber(hex:sub(1, 2), 16)
		local b = hex:sub(3, 4)
		local g = hex:sub(5, 6)
		local r = hex:sub(7, 8)
		return "&H" .. b .. g .. r, a
	end
	s.primary, s.primary_a = ass_alpha_color(s.color_primary, "&HFFFFFF", 0)
	s.outline_c, s.outline_a = ass_alpha_color(s.color_outline, "&H101010", 0)
	s.back_c, s.back_a = ass_alpha_color(s.color_back, "&H101010", 0)
	return s
end

function M.srt_native_style()
	local ax = mp.get_property("sub-align-x") or "center"
	local ay = mp.get_property("sub-align-y") or "bottom"
	local align = 2
	if ay == "top" then
		align = ax == "left" and 7 or ax == "right" and 9 or 8
	elseif ay == "center" then
		align = ax == "left" and 4 or ax == "right" and 6 or 5
	else
		align = ax == "left" and 1 or ax == "right" and 3 or 2
	end
	return {
		playres_y = 288,
		font = mp.get_property("sub-font") or "sans-serif",
		fontsize = mp.get_property_number("sub-font-size") or 55,
		bold = mp.get_property_number("sub-bold") or 0,
		italic = mp.get_property_number("sub-italic") or 0,
		spacing = mp.get_property_number("sub-spacing") or 0,
		align = align,
		margin_l = mp.get_property_number("sub-margin-x") or 0,
		margin_r = mp.get_property_number("sub-margin-x") or 0,
		margin_v = mp.get_property_number("sub-margin-y") or 0,
		sub_pos = mp.get_property_number("sub-pos") or 100,
		source = "options",
	}
end

local function tl_reset()
	tl.gen = tl.gen + 1
	tl.entries = {}
	tl.cur = 1
	tl.queue = {}
	tl.head = 1
	tl.active = 0
	tl.inflight = {}
	tl.loading = false
	tl.loaded_sig = nil
	-- quota survives reload
	tl.raw_content = nil
	tl.raw_ext = nil
	tl.style = nil
end

local function find_ffmpeg()
	if tl.ffmpeg_path ~= false then
		return tl.ffmpeg_path
	end
	local res = mp.command_native({
		name = "subprocess",
		args = { "sh", "-c", "command -v ffmpeg" },
		capture_stdout = true,
		playback_only = false,
	})
	tl.ffmpeg_path = (res and res.status == 0 and util.trim(res.stdout) ~= "") and util.trim(res.stdout) or nil
	if not tl.ffmpeg_path then
		mp.osd_message("[subtitle-translate] prefetch disabled: ffmpeg not found in PATH", 4)
	end
	return tl.ffmpeg_path
end

local function selected_sub_track()
	local tracks = mp.get_property_native("track-list")
	if not tracks then
		return nil
	end
	local secondary_sid = mp.get_property_native("secondary-sid")
	for _, t in ipairs(tracks) do
		if t.type == "sub" and t.selected and (secondary_sid == nil or t.id ~= secondary_sid) then
			return t
		end
	end
	return nil
end
local QUOTA_PAUSE_SECS = 300 -- real quota/rate-limit responses
local EDGE_PAUSE_SECS = 60 -- edge rejections (bot checks, 403s): retry sooner

local function is_quota_error(err)
	if type(err) ~= "string" then
		return false
	end
	local e = err:lower()
	return e:find("quota", 1, true) ~= nil
		or e:find("429", 1, true) ~= nil
		or e:find("rate limit", 1, true) ~= nil
		or e:find("ratelimit", 1, true) ~= nil
		or e:find("too many requests", 1, true) ~= nil
		or e:find("over_query", 1, true) ~= nil
		or e:find("daily limit", 1, true) ~= nil
end

local function is_edge_rejection(err)
	if type(err) ~= "string" then
		return false
	end
	local e = err:lower()
	return e:find("forbidden", 1, true) ~= nil
		or e:find("403", 1, true) ~= nil
		or e:find("blocked", 1, true) ~= nil
		or e:find("bot check", 1, true) ~= nil
end

-- quota pauses are per-provider
function M.quota_active(provider)
	provider = provider or (opts and opts.provider)
	return mp.get_time() < (tl.quota_until[provider] or 0)
end

function M.quota_eta_min(provider)
	provider = provider or (opts and opts.provider)
	return math.max(1, math.ceil(((tl.quota_until[provider] or 0) - mp.get_time()) / 60))
end

function M.report_quota(err, provider)
	local pause = is_quota_error(err) and QUOTA_PAUSE_SECS or (is_edge_rejection(err) and EDGE_PAUSE_SECS or nil)
	if not pause then
		return false
	end
	provider = provider or (opts and opts.provider)
	local now = mp.get_time()
	if now >= (tl.quota_until[provider] or 0) then
		util.log("prefetch paused " .. math.floor(pause / 60 + 0.5) .. " min (" .. tostring(provider) .. "): " .. tostring(err))
	end
	tl.quota_until[provider] = now + pause
	return true
end

local function is_local_llm(provider)
	return provider == "ollama" or provider == "llamacpp"
end

local function prefetch_step()
	if not opts.prefetch or #tl.entries == 0 then
		return
	end
	local max_conc = is_local_llm(opts.provider) and 1 or (opts.prefetch_concurrency or 2)
	if tl.active >= max_conc then
		return
	end
	if is_local_llm(opts.provider) and providers.has_live_request() then
		mp.add_timeout(0.5, prefetch_step)
		return
	end
	if M.quota_active() then
		return
	end
	local now = mp.get_property_number("playback-time") or mp.get_property_number("time-pos") or 0
	-- rewind cursor if the user sought backward
	if tl.cur > #tl.entries + 1 then
		tl.cur = #tl.entries + 1
	end
	while tl.cur > 1 and tl.entries[tl.cur - 1].start > now do
		tl.cur = tl.cur - 1
	end
	while tl.cur <= #tl.entries and tl.entries[tl.cur].start <= now do
		tl.cur = tl.cur + 1
	end
	local order = {}
	if opts.prefetch_all then
		for i = tl.cur, #tl.entries do
			order[#order + 1] = i
		end
		for i = 1, tl.cur - 1 do
			order[#order + 1] = i
		end
	else
		for i = tl.cur, math.min(#tl.entries, tl.cur + opts.prefetch_ahead - 1) do
			order[#order + 1] = i
		end
	end
	local gen = tl.gen
	for _, i in ipairs(order) do
		local entry = tl.entries[i]
		if not cache.has_cached("sentence", entry.text) and not tl.inflight[entry.text] then
			tl.inflight[entry.text] = true
			tl.active = tl.active + 1
			if opts.verbose then
				util.log("prefetch: translating line " .. i .. "/" .. #tl.entries)
			end
			providers.lookup("sentence", entry.text, function(_, err)
				if gen ~= tl.gen then
					return
				end
				tl.inflight[entry.text] = nil
				tl.active = math.max(0, tl.active - 1)
				if err and err ~= "cancelled" then
					if not M.report_quota(err) and opts.verbose then
						util.log("prefetch failed: " .. err)
					end
				end
				mp.add_timeout(1.0, prefetch_step)
			end, { prefetch = true })
			return
		end
	end
end

local schedule_timeline_reload
local function tl_signature(track)
	if track.external and track["external-filename"] then
		return "ext:" .. track["external-filename"]
	end
	return "emb:" .. tostring(mp.get_property("path")) .. "#" .. tostring(track["ff-index"])
end

local function load_timeline()
	local track = selected_sub_track()
	if not track then
		tl_reset()
		return
	end
	local sig = tl_signature(track)
	-- guard against double reload
	if tl.loading or (tl.loaded_sig == sig and #tl.entries > 0) then
		return
	end
	tl_reset()
	tl.loading = true
	local gen = tl.gen
	if track.external and track["external-filename"] then
		local path = track["external-filename"]
		if path:match("^[%a][%w%+%-%.]*://") or path:match("^data:") then
			tl.loading = false
			return
		end
		if path:sub(1, 1) ~= "/" and not path:match("^%a:[/\\]") then
			local cwd = mp.get_property("working-directory")
			if type(cwd) == "string" and cwd ~= "" then
				if cwd:sub(-1) == "/" or cwd:sub(-1) == "\\" then
					path = cwd .. path
				else
					path = cwd .. "/" .. path
				end
			end
		end
		local f = io.open(path, "r")
		if not f then
			tl.loading = false
			return
		end
		local ok_seek, fsize = pcall(function()
			return f:seek("end")
		end)
		if ok_seek and type(fsize) == "number" and fsize > 20 * 1024 * 1024 then
			f:close()
			tl.loading = false
			return
		end
		pcall(function()
			f:seek("set", 0)
		end)
		local content = f:read("*a")
		f:close()
		if type(content) ~= "string" or #content > 20 * 1024 * 1024 then
			tl.loading = false
			return
		end
		local ext = (path:match("%.([%w]+)$") or ""):lower()
		tl.raw_content = content
		tl.raw_ext = ext
		tl.style = nil
		tl.style_gen = nil
		tl.entries = M.finalize_entries(M.parse_subtitle_content(content, ext))
		tl.loaded_sig = sig
		tl.loading = false
		if opts.verbose then
			util.log("prefetch timeline ready: " .. #tl.entries .. " lines from external subtitle file")
		end
		for _ = 1, (opts.prefetch_concurrency or 2) do
			prefetch_step()
		end
		return
	end
	local media_path = mp.get_property("path")
	local ff_index = track["ff-index"]
	local ffmpeg = find_ffmpeg()
	if not media_path or media_path:match("^%a+:") or ff_index == nil or not ffmpeg then
		tl.loading = false
		return
	end
	mp.command_native_async({
		name = "subprocess",
		args = {
			ffmpeg,
			"-nostdin",
			"-v",
			"error",
			"-i",
			media_path,
			"-map",
			"0:" .. tostring(ff_index),
			"-f",
			"ass",
			"-",
		},
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result)
		if gen ~= tl.gen then
			return
		end
		tl.loading = false
		-- drop stale ffmpeg results
		local cur = selected_sub_track()
		if not cur then
			tl_reset()
			return
		end
		if tl_signature(cur) ~= sig then
			schedule_timeline_reload(0.2)
			return
		end
		if not success or not result or result.status ~= 0 or not result.stdout or result.stdout == "" then
			if opts.verbose then
				util.log("prefetch: ffmpeg extraction failed for embedded subtitle track")
			end
			return
		end
		tl.raw_content = result.stdout
		tl.raw_ext = "ass"
		tl.style = nil
		tl.style_gen = nil
		tl.entries = M.finalize_entries(M.parse_subtitle_content(result.stdout, "ass"))
		tl.loaded_sig = sig
		if opts.verbose then
			util.log("prefetch timeline ready: " .. #tl.entries .. " lines from embedded subtitle track")
		end
		for _ = 1, (opts.prefetch_concurrency or 2) do
			prefetch_step()
		end
	end)
end

schedule_timeline_reload = function(delay)
	if tl.debounce then
		tl.debounce:kill()
	end
	tl.debounce = mp.add_timeout(delay or 0.5, load_timeline)
end

function M.reset()
	tl_reset()
end

function M.schedule_reload(delay)
	schedule_timeline_reload(delay)
end

function M.kick_prefetch()
	if not opts or not opts.prefetch then
		return
	end
	if #tl.entries == 0 then
		schedule_timeline_reload(0.1)
		return
	end
	for _ = 1, (opts.prefetch_concurrency or 2) do
		prefetch_step()
	end
end

function M.get_native_style()
	if tl.style and tl.style_gen == tl.gen then
		return tl.style
	end
	local style = nil
	if tl.raw_content and (tl.raw_ext == "ass" or tl.raw_ext == "ssa") then
		style = M.parse_ass_style(tl.raw_content)
	end
	if not style then
		style = M.srt_native_style()
	end
	tl.style = style
	tl.style_gen = tl.gen
	if opts.verbose then
		util.log(
			string.format(
				"native subtitle style: font=%s size=%s align=%d playres_y=%d source=%s",
				style.font,
				style.fontsize,
				style.align,
				style.playres_y,
				style.source
			)
		)
	end
	return style
end

function M.on_file_loaded()
	schedule_timeline_reload(0.6)
end

function M.on_sid_change()
	schedule_timeline_reload(0.4)
end

return M
