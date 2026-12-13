-- Pure Lua 2-point linear subtitle sync (computes sub-speed + sub-delay).
local M = {}

function M.compute_linear_sync(p1, p2)
	if type(p1) ~= "table" or type(p2) ~= "table" then
		return nil, "Mark both reference points first"
	end
	if type(p1.sub_time) ~= "number" or type(p1.audio_time) ~= "number" then
		return nil, "Invalid first point"
	end
	if type(p2.sub_time) ~= "number" or type(p2.audio_time) ~= "number" then
		return nil, "Invalid second point"
	end

	local d_sub = p2.sub_time - p1.sub_time
	local d_audio = p2.audio_time - p1.audio_time

	if math.abs(d_sub) < 1.0 or math.abs(d_audio) < 1.0 then
		return nil, "Points must be at least 1 second apart"
	end

	local sub_speed = d_audio / d_sub
	if sub_speed < 0.5 or sub_speed > 2.0 then
		return nil, string.format("Implausible sub-speed (%.4f); re-mark points", sub_speed)
	end

	local sub_delay = p1.audio_time - (p1.sub_time * sub_speed)
	return {
		sub_speed = sub_speed,
		sub_delay = sub_delay,
	}, nil
end

return M
