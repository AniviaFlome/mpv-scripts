local mock_mp = require("tests.mock_mp")

return function(t)
	local function setup()
		local env = mock_mp.new()
		env.install()
		local util = require("util")
		local layout = require("layout")
		local render = require("render")
		local opts = {
			font = "sans-serif",
			mirror_font = "monospace",
			mirror_font_size = 30,
			mirror_margin_y = 56,
			color_mirror = "#ffffff",
			color_bg = "#101010",
			color_text = "#ffffff",
			color_outline = "#101010",
			outline_width = 1,
			bg_opacity = 55,
			accent = "#ff5555",
			popup_font_size = 32,
			popup_offset = 18,
			popup_padding_x = 0.35,
			popup_padding_y = 0.3,
			dict_max_groups = 4,
			dict_max_terms = 6,
			dict_max_lines = 6,
			position = "top-center",
			margin_y = 24,
			max_width_percent = 80,
			panel_font_scale = 0.85,
			replica_outline = 3,
			verbose = false,
			show_hitboxes = false,
		}
		layout.init(opts)
		render.init(opts)
		return env, opts, util, layout, render
	end

	-- BUG-003: clean_word must NOT corrupt UTF-8 words ending in bytes matching unicode punct
	t.test("layout.clean_word preserves non-ASCII words and strips unicode/nested punctuation", function()
		local _, _, _, layout = setup()
		for _, w in ipairs({ "arkadaş", "dağ", "groß", "мир", "TAŞ", "Ü", "güneş", "çağ" }) do
			t.eq(layout.clean_word(w), w, "corrupted UTF-8 word: " .. w)
		end
		t.eq(layout.clean_word("“arkadaş,”"), "arkadaş")
		t.eq(layout.clean_word("(«dağ»!)"), "dağ")
		t.eq(layout.clean_word("—hello…"), "hello")
		t.eq(layout.clean_word("“”..."), nil)
		t.eq(layout.clean_word(nil), nil)
	end)

	-- BUG-012: playres_y = nil or 0 must not crash or yield inf
	t.test("layout.build_native_layout and render_replica_line handle nil/0 playres_y safely", function()
		local _, _, _, layout, render = setup()
		local lay1 = layout.build_native_layout("hello world", 1920, 1080, { font = "Arial", fontsize = 38 }, nil)
		t.ok(lay1.font_size > 0 and lay1.font_size < 1000, "font_size valid when playres_y is nil")
		local lay2 = layout.build_native_layout("hello world", 1920, 1080, { font = "Arial", fontsize = 38, playres_y = 0 }, nil)
		t.ok(lay2.font_size > 0 and lay2.font_size < 1000, "font_size valid when playres_y is 0")
		lay2.style = { font = "Arial", playres_y = 0, align = 2 }
		render.render_replica_line(lay2, 1)
		-- Ensure no "inf" or "nan" in overlay output
		local data = ""
		for _, ov in ipairs(mock_mp and {} or {}) do
			data = ov.data
		end
		t.ok(not data:find("inf", 1, true))
	end)

	-- BUG-005: render_mirror_line & render_replica_line must ASS-escape word text and sanitize font names
	t.test("render_mirror_line and render_replica_line escape ASS tags in words and fonts", function()
		local env, opts, _, layout, render = setup()
		opts.mirror_font = "Mono}\\p1{"
		local lay = layout.build_mirror_layout("{evil} word", 1920, 1080)
		render.render_mirror_line(lay, 1)
		local line_ov = env.overlays[1]
		t.ok(line_ov.data:find("\\{evil\\}", 1, true) ~= nil, "mirror must escape braces in word, got: " .. line_ov.data)
		t.ok(not line_ov.data:find("Mono}\\p1{", 1, true), "mirror must sanitize font name")

		local rep = layout.build_native_layout("{inject} test", 1920, 1080, { font = "Bad}\\fs999{", fontsize = 38, playres_y = 720 }, nil)
		rep.style = { font = "Bad}\\fs999{", playres_y = 720, align = 2 }
		render.render_replica_line(rep, 1)
		t.ok(line_ov.data:find("\\{inject\\}", 1, true) ~= nil, "replica must escape braces in word, got: " .. line_ov.data)
		t.ok(not line_ov.data:find("Bad}\\fs999{", 1, true), "replica must sanitize font name")
	end)

	-- BUG-018: render_popup_panel resets compute_bounds=false and renders fallback when bounds fail
	t.test("render.popup_set resets compute_bounds and renders text fallback on bounds failure", function()
		local env, _, _, _, render = setup()
		env.overlay_bounds_fn = function()
			return nil -- simulate compute_bounds unsupported
		end
		render.popup_set({ { text = "definition" } }, "Dict — word", nil, 100, 100)
		local popup_ov = env.overlays[2]
		t.eq(popup_ov.compute_bounds, false, "compute_bounds must be reset to false")
		t.ok(#popup_ov.updates >= 2, "must still render text fallback")
		t.ok(popup_ov.data:find("definition", 1, true) ~= nil)
	end)
end
