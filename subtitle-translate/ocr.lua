local mp = require("mp")
local utils = require("mp.utils")
local util = require("util")

local M = {}

local opts = nil
local SCRIPT_DIR = debug.getinfo(1, "S").source:match("^@?(.*/)") or ""

M.backends = {}

function M.register_backend(name, def)
	if type(name) ~= "string" or name == "" then
		util.log("ocr: register_backend needs a name")
		return false
	end
	if type(def) ~= "table" or type(def.recognize) ~= "function" then
		util.log("ocr: backend '" .. name .. "' needs a recognize(image_path, cb) function")
		return false
	end
	def.name = name
	if not def.label then
		def.label = name
	end
	M.backends[name] = def
	return true
end

function M.get_backend(name)
	return M.backends[name or (opts and opts.ocr_backend)]
end

function M.list_backends()
	local out = {}
	for name in pairs(M.backends) do
		out[#out + 1] = name
	end
	table.sort(out)
	return out
end

local function log(text)
	if opts and opts.verbose then
		util.log(text)
	end
end

-- seed PRNG once per process with time + unique table address entropy
do
	local addr = tonumber(tostring({}):match("0x(%x+)"), 16) or 0
	math.randomseed((os.time() + addr) % 2147483647)
	math.random()
end

-- cached PATH lookups
local bin_cache = {}

local function bin_available(bin)
	if type(bin) ~= "string" then
		return false
	end
	bin = util.trim(bin)
	-- allow bare names and absolute/relative paths, reject leading '-', '..', and shell metachars
	if
		bin == ""
		or bin == "."
		or bin == "/"
		or not bin:match("^[A-Za-z0-9_./][A-Za-z0-9_./%-]*$")
		or bin:find("..", 1, true)
	then
		return false
	end
	if bin_cache[bin] ~= nil then
		return bin_cache[bin]
	end
	local res = mp.command_native({
		name = "subprocess",
		-- bin passed as $1, never interpolated into shell source
		args = { "sh", "-c", 'command -v "$1"', "sh", bin },
		capture_stdout = true,
		playback_only = false,
	})
	local ok = res and res.status == 0 and util.trim(res.stdout or "") ~= ""
	bin_cache[bin] = ok
	return ok
end

local function tesseract_bin()
	local bin = opts and util.trim(opts.ocr_tesseract_bin or "") or ""
	if bin == "" then
		bin = "tesseract"
	end
	return bin
end

local function ffmpeg_bin()
	local bin = opts and util.trim(opts.ocr_ffmpeg_bin or "") or ""
	if bin == "" then
		bin = "ffmpeg"
	end
	return bin
end

local st = {
	busy = false,
	seq = 0,
	last_run = 0,
	ffmpeg = nil, -- nil=unknown, false=missing, string=path
	tmp_seq = 0,
	auto_prev_fp = nil,
	auto_ocr_fp = nil,
	auto_last_run = 0,
}

local daemon = {
	sock = nil,
	handle = nil,
	starting = false,
	ready = false,
	failed_at = 0,
	waiters = {},
}

function M.init(o)
	opts = o
end

function M.reset_auto()
	st.auto_prev_fp = nil
	st.auto_ocr_fp = nil
	st.auto_last_run = 0
end

function M.reset()
	st.seq = st.seq + 1
	st.busy = false
	st.last_run = 0
	M.reset_auto()
end

function M.is_busy()
	return st.busy
end

local BITMAP_SUB_CODECS = {
	hdmv_pgs_subtitle = true,
	dvd_subtitle = true,
	dvb_subtitle = true,
	xsub = true,
	pgssub = true,
	vobsub = true,
}

function M.is_bitmap_sub_track()
	local tracks = mp.get_property_native("track-list")
	if type(tracks) ~= "table" then
		return false
	end
	local secondary_sid = mp.get_property_native("secondary-sid")
	for _, t in ipairs(tracks) do
		if type(t) == "table" and t.type == "sub" and t.selected and (secondary_sid == nil or t.id ~= secondary_sid) then
			local codec = type(t.codec) == "string" and t.codec:lower() or ""
			if BITMAP_SUB_CODECS[codec] then
				return true
			end
		end
	end
	return false
end

local function capture_target()
	local mode = opts and type(opts.ocr_capture_mode) == "string" and util.trim(opts.ocr_capture_mode):lower() or "auto"
	if mode == "video" or mode == "subtitles" then
		return mode
	end
	return M.is_bitmap_sub_track() and "subtitles" or "video"
end

local TESS_LANGS = {
	en = "eng",
	tr = "tur",
	de = "deu",
	fr = "fra",
	es = "spa",
	it = "ita",
	pt = "por",
	ru = "rus",
	uk = "ukr",
	ja = "jpn",
	zh = "chi_sim",
	ko = "kor",
	ar = "ara",
	fa = "fas",
	hi = "hin",
	nl = "nld",
	pl = "pol",
	vi = "vie",
	th = "tha",
	id = "ind",
	el = "ell",
	he = "heb",
}

local function ocr_lang_tesseract()
	local raw
	if opts.ocr_lang and util.trim(opts.ocr_lang) ~= "" then
		raw = util.trim(opts.ocr_lang)
	else
		local from = util.trim(opts.lang_from or "en")
		if not TESS_LANGS[from] then
			log("ocr: no tesseract mapping for '" .. from .. "', passing through — set ocr_lang if tesseract rejects it")
		end
		raw = TESS_LANGS[from] or from
	end
	-- tesseract -l is an argv value (no shell), but reject option-like / path values
	if type(raw) == "string" and raw:match("^[A-Za-z][A-Za-z0-9_+%-]*$") and #raw <= 64 then
		return raw
	end
	log("ocr: rejecting unsafe tesseract lang, using 'eng'")
	return "eng"
end

local function tmp_dir()
	local dir = os.getenv("XDG_RUNTIME_DIR")
	if type(dir) ~= "string" or dir == "" or not dir:match("^/") then
		dir = os.getenv("TMPDIR")
	end
	if type(dir) ~= "string" or dir == "" or not dir:match("^/") then
		dir = "/tmp"
	end
	dir = dir:gsub("/+$", "")
	if dir == "" or dir == "/" then
		dir = "/tmp"
	end
	return dir
end

local ALLOWED_SUFFIXES = {
	["-full.png"] = true,
	["-crop.png"] = true,
	["-crop.pgm"] = true,
	["-crop.raw"] = true,
	["-worker.sock"] = true,
}

local function tmp_path(suffix)
	st.tmp_seq = st.tmp_seq + 1
	if type(suffix) ~= "string" or (not suffix:match("^%.[%w]+$") and not ALLOWED_SUFFIXES[suffix]) then
		suffix = ".tmp"
	end
	local dir = tmp_dir()
	-- time + seq + random avoids predictable collisions and symlink races
	local rand = math.random(0, 0xFFFFFF)
	return string.format(
		"%s/mpv-ocr-%d-%d-%06x%s",
		dir,
		math.floor((mp.get_time() or 0) * 1000) % 1000000,
		st.tmp_seq,
		rand,
		suffix
	)
end

local function find_ffmpeg()
	if st.ffmpeg ~= nil then
		return st.ffmpeg or nil
	end
	local bin = ffmpeg_bin()
	if not bin_available(bin) then
		log("ocr: ffmpeg binary '" .. bin .. "' not in PATH, using full frame (set ocr_ffmpeg_bin)")
		st.ffmpeg = false
		return nil
	end
	st.ffmpeg = bin
	return bin
end

local function has_video()
	local path = mp.get_property("path")
	if not path or path == "" then
		return false
	end
	return true
end

local function effective_crop_h()
	local crop_h = tonumber(opts and opts.ocr_crop_h) or 0.25
	if crop_h <= 0 or crop_h > 1 then
		crop_h = 0.25
	end
	return crop_h
end

-- Fast in-memory frame capture via mpv screenshot-raw; slices only the bottom
-- subtitle band in Lua to eliminate full-frame PNG encoding.
local function capture_raw_crop(target)
	if not has_video() then
		return nil, "no video loaded"
	end
	local ok, res = pcall(mp.command_native, { "screenshot-raw", target or capture_target() })
	if not ok or type(res) ~= "table" then
		return nil, nil
	end
	local w = tonumber(res.w)
	local h = tonumber(res.h)
	local stride = tonumber(res.stride)
	local data = res.data
	if not w or not h or not stride or type(data) ~= "string" or w <= 0 or h <= 0 or stride < w * 4 then
		return nil, nil
	end
	if #data < h * stride then
		return nil, nil
	end
	local crop_h = effective_crop_h()
	local y0 = math.floor(h * (1 - crop_h))
	if y0 < 0 then
		y0 = 0
	elseif y0 >= h then
		y0 = h - 1
	end
	local ch = h - y0
	local slice = data:sub(y0 * stride + 1, h * stride)
	return {
		w = w,
		h = ch,
		stride = stride,
		format = type(res.format) == "string" and res.format or "bgr0",
		data = slice,
	}
end

local function capture_frame(out_path, target)
	if not has_video() then
		return false, "no video loaded"
	end
	local ok, err = pcall(function()
		mp.commandv("screenshot-to-file", out_path, target or capture_target())
	end)
	if not ok then
		return false, "screenshot failed: " .. tostring(err)
	end
	local f = io.open(out_path, "r")
	if not f then
		return false, "screenshot produced no file (vo may not support it)"
	end
	f:close()
	return true
end

local function write_raw_file(raw_crop)
	local path = tmp_path("-crop.raw")
	local f, err = io.open(path, "wb")
	if not f then
		return nil, "cannot write raw capture: " .. tostring(err)
	end
	local ok_w, werr = f:write(raw_crop.data)
	local ok_c, cerr = f:close()
	if not ok_w or not ok_c then
		os.remove(path)
		return nil, "raw capture write failed: " .. tostring(werr or cerr)
	end
	return path
end

local function cleanup(path)
	if type(path) ~= "string" then
		return
	end
	-- only delete files we created: exact tmp dir prefix + basename pattern
	local dir = tmp_dir()
	if path:sub(1, #dir + 1) ~= dir .. "/" then
		return
	end
	local base = path:sub(#dir + 2)
	if base:match("^mpv%-ocr%-%d+%-%d+%-%x+%.?[%w%.%-]*$") then
		os.remove(path)
	end
end

function M.cleanup_file(path)
	cleanup(path)
end

local RAW_FFMPEG_PIXFMT = {
	bgr0 = "bgr0",
	bgra = "bgra",
	rgb0 = "rgb0",
	rgba = "rgba",
	["0rgb"] = "0rgb",
	argb = "argb",
	["0bgr"] = "0bgr",
	abgr = "abgr",
}

local function preprocess_raw(raw_crop, mode, cb)
	local ffmpeg = find_ffmpeg()
	if not ffmpeg then
		cb(nil, "ffmpeg not found")
		return
	end
	local raw_path, werr = write_raw_file(raw_crop)
	if not raw_path then
		cb(nil, werr)
		return
	end
	local pix_fmt = RAW_FFMPEG_PIXFMT[(raw_crop.format or "bgr0"):lower()] or "bgr0"
	local in_w = raw_crop.w
	local in_data_path = raw_path
	-- Handle stride alignment padding: if stride is divisible by 4, pass stride/4
	-- as rawvideo width and crop back to exact w in ffmpeg; otherwise strip rows.
	local need_crop_w = false
	if raw_crop.stride > raw_crop.w * 4 then
		if raw_crop.stride % 4 == 0 then
			in_w = math.floor(raw_crop.stride / 4)
			need_crop_w = true
		else
			local rows = {}
			local row_bytes = raw_crop.w * 4
			for y = 0, raw_crop.h - 1 do
				local start_i = y * raw_crop.stride + 1
				rows[#rows + 1] = raw_crop.data:sub(start_i, start_i + row_bytes - 1)
			end
			local packed = table.concat(rows)
			local pf = io.open(raw_path, "wb")
			if pf then
				pf:write(packed)
				pf:close()
			end
		end
	end
	local filters = {}
	if need_crop_w then
		filters[#filters + 1] = string.format("crop=%d:%d:0:0", raw_crop.w, raw_crop.h)
	end
	local out_suffix = "-crop.png"
	if mode == "tesseract" then
		out_suffix = "-crop.pgm"
		local scale = tonumber(opts.ocr_scale) or 2
		if scale < 1 or scale > 4 then
			scale = 2
		end
		if scale ~= 1 then
			filters[#filters + 1] = string.format("scale=iw*%.2f:ih*%.2f", scale, scale)
		end
		filters[#filters + 1] = "format=gray"
		if opts.ocr_sharpen ~= false then
			filters[#filters + 1] = "unsharp=5:5:1.0:5:5:0.0"
		end
	elseif mode == "color" then
		-- Native-resolution BGR/RGB crop for neural/cloud backends (no gray/upscale loss)
		filters[#filters + 1] = "format=rgb24"
	else
		local scale = tonumber(opts.ocr_scale) or 2
		if scale < 1 or scale > 4 then
			scale = 2
		end
		if scale ~= 1 then
			filters[#filters + 1] = string.format("scale=iw*%.2f:ih*%.2f", scale, scale)
		end
		filters[#filters + 1] = "format=gray"
		if opts.ocr_sharpen ~= false then
			filters[#filters + 1] = "unsharp=5:5:1.0:5:5:0.0"
		end
	end
	local out = tmp_path(out_suffix)
	local args = {
		ffmpeg,
		"-y",
		"-v",
		"error",
		"-f",
		"rawvideo",
		"-pix_fmt",
		pix_fmt,
		"-s",
		string.format("%dx%d", in_w, raw_crop.h),
		"-i",
		in_data_path,
	}
	if #filters > 0 then
		args[#args + 1] = "-vf"
		args[#args + 1] = table.concat(filters, ",")
	end
	args[#args + 1] = out
	mp.command_native_async({
		name = "subprocess",
		args = args,
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result)
		cleanup(in_data_path)
		if success and result and result.status == 0 then
			local f = io.open(out, "r")
			if f then
				f:close()
				cb(out)
				return
			end
		end
		cleanup(out)
		cb(nil, "ffmpeg raw preprocess failed")
	end)
end

local function preprocess(full_path, mode, cb)
	local ffmpeg = find_ffmpeg()
	if not ffmpeg then
		log("ocr: ffmpeg not found, using full frame")
		cb(full_path)
		return
	end
	local crop_h = effective_crop_h()
	local out_suffix = (mode == "tesseract") and "-crop.pgm" or "-crop.png"
	local out = tmp_path(out_suffix)
	local vf
	if mode == "color" then
		vf = string.format("crop=iw:ih*%f:0:ih*(1-%f)", crop_h, crop_h)
	else
		local scale = tonumber(opts.ocr_scale) or 2
		if scale < 1 or scale > 4 then
			scale = 2
		end
		vf = string.format("crop=iw:ih*%f:0:ih*(1-%f),scale=iw*%.2f:ih*%.2f,format=gray", crop_h, crop_h, scale, scale)
		if opts.ocr_sharpen ~= false then
			vf = vf .. ",unsharp=5:5:1.0:5:5:0.0"
		end
	end
	mp.command_native_async({
		name = "subprocess",
		args = { ffmpeg, "-y", "-v", "error", "-i", full_path, "-vf", vf, out },
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result)
		if success and result and result.status == 0 then
			local f = io.open(out, "r")
			if f then
				f:close()
				os.remove(full_path)
				cb(out)
				return
			end
		end
		os.remove(out)
		log("ocr: ffmpeg crop failed, using full frame")
		cb(full_path)
	end)
end

-- Fast Lua frame fingerprinting & LunaTranslator-inspired 2-stage similarity

local FP_W = 64
local FP_H = 16
local FP_BRIGHT_THRESH = 200

local function format_rgb_offsets(fmt)
	fmt = (fmt or "bgr0"):lower()
	if fmt == "rgb0" or fmt == "rgba" then
		return 0, 1, 2
	elseif fmt == "0rgb" or fmt == "argb" then
		return 1, 2, 3
	elseif fmt == "0bgr" or fmt == "abgr" then
		return 3, 2, 1
	end
	-- bgr0 / bgra
	return 2, 1, 0
end

function M.compute_frame_fingerprint(raw)
	if
		type(raw) ~= "table"
		or type(raw.data) ~= "string"
		or type(raw.w) ~= "number"
		or type(raw.h) ~= "number"
		or type(raw.stride) ~= "number"
		or raw.w <= 0
		or raw.h <= 0
		or raw.stride < raw.w * 4
	then
		return nil
	end
	local ro, go, bo = format_rgb_offsets(raw.format)
	local data = raw.data
	local w, h, stride = raw.w, raw.h, raw.stride
	local luma = {}
	local bright = {}
	local bright_count = 0
	local idx = 0
	for gy = 0, FP_H - 1 do
		local py = math.floor((gy + 0.5) * h / FP_H)
		if py >= h then
			py = h - 1
		end
		local row_base = py * stride
		for gx = 0, FP_W - 1 do
			local px = math.floor((gx + 0.5) * w / FP_W)
			if px >= w then
				px = w - 1
			end
			local base = row_base + px * 4 + 1
			local r = data:byte(base + ro) or 0
			local g = data:byte(base + go) or 0
			local b = data:byte(base + bo) or 0
			local y = (77 * r + 150 * g + 29 * b) * (1 / 256)
			idx = idx + 1
			luma[idx] = y
			if y >= FP_BRIGHT_THRESH then
				bright[idx] = 1
				bright_count = bright_count + 1
			else
				bright[idx] = 0
			end
		end
	end
	return {
		w = w,
		h = h,
		gw = FP_W,
		gh = FP_H,
		luma = luma,
		bright = bright,
		bright_count = bright_count,
	}
end

-- Computes similarity in [0, 1] combining tiled SSIM (LunaTranslator MSSIM)
-- with a bright-text mask overlap so moving video backgrounds behind static
-- white/yellow subtitles stay high-similarity while text changes drop sharply.
function M.compare_fingerprints(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then
		return 0
	end
	if a.w ~= b.w or a.h ~= b.h or a.gw ~= b.gw or a.gh ~= b.gh then
		return 0
	end
	local gw, gh = a.gw, a.gh
	local la, lb = a.luma, b.luma
	local C1, C2 = 6.5025, 58.5225
	local tile = 4
	local ssim_sum, tiles = 0, 0
	for ty = 0, gh - tile, tile do
		for tx = 0, gw - tile, tile do
			local s1, s2, s11, s22, s12 = 0, 0, 0, 0, 0
			local n = tile * tile
			for dy = 0, tile - 1 do
				local row = (ty + dy) * gw + tx
				for dx = 1, tile do
					local i = row + dx
					local v1 = la[i]
					local v2 = lb[i]
					s1 = s1 + v1
					s2 = s2 + v2
					s11 = s11 + v1 * v1
					s22 = s22 + v2 * v2
					s12 = s12 + v1 * v2
				end
			end
			local mu1 = s1 / n
			local mu2 = s2 / n
			local var1 = math.max(0, s11 / n - mu1 * mu1)
			local var2 = math.max(0, s22 / n - mu2 * mu2)
			local cov = s12 / n - mu1 * mu2
			local num = (2 * mu1 * mu2 + C1) * (2 * cov + C2)
			local den = (mu1 * mu1 + mu2 * mu2 + C1) * (var1 + var2 + C2)
			local val = den > 0 and (num / den) or 1
			if val < 0 then
				val = 0
			elseif val > 1 then
				val = 1
			end
			ssim_sum = ssim_sum + val
			tiles = tiles + 1
		end
	end
	local ssim = tiles > 0 and (ssim_sum / tiles) or 0
	if (a.bright_count or 0) >= 6 or (b.bright_count or 0) >= 6 then
		local ba, bb = a.bright, b.bright
		local inter = 0
		for i = 1, gw * gh do
			if ba[i] == 1 and bb[i] == 1 then
				inter = inter + 1
			end
		end
		local total = (a.bright_count or 0) + (b.bright_count or 0)
		local bright_f1 = total > 0 and (2 * inter / total) or 1
		return 0.75 * bright_f1 + 0.25 * ssim
	end
	return ssim
end

-- CJK punctuation excluded from the letter count
local NON_LETTER_MB = {
	["。"] = true,
	["、"] = true,
	["！"] = true,
	["？"] = true,
	["「"] = true,
	["」"] = true,
	["『"] = true,
	["』"] = true,
	["（"] = true,
	["）"] = true,
	["："] = true,
	["；"] = true,
	["，"] = true,
	["．"] = true,
	["・"] = true,
	["…"] = true,
	["—"] = true,
	["–"] = true,
	["〈"] = true,
	["〉"] = true,
	["《"] = true,
	["》"] = true,
	["　"] = true,
}

local function alpha_ratio(text)
	local total, alpha = 0, 0
	local i, n = 1, #text
	while i <= n do
		local b = text:byte(i)
		local len = 1
		if b >= 0xF0 then
			len = 4
		elseif b >= 0xE0 then
			len = 3
		elseif b >= 0xC2 then
			len = 2
		end
		if not (len == 1 and (b <= 0x20 or b == 0x7F)) then
			total = total + 1
			local ch = text:sub(i, i + len - 1)
			if len > 1 then
				if not NON_LETTER_MB[ch] then
					alpha = alpha + 1
				end
			elseif ch:match("[%w]") then
				alpha = alpha + 1
			end
		end
		i = i + len
	end
	if total == 0 then
		return 0
	end
	return alpha / total
end

function M.normalize_text(raw)
	if type(raw) ~= "string" then
		return nil
	end
	local text = util.clean_subtitle_text(raw)
	text = text:gsub("%s+", " ")
	text = util.trim(text)
	if text == "" then
		return nil
	end
	local min_chars = tonumber(opts.ocr_min_chars) or 2
	local max_chars = tonumber(opts.ocr_max_chars) or 200
	-- codepoint length: byte #text overcounts CJK/Turkish by 2-3x
	local clen = util.utf8_len(text)
	if clen < min_chars or clen > max_chars then
		return nil
	end
	if text:match("^[%d%p%s]+$") then
		return nil
	end
	local min_alpha = tonumber(opts.ocr_min_alpha_ratio)
	if min_alpha == nil then
		min_alpha = 0.5
	end
	if min_alpha > 0 and alpha_ratio(text) < min_alpha then
		return nil
	end
	return text
end

-- Persistent Python OCR worker daemon (Unix domain socket)

local function worker_script_path()
	return SCRIPT_DIR .. "ocr_worker.py"
end

local function worker_script_exists()
	local f = io.open(worker_script_path(), "r")
	if f then
		f:close()
		return true
	end
	return false
end

local function daemon_enabled()
	if not opts or opts.ocr_daemon == false then
		return false
	end
	return bin_available("python3") and bin_available("curl") and worker_script_exists()
end

local function flush_daemon_waiters(sock, err)
	local list = daemon.waiters
	daemon.waiters = {}
	for _, fn in ipairs(list) do
		fn(sock, err)
	end
end

local function daemon_health_poll(sock, attempts)
	if daemon.sock ~= sock then
		return
	end
	mp.command_native_async({
		name = "subprocess",
		args = {
			"curl",
			"-sS",
			"--unix-socket",
			sock,
			"--max-time",
			"1",
			"http://localhost/health",
		},
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result)
		if daemon.sock ~= sock then
			return
		end
		if success and result and result.status == 0 then
			local data = utils.parse_json(result.stdout or "")
			if type(data) == "table" and data.ok then
				daemon.starting = false
				daemon.ready = true
				daemon.failed_at = 0
				log("ocr: persistent worker ready (" .. sock .. ")")
				flush_daemon_waiters(sock, nil)
				return
			end
		end
		if attempts >= 20 then
			daemon.starting = false
			daemon.ready = false
			daemon.failed_at = mp.get_time() or 0
			if daemon.handle and mp.abort_async_command then
				pcall(mp.abort_async_command, daemon.handle)
			end
			daemon.handle = nil
			cleanup(sock)
			daemon.sock = nil
			log("ocr: persistent worker failed to start, falling back to one-shot")
			flush_daemon_waiters(nil, "worker startup timeout")
			return
		end
		mp.add_timeout(0.08, function()
			daemon_health_poll(sock, attempts + 1)
		end)
	end)
end

local function ensure_daemon(cb)
	if daemon.ready and daemon.sock then
		cb(daemon.sock)
		return
	end
	if daemon.failed_at > 0 and (mp.get_time() or 0) - daemon.failed_at < 30 then
		cb(nil, "worker recently failed")
		return
	end
	daemon.waiters[#daemon.waiters + 1] = cb
	if daemon.starting then
		return
	end
	daemon.starting = true
	local sock = tmp_path("-worker.sock")
	daemon.sock = sock
	local pid = (utils and type(utils.getpid) == "function" and utils.getpid())
		or mp.get_property_number("pid")
		or 0
	local idle_timeout = tonumber(opts and opts.ocr_daemon_idle_timeout)
	if idle_timeout == nil then
		idle_timeout = 3600
	elseif idle_timeout < 0 then
		idle_timeout = 0
	end
	local args = {
		"python3",
		worker_script_path(),
		"--socket",
		sock,
		"--parent-pid",
		tostring(pid),
		"--idle-timeout",
		tostring(idle_timeout),
	}
	log("ocr: starting persistent worker (" .. sock .. ")")
	daemon.handle = mp.command_native_async({
		name = "subprocess",
		args = args,
		capture_stdout = false,
		capture_stderr = true,
		playback_only = false,
	}, function(_success, result)
		if daemon.sock == sock then
			if result and result.stderr and util.trim(result.stderr) ~= "" then
				log("ocr: worker exited: " .. util.trim(result.stderr))
			end
			daemon.ready = false
			daemon.starting = false
			daemon.handle = nil
			cleanup(sock)
			daemon.sock = nil
			flush_daemon_waiters(nil, "worker exited")
		end
	end)
	mp.add_timeout(0.05, function()
		daemon_health_poll(sock, 1)
	end)
end

local function daemon_request(payload, cb, retried)
	ensure_daemon(function(sock, err)
		if not sock then
			cb(nil, err, true)
			return
		end
		local body = utils.format_json(payload)
		if type(body) ~= "string" then
			cb(nil, "failed to encode ocr request", true)
			return
		end
		mp.command_native_async({
			name = "subprocess",
			args = {
				"curl",
				"-sS",
				"--unix-socket",
				sock,
				"--max-time",
				"60",
				"-X",
				"POST",
				"-H",
				"Content-Type: application/json",
				"--data-binary",
				"@-",
				"http://localhost/ocr",
			},
			stdin_data = body,
			capture_stdout = true,
			capture_stderr = true,
			playback_only = false,
		}, function(success, result, cerr)
			if not success or not result or result.status ~= 0 then
				-- Worker may have exited due to idle timeout: respawn once
				daemon.ready = false
				if daemon.sock == sock then
					local old_handle = daemon.handle
					daemon.handle = nil
					if old_handle and mp.abort_async_command then
						pcall(mp.abort_async_command, old_handle)
					end
					cleanup(sock)
					daemon.sock = nil
				end
				if not retried then
					daemon_request(payload, cb, true)
					return
				end
				cb(nil, util.trim((result and result.stderr) or cerr or "worker request failed"), true)
				return
			end
			local data = utils.parse_json(result.stdout or "")
			if type(data) ~= "table" then
				cb(nil, "invalid response from ocr worker", true)
				return
			end
			if not data.ok then
				cb(nil, tostring(data.error or "ocr worker error"), false)
				return
			end
			if opts and opts.verbose and data.elapsed_ms then
				log("ocr: worker completed in " .. tostring(data.elapsed_ms) .. "ms")
			end
			cb(M.normalize_text(data.text or ""), nil, false)
		end)
	end)
end

function M.shutdown()
	st.seq = st.seq + 1
	st.busy = false
	M.reset_auto()
	local sock = daemon.sock
	local handle = daemon.handle
	daemon.sock = nil
	daemon.handle = nil
	daemon.ready = false
	daemon.starting = false
	flush_daemon_waiters(nil, "shutdown")
	if sock then
		pcall(mp.command_native, {
			name = "subprocess",
			args = {
				"curl",
				"-sS",
				"--unix-socket",
				sock,
				"--max-time",
				"0.5",
				"-X",
				"POST",
				"http://localhost/shutdown",
			},
			capture_stdout = true,
			capture_stderr = true,
			playback_only = false,
		})
	end
	if handle and mp.abort_async_command then
		pcall(mp.abort_async_command, handle)
	end
	if sock then
		cleanup(sock)
	end
end

-- backends

M.register_backend("tesseract", {
	label = "Tesseract (CLI)",
	preprocess_mode = "tesseract",
	recognize = function(image_path, cb)
		local bin = tesseract_bin()
		if not bin_available(bin) then
			cb(nil, "tesseract binary '" .. bin .. "' not found in PATH.")
			return
		end
		local lang = ocr_lang_tesseract()
		local psm = tonumber(opts.ocr_psm) or 6
		local oem = tonumber(opts.ocr_oem) or 1
		local args = {}
		-- OMP_THREAD_LIMIT=1 eliminates OpenMP thread contention on small subtitle crops (2-4x faster)
		if bin_available("env") then
			args[#args + 1] = "env"
			args[#args + 1] = "OMP_THREAD_LIMIT=1"
		end
		args[#args + 1] = bin
		args[#args + 1] = image_path
		args[#args + 1] = "stdout"
		args[#args + 1] = "-l"
		args[#args + 1] = lang
		args[#args + 1] = "--oem"
		args[#args + 1] = tostring(oem)
		args[#args + 1] = "--psm"
		args[#args + 1] = tostring(psm)
		for item in (opts.ocr_tessconfig or ""):gmatch("%S+") do
			args[#args + 1] = "-c"
			args[#args + 1] = item
		end
		if opts.ocr_blacklist and util.trim(opts.ocr_blacklist) ~= "" then
			args[#args + 1] = "-c"
			args[#args + 1] = "tessedit_char_blacklist=" .. util.trim(opts.ocr_blacklist)
		end
		mp.command_native_async({
			name = "subprocess",
			args = args,
			capture_stdout = true,
			capture_stderr = true,
			playback_only = false,
		}, function(success, result, err)
			if not success or not result or result.status ~= 0 then
				local detail = util.trim((result and result.stderr) or err or "")
				if detail == "" then
					detail = "could not start '" .. bin .. "'"
				elseif detail:find("Error opening data file", 1, true) then
					detail = "tesseract language data missing for '" .. lang .. "' (tesseract --list-langs)"
				end
				cb(nil, detail)
				return
			end
			cb(M.normalize_text(result.stdout or ""))
		end)
	end,
	check = function()
		return bin_available(tesseract_bin())
	end,
})

M.register_backend("custom", {
	label = "Custom command (opts.ocr_command)",
	preprocess_mode = "default",
	recognize = function(image_path, cb)
		local tpl = util.trim(opts.ocr_command or "")
		if tpl == "" then
			cb(nil, "ocr_command is empty.")
			return
		end
		-- Pass image_path and lang via positional shell parameters ($1, $2) instead
		-- of interpolating into shell source; handles bare, single-, and double-quoted placeholders.
		local lang = ocr_lang_tesseract()
		local cmd = tpl
			:gsub("'{image}'", function()
				return '"$1"'
			end)
			:gsub('"{image}"', function()
				return '"$1"'
			end)
			:gsub("{image}", function()
				return '"$1"'
			end)
			:gsub("'{lang}'", function()
				return '"$2"'
			end)
			:gsub('"{lang}"', function()
				return '"$2"'
			end)
			:gsub("{lang}", function()
				return '"$2"'
			end)
		mp.command_native_async({
			name = "subprocess",
			args = { "sh", "-c", cmd, "sh", image_path, lang },
			capture_stdout = true,
			capture_stderr = true,
			playback_only = false,
		}, function(success, result, err)
			if not success or not result or result.status ~= 0 then
				local detail = util.trim((result and result.stderr) or err or "")
				if detail == "" then
					detail = "custom ocr command failed to start."
				end
				cb(nil, detail)
				return
			end
			cb(M.normalize_text(result.stdout or ""))
		end)
	end,
})

local function python_one_shot(python_code, image_path, missing_hint, cb)
	local bin = "python3" -- from PATH
	if not bin_available(bin) then
		cb(nil, "python3 not found in PATH")
		return
	end
	mp.command_native_async({
		name = "subprocess",
		args = { bin, "-c", python_code, image_path },
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result, err)
		if not success or not result or result.status ~= 0 then
			local detail = (result and result.stderr and util.trim(result.stderr) or err or "")
			if detail:find("ModuleNotFoundError", 1, true) or detail:find("No module named", 1, true) then
				cb(nil, missing_hint)
				return
			end
			if detail == "" then
				detail = "could not start 'python3'"
			elseif #detail > 300 then
				-- frameworks warn noisily first; the real error is last
				detail = "…" .. detail:sub(-300)
			end
			cb(nil, detail)
			return
		end
		cb(M.normalize_text(result.stdout or ""))
	end)
end

local EASYOCR_LANGS = {
	zh = "ch_sim",
}

local PADDLE_LANGS = {
	zh = "ch",
	ja = "japan",
	ko = "korean",
}

local BAIDU_LANGS = {
	en = "ENG",
	zh = "CHN_ENG",
	ja = "JAP",
	ko = "KOR",
	ru = "RUS",
	de = "GER",
	fr = "FRE",
	es = "SPA",
	it = "ITA",
	pt = "POR",
	-- Baidu general OCR has no Turkish model; latin script reads as English
	tr = "ENG",
}

local function sanitize_engine_lang(lang, fallback)
	if type(lang) ~= "string" then
		return fallback or "en"
	end
	lang = util.trim(lang)
	if lang:match("^[A-Za-z][A-Za-z0-9_%-]*$") and #lang <= 32 then
		return lang
	end
	log("ocr: rejecting unsafe engine lang '" .. tostring(lang) .. "', using '" .. tostring(fallback or "en") .. "'")
	return fallback or "en"
end

local function ocr_lang_for(map, label)
	if opts.ocr_lang and util.trim(opts.ocr_lang) ~= "" then
		return sanitize_engine_lang(util.trim(opts.ocr_lang), "en")
	end
	local from = util.trim(opts.lang_from or "en")
	if map[from] then
		return map[from]
	end
	log(
		"ocr: no "
			.. tostring(label or "backend")
			.. " mapping for '"
			.. from
			.. "', passing it through — set ocr_lang if the engine rejects it"
	)
	return sanitize_engine_lang(from, "en")
end

-- engine language for a backend; nil means auto
function M.backend_lang(name)
	name = name or (opts and opts.ocr_backend)
	if name == "tesseract" or name == "custom" then
		return ocr_lang_tesseract()
	elseif name == "easyocr" then
		return ocr_lang_for(EASYOCR_LANGS, "easyocr")
	elseif name == "paddleocr" then
		return ocr_lang_for(PADDLE_LANGS, "paddleocr")
	elseif name == "baiduocr" then
		return ocr_lang_for(BAIDU_LANGS, "baiduocr"):upper()
	end
	return nil
end

local function python_backend_recognize(backend_name, lang, image_path, raw_meta, one_shot_fn, cb)
	if daemon_enabled() then
		local model_dir = type(opts.ocr_model_dir) == "string" and util.expand_path(util.trim(opts.ocr_model_dir)) or ""
		local payload = {
			backend = backend_name,
			lang = lang or "",
			cuda = opts.ocr_cuda == true,
			threads = tonumber(opts.ocr_threads) or 4,
			model_dir = model_dir,
			image_path = image_path,
		}
		if raw_meta then
			payload.raw = {
				w = raw_meta.w,
				h = raw_meta.h,
				stride = raw_meta.stride,
				format = raw_meta.format,
			}
		end
		daemon_request(payload, function(text, err, transport_failed)
			if not transport_failed then
				cb(text, err)
				return
			end
			-- Transport/daemon failure: fall back to one-shot Python on an encoded image
			if raw_meta then
				preprocess_raw(raw_meta, "color", function(png_path, perr)
					if not png_path then
						cb(nil, perr or err)
						return
					end
					one_shot_fn(png_path, function(ot, oerr)
						cleanup(png_path)
						cb(ot, oerr)
					end)
				end)
			else
				one_shot_fn(image_path, cb)
			end
		end, false)
		return
	end
	if raw_meta then
		preprocess_raw(raw_meta, "color", function(png_path, perr)
			if not png_path then
				cb(nil, perr)
				return
			end
			one_shot_fn(png_path, function(ot, oerr)
				cleanup(png_path)
				cb(ot, oerr)
			end)
		end)
		return
	end
	one_shot_fn(image_path, cb)
end

M.register_backend("rapidocr", {
	label = "RapidOCR",
	preprocess_mode = "color",
	accepts_raw = true,
	recognize = function(image_path, cb, raw_meta)
		python_backend_recognize("rapidocr", "", image_path, raw_meta, function(img, ocb)
			python_one_shot(
				"import sys;from rapidocr_onnxruntime import RapidOCR;e=RapidOCR(use_cls=False,det_limit_type='max',det_limit_side_len=960);r,_=e(sys.argv[1],use_cls=False);"
					.. "print(' '.join([t[1] for t in (r or []) if len(t)>1 and t[1]]))",
				img,
				"rapidocr not installed.",
				ocb
			)
		end, cb)
	end,
})

M.register_backend("easyocr", {
	label = "EasyOCR",
	preprocess_mode = "color",
	accepts_raw = true,
	recognize = function(image_path, cb, raw_meta)
		local lang = ocr_lang_for(EASYOCR_LANGS, "easyocr")
		local gpu = opts.ocr_cuda and "True" or "False"
		python_backend_recognize("easyocr", lang, image_path, raw_meta, function(img, ocb)
			python_one_shot(
				"import sys;import easyocr;r=easyocr.Reader(['"
					.. lang
					.. "'],gpu="
					.. gpu
					.. ",quantize=True);"
					.. "print(' '.join(r.readtext(sys.argv[1],detail=0)))",
				img,
				"easyocr not installed.",
				ocb
			)
		end, cb)
	end,
})

M.register_backend("paddleocr", {
	label = "PaddleOCR",
	preprocess_mode = "color",
	accepts_raw = true,
	recognize = function(image_path, cb, raw_meta)
		local lang = ocr_lang_for(PADDLE_LANGS, "paddleocr")
		python_backend_recognize("paddleocr", lang, image_path, raw_meta, function(img, ocb)
			python_one_shot(
				"import sys;from paddleocr import PaddleOCR;e=PaddleOCR(lang='"
					.. lang
					.. "',use_doc_orientation_classify=False,use_doc_unwarping=False,use_textline_orientation=False);"
					.. "r=e.predict(sys.argv[1]);"
					.. "print(' '.join([t for res in (r or []) for t in res.get('rec_texts',[])]))",
				img,
				"paddleocr not installed. (lang codes vary by version — override with ocr_lang)",
				function(text, err)
					if err then
						local low = err:lower()
						if low:find("onednn", 1, true) or low:find("convertpirattribute", 1, true) then
							err = err
								.. " [CPU oneDNN bug in this paddlepaddle build — use ocr_backend=rapidocr on CPU, "
								.. "or a GPU build for paddleocr]"
						end
						ocb(nil, err)
						return
					end
					ocb(text)
				end
			)
		end, cb)
	end,
})

-- Baidu AI Cloud general OCR. Strictly opt-in (never used as a fallback).
local B64CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function base64_encode(data)
	local out = {}
	for i = 1, #data, 3 do
		local a, b, c = data:byte(i, i + 2)
		b = b or 0
		c = c or 0
		local n = a * 65536 + b * 256 + c
		local remain = #data - i + 1
		out[#out + 1] = B64CHARS:sub(math.floor(n / 262144) + 1, math.floor(n / 262144) + 1)
			.. B64CHARS:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
			.. (remain > 1 and B64CHARS:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1) or "=")
			.. (remain > 2 and B64CHARS:sub(n % 64 + 1, n % 64 + 1) or "=")
	end
	return table.concat(out)
end

local baidu_token = { value = nil, exp = 0 }

local function baidu_get_token(cb)
	if baidu_token.value and mp.get_time() < baidu_token.exp - 60 then
		cb(baidu_token.value)
		return
	end
	local ak = util.trim(opts.baiduocr_api_key or "")
	local sk = util.trim(opts.baiduocr_secret_key or "")
	if ak == "" or sk == "" then
		cb(nil, "baiduocr needs an API Key and Secret Key — set baiduocr_api_key / baiduocr_secret_key")
		return
	end
	if util.has_control_chars(ak) or util.has_control_chars(sk) then
		cb(nil, "baiduocr: invalid control characters in credentials")
		return
	end
	local body = "grant_type=client_credentials&client_id="
		.. util.url_encode(ak)
		.. "&client_secret="
		.. util.url_encode(sk)
	local cfg = table.concat({
		"url = " .. util.curl_config_quote("https://aip.baidubce.com/oauth/2.0/token"),
		"header = " .. util.curl_config_quote("Content-Type: application/x-www-form-urlencoded"),
		"data-raw = " .. util.curl_config_quote(body),
	}, "\n") .. "\n"
	mp.command_native_async({
		name = "subprocess",
		args = {
			"curl",
			"-sS",
			"-L",
			"--compressed",
			"--proto",
			"=http,https",
			"--proto-redir",
			"=http,https",
			"--max-time",
			"10",
			"-K",
			"-",
		},
		stdin_data = cfg,
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result, err)
		if not success or not result or result.status ~= 0 then
			cb(nil, util.trim((result and result.stderr) or err or "baidu token request failed"))
			return
		end
		local data = utils.parse_json(result.stdout or "")
		if type(data) ~= "table" or type(data.access_token) ~= "string" then
			local msg = type(data) == "table" and (data.error_description or data.error) or "invalid token response"
			cb(nil, "baidu token failed: " .. tostring(msg))
			return
		end
		baidu_token.value = data.access_token
		baidu_token.exp = mp.get_time() + (tonumber(data.expires_in) or 2592000)
		cb(baidu_token.value)
	end)
end

-- returns text, err, bad_token
local function baidu_parse_ocr(body)
	local data = utils.parse_json(body or "")
	if type(data) ~= "table" then
		return nil, "invalid response from baiduocr", false
	end
	if data.error_code then
		local code = tonumber(data.error_code) or 0
		local msg = tostring(data.error_msg or "unknown error")
		if code == 110 or code == 111 then
			return nil, "baiduocr: invalid access token (" .. msg .. ")", true
		end
		if code == 18 or code == 19 then
			return nil, "baiduocr quota exceeded (rate limit, code " .. code .. ")", false
		end
		return nil, "baiduocr: " .. msg .. " (code " .. code .. ")", false
	end
	if type(data.words_result) ~= "table" or #data.words_result == 0 then
		return nil, nil, false
	end
	local lines = {}
	for _, w in ipairs(data.words_result) do
		if type(w) == "table" and type(w.words) == "string" and w.words ~= "" then
			lines[#lines + 1] = w.words
		end
	end
	if #lines == 0 then
		return nil, nil, false
	end
	return table.concat(lines, "\n"), nil, false
end

M.register_backend("baiduocr", {
	label = "Baidu OCR",
	preprocess_mode = "color",
	recognize = function(image_path, cb)
		local f = io.open(image_path, "rb")
		if not f then
			cb(nil, "baiduocr: cannot read capture")
			return
		end
		local raw = f:read("*a")
		f:close()
		if not raw or raw == "" then
			cb(nil, "baiduocr: empty capture")
			return
		end
		local b64 = base64_encode(raw)
		local lang = ocr_lang_for(BAIDU_LANGS, "baiduocr"):upper()
		local attempted = 0
		local function attempt()
			attempted = attempted + 1
			baidu_get_token(function(token, terr)
				if not token then
					cb(nil, terr)
					return
				end
				local body = "image=" .. util.url_encode(b64) .. "&language_type=" .. util.url_encode(lang)
				local ocr_url = "https://aip.baidubce.com/rest/2.0/ocr/v1/general_basic?access_token="
					.. util.url_encode(token)
				local cfg = table.concat({
					"url = " .. util.curl_config_quote(ocr_url),
					"header = " .. util.curl_config_quote("Content-Type: application/x-www-form-urlencoded"),
					"data-raw = " .. util.curl_config_quote(body),
				}, "\n") .. "\n"
				mp.command_native_async({
					name = "subprocess",
					args = {
						"curl",
						"-sS",
						"-L",
						"--compressed",
						"--proto",
						"=http,https",
						"--proto-redir",
						"=http,https",
						"--max-time",
						"15",
						"-K",
						"-",
					},
					stdin_data = cfg,
					capture_stdout = true,
					capture_stderr = true,
					playback_only = false,
				}, function(success, result, err)
					if not success or not result or result.status ~= 0 then
						cb(nil, util.trim((result and result.stderr) or err or "baidu ocr request failed"))
						return
					end
					local text, perr, bad_token = baidu_parse_ocr(result.stdout or "")
					if bad_token and attempted < 2 then
						baidu_token.value = nil
						baidu_token.exp = 0
						attempt()
						return
					end
					if perr then
						cb(nil, perr)
						return
					end
					cb(M.normalize_text(text or ""))
				end)
			end)
		end
		attempt()
	end,
})

-- capture pipeline shared by all backends

local function run_backend_on_crop(backend, seq, raw_crop, target, cb)
	local function invoke(image_path, full_path, raw_meta)
		if seq ~= st.seq then
			cleanup(full_path)
			cleanup(image_path)
			return
		end
		log("ocr: recognizing with backend=" .. (backend.name or "?") .. " image=" .. image_path)
		local done = false
		local function finish(text, err)
			if done then
				return
			end
			done = true
			if seq ~= st.seq then
				cleanup(full_path)
				cleanup(image_path)
				return
			end
			st.busy = false
			st.last_run = mp.get_time()
			cleanup(full_path)
			cleanup(image_path)
			if err then
				log("ocr: backend error: " .. tostring(err))
				cb(nil, { backend = backend.name }, err)
				return
			end
			cb(text and text ~= "" and text or nil, { backend = backend.name })
		end
		local rok, rerr = pcall(backend.recognize, image_path, finish, raw_meta)
		if not rok then
			finish(nil, tostring(rerr))
		end
	end

	-- Fast path: use already-captured raw cropped bgr0 slice
	if raw_crop then
		if backend.accepts_raw and daemon_enabled() then
			local raw_path, werr = write_raw_file(raw_crop)
			if raw_path then
				invoke(raw_path, nil, raw_crop)
				return
			end
			log("ocr: raw write failed (" .. tostring(werr) .. "), falling back")
		end
		preprocess_raw(raw_crop, backend.preprocess_mode or "default", function(cropped, perr)
			if seq ~= st.seq then
				cleanup(cropped)
				return
			end
			if cropped then
				invoke(cropped, nil, nil)
				return
			end
			-- If ffmpeg isn't available to convert raw crop, fall back to screenshot-to-file
			log("ocr: raw preprocess fallback (" .. tostring(perr) .. ")")
			local full = tmp_path("-full.png")
			local ok, cerr = capture_frame(full, target)
			if not ok then
				st.busy = false
				cb(nil, nil, cerr)
				return
			end
			preprocess(full, backend.preprocess_mode or "default", function(img)
				invoke(img, full, nil)
			end)
		end)
		return
	end

	-- Fallback path when screenshot-raw is unavailable
	local full = tmp_path("-full.png")
	local ok, cerr = capture_frame(full, target)
	if not ok then
		st.busy = false
		cb(nil, nil, cerr)
		return
	end
	preprocess(full, backend.preprocess_mode or "default", function(cropped)
		invoke(cropped, full, nil)
	end)
end

-- single capture, preprocess, recognize; nil text means no text found
function M.recognize_now(cb)
	if st.busy then
		cb(nil, nil, "ocr busy")
		return
	end
	local backend = M.get_backend()
	if not backend then
		cb(
			nil,
			nil,
			"unknown ocr_backend '"
				.. tostring(opts.ocr_backend)
				.. "' (available: "
				.. table.concat(M.list_backends(), ", ")
				.. ")"
		)
		return
	end
	if not has_video() then
		cb(nil, nil, "no video loaded")
		return
	end
	st.busy = true
	st.seq = st.seq + 1
	local seq = st.seq
	local target = capture_target()
	local raw_crop = capture_raw_crop(target)
	if raw_crop then
		local fp = M.compute_frame_fingerprint(raw_crop)
		if fp then
			st.auto_prev_fp = fp
			st.auto_ocr_fp = fp
		end
	end
	run_backend_on_crop(backend, seq, raw_crop, target, cb)
end

-- Auto-OCR step: performs fast Lua-side 2-stage stability + diff gating on the
-- subtitle region before invoking the active OCR backend on the same capture.
-- cb(result_table) where result_table.status is "busy"|"skip"|"unstable"|"unchanged"|"ok"|"error"
function M.check_and_recognize(req_opts, cb)
	if type(req_opts) == "function" then
		cb = req_opts
		req_opts = nil
	end
	req_opts = req_opts or {}
	if st.busy then
		cb({ status = "busy" })
		return
	end
	local backend = M.get_backend()
	if not backend then
		cb({
			status = "error",
			err = "unknown ocr_backend '"
				.. tostring(opts.ocr_backend)
				.. "' (available: "
				.. table.concat(M.list_backends(), ", ")
				.. ")",
		})
		return
	end
	if not has_video() then
		cb({ status = "skip" })
		return
	end

	local target = req_opts.target or capture_target()
	local force = req_opts.force == true
	local method = type(opts.ocr_auto_method) == "string" and util.trim(opts.ocr_auto_method):lower() or "analysis"
	local raw_crop = capture_raw_crop(target)

	if not force and method == "analysis" and raw_crop then
		local fp = M.compute_frame_fingerprint(raw_crop)
		if fp then
			local stable_thresh = tonumber(opts.ocr_stable_sim) or 0.80
			local diff_thresh = tonumber(opts.ocr_diff_sim) or 0.93
			if st.auto_prev_fp then
				local stable_sim = M.compare_fingerprints(fp, st.auto_prev_fp)
				st.auto_prev_fp = fp
				if stable_sim < stable_thresh then
					cb({ status = "unstable", stable_sim = stable_sim })
					return
				end
			else
				st.auto_prev_fp = fp
			end
			if st.auto_ocr_fp then
				local diff_sim = M.compare_fingerprints(fp, st.auto_ocr_fp)
				if diff_sim >= diff_thresh then
					cb({ status = "unchanged", diff_sim = diff_sim })
					return
				end
			end
			st.auto_ocr_fp = fp
		end
	elseif not force and (method == "period" or not raw_crop) then
		local interval = tonumber(opts.ocr_auto_interval) or 0.3
		if interval < 0.1 then
			interval = 0.1
		end
		local now = mp.get_time() or 0
		if st.auto_last_run > 0 and (now - st.auto_last_run) < interval then
			cb({ status = "unchanged" })
			return
		end
		st.auto_last_run = now
	elseif force and raw_crop then
		local fp = M.compute_frame_fingerprint(raw_crop)
		if fp then
			st.auto_prev_fp = fp
			st.auto_ocr_fp = fp
		end
	end

	st.busy = true
	st.seq = st.seq + 1
	local seq = st.seq
	run_backend_on_crop(backend, seq, raw_crop, target, function(text, info, err)
		if err then
			cb({ status = "error", err = err, backend = info and info.backend })
			return
		end
		cb({ status = "ok", text = text, backend = info and info.backend })
	end)
end

function M.cancel()
	st.seq = st.seq + 1
	st.busy = false
end

return M
