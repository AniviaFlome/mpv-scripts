-- Backend definitions, binary probing, engine resolution, and CLI argv builders.
local M = {}

M.AUDIO_ENGINES = { "suba", "alass", "ffsubsync", "auto", "ask" }
M.SUB_ENGINES = { "alass", "ffsubsync", "auto", "ask" }

M.AUDIO_PRIORITY = { "suba", "alass", "ffsubsync" }
M.SUB_PRIORITY = { "alass", "ffsubsync" }

M.CAPABILITIES = {
	suba = { audio = true, sub = false },
	alass = { audio = true, sub = true },
	ffsubsync = { audio = true, sub = true },
}

local probe_cache = {}
local bin_cache = {}

local function expand_home(path)
	if type(path) ~= "string" then
		return path
	end
	if path:sub(1, 2) == "~/" or path:sub(1, 2) == "~\\" then
		local home = os.getenv("HOME") or os.getenv("USERPROFILE")
		if home and home ~= "" then
			return home .. path:sub(2)
		end
	end
	return path
end

M.expand_home = expand_home

local function file_exists(path)
	local f = io.open(path, "r")
	if f then
		local data, err = f:read(1)
		f:close()
		return data ~= nil or err == nil
	end
	return false
end

local function default_probe(bin)
	if type(bin) ~= "string" or bin == "" then
		return false
	end
	bin = expand_home(bin)
	if bin:find("/", 1, true) or bin:find("\\", 1, true) then
		return file_exists(bin)
	end
	local path_env = os.getenv("PATH")
	if type(path_env) ~= "string" or path_env == "" then
		return false
	end
	local is_win = package.config:sub(1, 1) == "\\"
	local sep = is_win and ";" or ":"
	local slash = is_win and "\\" or "/"
	local pattern = "[^" .. sep .. "]+"
	for dir in path_env:gmatch(pattern) do
		if dir ~= "" then
			local base = (dir:sub(-1) == "/" or dir:sub(-1) == "\\") and (dir .. bin) or (dir .. slash .. bin)
			if file_exists(base) then
				return true
			end
			if is_win and not bin:lower():match("%.exe$") and file_exists(base .. ".exe") then
				return true
			end
		end
	end
	return false
end

function M.clear_cache()
	probe_cache = {}
	bin_cache = {}
end

function M.resolve_bin(engine, opts, probe_fn)
	opts = opts or {}
	local probe = probe_fn or default_probe

	if engine == "suba" then
		local bin = (opts.suba_path and opts.suba_path ~= "") and expand_home(opts.suba_path) or "suba"
		return bin
	elseif engine == "alass" then
		if opts.alass_path and opts.alass_path ~= "" then
			return expand_home(opts.alass_path)
		end
		if not probe_fn and bin_cache.alass then
			return bin_cache.alass
		end
		local chosen = "alass-cli"
		local found = false
		if probe("alass-cli") then
			chosen = "alass-cli"
			found = true
		elseif probe("alass") then
			chosen = "alass"
			found = true
		end
		if not probe_fn then
			bin_cache.alass = chosen
			probe_cache.alass = found
		end
		return chosen, found
	elseif engine == "ffsubsync" then
		local bin = (opts.ffsubsync_path and opts.ffsubsync_path ~= "") and expand_home(opts.ffsubsync_path)
			or "ffsubsync"
		return bin
	end
	return nil
end

function M.is_available(engine, opts, probe_fn)
	if not M.CAPABILITIES[engine] then
		return false
	end
	if not probe_fn and probe_cache[engine] ~= nil then
		return probe_cache[engine]
	end
	local probe = probe_fn or default_probe
	local bin, already_probed = M.resolve_bin(engine, opts, probe)
	local ok
	if already_probed ~= nil then
		ok = already_probed
	else
		ok = bin ~= nil and probe(bin) == true
	end
	if not probe_fn then
		probe_cache[engine] = ok
	end
	return ok
end

function M.probe_all(opts, probe_fn)
	local result = {}
	for _, eng in ipairs(M.AUDIO_PRIORITY) do
		result[eng] = M.is_available(eng, opts, probe_fn)
	end
	return result
end

function M.resolve_engine(mode, configured, opts, probe_fn)
	local priority = (mode == "sub") and M.SUB_PRIORITY or M.AUDIO_PRIORITY

	if configured == "auto" then
		for _, eng in ipairs(priority) do
			if M.is_available(eng, opts, probe_fn) then
				return eng, nil
			end
		end
		return nil, "No supported sync backend found in PATH"
	end

	local cap = M.CAPABILITIES[configured]
	if not cap then
		return nil, "Unknown sync engine: " .. tostring(configured)
	end
	if mode == "sub" and not cap.sub then
		return nil, configured .. " does not support subtitle-to-subtitle sync"
	end
	if mode == "audio" and not cap.audio then
		return nil, configured .. " does not support audio sync"
	end
	return configured, nil
end

function M.output_extension(engine, input_ext)
	local ext = tostring(input_ext or "srt"):lower():gsub("^%.", "")
	if ext == "" then
		ext = "srt"
	end
	if engine == "suba" then
		if ext == "srt" or ext == "vtt" then
			return ext, false
		end
		return "srt", true
	end
	return ext, false
end

function M.build_args(engine, params, opts, probe_fn)
	opts = opts or {}
	local bin = M.resolve_bin(engine, opts, probe_fn)
	if not bin then
		return nil, "Unknown sync engine: " .. tostring(engine)
	end

	local ref_path = params.ref_path
	local input_sub = params.input_sub
	local output_sub = params.output_sub

	if engine == "suba" then
		if params.mode == "sub" then
			return nil, "suba does not support subtitle-to-subtitle sync"
		end
		local args = { bin, input_sub, ref_path, "-o", output_sub }
		if type(opts.suba_model) == "string" and opts.suba_model ~= "" then
			args[#args + 1] = "-m"
			args[#args + 1] = expand_home(opts.suba_model)
		end
		local dur = tonumber(opts.suba_duration) or 0
		if dur > 0 then
			args[#args + 1] = "-d"
			args[#args + 1] = tostring(dur)
		end
		local thresh = tonumber(opts.suba_threshold) or 0
		if thresh > 0 then
			args[#args + 1] = "--threshold"
			args[#args + 1] = tostring(thresh)
		end
		return args, nil
	elseif engine == "alass" then
		local args = { bin, ref_path, input_sub, output_sub }
		if opts.alass_no_splits then
			args[#args + 1] = "--no-splits"
		end
		local penalty = tonumber(opts.alass_split_penalty) or 0
		if penalty > 0 then
			args[#args + 1] = "--split-penalty"
			args[#args + 1] = tostring(penalty)
		end
		return args, nil
	elseif engine == "ffsubsync" then
		local args = { bin, ref_path, "-i", input_sub, "-o", output_sub }
		if type(opts.ffsubsync_vad) == "string" and opts.ffsubsync_vad ~= "" then
			args[#args + 1] = "--vad"
			args[#args + 1] = opts.ffsubsync_vad
		end
		local max_off = tonumber(opts.ffsubsync_max_offset) or 0
		if max_off > 0 then
			args[#args + 1] = "--max-offset-seconds"
			args[#args + 1] = tostring(max_off)
		end
		if opts.ffsubsync_gss then
			args[#args + 1] = "--gss"
		end
		return args, nil
	end

	return nil, "Unsupported engine: " .. tostring(engine)
end

return M
