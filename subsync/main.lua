-- subsync: multi-backend mpv subtitle synchronizer (suba / alass / ffsubsync + manual 2-point)
local script_dir = debug.getinfo(1, "S").source:match("^@?(.*/)") or "./"

local mp = require("mp")
local options = require("mp.options")
local msg = require("mp.msg")
local utils = require("mp.utils")

local backends = dofile(script_dir .. "backends.lua")
local tracks = dofile(script_dir .. "tracks.lua")
local manual = dofile(script_dir .. "manual.lua")
local menu_mod = dofile(script_dir .. "menu.lua")

local opts = {
	-- keys (empty disables)
	key_menu = "n",
	key_quick_sync = "Alt+n",
	key_cancel = "",

	-- engines: audio = suba / alass / ffsubsync / auto; sub = alass / ffsubsync / auto
	audio_engine = "suba",
	sub_engine = "alass",

	-- binary paths
	ffmpeg_path = "ffmpeg",
	suba_path = "suba",
	alass_path = "",
	ffsubsync_path = "ffsubsync",

	-- suba options
	suba_model = "",
	suba_duration = 0,
	suba_threshold = 0,

	-- alass options
	alass_split_penalty = 0,
	alass_no_splits = false,

	-- ffsubsync options
	ffsubsync_vad = "",
	ffsubsync_max_offset = 0,
	ffsubsync_gss = false,

	-- behavior: save_mode = temp / beside / overwrite
	save_mode = "temp",
	extract_selected_audio = true,
	unload_old_sub = false,
	verbose = false,

	-- OSD menu style (autosubsync-mpv boxed layout)
	pos_x = 50,
	pos_y = 50,
	rect_width = 420,
	rect_height = 40,
	font = "sans-serif",
	font_size = 22,
	accent = "#cba6f7",
	inactive_color = "#313244",
	border_color = "#11111b",
	text_color = "#cdd6f4",
	active_text_color = "#11111b",
}

options.read_options(opts, "subsync")

local state = {
	active_job = nil, -- { handle, engine, mode, started_at, timer }
	status_text = "",
	temp_files = {},
	extract_cache = {}, -- [video_path .. "|" .. kind .. "|" .. ff_index] = extracted_path
	run_counter = 0,
	last_synced = nil, -- { path, ext, is_temp, video_path }
	revert_info = nil, -- { orig_sid, orig_delay, orig_speed }
	manual_p1 = nil,
	manual_p2 = nil,
	pending_ask = nil, -- { mode, ref_sub_track }
}

local menu = nil

do
	local addr = tonumber(tostring({}):match("0x(%x+)"), 16) or 0
	math.randomseed((os.time() + addr) % 2147483647)
	math.random()
end

local function log_info(text)
	if opts.verbose then
		msg.info("[subsync] " .. text)
	end
end

local function notify(text, duration)
	state.status_text = text
	mp.osd_message("[subsync] " .. text, duration or 3)
	if menu then
		menu.refresh()
	end
end

local function get_temp_dir()
	local xdg_rt = os.getenv("XDG_RUNTIME_DIR")
	if type(xdg_rt) == "string" and xdg_rt ~= "" and xdg_rt:sub(1, 1) == "/" then
		return xdg_rt
	end
	local env_tmp = os.getenv("TMPDIR") or os.getenv("TEMP") or os.getenv("TMP")
	if env_tmp and env_tmp ~= "" then
		return env_tmp
	end
	return "/tmp"
end

