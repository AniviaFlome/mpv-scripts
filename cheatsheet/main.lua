-- cheatsheet: keybinding overlay

local mp = require 'mp'
local msg = require 'mp.msg'

local opts = {
    font = "monospace",
    font_size = 20,
    activation_key = "?"
}

(require 'mp.options').read_options(opts, "cheatsheet")
opts.font_size = math.max(6, tonumber(opts.font_size) or 20)

local active = false
local overlay = mp.create_osd_overlay("ass-events")

local sorted_cats = {}
local grouped = {}
local max_key_lens = {}

local current_cat_idx = 1
local current_scroll_idx = 1
local search_query = ""
local search_mode = false

local function utf8_len(s)
    if type(s) ~= "string" then return 0 end
    local _, n = s:gsub("[^\128-\191]", "")
    return n
end

local function ass_escape(s)
    if type(s) ~= "string" then return "" end
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    s = s:gsub("\\", "\\\226\128\139")
    s = s:gsub("{", "\\{"):gsub("}", "\\}")
    s = s:gsub("\n", "\\N")
    return s
end

local usage = {
    "ESC / ? : close",
    "j / DOWN : scroll down",
    "k / UP : scroll up",
    "l / RIGHT : next section",
    "h / LEFT : prev section",
    "+ / - : zoom",
    "/ : search",
}

local categories = {
    { name = "Scripts", patterns = { "script" } },
    { name = "Navigation", patterns = { "seek" } },
    { name = "Audio", patterns = { "volume", "mute", "audio" } },
    { name = "Subtitles", patterns = { "sub" } },
    { name = "Video", patterns = { "video", "contrast", "gamma", "brightness" } },
    { name = "General", patterns = { "quit", "screenshot", "playlist" } },
}

local function detect_category(cmd, comment)
    if not cmd then return "Other" end
    local lower_cmd = cmd:lower()
    local lower_comment = (comment or ""):lower()

    for _, cat in ipairs(categories) do
        for _, pattern in ipairs(cat.patterns) do
            if lower_cmd:find(pattern) or lower_comment:find(pattern) then
                return cat.name
            end
        end
    end

    return "Other"
end

local function refresh_bindings()
    local bindings = mp.get_property_native("input-bindings", {})
    grouped = {}
    sorted_cats = {}
    max_key_lens = {}

    for _, bind in ipairs(bindings) do
        if type(bind.cmd) == "string" and not bind.cmd:match("^%s*ignore%s*$") then
            local key = bind.key
            if type(key) == "string" and key ~= "" then
                local comment = bind.comment or bind.cmd
                local cat = detect_category(bind.cmd, comment)

                -- strip OSD prefixes
                comment = comment
                    :gsub("^no%-osd ", "")
                    :gsub("^nonscalable ", "")
                    :gsub("^osd%-[%w%-]+ ", "")
                    :gsub("^repeatable ", "")
                    :gsub("^script[%-_]binding ", "")
                    :gsub("^script[%-_]message%-to ", "")
                    :gsub("^script[%-_]message ", "")

                if not grouped[cat] then
                    grouped[cat] = {}
                    max_key_lens[cat] = 0
                    table.insert(sorted_cats, cat)
                end

                local key_len = utf8_len(key)
                if key_len > max_key_lens[cat] then
                    max_key_lens[cat] = key_len
                end

                table.insert(grouped[cat], { key = key, cmd = bind.cmd, comment = comment })
            end
        end
    end

    local sort_order = {
        ["General"] = 1, ["Navigation"] = 2, ["Audio"] = 3,
        ["Video"] = 4, ["Subtitles"] = 5, ["Scripts"] = 6,
        ["Other"] = 99
    }

    table.sort(sorted_cats, function(a, b)
        local oa = sort_order[a] or 50
        local ob = sort_order[b] or 50
        if oa ~= ob then return oa < ob end
        return a < b
    end)

    for _, cat in ipairs(sorted_cats) do
        table.sort(grouped[cat], function(a, b) return tostring(a.key) < tostring(b.key) end)
    end
end

-- visible items for current mode
local function get_visible_items()
    if search_mode and search_query ~= "" then
        local results = {}
        local query = search_query:lower()
        local search_max_key_len = 0

        for _, cat in ipairs(sorted_cats) do
            for _, item in ipairs(grouped[cat] or {}) do
                local k = type(item.key) == "string" and item.key or ""
                local c = type(item.comment) == "string" and item.comment or ""
                if k:lower():find(query, 1, true) or c:lower():find(query, 1, true) then
                    table.insert(results, { key = item.key, comment = item.comment, category = cat })
                    local kl = utf8_len(k)
                    if kl > search_max_key_len then
                        search_max_key_len = kl
                    end
                end
            end
        end

        return results, "Search: " .. search_query, search_max_key_len
    end

    if #sorted_cats == 0 then return {}, "No bindings", 10 end

    local cat = sorted_cats[current_cat_idx] or sorted_cats[1]
    local items = grouped[cat] or {}
    local mkl = max_key_lens[cat] or 10

    if search_mode then
        return items, "Search: " .. search_query, mkl
    end
    return items, cat, mkl
