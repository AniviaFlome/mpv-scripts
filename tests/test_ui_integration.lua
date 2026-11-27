local mock_mp = require("tests.mock_mp")

return function(t)
	local function load_main(opt_overrides)
		local env = mock_mp.new()
		env.time = 100
		env.opt_overrides["subtitle-translate"] = opt_overrides or {}
		env.install()
		local mod = dofile("subtitle-translate/main.lua")
		return env, mod
	end

	-- BUG-004: word_click must not crash on %20 / non-ASCII URL-encoded words and must reject non-http schemes
	t.test("main word_click handles UTF-8 words safely and rejects non-http dict_url_template", function()
		local env, mod = load_main({ mode_on_start = "dict", hover_backend = "mirror" })
		env.props["sub-text"] = "dağ çay"
		env.props["mouse-pos"] = { x = 900, y = 1000 }
		-- Trigger sub-change and hover tick
		env.mp.set_property("sub-text", "dağ")
		-- Find actual word coords via hover layout by hovering around bottom center
		local line_ov = env.overlays[1]
		t.ok(line_ov ~= nil)
		env.advance(0.1)
		-- Place cursor over the bottom mirror text (h=1080, mirror_margin_y=56, fs=30, lh=39 -> y around 1000)
		env.props["mouse-pos"] = { x = 960, y = 1005 }
		env.advance(0.1)

		local xdg_calls = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args[1] == "xdg-open" then
				xdg_calls[#xdg_calls + 1] = tbl.args
			end
			if cb then
				cb(true, { status = 0, stdout = "" })
			end
			return true, { status = 0, stdout = "" }
		end

		local ok, err = pcall(function()
			env.press_key("MBTN_LEFT")
		end)
		t.ok(ok, "clicking 'dağ' must not crash: " .. tostring(err))
		t.eq(#xdg_calls, 1)
		t.eq(xdg_calls[1][2], "https://tureng.com/en/turkish-english/da%C4%9F")

		-- Reject non-http scheme
		mod.opts.dict_url_template = "file:///etc/passwd?{word}"
		env.press_key("MBTN_LEFT")
		t.eq(#xdg_calls, 1, "non-http dict_url_template must be refused")
	end)

	-- BUG-018: panel_should_show respects bottom position, refresh_panel redraws on position change,
	-- open_search_menu closes translate, apply_state closes search/translate
	t.test("main handles bottom-center hover band, position refresh, and closing overlays on transitions", function()
		local env, mod = load_main({ mode_on_start = "ondemand", position = "bottom-center", margin_y = 24 })
		-- Hovering bottom should trigger panel when position is bottom-center (before any panel_rect exists)
		env.props["mouse-pos"] = { x = 960, y = 1040 }
		t.eq(mod.panel_should_show("hello"), true, "bottom-center must trigger when hovering bottom")
		-- Hovering top should NOT trigger when position is bottom-center
		env.props["mouse-pos"] = { x = 960, y = 40 }
		t.eq(mod.panel_should_show("hello"), false, "bottom-center must not trigger when hovering top")

		-- Open translate box, then switch mode -> translate box must close!
		env.messages["open-translate"]()
		t.ok(env.bindings["st_translate_esc"] ~= nil, "translate box should be open")
		mod.set_mode_from_name("always", true)
		t.eq(env.bindings["st_translate_esc"], nil, "apply_state must close open translate box")

		-- Open translate box, then open settings menu -> translate box must close!
		env.advance(0.5)
		env.messages["open-translate"]()
		t.ok(env.bindings["st_translate_esc"] ~= nil, "translate box should reopen")
		env.messages["open-settings"]()
		t.eq(env.bindings["st_translate_esc"], nil, "open_search_menu must close translate box")

		-- Position change via settings menu must immediately re-render panel in always mode
		env.subprocess_handler = function(tbl, is_async, cb)
			if cb then
				cb(true, { status = 0, stdout = '{"responseStatus":200,"responseData":{"translatedText":"Merhaba"}}' })
			end
			return true, { status = 0, stdout = "" }
		end
		mod.set_mode_from_name("always", true)
		env.mp.set_property("sub-text", "Hello")
		local line_ov = env.overlays[1]
		local before_updates = #line_ov.updates
		-- Open settings menu -> item 5 (Panel position) -> pick "top-center" (index 2)
		env.messages["open-settings"]()
		env.input_calls[#env.input_calls].cfg.submit(5)
		env.input_calls[#env.input_calls].cfg.submit(2)
		t.eq(mod.opts.position, "top-center")
		t.ok(#line_ov.updates > before_updates, "changing panel position must immediately redraw panel")
	end)

	-- BUG-022: search/translate click ignores horizontal X outside box, startup open at t=0, stale suggest race
	t.test("search and translate check X bounds on click, allow open at t=0, and drop stale suggest on clear", function()
		local env = mock_mp.new()
		env.time = 0 -- startup time!
		env.install()
		local search = require("search")
		local looked_up = nil
		local pending_suggest_cb = nil
		search.init({
			font = "sans-serif",
			color_text = "#ffffff",
			color_outline = "#101010",
			outline_width = 1,
			color_bg = "#101010",
			bg_opacity = 55,
			accent = "#ff5555",
			popup_font_size = 32,
		}, {
			subtitle_words = function()
				return { "alpha", "beta" }
			end,
			lookup = function(w)
				looked_up = w
			end,
			suggest = function(q, cb)
				pending_suggest_cb = cb
			end,
		})

		-- Must open even at mp.get_time() == 0!
		search.open("k")
		t.eq(search.is_open(), true, "search.open must work at t=0")

		-- Wait for text bind timer
		env.advance(0.3)
		-- Overlay bounds are x0=500..900, y0=300..420 (3 lines -> lh=40; row 1 at y=340..380)
		-- Clicking at x=50 (far outside box!) at y=350 must CLOSE, not look up!
		env.props["mouse-pos"] = { x = 50, y = 350 }
		env.press_key("MBTN_LEFT")
		t.eq(looked_up, nil, "clicking horizontally outside search box must not select an item")
		t.eq(search.is_open(), false, "clicking outside box must close it")

		-- Reopen, type 'a', trigger suggest, then backspace to '' before suggest arrives -> stale suggest dropped!
		env.advance(0.5)
		search.open("k")
		env.advance(0.3)
		env.press_key("a", "a")
		env.advance(0.2)
		t.ok(pending_suggest_cb ~= nil, "suggest should have been requested")
		env.press_key("BS")
		-- Now deliver stale remote suggestion "aardvark"
		pending_suggest_cb({ "aardvark" })
		local ov = env.overlays[1]
		t.ok(not ov.data:find("aardvark", 1, true), "stale remote suggestion must not appear after backspacing to empty")
	end)

	-- BUG-025: menu custom language validation & prefetch kick effect
	t.test("menu validates custom language and invokes kick_prefetch on prefetch toggle", function()
		local env = mock_mp.new()
		env.install()
		local menu = require("menu")
		local kicked = 0
		local opts = {
			provider = "mymemory",
			word_provider = "cambridge",
			lang_from = "en",
			lang_to = "tr",
			position = "top-center",
			hover_backend = "replica",
			prefetch = false,
			prefetch_all = false,
			ocr_backend = "tesseract",
			ocr_enabled = true,
		}
		menu.init(opts, {
			kick_prefetch = function()
				kicked = kicked + 1
			end,
		})
		menu.open()
		-- Select item 7 (Prefetch subtitles)
		local root_select = env.input_calls[#env.input_calls].cfg
		root_select.submit(7)
		t.eq(opts.prefetch, true)
		t.eq(kicked, 1, "toggling prefetch must invoke kick_prefetch")

		-- Select item 3 (Source language) -> custom -> submit unsafe value
		env.input_calls[#env.input_calls].cfg.submit(3)
		local lang_select = env.input_calls[#env.input_calls].cfg
		lang_select.submit(#lang_select.items) -- "custom..."
		local custom_get = env.input_calls[#env.input_calls].cfg
		custom_get.submit("en; rm -rf /")
		t.eq(opts.lang_from, "en", "unsafe custom language must be rejected")

		-- Item 1 (Sentence provider) includes "ollama"
		env.input_calls[#env.input_calls].cfg.submit(1)
		local prov_select = env.input_calls[#env.input_calls].cfg
		local has_ollama = false
		for _, p in ipairs(prov_select.items) do
			if p == "ollama" then
				has_ollama = true
			end
		end
		t.ok(has_ollama, "settings menu providers list must include ollama")
	end)

	t.test("main cycles through ocr mode, toggles via Alt+Y, deduplicates OCR jitter, and handles bitmap sub-start", function()
		local env, mod = load_main({ mode_on_start = "always", ocr_backend = "tesseract", ocr_text_diff = 2 })
		t.eq(mod.get_state(), "always")

		-- cycle-mode from always -> ocr -> off
		env.messages["cycle-mode"]()
		t.eq(mod.get_state(), "ocr")
		env.messages["cycle-mode"]()
		t.eq(mod.get_state(), "off")

		-- toggle-ocr-mode enters ocr and remembers previous mode ("off"), toggling back restores "off"
		env.messages["set-mode"]("ondemand")
		t.eq(mod.get_state(), "ondemand")
		env.messages["toggle-ocr-mode"]()
		t.eq(mod.get_state(), "ocr")
		env.messages["toggle-ocr-mode"]()
		t.eq(mod.get_state(), "ondemand")

		-- Bitmap subtitle track triggers OCR on sub-start and clears panel when sub-start becomes nil
		env.props["path"] = "/tmp/bluray.mkv"
		env.props["track-list"] = { { type = "sub", selected = true, codec = "hdmv_pgs_subtitle" } }
		local ocr_text = "Hello world from film"
		local translate_calls = 0
		env.commandv_handler = function(args)
			if args[1] == "screenshot-to-file" then
				local f = io.open(args[2], "wb")
				if f then
					f:write("PNG")
					f:close()
				end
			end
		end
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl[1] == "screenshot-raw" then
				return true, nil -- exercise screenshot-to-file fallback
			end
			local a = tbl.args or {}
			if not is_async then
				return true, { status = 0, stdout = "/usr/bin/ok\n" }
			end
			if a[1] == "ffmpeg" then
				local out = a[#a]
				local f = io.open(out, "wb")
				if f then
					f:write("PGM")
					f:close()
				end
				cb(true, { status = 0, stdout = "" })
				return nil
			end
			if a[1] == "env" or a[1] == "tesseract" then
				cb(true, { status = 0, stdout = ocr_text })
				return nil
			end
			if a[1] == "curl" then
				translate_calls = translate_calls + 1
				cb(true, { status = 0, stdout = '{"responseStatus":200,"responseData":{"translatedText":"Filmden merhaba"}}' })
				return nil
			end
			cb(true, { status = 0, stdout = "" })
			return nil
		end

		env.messages["toggle-ocr-mode"]()
		t.eq(mod.get_state(), "ocr")
		t.eq(translate_calls, 1)

		-- 1-char OCR jitter on next subtitle trigger must NOT re-call translator
		ocr_text = "Hello world from fi1m"
		env.mp.set_property("sub-start", 12.5)
		env.advance(0.1)
		t.eq(translate_calls, 1, "1-char OCR jitter must be deduplicated")

		-- Genuine new subtitle must translate
		ocr_text = "Completely different line"
		env.mp.set_property("sub-start", 16.0)
		env.advance(0.1)
		t.eq(translate_calls, 2, "new subtitle text must trigger translation")

		-- Bitmap subtitle disappears (sub-start -> nil) -> clears panel
		local line_ov = env.overlays[1]
		env.mp.set_property("sub-start", nil)
		t.eq(line_ov.removed, true, "clearing bitmap sub-start must hide translation panel")
	end)
end
