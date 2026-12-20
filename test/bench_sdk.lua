-- Net retained Lua heap change per enqueued track() event on this host.
-- The two heap samples include queued events and any uncollected garbage.
-- Automatic collection runs during the loop and may reclaim older objects.
-- The signed difference can be zero or negative and cannot measure total
-- allocation, peak memory or the permanent size of an event.
--
-- os.clock measures CPU time. Neither number predicts a device frame budget.
-- Compare runs with the same interpreter, iteration count and collector
-- settings. Check the SDK counters before reporting a case.

package.path = "./?.lua;./?/init.lua;" .. package.path

-- The Defold engine globals the SDK reaches for, in their smallest honest
-- form. Same shims the test suite installs; kept minimal here because a
-- benchmark that accidentally measures a shim is measuring the wrong thing.
socket = {
	now = 1000,
	gettime = function()
		socket.now = socket.now + 0.001
		return socket.now
	end,
}

sys = {
	get_sys_info = function()
		return { system_name = "Linux" }
	end,
}

-- The transport is a black hole ON PURPOSE. `track()` enqueues; publishing is
-- a separate, asynchronous concern with its own costs, and letting a real
-- serialize-and-send run inside the measured loop would attribute the
-- transport's allocations to `track()`.
http = {
	request = function(_url, _method, callback, _headers, _body, _options)
		callback(nil, nil, { status = 202, response = '{"accepted":1}' })
	end,
}

