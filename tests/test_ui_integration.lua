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

	t.test("mode_gui opens via Ctrl+t, switches modes directly with 1-5, swaps languages, and handles clicks", function()
		local env, mod = load_main({ mode_on_start = "off", lang_from = "en", lang_to = "tr" })
		t.eq(env.bindings["open_mode_menu"].key, "Ctrl+t")
		t.eq(env.bindings["open_search"].key, "Ctrl+d")
		t.eq(env.bindings["open_translate"].key, "Ctrl+g")
		t.eq(env.bindings["ocr_now"].key, "Ctrl+o")
		t.eq(env.bindings["toggle_ocr_mode"].key, "Ctrl+O")
		t.eq(env.bindings["open_settings"].key, "Ctrl+p")
		t.eq(env.bindings["show_translation"].key, "Ctrl+r")
		t.eq(env.bindings["cycle_mode"], nil, "legacy cycle_mode should be unbound by default")

		-- Open mode_gui
		env.messages["open-mode-menu"]()
		t.ok(env.bindings["st_modegui_esc"] ~= nil, "mode_gui should be open")
		local gui_ov = env.overlays[#env.overlays]
		t.ok(gui_ov.data:find("Subtitle Translate", 1, true) ~= nil)
		t.ok(gui_ov.data:find("Always-On Panel", 1, true) ~= nil)

		-- Press '4' to jump directly to always mode and close GUI
		env.press_key("4")
		t.eq(mod.get_state(), "always")
		t.eq(env.bindings["st_modegui_esc"], nil, "selecting a mode must close mode_gui")

		-- Reopen and press 's' to swap languages (stays open)
		env.messages["open-mode-menu"]()
		env.press_key("s")
		t.eq(mod.opts.lang_from, "tr")
		t.eq(mod.opts.lang_to, "en")
		t.ok(env.bindings["st_modegui_esc"] ~= nil, "swap languages keeps mode_gui open")

		-- Refuse swap when lang_from is auto
		mod.opts.lang_from = "auto"
		env.press_key("s")
		t.eq(mod.opts.lang_from, "auto")

		-- Clicking outside box closes mode_gui
		env.props["mouse-pos"] = { x = 10, y = 10 }
		env.press_key("MBTN_LEFT")
		t.eq(env.bindings["st_modegui_esc"], nil, "clicking outside mode_gui closes it")

		-- Opening search box closes mode_gui
		env.messages["open-mode-menu"]()
		t.ok(env.bindings["st_modegui_esc"] ~= nil)
		env.messages["open-search"]()
		t.eq(env.bindings["st_modegui_esc"], nil, "open_search_box must close mode_gui")
	end)

	t.test("actionable errors, delayed loading indicator, retry/clear/copy, and auto ollama picker", function()
		local env, mod = load_main({ mode_on_start = "always", provider = "ollama", ollama_model = "" })
		-- Missing ollama_model surfaces actionable message instead of generic BACKEND_ERROR
		env.mp.set_property("sub-text", "Hello there")
		local line_ov = env.overlays[1]
		t.ok(line_ov.data:find("ollama needs a model", 1, true) ~= nil, "must show real provider error, got: " .. tostring(line_ov.data))

		-- Delayed loading indicator appears after 250ms while request is pending
		mod.opts.ollama_model = "gemma3:4b"
		local pending_cb = nil
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				pending_cb = cb
				return nil
			end
			if cb then
				cb(true, { status = 0, stdout = "" })
			end
			return true, { status = 0, stdout = "" }
		end
		env.mp.set_property("sub-text", "Slow line")
		t.ok(not line_ov.data:find("translating", 1, true), "loading indicator must not flash immediately")
		env.advance(0.3)
		t.ok(line_ov.data:find("translating", 1, true) ~= nil, "loading indicator must appear after 250ms")
		pending_cb(true, { status = 0, stdout = '{"message":{"content":"Yavas satir"}}' })
		t.ok(line_ov.data:find("Yavas satir", 1, true) ~= nil, "translation replaces loading indicator")

		-- copy-translation passes text via stdin_data (no shell interpolation)
		local copy_req = nil
		env.subprocess_handler = function(tbl, is_async, cb)
			copy_req = tbl
			if cb then
				cb(true, { status = 0, stdout = "" })
			end
			return true, { status = 0, stdout = "" }
		end
		env.messages["copy-translation"]()
		t.ok(copy_req ~= nil and copy_req.stdin_data == "Yavas satir", "copy-translation must pipe text via stdin_data")

		-- retry-translation bypasses cache and re-queries provider
		local curl_calls = 0
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				curl_calls = curl_calls + 1
				cb(true, { status = 0, stdout = '{"message":{"content":"Yeni ceviri"}}' })
			end
			return nil
		end
		env.messages["retry-translation"]()
		t.eq(curl_calls, 1, "retry-translation must bypass cache")
		t.ok(line_ov.data:find("Yeni ceviri", 1, true) ~= nil)

		-- clear-cache clears cached entries and notifies
		env.messages["clear-cache"]()
		local last_osd = env.osd_messages[#env.osd_messages]
		t.ok(last_osd and last_osd.text:find("cache cleared", 1, true) ~= nil)

		-- menu auto-opens ollama model picker when selecting ollama with empty ollama_model
		mod.opts.provider = "mymemory"
		mod.opts.ollama_model = ""
		env.subprocess_handler = function(tbl, is_async, cb)
			cb(true, { status = 0, stdout = '{"models":[{"name":"gemma3:4b"}]}' })
			return nil
		end
		env.messages["open-settings"]()
		env.input_calls[#env.input_calls].cfg.submit(1) -- Sentence provider
		local prov_cfg = env.input_calls[#env.input_calls].cfg
		local ollama_idx = nil
		for i, name in ipairs(prov_cfg.items) do
			if name == "ollama" then
				ollama_idx = i
				break
			end
		end
		t.ok(ollama_idx ~= nil)
		prov_cfg.submit(ollama_idx)
		local model_prompt = env.input_calls[#env.input_calls].cfg.prompt
		t.eq(model_prompt, "Ollama model:", "selecting ollama without model must auto-open model picker")
	end)

	t.test("main skips empty ASS-tag-only subtitles and mode_gui preserves rebound key_mode_menu toggle", function()
		local env, mod = load_main({ mode_on_start = "always", key_mode_menu = "m" })
		local curl_calls = 0
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				curl_calls = curl_calls + 1
			end
			if cb then
				cb(true, { status = 0, stdout = "" })
			end
			return true, { status = 0, stdout = "" }
		end
		env.mp.set_property("sub-text", "{\\an8}   ")
		t.eq(curl_calls, 0, "ASS-tag-only subtitle must not call translation provider")

		-- Rebound key_mode_menu="m" must close mode_gui instead of opening settings menu
		env.messages["open-mode-menu"]()
		t.ok(env.bindings["st_modegui_esc"] ~= nil, "mode_gui should be open")
		local selects_before = 0
		for _, c in ipairs(env.input_calls) do
			if c.kind == "select" then
				selects_before = selects_before + 1
			end
		end
		local fired = env.press_key("m")
		t.eq(fired, "st_modegui_toggle", "LIFO forced dispatch must invoke st_modegui_toggle over open_mode_menu")
		t.eq(env.bindings["st_modegui_esc"], nil, "rebound key_mode_menu='m' must close mode_gui")
		t.eq(env.bindings["st_modegui_key_m"], nil, "rebound key_mode_menu='m' must not register settings shortcut")
		local selects_after = 0
		for _, c in ipairs(env.input_calls) do
			if c.kind == "select" then
				selects_after = selects_after + 1
			end
		end
		t.eq(selects_after, selects_before, "rebound key_mode_menu='m' must not open settings menu")
	end)

	t.test("llamacpp menu picker and connection error formatting", function()
		local env, mod = load_main({ mode_on_start = "always", provider = "llamacpp", llamacpp_url = "http://127.0.0.1:8080", llamacpp_model = "" })
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				cb(true, { status = 7, stderr = "curl: (7) Failed to connect to 127.0.0.1 port 8080" })
			end
			return nil
		end
		env.mp.set_property("sub-text", "Conn test")
		local line_ov = env.overlays[1]
		t.ok(
			line_ov.data:find("llamacpp: cannot connect to http://127.0.0.1:8080", 1, true) ~= nil,
			"must show actionable llamacpp connect error, got: " .. tostring(line_ov.data)
		)

		-- Settings menu includes llamacpp in both Sentence and Dictionary providers
		env.messages["open-settings"]()
		env.input_calls[#env.input_calls].cfg.submit(1)
		local prov_items = env.input_calls[#env.input_calls].cfg.items
		local has_llama_s = false
		for _, name in ipairs(prov_items) do
			if name == "llamacpp" then
				has_llama_s = true
			end
		end
		t.ok(has_llama_s, "sentence providers must include llamacpp")

		env.messages["open-settings"]()
		env.input_calls[#env.input_calls].cfg.submit(2)
		local word_items = env.input_calls[#env.input_calls].cfg.items
		local has_llama_w = false
		for _, name in ipairs(word_items) do
			if name == "llamacpp" then
				has_llama_w = true
			end
		end
		t.ok(has_llama_w, "word providers must include llamacpp")

		-- Item 15 opens llama.cpp model picker populated from /v1/models
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				cb(true, { status = 0, stdout = '{"data":[{"id":"qwen3-4b"}]}' })
			end
			return nil
		end
		env.messages["open-settings"]()
		env.input_calls[#env.input_calls].cfg.submit(15)
		local picker = env.input_calls[#env.input_calls].cfg
		t.eq(picker.prompt, "llama.cpp model:")
		t.eq(picker.items[1], "qwen3-4b")
		t.eq(picker.items[2], "(server default)")
	end)
end
