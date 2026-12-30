-- Interactive boxed ASS OSD Mode & Quick-Actions GUI
local mp = require("mp")
local util = require("util")

local M = {}

local VIRT_W = 1280
local VIRT_H = 720

local opts = nil
local actions = {}
local overlay = nil

local active = false
local cursor = 1
local items = {}
local row_rects = {}
local bound_names = {}

local function current_mode()
	if type(actions.get_state) == "function" then
		return actions.get_state() or "off"
	end
	return "off"
end

local function provider_badge()
	local prov = tostring((opts and opts.provider) or "")
	if prov == "ollama" then
		local model = opts and type(opts.ollama_model) == "string" and util.trim(opts.ollama_model) or ""
		if model ~= "" then
			prov = "ollama:" .. model
		end
	end
	local from = tostring((opts and opts.lang_from) or "")
	local to = tostring((opts and opts.lang_to) or "")
	return prov .. " | " .. from .. " → " .. to
end

local function build_items()
	local show_key = (opts and opts.key_show_translation ~= "" and opts.key_show_translation) or "show"
	local from = tostring((opts and opts.lang_from) or "")
	local to = tostring((opts and opts.lang_to) or "")
	return {
		{
			kind = "mode",
			id = "off",
			key = "1",
			label = "Off",
			desc = "Disable translation",
		},
		{
			kind = "mode",
			id = "dict",
			key = "2",
			label = "Hover Dictionary",
			desc = "Hover a word for popup",
		},
		{
			kind = "mode",
			id = "ondemand",
			key = "3",
			label = "On-Demand Panel",
			desc = "Hover area or press " .. show_key,
		},
		{
			kind = "mode",
			id = "always",
			key = "4",
			label = "Always-On Panel",
			desc = "Translate every subtitle",
		},
		{
			kind = "mode",
			id = "ocr",
			key = "5",
			label = "Auto-OCR",
			desc = "Hardsubs / bitmap subs",
		},
		{
			kind = "action",
			id = "swap",
			key = "s",
			label = "Swap languages (" .. from .. " ↔ " .. to .. ")",
			stay_open = true,
			run = function()
				if actions.swap_languages then
					actions.swap_languages()
				end
			end,
		},
		{
			kind = "action",
			id = "retry",
			key = "r",
			label = "Retry current line (bypass cache)",
			run = function()
				if actions.retry_translation then
					actions.retry_translation()
				end
			end,
		},
		{
			kind = "action",
			id = "copy",
			key = "c",
			label = "Copy current translation",
			run = function()
				if actions.copy_translation then
					actions.copy_translation()
				end
			end,
		},
		{
			kind = "action",
			id = "dict_search",
			key = "d",
			label = "Dictionary search",
			run = function()
				if actions.open_search then
					actions.open_search()
				end
			end,
		},
		{
			kind = "action",
			id = "translate_box",
			key = "g",
			label = "Free-text translate",
			run = function()
				if actions.open_translate then
					actions.open_translate()
				end
			end,
		},
		{
			kind = "action",
			id = "ocr_now",
			key = "o",
			label = "One-shot OCR",
			run = function()
				if actions.ocr_now then
					actions.ocr_now()
				end
			end,
		},
		{
			kind = "action",
			id = "settings",
			key = "m",
			label = "Settings menu",
			run = function()
				if actions.open_settings then
					actions.open_settings()
				end
			end,
		},
	}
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