local function make_temp_path(prefix, ext)
	state.run_counter = state.run_counter + 1
	local pid = (utils and utils.getpid and utils.getpid()) or 0
	local rand = string.format("%06x", math.random(0, 0xFFFFFF))
	local name = string.format("%s_%d_%d_%s.%s", prefix, pid, state.run_counter, rand, ext)
	local full = tracks.join_path(get_temp_dir(), name)
	state.temp_files[#state.temp_files + 1] = full
	return full
end

local function cleanup_temp_files()
	for _, path in ipairs(state.temp_files) do
		os.remove(path)
	end
	state.temp_files = {}
end

local function stop_job_timer()
	if state.active_job and state.active_job.timer then
		state.active_job.timer:kill()
		state.active_job.timer = nil
	end
end

local function finish_job()
	stop_job_timer()
	state.active_job = nil
	if menu then
		menu.refresh()
	end
end

local function cancel_sync(silent)
	if not state.active_job then
		if not silent then
			notify("No sync is currently running.")
		end
		return
	end
	local job = state.active_job
	job.cancelled = true
	if job.handle then
		mp.abort_async_command(job.handle)
	end
	finish_job()
	if not silent then
		notify("Sync cancelled.")
	end
end

local function copy_file(src, dest)
	local src_f, open_err = io.open(src, "rb")
	if not src_f then
		return false, open_err
	end
	local data = src_f:read("*a")
	src_f:close()

	local dst_f, write_err = io.open(dest, "wb")
	if not dst_f then
		return false, write_err
	end
	local ok, werr = dst_f:write(data)
	local ok_c, cerr = dst_f:close()
	if not ok then
		return false, werr or "write failed"
	end
	if not ok_c then
		return false, cerr or "close failed"
	end
	return true, nil
end

local function atomic_copy_file(src, dest)
	local src_f, open_err = io.open(src, "rb")
	if not src_f then
		return false, open_err
	end
	local data = src_f:read("*a")
	src_f:close()

	local rand = string.format("%06x", math.random(0, 0xFFFFFF))
	local tmp_dest = string.format("%s.subsync.tmp.%s", dest, rand)
	local dst_f, write_err = io.open(tmp_dest, "wb")
	if not dst_f then
		return false, write_err
	end
	local ok, werr = dst_f:write(data)
	local ok_c, cerr = dst_f:close()
	if not ok or not ok_c then
		os.remove(tmp_dest)
		return false, werr or cerr or "write failed"
	end
	local ok_ren = os.rename(tmp_dest, dest)
	if ok_ren then
		return true, nil
	end
	os.remove(tmp_dest)
	return copy_file(src, dest)
end

local function run_async(args, job, on_done)
	if job.cancelled then
		return
	end
	log_info("Running: " .. table.concat(args, " "))
	job.handle = mp.command_native_async({
		name = "subprocess",
		args = args,
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
	}, function(success, result, err)
		if job.cancelled then
			return
		end
		on_done(success, result, err)
	end)
end

local function format_error(result, err)
	if err and err ~= "" then
		return tostring(err)
	end
	if type(result) == "table" then
		local stderr = tostring(result.stderr or ""):gsub("^%s+", ""):gsub("%s+$", "")
		if stderr ~= "" then
			local first_line = stderr:match("([^\r\n]+)") or stderr
			return first_line
		end
		return "exit code " .. tostring(result.status)
	end
	return "unknown error"
end

local function start_sync(mode, ref_sub_track, override_engine)
	if state.active_job then
		notify("A sync is already running. Cancel it first.")
		return
	end

	local cwd = mp.get_property("working-directory")
	local video_path = tracks.resolve_abs_path(mp.get_property("path"), cwd)
	if tracks.is_remote_url(video_path) then
		notify("Cannot sync remote/streamed media.")
		return
	end

	local track_list = mp.get_property_native("track-list", {})
	local secondary_sid = mp.get_property_native("secondary-sid")
	local active_sub = tracks.get_active_sub(track_list, secondary_sid)
	if not active_sub then
		notify("No active subtitle track selected.")
		return
	end
	if active_sub.is_bitmap then
		notify("Bitmap subtitles (" .. tostring(active_sub.codec) .. ") are not supported.")
		return
	end
	if active_sub.external and active_sub.external_filename then
		active_sub.external_filename = tracks.resolve_abs_path(active_sub.external_filename, cwd)
	end

	local configured = override_engine or ((mode == "sub") and opts.sub_engine or opts.audio_engine)
	local engine, eng_err = backends.resolve_engine(mode, configured, opts)
	if not engine then
		notify(eng_err)
		return
	end
	if not backends.is_available(engine, opts) then
		notify("Backend '" .. engine .. "' not found in PATH.")
		return
	end

	local out_ext, converted = backends.output_extension(engine, active_sub.ext)
	state.run_counter = state.run_counter + 1
	local run_id = tostring((utils and utils.getpid and utils.getpid()) or 0)
		.. "_"
		.. tostring(state.run_counter)
		.. "_"
		.. string.format("%06x", math.random(0, 0xFFFFFF))
	local final_output_path =
		tracks.resolve_output_path(video_path, active_sub, out_ext, opts.save_mode, get_temp_dir(), run_id)
	local output_is_temp = (opts.save_mode == "temp")
	if output_is_temp then
		state.temp_files[#state.temp_files + 1] = final_output_path
	end
	local is_in_place_overwrite = (
		active_sub.external
		and active_sub.external_filename ~= nil
		and final_output_path == active_sub.external_filename
	)
	local backend_output_path = is_in_place_overwrite and make_temp_path("subsync_out", out_ext) or final_output_path

	local job = {
		engine = engine,
		mode = mode,
		started_at = mp.get_time(),
		cancelled = false,
		handle = nil,
		timer = nil,
	}
	state.active_job = job
	state.status_text = string.format("Syncing with %s... 0s", engine)
	job.timer = mp.add_periodic_timer(1, function()
		if state.active_job ~= job then
			return
		end
		local elapsed = math.floor(mp.get_time() - job.started_at)
		state.status_text = string.format("Syncing with %s... %ds", engine, elapsed)
		if menu then
			menu.refresh()
		end
	end)
	if menu then
		menu.refresh()
	end

	local function run_backend(input_sub_path, ref_path)
		local args, build_err = backends.build_args(engine, {
			mode = mode,
			ref_path = ref_path,
			input_sub = input_sub_path,
			output_sub = backend_output_path,
		}, opts)
		if not args then
			finish_job()
			notify("Sync failed: " .. tostring(build_err))
			return
		end

		run_async(args, job, function(success, result, err)
			local elapsed = mp.get_time() - job.started_at
			finish_job()
			if not success or type(result) ~= "table" or result.status ~= 0 then
				notify(string.format("%s failed: %s", engine, format_error(result, err)), 4)
				return
			end

			if is_in_place_overwrite then
				local ok, copy_err = atomic_copy_file(backend_output_path, final_output_path)
				if not ok then
					notify("Overwrite failed: " .. tostring(copy_err), 4)
					return
				end
			end

			local orig_sid = mp.get_property("sid")
			if not state.revert_info and not opts.unload_old_sub then
				state.revert_info = {
					orig_sid = orig_sid,
					orig_delay = mp.get_property_number("sub-delay", 0),
					orig_speed = mp.get_property_number("sub-speed", 1),
				}
			end

			if is_in_place_overwrite then
				mp.commandv("sub-reload")
			else
				mp.commandv("sub-add", final_output_path, "select")
			end
			mp.set_property("sub-delay", 0)
			mp.set_property("sub-speed", 1)

			if not is_in_place_overwrite and opts.unload_old_sub and orig_sid and orig_sid ~= "no" then
				mp.commandv("sub-remove", orig_sid)
			end

			state.last_synced = {
				path = final_output_path,
				ext = out_ext,
				is_temp = output_is_temp,
				video_path = video_path,
			}

			local note = converted and " (.ass -> .srt)" or ""
			notify(string.format("Synced with %s in %.1fs%s", engine, elapsed, note), 3)
		end)
	end

	-- Prepare input subtitle and reference track in a single ffmpeg pass (with per-file caching)
	local extract_jobs = {}
	local input_sub_path = nil
	local ref_path = nil

	local function cache_key(kind, ff_index)
		return video_path .. "|" .. kind .. "|" .. tostring(ff_index)
	end

	if active_sub.external and active_sub.external_filename then
		input_sub_path = active_sub.external_filename
	else
		if active_sub.ff_index == nil then
			finish_job()
			notify("Cannot extract embedded subtitle (missing ff-index).")
			return
		end
		local key = cache_key("sub", active_sub.ff_index)
		if state.extract_cache[key] then
			input_sub_path = state.extract_cache[key]
		else
			input_sub_path = make_temp_path("subsync_in", active_sub.ext)
			extract_jobs[#extract_jobs + 1] = {
				kind = "sub",
				ff_index = active_sub.ff_index,
				out_path = input_sub_path,
				cache_key = key,
			}
		end
	end

	if mode == "sub" then
		if not ref_sub_track then
			finish_job()
			notify("No reference subtitle selected.")
			return
		end
		if ref_sub_track.external and ref_sub_track.external_filename then
			ref_path = tracks.resolve_abs_path(ref_sub_track.external_filename, cwd)
		else
			if ref_sub_track.ff_index == nil then
				finish_job()
				notify("Cannot extract reference subtitle (missing ff-index).")
				return
			end
			local key = cache_key("sub", ref_sub_track.ff_index)
			if state.extract_cache[key] then
				ref_path = state.extract_cache[key]
			else
				ref_path = make_temp_path("subsync_ref", ref_sub_track.ext)
				extract_jobs[#extract_jobs + 1] = {
					kind = "sub",
					ff_index = ref_sub_track.ff_index,
					out_path = ref_path,
					cache_key = key,
				}
			end
		end
	else
		local active_audio = tracks.get_active_audio(track_list)
		if
			active_audio
			and active_audio.external
			and active_audio.external_filename
			and not tracks.is_remote_url(active_audio.external_filename)
		then
			ref_path = tracks.resolve_abs_path(active_audio.external_filename, cwd)
		elseif opts.extract_selected_audio and active_audio and active_audio.needs_extract then
			local key = cache_key("audio", active_audio.ff_index)
			if state.extract_cache[key] then
				ref_path = state.extract_cache[key]
			else
				ref_path = make_temp_path("subsync_audio", "mka")
				extract_jobs[#extract_jobs + 1] = {
					kind = "audio",
					ff_index = active_audio.ff_index,
					out_path = ref_path,
					cache_key = key,
				}
			end
		else
			ref_path = video_path
		end
	end

	if #extract_jobs == 0 then
		run_backend(input_sub_path, ref_path)
	else
		local ffmpeg_bin = backends.expand_home(opts.ffmpeg_path)
		local args = tracks.build_multi_extract_args(ffmpeg_bin, video_path, extract_jobs)
		run_async(args, job, function(success, result, err)
			if not success or type(result) ~= "table" or result.status ~= 0 then
				finish_job()
				notify("ffmpeg extract failed: " .. format_error(result, err), 4)
				return
			end
			for _, ej in ipairs(extract_jobs) do
				state.extract_cache[ej.cache_key] = ej.out_path
			end
			run_backend(input_sub_path, ref_path)
		end)
	end
end

local function save_synced_sub()
	if not state.last_synced or not state.last_synced.path then
		notify("No synced subtitle to save.")
		return
	end
	local dest = tracks.beside_save_path(state.last_synced.video_path, state.last_synced.ext)
	local ok, err = atomic_copy_file(state.last_synced.path, dest)
	if not ok then
		notify("Save failed: " .. tostring(err))
		return
	end
	state.last_synced.is_temp = false
	notify("Saved: " .. dest, 3)
end

local function revert_sync()
	if not state.revert_info then
		notify("Nothing to revert.")
		return
	end
	local info = state.revert_info
	if info.orig_sid ~= nil then
		mp.set_property("sid", info.orig_sid)
	end
	mp.set_property("sub-delay", info.orig_delay or 0)
	mp.set_property("sub-speed", info.orig_speed or 1)
	state.revert_info = nil
	notify("Reverted to original subtitle & timing.")
end

local function mark_manual_point(which)
	local sub_t = mp.get_property_number("sub-start")
	local audio_t = mp.get_property_number("time-pos")
	if sub_t == nil then
		notify("No subtitle currently displayed to mark.")
		return
	end
	if audio_t == nil then
		notify("No playback position available.")
		return
	end
	local pt = { sub_time = sub_t, audio_time = audio_t }
	if which == 1 then
		state.manual_p1 = pt
		notify(string.format("Point 1 marked (sub=%.3fs, audio=%.3fs)", sub_t, audio_t))
	else
		state.manual_p2 = pt
		notify(string.format("Point 2 marked (sub=%.3fs, audio=%.3fs)", sub_t, audio_t))
	end
end

local function apply_manual_sync()
	local res, err = manual.compute_linear_sync(state.manual_p1, state.manual_p2)
	if not res then
		notify(err)
		return
	end
	if not state.revert_info then
		state.revert_info = {
			orig_sid = mp.get_property("sid"),
			orig_delay = mp.get_property_number("sub-delay", 0),
			orig_speed = mp.get_property_number("sub-speed", 1),
		}
	end
	mp.set_property("sub-speed", res.sub_speed)
	mp.set_property("sub-delay", res.sub_delay)
	notify(string.format("Applied manual sync: speed=%.5f, delay=%+.3fs", res.sub_speed, res.sub_delay), 3)
end

local function trigger_sync_from_menu(mode, ref_sub_track)
	local configured = (mode == "sub") and opts.sub_engine or opts.audio_engine
	if configured == "ask" then
		state.pending_ask = { mode = mode, ref_sub_track = ref_sub_track }
		menu.set_view("pick_engine")
		return
	end
	menu.close()
	start_sync(mode, ref_sub_track, nil)
end

menu = menu_mod.new(opts, {
	get_status = function()
		return state.status_text
	end,
	get_main_items = function()
		local busy = state.active_job ~= nil
		local items = {
			{
				label = "Sync to audio",
				disabled = busy,
				on_select = function()
					trigger_sync_from_menu("audio", nil)
				end,
			},
			{
				label = "Sync to another subtitle",
				disabled = busy,
				on_select = function()
					menu.set_view("pick_ref_sub")
				end,
			},
			{
				label = "Manual 2-point sync",
				on_select = function()
					menu.set_view("manual")
				end,
			},
			{
				label = "Save synced subtitle",
				disabled = not (state.last_synced and state.last_synced.is_temp),
				on_select = save_synced_sub,
			},
			{
				label = "Revert to original",
				disabled = state.revert_info == nil,
				on_select = revert_sync,
			},
		}
		if busy then
			items[#items + 1] = {
				label = "Cancel running sync",
				on_select = function()
					cancel_sync(false)
				end,
			}
		else
			items[#items + 1] = {
				label = "Cancel",
				on_select = function()
					menu.close()
				end,
			}
		end
		return items
	end,
	get_engine_items = function()
		local ask = state.pending_ask or { mode = "audio", ref_sub_track = nil }
		local list = (ask.mode == "sub") and { "alass", "ffsubsync", "auto" }
			or { "suba", "alass", "ffsubsync", "auto" }
		local items = {}
		for _, eng in ipairs(list) do
			items[#items + 1] = {
				label = eng,
				on_select = function()
					state.pending_ask = nil
					menu.close()
					start_sync(ask.mode, ask.ref_sub_track, eng)
				end,
			}
		end
		items[#items + 1] = {
			label = "Cancel",
			on_select = function()
				state.pending_ask = nil
				menu.set_view("main")
			end,
		}
		return items
	end,
	get_ref_sub_items = function()
		local track_list = mp.get_property_native("track-list", {})
		local secondary_sid = mp.get_property_native("secondary-sid")
		local active_sub = tracks.get_active_sub(track_list, secondary_sid)
		local refs = tracks.get_reference_subs(track_list, active_sub and active_sub.id or nil)
		local items = {}
		for _, ref in ipairs(refs) do
			items[#items + 1] = {
				label = ref.label,
				on_select = function()
					trigger_sync_from_menu("sub", ref)
				end,
			}
		end
		items[#items + 1] = {
			label = "Cancel",
			on_select = function()
				menu.set_view("main")
			end,
		}
		return items
	end,
	get_manual_items = function()
		local p1_txt = state.manual_p1
				and string.format(" (sub=%.2fs, audio=%.2fs)", state.manual_p1.sub_time, state.manual_p1.audio_time)
			or " (unset)"
		local p2_txt = state.manual_p2
				and string.format(" (sub=%.2fs, audio=%.2fs)", state.manual_p2.sub_time, state.manual_p2.audio_time)
			or " (unset)"
		return {
			{
				label = "Mark Point 1" .. p1_txt,
				on_select = function()
					mark_manual_point(1)
				end,
			},
			{
				label = "Mark Point 2" .. p2_txt,
				on_select = function()
					mark_manual_point(2)
				end,
			},
			{
				label = "Apply delay + speed",
				disabled = not (state.manual_p1 and state.manual_p2),
				on_select = apply_manual_sync,
			},
			{
				label = "Reset points",
				disabled = not (state.manual_p1 or state.manual_p2),
				on_select = function()
					state.manual_p1 = nil
					state.manual_p2 = nil
					notify("Manual sync points cleared.")
				end,
			},
		}
	end,
})

local function bind_key(key, name, fn)
	if type(key) ~= "string" or key == "" then
		return
	end
	mp.add_key_binding(key, name, fn)
end

bind_key(opts.key_menu, "subsync-menu", function()
	menu.open("main")
end)
bind_key(opts.key_quick_sync, "subsync-quick", function()
	if opts.audio_engine == "ask" then
		state.pending_ask = { mode = "audio", ref_sub_track = nil }
		menu.open("pick_engine")
		return
	end
	start_sync("audio", nil)
end)
bind_key(opts.key_cancel, "subsync-cancel", cancel_sync)

mp.register_event("end-file", function()
	if state.active_job then
		cancel_sync(true)
	end
	state.pending_ask = nil
	if menu then
		menu.close()
	end
	state.last_synced = nil
	state.revert_info = nil
	state.manual_p1 = nil
	state.manual_p2 = nil
	state.status_text = ""
	state.extract_cache = {}
	cleanup_temp_files()
end)

mp.register_event("shutdown", function()
	cleanup_temp_files()
end)
