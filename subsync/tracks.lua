-- Track inspection, codec mapping, ffmpeg extraction args, and output path helpers.
local M = {}

local BITMAP_CODECS = {
	hdmv_pgs_subtitle = true,
	dvd_subtitle = true,
	dvb_subtitle = true,
	xsub = true,
	pgssub = true,
	vobsub = true,
}

local CODEC_TO_EXT = {
	ass = "ass",
	ssa = "ssa",
	webvtt = "vtt",
	subrip = "srt",
	srt = "srt",
	mov_text = "srt",
	text = "srt",
}

function M.is_bitmap_codec(codec)
	if type(codec) ~= "string" then
		return false
	end
	return BITMAP_CODECS[codec:lower()] == true
end

function M.ext_from_path(path)
	if type(path) ~= "string" then
		return nil
	end
	local ext = path:match("%.([%w]+)$")
	if ext then
		return ext:lower()
	end
	return nil
end

function M.infer_sub_ext(track)
	if type(track) ~= "table" then
		return "srt"
	end
	if track.external and type(track["external-filename"]) == "string" then
		local ext = M.ext_from_path(track["external-filename"])
		if ext then
			return ext
		end
	end
	if type(track.codec) == "string" then
		local mapped = CODEC_TO_EXT[track.codec:lower()]
		if mapped then
			return mapped
		end
	end
	return "srt"
end

function M.split_path(path)
	if type(path) ~= "string" then
		return "", ""
	end
	local dir, file = path:match("^(.*[/\\])([^/\\]*)$")
	if not dir then
		return "", path
	end
	return dir, file
end

function M.strip_ext(filename)
	if type(filename) ~= "string" then
		return ""
	end
	return (filename:gsub("%.[^%.]+$", ""))
end

function M.join_path(dir, file)
	if not dir or dir == "" then
		return file
	end
	if dir:sub(-1) == "/" or dir:sub(-1) == "\\" then
		return dir .. file
	end
	return dir .. "/" .. file
end

function M.is_remote_url(path)
	if type(path) ~= "string" or path == "" then
		return true
	end
	return path:match("^[%a][%w%+%-%.]*://") ~= nil
end

function M.resolve_abs_path(path, cwd)
	if type(path) ~= "string" or path == "" then
		return path
	end
	if M.is_remote_url(path) then
		return path
	end
	if path:sub(1, 1) == "/" or path:match("^%a:[/\\]") then
		return path
	end
	if type(cwd) == "string" and cwd ~= "" then
		return M.join_path(cwd, path)
	end
	return path
end

