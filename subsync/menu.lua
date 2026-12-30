-- Interactive boxed ASS OSD overlay GUI (autosubsync-mpv style).
local mp = require("mp")

local M = {}

local function ass_escape(s)
	if type(s) ~= "string" then
		return ""
	end
	s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
	s = s:gsub("\\", "\\\226\128\139")
	s = s:gsub("{", "\\{"):gsub("}", "\\}")
	s = s:gsub("\n", "\\N")
	return s
end

local function ass_sanitize_tag(s, fallback)
	if type(s) ~= "string" then
		return fallback or ""
	end
	local clean = s:gsub("[{}\\\r\n]", ""):gsub("^%s+", ""):gsub("%s+$", "")
	if clean == "" then
		return fallback or ""
	end
	return clean
end

local function hex_to_ass_bgr(hex, fallback)
	if type(hex) == "string" then
		local r, g, b = hex:match("^#?(%x%x)(%x%x)(%x%x)$")
		if r and g and b then
			return "&H" .. b:upper() .. g:upper() .. r:upper() .. "&"
		end
	end
	return fallback or "&HF7A6CB&"
end

function M.new(opts, callbacks)
	local overlay = mp.create_osd_overlay("ass-events")
	overlay.res_x = 1280
	overlay.res_y = 720

	local active = false
	local view = "main" -- "main" | "pick_ref_sub" | "pick_engine" | "manual"
	local cursor = 1
	local items = {}
	local bound_names = {}

	local self = {}

	local function get_items()
		if view == "pick_ref_sub" then
			return callbacks.get_ref_sub_items()
		elseif view == "pick_engine" then
			return callbacks.get_engine_items()
		elseif view == "manual" then
			return callbacks.get_manual_items()
		end
		return callbacks.get_main_items()
	end

	local function clamp_cursor()
		if #items == 0 then
			cursor = 1
		elseif cursor < 1 then
			cursor = 1
		elseif cursor > #items then
			cursor = #items
		end
	end

	local render

	local function move_cursor(delta)
		if #items == 0 then
			cursor = 1
		else
			cursor = ((cursor - 1 + delta) % #items) + 1
		end
		render()
	end

	render = function()
		if not active then
			return
		end
		items = get_items()
		clamp_cursor()

		local pos_x = tonumber(opts.pos_x) or 50
		local pos_y = tonumber(opts.pos_y) or 50
		local rect_w = math.max(200, tonumber(opts.rect_width) or 420)
		local rect_h = math.max(28, tonumber(opts.rect_height) or 40)
		local font = ass_sanitize_tag(opts.font, "sans-serif")
		local fs = math.max(12, tonumber(opts.font_size) or 22)
		local pad_x = 12
		local pad_y = math.max(4, math.floor((rect_h - fs) / 2))

		local active_bg = hex_to_ass_bgr(opts.accent, "&HF7A6CB&")
		local inactive_bg = hex_to_ass_bgr(opts.inactive_color, "&H443231&")
		local border_col = hex_to_ass_bgr(opts.border_color, "&H1B1111&")
		local text_col = hex_to_ass_bgr(opts.text_color, "&HF4D6CD&")
		local active_text_col = hex_to_ass_bgr(opts.active_text_color, "&H1B1111&")
		local disabled_col = "&H86706C&"

		local title = "Subsync"
		if view == "pick_ref_sub" then
			title = "Subsync — Select Reference Subtitle"
		elseif view == "pick_engine" then
			title = "Subsync — Select Engine"
		elseif view == "manual" then
			title = "Subsync — Manual 2-Point Sync"
		end

		local events = {}

		-- Title bar above menu boxes
		events[#events + 1] = string.format(
			"{\\an7\\pos(%d,%d)\\fn%s\\fs%d\\b1\\bord2\\shad0\\1c%s\\3c%s}%s",
			pos_x,
			math.max(8, pos_y - fs - 10),
			font,
			fs,
			active_bg,
			border_col,
			ass_escape(title)
		)

		if #items == 0 then
			events[#events + 1] = string.format(
				"{\\an7\\pos(%d,%d)\\bord2\\shad0\\1c%s\\1a&H10&\\3c%s\\p1}m 0 0 l %d 0 l %d %d l 0 %d{\\p0}",
				pos_x,
				pos_y,
				inactive_bg,
				border_col,
				rect_w,
				rect_w,
				rect_h,
				rect_h
			)
			events[#events + 1] = string.format(
				"{\\an7\\pos(%d,%d)\\fn%s\\fs%d\\bord1\\shad0\\1c%s\\3c%s}(no items available)",
				pos_x + pad_x,
				pos_y + pad_y,
				font,
				fs,
				disabled_col,
				border_col
			)
		else
			for i, item in ipairs(items) do
				local selected = (i == cursor)
				local disabled = item.disabled == true
				local y0 = (i - 1) * rect_h
				local y1 = i * rect_h
				local bg = selected and active_bg or inactive_bg
				local fg = text_col
				if selected then
					fg = active_text_col
				elseif disabled then
					fg = disabled_col
				end
				-- Filled rectangle row (autosubsync-mpv style)
				events[#events + 1] = string.format(
					"{\\an7\\pos(%d,%d)\\bord2\\shad0\\1c%s\\1a&H10&\\3c%s\\p1}m 0 %d l %d %d l %d %d l 0 %d{\\p0}",
					pos_x,
					pos_y,
					bg,
					border_col,
					y0,
					rect_w,
					y0,
					rect_w,
					y1,
					y1
				)

				-- Row text
				events[#events + 1] = string.format(
					"{\\an7\\pos(%d,%d)\\fn%s\\fs%d%s\\bord%d\\shad0\\1c%s\\3c%s}%s",
					pos_x + pad_x,
					pos_y + y0 + pad_y,
					font,
					fs,
					selected and "\\b1" or "",
					selected and 0 or 1,
					fg,
					border_col,
					ass_escape(item.label)
				)
			end
		end

		local status = callbacks.get_status and callbacks.get_status() or nil
		if status and status ~= "" then
			local status_y = pos_y + math.max(1, #items) * rect_h + 10
			events[#events + 1] = string.format(
				"{\\an7\\pos(%d,%d)\\fn%s\\fs%d\\bord2\\shad0\\1c%s\\3c%s}%s",
				pos_x,
				status_y,
				font,
				math.max(12, math.floor(fs * 0.85)),
				active_bg,
				border_col,
				ass_escape(status)
			)
		end

		overlay.data = table.concat(events, "\n")
		overlay:update()
	end

	local function activate(idx, dir)
		local item = items[idx]
		if not item or item.disabled then
			return
		end
		if dir and item.on_cycle then
			item.on_cycle(dir)
			render()
		elseif item.on_select then
			item.on_select()
			if active then
				render()
			end
		end
	end

	local function bind(key, name, fn)
		if type(key) ~= "string" or key == "" then
			return
		end
		mp.add_forced_key_binding(key, name, fn)
		bound_names[#bound_names + 1] = name
	end

	local function unbind_all()
		for _, name in ipairs(bound_names) do
			mp.remove_key_binding(name)
		end
		bound_names = {}
	end

	function self.close()
		if not active then
			return
		end
		active = false
		view = "main"
		cursor = 1
		unbind_all()
		overlay:remove()
	end

	function self.set_view(new_view)
		view = new_view or "main"
		cursor = 1
		if active then
			render()
		end
	end

	function self.refresh()
		if active then
			render()
		end
	end

	function self.is_open()
		return active
	end

	function self.open(initial_view)
		if active then
			self.close()
			return
		end
		active = true
		view = initial_view or "main"
		cursor = 1

		bind("j", "subsync-down-j", function()
			move_cursor(1)
		end)
		bind("DOWN", "subsync-down-arrow", function()
			move_cursor(1)
		end)
		bind("WHEEL_DOWN", "subsync-wheel-down", function()
			move_cursor(1)
		end)
		bind("k", "subsync-up-k", function()
			move_cursor(-1)
		end)
		bind("UP", "subsync-up-arrow", function()
			move_cursor(-1)
		end)
		bind("WHEEL_UP", "subsync-wheel-up", function()
			move_cursor(-1)
		end)
		bind("ENTER", "subsync-enter", function()
			activate(cursor)
		end)
		bind("SPACE", "subsync-space", function()
			activate(cursor)
		end)
		bind("MBTN_LEFT", "subsync-mbtn-left", function()
			activate(cursor)
		end)
		bind("RIGHT", "subsync-right", function()
			local item = items[cursor]
			if item and item.on_cycle then
				activate(cursor, 1)
			else
				activate(cursor)
			end
		end)
		bind("l", "subsync-l", function()
			local item = items[cursor]
			if item and item.on_cycle then
				activate(cursor, 1)
			else
				activate(cursor)
			end
		end)
		bind("LEFT", "subsync-left", function()
			local item = items[cursor]
			if item and item.on_cycle then
				activate(cursor, -1)
			elseif view ~= "main" then
				self.set_view("main")
			else
				self.close()
			end
		end)
		bind("h", "subsync-h", function()
			local item = items[cursor]
			if item and item.on_cycle then
				activate(cursor, -1)
			elseif view ~= "main" then
				self.set_view("main")
			else
				self.close()
			end
		end)
		bind("ESC", "subsync-esc", function()
			if view ~= "main" then
				self.set_view("main")
			else
				self.close()
			end
		end)
		bind("MBTN_RIGHT", "subsync-mbtn-right", function()
			if view ~= "main" then
				self.set_view("main")
			else
				self.close()
			end
		end)
		bind("q", "subsync-q", function()
			self.close()
		end)
		if
			type(opts.key_menu) == "string"
			and opts.key_menu ~= ""
			and opts.key_menu ~= "q"
			and opts.key_menu ~= "ESC"
		then
			bind(opts.key_menu, "subsync-close-toggle", function()
				self.close()
			end)
		end

		for i = 1, 9 do
			bind(tostring(i), "subsync-num-" .. i, function()
				if items[i] and not items[i].disabled then
					cursor = i
					activate(i)
				end
			end)
		end

		render()
	end

	return self
end

return M
