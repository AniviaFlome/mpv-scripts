-- Self-contained LuaJIT test runner for mpv-scripts
package.path = "./?.lua;./subtitle-translate/?.lua;" .. package.path

local passed, failed = 0, 0
local failures = {}

local t = {}

function t.ok(cond, msg)
	if not cond then
		error(msg or "assertion failed", 2)
	end
end

function t.eq(actual, expected, msg)
	if actual ~= expected then
		error(
			string.format("%s: expected %s, got %s", msg or "equality failed", tostring(expected), tostring(actual)),
			2
		)
	end
end

function t.test(name, fn)
	local ok, err = xpcall(fn, debug.traceback)
	if ok then
		passed = passed + 1
		io.write("  PASS  " .. name .. "\n")
	else
		failed = failed + 1
		failures[#failures + 1] = { name = name, err = err }
		io.write("  FAIL  " .. name .. "\n")
	end
end

local suites = {
	"tests.test_util",
	"tests.test_layout_render",
	"tests.test_providers",
	"tests.test_timeline_cache",
	"tests.test_ocr",
	"tests.test_ui_integration",
	"tests.test_cheatsheet_sync",
	"tests.test_subsync",
}

for _, suite in ipairs(suites) do
	io.write("[" .. suite .. "]\n")
	require(suite)(t)
end

io.write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
if failed > 0 then
	io.write("\nFailure details:\n")
	for _, f in ipairs(failures) do
		io.write("--- " .. f.name .. " ---\n" .. tostring(f.err) .. "\n")
	end
	os.exit(1)
end