local function render()
	if not active or not overlay then
		return
	end
	items = build_items()
	clamp_cursor()
	row_rects = {}

	local font = util.ass_sanitize_tag(opts and opts.font, "sans-serif")
	local accent = util.ass_color((opts and opts.accent) or "#ff5555")
	local bg_color = util.ass_color((opts and opts.color_bg) or "#101010")
	local text_color = util.ass_color((opts and opts.color_text) or "#ffffff")
	local dim_color = "&HAAAAAA"
	local border_color = "&H3A3A3A"
	local bg_alpha = util.ass_alpha(math.min(100, ((opts and opts.bg_opacity) or 55) + 30))
	local row_alpha = util.ass_alpha(math.min(100, ((opts and opts.bg_opacity) or 55) + 18))
	local sel_alpha = util.ass_alpha(90)

	local box_w = 560
	local box_x = math.floor((VIRT_W - box_w) / 2)
	local box_y = 120
	local header_h = 44
	local mode_h = 38
	local action_h = 30
	local pad_x = 16
	local section_gap = 10

	local n_modes = 0
	local n_actions = 0
	for _, it in ipairs(items) do
		if it.kind == "mode" then
			n_modes = n_modes + 1
		else
			n_actions = n_actions + 1
		end
	end

	local total_h = header_h + n_modes * mode_h + section_gap + n_actions * action_h + 10
	local active_mode = current_mode()

	local events = {}

	-- Outer container panel
	events[#events + 1] = string.format(
		"{\\an7\\pos(%d,%d)\\bord2\\shad0\\1c%s\\1a%s\\3c%s\\p1}m 0 0 l %d 0 %d %d 0 %d{\\p0}",
		box_x,
		box_y,
		bg_color,
		bg_alpha,
		border_color,
		box_w,
		box_w,
		total_h,
		total_h
	)

	-- Header title (left) + live badge (right)
	events[#events + 1] = string.format(
		"{\\an4\\pos(%d,%d)\\fn%s\\fs20\\b1\\bord0\\shad0\\1c%s}%s",
		box_x + pad_x,
		box_y + math.floor(header_h / 2),
		font,
		accent,
		util.ass_escape("Subtitle Translate")
	)
	events[#events + 1] = string.format(
		"{\\an6\\pos(%d,%d)\\fn%s\\fs15\\b0\\bord0\\shad0\\1c%s}%s",
		box_x + box_w - pad_x,
		box_y + math.floor(header_h / 2),
		font,
		dim_color,
		util.ass_escape(provider_badge())
	)

	-- Header divider line
	events[#events + 1] = string.format(
		"{\\an7\\pos(%d,%d)\\bord0\\shad0\\1c%s\\p1}m 0 0 l %d 0 %d 1 0 1{\\p0}",
		box_x + 1,
		box_y + header_h,
		border_color,
		box_w - 2,
		box_w - 2
	)

	local cur_y = box_y + header_h
	local added_gap = false

	for i, item in ipairs(items) do
		if item.kind == "action" and not added_gap then
			added_gap = true
			events[#events + 1] = string.format(
				"{\\an7\\pos(%d,%d)\\bord0\\shad0\\1c%s\\p1}m 0 0 l %d 0 %d 1 0 1{\\p0}",
				box_x + pad_x,
				cur_y + math.floor(section_gap / 2),
				border_color,
				box_w - 2 * pad_x,
				box_w - 2 * pad_x
			)
			cur_y = cur_y + section_gap
		end

		local h = (item.kind == "mode") and mode_h or action_h
		local selected = (i == cursor)
		local is_active_mode = (item.kind == "mode" and item.id == active_mode)

		local r_bg = selected and accent or bg_color
		local r_alpha = selected and sel_alpha or row_alpha
		if selected then
			events[#events + 1] = string.format(
				"{\\an7\\pos(%d,%d)\\bord0\\shad0\\1c%s\\1a%s\\p1}m 0 0 l %d 0 %d %d 0 %d{\\p0}",
				box_x + 4,
				cur_y,
				r_bg,
				r_alpha,
				box_w - 8,
				box_w - 8,
				h,
				h
			)
		end

		local fg = selected and "&H101010" or text_color
		local sub_fg = selected and "&H202020" or dim_color

		if item.kind == "mode" then
			local dot = is_active_mode and "● " or "  "
			local left_text = string.format("%s%s  %s", dot, item.key, item.label)
			events[#events + 1] = string.format(
				"{\\an4\\pos(%d,%d)\\fn%s\\fs18%s\\bord0\\shad0\\1c%s}%s",
				box_x + pad_x,
				cur_y + math.floor(h / 2),
				font,
				(selected or is_active_mode) and "\\b1" or "\\b0",
				(is_active_mode and not selected) and accent or fg,
				util.ass_escape(left_text)
			)
			events[#events + 1] = string.format(
				"{\\an6\\pos(%d,%d)\\fn%s\\fs14\\b0\\bord0\\shad0\\1c%s}%s",
				box_x + box_w - pad_x,
				cur_y + math.floor(h / 2),
				font,
				sub_fg,
				util.ass_escape(item.desc)
			)
		else
			local act_text = string.format("[%s]  %s", item.key, item.label)
			events[#events + 1] = string.format(
				"{\\an4\\pos(%d,%d)\\fn%s\\fs15%s\\bord0\\shad0\\1c%s}%s",
				box_x + pad_x + 8,
				cur_y + math.floor(h / 2),
				font,
				selected and "\\b1" or "\\b0",
				fg,
				util.ass_escape(act_text)
			)
		end

		row_rects[#row_rects + 1] = {
			x0 = box_x,
			y0 = cur_y,
			x1 = box_x + box_w,
			y1 = cur_y + h,
			item = item,
			index = i,
		}
		cur_y = cur_y + h
	end

	overlay.res_x = VIRT_W
	overlay.res_y = VIRT_H
	overlay.data = table.concat(events, "\n")
	overlay:update()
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
		pcall(function()
			mp.remove_key_binding(name)
		end)
	end
	bound_names = {}
