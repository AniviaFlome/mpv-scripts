local mock_mp = require("tests.mock_mp")

return function(t)
	-- BUG-005, BUG-006, BUG-026: cheatsheet search mode isolation, ASS escaping, ignore filter, empty bindings
	t.test("cheatsheet search captures q/j/k/BS/ENTER/ESC properly and escapes ASS tags", function()
		local env = mock_mp.new()
		env.props["input-bindings"] = {
			{ key = "q", cmd = "quit", comment = "Quit player" },
			{ key = "{", cmd = "multiply speed 0.5", comment = "Halve speed" },
			{ key = "i", cmd = "ignore", comment = "ignore" },
			{ key = "x", cmd = "script-binding ignore-sub", comment = "Keep ignore-sub binding" },
		}
		env.install()
		dofile("cheatsheet/main.lua")

		-- Open cheatsheet (Section 1: General)
		env.press_key("?")
		local ov = env.overlays[1]
		t.ok(ov.data:find("Quit player", 1, true) ~= nil, "cheatsheet should open on General")
		-- Navigate to Section 2 (Scripts): exact "ignore" excluded, but "script-binding ignore-sub" MUST remain!
		env.press_key("l")
		t.ok(ov.data:find("Keep ignore-sub binding", 1, true) ~= nil, "cmd containing 'ignore' substring must not be dropped")
		-- Navigate to Section 3 (Other): '{' keybinding must be ASS-escaped (visible), not stripped to empty!
		env.press_key("l")
		t.ok(ov.data:find("\\{", 1, true) ~= nil, "'{' key must be escaped instead of stripped")
		t.ok(ov.data:find("ignore", 1, true) == nil, "exact 'ignore' binding must be excluded")

		-- BUG-006: Press '/' to enter search, then type 'q', 'u', 'i', 't'
		-- Typing 'q' must NOT close cheatsheet!
		env.press_key("/")
		env.press_key("q", "q")
		t.ok(not ov.removed, "typing 'q' during search must not close cheatsheet")
		t.ok(ov.data:find("Search: q", 1, true) ~= nil, "query should contain 'q', got: " .. ov.data)

		-- Typing '{' in search must be ASS-escaped in header
		env.press_key("{", "{")
		t.ok(ov.data:find("Search: q\\{", 1, true) ~= nil, "search header must ASS-escape '{', got: " .. ov.data)

		-- Pressing BS must delete '{'
		env.press_key("BS")
		t.ok(ov.data:find("Search: q", 1, true) ~= nil and not ov.data:find("\\{", 1, true), "BS must delete char from search query")

		-- Pressing ENTER locks results and restores navigation bindings; ESC clears search before closing
		env.press_key("ENTER")
		t.ok(env.bindings["cheatsheet-down"] ~= nil, "menu bindings restored after locking search")
		env.press_key("ESC")
		t.ok(not ov.removed, "first ESC on locked search should exit search, not close cheatsheet")
		t.ok(ov.data:find("Search:", 1, true) == nil, "search filter should be cleared")

		-- Pressing '/' then immediate ENTER on empty query must exit search cleanly
		env.press_key("/")
		t.ok(ov.data:find("Search: ", 1, true) ~= nil, "pressing '/' must immediately display 'Search: ', got: " .. ov.data)
		env.press_key("ENTER")
		t.ok(ov.data:find("[3/3]", 1, true) ~= nil, "empty ENTER must return to normal section header, got: " .. ov.data)
	end)

	t.test("cheatsheet strips CR/LF and braces from opts.font", function()
		local env = mock_mp.new()
		env.opt_overrides["cheatsheet"] = { font = "JetBrains\\Mono{x}\r\n" }
		env.props["input-bindings"] = {
			{ key = "q", cmd = "quit", comment = "Quit player" },
		}
		env.install()
		dofile("cheatsheet/main.lua")
		env.press_key("?")
		local ov = env.overlays[1]
		t.ok(ov.data:find("\\fnJetBrainsMonox\\fs", 1, true) ~= nil, "font tag must strip {}\\r\\n, got: " .. ov.data)
	end)

	-- BUG-027: subtitle-sync skips empty keybind options and computes accurate delta
	t.test("subtitle-sync skips empty key bindings and computes signed difference", function()
		local env = mock_mp.new()
		env.opt_overrides["subtitle-sync"] = { key_mark_first = "", key_mark_second = "Alt+2", key_calculate = "Alt+3" }
		env.install()
		dofile("subtitle-sync/main.lua")
		t.eq(env.bindings["mark_first_sub"], nil, "empty key option should not register keybinding")

		-- Standard run
		local env2 = mock_mp.new()
		env2.install()
		dofile("subtitle-sync/main.lua")
		env2.props["sub-start"] = 10.250
		env2.press_key("Alt+1")
		env2.props["sub-start"] = 12.750
		env2.press_key("Alt+2")
		env2.press_key("Alt+3")
		local last = env2.osd_messages[#env2.osd_messages]
		t.ok(last and last.text:find("+2.500", 1, true) ~= nil, "expected +2.500 delta")
	end)
end