end

local function draw_menu()
    if not active then
        overlay:remove()
        return
    end

    local success, err = xpcall(function()
        local ass = {}

        local safe_font = type(opts.font) == "string" and opts.font:gsub("[{}\\\r\n]", "") or "monospace"
        if safe_font == "" then safe_font = "monospace" end
        local style = string.format(
            "{\\an7\\pos(10,10)\\bord1\\shad1\\xshad0\\yshad1"
            .. "\\1a&H00&\\3a&H00&\\4a&H99&"
            .. "\\1c&Heeeeee&\\3c&H111111&\\4c&H000000&"
            .. "\\fn%s\\fs%d\\fsp0\\q2}",
            safe_font, opts.font_size
        )

        table.insert(ass, style)

        local items, title, mkl = get_visible_items()

        local header
        if search_mode then
            header = ass_escape(title)
        elseif #sorted_cats == 0 then
            header = ass_escape(title)
        else
            header = string.format("%s  [%d/%d]", ass_escape(title), current_cat_idx, #sorted_cats)
        end
        table.insert(ass, "{\\b1}" .. header .. "{\\b0}\\N")
        table.insert(ass, "\\N")

        -- scale visible rows to OSD height instead of fixed 38
        local max_lines = 38
        do
            local _, oh = mp.get_osd_size()
            if oh and oh > 0 and opts.font_size and opts.font_size > 0 then
                max_lines = math.max(10, math.min(60, math.floor((oh - 120) / (opts.font_size * 1.4))))
            end
        end
        local total = #items
        local start = current_scroll_idx
        local lines_rendered = 0

        for i = start, total do
            if lines_rendered >= max_lines then break end

            local item = items[i]
            local key_len = utf8_len(item.key or "")
            local padding = string.rep(" ", math.max(2, mkl - key_len + 2))

            local key = ass_escape(item.key or "")
            local comment = ass_escape(item.comment or "")

            table.insert(ass, key .. padding .. comment .. "\\N")
            lines_rendered = lines_rendered + 1
        end

        if total == 0 then
            table.insert(ass, "(no results)\\N")
        end

        local w, h = mp.get_osd_size()
        if w and h then
            local usage_style = string.format(
                "{\\an9\\pos(%d,10)\\fs%d\\bord1\\shad1\\1c&Heeeeee&\\4a&H99&}",
                w - 10, math.max(6, opts.font_size - 2)
            )
            table.insert(ass, usage_style)
            table.insert(ass, "USAGE:\\N")
            for _, u in ipairs(usage) do
                table.insert(ass, u .. "\\N")
            end
        end

        overlay.data = table.concat(ass)
        overlay:update()
    end, debug.traceback)

    if not success then
        msg.error("Cheatsheet draw error: " .. tostring(err))
    end
end

local function scroll_down()
    local items = get_visible_items()
    if current_scroll_idx < #items then
        current_scroll_idx = current_scroll_idx + 1
        draw_menu()
    end
end

local function scroll_up()
    if current_scroll_idx > 1 then
        current_scroll_idx = current_scroll_idx - 1
        draw_menu()
    end
end

local function next_section()
    if search_mode then return end
    if current_cat_idx < #sorted_cats then
        current_cat_idx = current_cat_idx + 1
        current_scroll_idx = 1
        draw_menu()
    end
end

local function prev_section()
    if search_mode then return end
    if current_cat_idx > 1 then
        current_cat_idx = current_cat_idx - 1
        current_scroll_idx = 1
        draw_menu()
    end
end

local function increase_font_size()
    opts.font_size = opts.font_size + 2
    draw_menu()
end

local function decrease_font_size()
    if opts.font_size > 6 then
        opts.font_size = math.max(6, opts.font_size - 2)
        draw_menu()
    end
end

local toggle_menu -- forward declaration
local key_bindings -- local (was global): avoids polluting _G across twin loads

local SEARCH_BINDINGS = {
    "cheatsheet-search-input",
    "cheatsheet-search-bs",
    "cheatsheet-search-del",
    "cheatsheet-search-enter",
    "cheatsheet-search-kpenter",
    "cheatsheet-search-esc",
    "cheatsheet-search-space",
}

local function bind_menu_keys()
    for _, bind in ipairs(key_bindings) do
        local flags = bind.repeatable and { repeatable = true } or nil
        mp.add_forced_key_binding(bind.key, bind.name, bind.fn, flags)
    end
end

local function unbind_menu_keys()
    for _, bind in ipairs(key_bindings) do
        mp.remove_key_binding(bind.name)
    end
end

local function unbind_search_keys()
    for _, name in ipairs(SEARCH_BINDINGS) do
        mp.remove_key_binding(name)
    end
end

local function exit_search()
    search_mode = false
    search_query = ""
    current_scroll_idx = 1
    draw_menu()
end

local function search_cancel()
    unbind_search_keys()
    if active then
        bind_menu_keys()
        exit_search()
    end
end

local function search_lock()
    unbind_search_keys()
    if active then
        bind_menu_keys()
        if search_query == "" then
            exit_search()
        else
            draw_menu()
        end
    end
end

local function search_backspace()
    if #search_query > 0 then
        -- utf-8 aware delete: step back over continuation bytes
        local pos = #search_query
        while pos > 1 and search_query:byte(pos) >= 0x80 and search_query:byte(pos) < 0xC0 do
            pos = pos - 1
        end
        search_query = search_query:sub(1, pos - 1)
    end
    if #search_query == 0 then
        search_cancel()
        return
    end
    current_scroll_idx = 1
    draw_menu()
end

local function search_append(ch)
    search_query = search_query .. ch
    current_scroll_idx = 1
    draw_menu()
end

local function handle_search_input(event)
    if not event or not event.event then return end

    if event.event == "press" or event.event == "down" then
        local key = event.key_name
        -- prefer printable text so Shift/capitals survive; fall back to key name
        local text = event.key_text
        if type(text) ~= "string" or text == "" then
            text = nil
        end

        if text and #text >= 1 then
            search_append(text)
        elseif key == "SPACE" then
            search_append(" ")
        elseif type(key) == "string" and #key == 1 then
            search_append(key)
        end
    end
end

local function start_search()
    search_mode = true
    search_query = ""
    current_scroll_idx = 1
    -- Unbind menu letter/nav keys while capturing search text so typing
    -- q/j/k/h/l/+/-/= does not trigger menu actions instead of entering text.
    unbind_menu_keys()
    mp.add_forced_key_binding("any_unicode", "cheatsheet-search-input", handle_search_input, { complex = true })
    mp.add_forced_key_binding("BS", "cheatsheet-search-bs", search_backspace, { repeatable = true })
    mp.add_forced_key_binding("DEL", "cheatsheet-search-del", search_backspace, { repeatable = true })
    mp.add_forced_key_binding("ENTER", "cheatsheet-search-enter", search_lock)
    mp.add_forced_key_binding("KP_ENTER", "cheatsheet-search-kpenter", search_lock)
    mp.add_forced_key_binding("ESC", "cheatsheet-search-esc", search_cancel)
    mp.add_forced_key_binding("SPACE", "cheatsheet-search-space", function() search_append(" ") end, { repeatable = true })
    draw_menu()
end

local function close_or_exit_search()
    if search_mode then
        exit_search()
        return
    end
    toggle_menu()
end

local function toggle()
    active = not active
    if active then
        local success, err = xpcall(refresh_bindings, debug.traceback)
        if not success then
            msg.error("Cheatsheet refresh error: " .. tostring(err))
            active = false
            return
        end

        current_cat_idx = 1
        current_scroll_idx = 1
        search_mode = false
        search_query = ""

        bind_menu_keys()
        draw_menu()
    else
        unbind_search_keys()
        unbind_menu_keys()
        overlay:remove()
    end
end

toggle_menu = toggle

key_bindings = {
    { key = "ESC", name = "cheatsheet-close", fn = close_or_exit_search },
    { key = "q", name = "cheatsheet-quit", fn = toggle },
    { key = "j", name = "cheatsheet-down", fn = scroll_down, repeatable = true },
    { key = "DOWN", name = "cheatsheet-down-arrow", fn = scroll_down, repeatable = true },
    { key = "k", name = "cheatsheet-up", fn = scroll_up, repeatable = true },
    { key = "UP", name = "cheatsheet-up-arrow", fn = scroll_up, repeatable = true },
    { key = "l", name = "cheatsheet-next", fn = next_section, repeatable = true },
    { key = "RIGHT", name = "cheatsheet-next-arrow", fn = next_section, repeatable = true },
    { key = "h", name = "cheatsheet-prev", fn = prev_section, repeatable = true },
    { key = "LEFT", name = "cheatsheet-prev-arrow", fn = prev_section, repeatable = true },
    { key = "+", name = "cheatsheet-zoom-in", fn = increase_font_size, repeatable = true },
    { key = "=", name = "cheatsheet-zoom-in-eq", fn = increase_font_size, repeatable = true },
    { key = "-", name = "cheatsheet-zoom-out", fn = decrease_font_size, repeatable = true },
    { key = "/", name = "cheatsheet-search", fn = start_search },
}

mp.add_key_binding(opts.activation_key, "display-cheatsheet", toggle_menu)
