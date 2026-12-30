local mock_mp = require("tests.mock_mp")

local function eq_list(t, actual, expected, label)
	t.eq(#actual, #expected, label .. " length")
	for i = 1, #expected do
		t.eq(actual[i], expected[i], label .. "[" .. i .. "]")
	end
end

return function(t)
	t.test("subsync backends: argv generation, auto priority, and suba .ass conversion", function()
		local env = mock_mp.new()
		env.install()
		local backends = dofile("subsync/backends.lua")
		backends.clear_cache()

		local probe_all_ok = function()
			return true
		end

		-- suba with tuning flags
		local args, err = backends.build_args("suba", {
			mode = "audio",
			ref_path = "/v/movie.mkv",
			input_sub = "/v/movie.srt",
			output_sub = "/tmp/out.srt",
		}, {
			suba_path = "suba",
			suba_model = "small",
			suba_duration = 90,
			suba_threshold = 0.25,
		}, probe_all_ok)
		t.eq(err, nil, "suba build_args err")
		eq_list(t, args, {
			"suba",
			"/v/movie.srt",
			"/v/movie.mkv",
			"-o",
			"/tmp/out.srt",
			"-m",
			"small",
			"-d",
			"90",
			"--threshold",
			"0.25",
		}, "suba args")

		-- suba rejects sub-to-sub
		local bad_eng, bad_err = backends.resolve_engine("sub", "suba", {}, probe_all_ok)
		t.eq(bad_eng, nil, "suba must not resolve for sub mode")
		t.ok(bad_err ~= nil, "suba sub-mode error expected")

		-- suba converts .ass -> .srt, alass preserves .ass
		local ext_suba, conv_suba = backends.output_extension("suba", "ass")
		t.eq(ext_suba, "srt", "suba .ass output ext")
		t.eq(conv_suba, true, "suba .ass converted flag")
		local ext_alass, conv_alass = backends.output_extension("alass", "ass")
		t.eq(ext_alass, "ass", "alass preserves .ass")
		t.eq(conv_alass, false, "alass not converted")

		-- alass with options
		local alass_args, aerr = backends.build_args("alass", {
			mode = "sub",
			ref_path = "/v/ref.srt",
			input_sub = "/v/bad.ass",
			output_sub = "/tmp/out.ass",
		}, {
			alass_path = "alass-cli",
			alass_no_splits = true,
			alass_split_penalty = 12,
		}, probe_all_ok)
		t.eq(aerr, nil, "alass build_args err")
		eq_list(t, alass_args, {
			"alass-cli",
			"/v/ref.srt",
			"/v/bad.ass",
			"/tmp/out.ass",
			"--no-splits",
			"--split-penalty",
			"12",
		}, "alass args")

		-- ffsubsync with silero vad & gss
		local ffs_args, ferr = backends.build_args("ffsubsync", {
			mode = "audio",
			ref_path = "/v/movie.mkv",
			input_sub = "/v/bad.srt",
			output_sub = "/tmp/out.srt",
		}, {
			ffsubsync_path = "ffsubsync",
			ffsubsync_vad = "silero",
			ffsubsync_max_offset = 120,
			ffsubsync_gss = true,
		}, probe_all_ok)
		t.eq(ferr, nil, "ffsubsync build_args err")
		eq_list(t, ffs_args, {
			"ffsubsync",
			"/v/movie.mkv",
			"-i",
			"/v/bad.srt",
			"-o",
			"/tmp/out.srt",
			"--vad",
			"silero",
			"--max-offset-seconds",
			"120",
			"--gss",
		}, "ffsubsync args")

		-- auto resolution priority: skips missing suba -> picks alass
		local probe_no_suba = function(bin)
			return bin == "alass-cli" or bin == "ffsubsync"
		end
		local resolved, rerr = backends.resolve_engine("audio", "auto", {}, probe_no_suba)
		t.eq(rerr, nil, "auto audio err")
		t.eq(resolved, "alass", "auto audio should fall back to alass when suba missing")

		local probe_only_ffs = function(bin)
			return bin == "ffsubsync"
		end
		local resolved_sub, rserr = backends.resolve_engine("sub", "auto", {}, probe_only_ffs)
		t.eq(rserr, nil, "auto sub err")
		t.eq(resolved_sub, "ffsubsync", "auto sub should fall back to ffsubsync")
	end)

	t.test("subsync tracks: external/embedded/bitmap detection, multi-audio, and output paths", function()
		local tracks = dofile("subsync/tracks.lua")

		local list = {
			{ type = "audio", id = 1, ["ff-index"] = 1, selected = false, lang = "eng" },
			{ type = "audio", id = 2, ["ff-index"] = 2, selected = true, lang = "jpn" },
			{ type = "sub", id = 1, ["ff-index"] = 3, selected = true, codec = "ass", external = false, lang = "eng" },
			{ type = "sub", id = 2, ["ff-index"] = 4, selected = false, codec = "hdmv_pgs_subtitle", external = false },
			{
				type = "sub",
				id = 3,
				selected = false,
				codec = "subrip",
				external = true,
				["external-filename"] = "/media/show.tr.srt",
				lang = "tur",
			},
		}

		local active = tracks.get_active_sub(list)
		t.ok(active ~= nil, "active sub found")
		t.eq(active.ext, "ass", "active sub ext")
		t.eq(active.is_bitmap, false, "ass is not bitmap")

		local refs = tracks.get_reference_subs(list, active.id)
		t.eq(#refs, 1, "bitmap sub should be filtered out from reference subs")
		t.eq(refs[1].id, 3, "external srt ref sub id")

		local audio = tracks.get_active_audio(list)
		t.ok(audio ~= nil, "active audio found")
		t.eq(audio.needs_extract, true, "second audio track should require extraction")
		t.eq(audio.ff_index, 2, "audio ff_index")

		local sub_args = tracks.build_sub_extract_args("ffmpeg", "/media/ep1.mkv", 3, "/tmp/in.ass")
		eq_list(t, sub_args, {
			"ffmpeg",
			"-y",
			"-nostdin",
			"-loglevel",
			"error",
			"-i",
			"/media/ep1.mkv",
			"-map",
			"0:3",
			"/tmp/in.ass",
		}, "ffmpeg sub extract args")

		local audio_args = tracks.build_audio_extract_args("ffmpeg", "/media/ep1.mkv", 2, "/tmp/audio.mka")
		eq_list(t, audio_args, {
			"ffmpeg",
			"-y",
			"-nostdin",
			"-loglevel",
			"error",
			"-i",
			"/media/ep1.mkv",
			"-map",
			"0:2",
			"-vn",
			"-c:a",
			"copy",
			"/tmp/audio.mka",
		}, "ffmpeg stream-copy audio extract args")

		local multi_args = tracks.build_multi_extract_args("ffmpeg", "/media/ep1.mkv", {
			{ kind = "sub", ff_index = 3, out_path = "/tmp/in.ass" },
			{ kind = "audio", ff_index = 2, out_path = "/tmp/audio.mka" },
		})
		eq_list(t, multi_args, {
			"ffmpeg",
			"-y",
			"-nostdin",
			"-loglevel",
			"error",
			"-i",
			"/media/ep1.mkv",
			"-map",
			"0:3",
			"/tmp/in.ass",
			"-map",
			"0:2",
			"-vn",
			"-c:a",
			"copy",
			"/tmp/audio.mka",
		}, "ffmpeg single-pass multi extract args")

		t.eq(
			tracks.resolve_output_path("/media/ep1.mkv", active, "srt", "beside", "/tmp", "1"),
			"/media/ep1.synced.srt",
			"beside save path"
		)
		t.eq(
			tracks.resolve_output_path("/media/ep1.mkv", refs[1], "srt", "overwrite", "/tmp", "1"),
			"/media/show.tr.srt",
			"overwrite external same-ext path"
		)
	end)

	t.test("subsync manual: 2-point linear delay and speed calculation", function()
		local manual = dofile("subsync/manual.lua")

		-- Constant +2.5s offset
		local r1, e1 = manual.compute_linear_sync(
			{ sub_time = 10, audio_time = 12.5 },
			{ sub_time = 110, audio_time = 112.5 }
		)
		t.eq(e1, nil, "constant offset err")
		t.ok(math.abs(r1.sub_speed - 1.0) < 1e-6, "speed should be 1.0")
		t.ok(math.abs(r1.sub_delay - 2.5) < 1e-6, "delay should be 2.5")

		-- FPS drift: 23.976 -> 25 fps (speed = 25/23.976)
		local ratio = 25 / 23.976
		local r2, e2 = manual.compute_linear_sync(
			{ sub_time = 100, audio_time = 100 * ratio - 1.5 },
			{ sub_time = 1100, audio_time = 1100 * ratio - 1.5 }
		)
		t.eq(e2, nil, "fps drift err")
		t.ok(math.abs(r2.sub_speed - ratio) < 1e-5, "speed should match 25/23.976")
		t.ok(math.abs(r2.sub_delay - -1.5) < 1e-4, "delay should match -1.5")

		-- Degenerate points rejected
		local r3, e3 = manual.compute_linear_sync(
			{ sub_time = 10, audio_time = 10 },
			{ sub_time = 10.2, audio_time = 10.2 }
		)
		t.eq(r3, nil, "too-close points must fail")
		t.ok(e3 ~= nil, "too-close error expected")
	end)

	t.test(
		"subsync integration: OSD menu, zero-subprocess probe, single-pass extract, cache, revert, cancel",
		function()
			local dummy_suba = "/tmp/subsync_test_suba_bin"
			local dummy_ffs = "/tmp/subsync_test_ffs_bin"
			local f1 = assert(io.open(dummy_suba, "w"))
			f1:close()
			local f2 = assert(io.open(dummy_ffs, "w"))
			f2:close()

			local env = mock_mp.new()
			env.opt_overrides["subsync"] = {
				suba_path = dummy_suba,
				alass_path = "/tmp/subsync_test_missing_alass",
				ffsubsync_path = dummy_ffs,
			}
			env.props["path"] = "/media/movie.mkv"
			env.props["sid"] = "1"
			env.props["sub-delay"] = 1.25
			env.props["sub-speed"] = 1.0
			env.props["track-list"] = {
				{ type = "audio", id = 1, ["ff-index"] = 1, selected = false, lang = "eng" },
				{ type = "audio", id = 2, ["ff-index"] = 2, selected = true, lang = "jpn" },
				{
					type = "sub",
					id = 1,
					["ff-index"] = 3,
					selected = true,
					codec = "subrip",
					external = false,
					lang = "eng",
				},
			}

			local pending_cb = nil
			local defer_next = false
			env.subprocess_handler = function(_, is_async, cb)
				if not is_async then
					return true, { status = 1, stdout = "", stderr = "" }
				end
				if defer_next then
					pending_cb = cb
					return nil
				end
				return { success = true, result = { status = 0, stdout = "", stderr = "" } }
			end

			env.install()
			dofile("subsync/main.lua")

			-- Open menu with 'n' (must NOT spawn any `which` subprocesses)
			env.press_key("n")
			for _, sp in ipairs(env.subprocesses) do
				t.ok(not (sp.args and sp.args[1] == "which"), "must not spawn synchronous 'which' subprocess")
			end
			local ov = env.overlays[1]
			t.ok(ov ~= nil and not ov.removed, "menu overlay should open on 'n'")
			t.ok(
				ov.data:find("\\p1}", 1, true) ~= nil and ov.data:find("\\p0}", 1, true) ~= nil,
				"boxed ASS rect drawing"
			)
			t.ok(ov.data:find("Sync to audio", 1, true) ~= nil, "menu should show Sync to audio")
			t.ok(ov.data:find("[missing]", 1, true) == nil, "main menu must not clutter labels with [missing]/[ok]")
			t.ok(ov.data:find("Audio engine:", 1, true) == nil, "main menu must not show engine selector rows")

			-- Press '1' to trigger audio sync (auto-closes menu, embedded sub + 2nd audio -> SINGLE ffmpeg pass -> suba)
			env.press_key("1")
			t.ok(ov.removed, "menu should auto-close when starting sync (autosubsync-mpv style)")

			local ffmpeg_calls = {}
			local suba_count = 0
			for _, sp in ipairs(env.subprocesses) do
				if sp.args and sp.args[1] == "ffmpeg" then
					ffmpeg_calls[#ffmpeg_calls + 1] = sp.args
				elseif sp.args and sp.args[1] == dummy_suba then
					suba_count = suba_count + 1
				end
			end
			t.eq(#ffmpeg_calls, 1, "embedded sub + 2nd audio must extract in a single ffmpeg pass")
			t.eq(suba_count, 1, "should run suba backend")
			local joined = table.concat(ffmpeg_calls[1], " ")
			t.ok(joined:find("-map 0:3", 1, true) ~= nil, "single ffmpeg pass should map embedded sub 0:3")
			t.ok(
				joined:find("-map 0:2 -vn -c:a copy", 1, true) ~= nil,
				"single ffmpeg pass should stream-copy audio 0:2"
			)

			local saw_sub_add = false
			for _, cmd in ipairs(env.commands) do
				if cmd[1] == "sub-add" and cmd[3] == "select" then
					saw_sub_add = true
				end
			end
			t.ok(saw_sub_add, "should load synced subtitle via sub-add select")
			t.eq(env.props["sub-delay"], 0, "sub-delay reset to 0")
			t.eq(env.props["sub-speed"], 1, "sub-speed reset to 1")

			-- Reopen menu and run second sync on same file -> must hit extraction cache (0 new ffmpeg calls!)
			env.press_key("n")
			env.press_key("1")
			local ffmpeg_after_retry = 0
			for _, sp in ipairs(env.subprocesses) do
				if sp.args and sp.args[1] == "ffmpeg" then
					ffmpeg_after_retry = ffmpeg_after_retry + 1
				end
			end
			t.eq(ffmpeg_after_retry, 1, "retry on same file must reuse cached extractions without re-running ffmpeg")

			-- Reopen menu and press '5' to Revert to original
			env.press_key("n")
			env.press_key("5")
			t.eq(env.props["sid"], "1", "revert should restore original sid")
			t.eq(env.props["sub-delay"], 1.25, "revert should restore original sub-delay")

			-- Test Cancel on an in-flight async sync (reopen menu while running)
			defer_next = true
			env.press_key("1")
			t.ok(pending_cb ~= nil, "async job should be in flight")
			env.press_key("n")
			t.ok(ov.data:find("Cancel running sync", 1, true) ~= nil, "Cancel item should appear while syncing")
			env.press_key("6")
			t.eq(#env.aborted_handles, 1, "Cancel should call abort_async_command")

			-- Close menu with MBTN_RIGHT
			env.press_key("MBTN_RIGHT")
			t.ok(ov.removed, "MBTN_RIGHT should close menu")

			os.remove(dummy_suba)
			os.remove(dummy_ffs)
		end
	)

	t.test("subsync regressions: dir probe, external audio, abs paths, safe overwrite, silent end-file", function()
		local backends = dofile("subsync/backends.lua")
		backends.clear_cache()
		t.eq(
			backends.is_available("suba", { suba_path = "/tmp" }),
			false,
			"directory path must not be treated as binary"
		)

		local tracks = dofile("subsync/tracks.lua")
		t.eq(
			tracks.resolve_abs_path("movie.mkv", "/home/user/videos"),
			"/home/user/videos/movie.mkv",
			"resolve relative"
		)
		t.eq(tracks.resolve_abs_path("/abs/movie.mkv", "/home/user/videos"), "/abs/movie.mkv", "keep absolute")
		t.eq(
			tracks.resolve_abs_path("https://example.com/v.mp4", "/home/user"),
			"https://example.com/v.mp4",
			"keep url"
		)

		local ext_audio = tracks.get_active_audio({
			{ type = "audio", id = 1, ["ff-index"] = 1, selected = false, external = false },
			{
				type = "audio",
				id = 2,
				["ff-index"] = 0,
				selected = true,
				external = true,
				["external-filename"] = "dub.mka",
			},
		})
		t.eq(ext_audio.external, true, "external audio detected")
		t.eq(ext_audio.needs_extract, false, "external audio must not trigger ffmpeg extraction from video")

		-- Integration: overwrite mode + external audio + silent end-file cancel
		local dummy_suba = "/tmp/subsync_reg_suba"
		local ext_sub = "/tmp/subsync_reg_movie.srt"
		local f1 = assert(io.open(dummy_suba, "w"))
		f1:close()
		local f2 = assert(io.open(ext_sub, "w"))
		f2:write("1\n00:00:01,000 --> 00:00:02,000\nHello\n")
		f2:close()

		local env = mock_mp.new()
		env.opt_overrides["subsync"] = {
			suba_path = dummy_suba,
			save_mode = "overwrite",
		}
		env.props["working-directory"] = "/tmp"
		env.props["path"] = "subsync_reg_movie.mkv"
		env.props["sid"] = "1"
		env.props["sub-delay"] = 0
		env.props["sub-speed"] = 1
		env.props["track-list"] = {
			{ type = "audio", id = 1, ["ff-index"] = 1, selected = false, external = false },
			{
				type = "audio",
				id = 2,
				["ff-index"] = 0,
				selected = true,
				external = true,
				["external-filename"] = "subsync_reg_dub.mka",
			},
			{
				type = "sub",
				id = 1,
				selected = true,
				codec = "subrip",
				external = true,
				["external-filename"] = "subsync_reg_movie.srt",
			},
		}

		local defer_next = false
		env.subprocess_handler = function(tbl, is_async)
			if not is_async then
				return true, { status = 1, stdout = "", stderr = "" }
			end
			if defer_next then
				return nil
			end
			-- Simulate suba writing to its -o output path
			local out_arg = tbl.args and tbl.args[5]
			if out_arg then
				local of = assert(io.open(out_arg, "wb"))
				of:write("1\n00:00:02,000 --> 00:00:03,000\nSynced\n")
				of:close()
			end
			return { success = true, result = { status = 0, stdout = "", stderr = "" } }
		end

		env.install()
		dofile("subsync/main.lua")

		-- Quick sync via Alt+n
		env.press_key("Alt+n")

		t.eq(#env.subprocesses, 1, "external sub + external audio must run 0 ffmpeg calls, only suba")
		local suba_args = env.subprocesses[1].args
		t.eq(suba_args[2], "/tmp/subsync_reg_movie.srt", "input sub resolved to abs path")
		t.eq(suba_args[3], "/tmp/subsync_reg_dub.mka", "external audio passed directly as ref_path")
		t.ok(suba_args[5] ~= "/tmp/subsync_reg_movie.srt", "overwrite must write to temp file first, not in-place")

		-- Verify overwritten file content & sub-reload (not sub-add)
		local rf = assert(io.open(ext_sub, "rb"))
		local content = rf:read("*a")
		rf:close()
		t.ok(content:find("Synced", 1, true) ~= nil, "overwritten file should contain synced content")

		local saw_reload = false
		for _, cmd in ipairs(env.commands) do
			if cmd[1] == "sub-reload" then
				saw_reload = true
			end
			t.ok(cmd[1] ~= "sub-add", "in-place overwrite should use sub-reload, not sub-add")
		end
		t.ok(saw_reload, "in-place overwrite should call sub-reload")

		-- Silent cancel on end-file
		defer_next = true
		env.press_key("Alt+n")
		local osd_before = #env.osd_messages
		env.fire_event("end-file")
		t.eq(#env.aborted_handles, 1, "end-file should abort active job")
		t.eq(#env.osd_messages, osd_before, "end-file cancel must be silent (no OSD spam)")

		os.remove(dummy_suba)
		os.remove(ext_sub)
	end)

	t.test("subsync hardening: quick_sync ask menu, end-file cleanup, tilde expansion, font sanitize, atomic overwrite", function()
		-- 1. backends.build_args("suba", ...) expands ~/ in suba_model
		local env_b = mock_mp.new()
		env_b.install()
		local backends = dofile("subsync/backends.lua")
		backends.clear_cache()
		local home = os.getenv("HOME") or ""
		if home ~= "" then
			local args = backends.build_args("suba", {
				mode = "audio",
				ref_path = "/v/movie.mkv",
				input_sub = "/v/movie.srt",
				output_sub = "/tmp/out.srt",
			}, {
				suba_path = "suba",
				suba_model = "~/models/ggml-small.bin",
			}, function()
				return true
			end)
			t.eq(args[7], home .. "/models/ggml-small.bin", "suba_model must expand ~/")
		end

		-- 2. subsync/menu.lua strips {}\r\n from opts.font instead of escaping into {\fn...}
		local env_m = mock_mp.new()
		env_m.install()
		local menu_mod = dofile("subsync/menu.lua")
		local m = menu_mod.new({ font = "sans\\serif{bad}\nname" }, {
			get_main_items = function()
				return { { label = "Item 1" } }
			end,
		})
		m.open("main")
		local mov = env_m.overlays[1]
		t.ok(mov.data:find("\\fnsansserifbadname\\", 1, true) ~= nil, "font tag must strip {}\\r\\n, got: " .. mov.data)

		-- 3. key_quick_sync with audio_engine="ask" opens pick_engine menu; end-file closes menu & clears pending_ask
		local env = mock_mp.new()
		env.opt_overrides["subsync"] = {
			audio_engine = "ask",
			ffmpeg_path = "~/bin/ffmpeg",
		}
		env.props["path"] = "/media/movie.mkv"
		env.props["track-list"] = {
			{ type = "sub", id = 1, ["ff-index"] = 2, selected = true, codec = "subrip", external = false },
		}
		env.install()
		dofile("subsync/main.lua")
		env.press_key("Alt+n")
		local ov = env.overlays[1]
		t.ok(ov ~= nil and not ov.removed, "Alt+n with audio_engine=ask must open menu")
		t.ok(ov.data:find("Select Engine", 1, true) ~= nil, "Alt+n with audio_engine=ask must open pick_engine view")
		env.fire_event("end-file")
		t.ok(ov.removed, "end-file must close open menu")

		-- 4. ffmpeg_path expands ~/ and temp paths include random hex suffix + atomic overwrite uses rename
		local dummy_suba = "/tmp/subsync_atom_suba"
		local ext_sub = "/tmp/subsync_atom_sub.srt"
		local f1 = assert(io.open(dummy_suba, "w"))
		f1:close()
		local f2 = assert(io.open(ext_sub, "w"))
		f2:write("1\n00:00:01,000 --> 00:00:02,000\nOld\n")
		f2:close()

		local orig_rename = os.rename
		local renamed_dest = nil
		os.rename = function(src, dst)
			renamed_dest = { src = src, dst = dst }
			return orig_rename(src, dst)
		end

		local env2 = mock_mp.new()
		env2.opt_overrides["subsync"] = {
			suba_path = dummy_suba,
			ffmpeg_path = "~/bin/ffmpeg",
			save_mode = "overwrite",
		}
		env2.props["working-directory"] = "/tmp"
		env2.props["path"] = "subsync_atom_movie.mkv"
		env2.props["track-list"] = {
			{ type = "sub", id = 1, selected = true, codec = "subrip", external = true, ["external-filename"] = "subsync_atom_sub.srt" },
		}
		local suba_out_arg = nil
		env2.subprocess_handler = function(tbl, is_async)
			if not is_async then
				return true, { status = 1, stdout = "", stderr = "" }
			end
			suba_out_arg = tbl.args and tbl.args[5]
			if suba_out_arg then
				local of = assert(io.open(suba_out_arg, "wb"))
				of:write("1\n00:00:02,000 --> 00:00:03,000\nAtomic\n")
				of:close()
			end
			return { success = true, result = { status = 0, stdout = "", stderr = "" } }
		end
		env2.install()
		dofile("subsync/main.lua")
		env2.press_key("Alt+n")
		os.rename = orig_rename

		t.ok(suba_out_arg and suba_out_arg:match("subsync_out_%d+_%d+_%x+%.srt$"), "temp path must include random hex suffix, got: " .. tostring(suba_out_arg))
		t.ok(renamed_dest ~= nil and renamed_dest.dst == ext_sub, "in-place overwrite must atomically rename into destination")

		os.remove(dummy_suba)
		os.remove(ext_sub)
	end)
end
