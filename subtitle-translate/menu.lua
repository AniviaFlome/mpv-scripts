-- session-only settings menu
local mp = require("mp")
local util = require("util")

local M = {}

local opts = nil
local actions = {}
local input = nil

local PROVIDERS = { "mymemory", "google", "duckduckgo", "lingva", "libretranslate", "deepl", "yandex", "ollama", "llamacpp" }
local WORD_PROVIDERS = { "tureng", "cambridge", "wiktionary", "reverso", "ollama", "llamacpp" }
local LANGS_FROM = { "en", "tr", "de", "fr", "es", "it", "ru", "ja", "zh", "ar", "auto" }
local LANGS_TO = { "en", "tr", "de", "fr", "es", "it", "ru", "ja", "zh", "ar" }
local POSITIONS = { "top-left", "top-center", "top-right", "bottom-left", "bottom-center", "bottom-right" }
local HOVER_BACKENDS = { "replica", "native", "mirror" }
local OCR_BACKENDS = { "tesseract", "custom", "rapidocr", "easyocr", "paddleocr", "baiduocr" }
local CUSTOM_ITEM = "custom… (type it)"
local DEFAULT_MODEL_ITEM = "(server default)"

local function notify(text, duration)
	if actions.notify then
		actions.notify(text, duration)
	else
		mp.osd_message("[subtitle-translate] " .. text, duration or 2)
	end
end

local function bool_label(v)
	return v and "yes" or "no"
end

local function index_of(list, value)
	for i, v in ipairs(list) do
		if v == value then
			return i
		end
	end
	return nil
end

local function apply(key, value, effect)
	opts[key] = value
	if effect and actions[effect] then
		actions[effect]()
	end
	notify(key .. " → " .. tostring(value))
	if opts.verbose then
		util.log("settings: " .. key .. " = " .. tostring(value) .. " (session-only)")
	end
end

local function open_choice(prompt, choices, current, on_pick)
	input.select({
		prompt = prompt,
		items = choices,
		default_item = index_of(choices, current) or 1,
		keep_open = true,
		submit = function(id)
			if choices[id] then
				on_pick(choices[id])
			else
				M.open()
			end
		end,
	})
end

local function toggle_bool(key, effect)
	apply(key, not opts[key], effect)
	M.open()
end

