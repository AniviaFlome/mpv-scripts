-- Deterministic mock of mpv's Lua scripting environment for unit/integration tests.
local M = {}

-- Minimal RFC 8259 JSON parser & serializer for mp.utils mock
local function json_skip_ws(s, i)
	local _, e = s:find("^[ \t\r\n]*", i)
	return (e or i - 1) + 1
end

local json_parse_value

local function json_parse_string(s, i)
	i = i + 1 -- skip opening "
	local out = {}
	local n = #s
	while i <= n do
		local c = s:sub(i, i)
		if c == '"' then
			return table.concat(out), i + 1
		elseif c == "\\" then
			i = i + 1
			local esc = s:sub(i, i)
			if esc == '"' or esc == "\\" or esc == "/" then
				out[#out + 1] = esc
			elseif esc == "b" then
				out[#out + 1] = "\b"
			elseif esc == "f" then
				out[#out + 1] = "\f"
			elseif esc == "n" then
				out[#out + 1] = "\n"
			elseif esc == "r" then
				out[#out + 1] = "\r"
			elseif esc == "t" then
				out[#out + 1] = "\t"
			elseif esc == "u" then
				local hex = s:sub(i + 1, i + 4)
				local cp = tonumber(hex, 16)
				if not cp then
					return nil, i
				end
				i = i + 4
				if cp < 0x80 then
					out[#out + 1] = string.char(cp)
				elseif cp < 0x800 then
					out[#out + 1] = string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
				else
					out[#out + 1] = string.char(
						0xE0 + math.floor(cp / 4096),
						0x80 + math.floor(cp / 64) % 64,
						0x80 + cp % 64
					)
				end
			else
				return nil, i
			end
			i = i + 1
		else
			out[#out + 1] = c
			i = i + 1
		end
	end
	return nil, i
end

local function json_parse_array(s, i)
	i = json_skip_ws(s, i + 1)
	local arr = {}
	if s:sub(i, i) == "]" then
		return arr, i + 1
	end
	while i <= #s do
		local v, nxt = json_parse_value(s, i)
		if nxt == nil then
			return nil, nil
		end
		arr[#arr + 1] = v
		i = json_skip_ws(s, nxt)
		local sep = s:sub(i, i)
		if sep == "]" then
			return arr, i + 1
		elseif sep ~= "," then
			return nil, nil
		end
		i = json_skip_ws(s, i + 1)
	end
	return nil, nil
end

local function json_parse_object(s, i)
	i = json_skip_ws(s, i + 1)
	local obj = {}
	if s:sub(i, i) == "}" then
		return obj, i + 1
	end
	while i <= #s do
		if s:sub(i, i) ~= '"' then
			return nil, nil
		end
		local k, nxt = json_parse_string(s, i)
		if not k then
			return nil, nil
		end
		i = json_skip_ws(s, nxt)
		if s:sub(i, i) ~= ":" then
			return nil, nil
		end
		i = json_skip_ws(s, i + 1)
		local v
		v, nxt = json_parse_value(s, i)
		if nxt == nil then
			return nil, nil
		end
		obj[k] = v
		i = json_skip_ws(s, nxt)
		local sep = s:sub(i, i)
		if sep == "}" then
			return obj, i + 1
		elseif sep ~= "," then
			return nil, nil
		end
		i = json_skip_ws(s, i + 1)
	end
	return nil, nil
end

json_parse_value = function(s, i)
	i = json_skip_ws(s, i)
	local c = s:sub(i, i)
	if c == '"' then
		return json_parse_string(s, i)
	elseif c == "{" then
		return json_parse_object(s, i)
	elseif c == "[" then
		return json_parse_array(s, i)
	elseif s:sub(i, i + 3) == "true" then
		return true, i + 4
	elseif s:sub(i, i + 4) == "false" then
		return false, i + 5
	elseif s:sub(i, i + 3) == "null" then
		return nil, i + 4
	else
		local num_s = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", i)
		if num_s and num_s ~= "" then
			local num = tonumber(num_s)
			if num then
				return num, i + #num_s
			end
		end
	end
	return nil, nil
end

function M.parse_json(s)
	if type(s) ~= "string" then
		return nil, "not a string"
	end
	local v, nxt = json_parse_value(s, 1)
	if nxt == nil then
		return nil, "parse error"
	end
	nxt = json_skip_ws(s, nxt)
	if nxt <= #s then
		return nil, "trailing garbage"
	end
	return v
end

local function json_quote(s)
	return '"'
		.. s:gsub('[%c"\\]', function(c)
			if c == '"' then
				return '\\"'
			elseif c == "\\" then
				return "\\\\"
			elseif c == "\n" then
				return "\\n"
			elseif c == "\r" then
				return "\\r"
			elseif c == "\t" then
				return "\\t"
			else
				return string.format("\\u%04x", c:byte())
			end
		end)
		.. '"'
end

function M.format_json(v)
	local t = type(v)
	if t == "string" then
		return json_quote(v)
	elseif t == "number" or t == "boolean" then
		return tostring(v)
	elseif t == "nil" then
		return "null"
	elseif t == "table" then
		local is_arr = true
		local max_k = 0
		local count = 0
		for k in pairs(v) do
			count = count + 1
			if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
				is_arr = false
				break
			end
			if k > max_k then
				max_k = k
			end
		end
		if is_arr and count > 0 and max_k == count then
			local parts = {}
			for i = 1, count do
				parts[i] = M.format_json(v[i])
			end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local parts = {}
		for k, val in pairs(v) do
			parts[#parts + 1] = json_quote(tostring(k)) .. ":" .. M.format_json(val)
		end
		return "{" .. table.concat(parts, ",") .. "}"
	end
	return "null"
end

function M.new()
	local env = {
		time = 0,
		osd_w = 1920,
		osd_h = 1080,
		props = {},
		observers = {},
		events = {},
		messages = {},
		bindings = {},
		binding_order = {},
		overlays = {},
		timers = {},
		osd_messages = {},
		commands = {},
		subprocesses = {},
		aborted_handles = {},
		subprocess_handler = nil,
		commandv_handler = nil,
		overlay_bounds_fn = nil,
		input_calls = {},
		opt_overrides = {},
	}

	local mp = {}

	function mp.get_time()
		return env.time
	end

	function mp.get_osd_size()
		return env.osd_w, env.osd_h
	end

	function mp.osd_message(text, duration)
		env.osd_messages[#env.osd_messages + 1] = { text = text, duration = duration }
	end

	function mp.get_property(name, def)
		local v = env.props[name]
		if v == nil then
			return def
		end
		return tostring(v)
	end

	function mp.get_property_number(name, def)
		local v = env.props[name]
		if v == nil then
			return def
		end
		local n = tonumber(v)
		if n == nil then
			return def
		end
		return n
	end

	function mp.get_property_native(name, def)
		local v = env.props[name]
		if v == nil then
			return def
		end
		return v
	end

	function mp.set_property(name, val)
		env.props[name] = val
		for _, obs in ipairs(env.observers[name] or {}) do
			obs.fn(name, val)
		end
		return true
	end

	function mp.observe_property(name, fmt, fn)
		env.observers[name] = env.observers[name] or {}
		env.observers[name][#env.observers[name] + 1] = { fmt = fmt, fn = fn }
	end

	function mp.register_event(name, fn)
		env.events[name] = env.events[name] or {}
		env.events[name][#env.events[name] + 1] = fn
	end

	function mp.register_script_message(name, fn)
		env.messages[name] = fn
	end

	local function remove_binding_order(name)
		for i = #env.binding_order, 1, -1 do
			if env.binding_order[i] == name then
				table.remove(env.binding_order, i)
			end
		end
	end

	local function add_bind(key, name, fn, flags, forced)
		remove_binding_order(name)
		env.binding_order[#env.binding_order + 1] = name
		env.bindings[name] = { key = key, name = name, fn = fn, flags = flags, forced = forced }
	end

	function mp.add_key_binding(key, name, fn, flags)
		add_bind(key, name, fn, flags, false)
	end

	function mp.add_forced_key_binding(key, name, fn, flags)
		add_bind(key, name, fn, flags, true)
	end

	function mp.remove_key_binding(name)
		env.bindings[name] = nil
		remove_binding_order(name)
	end

	function mp.create_osd_overlay(fmt)
		local ov = {
			format = fmt,
			data = "",
			res_x = 0,
			res_y = 0,
			hidden = false,
			compute_bounds = false,
			removed = false,
			updates = {},
		}
		function ov:update()
			self.removed = false
			self.updates[#self.updates + 1] = {
				data = self.data,
				compute_bounds = self.compute_bounds,
				hidden = self.hidden,
				res_x = self.res_x,
				res_y = self.res_y,
			}
			if self.compute_bounds then
				if env.overlay_bounds_fn then
					return env.overlay_bounds_fn(self)
				end
				return { x0 = 500, y0 = 300, x1 = 900, y1 = 420 }
			end
			return {}
		end
		function ov:remove()
			self.removed = true
			self.data = ""
		end
		env.overlays[#env.overlays + 1] = ov
		return ov
	end

	function mp.add_timeout(sec, fn)
		local t = {
			due = env.time + (sec or 0),
			fn = fn,
			killed = false,
			periodic = false,
			interval = sec or 0,
		}
		function t:kill()
			self.killed = true
		end
		env.timers[#env.timers + 1] = t
		return t
	end

	function mp.add_periodic_timer(sec, fn)
		local t = {
			due = env.time + (sec or 0),
			fn = fn,
			killed = false,
			periodic = true,
			interval = sec or 0,
		}
		function t:kill()
			self.killed = true
		end
		env.timers[#env.timers + 1] = t
		return t
	end

	function mp.commandv(...)
		local args = { ... }
		env.commands[#env.commands + 1] = args
		if env.commandv_handler then
			return env.commandv_handler(args)
		end
	end

	function mp.command_native(tbl)
		env.subprocesses[#env.subprocesses + 1] = tbl
		if env.subprocess_handler then
			local ok, res = env.subprocess_handler(tbl, false)
			return res
		end
		return { status = 0, stdout = "", stderr = "" }
	end

	function mp.command_native_async(tbl, cb)
		env.subprocesses[#env.subprocesses + 1] = tbl
		local handle = { id = #env.subprocesses, tbl = tbl }
		if env.subprocess_handler then
			local res_or_deferred = env.subprocess_handler(tbl, true, cb)
			if type(res_or_deferred) == "table" and cb then
				cb(res_or_deferred.success ~= false, res_or_deferred.result, res_or_deferred.err)
			end
			return handle
		end
		if cb then
			cb(true, { status = 0, stdout = "", stderr = "" }, nil)
		end
		return handle
	end

	function mp.abort_async_command(handle)
		env.aborted_handles[#env.aborted_handles + 1] = handle
	end

	local mp_utils = {
		parse_json = M.parse_json,
		format_json = M.format_json,
		getpid = function()
			return 4242
		end,
	}

	local mp_options = {
		read_options = function(opts, name)
			local ov = env.opt_overrides[name]
			if ov then
				for k, v in pairs(ov) do
					opts[k] = v
				end
			end
		end,
	}

	local mp_msg = {
		info = function() end,
		warn = function() end,
		error = function(m)
			env.last_error = m
		end,
		debug = function() end,
	}

	local mp_input = {
		select = function(cfg)
			env.input_calls[#env.input_calls + 1] = { kind = "select", cfg = cfg }
		end,
		get = function(cfg)
			env.input_calls[#env.input_calls + 1] = { kind = "get", cfg = cfg }
		end,
		terminate = function()
			env.input_calls[#env.input_calls + 1] = { kind = "terminate" }
		end,
	}

	function env.fire_event(name)
		for _, fn in ipairs(env.events[name] or {}) do
			fn()
		end
	end

	function env.advance(dt)
		env.time = env.time + dt
		local ran = true
		local guard = 0
		while ran and guard < 200 do
			ran = false
			guard = guard + 1
			local list = {}
			for _, t in ipairs(env.timers) do
				if not t.killed and t.due <= env.time then
					list[#list + 1] = t
				end
			end
			for _, t in ipairs(list) do
				if not t.killed then
					if t.periodic then
						t.due = env.time + t.interval
					else
						t.killed = true
					end
					t.fn()
					ran = true
				end
			end
		end
	end

	-- Simulate mpv key dispatch: explicit forced bindings override any_unicode;
	-- any_unicode only receives printable unicode keys (not BS/DEL/ENTER/KP_ENTER/ESC).
	local NON_UNICODE = {
		ESC = true,
		ENTER = true,
		KP_ENTER = true,
		BS = true,
		DEL = true,
		UP = true,
		DOWN = true,
		LEFT = true,
		RIGHT = true,
		MBTN_LEFT = true,
		MBTN_RIGHT = true,
		MBTN_MID = true,
	}

	function env.press_key(key_name, key_text)
		-- 1. Forced exact binding (LIFO, matching mpv's stacking order)
		for i = #env.binding_order, 1, -1 do
			local b = env.bindings[env.binding_order[i]]
			if b and b.forced and b.key == key_name then
				local complex = type(b.flags) == "table" and b.flags.complex
				if complex then
					b.fn({ event = "down", key_name = key_name, key_text = key_text or key_name })
				else
					b.fn()
				end
				return b.name
			end
		end
		-- 2. Forced any_unicode (only for unicode text keys!)
		if not NON_UNICODE[key_name] then
			local txt = key_text
			if txt == nil then
				if key_name == "SPACE" then
					txt = " "
				elseif #key_name >= 1 then
					txt = key_name
				end
			end
			for i = #env.binding_order, 1, -1 do
				local b = env.bindings[env.binding_order[i]]
				if b and b.forced and b.key == "any_unicode" then
					b.fn({ event = "down", key_name = key_name, key_text = txt })
					return b.name
				end
			end
		end
		-- 3. Normal exact binding (LIFO)
		for i = #env.binding_order, 1, -1 do
			local b = env.bindings[env.binding_order[i]]
			if b and not b.forced and b.key == key_name then
				local complex = type(b.flags) == "table" and b.flags.complex
				if complex then
					b.fn({ event = "down", key_name = key_name, key_text = key_text or key_name })
				else
					b.fn()
				end
				return b.name
			end
		end
		return nil
	end

	function env.install()
		package.loaded["mp"] = mp
		package.loaded["mp.utils"] = mp_utils
		package.loaded["mp.options"] = mp_options
		package.loaded["mp.msg"] = mp_msg
		package.loaded["mp.input"] = mp_input
		for _, mod in ipairs({
			"util",
			"cache",
			"layout",
			"render",
			"providers",
			"timeline",
			"ocr",
			"search",
			"translate",
			"menu",
			"mode_gui",
		}) do
			package.loaded[mod] = nil
		end
	end

	env.mp = mp
	env.mp_utils = mp_utils
	return env
end

return M
