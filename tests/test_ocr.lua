local mock_mp = require("tests.mock_mp")

return function(t)
	local function setup(opt_extra)
		local env = mock_mp.new()
		env.time = 100
		env.install()
		local ocr = require("ocr")
		local opts = {
			ocr_backend = "tesseract",
			ocr_tesseract_bin = "tesseract",
			ocr_ffmpeg_bin = "ffmpeg",
			ocr_crop_h = 0.25,
			ocr_scale = 2,
			ocr_sharpen = true,
			ocr_lang = "",
			lang_from = "en",
			ocr_min_chars = 2,
			ocr_max_chars = 200,
			ocr_min_alpha_ratio = 0.5,
			ocr_psm = 6,
			ocr_oem = 1,
			ocr_tessconfig = "",
			ocr_blacklist = "",
			ocr_command = "",
			ocr_daemon = false,
			ocr_threads = 4,
			ocr_model_dir = "",
			ocr_capture_mode = "auto",
			ocr_auto_method = "analysis",
			ocr_auto_interval = 0.3,
			ocr_stable_sim = 0.80,
			ocr_diff_sim = 0.93,
			baiduocr_api_key = "baidu-ak-secret",
			baiduocr_secret_key = "baidu-sk-secret",
			verbose = false,
		}
		for k, v in pairs(opt_extra or {}) do
			opts[k] = v
		end
		ocr.init(opts)
		return env, opts, ocr
	end

	-- BUG-008: bin_available must accept absolute paths like /nix/store/.../bin/tesseract
	t.test("ocr tesseract backend check accepts absolute binary paths and rejects shell metachars", function()
		local env, opts, ocr = setup({ ocr_tesseract_bin = "/nix/store/abc-tesseract/bin/tesseract" })
		env.subprocess_handler = function()
			return true, { status = 0, stdout = "/nix/store/abc-tesseract/bin/tesseract\n" }
		end
		local b = ocr.get_backend("tesseract")
		t.eq(b.check(), true, "absolute binary path must be accepted")

		opts.ocr_tesseract_bin = "-flag"
		t.eq(b.check(), false, "leading dash must be rejected")
		opts.ocr_tesseract_bin = "/tmp/../bin/tesseract"
		t.eq(b.check(), false, "dotdot traversal must be rejected")
	end)

	-- BUG-001: custom OCR backend must pass image_path/lang via positional args $1/$2 without shell injection or % crash
	t.test("ocr custom backend prevents shell injection and % capture errors", function()
		local env, opts, ocr = setup({ ocr_backend = "custom", ocr_command = "myocr '{image}' -l {lang}" })
		local captured = nil
		env.subprocess_handler = function(tbl, is_async, cb)
			captured = tbl
			if cb then
				cb(true, { status = 0, stdout = "Recognized text" }, nil)
			end
			return nil
		end
		local b = ocr.get_backend("custom")
		local out, err
		local evil_path = "/tmp/dir %20 ; touch /tmp/pwned/mpv-ocr-1.png"
		local ok, crash = pcall(b.recognize, evil_path, function(text, e)
			out, err = text, e
		end)
		t.ok(ok, "must not crash on %20 in image_path: " .. tostring(crash))
		t.eq(err, nil)
		t.eq(out, "Recognized text")
		-- Shell source must NOT contain the raw evil_path; it must be passed in argv $1
		t.ok(not captured.args[3]:find("touch /tmp/pwned", 1, true), "image_path must not be interpolated into shell source: " .. tostring(captured.args[3]))
		t.eq(captured.args[5], evil_path, "image_path must be passed as $1")
	end)

	-- BUG-002: Baidu OCR passes secrets + >128KB payload via stdin (-K -) instead of argv
	t.test("ocr baiduocr passes secrets and large image payload via stdin (-K -)", function()
		local env, _, ocr = setup({ ocr_backend = "baiduocr" })
		-- Create a >130KB dummy capture file to verify no huge argv
		local img_path = "/tmp/mpv-ocr-test-baidu.png"
		local f = io.open(img_path, "wb")
		f:write(string.rep("A", 140000))
		f:close()

		local reqs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			reqs[#reqs + 1] = tbl
			if #reqs == 1 then
				cb(true, { status = 0, stdout = '{"access_token":"tok-secret-999","expires_in":3600}' })
			else
				cb(true, { status = 0, stdout = '{"words_result":[{"words":"Hello OCR"}]}' })
			end
			return nil
		end

		local got, gerr
		ocr.get_backend("baiduocr").recognize(img_path, function(text, err)
			got, gerr = text, err
		end)
		os.remove(img_path)

		t.eq(gerr, nil)
		t.eq(got, "Hello OCR")
		t.eq(#reqs, 2)
		-- Token request must not expose client_secret in argv
		local argv1 = table.concat(reqs[1].args, " ")
		t.ok(not argv1:find("baidu-sk-secret", 1, true), "baidu secret leaked in argv")
		t.ok(argv1:find("-K -", 1, true) ~= nil)
		-- OCR request must not expose token or 140KB body in argv
		local argv2 = table.concat(reqs[2].args, " ")
		t.ok(not argv2:find("tok-secret-999", 1, true), "baidu access_token leaked in argv")
		t.ok(#argv2 < 1024, "OCR curl argv must stay tiny (not >128KB), got len=" .. #argv2)
		t.ok(type(reqs[2].stdin_data) == "string" and #reqs[2].stdin_data > 140000)
	end)

	-- BUG-020: float ocr_scale works and synchronous throw in backend does not permanently lock st.busy
	t.test("ocr.recognize_now recovers st.busy when backend throws synchronously", function()
		local env, _, ocr = setup({ ocr_backend = "boom", ocr_scale = 1.5, ocr_ffmpeg_bin = "missing_ffmpeg_xyz" })
		env.props["path"] = "/tmp/video.mkv"
		env.subprocess_handler = function()
			return true, { status = 1, stdout = "" }
		end
		env.commandv_handler = function(args)
			if args[1] == "screenshot-to-file" then
				local f = io.open(args[2], "wb")
				f:write("PNG")
				f:close()
			end
		end
		ocr.register_backend("boom", {
			recognize = function()
				error("synthetic backend crash")
			end,
		})
		local got_err
		ocr.recognize_now(function(_, _, err)
			got_err = err
		end)
		t.ok(got_err ~= nil, "must report backend error")
		t.eq(ocr.is_busy(), false, "st.busy must be cleared after backend throw")
	end)

	-- Helper to build a synthetic bgr0 frame (w x h) with optional white subtitle rectangle
	local function make_raw_frame(w, h, bg_luma, sub_rect)
		local row_bg = string.rep(string.char(bg_luma, bg_luma, bg_luma, 0), w)
		local rows = {}
		for y = 0, h - 1 do
			if sub_rect and y >= sub_rect.y0 and y < sub_rect.y1 then
				local left = string.rep(string.char(bg_luma, bg_luma, bg_luma, 0), sub_rect.x0)
				local mid = string.rep(string.char(245, 245, 245, 0), sub_rect.x1 - sub_rect.x0)
				local right = string.rep(string.char(bg_luma, bg_luma, bg_luma, 0), w - sub_rect.x1)
				rows[y + 1] = left .. mid .. right
			else
				rows[y + 1] = row_bg
			end
		end
		return { w = w, h = h, stride = w * 4, format = "bgr0", data = table.concat(rows) }
	end

	t.test("ocr fingerprinting detects subtitle changes while tolerating moving background", function()
		local _, _, ocr = setup()
		local f_same1 = make_raw_frame(128, 32, 30, { x0 = 20, x1 = 100, y0 = 10, y1 = 22 })
		local f_same2 = make_raw_frame(128, 32, 30, { x0 = 20, x1 = 100, y0 = 10, y1 = 22 })
		local f_bg_shift = make_raw_frame(128, 32, 65, { x0 = 20, x1 = 100, y0 = 10, y1 = 22 })
		local f_new_sub = make_raw_frame(128, 32, 30, { x0 = 5, x1 = 45, y0 = 10, y1 = 22 })
		local f_blank = make_raw_frame(128, 32, 30, nil)

		local fp1 = ocr.compute_frame_fingerprint(f_same1)
		local fp2 = ocr.compute_frame_fingerprint(f_same2)
		local fp_bg = ocr.compute_frame_fingerprint(f_bg_shift)
		local fp_new = ocr.compute_frame_fingerprint(f_new_sub)
		local fp_blank = ocr.compute_frame_fingerprint(f_blank)

		t.ok(ocr.compare_fingerprints(fp1, fp2) > 0.99, "identical frames must score ~1.0")
		t.ok(ocr.compare_fingerprints(fp1, fp_bg) >= 0.85, "background brightness shift with same bright sub must stay high")
		t.ok(ocr.compare_fingerprints(fp1, fp_new) < 0.75, "different subtitle geometry must drop sharply")
		t.ok(ocr.compare_fingerprints(fp1, fp_blank) < 0.40, "disappearing subtitle must drop sharply")
	end)

	t.test("ocr.check_and_recognize enforces 2-stage stability + diff gating on screenshot-raw", function()
		local env, _, ocr = setup({ ocr_backend = "stub", ocr_crop_h = 0.5, ocr_stable_sim = 0.80, ocr_diff_sim = 0.93 })
		env.props["path"] = "/tmp/video.mkv"
		local calls = 0
		local current_frame = make_raw_frame(128, 64, 30, { x0 = 20, x1 = 100, y0 = 40, y1 = 56 })
		local current_text = "First line"

		ocr.register_backend("stub", {
			accepts_raw = true,
			preprocess_mode = "color",
			recognize = function(_path, cb)
				calls = calls + 1
				cb(current_text)
			end,
		})
		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl[1] == "screenshot-raw" then
				return true, current_frame
			end
			if is_async and cb then
				-- ffmpeg preprocess raw -> create output file
				local out = tbl.args[#tbl.args]
				local f = io.open(out, "wb")
				if f then
					f:write("PNG")
					f:close()
				end
				cb(true, { status = 0, stdout = "" })
				return nil
			end
			return true, { status = 0, stdout = "/usr/bin/ffmpeg\n" }
		end

		-- Tick 1: first frame runs OCR
		local r1
		ocr.check_and_recognize({}, function(r) r1 = r end)
		t.eq(r1.status, "ok")
		t.eq(r1.text, "First line")
		t.eq(calls, 1)

		-- Tick 2: identical frame -> unchanged, no OCR call
		local r2
		ocr.check_and_recognize({}, function(r) r2 = r end)
		t.eq(r2.status, "unchanged")
		t.eq(calls, 1)

		-- Tick 3: frame transitions to new subtitle -> unstable on first sighting (waits to settle)
		current_frame = make_raw_frame(128, 64, 30, { x0 = 4, x1 = 44, y0 = 40, y1 = 56 })
		current_text = "Second line"
		local r3
		ocr.check_and_recognize({}, function(r) r3 = r end)
		t.eq(r3.status, "unstable")
		t.eq(calls, 1)

		-- Tick 4: new subtitle stays steady -> stable & different from last OCR -> runs OCR!
		local r4
		ocr.check_and_recognize({}, function(r) r4 = r end)
		t.eq(r4.status, "ok")
		t.eq(r4.text, "Second line")
		t.eq(calls, 2)
	end)

	t.test("ocr detects bitmap subtitle tracks and tesseract uses OMP_THREAD_LIMIT=1", function()
		local env, _, ocr = setup({ ocr_backend = "tesseract" })
		env.props["track-list"] = {
			{ type = "sub", selected = true, codec = "hdmv_pgs_subtitle" },
		}
		t.eq(ocr.is_bitmap_sub_track(), true)
		env.props["track-list"] = {
			{ type = "sub", selected = true, codec = "subrip" },
		}
		t.eq(ocr.is_bitmap_sub_track(), false)

		local tess_args = nil
		env.subprocess_handler = function(tbl, is_async, cb)
			if not is_async then
				return true, { status = 0, stdout = "/usr/bin/ok\n" }
			end
			tess_args = tbl.args
			cb(true, { status = 0, stdout = "Hello World" })
			return nil
		end
		local out
		ocr.get_backend("tesseract").recognize("/tmp/fake.pgm", function(txt) out = txt end)
		t.eq(out, "Hello World")
		t.eq(tess_args[1], "env")
		t.eq(tess_args[2], "OMP_THREAD_LIMIT=1")
	end)

	t.test("ocr persistent daemon sends JSON over Unix socket and shuts down cleanly", function()
		local env, _, ocr = setup({ ocr_backend = "rapidocr", ocr_daemon = true, ocr_daemon_idle_timeout = 3600, ocr_threads = 4 })
		env.props["path"] = "/tmp/video.mkv"
		local frame = make_raw_frame(64, 32, 20, { x0 = 8, x1 = 56, y0 = 18, y1 = 28 })
		local seen_worker = false
		local worker_args = nil
		local seen_ocr_post = nil
		local seen_shutdown = false

		env.subprocess_handler = function(tbl, is_async, cb)
			if tbl[1] == "screenshot-raw" then
				return true, frame
			end
			local a = tbl.args or {}
			if not is_async then
				if a[1] == "curl" and a[#a] == "http://localhost/shutdown" then
					seen_shutdown = true
					return true, { status = 0, stdout = '{"ok":true}' }
				end
				return true, { status = 0, stdout = "/usr/bin/ok\n" }
			end
			if a[1] == "python3" and tostring(a[2]):find("ocr_worker.py", 1, true) then
				seen_worker = true
				worker_args = a
				-- Worker stays running until shutdown (do not invoke cb immediately)
				return nil
			end
			if a[1] == "curl" and a[#a] == "http://localhost/health" then
				cb(true, { status = 0, stdout = '{"ok":true,"pid":9999}' })
				return nil
			end
			if a[1] == "curl" and a[#a] == "http://localhost/ocr" then
				seen_ocr_post = tbl
				cb(true, { status = 0, stdout = '{"ok":true,"text":"Fast RapidOCR","elapsed_ms":35}' })
				return nil
			end
			cb(true, { status = 0, stdout = "" })
			return nil
		end

		local got, gerr
		ocr.recognize_now(function(txt, _info, err)
			got, gerr = txt, err
		end)
		-- Advance timer so health check fires and delivers OCR result
		env.advance(0.1)
		t.ok(seen_worker, "must spawn persistent ocr_worker.py")
		t.eq(table.concat(worker_args, " "):find("--idle-timeout 3600", 1, true) ~= nil, true, "must pass ocr_daemon_idle_timeout")
		t.ok(seen_ocr_post ~= nil, "must POST to /ocr over unix socket")
		t.ok(seen_ocr_post.stdin_data:find('"backend":"rapidocr"', 1, true) ~= nil)
		t.ok(seen_ocr_post.stdin_data:find('"raw":', 1, true) ~= nil, "must pass raw bgr0 metadata directly without ffmpeg")
		t.eq(gerr, nil)
		t.eq(got, "Fast RapidOCR")

		ocr.shutdown()
		t.ok(seen_shutdown, "ocr.shutdown must POST /shutdown to unix socket")
		t.ok(#env.aborted_handles >= 1, "ocr.shutdown must abort worker async handle")
	end)

	t.test("ocr ignores secondary-sid bitmap, guards cancelled preprocess_raw, and aborts old daemon handle on respawn", function()
		-- 1. secondary-sid bitmap track must not trigger bitmap capture mode
		local env, _, ocr = setup({ ocr_backend = "tesseract" })
		env.props["secondary-sid"] = 2
		env.props["track-list"] = {
			{ type = "sub", id = 1, selected = true, codec = "subrip" },
			{ type = "sub", id = 2, selected = true, codec = "hdmv_pgs_subtitle" },
		}
		t.eq(ocr.is_bitmap_sub_track(), false, "secondary-sid bitmap track must be ignored")

		-- 2. cancelled preprocess_raw must not fall back to capture_frame
		local env2, _, ocr2 = setup({ ocr_backend = "tesseract" })
		env2.props["path"] = "/tmp/video.mkv"
		local raw_frame = make_raw_frame(64, 32, 20, { x0 = 8, x1 = 56, y0 = 18, y1 = 28 })
		local preprocess_cb = nil
		local screenshot_file_called = false
		env2.commandv_handler = function(args)
			if args[1] == "screenshot-to-file" then
				screenshot_file_called = true
			end
		end
		env2.subprocess_handler = function(tbl, is_async, cb)
			if tbl[1] == "screenshot-raw" then
				return true, raw_frame
			end
			if not is_async then
				return true, { status = 0, stdout = "/usr/bin/ffmpeg\n" }
			end
			preprocess_cb = cb
			return nil
		end
		ocr2.recognize_now(function() end)
		t.ok(preprocess_cb ~= nil, "preprocess_raw should be pending")
		ocr2.cancel()
		preprocess_cb(false, { status = 1, stderr = "killed" })
		t.eq(screenshot_file_called, false, "cancelled preprocess_raw must not fall back to screenshot-to-file")

		-- 3. daemon_request failure aborts previous daemon handle before respawning
		local env3, _, ocr3 = setup({ ocr_backend = "rapidocr", ocr_daemon = true })
		env3.props["path"] = "/tmp/video.mkv"
		local post_attempts = 0
		env3.subprocess_handler = function(tbl, is_async, cb)
			if tbl[1] == "screenshot-raw" then
				return true, raw_frame
			end
			local a = tbl.args or {}
			if not is_async then
				return true, { status = 0, stdout = "/usr/bin/ok\n" }
			end
			if a[1] == "python3" then
				return nil
			end
			if a[1] == "curl" and a[#a] == "http://localhost/health" then
				cb(true, { status = 0, stdout = '{"ok":true,"pid":9999}' })
				return nil
			end
			if a[1] == "curl" and a[#a] == "http://localhost/ocr" then
				post_attempts = post_attempts + 1
				if post_attempts == 1 then
					cb(false, { status = 7, stderr = "connection refused" })
				else
					cb(true, { status = 0, stdout = '{"ok":true,"text":"Recovered","elapsed_ms":10}' })
				end
				return nil
			end
			cb(true, { status = 0, stdout = "" })
			return nil
		end
		local got_text
		ocr3.recognize_now(function(txt)
			got_text = txt
		end)
		env3.advance(0.1)
		env3.advance(0.1)
		t.eq(got_text, "Recovered")
		t.ok(#env3.aborted_handles >= 1, "daemon respawn must abort old daemon handle")
	end)
end
