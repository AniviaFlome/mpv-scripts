local mp = require("mp")
local utils = require("mp.utils")
local util = require("util")
local cache = require("cache")

local M = {}

local opts = nil
local req_seq = 0
local req_gen = 0
local live_inflight = 0
local NEUTRAL_UA = "mpv-subtitle-translate/1.0"
local BROWSER_UA = "Mozilla/5.0 (X11; Linux x86_64; rv:127.0) Gecko/20100101 Firefox/127.0"

function M.init(o)
	opts = o
end

function M.cancel_requests()
	req_gen = req_gen + 1
	live_inflight = 0
end

function M.has_live_request()
	return live_inflight > 0
end

local function http_request(def, cb, retried)
	req_seq = req_seq + 1
	local seq = req_seq
	local gen = req_gen
	local tm = tonumber(def.timeout) or 10
	local url = def.url
	-- reject option-injection / non-http URLs / control chars
	if type(url) ~= "string" or not url:match("^https?://") or util.has_control_chars(url) then
		cb(nil, "refusing unsafe URL")
		return
	end
	-- Pass URL, headers, and body via curl -K - over stdin_data so secrets
	-- never appear in /proc/<pid>/cmdline and large bodies never hit ARG_MAX.
	local cfg = {
		"url = " .. util.curl_config_quote(url),
		"user-agent = " .. util.curl_config_quote(def.ua or NEUTRAL_UA),
	}
	if def.headers then
		for _, header in ipairs(def.headers) do
			if type(header) ~= "string" or util.has_control_chars(header) then
				cb(nil, "refusing unsafe HTTP header")
				return
			end
			cfg[#cfg + 1] = "header = " .. util.curl_config_quote(header)
		end
	end
	if def.body then
		cfg[#cfg + 1] = "data-raw = " .. util.curl_config_quote(def.body)
	end
	local args = {
		"curl",
		"-sS",
		"-L",
		"--compressed",
		"--proto",
		"=http,https",
		"--proto-redir",
		"=http,https",
		"--max-time",
		tostring(tm),
		"-K",
		"-",
	}
	if opts.verbose then
		util.log("request [" .. seq .. "] " .. (def.method_label or def.url))
	end
	mp.command_native_async({
		name = "subprocess",
		args = args,
		stdin_data = table.concat(cfg, "\n") .. "\n",
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	}, function(success, result, err)
		if gen ~= req_gen then
			cb(nil, "cancelled")
			return
		end
		if not success or not result or result.status ~= 0 then
			local killed = type(result) == "table" and type(result.status) == "number" and result.status < 0
			if killed and not retried then
				-- killed by signal: retry once
				if opts.verbose then
					util.log("request [" .. seq .. "] killed, retrying")
				end
				mp.add_timeout(1.5, function()
					if gen ~= req_gen then
						cb(nil, "cancelled")
						return
					end
					http_request(def, cb, true)
				end)
				return
			end
			local detail = killed and "curl process killed (possible system memory pressure)"
				or err
				or (result and result.stderr and util.trim(result.stderr))
				or (result and result.status and ("curl exited with status " .. tostring(result.status)))
				or "request failed"
			cb(nil, detail)
			return
		end
		cb(result.stdout)
	end)
end

local providers = {}

local function parse_google(body)
	if type(body) == "string" and body:match("^%s*<") then
		return nil, "google blocked this request (bot check) — set provider=mymemory"
	end
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from google"
	end
	local parts = {}
	if type(data.sentences) == "table" then
		for _, s in ipairs(data.sentences) do
			if type(s) == "table" and type(s.trans) == "string" then
				parts[#parts + 1] = s.trans
			end
		end
	end
	local sentence = table.concat(parts)
	local groups
	if type(data.dict) == "table" then
		groups = {}
		for _, g in ipairs(data.dict) do
			if type(g) == "table" and type(g.pos) == "string" and type(g.terms) == "table" then
				local terms = {}
				for _, t in ipairs(g.terms) do
					if type(t) == "string" and t ~= "" then
						terms[#terms + 1] = t
					end
				end
				groups[#groups + 1] = { pos = g.pos, terms = terms }
			end
		end
		if #groups == 0 then
			groups = nil
		end
	end
	if sentence == "" and not groups then
		return nil, "google returned no translation"
	end
	return { main = sentence ~= "" and sentence or nil, groups = groups }
end

local function google_url(text, dict)
	return "https://translate.googleapis.com/translate_a/single?client=gtx&sl="
		.. util.url_encode(opts.lang_from)
		.. "&tl="
		.. util.url_encode(opts.lang_to)
		.. "&dj=1&dt=t"
		.. (dict and "&dt=bd" or "")
		.. "&q="
		.. util.url_encode(text)
end

providers.google = {
	sentence = function(text, cb)
		http_request({ url = google_url(text, false) }, function(body, err)
			if not body then
				cb(nil, err)
				return
			end
			local res, perr = parse_google(body)
			cb(res and res.main, perr or err)
		end)
	end,
	word = function(word, cb)
		http_request({ url = google_url(word, true) }, function(body, err)
			if not body then
				cb(nil, err)
				return
			end
			local res, perr = parse_google(body)
			cb(res, perr or err)
		end)
	end,
}

local function parse_lingva(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from lingva"
	end
	if data.error or type(data.translation) ~= "string" then
		return nil, "lingva instance failed — try another via lingva_instance"
	end
	return data.translation
end

providers.lingva = {
	sentence = function(text, cb)
		local inst = opts.lingva_instance:gsub("/+$", "")
		local url = inst
			.. "/api/v1/"
			.. util.url_encode(opts.lang_from)
			.. "/"
			.. util.url_encode(opts.lang_to)
			.. "/"
			.. util.url_encode(text)
		http_request({ url = url }, function(body, err)
			if not body then
				cb(nil, err)
				return
			end
			local res, perr = parse_lingva(body)
			cb(res, perr or err)
		end)
	end,
}

local function parse_mymemory(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from mymemory"
	end
	local rd = data.responseData
	if type(rd) ~= "table" then
		return nil, "mymemory returned no translation"
	end
	local text = rd.translatedText
	if type(text) ~= "string" or text == "" then
		return nil, "mymemory returned no translation"
	end
	if text:find("MYMEMORY WARNING") or text:find("QUERY LENGTH LIMIT") then
		return nil, "mymemory quota exceeded"
	end
	if data.responseStatus ~= 200 then
		return nil, "mymemory error " .. tostring(data.responseStatus)
	end
	return text
end

providers.mymemory = {
	sentence = function(text, cb)
		local q = util.utf8_truncate_bytes(text, 480)
		local url = "https://api.mymemory.translated.net/get?q="
			.. util.url_encode(q)
			.. "&langpair="
			.. util.url_encode(opts.lang_from .. "|" .. opts.lang_to)
		if type(opts.mymemory_email) == "string" and opts.mymemory_email ~= "" then
			url = url .. "&de=" .. util.url_encode(opts.mymemory_email)
		end
		http_request({ url = url, method_label = "GET mymemory" }, function(body, err)
			if not body then
				cb(nil, err)
				return
			end
			local res, perr = parse_mymemory(body)
			cb(res, perr or err)
		end)
	end,
}

local function parse_libretranslate(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from libretranslate"
	end
	if data.error then
		return nil,
			"libretranslate: "
				.. tostring(data.error)
				.. " (public instances need a key — set libretranslate_url to a self-hosted instance)"
	end
	if type(data.translatedText) ~= "string" then
		return nil, "libretranslate returned no translation"
	end
	return data.translatedText
end

providers.libretranslate = {
	sentence = function(text, cb)
		local url = opts.libretranslate_url:gsub("/+$", "") .. "/translate"
		local body = "q="
			.. util.url_encode(text)
			.. "&source="
			.. util.url_encode(opts.lang_from)
			.. "&target="
			.. util.url_encode(opts.lang_to)
			.. "&format=text"
		if type(opts.libretranslate_api_key) == "string" and opts.libretranslate_api_key ~= "" then
			body = body .. "&apikey=" .. util.url_encode(opts.libretranslate_api_key)
		end
		http_request({
			url = url,
			method_label = "POST libretranslate",
			headers = { "Content-Type: application/x-www-form-urlencoded" },
			body = body,
		}, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_libretranslate(resp))
		end)
	end,
}

local function parse_deepl(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from deepl"
	end
	if data.message then
		return nil, "deepl: " .. tostring(data.message)
	end
	if
		type(data.translations) ~= "table"
		or type(data.translations[1]) ~= "table"
		or type(data.translations[1].text) ~= "string"
	then
		return nil, "deepl returned no translation"
	end
	return data.translations[1].text
end

local function json_quote(s)
	return util.json_quote(s)
end

-- BCP-47-ish allowlist: prevents JSON/header injection via lang_* options
local function sanitize_lang(code, fallback)
	if type(code) ~= "string" then
		return fallback
	end
	code = util.trim(code)
	if code:match("^[A-Za-z][A-Za-z%-]*$") and #code >= 2 and #code <= 12 then
		return code
	end
	if code == "auto" then
		return code
	end
	return fallback
end

providers.deepl = {
	sentence = function(text, cb)
		if type(opts.deepl_api_key) ~= "string" or opts.deepl_api_key == "" then
			cb(nil, "deepl needs a free API key (deepl.com/pro-api) — set deepl_api_key")
			return
		end
		-- free keys end with ":fx"
		local host = opts.deepl_api_key:sub(-3) == ":fx" and "https://api-free.deepl.com" or "https://api.deepl.com"
		local target = sanitize_lang(opts.lang_to, "en"):upper()
		local source = sanitize_lang(opts.lang_from, "auto")
		local body = '{"text":[' .. json_quote(text) .. '],"target_lang":' .. json_quote(target)
		if source ~= "" and source ~= "auto" then
			body = body .. ',"source_lang":' .. json_quote(source:upper())
		end
		body = body .. "}"
		http_request({
			url = host .. "/v2/translate",
			method_label = "POST deepl",
			headers = {
				"Authorization: DeepL-Auth-Key " .. opts.deepl_api_key,
				"Content-Type: application/json",
			},
			body = body,
		}, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_deepl(resp))
		end)
	end,
}

local function parse_yandex(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from yandex"
	end
	if
		type(data.translations) == "table"
		and type(data.translations[1]) == "table"
		and type(data.translations[1].text) == "string"
	then
		return data.translations[1].text
	end
	local code = tonumber(data.code) or 0
	local msg = tostring(data.message or "")
	if msg == "" then
		msg = "unknown error"
	end
	if code == 8 or msg:lower():find("quota", 1, true) then
		return nil, "yandex quota exceeded (429): " .. msg
	end
	if code == 16 then
		return nil, "yandex: unauthorized — check yandex_api_key"
	end
	return nil, "yandex: " .. msg .. (code ~= 0 and (" (code " .. code .. ")") or "")
end

providers.yandex = {
	sentence = function(text, cb)
		if type(opts.yandex_api_key) ~= "string" or opts.yandex_api_key == "" then
			cb(nil, "yandex needs a service-account API key — set yandex_api_key (and yandex_folder_id)")
			return
		end
		local target = sanitize_lang(opts.lang_to, "en")
		local source = sanitize_lang(opts.lang_from, "auto")
		local body = '{"texts":[' .. json_quote(text) .. '],"targetLanguageCode":' .. json_quote(target)
		if type(opts.yandex_folder_id) == "string" and opts.yandex_folder_id ~= "" then
			body = body .. ',"folderId":' .. json_quote(opts.yandex_folder_id)
		end
		if source ~= "" and source ~= "auto" then
			body = body .. ',"sourceLanguageCode":' .. json_quote(source)
		end
		body = body .. "}"
		http_request({
			url = "https://translate.api.cloud.yandex.net/translate/v2/translate",
			method_label = "POST yandex",
			headers = {
				"Authorization: Api-Key " .. opts.yandex_api_key,
				"Content-Type: application/json",
			},
			body = body,
		}, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_yandex(resp))
		end)
	end,
}

local LLM_LANGS = {
	en = "English",
	tr = "Turkish",
	de = "German",
	fr = "French",
	es = "Spanish",
	it = "Italian",
	pt = "Portuguese",
	ru = "Russian",
	uk = "Ukrainian",
	ja = "Japanese",
	zh = "Chinese",
	ko = "Korean",
	ar = "Arabic",
	fa = "Persian",
	hi = "Hindi",
	nl = "Dutch",
	pl = "Polish",
	vi = "Vietnamese",
	th = "Thai",
	id = "Indonesian",
	el = "Greek",
	he = "Hebrew",
	sv = "Swedish",
	ro = "Romanian",
	cs = "Czech",
	da = "Danish",
	fi = "Finnish",
	no = "Norwegian",
	hu = "Hungarian",
	bg = "Bulgarian",
}

local function llm_lang_name(code)
	local c = util.trim(tostring(code or "")):lower()
	local base = c:match("^([a-z]+)") or c
	return LLM_LANGS[c] or LLM_LANGS[base] or code
end

local function build_llm_prompt(text, custom_prompt)
	local from_code = sanitize_lang(opts.lang_from, "auto")
	local to_code = sanitize_lang(opts.lang_to, "en")
	local from_name = from_code == "auto" and "source" or llm_lang_name(from_code)
	local to_name = llm_lang_name(to_code)
	local custom = type(custom_prompt) == "string" and util.trim(custom_prompt) or ""
	if custom ~= "" then
		local out = custom
			:gsub("{from_code}", function()
				return from_code
			end)
			:gsub("{to_code}", function()
				return to_code
			end)
			:gsub("{from}", function()
				return from_name
			end)
			:gsub("{to}", function()
				return to_name
			end)
			:gsub("{text}", function()
				return text
			end)
		return out
	end
	if from_code == "auto" or from_code == "" then
		return "You are a professional translator into "
			.. to_name
			.. " ("
			.. to_code
			.. "). Detect the source language automatically and accurately convey the meaning and nuances of the original text while adhering to "
			.. to_name
			.. " grammar, vocabulary, and cultural sensitivities. Produce only the "
			.. to_name
			.. " translation, without any additional explanations or commentary. Please translate the following text into "
			.. to_name
			.. ":\n\n\n"
			.. text
	end
	return "You are a professional "
		.. from_name
		.. " ("
		.. from_code
		.. ") to "
		.. to_name
		.. " ("
		.. to_code
		.. ") translator. Your goal is to accurately convey the meaning and nuances of the original "
		.. from_name
		.. " text while adhering to "
		.. to_name
		.. " grammar, vocabulary, and cultural sensitivities. Produce only the "
		.. to_name
		.. " translation, without any additional explanations or commentary. Please translate the following "
		.. from_name
		.. " text into "
		.. to_name
		.. ":\n\n\n"
		.. text
end

local function strip_think_tags(content)
	content = content:gsub("<think>.-</think>", "")
	return util.trim(content)
end

local function build_ollama_prompt(text)
	return build_llm_prompt(text, opts.ollama_prompt)
end

local function parse_ollama(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from ollama"
	end
	if data.error then
		return nil, "ollama: " .. tostring(data.error)
	end
	local content = nil
	if type(data.message) == "table" and type(data.message.content) == "string" then
		content = data.message.content
	elseif type(data.response) == "string" then
		content = data.response
	end
	if type(content) ~= "string" then
		return nil, "ollama returned no translation"
	end
	-- Strip optional reasoning traces from thinking-capable models
	content = strip_think_tags(content)
	if content == "" then
		return nil, "ollama returned no translation"
	end
	return content
end

local function parse_ollama_tags(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" or type(data.models) ~= "table" then
		return nil
	end
	local out = {}
	local seen = {}
	for _, m in ipairs(data.models) do
		if type(m) == "table" then
			local name = type(m.name) == "string" and m.name or (type(m.model) == "string" and m.model or nil)
			if name and name ~= "" and not seen[name] then
				seen[name] = true
				out[#out + 1] = name
			end
		end
	end
	if #out == 0 then
		return nil
	end
	return out
end

local function build_llm_word_prompt(word)
	local from_code = sanitize_lang(opts.lang_from, "auto")
	local to_code = sanitize_lang(opts.lang_to, "en")
	local from_name = from_code == "auto" and "the source language" or (llm_lang_name(from_code) .. " (" .. from_code .. ")")
	local to_name = llm_lang_name(to_code) .. " (" .. to_code .. ")"
	return "You are a concise bilingual dictionary from "
		.. from_name
		.. " to "
		.. to_name
		.. ". List up to 6 common translations or brief definitions, one short line per part of speech in the format `pos: translation1, translation2`. Produce only those lines, with no markdown fences, numbering, or commentary.\n\nWord: "
		.. word
end

local function parse_llm_word_content(content, provider_name)
	content = content:gsub("```[%w_-]*%s*", ""):gsub("```", "")
	local lines = {}
	for line in (content .. "\n"):gmatch("([^\r\n]*)\r?\n") do
		local cleaned = util.trim(line)
		if cleaned ~= "" then
			lines[#lines + 1] = cleaned
			if #lines >= 16 then
				break
			end
		end
	end
	if #lines == 0 then
		return nil, provider_name .. " returned no dictionary results"
	end
	return { lines = lines }
end

local function parse_ollama_word(body)
	local content, err = parse_ollama(body)
	if not content then
		return nil, err
	end
	return parse_llm_word_content(content, "ollama")
end

local function ollama_chat(prompt, cb)
	local model = type(opts.ollama_model) == "string" and util.trim(opts.ollama_model) or ""
	if model == "" then
		cb(nil, "ollama needs a model — set ollama_model or choose one in settings")
		return
	end
	local base = type(opts.ollama_url) == "string" and util.trim(opts.ollama_url) or ""
	if base == "" then
		base = "http://127.0.0.1:11434"
	end
	base = base:gsub("/+$", "")
	local body = '{"model":'
		.. json_quote(model)
		.. ',"messages":[{"role":"user","content":'
		.. json_quote(prompt)
		.. '}],"stream":false'
	if opts.ollama_think ~= true then
		body = body .. ',"think":false'
	end
	body = body .. ',"options":{"temperature":0}'
	local keep_alive = type(opts.ollama_keep_alive) == "string" and util.trim(opts.ollama_keep_alive) or ""
	if keep_alive ~= "" then
		body = body .. ',"keep_alive":' .. json_quote(keep_alive)
	end
	body = body .. "}"
	local headers = { "Content-Type: application/json" }
	local api_key = type(opts.ollama_api_key) == "string" and util.trim(opts.ollama_api_key) or ""
	if api_key ~= "" then
		headers[#headers + 1] = "Authorization: Bearer " .. api_key
	end
	local timeout = tonumber(opts.ollama_timeout) or 30
	if timeout < 1 then
		timeout = 30
	end
	http_request({
		url = base .. "/api/chat",
		method_label = "POST ollama (" .. model .. ")",
		headers = headers,
		body = body,
		timeout = timeout,
	}, cb)
end

providers.ollama = {
	sentence = function(text, cb)
		local prompt = build_ollama_prompt(text)
		ollama_chat(prompt, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_ollama(resp))
		end)
	end,
	word = function(word, cb)
		local prompt = build_llm_word_prompt(word)
		ollama_chat(prompt, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_ollama_word(resp))
		end)
	end,
}

function M.list_ollama_models(cb)
	local base = type(opts.ollama_url) == "string" and util.trim(opts.ollama_url) or ""
	if base == "" then
		base = "http://127.0.0.1:11434"
	end
	base = base:gsub("/+$", "")
	local headers = nil
	local api_key = type(opts.ollama_api_key) == "string" and util.trim(opts.ollama_api_key) or ""
	if api_key ~= "" then
		headers = { "Authorization: Bearer " .. api_key }
	end
	http_request({
		url = base .. "/api/tags",
		method_label = "GET ollama tags",
		headers = headers,
		timeout = 3,
	}, function(resp, err)
		if not resp then
			cb(nil, err)
			return
		end
		cb(parse_ollama_tags(resp))
	end)
end

local function llamacpp_endpoint(suffix)
	local base = type(opts.llamacpp_url) == "string" and util.trim(opts.llamacpp_url) or ""
	if base == "" then
		base = "http://127.0.0.1:8080"
	end
	base = base:gsub("/+$", "")
	if base:sub(-3) == "/v1" then
		return base .. suffix
	end
	return base .. "/v1" .. suffix
end

local function parse_llamacpp(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from llamacpp"
	end
	if data.error then
		local msg = (type(data.error) == "table" and data.error.message) or data.error
		return nil, "llamacpp: " .. tostring(msg)
	end
	local content = nil
	if type(data.choices) == "table" and type(data.choices[1]) == "table" then
		local first = data.choices[1]
		if type(first.message) == "table" and type(first.message.content) == "string" then
			content = first.message.content
		elseif type(first.text) == "string" then
			content = first.text
		end
	end
	if type(content) ~= "string" then
		return nil, "llamacpp returned no translation"
	end
	content = strip_think_tags(content)
	if content == "" then
		return nil, "llamacpp returned no translation"
	end
	return content
end

local function parse_llamacpp_word(body)
	local content, err = parse_llamacpp(body)
	if not content then
		return nil, err
	end
	return parse_llm_word_content(content, "llamacpp")
end

local function parse_llamacpp_models(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil
	end
	local out = {}
	local seen = {}
	local function add(name)
		if type(name) == "string" and name ~= "" and not seen[name] then
			seen[name] = true
			out[#out + 1] = name
		end
	end
	if type(data.data) == "table" then
		for _, m in ipairs(data.data) do
			if type(m) == "table" then
				add(m.id)
			end
		end
	end
	if #out == 0 and type(data.models) == "table" then
		for _, m in ipairs(data.models) do
			if type(m) == "table" then
				add(m.name or m.model or m.id)
			end
		end
	end
	if #out == 0 then
		return nil
	end
	return out
end

local function llamacpp_chat(prompt, cb)
	local model = type(opts.llamacpp_model) == "string" and util.trim(opts.llamacpp_model) or ""
	local body = "{"
	if model ~= "" then
		body = body .. '"model":' .. json_quote(model) .. ","
	end
	body = body
		.. '"messages":[{"role":"user","content":'
		.. json_quote(prompt)
		.. '}],"temperature":0,"stream":false'
	if opts.llamacpp_think ~= true then
		body = body .. ',"chat_template_kwargs":{"enable_thinking":false}'
	end
	body = body .. "}"
	local headers = { "Content-Type: application/json" }
	local api_key = type(opts.llamacpp_api_key) == "string" and util.trim(opts.llamacpp_api_key) or ""
	if api_key ~= "" then
		headers[#headers + 1] = "Authorization: Bearer " .. api_key
	end
	local timeout = tonumber(opts.llamacpp_timeout) or 30
	if timeout < 1 then
		timeout = 30
	end
	local method_label = model ~= "" and ("POST llamacpp (" .. model .. ")") or "POST llamacpp"
	http_request({
		url = llamacpp_endpoint("/chat/completions"),
		method_label = method_label,
		headers = headers,
		body = body,
		timeout = timeout,
	}, cb)
end

providers.llamacpp = {
	sentence = function(text, cb)
		local prompt = build_llm_prompt(text, opts.llamacpp_prompt)
		llamacpp_chat(prompt, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_llamacpp(resp))
		end)
	end,
	word = function(word, cb)
		local prompt = build_llm_word_prompt(word)
		llamacpp_chat(prompt, function(resp, err)
			if not resp then
				cb(nil, err)
				return
			end
			cb(parse_llamacpp_word(resp))
		end)
	end,
}

function M.list_llamacpp_models(cb)
	local headers = nil
	local api_key = type(opts.llamacpp_api_key) == "string" and util.trim(opts.llamacpp_api_key) or ""
	if api_key ~= "" then
		headers = { "Authorization: Bearer " .. api_key }
	end
	http_request({
		url = llamacpp_endpoint("/models"),
		method_label = "GET llamacpp models",
		headers = headers,
		timeout = 3,
	}, function(resp, err)
		if not resp then
			cb(nil, err)
			return
		end
		cb(parse_llamacpp_models(resp))
	end)
end

local ddg_vqd = nil

local function parse_ddg_vqd(body)
	if type(body) ~= "string" then
		return nil
	end
	return body:match('vqd="([0-9a-f-]+)"') or body:match("vqd='([0-9a-f-]+)'")
end

local function parse_duckduckgo(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil, "invalid response from duckduckgo"
	end
	if data.error then
		return nil, "duckduckgo: " .. tostring(data.error)
	end
	if type(data.translated) ~= "string" or data.translated == "" then
		return nil, "duckduckgo returned no translation"
	end
	return data.translated
end

local function ddg_fetch_vqd(cb)
	http_request({
		url = "https://duckduckgo.com",
		method_label = "POST duckduckgo vqd",
		ua = BROWSER_UA,
		headers = { "Content-Type: application/x-www-form-urlencoded" },
		body = "q=translate",
	}, function(resp, err)
		if not resp then
			cb(nil, err)
			return
		end
		local vqd = parse_ddg_vqd(resp)
		if not vqd then
			cb(nil, "duckduckgo returned no vqd token")
			return
		end
		ddg_vqd = vqd
		cb(vqd)
	end)
end

providers.duckduckgo = {
	sentence = function(text, cb)
		local function attempt(vqd, retried)
			local from = sanitize_lang(opts.lang_from, "auto")
			local to = sanitize_lang(opts.lang_to, "en")
			local url = "https://duckduckgo.com/translation.js?vqd=" .. util.url_encode(vqd) .. "&query=translate"
			if from ~= "" and from ~= "auto" then
				url = url .. "&from=" .. util.url_encode(from)
			end
			url = url .. "&to=" .. util.url_encode(to)
			http_request({
				url = url,
				method_label = "POST duckduckgo",
				ua = BROWSER_UA,
				headers = { "Content-Type: application/x-www-form-urlencoded" },
				body = "q=" .. util.url_encode(text),
			}, function(resp, err)
				if not resp then
					cb(nil, err)
					return
				end
				local res, perr = parse_duckduckgo(resp)
				if res or retried then
					cb(res, perr or err)
					return
				end
				-- Forbidden is edge rejection: fail fast
				if perr and perr:find("Forbidden", 1, true) then
					cb(nil, perr)
					return
				end
				-- stale vqd: refetch once, retry
				ddg_vqd = nil
				ddg_fetch_vqd(function(fresh, ferr)
					if not fresh then
						cb(nil, ferr)
						return
					end
					attempt(fresh, true)
				end)
			end)
		end
		if ddg_vqd then
			attempt(ddg_vqd, false)
		else
			ddg_fetch_vqd(function(vqd, err)
				if not vqd then
					cb(nil, err)
					return
				end
				attempt(vqd, false)
			end)
		end
	end,
}

local function parse_tureng(body)
	local entries = {}
	local seen = {}
	for row in body:gmatch("<tr[^>]->(.-)</tr>") do
		local raw_cells = {}
		for cell in row:gmatch("<td[^>]->(.-)</td>") do
			raw_cells[#raw_cells + 1] = cell
		end
		if #raw_cells >= 4 then
			local cat = util.html_unescape(util.html_unescape(util.strip_tags(raw_cells[2])))
			local typ = raw_cells[3]:match("<i[^>]*>(.-)</i>")
			typ = typ and util.trim(util.html_unescape(util.html_unescape(util.strip_tags(typ)))) or ""
			local head_src = raw_cells[3]:gsub("<i[^>]*>.-</i>", "")
			local head = util.html_unescape(util.html_unescape(util.strip_tags(head_src)))
			local term_src = raw_cells[4]:match("<a[^>]->(.-)</a>") or raw_cells[4]
			local term = util.html_unescape(util.html_unescape(util.strip_tags(term_src)))
			local key = term .. "|" .. typ .. "|" .. cat
			if term ~= "" and not seen[key] and not term:match("^[%d%s.,%-]+$") then
				seen[key] = true
				entries[#entries + 1] = { cat = cat, typ = typ, term = term, src = head }
				if #entries >= 24 then
					break
				end
			end
		end
	end
	if #entries == 0 then
		return nil, "tureng returned no results"
	end
	return { entries = entries }
end

providers.tureng = {
	word = function(word, cb)
		local url = "https://tureng.com/en/turkish-english/" .. util.url_encode(word)
		http_request({ url = url, ua = BROWSER_UA }, function(body, err)
			if not body then
				cb(nil, err)
				return
			end
			local res, perr = parse_tureng(body)
			if not res then
				cb(nil, perr)
				return
			end
			local lines = {}
			for i, entry in ipairs(res.entries) do
				local suffix = ""
				if entry.typ ~= "" then
					suffix = " (" .. entry.typ .. ")"
				end
				if entry.cat ~= "" then
					suffix = suffix .. " " .. entry.cat
				end
				lines[i] = entry.term .. suffix
			end
			cb({ lines = lines })
		end)
	end,
}

function M.get(name)
	return providers[name]
end

local lookup_word_via
lookup_word_via = function(source, word, cb)
	local wp = providers[source]
	if not wp or not wp.word then
		cb(source, nil, source .. " has no word dictionary")
		return
	end
	local prov_key = source
	if source == "ollama" and opts and type(opts.ollama_model) == "string" then
		local model = util.trim(opts.ollama_model)
		if model ~= "" then
			prov_key = "ollama:" .. model
		end
	elseif source == "llamacpp" and opts and type(opts.llamacpp_model) == "string" then
		local model = util.trim(opts.llamacpp_model)
		if model ~= "" then
			prov_key = "llamacpp:" .. model
		end
	end
	local key = "wordprov|" .. prov_key .. "|" .. opts.lang_from .. ">" .. opts.lang_to .. "|" .. word
	local cached = cache.get_by_key(key)
	if cached ~= nil then
		if opts.verbose then
			util.log("cache hit: wordprov " .. source)
		end
		local gen = req_gen
		mp.add_timeout(0, function()
			if gen ~= req_gen then
				cb(source, nil, "cancelled")
				return
			end
			cb(source, cached)
		end)
		return
	end
	local gen = req_gen
	local finished = false
	live_inflight = live_inflight + 1
	wp.word(word, function(res, err)
		if not finished then
			finished = true
			if gen == req_gen then
				live_inflight = math.max(0, live_inflight - 1)
			end
		end
		if res then
			cache.store_by_key(key, res)
		end
		cb(source, res, err)
	end)
end

function M.lookup_word(word, cb)
	local source = util.trim(opts.word_provider or "")
	if source == "" then
		cb(nil, nil, "word_provider is empty")
		return
	end
	if source:find(",", 1, true) then
		cb(nil, nil, "word_provider must name exactly one dictionary")
		return
	end
	word = util.trim(word or ""):gsub("%s+", " ")
	if word == "" then
		cb(nil, nil, "nothing to look up")
		return
	end
	lookup_word_via(source, word, cb)
end

local function parse_cambridge_suggest(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil
	end
	-- amp endpoint returns array of {word=...}; accept strings + common wrappers
	local list = data
	if type(data.results) == "table" then
		list = data.results
	elseif type(data.predictions) == "table" then
		list = data.predictions
	elseif type(data.suggestions) == "table" then
		list = data.suggestions
	end
	if type(list) ~= "table" then
		return nil
	end
	local out = {}
	for _, item in ipairs(list) do
		if type(item) == "string" and item ~= "" then
			out[#out + 1] = item
		elseif type(item) == "table" then
			local w = item.word or item.text or item.title or item.suggestion
			if type(w) == "string" and w ~= "" then
				out[#out + 1] = w
			end
		end
		if #out >= 15 then
			break
		end
	end
	if #out == 0 then
		return nil
	end
	return out
end

local function parse_wiktionary_suggest(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" or type(data[2]) ~= "table" then
		return nil
	end
	local out = {}
	for _, w in ipairs(data[2]) do
		if type(w) == "string" and w ~= "" then
			out[#out + 1] = w
		end
		if #out >= 15 then
			break
		end
	end
	if #out == 0 then
		return nil
	end
	return out
end

local function cambridge_fetch_dataset(dataset, prefix, cb)
	http_request({
		url = "https://dictionary.cambridge.org/autocomplete/amp?dataset=" .. dataset .. "&q=" .. util.url_encode(prefix),
		method_label = "cambridge suggest " .. dataset,
		ua = BROWSER_UA,
		timeout = 6,
		headers = {
			"Referer: https://dictionary.cambridge.org/",
			"Accept: application/json",
			"Accept-Language: en-US,en;q=0.9",
		},
	}, function(resp, err)
		if not resp then
			cb(nil, err)
			return
		end
		cb(parse_cambridge_suggest(resp))
	end)
end

local function cambridge_suggest(prefix, cb)
	local gen = req_gen
	local primary = (opts.lang_from == "tr") and "turkish-english" or "english-turkish"
	cambridge_fetch_dataset(primary, prefix, function(first)
		if gen ~= req_gen then
			cb(nil, "cancelled")
			return
		end
		cambridge_fetch_dataset("english", prefix, function(second)
			if gen ~= req_gen then
				cb(nil, "cancelled")
				return
			end
			if not first or #first == 0 then
				cb(second)
				return
			end
			if not second or #second == 0 then
				cb(first)
				return
			end
			local seen = {}
			local out = {}
			for _, w in ipairs(first) do
				if not seen[w] then
					seen[w] = true
					out[#out + 1] = w
				end
			end
			for _, w in ipairs(second) do
				if not seen[w] then
					seen[w] = true
					out[#out + 1] = w
				end
				if #out >= 15 then
					break
				end
			end
			cb(out)
		end)
	end)
end

local function wiktionary_suggest(prefix, cb)
	http_request({
		url = "https://en.wiktionary.org/w/api.php?action=opensearch&search="
			.. util.url_encode(prefix)
			.. "&limit=15&namespace=0&format=json",
		method_label = "wiktionary suggest",
		timeout = 6,
	}, function(resp, err)
		if not resp then
			cb(nil, err)
			return
		end
		cb(parse_wiktionary_suggest(resp))
	end)
end

-- tureng lacks public autocomplete; scrape result page terms for prefix matches
local function tureng_suggest(prefix, cb)
	local single = prefix:match("^(%S+)$")
	if not single or util.utf8_len(single) < 2 then
		cb(nil)
		return
	end
	local url = "https://tureng.com/en/turkish-english/" .. util.url_encode(single)
	http_request({
		url = url,
		method_label = "tureng suggest",
		ua = BROWSER_UA,
		timeout = 6,
		headers = {
			"Referer: https://tureng.com/",
			"Accept-Language: en-US,en;q=0.9",
		},
	}, function(body, err)
		if not body then
			cb(nil, err)
			return
		end
		if body:find("_cf_chl_opt", 1, true) or body:find("Just a moment", 1, true) then
			if opts.verbose then
				util.log("tureng suggest: cloudflare challenge, fallback")
			end
			cb(nil)
			return
		end
		local res = parse_tureng(body)
		if not res or not res.entries then
			cb(nil)
			return
		end
		local q = util.fold(single)
		local seen = {}
		local out = {}
		for _, e in ipairs(res.entries) do
			for _, cand in ipairs({ e.src, e.term }) do
				local word = util.trim(cand or "")
				if word ~= "" and not seen[word] and util.fold(word):sub(1, #q) == q then
					seen[word] = true
					out[#out + 1] = word
					if #out >= 15 then
						break
					end
				end
			end
			if #out >= 15 then
				break
			end
		end
		if #out == 0 then
			cb(nil)
			return
		end
		cb(out)
	end)
end

local suggest_cache = {}
local SUGGEST_CACHE_MAX = 200

local function suggest_cache_get(key)
	local hit = suggest_cache[key]
	if hit and mp.get_time() - hit.at < 120 then
		return hit.items
	end
	return nil
end

local function suggest_cache_set(key, items)
	suggest_cache[key] = { at = mp.get_time(), items = items }
	local n = 0
	for _ in pairs(suggest_cache) do
		n = n + 1
	end
	if n > SUGGEST_CACHE_MAX then
		suggest_cache = {}
	end
end

-- nil = no suggestions, direct lookup
function M.suggest(prefix, cb)
	local source = util.trim(opts.word_provider or "")
	prefix = util.trim(prefix or ""):gsub("%s+", " ")
	if prefix == "" then
		cb({})
		return
	end
	local cache_key = source .. "|" .. tostring(opts.lang_from or "") .. "|" .. util.fold(prefix)
	local cached = suggest_cache_get(cache_key)
	if cached then
		cb(cached)
		return
	end
	local function done(items, err)
		if opts.verbose and (not items or #items == 0) then
			util.log("suggest: no candidates (" .. source .. "): " .. prefix)
		end
		if items and #items > 0 then
			suggest_cache_set(cache_key, items)
			cb(items, err)
		else
			cb(items, err)
		end
	end
	-- provider hits + wiktionary always UNIONed: thin provider lists enrich instead of blocking fallback
	local gen = req_gen
	local function with_wiktionary_union(first, err)
		if gen ~= req_gen or err == "cancelled" then
			cb(nil, "cancelled")
			return
		end
		wiktionary_suggest(prefix, function(second)
			local seen = {}
			local out = {}
			for _, w in ipairs(first or {}) do
				if w ~= "" and not seen[w] then
					seen[w] = true
					out[#out + 1] = w
				end
			end
			for _, w in ipairs(second or {}) do
				if w ~= "" and not seen[w] then
					seen[w] = true
					out[#out + 1] = w
				end
				if #out >= 15 then
					break
				end
			end
			if #out > 0 then
				done(out)
			else
				done(first)
			end
		end)
	end
	if source == "cambridge" then
		cambridge_suggest(prefix, with_wiktionary_union)
	elseif source == "wiktionary" then
		wiktionary_suggest(prefix, function(items, err)
			done(items, err)
		end)
	elseif source == "tureng" then
		tureng_suggest(prefix, with_wiktionary_union)
	else
		wiktionary_suggest(prefix, function(items, err)
			done(items, err)
		end)
	end
end

function M.lookup(kind, text, cb, flags)
	local provider = providers[opts.provider]
	if not provider then
		cb(nil, "unknown provider '" .. tostring(opts.provider) .. "'")
		return
	end
	local key = cache.lookup_cache_key(kind, text)
	local bypass_cache = type(flags) == "table" and flags.bypass_cache == true
	local is_live = not (type(flags) == "table" and flags.prefetch == true)
	if not bypass_cache then
		local cached = cache.get(kind, text)
		if cached ~= nil then
			if opts.verbose then
				util.log("cache hit: " .. kind)
			end
			local gen = req_gen
			mp.add_timeout(0, function()
				if gen ~= req_gen then
					cb(nil, "cancelled")
					return
				end
				cb(cached)
			end)
			return
		end
	end
	local gen = req_gen
	local finished = false
	local function track_done()
		if finished then
			return
		end
		finished = true
		if is_live and gen == req_gen then
			live_inflight = math.max(0, live_inflight - 1)
		end
	end
	if kind == "word" and not provider.word then
		if type(provider.sentence) ~= "function" then
			cb(nil, "provider '" .. tostring(opts.provider) .. "' does not support word translation")
			return
		end
		if is_live then
			live_inflight = live_inflight + 1
		end
		provider.sentence(text, function(res, err)
			track_done()
			if res then
				res = { main = res }
				cache.store(key, res, false)
				cb(res)
			else
				cb(nil, err)
			end
		end)
		return
	end
	local fn = kind == "word" and provider.word or provider.sentence
	if type(fn) ~= "function" then
		cb(nil, "provider '" .. tostring(opts.provider) .. "' does not support " .. tostring(kind) .. " translation")
		return
	end
	if is_live then
		live_inflight = live_inflight + 1
	end
	fn(text, function(res, err)
		track_done()
		if res then
			cache.store(key, res, kind == "sentence")
			cb(res)
		else
			cb(nil, err)
		end
	end)
end

M.parse = {
	google = parse_google,
	lingva = parse_lingva,
	mymemory = parse_mymemory,
	libretranslate = parse_libretranslate,
	deepl = parse_deepl,
	yandex = parse_yandex,
	ollama = parse_ollama,
	ollama_word = parse_ollama_word,
	ollama_tags = parse_ollama_tags,
	llamacpp = parse_llamacpp,
	llamacpp_word = parse_llamacpp_word,
	llamacpp_models = parse_llamacpp_models,
	duckduckgo = parse_duckduckgo,
	duckduckgo_vqd = parse_ddg_vqd,
	cambridge_suggest = parse_cambridge_suggest,
	wiktionary_suggest = parse_wiktionary_suggest,
	tureng = parse_tureng,
}

-- word backends
local CAMBRIDGE_UA = "Mozilla/5.0 (X11; Linux x86_64; rv:127.0) Gecko/20100101 Firefox/127.0"

local REVERSO_LANGS = {
	en = "english",
	tr = "turkish",
	de = "german",
	fr = "french",
	es = "spanish",
	it = "italian",
	pt = "portuguese",
	ru = "russian",
	ja = "japanese",
	zh = "chinese",
	ko = "korean",
	ar = "arabic",
	nl = "dutch",
	pl = "polish",
	he = "hebrew",
	ro = "romanian",
	sv = "swedish",
	uk = "ukrainian",
}

local function parse_cambridge(html)
	local groups = {}
	local cur = nil
	for pos, tr in
		html:gmatch('<span class="pos dpos[^"]*"[^>]*>([^<]+)</span>.-<span class="trans dtrans[^"]*"[^>]*>(.-)</span>')
	do
		pos = util.trim(util.html_unescape(util.strip_tags(pos)))
		tr = util.html_unescape(util.strip_tags(tr))
		if cur and cur.pos == pos then
			cur.terms[#cur.terms + 1] = tr
		else
			cur = { pos = pos, terms = { tr } }
			groups[#groups + 1] = cur
		end
	end
	local ipa = html:match('<span class="ipa dipa[^"]*"[^>]*>([^<]+)</span>')
	if ipa then
		ipa = util.html_unescape(ipa)
	end
	if #groups == 0 and not ipa then
		return nil
	end
	return { groups = groups, ipa = ipa }
end

local function parse_wiktionary(body)
	local data = utils.parse_json(body)
	if type(data) ~= "table" then
		return nil
	end
	local lines = {}
	for lang_key, entries in pairs(data) do
		if lang_key == opts.lang_from and type(entries) == "table" then
			for _, entry in ipairs(entries) do
				if type(entry) == "table" and type(entry.definitions) == "table" then
					for _, def in ipairs(entry.definitions) do
						if type(def) == "table" and type(def.definition) == "string" then
							local d = util.html_unescape(util.strip_tags(def.definition))
							if d ~= "" then
								lines[#lines + 1] = d
							end
						end
					end
				end
			end
		end
	end
	if #lines == 0 then
		return nil
	end
	return { lines = lines }
end

local function parse_reverso(html)
	local pairs_out = {}
	for src, trg in html:gmatch('<div class="src ltr">(.-)</div>.-<div class="trg ltr">(.-)</div>') do
		src = util.html_unescape(util.strip_tags(src))
		trg = util.html_unescape(util.strip_tags(trg))
		if src ~= "" and trg ~= "" then
			pairs_out[#pairs_out + 1] = src .. " — " .. trg
		end
		if #pairs_out >= 6 then
			break
		end
	end
	if #pairs_out == 0 then
		return nil
	end
	return { lines = pairs_out }
end

local function cambridge_word(word, cb)
	local lang = opts.lang_from
	local dir = (lang == "tr") and "turkish-english" or "english-turkish"
	local url = "https://dictionary.cambridge.org/dictionary/" .. dir .. "/" .. util.url_encode(word)
	http_request({
		url = url,
		ua = CAMBRIDGE_UA,
	}, function(body, err)
		if not body then
			cb(nil, err)
			return
		end
		local res = parse_cambridge(body)
		if not res then
			cb(nil, "cambridge: no entry for '" .. word .. "'")
			return
		end
		local groups = {}
		for _, g in ipairs(res.groups) do
			groups[#groups + 1] = { pos = g.pos, terms = g.terms }
		end
		cb({ main = nil, groups = groups, ipa = res.ipa })
	end)
end

local function wiktionary_word(word, cb)
	local url = "https://en.wiktionary.org/api/rest_v1/page/definition/" .. util.url_encode(word)
	http_request({ url = url }, function(body, err)
		if not body then
			cb(nil, err)
			return
		end
		local res = parse_wiktionary(body)
		if not res then
			cb(nil, "wiktionary: no entry for '" .. word .. "'")
			return
		end
		cb(res)
	end)
end

local function reverso_lang_name(code)
	local c = util.trim(tostring(code or "")):lower()
	return REVERSO_LANGS[c] or util.url_encode(c)
end

local function reverso_word(word, cb)
	local pair = reverso_lang_name(opts.lang_from) .. "-" .. reverso_lang_name(opts.lang_to)
	local url = "https://context.reverso.net/translation/" .. pair .. "/" .. util.url_encode(word)
	http_request({
		url = url,
		ua = CAMBRIDGE_UA,
	}, function(body, err)
		if not body then
			cb(nil, err)
			return
		end
		local res = parse_reverso(body)
		if not res then
			cb(nil, "reverso: no results for '" .. word .. "'")
			return
		end
		cb(res)
	end)
end

providers.cambridge = { word = cambridge_word }
providers.wiktionary = { word = wiktionary_word }
providers.reverso = { word = reverso_word }

M.parse.cambridge = parse_cambridge
M.parse.wiktionary = parse_wiktionary
M.parse.reverso = parse_reverso

return M
