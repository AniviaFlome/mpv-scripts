local mock_mp = require("tests.mock_mp")

return function(t)
	local function setup_timeline(opt_extra)
		local env = mock_mp.new()
		env.time = 100
		env.install()
		local cache = require("cache")
		local providers = require("providers")
		local timeline = require("timeline")
		local opts = {
			provider = "mymemory",
			lang_from = "en",
			lang_to = "tr",
			prefetch = true,
			prefetch_all = false,
			prefetch_ahead = 3,
			prefetch_concurrency = 2,
			disk_cache = false,
			cache_max_entries = 100,
			verbose = false,
		}
		for k, v in pairs(opt_extra or {}) do
			opts[k] = v
		end
		cache.init(opts)
		providers.init(opts)
		timeline.init(opts)
		return env, opts, timeline, providers, cache
	end

	-- BUG-016: malformed timestamp must not crash parse_subtitle_content
	t.test("timeline.parse_subtitle_content handles malformed timestamps without crashing", function()
		local _, _, timeline = setup_timeline()
		local ok, entries = pcall(timeline.parse_subtitle_content, "1\n00:01:02.3.4 --> 00:01:05.000\nHello\n", "srt")
		t.ok(ok, "must not crash on malformed timestamp: " .. tostring(entries))
		t.eq(#entries, 1)
	end)

	-- BUG-024 & BUG-012: ASS parsers strip UTF-8 BOM and reject PlayResY <= 0
	t.test("timeline.parse_ass_style strips UTF-8 BOM and guards PlayResY <= 0", function()
		local _, _, timeline = setup_timeline()
		local bom_ass = "\239\187\191[Script Info]\nPlayResY: 1080\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize\nStyle: Default,Arial,48\n"
		local st = timeline.parse_ass_style(bom_ass)
		t.eq(st.playres_y, 1080)

		local zero_ass = "[Script Info]\nPlayResY: 0\n"
		local st0 = timeline.parse_ass_style(zero_ass)
		t.ok(st0.playres_y > 0, "PlayResY: 0 must fall back to positive value, got: " .. tostring(st0.playres_y))

		local bom_dlg = "\239\187\191Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,Hello\n"
		local entries = timeline.parse_subtitle_content(bom_dlg, "ass")
		t.eq(#entries, 1)
		t.eq(entries[1].text, "Hello")
	end)

	-- BUG-013 & BUG-014 & BUG-015: prefetch gen guard, backward seek rewind, async ASS style invalidation
	t.test("timeline invalidates fallback style after async ffmpeg, rewinds on backward seek, and guards gen on reset", function()
		local env, _, timeline = setup_timeline({ prefetch_concurrency = 1, prefetch_ahead = 2 })
		env.props["path"] = "/tmp/video.mkv"
		env.props["track-list"] = { { type = "sub", selected = true, ["ff-index"] = 2 } }
		env.props["playback-time"] = 20

		local ffmpeg_cb = nil
		local lookup_cbs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			local cmd = tbl.args[1]
			if cmd == "sh" then
				return true, { status = 0, stdout = "/usr/bin/ffmpeg\n" }
			elseif cmd == "/usr/bin/ffmpeg" then
				ffmpeg_cb = cb
				return nil -- defer
			elseif cmd == "curl" then
				lookup_cbs[#lookup_cbs + 1] = cb
				return nil -- defer
			end
			return true, { status = 0, stdout = "" }
		end

		timeline.on_file_loaded()
		env.advance(0.7)
		-- Query style BEFORE ffmpeg completes -> caches fallback "options" style
		local s_before = timeline.get_native_style()
		t.eq(s_before.source, "options")

		-- Now complete ffmpeg extraction with ASS content
		local ass_data = "[Script Info]\nPlayResY: 1080\n[V4+ Styles]\nFormat: Name, Fontname, Fontsize\nStyle: Default,MyAssFont,60\n[Events]\n"
			.. "Dialogue: 0,0:00:05.00,0:00:06.00,Default,,0,0,0,,Early line\n"
			.. "Dialogue: 0,0:00:25.00,0:00:26.00,Default,,0,0,0,,Late line\n"
		ffmpeg_cb(true, { status = 0, stdout = ass_data })

		-- BUG-015: style MUST now reflect extracted ASS
		local s_after = timeline.get_native_style()
		t.eq(s_after.source, "ass")
		t.eq(s_after.font, "MyAssFont")
		t.eq(s_after.playres_y, 1080)

		-- BUG-014: playback was at 20s so "Late line" was queued first; now seek backward to 1s!
		t.eq(#lookup_cbs, 1)
		env.props["playback-time"] = 1
		lookup_cbs[1](true, { status = 0, stdout = '{"responseStatus":200,"responseData":{"translatedText":"Gec"}}' })
		env.advance(1.1)
		-- Must have rewound and started prefetching "Early line" (t=5s)
		t.eq(#lookup_cbs, 2, "backward seek must rewind tl.cur and prefetch earlier line")

		-- BUG-013: reset while request #2 is in-flight; finishing #2 must not spawn new prefetch
		timeline.reset()
		local before_reset_count = #lookup_cbs
		lookup_cbs[2](true, { status = 0, stdout = '{"responseStatus":200,"responseData":{"translatedText":"Erken"}}' })
		env.advance(2.0)
		t.eq(#lookup_cbs, before_reset_count, "stale prefetch callback after reset must be ignored")
	end)

	-- BUG-019: cache ~ expansion, newest entries kept on load, non-table entry safety, unique tmp & mkdir --
	t.test("cache expands ~, keeps newest entries on load, survives bad entries, and passes -- to mkdir", function()
		local env = mock_mp.new()
		env.time = 100
		env.install()
		local cache = require("cache")

		local tmp_dir = "/tmp/mpv-scripts-test-cache-" .. tostring(os.time())
		os.execute("mkdir -p " .. tmp_dir)
		local cache_path = tmp_dir .. "/cache.json"
		local f = io.open(cache_path, "w")
		-- 3 entries (used 10, 20, 30) plus a malformed non-table entry; limit=2 should keep 20 and 30!
		f:write('{"version":1,"entries":["bad",{"key":"k1","value":"v1","used":10},{"key":"k2","value":"v2","used":20},{"key":"k3","value":"v3","used":30}]}')
		f:close()

		local mkdir_args = nil
		env.subprocess_handler = function(tbl)
			if tbl.args[1] == "mkdir" then
				mkdir_args = tbl.args
			end
			return true, { status = 0, stdout = "" }
		end

		local ok, err = pcall(cache.init, {
			disk_cache = true,
			cache_dir = tmp_dir,
			cache_max_entries = 2,
			provider = "mymemory",
			lang_from = "en",
			lang_to = "tr",
			verbose = false,
		})
		t.ok(ok, "cache.init crashed on malformed entry: " .. tostring(err))
		t.eq(cache.get_by_key("k1"), nil, "oldest entry k1 should be dropped when limit=2")
		t.eq(cache.get_by_key("k2"), "v2", "newer entry k2 should be kept")
		t.eq(cache.get_by_key("k3"), "v3", "newest entry k3 should be kept")

		cache.store("k4", "v4", true)
		t.ok(cache.save_now(), "save_now should succeed")
		t.ok(mkdir_args and mkdir_args[3] == "--", "mkdir must pass -- before cache_dir")

		os.remove(cache_path)
		os.execute("rmdir " .. tmp_dir .. " 2>/dev/null || true")
	end)

	t.test("timeline ignores secondary-sid, guards stale async gen before loading reset, resolves relative external sub, and cache trims ollama_model", function()
		local env, opts, timeline, _, cache = setup_timeline({ provider = "ollama", ollama_model = " gemma3:4b " })
		t.eq(cache.lookup_cache_key("sentence", "hi"), "ollama:gemma3:4b|sentence|en>tr|hi", "cache key must trim ollama_model")

		-- secondary-sid bitmap track selected after primary text track must be ignored
		local ext_dir = "/tmp/mpv-tl-rel-" .. tostring(os.time())
		os.execute("mkdir -p " .. ext_dir)
		local rel_sub = ext_dir .. "/ep1.srt"
		local f = assert(io.open(rel_sub, "w"))
		f:write("1\n00:00:01,000 --> 00:00:02,000\nRelative line\n")
		f:close()

		env.props["working-directory"] = ext_dir
		env.props["secondary-sid"] = 2
		env.props["track-list"] = {
			{ type = "sub", id = 2, selected = true, codec = "hdmv_pgs_subtitle", ["ff-index"] = 5 },
			{ type = "sub", id = 1, selected = true, external = true, ["external-filename"] = "ep1.srt" },
		}
		local curl_calls = 0
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				curl_calls = curl_calls + 1
				cb(true, { status = 0, stdout = '{"message":{"content":"ok"}}' })
			end
			return nil
		end
		timeline.schedule_reload(0.05)
		env.advance(0.1)
		t.ok(curl_calls >= 1, "relative external sub must be resolved against working-directory and skip secondary-sid")

		os.remove(rel_sub)
		os.execute("rmdir " .. ext_dir .. " 2>/dev/null || true")

		-- Stale async ffmpeg callback must not clobber tl.loading of a newer load
		local env2, _, timeline2 = setup_timeline({ prefetch_concurrency = 1, prefetch_ahead = 2 })
		env2.props["path"] = "/tmp/video.mkv"
		env2.props["track-list"] = { { type = "sub", id = 1, selected = true, ["ff-index"] = 2 } }
		local ffmpeg_cbs = {}
		env2.subprocess_handler = function(tbl, is_async, cb)
			local cmd = tbl.args and tbl.args[1]
			if cmd == "sh" then
				return true, { status = 0, stdout = "/usr/bin/ffmpeg\n" }
			elseif cmd == "/usr/bin/ffmpeg" then
				ffmpeg_cbs[#ffmpeg_cbs + 1] = cb
				return nil
			end
			return true, { status = 0, stdout = "" }
		end
		timeline2.schedule_reload(0.05)
		env2.advance(0.1)
		t.eq(#ffmpeg_cbs, 1)
		-- Reset and start a second extraction
		timeline2.reset()
		timeline2.schedule_reload(0.05)
		env2.advance(0.1)
		t.eq(#ffmpeg_cbs, 2)
		-- First (stale) extraction finishes -> must NOT clear tl.loading for second extraction
		ffmpeg_cbs[1](true, { status = 0, stdout = "" })
		timeline2.schedule_reload(0.05)
		env2.advance(0.1)
		t.eq(#ffmpeg_cbs, 2, "stale ffmpeg callback must not clear tl.loading and trigger duplicate extraction")
	end)

	t.test("llamacpp cache key scoping and single-concurrency prefetch yielding", function()
		local env, opts, timeline, providers, cache = setup_timeline({
			provider = "llamacpp",
			llamacpp_url = "http://127.0.0.1:8080",
			llamacpp_model = "",
			prefetch = true,
			prefetch_concurrency = 3,
			prefetch_ahead = 5,
		})
		t.eq(cache.lookup_cache_key("sentence", "hi"), "llamacpp|sentence|en>tr|hi")
		opts.llamacpp_model = " qwen3 "
		t.eq(cache.lookup_cache_key("sentence", "hi"), "llamacpp:qwen3|sentence|en>tr|hi")

		local ext_dir = "/tmp/mpv-tl-llama-" .. tostring(os.time())
		os.execute("mkdir -p " .. ext_dir)
		local sub_path = ext_dir .. "/ep.srt"
		local f = assert(io.open(sub_path, "w"))
		f:write("1\n00:00:01,000 --> 00:00:02,000\nLine one\n\n2\n00:00:03,000 --> 00:00:04,000\nLine two\n")
		f:close()

		env.props["track-list"] = {
			{ type = "sub", id = 1, selected = true, external = true, ["external-filename"] = sub_path },
		}

		local cbs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl.args and tbl.args[1] == "curl" then
				cbs[#cbs + 1] = cb
			end
			return nil
		end

		-- Live request in flight -> prefetch must yield
		providers.lookup("sentence", "live line", function() end)
		t.eq(providers.has_live_request(), true)
		t.eq(#cbs, 1)

		timeline.schedule_reload(0.05)
		env.advance(0.1)
		t.eq(#cbs, 1, "prefetch must yield while llamacpp live request is inflight")

		-- Finish live request -> next retry fires exactly 1 prefetch request despite prefetch_concurrency=3
		cbs[1](true, { status = 0, stdout = '{"choices":[{"message":{"content":"canli"}}]}' })
		t.eq(providers.has_live_request(), false)
		env.advance(0.6)
		t.eq(#cbs, 2, "llamacpp prefetch must cap concurrency to 1")

		os.remove(sub_path)
		os.execute("rmdir " .. ext_dir .. " 2>/dev/null || true")
	end)
end