end

local function move_cursor(delta)
	if #items == 0 then
		cursor = 1
	else
		cursor = ((cursor - 1 + delta) % #items) + 1
	end
	render()
end

local function activate_item(item)
	if not item then
		return
	end
	if item.kind == "mode" then
		M.close()
		if actions.set_mode then
			actions.set_mode(item.id)
		end
		return
	end
	if item.stay_open then
		if item.run then
			item.run()
		end
		if active then
			render()
		end
		return
	end
	M.close()
	if item.run then
		item.run()
	end
end

local function trigger_by_key(key)
	for _, item in ipairs(items) do
		if item.key == key then
			activate_item(item)
			return
		end
	end
end

local function on_click()
	local mouse = mp.get_property_native("mouse-pos")
	local w, h = mp.get_osd_size()
	if not mouse or not w or not h or w <= 0 or h <= 0 then
		M.close()
		return
	end
	local vx = mouse.x * VIRT_W / w
	local vy = mouse.y * VIRT_H / h
	for _, r in ipairs(row_rects) do
		if vx >= r.x0 and vx <= r.x1 and vy >= r.y0 and vy <= r.y1 then
			cursor = r.index
			activate_item(r.item)
			return
		end
	end
	M.close()
end

function M.close()
	if not active then
		return
	end
	active = false
	row_rects = {}
	unbind_all()
	if overlay then
		overlay:remove()
	end
end

function M.open()
	if active then
		M.close()
		return
	end
	if not overlay then
		overlay = mp.create_osd_overlay("ass-events")
	end
	active = true
	items = build_items()

	-- Pre-select the active mode row
	local mode = current_mode()
	cursor = 1
	for i, it in ipairs(items) do
		if it.kind == "mode" and it.id == mode then
			cursor = i
			break
		end
	end

	bind("j", "st_modegui_down_j", function()
		move_cursor(1)
	end)
	bind("DOWN", "st_modegui_down", function()
		move_cursor(1)
	end)
	bind("WHEEL_DOWN", "st_modegui_wheel_down", function()
		move_cursor(1)
	end)
	bind("k", "st_modegui_up_k", function()
		move_cursor(-1)
	end)
	bind("UP", "st_modegui_up", function()
		move_cursor(-1)
	end)
	bind("WHEEL_UP", "st_modegui_wheel_up", function()
		move_cursor(-1)
	end)
	bind("ENTER", "st_modegui_enter", function()
		activate_item(items[cursor])
	end)
	bind("KP_ENTER", "st_modegui_kpenter", function()
		activate_item(items[cursor])
	end)
	bind("SPACE", "st_modegui_space", function()
		activate_item(items[cursor])
	end)
	bind("ESC", "st_modegui_esc", M.close)
	bind("q", "st_modegui_q", M.close)
	bind("MBTN_RIGHT", "st_modegui_rclick", M.close)
	bind("MBTN_LEFT", "st_modegui_lclick", on_click)

	local mode_menu_key = opts and opts.key_mode_menu or ""
	for _, key in ipairs({ "1", "2", "3", "4", "5", "s", "r", "c", "d", "g", "o", "m" }) do
		if key ~= mode_menu_key then
			bind(key, "st_modegui_key_" .. key, function()
				trigger_by_key(key)
			end)
		end
	end
	if type(mode_menu_key) == "string" and mode_menu_key ~= "" and mode_menu_key ~= "ESC" and mode_menu_key ~= "q" then
		bind(mode_menu_key, "st_modegui_toggle", M.close)
	end

	render()
end

function M.is_open()
	return active
end

function M.refresh()
	if active then
		render()
	end
end

function M.init(o, a)
	opts = o
	actions = a or {}
	overlay = mp.create_osd_overlay("ass-events")
end

return M