local function open_lang(prompt, key, presets)
	local choices = {}
	for _, lang in ipairs(presets) do
		choices[#choices + 1] = lang
	end
	choices[#choices + 1] = CUSTOM_ITEM
	open_choice(prompt, choices, tostring(opts[key]), function(pick)
		if pick == CUSTOM_ITEM then
			input.get({
				prompt = prompt,
				default_text = tostring(opts[key]),
				keep_open = true,
				submit = function(text)
					text = util.trim(text or "")
					if text ~= "" then
						if text:match("^[A-Za-z][A-Za-z0-9_%-]*$") and #text <= 16 then
							apply(key, text, "retranslate")
						else
							notify("invalid language code: " .. text)
						end
					end
					M.open()
				end,
			})
		else
			apply(key, pick, "retranslate")
			M.open()
		end
	end)
end

local function open_ollama_model_input()
	input.get({
		prompt = "Ollama model:",
		default_text = tostring(opts.ollama_model or ""),
		keep_open = true,
		submit = function(text)
			text = util.trim(text or "")
			if text ~= "" then
				if not util.has_control_chars(text) and #text <= 128 then
					apply("ollama_model", text, "retranslate")
				else
					notify("invalid ollama model name")
				end
			end
			M.open()
		end,
	})
end

local function open_ollama_model()
	if type(actions.list_ollama_models) ~= "function" then
		open_ollama_model_input()
		return
	end
	actions.list_ollama_models(function(models)
		if type(models) ~= "table" or #models == 0 then
			open_ollama_model_input()
			return
		end
		local choices = {}
		for _, name in ipairs(models) do
			choices[#choices + 1] = name
		end
		choices[#choices + 1] = CUSTOM_ITEM
		open_choice("Ollama model:", choices, tostring(opts.ollama_model or ""), function(pick)
			if pick == CUSTOM_ITEM then
				open_ollama_model_input()
			else
				apply("ollama_model", pick, "retranslate")
				M.open()
			end
		end)
	end)
end

local function open_llamacpp_model_input()
	input.get({
		prompt = "llama.cpp model (empty = server default):",
		default_text = tostring(opts.llamacpp_model or ""),
		keep_open = true,
		submit = function(text)
			text = util.trim(text or "")
			if text == "" then
				apply("llamacpp_model", "", "retranslate")
			elseif not util.has_control_chars(text) and #text <= 128 then
				apply("llamacpp_model", text, "retranslate")
			else
				notify("invalid llamacpp model name")
			end
			M.open()
		end,
	})
end

local function open_llamacpp_model()
	if type(actions.list_llamacpp_models) ~= "function" then
		open_llamacpp_model_input()
		return
	end
	actions.list_llamacpp_models(function(models)
		if type(models) ~= "table" or #models == 0 then
			open_llamacpp_model_input()
			return
		end
		local choices = {}
		for _, name in ipairs(models) do
			choices[#choices + 1] = name
		end
		choices[#choices + 1] = DEFAULT_MODEL_ITEM
		choices[#choices + 1] = CUSTOM_ITEM
		local current = util.trim(tostring(opts.llamacpp_model or ""))
		open_choice("llama.cpp model:", choices, current ~= "" and current or DEFAULT_MODEL_ITEM, function(pick)
			if pick == CUSTOM_ITEM then
				open_llamacpp_model_input()
			elseif pick == DEFAULT_MODEL_ITEM then
				apply("llamacpp_model", "", "retranslate")
				M.open()
			else
				apply("llamacpp_model", pick, "retranslate")
				M.open()
			end
		end)
	end)
end

local function open_section(id)
	if id == 1 then
		open_choice("Sentence provider:", PROVIDERS, opts.provider, function(pick)
			apply("provider", pick, "retranslate")
			if pick == "ollama" and util.trim(opts.ollama_model or "") == "" then
				open_ollama_model()
			else
				M.open()
			end
		end)
	elseif id == 2 then
		open_choice("Dictionary provider:", WORD_PROVIDERS, opts.word_provider, function(pick)
			apply("word_provider", pick, "rebuild_hover")
			if pick == "ollama" and util.trim(opts.ollama_model or "") == "" then
				open_ollama_model()
			else
				M.open()
			end
		end)
	elseif id == 3 then
		open_lang("Source language:", "lang_from", LANGS_FROM)
	elseif id == 4 then
		open_lang("Target language:", "lang_to", LANGS_TO)
	elseif id == 5 then
		open_choice("Panel position:", POSITIONS, opts.position, function(pick)
			apply("position", pick, "refresh_panel")
			M.open()
		end)
	elseif id == 6 then
		open_choice("Hover backend:", HOVER_BACKENDS, opts.hover_backend, function(pick)
			apply("hover_backend", pick, "rebuild_hover")
			M.open()
		end)
	elseif id == 7 then
		toggle_bool("prefetch", "kick_prefetch")
	elseif id == 8 then
		toggle_bool("prefetch_all", "kick_prefetch")
	elseif id == 9 then
		open_choice("OCR backend:", OCR_BACKENDS, tostring(opts.ocr_backend), function(pick)
			apply("ocr_backend", pick, nil)
			M.open()
		end)
	elseif id == 10 then
		toggle_bool("ocr_enabled", nil)
	elseif id == 11 then
		if actions.toggle_ocr_mode then
			actions.toggle_ocr_mode()
		end
		M.open()
	elseif id == 12 then
		open_ollama_model()
	elseif id == 13 then
		if actions.swap_languages then
			actions.swap_languages()
		end
		M.open()
	elseif id == 14 then
		toggle_bool("ollama_think", nil)
	elseif id == 15 then
		open_llamacpp_model()
	elseif id == 16 then
		toggle_bool("llamacpp_think", nil)
	elseif id == 17 then
		if actions.clear_cache then
			actions.clear_cache()
		end
		M.open()
	else
		M.open()
	end
end

local function ocr_status()
	if not opts.ocr_enabled then
		return "off"
	end
	return tostring(opts.ocr_backend)
end

local function ollama_model_status()
	local m = type(opts.ollama_model) == "string" and util.trim(opts.ollama_model) or ""
	return m ~= "" and m or "(not set)"
end

local function llamacpp_model_status()
	local m = type(opts.llamacpp_model) == "string" and util.trim(opts.llamacpp_model) or ""
	return m ~= "" and m or "(server default)"
end

local function root_items()
	return {
		"Sentence provider: " .. tostring(opts.provider),
		"Dictionary provider: " .. tostring(opts.word_provider),
		"Source language: " .. tostring(opts.lang_from),
		"Target language: " .. tostring(opts.lang_to),
		"Panel position: " .. tostring(opts.position),
		"Hover backend: " .. tostring(opts.hover_backend),
		"Prefetch subtitles: " .. bool_label(opts.prefetch),
		"Prefetch whole file: " .. bool_label(opts.prefetch_all),
		"OCR backend: " .. ocr_status(),
		"OCR enabled: " .. bool_label(opts.ocr_enabled),
		"Auto-OCR mode: " .. bool_label(actions.is_ocr_mode and actions.is_ocr_mode() or false),
		"Ollama model: " .. ollama_model_status(),
		"Swap languages: " .. tostring(opts.lang_from) .. " ↔ " .. tostring(opts.lang_to),
		"Ollama thinking: " .. bool_label(opts.ollama_think == true),
		"llama.cpp model: " .. llamacpp_model_status(),
		"llama.cpp thinking: " .. bool_label(opts.llamacpp_think == true),
		"Clear translation cache",
	}
end

function M.open()
	if not input then
		notify("settings menu needs mpv with mp.input support (0.37+)")
		return
	end
	input.select({
		prompt = "subtitle-translate settings:",
		items = root_items(),
		keep_open = true,
		submit = function(id)
			open_section(id)
		end,
	})
end

function M.close()
	if input and input.terminate then
		input.terminate()
	end
end

function M.init(o, a)
	opts = o
	actions = a or {}
	local ok, mod = pcall(require, "mp.input")
	if ok and type(mod) == "table" and type(mod.select) == "function" then
		input = mod
	else
		input = nil
	end
end

return M