-- The `json` global, from the SAME encoder the test suite installs.
--
-- Admission encodes each complete event, so this work belongs inside the
-- measured loop. Publishing stays outside the window.
local function encode_string(value)
	return '"' .. tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function encode_value(value)
	local value_type = type(value)
	if value_type == "table" then
		local is_array = true
		local max = 0
		for key in pairs(value) do
			if type(key) ~= "number" then
				is_array = false
				break
			end
			if key > max then
				max = key
			end
		end
		local parts = {}
		if is_array then
			for i = 1, max do
				parts[#parts + 1] = encode_value(value[i])
			end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local keys = {}
		for key in pairs(value) do
			keys[#keys + 1] = key
		end
		table.sort(keys)
		for _, key in ipairs(keys) do
			if value[key] ~= nil then
				parts[#parts + 1] = encode_string(key) .. ":" .. encode_value(value[key])
			end
		end
		return "{" .. table.concat(parts, ",") .. "}"
	elseif value_type == "string" then
		return encode_string(value)
	elseif value_type == "number" or value_type == "boolean" then
		return tostring(value)
	elseif value == nil then
		return "null"
	end
	return encode_string(value)
end

-- A minimal recursive-descent JSON decoder, sufficient for the server bodies
-- the SDK parses in tests (objects, arrays, strings, numbers, booleans, null).
-- Real Defold ships json.decode; the SDK uses it only when present.
local function json_decode(text)
	local pos = 1
	local parse_value

	local function skip_ws()
		local _, stop = string.find(text, "^[ \t\r\n]*", pos)
		pos = stop + 1
	end

	local function parse_string()
		pos = pos + 1 -- opening quote
		local parts = {}
		while pos <= #text do
			local ch = string.sub(text, pos, pos)
			if ch == '"' then
				pos = pos + 1
				return table.concat(parts)
			elseif ch == "\\" then
				local esc = string.sub(text, pos + 1, pos + 1)
				local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" }
				parts[#parts + 1] = map[esc] or esc
				pos = pos + 2
			else
				parts[#parts + 1] = ch
				pos = pos + 1
			end
		end
		error("unterminated string")
	end

	local function parse_object()
		pos = pos + 1 -- {
		local out = {}
		skip_ws()
		if string.sub(text, pos, pos) == "}" then
			pos = pos + 1
			return out
		end
		while true do
			skip_ws()
			local key = parse_string()
			skip_ws()
			pos = pos + 1 -- :
			skip_ws()
			out[key] = parse_value()
			skip_ws()
			local ch = string.sub(text, pos, pos)
			pos = pos + 1
			if ch == "}" then
				return out
			end
		end
	end

	local function parse_array()
		pos = pos + 1 -- [
		local out = {}
		skip_ws()
		if string.sub(text, pos, pos) == "]" then
			pos = pos + 1
			return out
		end
		while true do
			skip_ws()
			out[#out + 1] = parse_value()
			skip_ws()
			local ch = string.sub(text, pos, pos)
			pos = pos + 1
			if ch == "]" then
				return out
			end
		end
	end

	parse_value = function()
		skip_ws()
		local ch = string.sub(text, pos, pos)
		if ch == "{" then
			return parse_object()
		elseif ch == "[" then
			return parse_array()
		elseif ch == '"' then
			return parse_string()
		elseif ch == "t" then
			pos = pos + 4
			return true
		elseif ch == "f" then
			pos = pos + 5
			return false
		elseif ch == "n" then
			pos = pos + 4
			return nil
		else
			local number = string.match(text, "^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
			pos = pos + #number
			return tonumber(number)
		end
	end

	return parse_value()
end

json = {
	encode = encode_value,
	decode = json_decode,
}

local sdk = require "shardpilot.sdk"

local function config()
	return {
		ingest_url = "http://localhost:8080",
		workspace_key = "workspace-bench",
		app_key = "app-bench",
		environment_key = "develop",
		app_version = "0.1.0",
		app_build = "100",
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
		flush_interval_seconds = 3600, -- never inside the measured window
		http_timeout_seconds = 2,
		spool_enabled = false, -- disk I/O is the spool benchmark's measurement, not this one
		-- Allow room for warm-up and all three default cases. A full queue
		-- measures refusals, so verify every enqueue even with a custom run.
		buffer_size = 50000
	}
end

local ITERATIONS = tonumber(os.getenv("SHARDPILOT_BENCH_ITERATIONS") or "2000")

local function fail(message)
	io.stderr:write("FAIL: " .. message .. "\n")
	os.exit(1)
end

if not ITERATIONS or ITERATIONS < 1 or ITERATIONS % 1 ~= 0 then
	fail("SHARDPILOT_BENCH_ITERATIONS must be a positive integer")
end

-- Run two full collections before each baseline to clear finalizable
-- objects. Take the second sample without forcing another collection.
local function measure(body, iterations)
	collectgarbage("restart")
	collectgarbage("collect")
	collectgarbage("collect")

	local before_kb = collectgarbage("count")
	local started = os.clock()

	for i = 1, iterations do
		body(i)
	end

	local elapsed = os.clock() - started
	local after_kb = collectgarbage("count")

	return (after_kb - before_kb) * 1024, elapsed
end

local ok, err = sdk.init(config())
if not ok then
	fail("sdk.init: " .. tostring(err))
end
-- Consent FIRST. The client SDKs refuse events at enqueue while the decision is
-- undecided or denied — that is the documented consent-first rule, not a
-- configuration detail — so a benchmark that skips it measures the refusal
-- path and reports a very fast, very small `track()`.
if not sdk.set_consent(true) then
	fail("sdk.set_consent(true) returned false")
end
if not sdk.session_start() then
	fail("sdk.session_start returned false")
end

-- Warm the path once: the first call through any Lua module resolves upvalues
-- and grows tables that no later call pays for, and charging that to the
-- per-call average is a lie in the direction of "slower than it is".
for i = 1, 50 do
	sdk.track("bench_warmup", { index = i })
end

local cases = {
	{
		name = "track, no props",
		body = function()
			sdk.track("bench_bare")
		end,
	},
	{
		name = "track, 3 scalar props",
		body = function(i)
			sdk.track("bench_props", { level = i, score = i * 10, mode = "arcade" })
		end,
	},
	{
		name = "track, nested props",
		body = function(i)
			sdk.track("bench_nested", { level = i, loadout = { weapon = "bow", tier = 3 } })
		end,
	},
}

local runtime = jit and jit.version or _VERSION
io.write(string.format("shardpilot-defold track() benchmark — %s, %d iterations/case\n",
	runtime, ITERATIONS))
io.write("Net retained heap change (B/event). Total allocation is unmeasured.\nTwo full collections before each case, automatic GC during it.\n")
io.write(string.rep("-", 72) .. "\n")

--- One counter, read as a NUMBER.
---
--- Two traps, both hit while writing this. The counters are TOP-LEVEL on the
--- snapshot, not under `.stats` — reading `snapshot.stats.enqueued` yields nil,
--- which arithmetic turns into a silent 0 and a permanently failing gate. And
--- `snapshot()` hands back a live reference, so holding the table across the
--- measured loop and diffing it against itself reports 0 for everything, which
--- would have made the gate fail on a correct run and "pass" on nothing.
--- Both are the same mistake in different clothes: the check has to capture a
--- value, not a view.
local function counter(name)
	local snapshot, snapshot_err = sdk.snapshot()
	if type(snapshot) ~= "table" then
		fail("sdk.snapshot: " .. tostring(snapshot_err))
	end
	local value = snapshot[name]
	if type(value) ~= "number" then
		fail(string.format("snapshot has no numeric %q counter — the harness cannot verify that "
			.. "track() did anything, so its numbers mean nothing.", name))
	end

	return value
end

for _, case in ipairs(cases) do
	-- `enqueued`, not `accepted`. `accepted` counts what the SERVER took, and
	-- nothing publishes inside the measured window by design (flush interval
	-- 3600) — so gating on it fails a correct run. `track()`'s own success is
	-- that the event reached the queue.
	local enqueued_before, dropped_before = counter("enqueued"), counter("dropped")
	local heap_delta, seconds = measure(case.body, ITERATIONS)
	local enqueued = counter("enqueued") - enqueued_before
	local dropped = counter("dropped") - dropped_before
	if enqueued ~= ITERATIONS or dropped ~= 0 then
		fail(string.format(
			"case %q: %d of %d events enqueued, %d dropped (last issue: %s). The measured loop was "
				.. "not doing the work this benchmark claims to measure.",
			case.name, enqueued, ITERATIONS, dropped, "see sdk.snapshot()"))
	end

	io.write(string.format("%-26s heap %+10.1f B/event  CPU %8.2f us/call  enqueued %d/%d\n",
		case.name, heap_delta / enqueued, seconds * 1e6 / ITERATIONS, enqueued, ITERATIONS))
end

io.write(string.rep("-", 72) .. "\n")
io.write("OK: every case enqueued every event without drops.\n")
