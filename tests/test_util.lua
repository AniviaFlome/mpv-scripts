local mock_mp = require("tests.mock_mp")

return function(t)
	local function load_util()
		local env = mock_mp.new()
		env.install()
		return require("util")
	end

	-- BUG-021: &apos;, uppercase &#X..;, and UTF-16 surrogates
	t.test("util.html_unescape decodes &apos; and uppercase &#X27; and rejects surrogates", function()
		local util = load_util()
		t.eq(util.html_unescape("don&apos;t"), "don't")
		t.eq(util.html_unescape("a&#X27;b&#x27;c&#39;d"), "a'b'c'd")
		-- UTF-16 surrogate 0xD800 (55296) must NOT become invalid UTF-8
		t.eq(util.html_unescape("&#xD800;&#55296;"), "&#xD800;&#55296;")
	end)

	-- BUG-007: util.fold must match English I/i AND Turkish İ/i/I/ı
	t.test("util.fold matches English capital I and Turkish characters", function()
		local util = load_util()
		t.eq(util.fold("Inside"), "inside")
		t.eq(util.fold("Istanbul"), "istanbul")
		t.eq(util.fold("İstanbul"), "istanbul")
		t.eq(util.fold("Işık"), util.fold("ışık"))
		t.eq(util.fold("ÇĞÖŞÜ"), "çğöşü")
		t.ok(util.fold("Inside"):sub(1, 2) == util.fold("in"), "English 'Inside' must match 'in'")
	end)

	-- BUG-005: util.ass_escape must neutralize \N, \n, \h, {, }, \r, and ass_sanitize_tag must exist
	t.test("util.ass_escape safely escapes ASS tags and backslash sequences", function()
		local util = load_util()
		local esc = util.ass_escape("a{\\b1}b")
		t.ok(esc:find("\\{", 1, true) ~= nil, "must escape {")
		t.ok(esc:find("\\}", 1, true) ~= nil, "must escape }")
		-- \N in input must NOT survive as an active \N newline sequence in libass
		local bs = util.ass_escape("foo\\Nbar\\nbaz\\hqux")
		t.ok(not bs:find("\\N", 1, true), "literal \\N must be neutralized, got: " .. bs)
		t.ok(not bs:find("\\n", 1, true), "literal \\n must be neutralized, got: " .. bs)
		t.ok(not bs:find("\\h", 1, true), "literal \\h must be neutralized, got: " .. bs)
		-- Real newlines become \N, and \r is stripped
		t.eq(util.ass_escape("a\r\nb"), "a\\Nb")
		-- ass_sanitize_tag strips braces/backslashes/newlines from font names
		t.ok(type(util.ass_sanitize_tag) == "function", "util.ass_sanitize_tag must exist")
		t.eq(util.ass_sanitize_tag("Arial}\\p1{evil\n", "sans-serif"), "Arialp1evil")
		t.eq(util.ass_sanitize_tag("{}", "sans-serif"), "sans-serif")
	end)

	-- BUG-009: utf8_truncate_bytes never splits or corrupts multibyte chars
	t.test("util.utf8_truncate_bytes respects UTF-8 codepoint boundaries", function()
		local util = load_util()
		t.ok(type(util.utf8_truncate_bytes) == "function", "util.utf8_truncate_bytes must exist")
		-- ğ is 2 bytes (C4 9F)
		local s = string.rep("a", 478) .. "ğ" .. "xyz"
		t.eq(util.utf8_truncate_bytes(s, 480), string.rep("a", 478) .. "ğ")
		t.eq(util.utf8_truncate_bytes(s, 479), string.rep("a", 478))
		-- 3-byte CJK char 漢 (E6 BC A2)
		local cjk = string.rep("a", 479) .. "漢"
		t.eq(util.utf8_truncate_bytes(cjk, 480), string.rep("a", 479))
		t.eq(util.utf8_truncate_bytes(cjk, 481), string.rep("a", 479))
		t.eq(util.utf8_truncate_bytes(cjk, 482), cjk)
	end)

	-- BUG-002: curl_config_quote & has_control_chars
	t.test("util.curl_config_quote escapes quotes, backslashes, and control chars", function()
		local util = load_util()
		t.ok(type(util.curl_config_quote) == "function", "util.curl_config_quote must exist")
		t.eq(util.curl_config_quote('a"b\\c'), '"a\\"b\\\\c"')
		t.ok(type(util.has_control_chars) == "function", "util.has_control_chars must exist")
		t.ok(util.has_control_chars("abc\r\ndef") == true)
		t.ok(util.has_control_chars("clean-key:fx") == false)
	end)

	t.test("util.levenshtein computes UTF-8 codepoint edit distance accurately", function()
		local util = load_util()
		t.eq(util.levenshtein("hello", "hello"), 0)
		t.eq(util.levenshtein("", "abc"), 3)
		t.eq(util.levenshtein("hello", "helo"), 1)
		t.eq(util.levenshtein("kitten", "sitting"), 3)
		-- Turkish multibyte chars count as 1 codepoint each, not 2 bytes
		t.eq(util.levenshtein("dağ", "dag"), 1)
		t.eq(util.levenshtein("İstanbul", "Istanbul"), 1)
		-- CJK 3-byte chars count as 1 codepoint each
		t.eq(util.levenshtein("日本語", "日本話"), 1)
	end)
end