function M.format_sub_label(track)
	local parts = { "#" .. tostring(track.id or "?") }
	if type(track.lang) == "string" and track.lang ~= "" then
		parts[#parts + 1] = "[" .. track.lang .. "]"
	end
	if type(track.title) == "string" and track.title ~= "" then
		parts[#parts + 1] = track.title
	elseif track.external and type(track["external-filename"]) == "string" then
		local _, base = M.split_path(track["external-filename"])
		parts[#parts + 1] = base
	elseif type(track.codec) == "string" and track.codec ~= "" then
		parts[#parts + 1] = track.codec
	end
	parts[#parts + 1] = track.external and "(ext)" or "(emb)"
	return table.concat(parts, " ")
end

function M.get_active_sub(track_list, secondary_sid)
	for _, tr in ipairs(track_list or {}) do
		if tr.type == "sub" and tr.selected and (secondary_sid == nil or tr.id ~= secondary_sid) then
			return {
				id = tr.id,
				ff_index = tr["ff-index"],
				codec = tr.codec,
				external = tr.external == true,
				external_filename = tr["external-filename"],
				lang = tr.lang,
				title = tr.title,
				is_bitmap = M.is_bitmap_codec(tr.codec),
				ext = M.infer_sub_ext(tr),
				label = M.format_sub_label(tr),
			}
		end
	end
	return nil
end

function M.get_reference_subs(track_list, active_id)
	local refs = {}
	for _, tr in ipairs(track_list or {}) do
		if tr.type == "sub" and tr.id ~= active_id and not M.is_bitmap_codec(tr.codec) then
			local label = M.format_sub_label(tr)
			if tr.selected then
				label = label .. " [secondary]"
			end
			refs[#refs + 1] = {
				id = tr.id,
				ff_index = tr["ff-index"],
				codec = tr.codec,
				external = tr.external == true,
				external_filename = tr["external-filename"],
				lang = tr.lang,
				title = tr.title,
				ext = M.infer_sub_ext(tr),
				label = label,
			}
		end
	end
	return refs
end

function M.get_active_audio(track_list)
	local embedded_count = 0
	local selected = nil
	local selected_embedded_pos = 0
	for _, tr in ipairs(track_list or {}) do
		if tr.type == "audio" then
			if not tr.external then
				embedded_count = embedded_count + 1
			end
			if tr.selected then
				selected = tr
				if not tr.external then
					selected_embedded_pos = embedded_count
				end
			end
		end
	end
	if not selected then
		return nil
	end
	local is_ext = selected.external == true
	return {
		id = selected.id,
		ff_index = selected["ff-index"],
		lang = selected.lang,
		title = selected.title,
		external = is_ext,
		external_filename = selected["external-filename"],
		audio_count = embedded_count,
		audio_pos = selected_embedded_pos,
		needs_extract = (
			not is_ext
			and embedded_count > 1
			and selected_embedded_pos > 1
			and selected["ff-index"] ~= nil
		),
	}
end

function M.build_sub_extract_args(ffmpeg_bin, video_path, ff_index, out_path)
	return {
		ffmpeg_bin or "ffmpeg",
		"-y",
		"-nostdin",
		"-loglevel",
		"error",
		"-i",
		video_path,
		"-map",
		"0:" .. tostring(ff_index),
		out_path,
	}
end

function M.build_audio_extract_args(ffmpeg_bin, video_path, ff_index, out_path)
	return {
		ffmpeg_bin or "ffmpeg",
		"-y",
		"-nostdin",
		"-loglevel",
		"error",
		"-i",
		video_path,
		"-map",
		"0:" .. tostring(ff_index),
		"-vn",
		"-c:a",
		"copy",
		out_path,
	}
end

function M.build_multi_extract_args(ffmpeg_bin, video_path, jobs)
	local args = {
		ffmpeg_bin or "ffmpeg",
		"-y",
		"-nostdin",
		"-loglevel",
		"error",
		"-i",
		video_path,
	}
	for _, job in ipairs(jobs or {}) do
		args[#args + 1] = "-map"
		args[#args + 1] = "0:" .. tostring(job.ff_index)
		if job.kind == "audio" then
			args[#args + 1] = "-vn"
			args[#args + 1] = "-c:a"
			args[#args + 1] = "copy"
		end
		args[#args + 1] = job.out_path
	end
	return args
end

function M.beside_save_path(video_path, out_ext)
	local dir, file = M.split_path(video_path)
	local stem = M.strip_ext(file)
	local ext = tostring(out_ext or "srt"):lower():gsub("^%.", "")
	return M.join_path(dir, stem .. ".synced." .. ext)
end

function M.resolve_output_path(video_path, sub_track, out_ext, save_mode, temp_dir, run_id)
	local ext = tostring(out_ext or "srt"):lower():gsub("^%.", "")
	local mode = save_mode or "temp"

	if mode == "overwrite" then
		if sub_track and sub_track.external and type(sub_track.external_filename) == "string" then
			local orig_ext = M.ext_from_path(sub_track.external_filename)
			if orig_ext == ext then
				return sub_track.external_filename
			end
		end
		return M.beside_save_path(video_path, ext)
	elseif mode == "beside" then
		return M.beside_save_path(video_path, ext)
	end

	local dir = (temp_dir and temp_dir ~= "") and temp_dir or "/tmp"
	return M.join_path(dir, "subsync_" .. tostring(run_id or "0") .. "." .. ext)
end

return M
