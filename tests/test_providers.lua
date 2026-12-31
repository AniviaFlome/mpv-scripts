local mock_mp = require("tests.mock_mp")

return function(t)
	local function setup(opt_extra)
		local env = mock_mp.new()
		env.time = 100
		env.install()
		local cache = require("cache")
		local providers = require("providers")
		local opts = {
			provider = "mymemory",
			word_provider = "cambridge",
			lang_from = "en",
			lang_to = "tr",
			lingva_instance = "https://lingva.ml",
			libretranslate_url = "https://libretranslate.com",
			libretranslate_api_key = "lt-secret-123",
			deepl_api_key = "deepl-secret:fx",
			mymemory_email = "user@example.com",
			yandex_api_key = "yandex-secret-456",
			yandex_folder_id = "folder-1",
			ollama_url = "http://127.0.0.1:11434",
			ollama_model = "",
			ollama_timeout = 30,
			ollama_keep_alive = "10m",
			ollama_prompt = "",
			ollama_api_key = "",
			ollama_think = false,
			llamacpp_url = "http://127.0.0.1:8080",
			llamacpp_model = "",
			llamacpp_timeout = 30,
			llamacpp_prompt = "",
			llamacpp_api_key = "",
			llamacpp_think = false,
			disk_cache = false,
			cache_max_entries = 100,
			verbose = false,
		}
		for k, v in pairs(opt_extra or {}) do
			opts[k] = v
		end
		cache.init(opts)
		providers.init(opts)
		return env, opts, providers, cache
	end

	-- BUG-002: secrets must NOT appear in curl argv; curl must use -K - + stdin_data + --proto-redir
	t.test("providers pass secrets via stdin curl config (-K -) and restrict redirect protocols", function()
		local env, opts, providers = setup({ provider = "deepl" })
		env.subprocess_handler = function()
			return { success = true, result = { status = 0, stdout = '{"translations":[{"text":"merhaba"}]}' } }
		end
		local got
		providers.lookup("sentence", "hello", function(res)
			got = res
		end)
		t.eq(got, "merhaba")
		local req = env.subprocesses[1]
		local argv_joined = table.concat(req.args, " ")
		t.ok(not argv_joined:find("deepl-secret:fx", 1, true), "DeepL key leaked in argv: " .. argv_joined)
		t.ok(argv_joined:find("-K -", 1, true) ~= nil, "must pass -K - to curl")
		t.ok(argv_joined:find("--proto-redir", 1, true) ~= nil, "must restrict redirect protocols")
		t.ok(type(req.stdin_data) == "string" and req.stdin_data:find("deepl-secret:fx", 1, true) ~= nil)

		-- Header injection guard for API key containing newline
		opts.deepl_api_key = "bad\r\nX-Evil: 1:fx"
		local err_inj
		providers.lookup("sentence", "hi2", function(_, err)
			err_inj = err
		end)
		t.ok(err_inj ~= nil, "must reject API key with CR/LF")
	end)

	-- BUG-009: MyMemory 480-byte truncation preserves valid UTF-8
	t.test("providers.mymemory truncates long UTF-8 text without corrupting multibyte chars", function()
		local env, _, providers = setup({ provider = "mymemory" })
		local seen_stdin = nil
		env.subprocess_handler = function(tbl)
			seen_stdin = tbl.stdin_data or table.concat(tbl.args, " ")
			return { success = true, result = { status = 0, stdout = '{"responseStatus":200,"responseData":{"translatedText":"ok"}}' } }
		end
		local text = string.rep("a", 478) .. "ğ" .. "xyz" -- ğ is C4 9F at bytes 479-480
		providers.lookup("sentence", text, function() end)
		-- Must contain %C4%9F (complete ğ) and NOT dangling %C4 without %9F
		t.ok(seen_stdin:find("%%C4%%9F") ~= nil, "complete 2-byte char at byte 480 must not be corrupted: " .. seen_stdin)
	end)

	-- BUG-010: word-only provider used for sentence lookup returns error instead of crashing
	t.test("providers.lookup returns clean error for word-only providers", function()
		local _, _, providers = setup({ provider = "cambridge" })
		local res, err
		local ok, crash = pcall(providers.lookup, "sentence", "hello", function(r, e)
			res, err = r, e
		end)
		t.ok(ok, "must not crash: " .. tostring(crash))
		t.eq(res, nil)
		t.ok(type(err) == "string" and err ~= "")
	end)

	-- BUG-011: JSON parsers reject scalar JSON values & malformed nested structures safely
	t.test("providers.parse.* handle JSON scalars and malformed payloads without crashing", function()
		local _, _, providers = setup()
		for _, name in ipairs({ "google", "lingva", "libretranslate", "deepl", "yandex", "ollama", "llamacpp", "mymemory", "duckduckgo" }) do
			local ok, res, err = pcall(providers.parse[name], "123")
			t.ok(ok, name .. " crashed on JSON scalar: " .. tostring(res))
			t.eq(res, nil)
			t.ok(err ~= nil)
		end
		local okw, resw = pcall(providers.parse.wiktionary, '{"en":"not-a-table"}')
		t.ok(okw, "wiktionary crashed on non-table entries: " .. tostring(resw))
		t.eq(resw, nil)
	end)

	-- BUG-017: Reverso URL uses language names + Cambridge/Wiktionary/Reverso HTML-unescape
	t.test("reverso maps ISO lang codes to full names and word parsers unescape HTML entities", function()
		local env, _, providers = setup({ word_provider = "reverso", lang_from = "en", lang_to = "tr" })
		local captured_cfg = nil
		env.subprocess_handler = function(tbl)
			captured_cfg = tbl.stdin_data or table.concat(tbl.args, " ")
			return {
				success = true,
				result = {
					status = 0,
					stdout = '<div class="src ltr">don&apos;t &amp; run</div><div class="trg ltr">ko&#39;sma &quot;hic&quot;</div>',
				},
			}
		end
		local got
		providers.lookup_word("run", function(_, res)
			got = res
		end)
		t.ok(captured_cfg:find("english-turkish", 1, true) ~= nil, "Reverso must use full language names, got: " .. captured_cfg)
		t.ok(got and got.lines and got.lines[1] == "don't & run — ko'sma \"hic\"", "Reverso must HTML-unescape, got: " .. tostring(got and got.lines and got.lines[1]))

		local c = providers.parse.cambridge('<span class="pos dpos">noun</span><span class="trans dtrans">cat &amp; dog&#39;s</span>')
		t.eq(c.groups[1].terms[1], "cat & dog's")

		local w = providers.parse.wiktionary('{"en":[{"definitions":[{"definition":"a &quot;test&quot; &apos;def&apos;"}]}]}')
		t.eq(w.lines[1], 'a "test" \'def\'')
	end)

	-- BUG-023: suggest cache scopes by lang_from and cancellation drops pending cached timeout
	t.test("providers.suggest cache keys include lang_from and cancel_requests cancels cached timeouts", function()
		local env, opts, providers = setup({ provider = "mymemory", word_provider = "cambridge", lang_from = "en" })
		local calls = 0
		env.subprocess_handler = function()
			calls = calls + 1
			return { success = true, result = { status = 0, stdout = '["alpha"]' } }
		end
		providers.suggest("al", function() end)
		local first_calls = calls
		opts.lang_from = "tr"
		providers.suggest("al", function() end)
		t.ok(calls > first_calls, "changing lang_from must bypass stale suggest cache")

		-- Cached sentence lookup cancelled before 0ms timer fires
		env.subprocess_handler = function()
			return { success = true, result = { status = 0, stdout = '{"responseStatus":200,"responseData":{"translatedText":"merhaba"}}' } }
		end
		providers.lookup("sentence", "hello", function() end)
		local hit_called = false
		providers.lookup("sentence", "hello", function(r, e)
			if r then
				hit_called = true
			end
		end)
		providers.cancel_requests()
		env.advance(0.1)
		t.eq(hit_called, false, "cancelled cached lookup must not deliver stale result")
	end)

	t.test("providers.ollama requires explicit model, formats TranslateGemma prompt, strips <think>, and scopes cache by model", function()
		local env, opts, providers, cache = setup({
			provider = "ollama",
			ollama_model = "",
			ollama_api_key = "ollama-bearer-secret",
			lang_from = "en",
			lang_to = "tr",
		})
		-- Empty model must error clearly without making a network request
		local r0, e0
		providers.lookup("sentence", "Hello", function(r, e)
			r0, e0 = r, e
		end)
		t.eq(r0, nil)
		t.ok(type(e0) == "string" and e0:find("ollama_model", 1, true) ~= nil, "empty model must explain how to set ollama_model")
		t.eq(#env.subprocesses, 0)

		-- Set model and translate
		opts.ollama_model = "translategemma:4b"
		env.subprocess_handler = function()
			return {
				success = true,
				result = {
					status = 0,
					stdout = '{"message":{"role":"assistant","content":"<think>reasoning</think>  Merhaba dünya  "}}',
				},
			}
		end
		local got, gerr
		providers.lookup("sentence", "Hello world", function(r, e)
			got, gerr = r, e
		end)
		t.eq(gerr, nil)
		t.eq(got, "Merhaba dünya")
		local req = env.subprocesses[1]
		local argv_joined = table.concat(req.args, " ")
		t.ok(not argv_joined:find("ollama-bearer-secret", 1, true), "ollama_api_key must not leak in argv")
		t.ok(req.stdin_data:find("http://127.0.0.1:11434/api/chat", 1, true) ~= nil)
		t.ok(req.stdin_data:find("Authorization: Bearer ollama-bearer-secret", 1, true) ~= nil)
		t.ok(req.stdin_data:find("English (en) to Turkish (tr)", 1, true) ~= nil, "must format TranslateGemma language names")
		t.ok(req.stdin_data:find("\\\\n\\\\n\\\\nHello world", 1, true) ~= nil, "must include double blank line before text")

		-- Switching ollama_model must produce a distinct cache key
		local key1 = cache.lookup_cache_key("sentence", "Hello world")
		opts.ollama_model = "qwen2.5:7b"
		local key2 = cache.lookup_cache_key("sentence", "Hello world")
		t.ok(key1 ~= key2, "cache key must include ollama_model")

		-- Custom prompt safely handles % characters in subtitle text
		opts.ollama_prompt = "Translate {from}->{to}: {text}"
		local got2, err2
		local ok_p, crash = pcall(providers.lookup, "sentence", "100% done", function(r, e)
			got2, err2 = r, e
		end)
		t.ok(ok_p, "custom prompt must not crash on % in text: " .. tostring(crash))
		t.eq(err2, nil)
		t.eq(got2, "Merhaba dünya")

		-- list_ollama_models parses /api/tags
		env.subprocess_handler = function()
			return {
				success = true,
				result = { status = 0, stdout = '{"models":[{"name":"translategemma:4b"},{"name":"gemma3:4b"}]}' },
			}
		end
		local models
		providers.list_ollama_models(function(list)
			models = list
		end)
		t.ok(type(models) == "table" and #models == 2 and models[1] == "translategemma:4b" and models[2] == "gemma3:4b")
	end)

	t.test("providers.ollama supports think:false toggle, word dictionary mode, and live/bypass flags", function()
		local env, opts, providers, cache = setup({
			provider = "ollama",
			word_provider = "ollama",
			ollama_model = "qwen3:4b",
			ollama_think = false,
			lang_from = "en",
			lang_to = "tr",
		})
		local seen_bodies = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			seen_bodies[#seen_bodies + 1] = tbl.stdin_data or ""
			if cb then
				cb(true, {
					success = true,
					status = 0,
					stdout = '{"message":{"role":"assistant","content":"<think>hmm</think>noun: kedi\\nverb: kedilemek"}}',
				})
			end
			return {
				success = true,
				result = {
					status = 0,
					stdout = '{"message":{"role":"assistant","content":"<think>hmm</think>noun: kedi\\nverb: kedilemek"}}',
				},
			}
		end

		-- think=false sends "think":false
		local got_s
		providers.lookup("sentence", "cat", function(r)
			got_s = r
		end)
		t.ok(seen_bodies[1]:find('\\"think\\":false', 1, true) ~= nil, "ollama_think=false must include think:false")
		t.ok(got_s ~= nil)

		-- think=true omits "think":false
		opts.ollama_think = true
		providers.lookup("sentence", "dog", function() end, { bypass_cache = true })
		t.ok(seen_bodies[2]:find('\\"think\\":false', 1, true) == nil, "ollama_think=true must omit think:false")

		-- Word dictionary mode parses lines & strips <think>
		local got_src, got_w, err_w
		providers.lookup_word("cat", function(src, res, err)
			got_src, got_w, err_w = src, res, err
		end)
		t.eq(got_src, "ollama")
		t.eq(err_w, nil)
		t.ok(got_w and got_w.lines and #got_w.lines == 2, "must parse 2 dictionary lines")
		t.eq(got_w.lines[1], "noun: kedi")
		t.eq(got_w.lines[2], "verb: kedilemek")

		-- Switching ollama_model misses word cache for previous model
		local req_before = #env.subprocesses
		opts.ollama_model = "gemma3:4b"
		providers.lookup_word("cat", function() end)
		t.eq(#env.subprocesses, req_before + 1, "ollama word cache must be scoped by model")

		-- bypass_cache forces a new request even when cached
		req_before = #env.subprocesses
		providers.lookup("sentence", "cat", function() end, { bypass_cache = true })
		t.eq(#env.subprocesses, req_before + 1, "bypass_cache must skip cache")

		-- has_live_request tracks inflight live vs prefetch requests
		local deferred_cbs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			deferred_cbs[#deferred_cbs + 1] = cb
			return nil -- deferred
		end
		t.eq(providers.has_live_request(), false)
		providers.lookup("sentence", "bg line", function() end, { prefetch = true })
		t.eq(providers.has_live_request(), false, "prefetch must not mark live request active")
		providers.lookup("sentence", "live line", function() end)
		t.eq(providers.has_live_request(), true, "foreground lookup must mark live request active")
		deferred_cbs[2](true, { status = 0, stdout = '{"message":{"content":"canli"}}' })
		t.eq(providers.has_live_request(), false, "live request flag clears on completion")
	end)

	t.test("providers.suggest drops wiktionary follow-up after cancel and ollama lookup_word trims model & tracks live", function()
		local env, opts, providers = setup({
			provider = "ollama",
			word_provider = "cambridge",
			ollama_model = " qwen3:4b ",
			lang_from = "en",
			lang_to = "tr",
		})

		-- Cancel while cambridge_suggest is in flight -> must NOT fire wiktionary follow-up
		local suggest_cbs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			suggest_cbs[#suggest_cbs + 1] = { url = tbl.stdin_data or "", cb = cb }
			return nil
		end
		local cancelled_err = nil
		providers.suggest("cat", function(_, err)
			cancelled_err = err
		end)
		t.eq(#suggest_cbs, 1)
		providers.cancel_requests()
		suggest_cbs[1].cb(true, { status = 0, stdout = '[]' })
		t.eq(#suggest_cbs, 1, "cancelled suggest must not spawn wiktionary follow-up")
		t.eq(cancelled_err, "cancelled")

		-- Ollama lookup_word trims ollama_model in cache key & tracks has_live_request()
		opts.word_provider = "ollama"
		local word_cbs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			word_cbs[#word_cbs + 1] = cb
			return nil
		end
		t.eq(providers.has_live_request(), false)
		providers.lookup_word("house", function() end)
		t.eq(providers.has_live_request(), true, "lookup_word must mark live request active")
		word_cbs[1](true, { status = 0, stdout = '{"message":{"content":"noun: ev"}}' })
		t.eq(providers.has_live_request(), false, "lookup_word must clear live request on completion")

		-- Changing whitespace around ollama_model must still hit word cache
		opts.ollama_model = "qwen3:4b"
		local before = #word_cbs
		providers.lookup_word("house", function() end)
		env.advance(0.05)
		t.eq(#word_cbs, before, "trimmed ollama_model must match cached word entry")
	end)

	t.test("providers.llamacpp supports optional model, /v1 normalization, Bearer secret, think toggle, errors, word mode, and /v1/models", function()
		local env, opts, providers, cache = setup({
			provider = "llamacpp",
			word_provider = "llamacpp",
			llamacpp_url = "http://127.0.0.1:8080",
			llamacpp_model = "",
			llamacpp_api_key = "llama-bearer-secret",
			llamacpp_think = false,
			lang_from = "en",
			lang_to = "tr",
		})

		-- Empty llamacpp_model succeeds and omits "model" field from body
		local seen = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			seen[#seen + 1] = tbl
			local resp = '{"choices":[{"message":{"role":"assistant","content":"<think>draft</think>  Merhaba dünya  "}}]}'
			if cb then
				cb(true, { status = 0, stdout = resp })
			end
			return { success = true, result = { status = 0, stdout = resp } }
		end
		local got, gerr
		providers.lookup("sentence", "Hello world", function(r, e)
			got, gerr = r, e
		end)
		t.eq(gerr, nil)
		t.eq(got, "Merhaba dünya")
		local req = seen[1]
		local argv_joined = table.concat(req.args, " ")
		t.ok(not argv_joined:find("llama-bearer-secret", 1, true), "llamacpp_api_key must not leak in argv")
		t.ok(req.stdin_data:find("http://127.0.0.1:8080/v1/chat/completions", 1, true) ~= nil, "must target /v1/chat/completions")
		t.ok(req.stdin_data:find("Authorization: Bearer llama-bearer-secret", 1, true) ~= nil)
		t.ok(req.stdin_data:find('\\"model\\":', 1, true) == nil, "empty llamacpp_model must omit model field")
		t.ok(req.stdin_data:find('\\"enable_thinking\\":false', 1, true) ~= nil, "llamacpp_think=false must send chat_template_kwargs")

		-- Header injection guard for API key containing CR/LF
		opts.llamacpp_api_key = "bad\r\nX-Evil: 1"
		local inj_err
		providers.lookup("sentence", "inj check", function(_, e)
			inj_err = e
		end, { bypass_cache = true })
		t.ok(inj_err ~= nil, "must reject llamacpp_api_key with CR/LF")
		opts.llamacpp_api_key = ""

		-- Trailing /v1 in llamacpp_url must not produce /v1/v1
		opts.llamacpp_url = "http://127.0.0.1:1234/v1/"
		opts.llamacpp_think = true
		opts.llamacpp_model = " qwen3:4b "
		providers.lookup("sentence", "Second line", function() end, { bypass_cache = true })
		local req2 = seen[#seen]
		t.ok(req2.stdin_data:find("http://127.0.0.1:1234/v1/chat/completions", 1, true) ~= nil, "must not duplicate /v1")
		t.ok(req2.stdin_data:find("v1/v1", 1, true) == nil, "must not contain /v1/v1")
		t.ok(req2.stdin_data:find('\\"model\\":\\"qwen3:4b\\"', 1, true) ~= nil, "must include trimmed model")
		t.ok(req2.stdin_data:find("chat_template_kwargs", 1, true) == nil, "llamacpp_think=true must omit chat_template_kwargs")

		-- Custom prompt safely handles % characters
		opts.llamacpp_prompt = "Translate {from}->{to}: {text}"
		local ok_p, crash = pcall(providers.lookup, "sentence", "100% ready", function() end, { bypass_cache = true })
		t.ok(ok_p, "custom llamacpp_prompt must not crash on %: " .. tostring(crash))

		-- Error payload parsing (object message and plain string)
		local _, eobj = providers.parse.llamacpp('{"error":{"message":"model not found"}}')
		t.eq(eobj, "llamacpp: model not found")
		local _, estr = providers.parse.llamacpp('{"error":"busy"}')
		t.eq(estr, "llamacpp: busy")

		-- Word dictionary mode, trimmed model cache scoping, and live request tracking
		local word_cbs = {}
		env.subprocess_handler = function(tbl, is_async, cb)
			word_cbs[#word_cbs + 1] = cb
			return nil
		end
		t.eq(providers.has_live_request(), false)
		local wsrc, wres, werr
		providers.lookup_word("cat", function(src, res, err)
			wsrc, wres, werr = src, res, err
		end)
		t.eq(providers.has_live_request(), true, "llamacpp lookup_word must mark live request active")
		word_cbs[1](true, { status = 0, stdout = '{"choices":[{"message":{"content":"<think>t</think>noun: kedi\\nverb: miyavlamak"}}]}' })
		t.eq(providers.has_live_request(), false, "llamacpp lookup_word must clear live request on completion")
		t.eq(wsrc, "llamacpp")
		t.eq(werr, nil)
		t.ok(wres and wres.lines and #wres.lines == 2 and wres.lines[1] == "noun: kedi" and wres.lines[2] == "verb: miyavlamak")

		-- Trimmed model matches cached word entry
		opts.llamacpp_model = "qwen3:4b"
		local before_word = #word_cbs
		providers.lookup_word("cat", function() end)
		env.advance(0.05)
		t.eq(#word_cbs, before_word, "trimmed llamacpp_model must hit word cache")

		-- Switching model misses word cache
		opts.llamacpp_model = "gemma3:4b"
		providers.lookup_word("cat", function() end)
		t.eq(#word_cbs, before_word + 1, "different llamacpp_model must miss word cache")

		-- list_llamacpp_models parses /v1/models and respects /v1 dedup
		local models_url = nil
		env.subprocess_handler = function(tbl)
			models_url = tbl.stdin_data
			return {
				success = true,
				result = { status = 0, stdout = '{"data":[{"id":"model-a"},{"id":"model-b"},{"id":"model-a"}]}' },
			}
		end
		local models
		providers.list_llamacpp_models(function(list)
			models = list
		end)
		t.ok(models_url:find("http://127.0.0.1:1234/v1/models", 1, true) ~= nil, "list_llamacpp_models must hit /v1/models without /v1/v1")
		t.ok(type(models) == "table" and #models == 2 and models[1] == "model-a" and models[2] == "model-b")

		-- Cache key scopes by llamacpp_model when set
		local k1 = cache.lookup_cache_key("sentence", "hi")
		opts.llamacpp_model = ""
		local k2 = cache.lookup_cache_key("sentence", "hi")
		t.eq(k1, "llamacpp:gemma3:4b|sentence|en>tr|hi")
		t.eq(k2, "llamacpp|sentence|en>tr|hi")
	end)
end
