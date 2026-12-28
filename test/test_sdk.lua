package.path = "./?.lua;./?/init.lua;" .. package.path

socket = {
	now = 1000,
	gettime = function()
		socket.now = socket.now + 0.1
		return socket.now
	end,
}

sys = {
	get_sys_info = function()
		return { system_name = "Linux" }
	end,
}

local requests = {}
local next_status = 202
local next_response_body = nil
local next_response_headers = nil

http = {
	request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		local response = { status = next_status, response = next_response_body or '{"accepted":1}' }
		if next_response_headers then
			response.headers = next_response_headers
		end
		callback(nil, nil, response)
	end,
}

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

local sdk = require("test.inspect_client").wrap(require "shardpilot.sdk")
local sampling = require "shardpilot.sampling"
local platform = require "shardpilot.platform"
local storage = require("test.inspect_client").storage()

local function assert_true(value, message)
	if not value then
		error(message or "expected true", 2)
	end
end

local function assert_equal(actual, expected, message)
	if actual ~= expected then
		error((message or "values differ") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
	end
end

local function assert_not_equal(actual, expected, message)
	if actual == expected then
		error((message or "values unexpectedly match") .. ": " .. tostring(actual), 2)
	end
end

local function assert_contains(haystack, needle)
	if not string.find(haystack, needle, 1, true) then
		error("expected to find " .. needle .. " in " .. haystack, 2)
	end
end

local function assert_not_contains(haystack, needle)
	if string.find(haystack, needle, 1, true) then
		error("did not expect to find " .. needle .. " in " .. haystack, 2)
	end
end

local function assert_ordered_contains(haystack, first, second)
	local first_index = string.find(haystack, first, 1, true)
	local second_index = string.find(haystack, second, 1, true)
	if not first_index or not second_index or second_index < first_index then
		error("expected to find " .. first .. " before " .. second .. " in " .. haystack, 2)
	end
end

local function assert_not_initialized(label, fn)
	local ok, err = fn()
	assert_equal(ok, false, label)
	assert_equal(err, "not_initialized", label)
end

-- Direct private-record fixtures keep their stored scope names.
local function record_scope(raw)
	if type(raw) ~= "table" or (rawget(raw, "workspace_key") == nil and rawget(raw, "app_key") == nil) then
		return raw
	end
	local out = {}
	for key, value in next, raw do out[key] = value end
	for _, axis in ipairs({ "workspace", "app", "environment" }) do
		out[axis .. "_id"] = out[axis .. "_key"]
		out[axis .. "_key"] = nil
	end
	return out
end

local function private_config(overrides)
	local out = {
		ingest_url = "http://localhost:8080",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		app_version = "0.1.0",
		app_build = "100",
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
		flush_interval_seconds = 1,
		http_timeout_seconds = 2,
	}
	for key, value in pairs(overrides or {}) do
		out[key] = value
	end
	return out
end

-- Public constructor input is distinct from the unchanged private record scope.
local function config(overrides)
	local out = private_config()
	out.workspace_key, out.app_key, out.environment_key = out.workspace_id, out.app_id, out.environment_id
	out.workspace_id, out.app_id, out.environment_id = nil, nil, nil
	for key, value in pairs(overrides or {}) do out[key] = value end
	return out
end

-- A Mode A (publishable-key) config: no token_provider, an sp_ingest_ publishable_key
-- used directly as the Bearer. Starts from config() and strips token_provider.
local function config_mode_a(overrides)
	local out = config(overrides)
	out.token_provider = nil
	out.publishable_key = (overrides and overrides.publishable_key) or "sp_ingest_publishable_key"
	return out
end

local function reset()
	requests = {}
	next_status = 202
	next_response_body = nil
	next_response_headers = nil
end

-- Swap the synchronous http fake for one that HOLDS every callback (real
-- Defold http.request is asynchronous): requests are still recorded, but the
-- response callback is captured for the test to fire manually. Returns the
-- held-callback list and a restore function. Firing a callback with a 202
-- settles the in-flight batch without re-entering the flush loop — exactly
-- the production window in which owed summaries linger between flushes.
local function hold_http_requests()
	local held = {}
	local real_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		held[#held + 1] = callback
	end
	return held, function()
		http.request = real_request
	end
end

local function release_held_request(held)
	local callback = table.remove(held, 1)
	assert_true(callback ~= nil, "expected a held http request to release")
	callback(nil, nil, { status = 202, response = '{"accepted":1}' })
end

local identity_scope = { workspace_id = "workspace-example", app_id = "app-example" }

-- Consent-first: a client whose consent is still "unknown" transmits nothing,
-- so tests that exercise the event pipeline persist a grant BEFORE building
-- their client. Seeding the record directly (instead of calling set_consent)
-- keeps request-order assertions stable — no /v1/consent receipt is sent for
-- a pre-seeded decision. The read-modify-write preserves any anonymous_id a
-- previous client persisted.
local function seed_granted_consent(scope)
	scope = record_scope(scope or identity_scope)
	local record = storage.load(scope) or {}
	record.consent_analytics = "granted"
	assert_true(storage.save(scope, record), "seeding the consent grant must succeed")
end

-- Public root scope names and complete ordinary HTTP envelopes.
do
	local passed, failed = 0, 0
	local function scope_scene(name, fn)
		reset()
		local ok, err = pcall(fn)
		require("test.inspect_client").finish_all()
		if ok then
			passed = passed + 1
		else
			failed = failed + 1
			print("scope keys FAIL " .. name .. ": " .. tostring(err))
		end
	end
	local function canonical_config()
		local raw = config({ flush_interval_seconds = 9999, request_compression_enabled = false })
		raw.workspace_key, raw.app_key, raw.environment_key = "workspace-example", "app-example", "develop"
		raw.workspace_id, raw.app_id, raw.environment_id = nil, nil, nil
		return raw
	end
	scope_scene("canonical constructor", function()
		local raw = canonical_config()
		local client, err = sdk.new(raw)
		assert_true(client, err)
		assert_equal(client.config.workspace_id, "workspace-example", "private scope value stays stable")
		assert_equal(client.config.app_id, "app-example", "private app namespace stays stable")
		assert_equal(client.config.environment_id, "develop", "private environment stays stable")
		assert_equal(raw.workspace_key, "workspace-example", "caller config is unchanged")
		assert_equal(raw.workspace_id, nil, "no retired public alias is added")
	end)
	scope_scene("retired-only constructor", function()
		local client, err = sdk.new({
			ingest_url = "http://localhost:8080", workspace_id = "workspace-example",
			app_id = "app-example", environment_id = "develop",
			publishable_key = "sp_ingest_publishable_key",
		})
		assert_equal(client, nil)
		assert_equal(err, "unknown_config_key")
		assert_equal(#requests, 0, "no request before config admission")
	end)
	for _, axis in ipairs({ "workspace", "app", "environment" }) do
		scope_scene("mixed retired " .. axis, function()
			local raw = canonical_config()
			raw[axis .. "_id"] = false
			local load, save = storage.load, storage.save
			local effects = 0
			storage.load = function(...) effects = effects + 1; return load(...) end
			storage.save = function(...) effects = effects + 1; return save(...) end
			local client, err = sdk.new(raw)
			storage.load, storage.save = load, save
			assert_equal(client, nil)
			assert_equal(err, "unknown_config_key")
			assert_equal(effects, 0, "retired config refused before private persistence")
			assert_equal(#requests, 0)
		end)
	end
	for _, axis in ipairs({ "workspace", "app", "environment" }) do
		scope_scene("required canonical " .. axis, function()
			local raw = canonical_config()
			raw[axis .. "_key"] = nil
			local client, err = sdk.new(raw)
			assert_equal(client, nil)
			assert_equal(err, axis .. "_key_required")
			assert_equal(#requests, 0)
		end)
	end
	scope_scene("actual ordinary HTTP batch", function()
		seed_granted_consent()
		-- On the old implementation, use its admitted input to reach the actual
		-- send boundary as well; an init refusal must not hide the wire witness.
		local client = sdk.new(canonical_config())
		if not client then client = assert(sdk.new(private_config({ request_compression_enabled = false }))) end
		assert_true(client:track("scope.probe", { workspace_id = "customer-property" }, nil, { schema_version = 7 }))
		assert_true(client:flush())
		local found
		for _, request in ipairs(requests) do
			if request.url:find("/v1/events:batch", 1, true) then
				for _, event in ipairs(json.decode(request.body).events) do
					if event.event_name == "scope.probe" then found = event end
				end
			end
		end
		assert_true(found, "the real transport sent the generated event")
		assert_equal(found.workspace_key, "workspace-example")
		assert_equal(found.app_key, "app-example")
		assert_equal(found.environment_key, "develop")
		assert_equal(found.workspace_id, nil)
		assert_equal(found.app_id, nil)
		assert_equal(found.environment_id, nil)
		assert_equal(found.schema_version, 7, "selected major is unchanged")
		assert_equal(found.props.workspace_id, "customer-property", "nested property remains opaque")
	end)
	print(string.format("scope keys: %d pass, %d fail", passed, failed))
	assert_equal(failed, 0, "public scope and wire scenes")
end

local function test_config_validation()
	local client, err = sdk.new({})
	assert_equal(client, nil)
	assert_equal(err, "ingest_url_required")

	local invalid_cases = {
		{ { ingest_url = 42 }, "invalid_ingest_url" },
		{ { workspace_key = 42 }, "invalid_workspace_key" },
		{ { app_key = false }, "invalid_app_key" },
		{ { environment_key = {} }, "invalid_environment_key" },
		{ { ingest_url = "https:///" }, "invalid_ingest_url" },
		{ { ingest_url = "https://?x" }, "invalid_ingest_url" },
		{ { ingest_url = "https://#fragment" }, "invalid_ingest_url" },
		{ { ingest_url = "https://ingest.example.com/path" }, "invalid_ingest_url" },
		{ { batch_size = 0 }, "invalid_batch_size" },
		{ { batch_size = -1 }, "invalid_batch_size" },
		{ { batch_size = 101 }, "invalid_batch_size" },
		{ { batch_size = 1.5 }, "invalid_batch_size" },
		{ { buffer_size = 0 }, "invalid_buffer_size" },
		{ { flush_interval_seconds = 0 }, "invalid_flush_interval_seconds" },
		{ { session_timeout_seconds = 0 }, "invalid_session_timeout_seconds" },
		{ { session_timeout_seconds = 0 / 0 }, "invalid_session_timeout_seconds" },
		{ { session_timeout_seconds = math.huge }, "invalid_session_timeout_seconds" },
		{ { foreground_idle_timeout_seconds = 0 }, "invalid_foreground_idle_timeout_seconds" },
		{ { foreground_idle_timeout_seconds = 0 / 0 }, "invalid_foreground_idle_timeout_seconds" },
		{ { foreground_idle_timeout_seconds = math.huge }, "invalid_foreground_idle_timeout_seconds" },
		{ { http_timeout_seconds = -1 }, "invalid_http_timeout_seconds" },
		{ { token_refresh_lead_seconds = -1 }, "invalid_token_refresh_lead_seconds" },
		{ { spool_enabled = "yes" }, "invalid_spool_enabled" },
		{ { spool_max_events = 0 }, "invalid_spool_max_events" },
		{ { spool_max_events = 1.5 }, "invalid_spool_max_events" },
		{ { spool_max_bytes = 512 }, "invalid_spool_max_bytes" },
		{ { spool_max_bytes = 1000000 }, "invalid_spool_max_bytes" },
		{ { schema_revision = 42 }, "unknown_config_key" },
		{ { schema_revision = true }, "unknown_config_key" },
		{ { schema_revision = {} }, "unknown_config_key" },
		{ { consent_kind_emission_enabled = "yes" }, "invalid_consent_kind_emission_enabled" },
		{ { consent_kind_emission_enabled = 1 }, "invalid_consent_kind_emission_enabled" },
	}
	for _, entry in ipairs(invalid_cases) do
		client, err = sdk.new(config(entry[1]))
		assert_equal(client, nil, entry[2])
		assert_equal(err, entry[2])
	end
	client, err = sdk.new(config({ ingest_url = "http://example.com" }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_ingest_url")

	client, err = sdk.new(config({ ingest_url = "https://ingest.example.com" }))
	assert_true(client, err)
	client, err = sdk.restart(client, config({ ingest_url = "http://localhost:8080" }))
	assert_true(client, err)
	client, err = sdk.restart(client, config({ ingest_url = "http://127.0.0.1:8080" }))
	assert_true(client, err)
	client, err = sdk.restart(client, config({ ingest_url = "http://[::1]:8080" }))
	assert_true(client, err)

	client, err = sdk.restart(client, config())
	assert_true(client, err)
	assert_equal(client.config.batch_size, 25)
	-- 1000 is the cross-SDK canonical buffer default.
	assert_equal(client.config.buffer_size, 1000)
	assert_equal(client.config.platform, "linux")
	assert_equal(client.config.token_refresh_lead_seconds, 60)
	assert_equal(client.config.spool_enabled, true)
	assert_equal(client.config.spool_max_events, 500)
	assert_equal(client.config.spool_max_bytes, 262144)
	-- Default: consent receipts carry their actor kind on the wire.
	assert_equal(client.config.consent_kind_emission_enabled, true)

	client:finish_teardown()

	-- Dual-mode auth: exactly one of token_provider / publishable_key.
	-- Neither configured -> auth_required.
	local no_auth = config()
	no_auth.token_provider = nil
	client, err = sdk.new(no_auth)
	assert_equal(client, nil)
	assert_equal(err, "auth_required")

	-- Both configured -> auth_mode_conflict (the Bearer source is ambiguous).
	client, err = sdk.new(config({ publishable_key = "sp_ingest_publishable_key" }))
	assert_equal(client, nil)
	assert_equal(err, "auth_mode_conflict")

	-- An empty-string publishable_key with no token_provider is not a usable Bearer.
	local empty_key = config()
	empty_key.token_provider = nil
	empty_key.publishable_key = ""
	client, err = sdk.new(empty_key)
	assert_equal(client, nil)
	assert_equal(err, "auth_required")

	-- A non-string publishable_key is rejected before mode selection.
	local bad_key = config()
	bad_key.token_provider = nil
	bad_key.publishable_key = 42
	client, err = sdk.new(bad_key)
	assert_equal(client, nil)
	assert_equal(err, "invalid_publishable_key")

	-- A non-function token_provider is rejected.
	client, err = sdk.new(config({ token_provider = "not-a-function" }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_token_provider")

	-- Mode A (publishable_key, no token_provider) is a VALID config.
	client, err = sdk.new(config_mode_a())
	assert_true(client, err)
	assert_equal(client.config.publishable_key, "sp_ingest_publishable_key")
	assert_equal(client.config.token_provider, nil)
end

local function test_app_first_payload()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	client:identify("user-example")
	client:session_start()
	client:screen_view("menu")
	client:track("play_cta_click", { cta_source = "main_menu" })
	assert_true(client:flush())

	assert_equal(#requests, 1)
	local request = requests[1]
	assert_equal(request.url, "http://localhost:8080/v1/events:batch")
	assert_equal(request.method, "POST")
	assert_equal(request.headers["Authorization"], "Bearer client-token-placeholder")
	assert_equal(request.headers["X-ShardPilot-SDK"], "defold/" .. require("shardpilot.version").VERSION,
		"the event batch names this SDK")
	assert_equal(request.options.timeout, 2)
	assert_contains(request.body, '"workspace_key":"workspace-example"')
	assert_contains(request.body, '"app_key":"app-example"')
	assert_contains(request.body, '"environment_key":"develop"')
	assert_contains(request.body, '"event_ts":')
	assert_contains(request.body, '"session_sequence":')
	assert_contains(request.body, '"event_name":"app.session_started"')
	assert_contains(request.body, '"event_name":"app.screen_view"')
	assert_not_contains(request.body, '"event_name":"session_start"')
	assert_not_contains(request.body, '"event_name":"screen_view"')
	assert_contains(request.body, '"app_version":"0.1.0"')
	assert_contains(request.body, '"app_build":"100"')
	assert_not_contains(request.body, '"project_id"')
	assert_not_contains(request.body, '"game_id"')
	assert_not_contains(request.body, '"env":')
	assert_not_contains(request.body, '"event_ts_server"')
	assert_not_contains(request.body, '"event_seq_session"')
	assert_not_contains(request.body, '"build_version"')
end

-- ── Typed progression verbs ─────────────────────────────────────────────
local progression_tests = {}

function progression_tests.emit_the_canonical_events()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	local extras = { mode = "hard", attempt = "not-the-attempt" }
	assert_true(client:track_level_start("forest-3", 2, extras))
	assert_true(client:track_level_complete("forest-3", 2, 45210, 1200))
	assert_true(client:track_level_fail("forest-4", 1, 12000, "out_of_moves"))
	assert_true(client:flush())

	assert_equal(#requests, 1)
	local body = requests[1].body
	assert_contains(body, '"event_name":"level_start"')
	assert_contains(body, '"event_name":"level_complete"')
	assert_contains(body, '"event_name":"level_fail"')
	assert_contains(body, '"level_id":"forest-3"')
	assert_contains(body, '"attempt":2')
	assert_contains(body, '"duration_ms":45210')
	assert_contains(body, '"score":1200')
	assert_contains(body, '"fail_reason":"out_of_moves"')
	assert_contains(body, '"mode":"hard"')
	assert_not_contains(body, "not-the-attempt")
	-- The caller's own table is never mutated.
	assert_equal(extras.level_id, nil)
	assert_equal(extras.attempt, "not-the-attempt")
end

function progression_tests.optional_keys_are_absent_not_zero()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	-- An extra spelling a reserved optional key must not ride under it when
	-- the typed argument says the key is absent: the schema types score as an
	-- integer, so an inherited string is rejected per event inside an accepted
	-- batch.
	assert_true(client:track_level_complete("forest-3", 1, 900, nil, { score = "high" }))
	assert_true(client:track_level_fail("forest-3", 1, 900, nil, { fail_reason = "inherited" }))
	assert_true(client:flush())

	assert_equal(#requests, 1)
	assert_not_contains(requests[1].body, '"score"')
	assert_not_contains(requests[1].body, '"fail_reason"')
end

function progression_tests.props_in_the_optional_slot_are_props()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	-- Score and fail_reason are INDEPENDENTLY optional in the
	-- documented signature, and Lua cannot skip a positional argument, so a
	-- call written exactly as the skill shows it put the props table in the
	-- typed slot and was refused as invalid_score / invalid_fail_reason.
	assert_true(client:track_level_complete("forest-3", 1, 900, { mode = "hard" }))
	assert_true(client:track_level_fail("forest-4", 2, 1200, { mode = "hard" }))
	assert_true(client:flush())

	assert_equal(#requests, 1)
	-- The extras rode along and neither typed key was invented.
	assert_contains(requests[1].body, '"mode":"hard"')
	assert_not_contains(requests[1].body, '"score"')
	assert_not_contains(requests[1].body, '"fail_reason"')

	-- The shift happens ONLY when props is absent: an explicit props argument
	-- keeps the typed slot typed, and a bad value there is still refused.
	local ok, err = client:track_level_complete("forest-3", 1, 900, { mode = "hard" }, { extra = 1 })
	assert_true(not ok)
	assert_equal(err, "invalid_score")
end

function progression_tests.refuse_the_schema_bounds()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	local ok, err = client:track_level_start("", 1)
	assert_true(not ok)
	assert_equal(err, "level_id_required")
	ok, err = client:track_level_start(nil, 1)
	assert_true(not ok)
	assert_equal(err, "level_id_required")
	ok, err = client:track_level_start("forest-3", 0)
	assert_true(not ok)
	assert_equal(err, "invalid_attempt")
	ok, err = client:track_level_start("forest-3", 65536)
	assert_true(not ok)
	assert_equal(err, "invalid_attempt")
	ok, err = client:track_level_start("forest-3", 2.5)
	assert_true(not ok)
	assert_equal(err, "invalid_attempt")
	ok, err = client:track_level_complete("forest-3", 1, -1)
	assert_true(not ok)
	assert_equal(err, "invalid_duration")
	ok, err = client:track_level_complete("forest-3", 1, 4294967296)
	assert_true(not ok)
	assert_equal(err, "invalid_duration")
	ok, err = client:track_level_complete("forest-3", 1, 10, -1)
	assert_true(not ok)
	assert_equal(err, "invalid_score")
	ok, err = client:track_level_fail("forest-3", 1, 10, 42)
	assert_true(not ok)
	assert_equal(err, "invalid_fail_reason")
	assert_true(client:flush())
	assert_equal(#requests, 0)

	-- Precondition for the empty wire above: the same client accepts a valid
	-- call, so the silence is the refusal and not a dead pipeline.
	assert_true(client:track_level_start("forest-3", 1))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"level_start"')

	-- 2.0 is NOT a rejection case, and the assertion lives
	-- here rather than among the refusals because it ENQUEUES. Lua 5.1 has
	-- one number type, so an integral float IS the integer and the check is
	-- mathematical; the docs promise that and no more.
	reset()
	assert_true(client:track_level_start("forest-3", 2.0))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"attempt":2')
end

function progression_tests.inherit_the_consent_gate()
	storage.reset()
	reset()
	-- No identify() here: it is itself consent-gated, and this scene starts
	-- from an undecided decision on purpose (storage.reset drops any consent
	-- an earlier scene persisted).
	local client = assert(sdk.new(config()))
	local ok, err = client:track_level_start("forest-3", 1)
	assert_true(not ok)
	assert_equal(err, "consent_unknown")
	assert_true(client:set_consent(false))
	ok, err = client:track_level_complete("forest-3", 1, 10)
	assert_true(not ok)
	assert_equal(err, "consent_denied")
	ok, err = client:track_level_fail("forest-3", 1, 10)
	assert_true(not ok)
	assert_equal(err, "consent_denied")
	reset()
	assert_true(client:set_consent(true))
	assert_true(client:identify("user-example"))
	assert_true(client:track_level_start("forest-3", 1))
	assert_true(client:flush())
	local found = false
	for _, request in ipairs(requests) do
		if string.find(request.body, '"event_name":"level_start"', 1, true) then
			found = true
		end
	end
	assert_true(found)
end

function progression_tests.refuse_a_non_client_source()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a({ source = "server" })))
	assert_true(client:identify("user-example"))
	local ok, err = client:track_level_start("forest-3", 1)
	assert_true(not ok)
	assert_equal(err, "source_not_client")
	ok, err = client:track_level_complete("forest-3", 1, 10)
	assert_true(not ok)
	assert_equal(err, "source_not_client")
	ok, err = client:track_level_fail("forest-3", 1, 10)
	assert_true(not ok)
	assert_equal(err, "source_not_client")
	assert_true(client:flush())
	assert_equal(#requests, 0)
	-- The refusal is the source, not the arguments: a plain track still rides.
	assert_true(client:track("custom_event"))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"custom_event"')
end

-- ── Typed ad verb (in the progression table: Lua 5.1 caps a function
-- at 200 locals and this file sits at the ceiling) ──────────────────────
function progression_tests.ad_emits_the_canonical_event()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	assert_true(
		client:track_ad_impression_revenue(
			" imp-91 ", " admob ", 4200, " usd ", "publisher_provided", "banner-bottom", "banner", "main_menu"
		)
	)
	assert_true(client:flush())

	assert_equal(#requests, 1)
	local body = requests[1].body
	assert_contains(body, '"event_name":"ad_impression_revenue"')
	assert_contains(body, '"impression_id":"imp-91"')
	assert_contains(body, '"network":"admob"')
	assert_contains(body, '"revenue_micros":4200')
	assert_contains(body, '"currency":"USD"')
	assert_contains(body, '"revenue_precision":"publisher_provided"')
	assert_contains(body, '"ad_unit":"banner-bottom"')
	assert_contains(body, '"ad_format":"banner"')
	assert_contains(body, '"placement":"main_menu"')
end

function progression_tests.ad_omits_the_empty_optional_strings()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	-- additionalProperties is false on this schema: exactly the four required
	-- keys reach the wire when the optionals are absent.
	assert_true(client:track_ad_impression_revenue("imp-92", "applovin", 0, "EUR"))
	assert_true(client:flush())

	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"revenue_micros":0')
	assert_not_contains(requests[1].body, '"revenue_precision"')
	assert_not_contains(requests[1].body, '"ad_unit"')
	assert_not_contains(requests[1].body, '"ad_format"')
	assert_not_contains(requests[1].body, '"placement"')
end

function progression_tests.ad_refuses_the_schema_bounds()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	local ok, err = client:track_ad_impression_revenue("", "admob", 1, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_impression_id")
	ok, err = client:track_ad_impression_revenue(string.rep("i", 257), "admob", 1, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_impression_id")
	ok, err = client:track_ad_impression_revenue("imp-93", 42, 1, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_network")
	ok, err = client:track_ad_impression_revenue("imp-93", "admob", -1, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_revenue_micros")
	ok, err = client:track_ad_impression_revenue("imp-93", "admob", 1.5, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_revenue_micros")
	ok, err = client:track_ad_impression_revenue("imp-93", "admob", 1, "US")
	assert_true(not ok)
	assert_equal(err, "invalid_currency")
	ok, err = client:track_ad_impression_revenue("imp-93", "admob", 1, "USDD")
	assert_true(not ok)
	assert_equal(err, "invalid_currency")
	ok, err = client:track_ad_impression_revenue("imp-93", "admob", 1, "USD", string.rep("p", 65))
	assert_true(not ok)
	assert_equal(err, "invalid_revenue_precision")
	ok, err = client:track_ad_impression_revenue("imp-93", "admob", 1, "USD", "", string.rep("u", 257))
	assert_true(not ok)
	assert_equal(err, "invalid_ad_unit")
	assert_true(client:flush())
	assert_equal(#requests, 0)

	-- Precondition for the empty wire above.
	assert_true(client:track_ad_impression_revenue("imp-93", "admob", 1, "USD"))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"ad_impression_revenue"')
end

function progression_tests.ad_refuses_non_finite_revenue()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	-- math.floor(math.huge) == math.huge, so an infinity passed the
	-- integrality test and json.encode then failed on it, dropping the WHOLE
	-- batch with terminal json_encode_failed.
	local ok, err = client:track_ad_impression_revenue("imp-99", "admob", math.huge, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_revenue_micros")
	ok, err = client:track_ad_impression_revenue("imp-99", "admob", -math.huge, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_revenue_micros")
	ok, err = client:track_ad_impression_revenue("imp-99", "admob", 0 / 0, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_revenue_micros")
	assert_true(client:flush())
	assert_equal(#requests, 0)
end

function progression_tests.ad_measures_lengths_in_code_points()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	-- The # operator counts BYTES in Lua 5.1 while the schema counts code points.
	-- 100 CJK characters are 300 bytes and inside the schema's 128-code-point
	-- network bound.
	local cjk_network = string.rep("\228\184\173", 100)
	assert_equal(#cjk_network, 300)
	assert_true(client:track_ad_impression_revenue("imp-100", cjk_network, 4200, "USD"))
	-- And one code point past the bound is still refused.
	local too_long = string.rep("\228\184\173", 129)
	local ok, err = client:track_ad_impression_revenue("imp-100", too_long, 4200, "USD")
	assert_true(not ok)
	assert_equal(err, "invalid_network")
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"ad_impression_revenue"')
end

function progression_tests.ad_whitespace_optional_is_absent_not_fatal()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	-- shardpilot-godot#23, carried here: a whitespace placeholder in
	-- an optional field must omit the field, not refuse the impression.
	assert_true(client:track_ad_impression_revenue("imp-97", "admob", 4200, "USD", " ", "  ", "", "\t"))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_not_contains(requests[1].body, '"revenue_precision"')
	assert_not_contains(requests[1].body, '"ad_unit"')
	assert_not_contains(requests[1].body, '"ad_format"')
	assert_not_contains(requests[1].body, '"placement"')
end

function progression_tests.ad_inherits_the_consent_gate_and_the_source_pin()
	storage.reset()
	reset()
	local client = assert(sdk.new(config()))
	local ok, err = client:track_ad_impression_revenue("imp-94", "admob", 1, "USD")
	assert_true(not ok)
	assert_equal(err, "consent_unknown")
	assert_true(client:set_consent(false))
	ok, err = client:track_ad_impression_revenue("imp-94", "admob", 1, "USD")
	assert_true(not ok)
	assert_equal(err, "consent_denied")
	reset()
	assert_true(client:set_consent(true))
	assert_true(client:identify("user-example"))
	assert_true(client:track_ad_impression_revenue("imp-94", "admob", 1, "USD"))
	assert_true(client:flush())
	local found = false
	for _, request in ipairs(requests) do
		if string.find(request.body, '"event_name":"ad_impression_revenue"', 1, true) then
			found = true
		end
	end
	assert_true(found)

	-- The client-source pin covers this verb too.
	reset()
	seed_granted_consent()
	local server = assert(sdk.restart(client, config_mode_a({ source = "server" })))
	assert_true(server:identify("user-example"))
	ok, err = server:track_ad_impression_revenue("imp-95", "admob", 1, "USD")
	assert_true(not ok)
	assert_equal(err, "source_not_client")
end

local function test_screen_view_does_not_mutate_caller_props()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	local props = { origin = "menu" }
	assert_true(client:screen_view("settings", props))
	assert_equal(props.screen_name, nil)
	assert_equal(props.origin, "menu")
end

local function test_platform_maps_html5_to_web()
	local original_get_sys_info = sys.get_sys_info
	sys.get_sys_info = function()
		return { system_name = "html5" }
	end
	assert_equal(platform.detect(), "web")
	sys.get_sys_info = original_get_sys_info
end

local function test_id_generator_seeds_without_caller()
	local id_mod = require "shardpilot.id"
	local first = id_mod.uuid()
	local second = id_mod.uuid()
	assert_equal(#first, 36)
	assert_equal(#second, 36)
	assert_not_equal(first, second)
end

local function test_session_start_renews_session_and_resets_sequence()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	client:identify("user-example")

	assert_true(client:session_start())
	local first_session_id = client.session_id
	assert_equal(client.session_sequence, 1)
	assert_true(client:flush())
	assert_contains(requests[1].body, '"event_name":"app.session_started"')
	assert_contains(requests[1].body, '"session_id":"' .. first_session_id .. '"')
	assert_contains(requests[1].body, '"session_sequence":1')

	assert_true(client:session_end("complete"))
	assert_true(client:flush())
	assert_contains(requests[2].body, '"event_name":"app.session_ended"')
	assert_contains(requests[2].body, '"session_id":"' .. first_session_id .. '"')
	assert_contains(requests[2].body, '"session_sequence":2')

	assert_true(client:session_start())
	local second_session_id = client.session_id
	assert_not_equal(second_session_id, first_session_id)
	assert_equal(client.session_sequence, 1)
	assert_true(client:flush())
	assert_contains(requests[3].body, '"event_name":"app.session_started"')
	assert_contains(requests[3].body, '"session_id":"' .. second_session_id .. '"')
	assert_contains(requests[3].body, '"session_sequence":1')
end

local function test_session_start_rolls_back_on_enqueue_failure()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ buffer_size = 1 })))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	local previous_session_id = client.session_id
	local previous_sequence = client.session_sequence
	local previous_active = client.session_active

	local ok, err = client:session_start()
	assert_equal(ok, false)
	assert_equal(err, "queue_full")
	assert_equal(client.session_id, previous_session_id)
	assert_equal(client.session_sequence, previous_sequence)
	assert_equal(client.session_active, previous_active)
end

local function test_session_start_rolls_back_on_invalid_props()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	assert_true(client:flush())
	local previous_session_id = client.session_id
	local previous_sequence = client.session_sequence
	local previous_active = client.session_active
	local cyclic = {}
	cyclic.self = cyclic

	local ok, err = client:session_start(cyclic)
	assert_equal(ok, false)
	assert_equal(err, "invalid_props")
	assert_equal(client.session_id, previous_session_id)
	assert_equal(client.session_sequence, previous_sequence)
	assert_equal(client.session_active, previous_active)
end

-- Mode A deliberately: the pin is that identity/session/time are
-- SNAPSHOTTED at enqueue — an event tracked under user-a ships user-a even
-- after the host re-identifies — and Mode A is where that mixed-user batch
-- remains lawful (a static publishable key vouches for no particular
-- user). Mode B now REFUSES the un-flushed switch outright, exactly so a
-- mixed batch can never ride one minted Bearer: pinned by
-- test_identify_refused_while_other_user_events_pending.
local function test_track_snapshots_identity_session_and_time()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-a"))
	assert_true(client:session_start())
	local session_a = client.session_id
	assert_true(client:flush())
	reset()

	assert_true(client:track("snapshot_event"))
	local snapshot_sequence = client.session_sequence
	assert_true(client:identify("user-b"))
	assert_true(client:session_start())
	local session_b = client.session_id
	assert_not_equal(session_b, session_a)
	assert_true(client:flush())

	local body = requests[1].body
	assert_ordered_contains(body, '"event_name":"snapshot_event"', '"user_id":"user-a"')
	assert_ordered_contains(body, '"event_name":"snapshot_event"', '"session_id":"' .. session_a .. '"')
	assert_ordered_contains(body, '"event_name":"snapshot_event"', '"session_sequence":' .. tostring(snapshot_sequence))
	assert_contains(body, '"event_name":"app.session_started"')
	assert_contains(body, '"user_id":"user-b"')
	assert_contains(body, '"session_id":"' .. session_b .. '"')
end

local function test_track_snapshots_timestamp_props_context_and_sequence_order()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	local props = { surface = "before", loadout = { weapon = "sword" } }
	local context = { screen = "menu", nested = { zone = "lobby" } }
	assert_true(client:track("first_event", props, context))
	local event_ts = client.queue.items[1].event_ts
	props.surface = "after"
	props.loadout.weapon = "axe"
	context.screen = "gameplay"
	context.nested.zone = "arena"
	socket.now = socket.now + 1000
	assert_true(client:track("second_event"))
	assert_true(client:track("third_event"))

	assert_equal(client.queue.items[1].session_sequence, 1)
	assert_equal(client.queue.items[2].session_sequence, 2)
	assert_equal(client.queue.items[3].session_sequence, 3)
	assert_true(client:flush())

	local body = requests[1].body
	assert_contains(body, '"event_ts":"' .. event_ts .. '"')
	assert_contains(body, '"surface":"before"')
	assert_contains(body, '"weapon":"sword"')
	assert_contains(body, '"screen":"menu"')
	assert_contains(body, '"zone":"lobby"')
	assert_not_contains(body, '"surface":"after"')
	assert_not_contains(body, '"weapon":"axe"')
	assert_not_contains(body, '"screen":"gameplay"')
	assert_not_contains(body, '"zone":"arena"')
	assert_ordered_contains(body, '"event_name":"first_event"', '"session_sequence":1')
	assert_ordered_contains(body, '"event_name":"second_event"', '"session_sequence":2')
	assert_ordered_contains(body, '"event_name":"third_event"', '"session_sequence":3')
end

local function test_track_rejects_cyclic_or_too_deep_snapshots()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	local cyclic = {}
	cyclic.self = cyclic
	local ok, err = client:track("cyclic_props", cyclic)
	assert_equal(ok, false)
	assert_equal(err, "invalid_props")

	local deep = { a = { b = { c = { d = { e = "too-deep" } } } } }
	ok, err = client:track("deep_props", deep)
	assert_equal(ok, false)
	assert_equal(err, "invalid_props")

	local context_cycle = {}
	context_cycle.self = context_cycle
	ok, err = client:track("cyclic_context", nil, context_cycle)
	assert_equal(ok, false)
	assert_equal(err, "invalid_context")
end

local function test_bounded_queue_drop()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ buffer_size = 1 })))
	assert_true(client:identify("user-example"))
	local ok, err = client:track("one")
	assert_true(ok, err)
	ok, err = client:track("two")
	assert_equal(ok, false)
	assert_equal(err, "queue_full")
	assert_equal(client:snapshot().dropped, 1)
end

local function test_token_provider_failure()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			callback(nil, nil, "no token")
		end,
	})))
	client:identify("user-example")
	client:track("app.screen_view", { screen_name = "menu" })
	assert_equal(client:flush(), false)
	assert_equal(#requests, 0)
	assert_equal(client:snapshot().last_error, "token_unavailable")
end

local function test_identity_validation()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	local ok, err = client:identify("")
	assert_equal(ok, false)
	assert_equal(err, "invalid_user_id")
	ok, err = client:identify(42)
	assert_equal(ok, false)
	assert_equal(err, "invalid_user_id")
	ok, err = client:set_anonymous_id("")
	assert_equal(ok, false)
	assert_equal(err, "invalid_anonymous_id")
	ok, err = client:set_anonymous_id({})
	assert_equal(ok, false)
	assert_equal(err, "invalid_anonymous_id")

	-- an anonymous ID is auto-provisioned, so events publish before identify
	assert_equal(type(client.anonymous_id), "string")
	assert_equal(#client.anonymous_id, 36)
	assert_true(client:track("before_identify"))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"anonymous_id":"' .. client.anonymous_id .. '"')
	assert_not_contains(requests[1].body, '"user_id"')

	assert_true(client:identify("user-example"))
	assert_true(client:track("after_identity"))
	assert_true(client:flush())
	assert_equal(#requests, 2)
	assert_contains(requests[2].body, '"event_name":"after_identity"')
	assert_contains(requests[2].body, '"user_id":"user-example"')
end

local function test_anonymous_id_in_memory_round_trip()
	reset()
	storage.reset()
	local first = assert(sdk.new(config()))
	local anon = first.anonymous_id
	assert_equal(type(anon), "string")
	assert_equal(#anon, 36)
	assert_equal(anon:sub(15, 15), "7", "anonymous id must be a UUIDv7")

	-- sys storage is unavailable under plain lua, so the in-memory record
	-- must round-trip to the next client in the same process
	local second = assert(sdk.restart(first, config()))
	assert_equal(second.anonymous_id, anon)

	storage.reset()
	local third = assert(sdk.new(config()))
	assert_not_equal(third.anonymous_id, anon)
	storage.reset()
end

local function test_configured_anonymous_id_overrides_and_persists()
	reset()
	storage.reset()
	local configured = assert(sdk.new(config({ anonymous_id = "anon-configured" })))
	assert_equal(configured.anonymous_id, "anon-configured")
	local follower = assert(sdk.restart(configured, config()))
	assert_equal(follower.anonymous_id, "anon-configured")
	storage.reset()
end

local function test_consent_tri_state_gating_and_queue_clear()
	reset()
	storage.reset()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_equal(client.consent_state, "unknown")
	-- Consent-first: "unknown" transmits nothing — the event is dropped at
	-- enqueue with its own distinct error, so the caller can tell the
	-- undecided state from an explicit denial.
	local ok, err = client:track("blocked_while_unknown")
	assert_equal(ok, false)
	assert_equal(err, "consent_unknown")
	assert_equal(#client.queue.items, 0, "nothing may be queued while consent is unknown")
	assert_equal(client:snapshot().dropped, 1)

	ok, err = client:set_consent("yes")
	assert_equal(ok, false)
	assert_equal(err, "invalid_consent")
	assert_equal(client.consent_state, "unknown")

	assert_true(client:set_consent(false))
	assert_equal(client.consent_state, "denied")
	assert_equal(#client.queue.items, 0)
	assert_equal(client:snapshot().dropped, 1, "the empty queue leaves nothing more to drop")
	assert_equal(#requests, 1)
	local consent_request = requests[1]
	assert_equal(consent_request.url, "http://localhost:8080/v1/consent")
	assert_equal(consent_request.method, "POST")
	assert_equal(consent_request.headers["Authorization"], "Bearer client-token-placeholder")
	assert_equal(consent_request.headers["X-ShardPilot-SDK"], "defold/" .. require("shardpilot.version").VERSION,
		"the consent receipt names this SDK")
	assert_contains(consent_request.body, '"workspace_key":"workspace-example"')
	assert_contains(consent_request.body, '"app_key":"app-example"')
	assert_contains(consent_request.body, '"environment_key":"develop"')
	assert_contains(consent_request.body, '"actor_identifier":"user-example"')
	-- Mode B + identify(): the canonical actor is the verified user id, and
	-- its kind rides the wire by default.
	assert_contains(consent_request.body, '"kind":"user_verified"')
	assert_contains(consent_request.body, '"categories":{"analytics":false}')
	assert_contains(consent_request.body, '"decided_at":"')
	assert_contains(consent_request.body, '"idempotency_key":"')
	assert_not_contains(consent_request.body, '"event_name"')

	local denied_ok, denied_err = client:track("denied_event")
	assert_equal(denied_ok, false)
	assert_equal(denied_err, "consent_denied")
	assert_equal(client:snapshot().dropped, 2)
	assert_equal(#requests, 1)

	local denied_record = storage.load(identity_scope)

	assert_true(client:set_consent(true))
	assert_equal(client.consent_state, "granted")
	assert_equal(#requests, 2)
	assert_equal(requests[2].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[2].body, '"categories":{"analytics":true}')
	assert_true(client:track("granted_event"))
	assert_true(client:flush())
	assert_equal(#requests, 3)
	assert_equal(requests[3].url, "http://localhost:8080/v1/events:batch")
	assert_contains(requests[3].body, '"event_name":"granted_event"')
	assert_equal(client:snapshot().consent_recorded, 2)

	-- the granted decision persists for the next client
	local granted_follower = assert(sdk.restart(client, config()))
	assert_equal(granted_follower.consent_state, "granted")

	-- Replay the captured denial as an independent reload scenario.
	granted_follower:finish_teardown()
	assert_true(storage.save(identity_scope, denied_record))
	-- the denied decision persists for the next client
	local follower = assert(sdk.new(config()))
	assert_equal(follower.consent_state, "denied")
	ok, err = follower:track("denied_for_follower")
	assert_equal(ok, false)
	assert_equal(err, "consent_denied")
	storage.reset()
end

local function test_consent_denied_clears_retained_batch()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("retained_event"))
	assert_equal(client:flush(), false)
	assert_equal(#client.in_flight_batch, 1)

	next_status = 202
	assert_true(client:set_consent(false))
	assert_equal(client.in_flight_batch, nil)
	assert_equal(client:snapshot().dropped, 1)
	assert_true(client:flush())
	assert_equal(#requests, 2)
	assert_equal(requests[2].url, "http://localhost:8080/v1/consent")
	storage.reset()
end

local function test_consent_send_failure_is_quiet()
	reset()
	storage.reset()
	next_status = 500
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	assert_equal(client.consent_state, "granted")
	assert_equal(client:snapshot().consent_failed, 1)
	assert_equal(client:snapshot().last_consent_error, "transient_500")
	assert_contains(requests[1].body, '"actor_identifier":"' .. client.anonymous_id .. '"')
	-- The transiently failed receipt is RETAINED in the outbox (previously it
	-- was dropped): the next dispatch point retries it until acknowledged.
	assert_equal(#client.consent_outbox, 1, "a transient receipt failure must retain the receipt")
	next_status = 202
	-- The failure armed the receipt's own backoff deadline (the first
	-- hint-less failure paces on the retry clock now, where it used to arm
	-- nothing and let the next flush tick decide). Advance the harness clock
	-- past that window, then tick: the receipt must go out on the RETRY wake,
	-- which is a different code path from the flush-cadence one — this tick
	-- deliberately passes a dt of ZERO so the flush-interval branch cannot
	-- fire and take the credit.
	socket.now = socket.now + 2
	client:update(0)
	assert_equal(#requests, 2)
	assert_equal(requests[2].url, "http://localhost:8080/v1/consent")
	assert_equal(#client.consent_outbox, 0, "the acknowledged receipt must leave the outbox")
	assert_equal(client:snapshot().consent_recorded, 1)
	storage.reset()
end

local function test_consent_denied_drops_in_flight_batch_on_retryable_failure()
	reset()
	storage.reset()
	seed_granted_consent()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		callbacks[#callbacks + 1] = callback
	end

	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("in_flight_event"))
	local ok, err = client:flush()
	assert_equal(ok, false)
	assert_equal(err, "pending")
	assert_equal(client.publish_in_flight, true)
	assert_equal(#callbacks, 1)

	-- consent is denied while the publish is still in flight; the batch
	-- cannot be aborted mid-flight, so it stays attached for now
	assert_true(client:set_consent(false))
	assert_true(client.in_flight_batch ~= nil)
	assert_equal(#callbacks, 2, "the consent decision dispatches immediately")
	assert_equal(requests[2].url, "http://localhost:8080/v1/consent")

	-- the in-flight publish completes with a retryable failure: the batch
	-- must be dropped at the completion callback, not retained for retry
	callbacks[1](nil, nil, { status = 500, response = "" })
	assert_equal(client.publish_in_flight, false)
	assert_equal(client.in_flight_batch, nil, "denied consent must drop the retryable batch")
	assert_equal(client:snapshot().dropped, 1)
	assert_equal(client:snapshot().failed_batches, 1)
	callbacks[2](nil, nil, { status = 202, response = "" })

	-- the next flush must not republish the dropped batch
	assert_true(client:flush())
	assert_equal(#requests, 2)
	http.request = original_request
	storage.reset()
end

local function test_consent_decision_defers_until_token_arrives()
	reset()
	storage.reset()
	local token_callback = nil
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_callback = callback
		end,
	})))
	assert_true(client:identify("user-example"))

	-- the decision is made before the async token provider has answered:
	-- it must be retained, not lost
	assert_true(client:set_consent(true))
	assert_equal(#requests, 0, "no consent request can go out before the token arrives")
	assert_equal(#client.consent_outbox, 1, "the receipt must be retained in the outbox")
	assert_equal(client:snapshot().consent_failed, 1)
	assert_equal(client:snapshot().consent_recorded, 0)

	token_callback("deferred-token", nil, nil)
	assert_equal(client.token, "deferred-token")
	assert_equal(#client.consent_outbox, 1, "still pending until the next dispatch point")

	-- the next dispatch point (the update-driven flush) transmits it
	-- without a second set_consent call
	client:update(client.config.flush_interval_seconds)
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_equal(requests[1].headers["Authorization"], "Bearer deferred-token")
	assert_contains(requests[1].body, '"categories":{"analytics":true}')
	assert_equal(#client.consent_outbox, 0)
	assert_equal(client:snapshot().consent_recorded, 1)
	storage.reset()
end

local function test_session_end_while_denied_completes_locally()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	assert_true(client:flush())
	assert_true(client:set_consent(false))
	assert_equal(client.session_active, false, "denial itself tears the session down")

	-- A later explicit end stays idempotent and emits no wire event.
	local ok, err = client:session_end("denied_end")
	assert_true(ok, err)
	assert_equal(client.session_active, false)
	for _, request in ipairs(requests) do
		assert_not_contains(request.body, '"event_name":"app.session_ended"')
	end
	storage.reset()
end

local function test_consent_retained_after_unauthorized_and_resent_with_fresh_token()
	reset()
	storage.reset()
	local token_calls = 0
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_calls = token_calls + 1
			callback("token-" .. tostring(token_calls), nil, nil)
		end,
	})))
	assert_true(client:identify("user-example"))

	next_status = 401
	assert_true(client:set_consent(true))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_equal(client.token, nil, "401 must clear the token")
	assert_equal(#client.consent_outbox, 1, "an auth failure must not lose the decision")
	assert_equal(client:snapshot().consent_failed, 1)
	assert_equal(client:snapshot().last_consent_error, "unauthorized")

	-- the next dispatch point refreshes the token and retries the decision
	next_status = 202
	client:update(client.config.flush_interval_seconds)
	assert_equal(#requests, 2)
	assert_equal(requests[2].url, "http://localhost:8080/v1/consent")
	assert_equal(requests[2].headers["Authorization"], "Bearer token-2")
	assert_contains(requests[2].body, '"categories":{"analytics":true}')
	assert_equal(#client.consent_outbox, 0)
	assert_equal(client:snapshot().consent_recorded, 1)
	storage.reset()
end

local function test_lazy_session_rolls_back_on_enqueue_failure()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a({ buffer_size = 1 })))
	assert_true(client:identify("user-example"))
	-- Saturate the single-slot queue directly so the FIRST real track() both
	-- lazily opens a session AND then fails to enqueue.
	client.queue.items[1] = { event_name = "filler" }
	assert_equal(client.session_id, nil)
	local ok, err = client:track("first")
	assert_equal(ok, false)
	assert_equal(err, "queue_full")
	-- The lazy session opened for this event must be rolled back; otherwise a
	-- later update()/session_end would reference a session that carries no
	-- enqueued event.
	assert_equal(client.session_id, nil, "lazy session must roll back on enqueue failure")
	assert_equal(client.session_active, false)
	assert_equal(client:snapshot().dropped, 1)
	storage.reset()
end

local function test_mode_a_401_drops_batch_without_retry()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("e1"))
	next_status = 401
	client:flush()
	assert_equal(#requests, 1)
	-- A Mode A 401 means the static publishable key is revoked/misconfigured;
	-- replaying it would loop forever, so the batch is dropped, not retained.
	assert_equal(client.in_flight_batch, nil, "Mode A 401 must drop the batch")
	assert_equal(client:snapshot().dropped, 1)
	assert_equal(client:snapshot().failed_batches, 1)
	next_status = 202
	client:flush()
	assert_equal(#requests, 1, "Mode A 401 batch must not be retried against the same key")
	storage.reset()
end

local function test_mode_a_401_drops_pending_consent()
	reset()
	storage.reset()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	next_status = 401
	assert_true(client:set_consent(true))
	assert_equal(#requests, 1)
	-- Unlike Mode B (which retains for a fresh-token retry), a Mode A consent
	-- 401 is terminal: the receipt is dropped from the outbox rather than
	-- replayed forever against the same static key.
	assert_equal(#client.consent_outbox, 0, "Mode A 401 must drop the receipt")
	assert_equal(client:snapshot().consent_failed, 1)
	next_status = 202
	client:update(client.config.flush_interval_seconds)
	assert_equal(#requests, 1, "Mode A 401 consent must not be retried against the same key")
	storage.reset()
end

local function test_set_anonymous_id_rejected_while_events_pending_mode_b()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("queued"))
	-- With a Mode B token_provider, rotating the anon while an event is queued
	-- would bind the next minted token to the new anon while the queued payload
	-- still carries the old one — a guaranteed server-side batch rejection.
	local ok, err = client:set_anonymous_id("anon-new")
	assert_equal(ok, false)
	assert_equal(err, "events_pending")
	-- Once the queue is drained the rotation is allowed.
	next_status = 202
	assert_true(client:flush())
	assert_true(client:set_anonymous_id("anon-new"), "rotation allowed once drained")
	assert_equal(client:get_anonymous_id(), "anon-new")
	storage.reset()
end

local function test_set_anonymous_id_allowed_while_pending_mode_a()
	reset()
	storage.reset()
	seed_granted_consent()
	-- Mode A has no bind_anon enforcement, so the guard must NOT over-restrict:
	-- rotating the anon while an event is queued stays allowed.
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("queued"))
	assert_true(client:set_anonymous_id("anon-a"), "Mode A allows rotation while pending")
	assert_equal(client:get_anonymous_id(), "anon-a")
	storage.reset()
end

local function test_set_anonymous_id_remints_token_after_rotation_mode_b()
	reset()
	storage.reset()
	seed_granted_consent()
	local token_calls = 0
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_calls = token_calls + 1
			callback("token-" .. tostring(token_calls), nil, nil)
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:track("first"))
	next_status = 202
	assert_true(client:flush())
	assert_equal(token_calls, 1)
	assert_equal(requests[1].headers["Authorization"], "Bearer token-1")

	-- Queue drained: rotate the anon. The cached token-1 was minted with
	-- bind_anon = the old anon, so it must be dropped or the next publish would
	-- ship the new anon under a Bearer bound to the old one.
	assert_true(client:set_anonymous_id("anon-rotated"))
	assert_equal(client.token, nil, "rotating the anon must drop the cached Mode B token")

	assert_true(client:track("second"))
	assert_true(client:flush())
	assert_equal(token_calls, 2, "a rotated anon must force a fresh token mint")
	assert_equal(requests[2].headers["Authorization"], "Bearer token-2")
	storage.reset()
end

local function test_diagnose_tolerates_non_string_fields()
	reset()
	storage.reset()
	local client = assert(sdk.new(config_mode_a()))
	-- Server diagnostic fields come straight from the response; a malformed body
	-- with a non-string status/code must never crash the publish path.
	local ok = pcall(function()
		client:diagnose({ scope = "event", status = { weird = true }, code = false })
	end)
	assert_true(ok, "diagnose must not error on non-string status/code")
	-- Scalars are coerced; a numeric code is appended.
	client:diagnose({ scope = "event", status = "rejected", code = 422 })
	assert_equal(client:snapshot().last_event_issue, "rejected:422")
	-- A boolean status coerces to its string form.
	client:diagnose({ scope = "event", status = true })
	assert_equal(client:snapshot().last_event_issue, "true")
	storage.reset()
end

local function test_set_anonymous_id_rejected_while_token_request_in_flight()
	reset()
	storage.reset()
	local token_callback = nil
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_callback = callback -- capture, do NOT complete yet
		end,
	})))
	assert_true(client:identify("user-example"))
	-- A consent receipt triggers a Mode B token request that stays in flight
	-- (bound to the current anon).
	assert_true(client:set_consent(true))
	assert_equal(client.token_request_in_flight, true)
	-- Rotation must be rejected while that request is in flight, or its late
	-- callback would cache a JWT bound to the pre-rotation anon.
	local ok, err = client:set_anonymous_id("anon-new")
	assert_equal(ok, false)
	assert_equal(err, "events_pending")
	-- Once the token settles AND the deferred consent (old anon) is delivered,
	-- rotation is allowed. The token arriving doesn't auto-send the consent; the
	-- next dispatch does, clearing pending_consent.
	next_status = 202
	token_callback("token-1", nil, nil)
	assert_equal(client.token_request_in_flight, false)
	client:update(client.config.flush_interval_seconds)
	assert_equal(client.pending_consent, nil)
	assert_true(client:set_anonymous_id("anon-new"))
	assert_equal(client:get_anonymous_id(), "anon-new")
	storage.reset()
end

local function test_consent_denial_clears_stale_publish_deferral()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("e1"))
	-- A 429 with a long Retry-After defers the next publish and retains the batch.
	next_status = 429
	next_response_headers = { ["retry-after"] = "3600" }
	client:flush()
	assert_true(client.publish_retry_after_ms ~= nil, "429 Retry-After must set a deferral")
	assert_true(client.in_flight_batch ~= nil, "a retryable 429 retains the batch")
	-- Denying consent discards the batch; the deferral set for it must not linger
	-- and block a later granted batch for up to the Retry-After window.
	next_response_headers = nil
	assert_true(client:set_consent(false))
	assert_equal(client.in_flight_batch, nil)
	assert_equal(client.publish_retry_after_ms, nil, "consent denial must clear the stale deferral")
	assert_equal(client.publish_backoff_attempt, 0)
	storage.reset()
end

local function test_denied_in_flight_429_sets_no_stale_deferral()
	reset()
	storage.reset()
	seed_granted_consent()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		callbacks[#callbacks + 1] = callback
	end

	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("in_flight_event"))
	client:flush()
	assert_equal(client.publish_in_flight, true)
	assert_equal(#callbacks, 1)

	-- Deny consent while the publish is in flight: the batch can't be aborted
	-- mid-flight, so it stays attached until the callback completes.
	assert_true(client:set_consent(false))
	assert_true(client.in_flight_batch ~= nil)

	-- The in-flight publish now completes with a 429 + Retry-After. Because
	-- consent was denied, the batch is dropped — so NO deferral must be recorded
	-- for it (it would otherwise block a later granted batch).
	callbacks[1](nil, nil, { status = 429, headers = { ["retry-after"] = "3600" } })
	assert_equal(client.in_flight_batch, nil, "denied batch must be dropped")
	assert_equal(client.publish_retry_after_ms, nil, "a dropped denied batch must not set a deferral")
	http.request = original_request
	storage.reset()
end

local function test_set_anonymous_id_rejected_while_consent_pending_mode_b()
	reset()
	storage.reset()
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			-- Settle the request with an error: the receipt stays retained in
			-- the outbox but token_request_in_flight returns to false.
			callback(nil, nil, "no token")
		end,
	})))
	assert_true(client:set_consent(true))
	assert_equal(#client.consent_outbox, 1, "consent stays pending after a token error")
	assert_equal(client.consent_outbox[1].kind, "anon",
		"a pre-identify Mode B decision keys to the anon actor")
	assert_equal(client.token_request_in_flight, false)
	-- An ANON-KEYED consent receipt carries the OLD anon as its actor, so
	-- rotation must be blocked even though no token request is in flight —
	-- a post-rotation retry would mint for the new anon but send the old
	-- actor. (A user_verified-keyed receipt does not block: see
	-- test_rotation_allowed_with_only_parked_verified_receipts.)
	local ok, err = client:set_anonymous_id("anon-new")
	assert_equal(ok, false)
	assert_equal(err, "events_pending")
	storage.reset()
end

-- Receipts are an audit trail: EVERY explicit decision delivers exactly one
-- receipt, serially and strictly in decision order — one receipt in flight at
-- a time, so a grant made right after a denial can never settle on the server
-- as deny-after-grant, and a Mode B 401 on the older receipt retries IT first
-- (with a fresh token) before the newer decision goes out.
local function test_consent_receipts_deliver_serially_in_decision_order()
	reset()
	storage.reset()
	local original_request = http.request
	local callbacks = {}
	local token_calls = 0
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		callbacks[#callbacks + 1] = callback
	end

	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_calls = token_calls + 1
			callback("token-" .. tostring(token_calls), nil, nil)
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	-- Serial delivery: the denied receipt is in flight, the granted receipt
	-- queues behind it instead of dispatching concurrently.
	assert_equal(#requests, 1, "one receipt in flight at a time")
	assert_contains(requests[1].body, '"categories":{"analytics":false}')
	assert_equal(#client.consent_outbox, 2)

	-- the in-flight (older, denied) receipt comes back unauthorized: the
	-- token is invalidated, the receipt stays at the HEAD of the outbox
	callbacks[1](nil, nil, { status = 401, response = "" })
	assert_equal(client.token, nil)
	assert_equal(#client.consent_outbox, 2, "a Mode B 401 must not lose the receipt")

	-- the next dispatch point re-mints and retries the denied receipt FIRST;
	-- its ack then chains the granted receipt in the same dispatch pass
	client:update(client.config.flush_interval_seconds)
	assert_equal(#requests, 2)
	assert_equal(requests[2].headers["Authorization"], "Bearer token-2")
	assert_contains(requests[2].body, '"categories":{"analytics":false}')
	callbacks[2](nil, nil, { status = 202, response = "" })
	assert_equal(#requests, 3, "the ack must chain the next retained receipt")
	assert_contains(requests[3].body, '"categories":{"analytics":true}')
	callbacks[3](nil, nil, { status = 202, response = "" })
	assert_equal(#client.consent_outbox, 0)
	assert_equal(client:snapshot().consent_recorded, 2)

	client:update(client.config.flush_interval_seconds)
	assert_equal(#requests, 3, "an empty outbox must not replay anything")
	http.request = original_request
	storage.reset()
end

-- On a host WITHOUT a durable save-file backend the outbox cannot outlive the
-- process, so the old contract holds: shutdown() refuses to tear down while a
-- receipt is still awaiting a token, and the host retries once it lands.
local function test_shutdown_waits_for_deferred_consent()
	reset()
	storage.reset()
	local token_callback = nil
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_callback = callback
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:set_consent(true))
	assert_equal(#client.consent_outbox, 1)
	assert_equal(#requests, 0)

	-- no queued events, but the deferred decision must keep the client
	-- alive instead of being dropped at teardown
	local ok, err = client:shutdown("app_final")
	assert_equal(ok, false)
	assert_equal(err, "consent_pending")
	assert_equal(client.initialized, true)

	token_callback("late-token", nil, nil)
	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)
	assert_equal(#client.consent_outbox, 0)
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_equal(requests[1].headers["Authorization"], "Bearer late-token")
	assert_contains(requests[1].body, '"categories":{"analytics":true}')
	assert_equal(client:snapshot().consent_recorded, 1)
	storage.reset()
end

local function test_set_consent_reports_persist_failure()
	reset()
	storage.reset()
	sys.get_save_file = function(application_id, file_name)
		return application_id .. "/" .. file_name
	end
	sys.save = function()
		return false
	end
	sys.load = function()
		return nil
	end

	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "spool_purge_failed", "purge outranks identity when every save fails")
	assert_equal(client:snapshot().consent_persist_failed, 1)
	assert_equal(client:snapshot().last_consent_error, "consent_persist_failed")

	-- the decision still applies in memory and still reaches the wire
	assert_equal(client.consent_state, "denied")
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[1].body, '"categories":{"analytics":false}')
	local track_ok, track_err = client:track("denied_event")
	assert_equal(track_ok, false)
	assert_equal(track_err, "consent_denied")

	sys.get_save_file = nil
	sys.save = nil
	sys.load = nil
	storage.reset()
end

local function test_storage_namespace_varies_with_app_config()
	reset()
	storage.reset()
	local first = assert(sdk.new(config()))
	local other = assert(sdk.new(config({ app_key = "app-other" })))
	assert_not_equal(other.anonymous_id, first.anonymous_id, "different apps must not share an anonymous id")
	local sibling = assert(sdk.restart(first, config()))
	assert_equal(sibling.anonymous_id, first.anonymous_id)

	first = sibling
	-- consent must not bleed across apps either
	assert_true(first:set_consent(false))
	local denied_follower = assert(sdk.restart(first, config()))
	assert_equal(denied_follower.consent_state, "denied")
	local other_follower = assert(sdk.restart(other, config({ app_key = "app-other" })))
	assert_equal(other_follower.consent_state, "unknown", "another app must not inherit the denial")
	storage.reset()
end

local function test_storage_uses_app_scoped_save_file()
	reset()
	storage.reset()
	local namespaces = {}
	local paths = {}
	local stores = {}
	sys.get_save_file = function(application_id, file_name)
		namespaces[#namespaces + 1] = application_id
		local path = application_id .. "/" .. file_name
		paths[#paths + 1] = path
		return path
	end
	sys.save = function(path, record)
		stores[path] = record
		return true
	end
	sys.load = function(path)
		return stores[path]
	end

	local client = assert(sdk.new(config()))
	storage.load(private_config()) -- observe the selected durable path
	local record = stores[paths[#paths]]
	assert_equal(type(record), "table", "identity must persist under the app-scoped namespace")
	assert_equal(record.anonymous_id, client.anonymous_id)

	local other = assert(sdk.new(config({ app_key = "app-other" })))
	storage.load(private_config({ app_id = "app-other" }))
	local other_record = stores[paths[#paths]]
	assert_equal(type(other_record), "table")
	assert_equal(other_record.anonymous_id, other.anonymous_id)
	assert_not_equal(other.anonymous_id, client.anonymous_id)

	-- a sibling with the same config reloads the persisted identity
	local sibling = assert(sdk.restart(client, config()))
	assert_equal(sibling.anonymous_id, client.anonymous_id)

	-- scope segments are encoded before reaching sys.get_save_file
	assert(sdk.new(config({ workspace_key = "ws/../evil", app_key = "app one" })))
	storage.load({ workspace_id = "ws/../evil", app_id = "app one" })
	assert_equal(type(stores[paths[#paths]]), "table")
	for _, application_id in ipairs(namespaces) do
		assert_equal(application_id:find("/", 1, true), nil, "namespace must not contain path separators")
		assert_equal(application_id:find("..", 1, true), nil, "namespace must not contain dot-dot")
	end

	sys.get_save_file = nil
	sys.save = nil
	sys.load = nil
	storage.reset()
end

local function test_shutdown_completes_when_consent_denied()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	assert_true(client:flush())
	assert_true(client:set_consent(false))
	assert_equal(client.session_active, false, "denial itself tears the session down")

	-- a denied user must still be able to tear the client down; the
	-- session_end event is suppressed, not transmitted
	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)
	assert_equal(client.session_active, false)
	for _, request in ipairs(requests) do
		assert_not_contains(request.body, '"event_name":"app.session_ended"')
	end

	local ok, err = client:track("after_shutdown")
	assert_equal(ok, false)
	assert_equal(err, "shutdown")
	storage.reset()
end

local function test_async_token_provider_retains_queued_events()
	reset()
	seed_granted_consent()
	local token_callback = nil
	local token_requests = 0
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_requests = token_requests + 1
			token_callback = callback
		end,
	})))
	client:identify("user-example")
	assert_true(client:track("async_token_event"))

	assert_equal(client:flush(), false)
	assert_equal(token_requests, 1)
	assert_equal(client.token_request_in_flight, true)
	assert_equal(#client.queue.items, 1)
	assert_equal(#requests, 0)

	token_callback("async-token", nil, nil)
	assert_equal(client.token_request_in_flight, false)
	assert_equal(client.token, "async-token")

	assert_true(client:flush())
	assert_equal(#client.queue.items, 0)
	assert_equal(#requests, 1)
	assert_equal(requests[1].headers["Authorization"], "Bearer async-token")
	assert_contains(requests[1].body, '"event_name":"async_token_event"')
end

local function test_unauthorized_invalidates_token_and_retains_batch()
	reset()
	seed_granted_consent()
	next_status = 401
	local client = assert(sdk.new(config()))
	client:identify("user-example")
	client:track("app.screen_view", { screen_name = "menu" })
	assert_equal(client:flush(), false)
	assert_equal(client.token, nil)
	assert_equal(client:snapshot().failed_batches, 1)
	assert_equal(#client.in_flight_batch, 1)
	local failed_body = requests[1].body

	next_status = 202
	assert_true(client:flush())
	assert_equal(client.in_flight_batch, nil)
	assert_equal(#requests, 2)
	assert_equal(requests[2].body, failed_body)
	assert_contains(requests[2].body, '"event_name":"app.screen_view"')
end

local function assert_retryable_status_retains_batch(status)
	reset()
	next_status = status
	local client = assert(sdk.new(config()))
	client:identify("user-example")
	assert_true(client:track("retryable_event"))

	assert_equal(client:flush(), false)
	assert_equal(#requests, 1)
	assert_equal(#client.queue.items, 0)
	assert_equal(#client.in_flight_batch, 1)
	assert_equal(client:snapshot().failed_batches, 1)
	local failed_body = requests[1].body

	next_status = 202
	assert_true(client:flush())
	assert_equal(client.in_flight_batch, nil)
	assert_equal(#requests, 2)
	assert_equal(requests[2].body, failed_body)
	assert_contains(requests[2].body, '"event_name":"retryable_event"')
end

local function test_retryable_failures_retain_batch()
	assert_retryable_status_retains_batch(500)
	assert_retryable_status_retains_batch(429)
	assert_retryable_status_retains_batch(0)
end

local function test_non_retryable_failure_drops_batch()
	reset()
	seed_granted_consent()
	next_status = 400
	local client = assert(sdk.new(config()))
	client:identify("user-example")
	assert_true(client:track("validation_error_event"))

	assert_equal(client:flush(), false)
	assert_equal(client.in_flight_batch, nil)
	assert_equal(#client.queue.items, 0)
	assert_equal(client:snapshot().failed_batches, 1)
	assert_equal(client:snapshot().dropped, 1)

	next_status = 202
	assert_true(client:flush())
	assert_equal(#requests, 1)
end

local function test_token_expiry_refresh()
	reset()
	seed_granted_consent()
	local token_calls = 0
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			token_calls = token_calls + 1
			callback("client-token-" .. tostring(token_calls), math.floor(socket.now * 1000) + 1000, nil)
		end,
	})))
	client:identify("user-example")
	client:track("first_event")
	assert_true(client:flush())
	client:track("second_event")
	assert_true(client:flush())
	assert_equal(token_calls, 2)
	assert_equal(requests[1].headers["Authorization"], "Bearer client-token-1")
	assert_equal(requests[2].headers["Authorization"], "Bearer client-token-2")
end

local function test_token_provider_rejects_non_numeric_expiry()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			callback("client-token-placeholder", "not-a-number", nil)
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:track("invalid_expiry_token_event"))

	assert_equal(client:flush(), false)
	assert_equal(client.token, nil)
	assert_equal(client.token_expires_at_ms, nil)
	assert_equal(client.token_request_in_flight, false)
	assert_equal(client:snapshot().last_error, "token_unavailable")
	assert_equal(#requests, 0)
end

local function test_update_honors_flush_interval()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 0.5 })))
	client:identify("user-example")
	assert_true(client:session_start())
	client:update(0)
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"app.session_started"')
	assert_not_contains(requests[1].body, '"event_name":"perf_summary"')
	assert_true(client:track("second_action"))
	client:update(0.25)
	assert_equal(#requests, 1)
	client:update(0.25)
	assert_equal(#requests, 2)
	assert_contains(requests[2].body, '"event_name":"second_action"')
end

local function test_perf_and_ping_samples_are_bounded()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	for _ = 1, sampling.max_perf_samples + 50 do
		client:update(0.016)
		client:observe_ping_ms(42)
	end
	if #client.perf.frames > sampling.max_perf_samples then
		error("perf samples exceeded cap", 2)
	end
	if #client.network.pings > sampling.max_ping_samples then
		error("ping samples exceeded cap", 2)
	end
end

local function test_perf_and_network_summaries()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ transport = "websocket" })))
	client:identify("user-example")
	client:session_start()
	client:update(0.016)
	client:update(0.020)
	client:observe_ping_ms(42)
	client:observe_ping_ms(80)
	client:observe_disconnect("websocket_disconnected_with_extra_details")
	assert_true(client:flush())
	local body = requests[#requests].body
	assert_contains(body, '"event_name":"perf_summary"')
	assert_contains(body, '"avg_fps":')
	assert_contains(body, '"frames_sampled":2')
	assert_contains(body, '"event_name":"network_summary"')
	assert_contains(body, '"avg_ping_ms":61')
	assert_contains(body, '"disconnect_count":1')
	assert_contains(body, '"transport":"websocket"')
end

local function test_shutdown_emits_session_end()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	client:identify("user-example")
	client:session_start()
	assert_true(client:shutdown("app_final"))
	assert_contains(requests[1].body, '"event_name":"app.session_ended"')
	assert_equal(client.initialized, false)
end

local function test_session_end_queue_full_keeps_session_active()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ buffer_size = 1 })))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	local session_id = client.session_id

	local ok, err = client:session_end("queue_full")
	assert_equal(ok, false)
	assert_equal(err, "queue_full")
	assert_equal(client.session_active, true)
	assert_equal(client.session_id, session_id)
end

local function test_shutdown_queue_full_completes_after_final_flush()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ buffer_size = 1 })))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())

	-- The full queue rejects session_end's event first, but shutdown's own
	-- final flush is exactly what frees the room: the session end is
	-- retried and delivered, and teardown completes in ONE call — a full
	-- queue must not wedge the exit path behind a manual flush.
	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)
	assert_equal(client.session_active, false)
	local seen_session_end = false
	for i = 1, #requests do
		if requests[i].body
			and requests[i].body:find('"event_name":"app.session_ended"', 1, true) then
			seen_session_end = true
		end
	end
	assert_true(seen_session_end,
		"the deferred session end must ride a shutdown batch")
end

local function test_flush_and_shutdown_wait_for_async_publish()
	reset()
	seed_granted_consent()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		callbacks[#callbacks + 1] = callback
	end

	-- spool_enabled=false: this test exercises the in-process wait contract
	-- (shutdown must not finalize while a publish is still in flight).
	local client = assert(sdk.new(config({ spool_enabled = false })))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	local ok, err = client:flush()
	assert_equal(ok, false)
	assert_equal(err, "pending")
	assert_equal(client.publish_in_flight, true)
	assert_equal(#callbacks, 1)

	assert_true(client:track("queued_while_publish_pending"))
	ok, err = client:shutdown("app_final")
	assert_equal(ok, false)
	assert_equal(err, "pending")
	assert_equal(client.initialized, true)
	assert_equal(#client.queue.items, 2)
	assert_contains(client.queue.items[2].event_name, "app.session_ended")

	callbacks[1](nil, nil, { status = 202, response = '{"accepted":1}' })
	assert_equal(client.publish_in_flight, false)

	ok, err = client:flush()
	assert_equal(ok, false)
	assert_equal(err, "pending")
	assert_equal(#callbacks, 2)
	callbacks[2](nil, nil, { status = 202, response = '{"accepted":2}' })

	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)
	http.request = original_request
end

local function test_singleton_shutdown_tears_down_at_the_deadline_after_retryable_failure()
	reset()
	seed_granted_consent()
	next_status = 500
	-- spool_enabled=false: the remnant of a retryable final-flush failure
	-- cannot be kept, and the close still ends at its deadline.
	local ok, err = sdk.init(config({ spool_enabled = false }))
	assert_true(ok, err)
	assert_true(sdk.identify("user-example"))
	assert_true(sdk.session_start())
	local answer
	local ticking = socket.gettime
	socket.gettime = function() return socket.now end
	assert_true(sdk.shutdown(1, function(done, code) answer = { done, code } end))
	assert_equal(answer, nil, "the close waits for its deadline")
	local snapshot, snapshot_err = sdk.snapshot()
	assert_true(type(snapshot) == "table", snapshot_err)
	socket.now = socket.now + 1
	sdk.update(0)
	socket.gettime = ticking
	assert_true(answer ~= nil, "the deadline ends the close")
	assert_equal(answer[1], false)
	assert_equal(answer[2], "spool_persist_failed")
	local missing, missing_err = sdk.snapshot()
	assert_equal(missing, false)
	assert_equal(missing_err, "not_initialized")
end

local function test_singleton_guard()
	reset()
	seed_granted_consent()
	local calls = {
		{ "identify", function()
			return sdk.identify("user-example")
		end },
		{ "set_anonymous_id", function()
			return sdk.set_anonymous_id("anonymous-example")
		end },
		{ "set_consent", function()
			return sdk.set_consent(true)
		end },
		{ "session_start", function()
			return sdk.session_start()
		end },
		{ "screen_view", function()
			return sdk.screen_view("menu")
		end },
		{ "track", function()
			return sdk.track("event")
		end },
		{ "update", function()
			return sdk.update(0.016)
		end },
		{ "observe_ping_ms", function()
			return sdk.observe_ping_ms(42)
		end },
		{ "observe_disconnect", function()
			return sdk.observe_disconnect("offline")
		end },
		{ "flush", function()
			return sdk.flush()
		end },
		{ "persist", function()
			return sdk.persist()
		end },
		{ "shutdown", function()
			return sdk.shutdown()
		end },
		{ "snapshot", function()
			return sdk.snapshot()
		end },
	}
	for _, entry in ipairs(calls) do
		assert_not_initialized("pre-init " .. entry[1], entry[2])
	end

	local ok, err = sdk.init(config())
	assert_true(ok, err)
	assert_true(sdk.identify("user-example"))
	assert_true(sdk.track("singleton_event"))
	assert_true(sdk.shutdown())

	for _, entry in ipairs(calls) do
		assert_not_initialized("post-shutdown " .. entry[1], entry[2])
	end
end

-- A 202 body carries a per-event events[] array; non-accepted outcomes
-- (observed / rejected / duplicate / suppressed_no_consent) must be surfaced
-- through the diagnostics hook and the snapshot, not silently counted as
-- accepted.
local function test_batch_response_surfaces_per_event_outcomes()
	reset()
	storage.reset()
	seed_granted_consent()
	local issues = {}
	local client = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_true(client:identify("user-example"))
	for i = 1, 4 do
		assert_true(client:track("event_" .. tostring(i)))
	end

	next_response_body = '{"accepted":1,"rejected":1,"duplicates":1,"events":['
		.. '{"event_id":"e1","status":"accepted"},'
		.. '{"event_id":"e2","status":"observed","code":"event_not_registered"},'
		.. '{"event_id":"e3","status":"rejected","code":"blocked_event","message":"blocked"},'
		.. '{"event_id":"e4","status":"duplicate","code":"duplicate_event_id"}'
		.. ']}'
	assert_true(client:flush())

	local snapshot = client:snapshot()
	assert_equal(snapshot.accepted, 1, "aggregate accepted is kept from the body")
	assert_equal(snapshot.rejected, 1)
	assert_equal(snapshot.duplicates, 1)
	assert_equal(snapshot.observed, 1)

	-- three non-accepted per-event outcomes must reach the diagnostics hook
	assert_equal(#issues, 3)
	local by_status = {}
	for _, issue in ipairs(issues) do
		by_status[issue.status] = issue
	end
	assert_true(by_status.observed ~= nil)
	assert_equal(by_status.observed.event_id, "e2")
	assert_equal(by_status.observed.code, "event_not_registered")
	assert_true(by_status.rejected ~= nil)
	assert_equal(by_status.rejected.code, "blocked_event")
	assert_true(by_status.duplicate ~= nil)
	assert_equal(by_status.duplicate.code, "duplicate_event_id")
	storage.reset()
end

-- A suppressed_no_consent per-event status surfaces distinctly.
local function test_batch_response_surfaces_suppressed_no_consent()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("suppressed_event"))

	next_response_body = '{"accepted":0,"rejected":1,"duplicates":0,"events":['
		.. '{"event_id":"e1","status":"suppressed_no_consent","code":"suppressed_no_consent"}'
		.. ']}'
	assert_true(client:flush())

	local snapshot = client:snapshot()
	assert_equal(snapshot.accepted, 0)
	assert_equal(snapshot.suppressed, 1)
	assert_equal(snapshot.last_event_issue, "suppressed_no_consent:suppressed_no_consent")
	storage.reset()
end

-- A 202 with no parseable events[] must not regress the accepted count.
local function test_batch_response_without_events_array_keeps_accepted()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("only_aggregate"))

	next_response_body = '{"accepted":1,"rejected":0,"duplicates":0}'
	assert_true(client:flush())
	assert_equal(client:snapshot().accepted, 1)
	storage.reset()
end

-- A 429 Retry-After (whole seconds) defers the next publish attempt at
-- least that long; the batch is retained, not dropped or re-sent immediately.
local function test_retry_after_defers_next_publish()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 429
	next_response_headers = { ["retry-after"] = "120" }
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("rate_limited_event"))

	assert_equal(client:flush(), false)
	assert_equal(#requests, 1)
	assert_equal(#client.in_flight_batch, 1, "the rate-limited batch is retained")
	assert_true(client.publish_retry_after_ms ~= nil, "a retry-after deadline is set")
	assert_true(client:publish_deferred(), "publishing is deferred until the deadline")

	-- a flush during the deferral window must NOT re-send the batch
	next_status = 202
	next_response_headers = nil
	assert_equal(client:flush(), false)
	assert_equal(#requests, 1, "no publish during the retry-after window")

	-- once the deadline passes the batch is republished
	client.publish_retry_after_ms = nil
	assert_true(client:flush())
	assert_equal(#requests, 2)
	assert_equal(client.in_flight_batch, nil)
	storage.reset()
end

-- A 5xx Retry-After is honored exactly like the 429 one. The server's
-- strict-consent mode-unknown lane answers a whole-batch 503 with
-- `Retry-After: 5`; the transport must pass the parsed header through so the
-- deferral paces recovery on the server's hint instead of falling back to the
-- client's own jittered backoff.
local function test_503_retry_after_defers_next_publish()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 503
	next_response_headers = { ["retry-after"] = "5" }
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("consent_outage_event"))

	assert_equal(client:flush(), false)
	assert_equal(#requests, 1)
	assert_equal(#client.in_flight_batch, 1, "the 503 batch is retained")
	assert_true(client.publish_retry_after_ms ~= nil, "a 503 Retry-After sets a deferral")
	assert_true(client:publish_deferred(), "publishing is deferred until the deadline")
	assert_equal(client.publish_backoff_attempt, 0, "the server hint is used instead of jittered backoff")
	assert_true(client.spool_retry_after_ms ~= nil, "the server-requested deadline reaches the spool record")

	-- a flush during the deferral window must NOT re-send the batch
	next_status = 202
	next_response_headers = nil
	assert_equal(client:flush(), false)
	assert_equal(#requests, 1, "no publish during the retry-after window")

	-- once the deadline passes the batch is republished
	client.publish_retry_after_ms = nil
	assert_true(client:flush())
	assert_equal(#requests, 2)
	assert_equal(client.in_flight_batch, nil)
	storage.reset()
end

-- Within one
-- flush cycle the consent-receipt outbox is handed to the transport BEFORE the
-- event batch, so a retained grant receipt is on the wire ahead of the first
-- post-grant events. Sequencing only — the batch must not wait on the
-- receipt's acknowledgment.
local function test_flush_sends_consent_receipt_before_event_batch()
	reset()
	storage.reset()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	-- The initial receipt dispatch fails retryably, so the receipt stays
	-- retained at the outbox head while the local grant opens the pipeline.
	next_status = 500
	client:set_consent(true)
	assert_equal(#requests, 1)
	assert_true(requests[1].url:find("/v1/consent", 1, true) ~= nil, "the grant posts a receipt")
	assert_true(client:track("post_grant_event"))

	-- One flush drives both planes: the retained receipt re-sends first, the
	-- event batch second — and the batch is dispatched in the SAME cycle (no
	-- ack-gating deferral to a later flush).
	--
	-- The clock advance is the pacing change's, and it is a real behaviour change rather
	-- than test scaffolding. The receipt's FIRST failure now arms its own
	-- retry window where it armed none, and an undispatched grant holds the
	-- event legs by design (ordering, not pacing — see
	-- try_send_consent_outbox). So a post-grant event is held for that
	-- window. That is the trade this makes deliberately: one second, against
	-- the fifteen it would be if the receipt's retry still rode the flush
	-- tick.
	next_status = 202
	socket.now = socket.now + 2
	assert_true(client:flush())
	assert_equal(#requests, 3)
	assert_true(requests[2].url:find("/v1/consent", 1, true) ~= nil, "the retained receipt is dispatched first")
	assert_true(requests[3].url:find("/v1/events:batch", 1, true) ~= nil, "the event batch follows in the same cycle")
	storage.reset()
end

-- An undispatched GRANT receipt holds the event-batch leg
-- of flush — a grant parked in a server Retry-After window (or the client's
-- own jittered backoff) has not been handed to the transport, so a batch
-- published meanwhile would overtake it and reach a strict-enforce workspace
-- with no consent row to admit it.
local function test_grant_receipt_retry_after_defers_event_publish()
	reset()
	storage.reset()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	next_status = 503
	next_response_headers = { ["retry-after"] = "30" }
	client:set_consent(true)
	assert_equal(#requests, 1)
	assert_true(client:consent_send_deferred(), "the consent plane honors the 5xx Retry-After")
	assert_true(client:track("post_grant_event"))

	-- The batch leg is held while the grant receipt sits in the window.
	next_status = 202
	next_response_headers = nil
	local flushed, reason = client:flush()
	assert_equal(flushed, false)
	assert_equal(reason, "consent_receipt_pending")
	assert_equal(#requests, 1, "no event publish while the grant awaits dispatch")

	-- Once the window passes, ONE flush cycle sends receipt then batch.
	client.consent_retry_after_ms = nil
	assert_true(client:flush())
	assert_equal(#requests, 3)
	assert_true(requests[2].url:find("/v1/consent", 1, true) ~= nil, "the retained receipt goes first")
	assert_true(requests[3].url:find("/v1/events:batch", 1, true) ~= nil, "the batch follows in the same cycle")

	-- The rule is dispatch-based, not window-based: a grant parked by the
	-- client's own jittered backoff is equally undispatched, so it holds
	-- events just the same.
	reset()
	storage.reset()
	local scoped = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(scoped:identify("user-example"))
	next_status = 500
	scoped:set_consent(true) -- first failure: receipt retained
	assert_equal(#requests, 1)
	assert_true(scoped:track("backoff_scoped_event"))
	scoped:defer_consent_backoff()
	scoped:defer_consent_backoff()
	assert_true(scoped:consent_send_deferred(), "a jittered receipt window is open")
	next_status = 202
	local scoped_flushed, scoped_reason = scoped:flush()
	assert_equal(scoped_flushed, false)
	assert_equal(scoped_reason, "consent_receipt_pending")
	assert_equal(#requests, 1, "events must not overtake a backoff-parked grant either")
	storage.reset()
end

-- Gate scoping: a grant queued BEHIND a server-deferred head receipt still
-- holds events — the serial outbox cannot deliver the grant until the head's
-- window elapses, so post-grant events would overtake it on a strict-enforce
-- workspace.
local function test_grant_behind_deferred_head_receipt_holds_events()
	reset()
	storage.reset()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	-- The deny receipt fails retryably with a server hint: head deferred.
	next_status = 503
	next_response_headers = { ["retry-after"] = "30" }
	client:set_consent(false)
	assert_equal(#requests, 1)
	assert_true(client:consent_send_deferred(), "the head receipt is parked in the server window")
	-- The user grants during the window: the grant queues behind the head.
	client:set_consent(true)
	assert_equal(#requests, 1, "the serial outbox cannot deliver the grant yet")
	assert_true(client:track("post_grant_event"))

	next_status = 202
	next_response_headers = nil
	local flushed, reason = client:flush()
	assert_equal(flushed, false)
	assert_equal(reason, "consent_receipt_pending")
	assert_equal(#requests, 1, "no event publish while the grant waits behind the deferred head")

	-- After the window: deny, then grant, then the batch — in order.
	client.consent_retry_after_ms = nil
	assert_true(client:flush())
	assert_equal(#requests, 4)
	assert_true(requests[2].url:find("/v1/consent", 1, true) ~= nil, "the deny receipt goes first")
	assert_true(requests[3].url:find("/v1/consent", 1, true) ~= nil, "the grant receipt follows")
	assert_true(requests[4].url:find("/v1/events:batch", 1, true) ~= nil, "the batch goes last")
	storage.reset()
end

-- The real Defold http.request is
-- asynchronous, so a flush after the head's window elapses only STARTS the
-- head receipt — a grant queued behind it is still undispatched, and the
-- batch must stay held until the chained drain hands the grant itself to the
-- transport. Release is on DISPATCH, not acknowledgment: once the grant is
-- in flight the batch follows with the grant's response still pending.
local function test_grant_behind_head_holds_events_until_dispatched()
	reset()
	storage.reset()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		callbacks[#callbacks + 1] = callback
	end
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	-- The deny receipt dispatches, then fails with a Retry-After: head parked.
	client:set_consent(false)
	assert_equal(#requests, 1)
	callbacks[1](nil, nil, { status = 503, headers = { ["retry-after"] = "30" } })
	-- The user grants during the window; the grant queues behind the head.
	client:set_consent(true)
	assert_equal(#requests, 1)
	assert_true(client:track("post_grant_event"))

	-- The window elapses. This flush only STARTS the head receipt (async);
	-- the grant behind it is still undispatched, so the batch stays held
	-- even though the deferral window is over.
	client.consent_retry_after_ms = nil
	local flushed, reason = client:flush()
	assert_equal(flushed, false)
	assert_equal(reason, "consent_receipt_pending")
	assert_equal(#requests, 2, "only the head receipt was dispatched")
	assert_true(requests[2].url:find("/v1/consent", 1, true) ~= nil)

	-- The head succeeds; the chained drain hands the GRANT to the transport.
	callbacks[2](nil, nil, { status = 202, response = "{}" })
	assert_equal(#requests, 3, "the chained drain dispatches the grant")
	assert_true(requests[3].url:find("/v1/consent", 1, true) ~= nil)
	assert_contains(requests[3].body, '"analytics":true')

	-- The grant is in flight (unacknowledged): the batch may follow it now —
	-- sequencing, not ack-gating.
	local publish_flushed, publish_reason = client:flush()
	assert_equal(publish_flushed, false)
	assert_equal(publish_reason, "pending")
	assert_equal(#requests, 4)
	assert_true(requests[4].url:find("/v1/events:batch", 1, true) ~= nil, "the batch follows the dispatched grant")
	callbacks[3](nil, nil, { status = 202, response = "{}" })
	callbacks[4](nil, nil, { status = 202, response = '{"accepted":1}' })
	http.request = original_request
	storage.reset()
end


-- A successful publish clears any active backpressure deferral. A
-- deferral whose deadline has already elapsed does not block the publish.
local function test_successful_publish_clears_deferral()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	client.publish_retry_after_ms = 1 -- a deadline in the distant past
	client.publish_backoff_attempt = 3
	assert_true(not client:publish_deferred(), "an elapsed deadline does not defer")
	assert_true(client:track("recovered_event"))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_equal(client.publish_retry_after_ms, nil)
	assert_equal(client.publish_backoff_attempt, 0)
	storage.reset()
end

-- Transient failures with no Retry-After header back off on the
-- CLIENT'S OWN clock, first failure included.
local function test_backoff_on_sustained_transient_failures()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("transient_event"))

	-- First transient failure: defers on the retry clock. It used to defer
	-- NOTHING and retry "on the next flush", which sounded immediate only
	-- because the flush interval was one second — at fifteen the same code
	-- path is a fifteen-second stall, and this test would still have passed.
	-- The deadline is asserted here so the schedule is what decides.
	assert_equal(client:flush(), false)
	assert_equal(client.publish_backoff_attempt, 1)
	assert_true(client:publish_deferred(), "the first failure defers on the retry clock")

	-- An EXPLICIT flush is not bound by the client's own backoff (only by a
	-- server-sent Retry-After), so the caller's retry goes out and advances
	-- the streak.
	assert_equal(client:flush(), false)
	assert_equal(client.publish_backoff_attempt, 2)
	assert_true(client:publish_deferred(), "sustained failure backs off")

	-- recovery clears the backoff
	client.publish_retry_after_ms = nil
	next_status = 202
	assert_true(client:flush())
	assert_equal(client.publish_backoff_attempt, 0)
	storage.reset()
end

-- The retained batch's retry is driven by the RETRY clock, through a wake
-- in update(), not by the flush cadence.
--
-- This client has no timer of its own — update(dt) is the only thing that
-- publishes — so before this an armed deadline never actually decided when a
-- retry happened; the next flush tick did, and the deadline merely had to be
-- earlier than it. The flush interval here is 9999s and the tick is driven
-- with dt = 0, so the cadence branch CANNOT fire: anything that goes out is
-- the wake's doing.
local function test_retry_wake_republishes_without_a_flush_tick()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("woken_event"))

	assert_equal(client:flush(), false)
	assert_equal(#requests, 1)
	assert_equal(#client.in_flight_batch, 1, "the batch is retained")
	assert_true(client:publish_deferred(), "the first failure arms the retry clock")

	-- Inside the window: the wake must NOT fire.
	next_status = 202
	client:update(0)
	assert_equal(#requests, 1, "an open window holds the retry")

	-- Past it: the wake republishes, with no flush tick anywhere in sight.
	socket.now = socket.now + 2
	client:update(0)
	assert_equal(#requests, 2, "the elapsed deadline is picked up by the retry wake")
	assert_equal(client.in_flight_batch, nil)

	-- SAME test function, second subject: WHOSE deadline it is decides
	-- whether an explicit flush honours it. Folded in here rather than split
	-- out because this file is at Lua's 200-local ceiling for the main chunk.
	reset()
	storage.reset()
	seed_granted_consent()

	-- Client-side backoff: an explicit flush goes out.
	next_status = 500
	local mine = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(mine:identify("user-example"))
	assert_true(mine:track("client_backoff_event"))
	assert_equal(mine:flush(), false)
	assert_true(mine:publish_deferred(), "the client armed its own window")
	assert_equal(mine:publish_server_deferred(), false, "nobody but us asked for this wait")
	next_status = 202
	assert_true(mine:flush(), "an explicit flush is not bound by our own backoff")
	assert_equal(#requests, 2)

	-- Server-sent Retry-After: an explicit flush waits.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 429
	next_response_headers = { ["retry-after"] = "120" }
	local theirs = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(theirs:identify("user-example"))
	assert_true(theirs:track("server_hinted_event"))
	assert_equal(theirs:flush(), false)
	assert_true(theirs:publish_deferred(), "the server armed the window")
	assert_true(theirs:publish_server_deferred(), "the server asked for this wait")
	next_status = 202
	next_response_headers = nil
	assert_equal(theirs:flush(), false, "the server's instruction binds an explicit flush too")
	assert_equal(#requests, 1, "no publish inside a server-sent window")

	-- THIRD subject, same function and the same ceiling reason: a mint that
	-- settles BADLY must re-arm the retained work, paced.
	--
	-- The update() that starts the mint spends the retained 401 batch's
	-- one-shot nudge, and that batch has no deadline and has left the queue.
	-- So a provider that errors leaves it with no wake at all until the flush
	-- interval — fifteen seconds, on a credential failure. And the arm has to
	-- be the BACKOFF, not another nudge: a failing provider fails repeatedly,
	-- and a bare nudge mints again every frame.
	reset()
	storage.reset()
	seed_granted_consent()
	local mint_calls = 0
	local settle = nil
	local minted = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			mint_calls = mint_calls + 1
			if mint_calls == 1 then
				-- The first mint succeeds SYNCHRONOUSLY so a batch can be
				-- published and 401'd, which is what retains it.
				callback("token-1", nil, nil)
			else
				-- The RE-mint is asynchronous and will fail. Asynchronous is
				-- the only shape that shows the defect: a synchronous callback
				-- runs while its caller is on its way to publish anyway.
				settle = callback
			end
		end,
	})))
	assert_true(minted:identify("user-example"))
	assert_true(minted:track("mint_failure_event"))

	next_status = 401
	assert_equal(minted:flush(), false)
	assert_true(minted.in_flight_batch ~= nil and #minted.in_flight_batch > 0,
		"a Mode B 401 retains the batch for a fresh token")
	assert_equal(minted:publish_deferred(), false,
		"the 401 deliberately arms nothing so a fresh token can be tried at once")

	-- The tick that starts the re-mint spends the batch's one-shot nudge.
	minted:update(0)
	assert_true(settle ~= nil, "the retry asked the provider for a fresh token")
	local deliver = settle
	settle = nil
	local mints_at_settle = mint_calls
	deliver(nil, nil, "provider unavailable")

	assert_equal(minted:snapshot().last_error, "token_unavailable")
	assert_true(minted:publish_deferred(),
		"a failed settlement must arm the retained batch rather than leave it wakeless")

	-- Paced, not per-frame: inside the window nothing mints again.
	minted:update(0)
	minted:update(0)
	assert_equal(mint_calls, mints_at_settle,
		"a failing provider must not be re-minted on every frame")

	-- FOURTH subject: the plane the third one could not see.
	--
	-- A mint is started for EITHER plane, and a user_verified receipt's
	-- dispatch is one of the callers — it needs the token to vouch for the
	-- actor. But the failed settlement armed the backoff only behind
	-- has_retained_publish_work(), which counts event batches and spool
	-- chunks. With no event work in flight the mint was the receipt's alone,
	-- so a failing provider armed NOTHING: consent_retry_after_ms stayed nil,
	-- consent_retry_due() cannot fire without it, and the receipt waited out
	-- the whole flush interval — fifteen seconds under the new default, on
	-- the one plane whose timing must never inherit the batching cadence.
	reset()
	storage.reset()
	local consent_mints = 0
	local consent_settle = nil
	local receipt_only = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			consent_mints = consent_mints + 1
			consent_settle = callback
		end,
	})))
	-- identify() + a token_provider is what makes the receipt user_verified,
	-- and that kind is carried by the minted token alone.
	assert_true(receipt_only:identify("user-example"))
	assert_true(receipt_only:set_consent(true))
	receipt_only:flush()

	assert_true(consent_settle ~= nil, "the receipt's dispatch asked the provider for a token")
	assert_equal(receipt_only:has_retained_publish_work(), false,
		"the premise: no event batch and no spool chunk, so this mint is the receipt's alone")
	assert_true(receipt_only.consent_outbox ~= nil and #receipt_only.consent_outbox > 0,
		"the premise: the receipt is still undelivered")

	local deliver_consent = consent_settle
	consent_settle = nil
	local consent_mints_at_settle = consent_mints
	deliver_consent(nil, nil, "provider unavailable")

	assert_true(receipt_only:consent_send_deferred(),
		"a failed mint must arm the CONSENT clock too, or the receipt has no wake at all "
			.. "and waits out the flush interval")

	-- Paced on this plane as well: the consent clock is what stops the
	-- failing provider being asked again every frame.
	receipt_only:update(0)
	receipt_only:update(0)
	assert_equal(consent_mints, consent_mints_at_settle,
		"a failing provider must not be re-minted on every frame for a receipt either")

	-- FIFTH subject, and it is the fourth one's own regression: arming the
	-- consent clock for a NONEMPTY outbox rather than for work that was
	-- waiting on this mint.
	--
	-- A mint started for EVENT work, over an outbox holding only a PARKED
	-- receipt, armed a consent deadline nothing was blocked on. Nothing clears
	-- it when it expires with nothing dispatchable, so the wake fires forever
	-- and update() calls flush() every frame — permanently, which is worse
	-- than the fifteen-second stall the arm was added to remove.
	reset()
	storage.reset()
	local parked_mints = 0
	local parked_settle = nil
	local parked = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			parked_mints = parked_mints + 1
			if parked_mints == 1 then
				-- The receipt's own mint fails, so it stays undispatched.
				callback(nil, nil, "provider unavailable")
			elseif parked_mints == 2 then
				-- The event publish gets a token, so it can reach its 401.
				callback("token-parked", nil, nil)
			else
				parked_settle = callback
			end
		end,
	})))
	-- The receipt is keyed to user-a; signing in as user-b PARKS it, because
	-- the minted token vouches for the current user and no other. A parked
	-- grant does not hold the event legs (grant_receipt_pending_dispatch
	-- skips parked receipts), so the events plane below runs normally.
	assert_true(parked:identify("user-a"))
	assert_true(parked:set_consent(true))
	assert_true(parked:identify("user-b"))
	assert_true(parked.consent_outbox ~= nil and #parked.consent_outbox > 0,
		"the premise: the outbox still holds the undispatched receipt")
	assert_equal(parked:next_dispatchable_receipt(), nil,
		"the premise: and nothing in it is dispatchable for this session")

	-- Wait out the windows the receipt's own failed mint armed: what is under
	-- test is what the NEXT failure arms.
	parked.consent_retry_after_ms = nil
	parked.publish_retry_after_ms = nil

	next_status = 401
	assert_true(parked:track("parked_outbox_event"))
	assert_equal(parked:flush(), false)
	assert_true(parked.in_flight_batch ~= nil and #parked.in_flight_batch > 0,
		"the premise: the 401 retains an EVENT batch, so the re-mint is the events plane's")
	parked:update(0)
	assert_true(parked_settle ~= nil, "the retry asked the provider for a fresh token")
	local deliver_parked = parked_settle
	parked_settle = nil
	deliver_parked(nil, nil, "provider unavailable")

	assert_true(parked:publish_deferred(),
		"the events plane armed, which is the half that WAS waiting on this mint")
	assert_equal(parked:consent_send_deferred(), false,
		"no receipt was waiting on this mint, so the consent clock must not be armed")
	assert_equal(parked:consent_retry_due(), false,
		"and an expired deadline over an undispatchable outbox must never come due, "
			.. "or the wake fires on every frame for the life of the process")

	-- The second half of the fix, pinned on its own rather than through the
	-- first: whatever armed the deadline, an expired window over an outbox
	-- with nothing dispatchable must not come due. Nothing clears such a
	-- deadline — try_send_consent_outbox finds nothing to send — so a wake
	-- keyed on "the outbox is nonempty" calls flush() every frame for the
	-- life of the process.
	parked.consent_retry_after_ms = (require "shardpilot.clock").unix_ms() - 1
	assert_equal(parked:consent_send_deferred(), false, "the premise: the window has expired")
	assert_equal(parked:consent_retry_due(), false,
		"an expired window with nothing dispatchable behind it is a wake with no work")

	-- And the window the failed mint armed BELONGS to the receipt that was
	-- waiting on it. Without the key recorded, the actor-change cleanup
	-- cannot tell that this window's owner parked, and a receipt queued for
	-- the new actor inherits a backoff it never earned.
	reset()
	storage.reset()
	parked_mints = 0
	parked = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			parked_mints = parked_mints + 1
			callback(nil, nil, "provider unavailable")
		end,
	})))
	assert_true(parked:identify("user-owner"))
	assert_true(parked:set_consent(true))
	assert_true(parked:consent_send_deferred(), "the failed mint armed the receipt's window")
	assert_equal(parked.consent_deferral_armed_key,
		parked.consent_outbox[1].idempotency_key,
		"the armed window must name the receipt that is waiting on the mint")

	-- A mint DISCARDED for a stale identity epoch still owes the work it left
	-- behind a wake. identify() moved the actor while the mint was in flight,
	-- so the token must not be installed — but the dispatch point that
	-- started it already spent the one-shot nudge, and returning at the guard
	-- left the retained batch with no token, no deadline and no wake.
	reset()
	storage.reset()
	seed_granted_consent()
	parked_settle = nil
	parked_mints = 0
	parked = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			parked_mints = parked_mints + 1
			if parked_mints == 1 then
				callback("token-stale-1", nil, nil)
			else
				parked_settle = callback
			end
		end,
	})))
	-- ANONYMOUS work, deliberately: identify() refuses a switch that would
	-- strand a USER-keyed batch ("events_pending"), so anon-snapshotted work
	-- is the shape that can actually reach the stale-epoch guard.
	next_status = 401
	assert_true(parked:track("stale_epoch_event"))
	assert_equal(parked:flush(), false)
	assert_true(parked.in_flight_batch ~= nil and #parked.in_flight_batch > 0,
		"the premise: the 401 retains the anon batch")
	parked:update(0)
	assert_true(parked_settle ~= nil, "the premise: the re-mint is in flight")
	parked.flush_elapsed_seconds = 0
	assert_true(parked:identify("user-after"), "identity moves while the mint is in flight")
	parked_settle("token-for-the-previous-actor", nil, nil)
	assert_equal(parked.flush_elapsed_seconds, parked.config.flush_interval_seconds,
		"a discarded stale settlement must re-arm the work it left behind, "
			.. "or it waits out the whole flush interval with no token and no deadline")

	-- A malformed error envelope must not THROW inside the HTTP callback. A
	-- truthy non-string detail code reached table.concat, which raises and
	-- aborts flush() before the failure can be classified, retained or
	-- dropped — on a body the caller does not control.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 400
	next_response_body = '{"error":{"code":"validation_error","message":"bad",'
		.. '"details":[{"code":true},{"code":"unknown_event"}]}}'
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(parked:identify("user-example"))
	assert_true(parked:track("malformed_envelope_event"))
	assert_equal(parked:flush(), false,
		"a malformed detail code must classify as an ordinary failure, never throw")
	next_response_body = nil

	-- A minted-token consent 401 gets the wake the dispatch comment already
	-- promised. It retained the receipt and cleared the token but armed
	-- nothing, so the "immediate re-mint" waited out the batching cadence —
	-- fifteen seconds under the new default. Bounded like the event plane's:
	-- the SECOND 401 for the same receipt paces on the backoff, or an
	-- endpoint answering 401 forever mints a token every frame.
	reset()
	storage.reset()
	next_status = 401
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(parked:identify("user-401"))
	assert_true(parked:set_consent(true))
	assert_true(parked.consent_outbox ~= nil and #parked.consent_outbox > 0,
		"the premise: the 401 retains the receipt")
	assert_equal(parked:consent_send_deferred(), false,
		"the first 401 is a stale-token race: it re-mints at once rather than backing off")
	assert_equal(parked.flush_elapsed_seconds, parked.config.flush_interval_seconds,
		"and it must be WOKEN to do so, not left to the flush cadence")
	parked:update(0)
	assert_true(parked:consent_send_deferred(),
		"a second 401 for the same receipt means the fresh token did not help: pace it")

	-- Retry-After: 0 is an explicit "retry now". The transport accepts it as
	-- a valid non-negative delay, and both planes used to fall through to the
	-- one-second first-failure backoff this PR introduced.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 429
	next_response_headers = { ["retry-after"] = "0" }
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(parked:identify("user-zero"))
	assert_true(parked:track("retry_after_zero_event"))
	assert_equal(parked:flush(), false)
	next_response_headers = nil
	assert_equal(parked:publish_deferred(), false,
		"a server saying 'retry now' must not be answered with our own backoff")
	assert_equal(parked.flush_elapsed_seconds, parked.config.flush_interval_seconds,
		"and the retry must be woken for the next tick")

	-- The same zero on the CONSENT plane, which is its own branch.
	reset()
	storage.reset()
	next_status = 429
	next_response_headers = { ["retry-after"] = "0" }
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(parked:identify("user-zero-consent"))
	assert_true(parked:set_consent(true))
	next_response_headers = nil
	assert_true(parked.consent_outbox ~= nil and #parked.consent_outbox > 0,
		"the premise: the 429 retains the receipt")
	assert_equal(parked:consent_send_deferred(), false,
		"a server saying 'retry now' must not be answered with the receipt's own backoff")
	assert_equal(parked.flush_elapsed_seconds, parked.config.flush_interval_seconds,
		"and the receipt's retry must be woken for the next tick")

	-- A retained batch inside its own backoff must not re-trigger the
	-- full-queue flush every frame. The retained batch is dispatched first so
	-- the queue cannot drain, and the automatic flush is refused inside the
	-- window: neither side changes, and flush() ran on every tick for a
	-- window approaching 60 seconds. flush() zeroes the elapsed clock, so the
	-- clock itself is the witness — under the defect it never accumulates.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 503
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999, batch_size = 2 })))
	assert_true(parked:identify("user-spin"))
	assert_true(parked:track("spin_first_event"))
	assert_equal(parked:flush(), false)
	assert_true(parked.in_flight_batch ~= nil, "the premise: the 503 retains the batch")
	assert_true(parked:publish_deferred(), "the premise: and arms its own window")
	-- Freeze reads so the measured frames stay inside the armed backoff.
	local advancing_clock = socket.gettime
	socket.gettime = function() return socket.now end
	assert_true(parked:track("spin_queued_1"))
	assert_true(parked:track("spin_queued_2"))
	parked.flush_elapsed_seconds = 0
	parked:update(0.1)
	parked:update(0.1)
	parked:update(0.1)
	assert_true(parked.flush_elapsed_seconds > 0.25,
		"the full queue behind a deferred retained batch must not flush every frame: "
			.. "elapsed = " .. tostring(parked.flush_elapsed_seconds))

	assert_true(parked:publish_deferred(), "the measured ticks remain inside backoff")
	socket.gettime = advancing_clock

	-- The CONSENT plane holds the queue the same way: an undispatched grant
	-- blocks every event leg by design, so while that receipt sits inside its
	-- own window the queue cannot drain either — and a server Retry-After
	-- there runs to 24 hours, not 60 seconds.
	reset()
	storage.reset()
	next_status = 503
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999, batch_size = 2 })))
	assert_true(parked:identify("user-grant-spin"))
	assert_true(parked:set_consent(true))
	assert_true(parked:consent_send_deferred(), "the premise: the grant receipt is inside its window")
	assert_true(parked:grant_receipt_pending_dispatch(),
		"the premise: and an undispatched grant holds the event legs")
	assert_true(parked:track("grant_spin_queued_1"))
	assert_true(parked:track("grant_spin_queued_2"))
	-- The receipt must still be inside its window while the ticks run. This
	-- harness's clock advances on every READ, so how many times the SDK reads
	-- it decided whether the window lapsed mid-scene (a session value now
	-- starts its own perf window, one read more). Hold the clock for the
	-- ticks: the scene measures the full-queue trigger, not the read count.
	local held_gettime = socket.gettime
	socket.gettime = function() return socket.now end
	parked.flush_elapsed_seconds = 0
	parked:update(0.1)
	parked:update(0.1)
	parked:update(0.1)
	socket.gettime = held_gettime
	assert_true(parked.flush_elapsed_seconds > 0.25,
		"the full queue behind a deferred GRANT must not flush every frame either: "
			.. "elapsed = " .. tostring(parked.flush_elapsed_seconds))

	-- A first 401 taken on an explicit flush that BYPASSED a live client
	-- backoff must not have its wake blocked by that superseded deadline.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 503
	parked = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(parked:identify("user-bypass"))
	assert_true(parked:track("bypass_401_event"))
	assert_equal(parked:flush(), false, "a transient failure arms OUR backoff")
	assert_true(parked:publish_deferred(), "the premise: a client-owned window is live")
	assert_equal(parked:publish_server_deferred(), false, "the premise: and it is ours, not the server's")
	next_status = 401
	assert_equal(parked:flush(), false, "an explicit flush bypasses our own backoff and takes the 401")
	assert_equal(parked:publish_deferred(), false,
		"the superseded client deadline must be cleared, or the promised immediate "
			.. "authenticated retry waits out a window approaching 60 seconds")
	assert_equal(parked.flush_elapsed_seconds, parked.config.flush_interval_seconds,
		"and the retry is woken for the next tick")
	storage.reset()
end

-- The { error: { code, message, details } } envelope on a non-2xx is
-- parsed and surfaced (error.code + detail codes), not just the bare status.
local function test_error_envelope_is_surfaced()
	reset()
	storage.reset()
	seed_granted_consent()
	local issues = {}
	next_status = 400
	next_response_body = '{"error":{"code":"validation_failed","message":"bad batch","details":['
		.. '{"field":"props.level","code":"unknown_property","message":"not allowed"},'
		.. '{"field":"event_name","code":"blocked_event","message":"blocked"}'
		.. ']}}'
	local client = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:track("invalid_event"))

	assert_equal(client:flush(), false)
	assert_equal(client:snapshot().last_error, "http_400:validation_failed")
	assert_equal(#issues, 1)
	local issue = issues[1]
	assert_equal(issue.scope, "batch")
	assert_equal(issue.code, "validation_failed")
	assert_true(issue.detail_codes ~= nil)
	assert_equal(issue.detail_codes[1], "unknown_property")
	assert_equal(issue.detail_codes[2], "blocked_event")
	-- a 400 stays non-retryable: the batch is dropped, not retained
	assert_equal(client.in_flight_batch, nil)
	storage.reset()
end

-- A diagnostics hook that throws must never break the publish path.
local function test_diagnostics_hook_errors_are_swallowed()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		diagnostics = function()
			error("hook blew up")
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:track("observed_event"))
	next_response_body = '{"accepted":0,"rejected":0,"duplicates":0,"events":['
		.. '{"event_id":"e1","status":"observed","code":"event_not_registered"}'
		.. ']}'
	assert_true(client:flush(), "a throwing hook must not break flush")
	assert_equal(client:snapshot().observed, 1)
	storage.reset()
end

local function test_invalid_diagnostics_rejected()
	local client, err = sdk.new(config({ diagnostics = 42 }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_diagnostics")
end

-- Mode A: a publishable publishable_key (no token_provider) publishes events
-- with the publishable_key as the Bearer, with no token round-trip.
local function test_mode_a_publishable_key_is_bearer()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a({ publishable_key = "sp_ingest_abc123" })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("mode_a_event"))
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/events:batch")
	assert_equal(requests[1].headers["Authorization"], "Bearer sp_ingest_abc123")
	assert_contains(requests[1].body, '"event_name":"mode_a_event"')
	storage.reset()
end

-- Mode A: the consent decision also rides the publishable publishable_key.
local function test_mode_a_consent_uses_publishable_key_bearer()
	reset()
	storage.reset()
	local client = assert(sdk.new(config_mode_a({ publishable_key = "sp_ingest_consent" })))
	assert_true(client:identify("user-example"))
	assert_true(client:set_consent(true))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_equal(requests[1].headers["Authorization"], "Bearer sp_ingest_consent")
	assert_contains(requests[1].body, '"categories":{"analytics":true}')
	storage.reset()
end

-- anonymous_id is ALWAYS sent on the wire for source="client" in
-- BOTH auth modes: the server requires it, so the SDK must never strip
-- anonymous_id.
local function test_client_source_keeps_anonymous_id_both_modes()
	-- Mode B (token_provider).
	reset()
	storage.reset()
	seed_granted_consent()
	local mode_b = assert(sdk.new(config()))
	assert_equal(mode_b.config.source, "client")
	assert_true(mode_b:set_anonymous_id("anon-mode-b"))
	assert_true(mode_b:track("client_event_b"))
	assert_true(mode_b:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"anonymous_id":"anon-mode-b"')
	assert_contains(requests[1].body, '"event_name":"client_event_b"')

	-- Mode A (publishable publishable_key).
	reset()
	storage.reset()
	seed_granted_consent()
	local mode_a = assert(sdk.new(config_mode_a()))
	assert_equal(mode_a.config.source, "client")
	assert_true(mode_a:set_anonymous_id("anon-mode-a"))
	assert_true(mode_a:track("client_event_a"))
	assert_true(mode_a:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"anonymous_id":"anon-mode-a"')
	assert_contains(requests[1].body, '"event_name":"client_event_a"')

	-- Non-client (service) source also keeps anonymous_id on the wire.
	reset()
	storage.reset()
	seed_granted_consent()
	local server_client = assert(sdk.new(config({ source = "server" })))
	assert_true(server_client:set_anonymous_id("anon-server"))
	assert_true(server_client:track("server_event"))
	assert_true(server_client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"anonymous_id":"anon-server"')
	storage.reset()
end

-- get_anonymous_id exposes the same anonymous ID the SDK sends on the wire, so
-- the host can hand it to its backend at JWT-mint time (bind_anon consistency).
local function test_get_anonymous_id_matches_wire()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:set_anonymous_id("anon-exposed"))
	assert_equal(client:get_anonymous_id(), "anon-exposed")
	assert_true(client:track("anon_exposed_event"))
	assert_true(client:flush())
	assert_contains(requests[1].body, '"anonymous_id":"anon-exposed"')
	storage.reset()
end

-- The server requires session_id for non-backend sources, so track()
-- before session_start() must still carry a synthesized session_id.
local function test_track_before_session_start_lazily_opens_session()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:track("early_event"))
	assert_not_equal(client.session_id, nil)
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"session_id":"session-')
	assert_contains(requests[1].body, '"session_sequence":1')

	-- Backend sources do not require a session and must not synthesize one.
	reset()
	storage.reset()
	seed_granted_consent()
	local backend = assert(sdk.new(config({ source = "backend" })))
	assert_true(backend:identify("user-example"))
	assert_true(backend:track("backend_event"))
	assert_equal(backend.session_id, nil)
	assert_true(backend:flush())
	assert_equal(#requests, 1)
	assert_not_contains(requests[1].body, '"session_id"')
	storage.reset()
end

-- ── offline event spool ──────────────────────────────────────────────────────

-- Install an in-test durable sys persistence layer (the same technique as the
-- identity persistence tests) backed by a `stores` table. Returns the table
-- and a restore function.
local function install_stub_sys_storage()
	local stores = {}
	sys.get_save_file = function(application_id, file_name)
		return application_id .. "/" .. file_name
	end
	sys.save = function(path, record)
		stores[path] = record
		return true
	end
	sys.load = function(path)
		return stores[path]
	end
	return stores, function()
		sys.get_save_file = nil
		sys.save = nil
		sys.load = nil
	end
end

local function stored_spool_record(stores)
	for path, record in pairs(stores) do
		if path:sub(-6) == "-spool" then
			return record, path
		end
	end
	return nil
end

local spool_scope = { workspace_id = "workspace-example", app_id = "app-example" }

-- A transiently failed batch is spooled durably with its envelopes verbatim; a
-- later launch re-sends it byte-for-byte (same event_id / event_ts) through the
-- normal publish machinery and clears the record only after the 2xx ack.
-- The six spool scenes live on ONE table rather than as six top-level
-- locals. Lua caps a chunk at 200 locals and this file sits ON that ceiling:
-- Lua 5.4's generic `for` needs registers the 5.1 one does not, so the CI leg
-- for 5.4 refused the file outright (`too many local variables`) while 5.1 and
-- LuaJIT loaded it. Folding a cohesive family costs nothing at runtime and
-- buys the headroom back; the typed-verb scenes below use the same shape.
local spool_tests = {}

function spool_tests.persists_transient_failure_and_resends_next_launch()
	reset()
	storage.reset()
	seed_granted_consent()
	local stores, restore = install_stub_sys_storage()

	next_status = 500
	local first = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(first:identify("user-example"))
	assert_true(first:track("offline_event", { level = 3 }))
	assert_equal(first:flush(), false)
	assert_equal(#requests, 1)
	local failed_body = requests[1].body
	local sent = first.in_flight_batch.payload.events
	assert_equal(#sent, 1)
	local original_id = sent[1].event_id
	local original_ts = sent[1].event_ts

	local record = stored_spool_record(stores)
	assert_true(record ~= nil, "a transiently failed batch must be spooled durably")
	assert_equal(#record.events, 1)
	assert_equal(record.events[1].event_id, original_id, "the spool must keep the event_id verbatim")
	assert_equal(record.events[1].event_ts, original_ts, "the spool must keep the event_ts verbatim")
	assert_equal(first:snapshot().spooled, 1)

	-- "next launch": a fresh client re-sends the spooled envelope and clears
	-- the record after the server acknowledged it
	reset()
	local second = assert(sdk.restart(first, config({ flush_interval_seconds = 9999 })))
	assert_equal(#second.spool_batches, 1)
	assert_true(second:flush())
	assert_equal(#requests, 1)
	assert_equal(requests[1].body, failed_body, "the re-sent payload must be the original envelopes verbatim")
	assert_contains(requests[1].body, '"event_id":"' .. original_id .. '"')
	assert_contains(requests[1].body, '"event_ts":"' .. original_ts .. '"')
	assert_contains(requests[1].body, '"event_name":"offline_event"')
	assert_equal(second:snapshot().spool_resent, 1)
	record = stored_spool_record(stores)
	assert_equal(#record.events, 0, "an acknowledged re-send must clear the spool record")

	assert_true(second:flush())
	assert_equal(#requests, 1, "a cleared spool must not re-send anything")
	restore()
	storage.reset()
end

-- Over the caps the OLDEST entries are evicted first (FIFO), for both the
-- entry-count cap and the approximate serialized-bytes cap.
function spool_tests.overflow_evicts_oldest_first()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999, spool_max_events = 2 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("evict_one"))
	assert_true(client:track("evict_two"))
	assert_true(client:track("evict_three"))
	assert_equal(client:flush(), false)
	assert_equal(#client.spool_record, 2, "the count cap must hold")
	assert_equal(client.spool_record[1].event_name, "evict_two", "the oldest entry is evicted first")
	assert_equal(client.spool_record[2].event_name, "evict_three")
	assert_equal(client:snapshot().spool_evicted, 1)

	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local padded = string.rep("x", 1200)
	local bytes_client = assert(sdk.new(config({ flush_interval_seconds = 9999, spool_max_bytes = 2048 })))
	assert_true(bytes_client:identify("user-example"))
	assert_true(bytes_client:track("bytes_one", { pad = padded }))
	assert_true(bytes_client:track("bytes_two", { pad = padded }))
	assert_equal(bytes_client:flush(), false)
	assert_equal(#bytes_client.spool_record, 1, "the byte budget must evict the oldest entry")
	assert_equal(bytes_client.spool_record[1].event_name, "bytes_two")
	storage.reset()
end

-- A failed or garbled durable read discards the record and starts clean; the
-- spool never errors into game code.
function spool_tests.corrupted_record_starts_clean()
	reset()
	storage.reset()
	sys.get_save_file = function(application_id, file_name)
		return application_id .. "/" .. file_name
	end
	sys.save = function()
		return true
	end
	sys.load = function()
		error("corrupt save file")
	end
	-- Seeded through the in-memory shadow: the throwing sys.load falls back to
	-- it, so the client still starts granted and the spool path is exercised.
	-- The denial marker's shadow is seeded as affirmatively ABSENT the same
	-- way (a successful clear this session): an UNREADABLE marker with no
	-- shadow fails closed over a granted restore by design, which is not
	-- what this spool-corruption test is about. The consent OUTBOX gets the
	-- identical treatment for the identical reason -- it is the third denial
	-- witness and fails closed on an unreadable read the same way, so it is
	-- seeded as affirmatively EMPTY rather than left unreadable. Neither line
	-- weakens those guards; both keep this test about the spool. The guards
	-- themselves are asserted directly by the unreadable-consent-outbox test
	-- (declared inline in the registry at the foot of this file).
	seed_granted_consent()
	assert_true(storage.clear_consent_denial_marker(identity_scope))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(#client.spool_batches, 0, "a throwing sys.load must start a clean spool")
	assert_true(client:identify("user-example"))
	assert_true(client:track("after_corruption"))
	assert_true(client:flush())

	-- The table-shaped garbage doubles as the identity record read (the same
	-- sys.load answers both paths), so it carries a granted consent — the
	-- spool payload itself stays garbled.
	local garbage = {
		"not-a-record",
		{ events = "not-a-list", consent_analytics = "granted" },
		{ events = { "junk", { event_id = 42 }, { no_event_id = true } }, consent_analytics = "granted" },
	}
	for _, record in ipairs(garbage) do
		storage.reset()
		seed_granted_consent()
		sys.load = function()
			return record
		end
		local survivor = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
		assert_equal(#survivor.spool_batches, 0, "a garbled spool record must start clean")
	end
	sys.get_save_file = nil
	sys.save = nil
	sys.load = nil
	storage.reset()
end

-- Consent recheck: a persisted denial clears the spool at load without
-- sending; a runtime set_consent(false) purges a live spool the same way.
function spool_tests.cleared_by_denied_consent()
	reset()
	storage.reset()
	assert_true(storage.save_spool(spool_scope, {
		{ event_id = "denied-e1", event_name = "stale_event", event_ts = "2026-01-01T00:00:00.000Z" },
	}, 500, 262144) ~= nil)
	assert_true(storage.save(spool_scope, { anonymous_id = "anon-denied", consent_analytics = "denied" }))

	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied")
	assert_equal(#client.spool_batches, 0, "a persisted denial must not load the spool")
	assert_equal(#storage.load_spool(spool_scope), 0, "a persisted denial must clear the spool at load")
	client:flush()
	assert_equal(#requests, 0, "nothing may be sent for a denied actor")

	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local live = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(live:identify("user-example"))
	assert_true(live:track("spooled_then_denied"))
	assert_equal(live:flush(), false)
	assert_equal(#live.spool_record, 1)
	next_status = 202
	assert_true(live:set_consent(false))
	assert_equal(#live.spool_record, 0)
	assert_equal(#storage.load_spool(spool_scope), 0, "set_consent(false) must purge the durable spool")
	storage.reset()
end

-- Consent-first: a fresh client (consent "unknown") transmits NOTHING — no
-- event enqueue, no publish, no spool write, no consent receipt — until an
-- explicit grant. Pre-consent events are dropped with a distinct error, not
-- held: no pre-consent data exists at rest.
local function test_consent_unknown_blocks_all_analytics_egress()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "unknown")
	assert_true(client:identify("user-example"))

	local ok, err = client:track("pre_consent_event")
	assert_equal(ok, false)
	assert_equal(err, "consent_unknown")
	ok, err = client:screen_view("menu")
	assert_equal(ok, false)
	assert_equal(err, "consent_pending")
	ok, err = client:session_start()
	assert_equal(ok, false)
	assert_equal(err, "consent_unknown")
	assert_equal(#client.queue.items, 0, "nothing may be queued while consent is unknown")
	assert_equal(client.session_active, false, "the blocked session_start must roll back")
	assert_equal(client:snapshot().dropped, 3)

	-- flush / the update cadence / persist are clean no-ops: no publish, no
	-- consent receipt, no summary enqueue, no spool write.
	assert_true(client:flush())
	client:update(9999)
	assert_true(client:persist())
	assert_equal(#requests, 0, "zero analytics wire traffic while consent is unknown")
	-- The init-time purge writes an empty clear record; no EVENT may ever
	-- reach the offline spool while consent is unknown.
	local spool_record = stored_spool_record(stores)
	assert_true(spool_record == nil or #spool_record.events == 0,
		"nothing may be written to the offline spool")
	assert_equal(client:snapshot().dropped, 3, "the blocked cadence must not keep dropping summaries")

	-- an explicit grant opens the pipeline for FUTURE events only
	assert_true(client:set_consent(true))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[1].body, '"categories":{"analytics":true}')
	assert_true(client:track("post_grant_event"))
	assert_true(client:flush())
	assert_equal(#requests, 2)
	assert_equal(requests[2].url, "http://localhost:8080/v1/events:batch")
	assert_contains(requests[2].body, '"event_name":"post_grant_event"')
	assert_not_contains(requests[2].body, "pre_consent_event")
	restore()

	-- an unknown-state client also tears down cleanly, with zero traffic
	reset()
	storage.reset()
	local silent = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(silent:identify("user-example"))
	silent:track("dropped_at_teardown")
	assert_true(silent:shutdown("app_final"), "an unknown-state shutdown completes with nothing to deliver")
	assert_equal(#requests, 0, "shutdown while unknown must not transmit")
	storage.reset()
end

-- Runtime samples are analytics data: signals observed while the pipeline is
-- closed (unknown or denied) are dropped, not held — the first summary after
-- a later grant must not carry pre-consent or denied-period activity.
local function test_blocked_period_samples_never_summarized()
	reset()
	storage.reset()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_equal(client.consent_state, "unknown")

	-- observed before any grant: dropped at the source
	client:observe_ping_ms(50)
	client:observe_ping_ms(70)
	client:observe_disconnect("pre_consent_drop")
	assert_true(client:set_consent(true))
	assert_true(client:flush())
	for _, request in ipairs(requests) do
		assert_not_contains(request.body, '"event_name":"network_summary"')
	end

	-- observed in a session under the grant: summarized normally
	assert_true(client:session_start())
	client:observe_ping_ms(60)
	assert_true(client:flush())
	local summarized = false
	for _, request in ipairs(requests) do
		if request.body:find('"event_name":"network_summary"', 1, true) then
			summarized = true
			assert_contains(request.body, '"ping_sample_count":1')
		end
	end
	assert_true(summarized, "post-grant samples must still summarize")

	-- samples gathered under a grant are dropped by a denial: a re-grant must
	-- not summarize pre-denial activity
	client:observe_ping_ms(80)
	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	reset()
	assert_true(client:flush())
	assert_equal(#requests, 0, "no summary may survive the denial")
	storage.reset()
end

-- Only a launch that starts with a persisted GRANT loads the spool. A spool
-- record found while consent reads "unknown" (no identity record — no
-- decision was ever persisted) cannot be proven to have been written under a
-- grant (a v0.5 install spooled while "unknown" was still open), so it is
-- purged at init instead of being held for a later grant: the grant opens
-- the pipeline for FUTURE events only.
local function test_consent_unknown_purges_unproven_spool_at_init()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save_spool(spool_scope, {
		{
			event_id = "unknown-e1",
			event_name = "unproven_era_event",
			event_ts = "2026-01-01T00:00:00.000Z",
			anonymous_id = "anon-spool",
		},
	}, 500, 262144) ~= nil)

	local unknown_client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(unknown_client.consent_state, "unknown")
	assert_equal(#unknown_client.spool_batches, 0, "an unknown consent must not load the spool")
	assert_equal(unknown_client.spool_purge_pending, false)
	assert_equal(#stored_spool_record(stores).events, 0,
		"a spool with no provable grant behind it must be purged at init")
	assert_true(unknown_client:flush())
	assert_equal(#requests, 0, "nothing may re-send while consent is unknown")

	-- even after an explicit grant and a relaunch, the unproven envelopes are
	-- gone: the grant opened the pipeline for future events only
	assert_true(unknown_client:set_consent(true))
	reset()
	local granted_client = assert(sdk.restart(unknown_client, config({ flush_interval_seconds = 9999 })))
	assert_equal(granted_client.consent_state, "granted")
	assert_equal(#granted_client.spool_batches, 0, "nothing unproven survives to re-send under the grant")
	assert_true(granted_client:flush())
	assert_equal(#requests, 0)

	-- a spool written UNDER the grant still round-trips as before
	next_status = 500
	assert_true(granted_client:identify("user-example"))
	assert_true(granted_client:track("granted_era_event"))
	assert_equal(granted_client:flush(), false)
	next_status = 202
	reset()
	local relaunch = assert(sdk.restart(granted_client, config({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "granted")
	assert_equal(#relaunch.spool_batches, 1, "a granted launch loads the granted-era spool for re-send")
	assert_true(relaunch:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"granted_era_event"')
	assert_equal(#stored_spool_record(stores).events, 0, "the acknowledged re-send clears the record")
	restore()
	storage.reset()
end

-- An identity record that FAILS to read resolves to "unknown", and unknown
-- purges at init like every non-granted state: the unreadable record may
-- have carried a denial whose spool purge is still owed, and init re-writes
-- the identity record without it — possibly pre-revocation envelopes must
-- not outlive the lost decision and re-send under a later grant.
local function test_identity_read_failure_purges_spool()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save_spool(spool_scope, {
		{
			event_id = "lost-denial-e1",
			event_name = "pre_revocation_event",
			event_ts = "2026-01-01T00:00:00.000Z",
			anonymous_id = "anon-lost",
		},
	}, 500, 262144) ~= nil)
	assert_equal(#stored_spool_record(stores).events, 1)

	-- The identity record throws on read (the spool file reads fine); no
	-- in-process shadow exists to answer for it.
	local real_load = sys.load
	sys.load = function(path)
		if path:sub(-9) == "-identity" then
			error("unreadable identity record")
		end
		return real_load(path)
	end
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "unknown", "an unreadable identity record reads as unknown")
	assert_equal(#client.spool_batches, 0, "nothing may load for re-send")
	assert_equal(client.spool_purge_pending, false)
	assert_equal(#stored_spool_record(stores).events, 0,
		"an unreadable consent decision must not leave event data at rest")
	assert_true(client:flush())
	assert_equal(#requests, 0)

	-- Even after a later grant, the pre-revocation envelopes are gone.
	sys.load = real_load
	assert_true(client:set_consent(true))
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_equal(#relaunch.spool_batches, 0, "nothing survives to re-send under the new grant")
	restore()
	storage.reset()
end

-- A permanent reject on a spooled batch removes the entries (they would fail
-- forever), surfaces the durable drop via diagnostics, and never retries.
function spool_tests.permanent_reject_removes_entry_and_diagnoses()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local first = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(first:identify("user-example"))
	assert_true(first:track("later_rejected"))
	assert_equal(first:flush(), false)
	assert_equal(#first.spool_record, 1)

	reset()
	next_status = 400
	local issues = {}
	local second = assert(sdk.restart(first, config({
		flush_interval_seconds = 9999,
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_equal(#second.spool_batches, 1)
	assert_equal(second:flush(), false)
	assert_equal(#requests, 1)
	assert_equal(second.in_flight_batch, nil, "a permanent reject must drop the batch")
	assert_equal(#second.spool_record, 0, "a permanent reject must remove the spooled entry")
	assert_equal(second:snapshot().dropped, 1)
	local spool_issue = nil
	for _, issue in ipairs(issues) do
		if issue.scope == "spool" then
			spool_issue = issue
		end
	end
	assert_true(spool_issue ~= nil, "the durable drop must surface via diagnostics")
	assert_equal(spool_issue.status, "dropped")
	assert_equal(spool_issue.code, "http_400")
	assert_equal(spool_issue.count, 1)

	next_status = 202
	assert_true(second:flush())
	assert_equal(#requests, 1, "a permanently rejected spool entry must not be retried")
	storage.reset()
end

-- shutdown() spools the undelivered remnant and completes the teardown (the
-- data is safe on disk); with the spool disabled the old wait contract holds.
local function test_shutdown_spools_undelivered_and_finalizes()
	reset()
	storage.reset()
	seed_granted_consent()
	local _, restore = install_stub_sys_storage()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	assert_true(client:track("undelivered_at_exit"))

	assert_true(client:shutdown("app_final"), "a durably spooled remnant must complete the teardown")
	assert_equal(client.initialized, false)
	local spooled = storage.load_spool(spool_scope)
	assert_equal(#spooled, 3, "session events and the tracked event must be spooled")
	local names = {}
	for _, env in ipairs(spooled) do
		names[env.event_name] = true
	end
	assert_true(names["undelivered_at_exit"] ~= nil)
	assert_true(names["app.session_ended"] ~= nil)
	restore()

	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local manual = assert(sdk.new(config({ flush_interval_seconds = 9999, spool_enabled = false })))
	assert_true(manual:identify("user-example"))
	assert_true(manual:track("kept_in_memory"))
	local ok = manual:shutdown("app_final")
	assert_equal(ok, false, "spool_enabled=false keeps the old failed-shutdown contract")
	assert_equal(manual.initialized, true)
	assert_equal(#storage.load_spool(spool_scope), 0)
	next_status = 202
	assert_true(manual:shutdown("app_final"))
	storage.reset()
end

-- Full-queue shutdown, end to end: shutdown work must ride the durable spool
-- rather than drop. The summary events built by the final flush's
-- enqueue_summaries CONSUME the sampler state — when the still-full queue
-- refuses them, the built snapshots become OWED and the housekeeping passes
-- re-enqueue them (after the deferred session end) once the flush/spool
-- eviction frees room. Offline throughout (every publish 500s), everything —
-- queued event, session end, perf and network summaries — must land durably
-- on the spool, teardown must complete, and the next launch re-sends it all.
local function test_shutdown_full_queue_spools_session_end_and_summaries()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	-- The queue is now FULL (buffer_size = 1 holds app.session_started).
	-- Sample runtime signals so both summaries have data to summarize.
	-- Seed a summary while the first event still fills the queue, before the delivery tick.
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	client:observe_ping_ms(42)
	client:observe_disconnect("net_down")
	assert_equal(#client.queue.items, 1)

	assert_true(client:shutdown("app_final"),
		"a full queue with a durable spool must not wedge or fail teardown")
	assert_equal(client.initialized, false)
	assert_equal(client.session_active, false)
	assert_equal(#client.owed_summaries, 0, "no summary may stay owed past teardown")
	local record = stored_spool_record(stores)
	assert_true(record ~= nil)
	local spooled_names = {}
	for i = 1, #record.events do
		spooled_names[record.events[i].event_name] = true
	end
	assert_true(spooled_names["app.session_started"] ~= nil)
	assert_true(spooled_names["app.session_ended"] ~= nil,
		"the deferred session end must ride the durable spool")
	assert_true(spooled_names["perf_summary"] ~= nil,
		"a full queue must not drop the exit perf summary — it rides the spool")
	assert_true(spooled_names["network_summary"] ~= nil,
		"a full queue must not drop the exit network summary — it rides the spool")

	-- Next launch, back online: the spooled remnant re-sends verbatim.
	reset()
	next_status = 202
	local relaunch = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(#relaunch.spool_batches > 0)
	assert_true(relaunch:flush())
	local resent = {}
	for i = 1, #requests do
		for name in string.gmatch(requests[i].body or "", '"event_name":"([^"]+)"') do
			resent[name] = true
		end
	end
	assert_true(resent["app.session_started"] ~= nil)
	assert_true(resent["app.session_ended"] ~= nil)
	assert_true(resent["perf_summary"] ~= nil)
	assert_true(resent["network_summary"] ~= nil)
	assert_equal(#storage.load_spool(spool_scope), 0,
		"the acknowledged re-send clears the record")
	restore()
	storage.reset()
end

-- persist() snapshots queued events into the durable spool while the client
-- keeps running; a later acknowledged publish removes them (ack-based).
local function test_persist_snapshots_queue_while_running()
	reset()
	storage.reset()
	seed_granted_consent()
	local _, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("persisted_one"))
	assert_true(client:track("persisted_two"))
	local queued_ids = {}
	for i, event in ipairs(client.queue.items) do
		queued_ids[i] = event.event_id
	end

	assert_true(client:persist())
	assert_equal(#requests, 0, "persist must not publish")
	assert_equal(#client.queue.items, 2, "persist must keep the events queued")
	assert_equal(#client.spool_record, 2)
	assert_equal(client.spool_record[1].event_id, queued_ids[1])
	assert_equal(client.spool_record[2].event_id, queued_ids[2])
	assert_equal(client:snapshot().spooled, 2)

	-- a second persist appends nothing new (de-duplicated by event_id)
	assert_true(client:persist())
	assert_equal(#client.spool_record, 2)
	assert_equal(client:snapshot().spooled, 2)

	-- later successful delivery removes the entries (ack-based)
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_equal(#client.spool_record, 0, "an acknowledged publish must remove persisted entries")
	assert_equal(#storage.load_spool(spool_scope), 0)

	local disabled = assert(sdk.restart(client, config({ spool_enabled = false })))
	local ok, err = disabled:persist()
	assert_equal(ok, false)
	assert_equal(err, "spool_disabled")
	restore()
	storage.reset()
end

-- persist() must make owed summaries durable. A
-- full-queue refusal turns a built perf/network summary into an owed entry
-- whose sampler window is already consumed; a focus-loss persist() that
-- snapshots only the queue/in-flight tail would report the tail durable
-- while a process death still loses both summaries. persist() now enqueues
-- owed entries when the queue has room and appends the still-refused ones
-- to the durable spool directly — a relaunch re-sends them verbatim
-- (original event_id / identity / session).
local function test_persist_captures_owed_summaries_across_relaunch()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:session_start())
	local original_session = client.session_id
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	client:observe_ping_ms(42)
	assert_equal(#client.queue.items, 1)

	-- The flush builds both summaries against the FULL queue (they become
	-- owed) and fails the publish transiently (offline).
	assert_equal(client:flush(), false)
	assert_equal(#client.owed_summaries, 2, "both built summaries are owed")
	-- Refill the single-slot queue so the persist below cannot enqueue the
	-- owed entries — forcing the direct-spool arm.
	assert_true(client:track("filler_event"))
	local owed_ids = {}
	for i = 1, #client.owed_summaries do
		local event = client.owed_summaries[i].event
		owed_ids[event.event_name] = event.event_id
	end

	assert_true(client:persist(),
		"persist must succeed once the owed summaries are durably captured")
	assert_equal(#client.owed_summaries, 2,
		"direct-spooled entries stay owed in memory for live delivery")
	local record = stored_spool_record(stores)
	assert_true(record ~= nil)
	local spooled = {}
	for i = 1, #record.events do
		spooled[record.events[i].event_name] = record.events[i]
	end
	assert_true(spooled["perf_summary"] ~= nil,
		"persist must capture the owed perf summary durably")
	assert_true(spooled["network_summary"] ~= nil,
		"persist must capture the owed network summary durably")
	assert_equal(spooled["perf_summary"].event_id, owed_ids["perf_summary"],
		"the spooled copy is the owed envelope verbatim")
	assert_equal(spooled["network_summary"].event_id, owed_ids["network_summary"])
	assert_equal(spooled["perf_summary"].user_id, "user-example",
		"the spooled copy preserves the build-time actor")
	assert_equal(spooled["perf_summary"].session_id, original_session,
		"the spooled copy preserves the build-time session")

	-- A second persist appends nothing new (event_id-idempotent).
	local events_before = #record.events
	assert_true(client:persist())
	record = stored_spool_record(stores)
	assert_equal(#record.events, events_before,
		"repeated persists must not duplicate owed entries")

	-- Simulated process death + relaunch, back online: the spooled remnant
	-- re-sends and both summaries land on the wire.
	reset()
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_true(#relaunch.spool_batches > 0)
	assert_true(relaunch:flush())
	local resent = {}
	for i = 1, #requests do
		for name in string.gmatch(requests[i].body or "", '"event_name":"([^"]+)"') do
			resent[name] = true
		end
	end
	assert_true(resent["perf_summary"] ~= nil,
		"the owed perf summary must land on the wire after the relaunch")
	assert_true(resent["network_summary"] ~= nil,
		"the owed network summary must land on the wire after the relaunch")
	restore()
	storage.reset()
end

-- An owed summary replays under the identity it
-- was BUILT with. Mode A (no per-session credential): identify() after the
-- refusal proceeds, and the drained summary lands attributed to the
-- original user and session while post-switch events carry the new user.
-- (A later re-choreography: flush() now drains owed summaries within the
-- same call, so the lingering owed state is produced the way production
-- produces it — an ASYNC publish settling between flushes.)
local function test_owed_summary_preserves_actor_across_identify_mode_a()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config_mode_a({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:identify("user-alpha"))
	assert_true(client:session_start())
	local original_session = client.session_id
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)

	-- The flush builds the perf summary against the FULL queue: it becomes
	-- owed, snapshotted under user-alpha; the queued session start goes on
	-- the wire and is HELD (async transport), so the flush truthfully
	-- reports pending work instead of success over the owed entry.
	local held, restore_http = hold_http_requests()
	local flush_ok, flush_err = client:flush()
	assert_equal(flush_ok, false,
		"flush must not report success while a summary stays owed")
	assert_equal(flush_err, "pending")
	assert_equal(#client.owed_summaries, 1, "the perf summary is owed")
	assert_equal(client.owed_summaries[1].event.user_id, "user-alpha",
		"the owed snapshot preserves the build-time actor")
	release_held_request(held)
	restore_http()
	assert_equal(client.in_flight_batch, nil)
	assert_equal(#client.owed_summaries, 1,
		"the async settle leaves the owed summary for the next flush")

	assert_true(client:identify("user-beta"),
		"Mode A has no per-session credential — the switch proceeds")
	assert_true(client:flush(), "the owed drain delivers under the old actor")
	assert_equal(#client.owed_summaries, 0,
		"the flush drains the owed summary in the same call")
	assert_true(client:track("post_switch_event"))
	assert_true(client:flush())

	local summary_user = nil
	local summary_session = nil
	local post_switch_user = nil
	for i = 1, #requests do
		local body = requests[i].body or ""
		if string.find(body, '"event_name":"perf_summary"', 1, true) then
			summary_user = string.match(body, '"user_id":"([^"]+)"')
			summary_session = string.match(body, '"session_id":"([^"]+)"')
		end
		if string.find(body, '"event_name":"post_switch_event"', 1, true) then
			post_switch_user = string.match(body, '"user_id":"([^"]+)"')
		end
	end
	assert_equal(summary_user, "user-alpha",
		"the owed summary must land attributed to the actor it was built under")
	assert_equal(summary_session, original_session,
		"the owed summary must keep its build-time session")
	assert_equal(post_switch_user, "user-beta",
		"post-switch events carry the new actor")
	storage.reset()
end

-- With a verified user, an owed summary snapshotted to
-- another verified user is undrained event work a credential minted for
-- the incoming user cannot vouch for — identify() refuses (events_pending,
-- the same pending-work family as queued/in-flight/spooled events) until
-- the owed entry drains; the drained summary lands under the original
-- actor and the switch then proceeds.
local function test_identify_refused_while_owed_summary_pending_mode_b()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:identify("user-alpha"))
	assert_true(client:session_start())
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)

	-- Async transport: the flush parks the summary owed (full queue at build
	-- time), reports pending, and the held batch settles WITHOUT draining
	-- it — the production window between flushes.
	local held, restore_http = hold_http_requests()
	assert_equal(client:flush(), false)
	assert_equal(#client.owed_summaries, 1)
	release_held_request(held)
	restore_http()
	assert_equal(#client.queue.items, 0,
		"only the owed snapshot remains undrained")
	assert_equal(client.in_flight_batch, nil)

	local ok, err = client:identify("user-beta")
	assert_equal(ok, false,
		"Mode B must refuse the switch while an owed summary is snapshotted to another user")
	assert_equal(err, "events_pending")
	assert_equal(client.user_id, "user-alpha", "the refused switch must not apply")

	-- The host recourse: flush first (drains the owed summary under the
	-- original actor), then re-identify.
	assert_true(client:flush())
	assert_equal(#client.owed_summaries, 0)
	local summary_user = nil
	for i = 1, #requests do
		local body = requests[i].body or ""
		if string.find(body, '"event_name":"perf_summary"', 1, true) then
			summary_user = string.match(body, '"user_id":"([^"]+)"')
		end
	end
	assert_equal(summary_user, "user-alpha")
	assert_true(client:identify("user-beta"), "the drained pipeline admits the switch")
	storage.reset()
end

-- With a verified user, owed summaries are pending
-- old-anon work that sits outside the queue (their built envelopes carry
-- the old anon verbatim), so set_anonymous_id refuses like it does for
-- queued/in-flight/spooled work until they drain.
local function test_set_anonymous_id_rejected_while_owed_summary_pending_mode_b()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:session_start())
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	local original_anon = client.anonymous_id

	-- Async transport: the owed summary outlives the flush (held batch
	-- settles without draining it) — the state the rotation guard must see.
	local held, restore_http = hold_http_requests()
	assert_equal(client:flush(), false)
	assert_equal(#client.owed_summaries, 1)
	release_held_request(held)
	restore_http()
	assert_equal(#client.queue.items, 0)
	assert_equal(client.in_flight_batch, nil)

	local ok, err = client:set_anonymous_id("anon-rotated-example")
	assert_equal(ok, false,
		"Mode B must refuse rotation while an owed summary carries the old anon")
	assert_equal(err, "events_pending")
	assert_equal(client.anonymous_id, original_anon, "the refused rotation must not apply")

	assert_true(client:flush())
	assert_equal(#client.owed_summaries, 0)
	local summary_anon = nil
	for i = 1, #requests do
		local body = requests[i].body or ""
		if string.find(body, '"event_name":"perf_summary"', 1, true) then
			summary_anon = string.match(body, '"anonymous_id":"([^"]+)"')
		end
	end
	assert_equal(summary_anon, original_anon,
		"the drained summary carries the anon it was built under")
	assert_true(client:set_anonymous_id("anon-rotated-example"),
		"the drained pipeline admits the rotation")
	storage.reset()
end

-- flush() treats newly owed summaries as ITS OWN
-- pending work. Building summaries against a full queue used to park them
-- owed while the same flush drained the queue and returned true — a Mode B
-- caller following the documented flush-then-re-identify recourse hit
-- events_pending right after a "successful" flush, and outside
-- shutdown/persist the built summary sat memory-only until another explicit
-- flush. The loop now re-drains owed entries into the room it frees and only
-- reports success once nothing stays owed. A smaller fix pinned alongside: the
-- refuse→owe→deliver cycle counts the summary once as published, never as
-- dropped — the denial wipe is the one point where an owed summary counts
-- as a real loss.
local function test_flush_drains_owed_summaries_within_same_call()
	reset()
	storage.reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:session_start())
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	client:observe_ping_ms(42)
	assert_equal(#client.queue.items, 1, "the single-slot queue is full at build time")

	assert_true(client:flush(),
		"the flush is only successful once it drained what it built")
	assert_equal(#client.owed_summaries, 0,
		"no summary may stay owed past a successful flush")
	assert_equal(#client.queue.items, 0)
	local sent = {}
	for i = 1, #requests do
		for name in string.gmatch(requests[i].body or "", '"event_name":"([^"]+)"') do
			sent[name] = true
		end
	end
	assert_true(sent["app.session_started"] ~= nil)
	assert_true(sent["perf_summary"] ~= nil,
		"the refused perf summary must deliver within the same flush call")
	assert_true(sent["network_summary"] ~= nil,
		"the refused network summary must deliver within the same flush call")
	assert_equal(client:snapshot().dropped, 0,
		"owed retention must never leave the queue_full refusal counted dropped")
	assert_equal(client:snapshot().published, 3,
		"each summary counts exactly once, as published")
	-- The Mode B recourse, end to end: a successful flush leaves no owed
	-- work, so identify-after-flush proceeds immediately.
	assert_true(client:identify("user-after-flush"),
		"the documented flush-then-re-identify flow must succeed")

	-- The one terminal loss point still counts: a denial wipes an owed
	-- summary as a real drop. Park one owed via the async window, then deny.
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	assert_true(client:track("refill_slot"))
	local held, restore_http = hold_http_requests()
	assert_equal(client:flush(), false)
	assert_equal(#client.owed_summaries, 1)
	assert_equal(client:snapshot().dropped, 0,
		"the owed snapshot is retention, not loss")
	release_held_request(held)
	restore_http()
	assert_true(client:set_consent(false))
	assert_equal(#client.owed_summaries, 0)
	assert_equal(client:snapshot().dropped, 1,
		"the denial wipe is where an owed summary becomes a counted drop")
	storage.reset()
end

-- persist() captures the WHOLE remnant in one
-- durable write. Direct-spooling still-owed summaries in a second append
-- used to evict just-captured queue/in-flight envelopes on a near-full
-- spool (oldest first) while only the second write's own batch was
-- survivor-checked — a focus-loss persist reported durability over an
-- evicted remnant. One write sized against the caps as a whole either
-- captures everything or reports spool_persist_failed truthfully.
local function test_persist_single_write_keeps_whole_remnant_under_caps()
	-- Direction 1 — the remnant fits the caps: persist() claims durability
	-- and a relaunch re-sends every envelope it claimed.
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
	})))
	assert_true(client:session_start())
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	client:observe_ping_ms(42)
	assert_equal(client:flush(), false, "offline: the batch is retained")
	assert_equal(#client.owed_summaries, 2, "both built summaries are owed")
	assert_true(client:track("filler_event"))

	assert_true(client:persist(),
		"a remnant within the caps may be claimed durable")
	local record = stored_spool_record(stores)
	assert_true(record ~= nil)
	assert_equal(#record.events, 4,
		"one write captured in-flight + queue + both owed summaries")
	reset()
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_true(relaunch:flush())
	local resent = {}
	for i = 1, #requests do
		for name in string.gmatch(requests[i].body or "", '"event_name":"([^"]+)"') do
			resent[name] = true
		end
	end
	assert_true(resent["app.session_started"] ~= nil,
		"nothing persist() claimed durable may be lost across the relaunch")
	assert_true(resent["filler_event"] ~= nil)
	assert_true(resent["perf_summary"] ~= nil)
	assert_true(resent["network_summary"] ~= nil)
	restore()
	storage.reset()

	-- Direction 2 — spool_max_events = 2 cannot hold the four-envelope
	-- remnant: appending the owed summaries evicts the just-captured
	-- queue/in-flight envelopes, so persist() must refuse to claim
	-- durability (pre-fix, the second append's own survivor check passed
	-- and the call returned success over the evicted remnant).
	reset()
	storage.reset()
	stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local capped = assert(sdk.new(config({
		buffer_size = 1,
		flush_interval_seconds = 9999,
		spool_max_events = 2,
	})))
	assert_true(capped:session_start())
	sampling.sample_frame(capped.perf, 0.016)
	sampling.sample_frame(capped.perf, 0.020)
	capped:observe_ping_ms(42)
	assert_equal(capped:flush(), false)
	assert_equal(#capped.owed_summaries, 2)
	assert_true(capped:track("filler_event"))

	local ok, err = capped:persist()
	assert_equal(ok, false,
		"a capped-out remnant must not be claimed durable")
	assert_equal(err, "spool_persist_failed")
	restore()
	storage.reset()
end

-- Denial-marker gap (folded from the godot#1 fleet finding):
-- with a persisted grant on disk, a denial whose identity persist FAILED
-- only surfaced consent_persist_failed — an app exit before a successful
-- retry made the next init() restore GRANTED and events flowed against an
-- explicit revocation. set_consent now writes a write-ahead denial marker
-- BEFORE the identity write; init imposes a present marker over any
-- restored record for its actor, consolidates the record, and retires the
-- marker only once the record durably holds the denial.
local function test_denial_marker_imposes_over_stale_granted_record()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "granted")
	local actor = client.anonymous_id
	-- The identity write starts failing; the marker file still works.
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then
			return false
		end
		return real_save(path, record)
	end
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "consent_persist_failed")
	local identity_path = nil
	local marker_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_path = path
		elseif path:sub(-15) == "-consent-denial" then
			marker_record = record
		end
	end
	assert_equal(stores[identity_path].consent_analytics, "granted",
		"the stale record still carries the pre-denial grant — the exact gap")
	assert_true(marker_record ~= nil and marker_record.consent_analytics == "denied",
		"the write-ahead marker durably witnesses the denial")
	assert_equal(marker_record.anonymous_id, actor,
		"the marker is scoped to the denying actor")

	-- Simulated app exit; storage heals for the next launch. The relaunch
	-- must impose the marker over the restored granted record.
	sys.save = real_save
	reset()
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "denied",
		"the marker must impose the denial over the stale granted record")
	local tok, terr = relaunch:track("post_denial_event")
	assert_equal(tok, false)
	assert_equal(terr, "consent_denied")
	-- Consolidation on that same boot: the record converged and the marker
	-- retired.
	assert_equal(stores[identity_path].consent_analytics, "denied",
		"consolidation must converge the identity record")
	local retired = nil
	for path, record in pairs(stores) do
		if path:sub(-15) == "-consent-denial" then
			retired = record
		end
	end
	assert_true(retired ~= nil and next(retired) == nil,
		"the healed record retires the marker")
	-- Relaunch after the heal: denied purely from the record, no marker.
	local third = assert(sdk.restart(relaunch, config({ flush_interval_seconds = 9999 })))
	assert_equal(third.consent_state, "denied",
		"after the heal the record alone carries the denial")
	restore()
	storage.reset()
end

-- Denial marker: the denied_forced_minor flavor survives the marker path
-- — the imposed boot state is the band-forced denial, not a generic one.
local function test_denial_marker_preserves_forced_minor_flavor()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then
			return false
		end
		return real_save(path, record)
	end
	local ok, err, warning = client:set_consent("denied_forced_minor")
	assert_equal(ok, true)
	assert_equal(warning, "consent_persist_failed")
	sys.save = real_save
	reset()
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "denied_forced_minor",
		"the marker must carry the denial flavor through the relaunch")
	restore()
	storage.reset()
end

-- Denial marker, actor scope: a marker witnesses ITS OWN actor's denial.
-- A fresh identity (configured override replacing a different persisted
-- actor) never inherits it — no manufactured decision — and the foreign
-- marker is NOT silently deleted while its own actor's record is
-- unresolved.
local function test_foreign_actor_denial_marker_stays_inert_and_undeleted()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	local old_anon = client.anonymous_id
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then
			return false
		end
		return real_save(path, record)
	end
	local ok, _, warning = client:set_consent(false)
	assert_equal(ok, true, "the denial applies despite the failed identity write")
	assert_equal(warning, "consent_persist_failed", "the denial persist fails, arming the marker")
	sys.save = real_save

	reset()
	local fresh = assert(sdk.restart(client, config({
		flush_interval_seconds = 9999,
		anonymous_id = "anon-override-fresh",
	})))
	assert_equal(fresh.consent_state, "unknown",
		"a foreign-actor marker must never manufacture a decision")
	local marker_record = nil
	for path, record in pairs(stores) do
		if path:sub(-15) == "-consent-denial" then
			marker_record = record
		end
	end
	assert_true(marker_record ~= nil and marker_record.consent_analytics == "denied",
		"the foreign marker must stay on disk for its own actor")
	assert_equal(marker_record.anonymous_id, old_anon)
	restore()
	storage.reset()
end

-- Denial marker, belt leg: a RETAINED (undelivered) denial receipt for
-- this actor stamped strictly newer than the restored record's decision
-- blocks a granted restore — the cheap cross-check for trails where the
-- marker is gone. Strictness pinned both ways: an older receipt (a
-- deny-then-grant whose denial receipt is still undelivered) never flips a
-- genuinely newer grant.
local function test_newer_denial_receipt_blocks_granted_restore()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-belt-example",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "belt-denial-key",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-belt-example",
		kind = "anon",
		decided_at = "2026-07-02T00:00:00.000Z",
		categories = { analytics = false },
		reason = "denied_forced_minor",
		anonymous_id = "anon-belt-example",
	} }) ~= false)
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied_forced_minor",
		"a strictly newer retained denial receipt must block the granted restore")
	local tok, terr = client:track("post_belt_event")
	assert_equal(tok, false)
	assert_equal(terr, "consent_denied")
	local identity_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil
			and identity_record.consent_analytics == "denied_forced_minor",
		"the belt converges the record for the next boot")
	restore()
	storage.reset()

	-- Counter-direction: the same receipt against a NEWER grant stamp.
	reset()
	storage.reset()
	stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-belt-example",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-03T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "belt-denial-key",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-belt-example",
		kind = "anon",
		decided_at = "2026-07-02T00:00:00.000Z",
		categories = { analytics = false },
		anonymous_id = "anon-belt-example",
	} }) ~= false)
	local granted_client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(granted_client.consent_state, "granted",
		"an older denial receipt must not flip a genuinely newer grant")
	restore()
	storage.reset()
end

-- A whole-second stamp from a previous version can leave the belt's
-- strictly-newer stamp comparison unable to break the tie when the denial's
-- marker AND record writes both failed — relaunch restored the stale grant
-- over the denial's only durable evidence, its retained receipt. The
-- monotonic decision seq breaks the tie fail-closed, and the mint floor
-- restored from retained receipts keeps a subsequent same-second re-grant
-- strictly above the denial, so the newest decision stays in charge
-- through the whole tie chain.
local function test_same_second_denial_tie_imposes_fail_closed()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local clock = require "shardpilot.clock"
	local real_iso = clock.iso_utc
	local frozen = real_iso()
	clock.iso_utc = function() return frozen end
	-- Receipts must stay RETAINED (undelivered) — they are the denial's only
	-- durable witness in this scenario.
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:set_consent(true), "the grant records and persists")
	-- Same second: the denial's marker AND record writes both fail; only the
	-- receipt append lands.
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" or path:sub(-15) == "-consent-denial" then
			return false
		end
		return real_save(path, record)
	end
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "consent_persist_failed")
	sys.save = real_save
	local identity_path = nil
	for path in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_path = path
		end
	end
	assert_equal(stores[identity_path].consent_analytics, "granted",
		"the stale record still carries the same-second pre-denial grant — the exact tie")
	assert_equal(stores[identity_path].consent_decided_at, frozen,
		"the tie is real: both decisions share the second-precision stamp")
	-- Simulated exit + relaunch over healed storage: the retained receipt's
	-- higher decision seq must impose the denial over the same-stamp grant.
	reset()
	next_status = 500
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "denied",
		"the same-second denial must impose fail-closed via its higher seq")
	local tok, terr = relaunch:track("post_tie_event")
	assert_equal(tok, false)
	assert_equal(terr, "consent_denied")
	assert_equal(stores[identity_path].consent_analytics, "denied",
		"the belt converges the record with the denial's pair")
	-- The mint floor restored from the retained receipts: a STILL
	-- same-second re-grant mints strictly above the denial's seq and
	-- outranks it at the next boot.
	assert_true(relaunch:set_consent(true), "the same-second re-grant records")
	reset()
	next_status = 500
	local third = assert(sdk.restart(relaunch, config({ flush_interval_seconds = 9999 })))
	assert_equal(third.consent_state, "granted",
		"the re-grant's higher seq keeps the newest decision in charge")
	clock.iso_utc = real_iso
	restore()
	storage.reset()
end

-- The device clock goes back a day between two answers of the player, with a
-- restart in between or without. The new answer is dated after the old one all
-- the same: the service keeps the later of the two, and so does the next launch
-- when the refusal's own record could not be written.
local function test_a_new_answer_is_later_than_the_one_before_it()
	for _, case in ipairs({ { true, false }, { true, true }, { false, false }, { false, true } }) do
		local first, restarted = case[1], case[2]
		reset()
		storage.reset()
		local _, restore = install_stub_sys_storage()
		local previous_socket = socket
		socket = { now = 1789905600.5, gettime = function() return socket.now end }
		next_status = 500 -- the receipts stay on the device
		local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
		assert_true(client:set_consent(first))
		socket.now = socket.now - 86400
		if restarted then client = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 }))) end
		local real_save = sys.save
		sys.save = function(path, record)
			if first and (path:sub(-9) == "-identity" or path:sub(-15) == "-consent-denial") then return false end
			return real_save(path, record)
		end
		assert_true(client:set_consent(not first))
		sys.save = real_save
		local outbox = client.consent_outbox
		assert_equal(#outbox, 2)
		assert_true(outbox[2].decided_at > outbox[1].decided_at, outbox[2].decided_at .. " after " .. outbox[1].decided_at)
		local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
		assert_equal(relaunch.consent_state, first and "denied" or "granted")
		socket = previous_socket
		restore()
		storage.reset()
	end
end

-- The counter-directions of the tie-break: a same-stamp denial receipt with
-- a LOWER seq (an undelivered deny superseded by a same-second re-grant
-- whose record landed) must NOT flip the grant, and legacy same-stamp data
-- (no seq anywhere — both sides backfill 0) keeps the pre-seq strict-stamp
-- no-impose outcome.
local function test_same_second_regrant_outranks_undelivered_denial()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-tie-example",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-04T00:00:00Z",
		consent_decision_seq = 2,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "tie-denial-key",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-tie-example",
		kind = "anon",
		decided_at = "2026-07-04T00:00:00Z",
		decision_seq = 1,
		categories = { analytics = false },
		anonymous_id = "anon-tie-example",
	} }) ~= false)
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "granted",
		"a same-stamp denial with a LOWER seq must not flip the re-granted record")
	restore()
	storage.reset()

	reset()
	storage.reset()
	stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-tie-example",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-04T00:00:00Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "tie-legacy-key",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-tie-example",
		kind = "anon",
		decided_at = "2026-07-04T00:00:00Z",
		categories = { analytics = false },
		anonymous_id = "anon-tie-example",
	} }) ~= false)
	local legacy = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(legacy.consent_state, "granted",
		"legacy same-stamp data keeps the pre-seq strict-stamp outcome")
	restore()
	storage.reset()
end

-- a marker from an earlier denial whose grant-side
-- retirement failed used to be imposed UNCONDITIONALLY at the next boot,
-- overriding the newer successfully-persisted grant. The imposition now
-- compares decision pairs: a marker the record strictly supersedes is
-- retired, never imposed; the genuine direction (marker pair newer) still
-- imposes.
local function test_stale_denial_marker_never_beats_newer_grant()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-stale-marker",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-05T00:00:00Z",
		consent_decision_seq = 2,
	}))
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied",
		anonymous_id = "anon-stale-marker",
		decided_at = "2026-07-05T00:00:00Z",
		decision_seq = 1,
	}))
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "granted",
		"a stale denial marker must never override a newer durable grant")
	local marker = storage.load_consent_denial_marker(identity_scope)
	assert_true(type(marker) ~= "table" or next(marker) == nil,
		"the superseded marker is retired at boot")
	restore()
	storage.reset()

	-- The genuine direction stays imposed: the marker pair strictly newer
	-- than the record's (same second, higher seq).
	reset()
	storage.reset()
	stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-stale-marker",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-05T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied",
		anonymous_id = "anon-stale-marker",
		decided_at = "2026-07-05T00:00:00Z",
		decision_seq = 2,
	}))
	local imposed = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(imposed.consent_state, "denied",
		"a genuinely newer same-second marker still imposes")
	restore()
	storage.reset()
end

-- the unreadable-marker fail-closed state is memory-only
-- by design — but the anonymous-id self-heal rewrite used to persist it,
-- durably overwriting a real granted record off an unreadable file. The
-- rewrite is now skipped while the unreadable imposition is in effect; the
-- heal re-runs once the marker is readable again.
local function test_unreadable_marker_fail_closed_stays_transient()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = string.rep("x", 600),
		consent_analytics = "granted",
	}))
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "granted",
		anonymous_id = "anon-not-a-denial",
	}))
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied",
		"an unreadable/malformed marker fails closed over the granted restore")
	local tok, terr = client:track("gated_event")
	assert_equal(tok, false)
	assert_equal(terr, "consent_denied")
	local identity_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil
			and identity_record.consent_analytics == "granted",
		"the transient fail-closed state never rewrites the granted record — not even through the anon self-heal")
	-- The marker heals: the next launch restores the real grant and
	-- completes the deferred self-heal.
	assert_true(storage.clear_consent_denial_marker(identity_scope))
	reset()
	local healed = assert(sdk.restart(client, config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(healed.consent_state, "granted",
		"the healed launch restores the real decision — the imposition was transient")
	restore()
	storage.reset()
end


-- a denial receipt whose POST is IN FLIGHT used to
-- satisfy the shutdown witness check — but its own acknowledgment prunes it
-- from the durable outbox, possibly after teardown already finalized on its
-- evidence, leaving the stale granted record alone for the next launch. An
-- in-flight receipt no longer witnesses; the shutdown refusal holds until a
-- settled witness (record, marker, or a retained NON-in-flight receipt)
-- exists.
local function test_shutdown_refuses_while_witness_receipt_in_flight()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-inflight-witness",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "granted")
	-- Break BOTH denial writes, hold the wire: the receipt appends durably
	-- and goes IN FLIGHT with no other witness anywhere.
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" or path:sub(-15) == "-consent-denial" then
			return false
		end
		return real_save(path, record)
	end
	local held, restore_http = hold_http_requests()
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "consent_persist_failed")
	assert_equal(#held, 1, "the denial receipt is on the wire")
	-- The in-flight receipt must NOT count as the denial's durable witness:
	-- shutdown stays refusable until a settled witness exists.
	local sok, serr = client:shutdown()
	assert_equal(sok, false,
		"shutdown must refuse while the only witness is in flight")
	assert_equal(serr, "consent_pending")
	-- The ack lands with storage still broken: the receipt leaves the
	-- outbox, the handoff marker attempt fails, the pendings stay armed —
	-- shutdown keeps refusing over the witness gap.
	release_held_request(held)
	restore_http()
	local sok2, serr2 = client:shutdown()
	assert_equal(sok2, false, "no witness landed anywhere — still refused")
	assert_equal(serr2, "consent_pending")
	-- Storage heals: the shutdown retry persists the record and finalizes.
	sys.save = real_save
	assert_true(client:shutdown(), "the healed retry persists the denial and finalizes")
	local identity_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil and identity_record.consent_analytics == "denied",
		"the denial is durable at teardown")
	restore()
	storage.reset()
end

-- when the ack prunes a denial
-- receipt while the record AND marker writes are still owed, the prune
-- consumes the only durable evidence — so the ack path now retries the
-- marker write (the CURRENT decision's pair) before removing the receipt.
local function test_ack_prune_hands_witness_to_marker()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- NB the harness clock starts near the epoch, so the live-minted
	-- denial's stamp must be able to EXCEED the seeded record stamp — a
	-- 2026 seed here would make the stale-marker guard (correctly)
	-- retire the handed-off marker as record-superseded.
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-handoff-witness",
		consent_analytics = "granted",
		consent_decided_at = "1970-01-01T00:00:01Z",
		consent_decision_seq = 1,
	}))
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" or path:sub(-15) == "-consent-denial" then
			return false
		end
		return real_save(path, record)
	end
	local held, restore_http = hold_http_requests()
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "consent_persist_failed")
	-- The marker path heals while the POST is on the wire (the identity
	-- store stays broken): the ack's handoff must land the marker before
	-- consuming the receipt.
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then
			return false
		end
		return real_save(path, record)
	end
	release_held_request(held)
	restore_http()
	local marker = storage.load_consent_denial_marker(identity_scope)
	assert_true(type(marker) == "table" and marker.consent_analytics == "denied",
		"the ack handoff writes the marker before pruning the receipt")
	assert_equal(#storage.load_consent_outbox(identity_scope), 0,
		"the acknowledged receipt left the durable outbox")
	-- Simulated process death (no shutdown); full heal; relaunch: the
	-- marker — the handed-off witness — imposes the denial over the stale
	-- granted record.
	sys.save = real_save
	reset()
	local relaunch = assert(sdk.restart(client, config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "denied",
		"the handed-off marker imposes the denial after the receipt is gone")
	restore()
	storage.reset()
end

-- when the belt's convergence write fails, the retained
-- denial receipt — the decision's only durable proof — still dispatches and
-- leaves the outbox, so the next launch would restore the stale grant with
-- no witness anywhere. The failed convergence now writes the write-ahead
-- marker (with the receipt's decision pair) as the receipt-independent
-- witness and arms the shutdown pending flags.
local function test_belt_convergence_failure_writes_marker_witness()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-belt-witness",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-06T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "belt-witness-denial",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-belt-witness",
		kind = "anon",
		decided_at = "2026-07-06T00:00:01Z",
		decision_seq = 2,
		categories = { analytics = false },
		anonymous_id = "anon-belt-witness",
	} }) ~= false)
	-- The identity store is broken at boot: the belt imposes the denial,
	-- its convergence write fails, and the receipt delivers (202) and
	-- leaves the outbox.
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then
			return false
		end
		return real_save(path, record)
	end
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied",
		"the belt imposes the retained denial")
	local marker = storage.load_consent_denial_marker(identity_scope)
	assert_true(type(marker) == "table" and marker.consent_analytics == "denied"
			and marker.decision_seq == 2,
		"the failed convergence writes the marker witness carrying the receipt's pair")
	local outbox = storage.load_consent_outbox(identity_scope)
	assert_equal(#outbox, 0, "the delivered receipt left the durable outbox")
	local identity_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil and identity_record.consent_analytics == "granted",
		"the stale granted record still sits on disk — the marker is the only witness left")
	-- Heal and relaunch: the marker imposes the denial and converges.
	sys.save = real_save
	reset()
	local relaunch = assert(sdk.restart(client, config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "denied",
		"the marker witness imposes the denial after the receipt is gone")
	restore()
	storage.reset()
end

-- Denial marker, teardown leg: shutdown() refuses (consent_pending
-- family) while the latest denial has NO durable witness anywhere — record
-- write failed, marker write failed, and the receipt already delivered and
-- left the outbox (a delivered receipt proves nothing to the next boot).
-- The refusal retries both writes first, so a recovered store converges and
-- finalizes. Residual, documented: a process KILL before any durable write
-- lands is data-free loss no client-side ordering can close.
local function test_shutdown_refuses_denial_with_no_durable_witness()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "granted")
	-- Identity AND marker writes fail; the outbox works, and the receipt
	-- DELIVERS (202) — so it leaves the outbox and nothing durable
	-- witnesses the denial.
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" or path:sub(-15) == "-consent-denial" then
			return false
		end
		return real_save(path, record)
	end
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "consent_persist_failed")
	assert_equal(#client.consent_outbox, 0,
		"the receipt delivered and left the outbox")

	local down, derr = client:shutdown("app_final")
	assert_equal(down, false,
		"shutdown must refuse a denial with no durable witness")
	assert_equal(derr, "consent_pending")

	-- Storage recovers: the shutdown retry converges the record, retires
	-- the marker debt, and finalizes.
	sys.save = real_save
	assert_true(client:shutdown("app_final"),
		"the retried teardown lands the record and completes")
	local identity_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil
			and identity_record.consent_analytics == "denied",
		"the retried teardown must leave the denial durable")
	restore()
	storage.reset()
end

-- Mode B anon rotation waits for pending spooled work the same way it waits
-- for queued/in-flight events: the spooled envelopes carry the historic anon.
local function test_set_anonymous_id_rejected_while_spool_pending_mode_b()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local first = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(first:identify("user-example"))
	assert_true(first:track("spooled_before_rotation"))
	assert_equal(first:flush(), false)

	reset()
	local second = assert(sdk.restart(first, config({ flush_interval_seconds = 9999 })))
	assert_equal(#second.spool_batches, 1)
	local ok, err = second:set_anonymous_id("anon-rotated")
	assert_equal(ok, false)
	assert_equal(err, "events_pending")

	assert_true(second:flush())
	assert_equal(#second.spool_batches, 0)
	assert_true(second:set_anonymous_id("anon-rotated"), "rotation allowed once the spool drained")
	assert_equal(second:get_anonymous_id(), "anon-rotated")

	-- Mode A has no token binding, so rotation stays allowed while spooled
	-- work is pending (the guard must not over-restrict).
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_true(seeder:identify("user-example"))
	assert_true(seeder:track("spooled_mode_a"))
	assert_equal(seeder:flush(), false)
	reset()
	local mode_a = assert(sdk.restart(seeder, config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(#mode_a.spool_batches, 1)
	assert_true(mode_a:set_anonymous_id("anon-a-rotated"), "Mode A allows rotation while the spool is pending")
	storage.reset()
end

-- When the caps evict part of the remnant being captured itself (not just
-- older entries), the capture is NOT complete — shutdown() must keep the old
-- failure contract instead of finalizing over silently lost events.
local function test_shutdown_fails_when_remnant_evicted_by_caps()
	reset()
	storage.reset()
	seed_granted_consent()
	local _, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		spool_max_events = 1,
		token_provider = function(callback)
			-- no token: the final flush cannot deliver, forcing the spool path
			callback(nil, nil, "token unavailable")
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:track("evicted_one"))
	assert_true(client:track("evicted_two"))

	-- the remnant is [evicted_one, evicted_two, session_end]; the 1-entry cap
	-- keeps only the newest (session_end), so the capture is incomplete
	local ok = client:shutdown("app_final")
	assert_equal(ok, false, "an evicted remnant must not report durable capture")
	assert_equal(client.initialized, true)
	assert_equal(client:snapshot().spooled, 1, "only the surviving envelope counts as spooled")
	assert_equal(client:snapshot().spool_evicted, 2)
	local leftover = storage.load_spool(spool_scope)
	assert_equal(#leftover, 1, "the cap holds; the newest envelope survived")
	assert_equal(leftover[1].event_name, "app.session_ended")

	-- the in-memory copy is intact: recovery delivers everything and clears
	client.config.token_provider = function(callback)
		callback("late-token", nil, nil)
	end
	assert_true(client:shutdown("app_final"))
	assert_equal(#storage.load_spool(spool_scope), 0)
	restore()
	storage.reset()
end

-- Mode B tokens bind the CURRENT anonymous ID, so an init-time anonymous_id
-- override drops spooled envelopes carrying the previous identity (they would
-- be rejected on every re-send); Mode A keeps and re-sends them unchanged.
-- The in-spool identity drop applies to GRANTED launches whose anonymous id
-- changed without an override mismatch (a config override replacing a
-- different persisted actor boots a FRESH identity and purges the spool
-- outright — test_anonymous_override_mismatch_boots_fresh_identity). The
-- reachable trigger here is the identity self-heal: a stored anonymous id
-- that fails validation (corrupt/oversized) is replaced by a fresh mint
-- while this install's persisted grant restores — under Mode B the historic
-- envelopes could never send (the minted token binds the CURRENT anon) and
-- drop at load; Mode A has no token binding and re-sends them verbatim.
function spool_tests.identity_mismatch_dropped_mode_b_kept_mode_a()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local first = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(first:track("historic_anon_event"))
	assert_equal(first:flush(), false)
	assert_equal(#first.spool_record, 1)
	-- Corrupt the persisted anonymous id (oversized fails validation); the
	-- persisted grant survives, so the healed launch is still granted.
	local corrupt = storage.load(identity_scope) or {}
	corrupt.anonymous_id = string.rep("x", 513)
	assert_true(storage.save(identity_scope, corrupt))

	reset()
	local issues = {}
	local second = assert(sdk.restart(first, config({
		flush_interval_seconds = 9999,
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_equal(second.consent_state, "granted",
		"the self-healed launch restores this install's decision")
	assert_not_equal(second.anonymous_id, first.anonymous_id)
	assert_equal(#second.spool_batches, 0, "mismatched envelopes must not load for re-send")
	assert_equal(#storage.load_spool(spool_scope), 0, "mismatched envelopes must leave the record")
	assert_equal(#issues, 1)
	assert_equal(issues[1].scope, "spool")
	assert_equal(issues[1].status, "dropped")
	assert_equal(issues[1].code, "identity_changed")
	assert_equal(issues[1].count, 1)
	assert_true(second:flush())
	assert_equal(#requests, 0, "nothing re-sends after the identity change")

	-- Mode A: no token binding — historic-identity envelopes re-send verbatim
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_true(seeder:track("historic_mode_a_event"))
	assert_equal(seeder:flush(), false)
	local historic_anon = seeder.anonymous_id
	local corrupt_a = storage.load(identity_scope) or {}
	corrupt_a.anonymous_id = string.rep("y", 513)
	assert_true(storage.save(identity_scope, corrupt_a))
	reset()
	local mode_a = assert(sdk.restart(seeder, config_mode_a({
		flush_interval_seconds = 9999,
	})))
	assert_equal(mode_a.consent_state, "granted")
	assert_equal(#mode_a.spool_batches, 1, "Mode A keeps historic-identity envelopes")
	assert_true(mode_a:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"anonymous_id":"' .. historic_anon .. '"')
	assert_contains(requests[1].body, '"event_name":"historic_mode_a_event"')
	storage.reset()
end

-- Without the save-file API the spool falls back to process memory, which is
-- NOT durable: shutdown()/persist() must keep the old failure contract even
-- with the spool enabled.
local function test_shutdown_without_durable_backend_keeps_old_contract()
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("memory_only_event"))
	local ok = client:shutdown("app_final")
	assert_equal(ok, false, "a memory-only spool write is not durable capture")
	assert_equal(client.initialized, true)

	local persist_ok, persist_err = client:persist()
	assert_equal(persist_ok, false)
	assert_equal(persist_err, "spool_persist_failed")

	-- in-process recovery still works: the retained batch delivers and clears
	next_status = 202
	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)
	storage.reset()
end

-- Disabling the spool clears a record persisted by an earlier configuration:
-- nothing lingers on disk, and a later re-enable starts clean.
local function test_disabled_spool_clears_persisted_record_at_init()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(seeder:track("left_on_disk"))
	assert_equal(seeder:flush(), false)
	assert_equal(#storage.load_spool(spool_scope), 1)

	reset()
	local disabled = assert(sdk.restart(seeder, config({ flush_interval_seconds = 9999, spool_enabled = false })))
	assert_equal(#disabled.spool_batches, 0)
	assert_equal(#storage.load_spool(spool_scope), 0, "disabling the spool must clear the persisted record")

	reset()
	local reenabled = assert(sdk.restart(disabled, config({ flush_interval_seconds = 9999 })))
	assert_equal(#reenabled.spool_batches, 0, "a re-enabled spool starts clean")
	assert_true(reenabled:flush())
	assert_equal(#requests, 0)
	restore()
	storage.reset()
end

-- Break sys.save for spool writes only (identity writes keep working) and
-- return a function that heals it.
local function break_spool_saves()
	local real_save = sys.save
	local broken = true
	sys.save = function(path, record)
		if broken and path:sub(-6) == "-spool" then
			return false
		end
		return real_save(path, record)
	end
	return function()
		broken = false
	end
end

-- A failed durable purge at set_consent(false) must be reported, leave the
-- spool fail-closed, and be retried at later dispatch points until it lands.
local function test_set_consent_denied_reports_failed_spool_purge_and_retries()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("purge_me"))
	assert_equal(client:flush(), false)
	assert_equal(#storage.load_spool(spool_scope), 1)

	local heal = break_spool_saves()
	next_status = 202
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "spool_purge_failed")
	assert_equal(client.spool_purge_pending, true)
	assert_equal(#storage.load_spool(spool_scope), 1, "the record is still on disk")
	assert_equal(#client.spool_record, 0, "the in-memory spool is already cleared")
	assert_equal(#client.spool_batches, 0, "nothing may be pending for re-send")

	-- fail-closed: persist() reports the owed purge instead of touching the spool
	local persist_ok, persist_err = client:persist()
	assert_equal(persist_ok, false)
	assert_equal(persist_err, "spool_purge_failed")

	-- storage recovers: the next dispatch point (update-driven flush) lands it
	heal()
	client:update(client.config.flush_interval_seconds)
	assert_equal(client.spool_purge_pending, false)
	assert_equal(#storage.load_spool(spool_scope), 0, "the retried purge cleared the record")
	restore()
	storage.reset()
end

-- A failed purge at init (persisted denial) must never load or re-send the
-- record, and must keep retrying the purge until storage recovers.
local function test_init_purge_failure_fails_closed_and_retries()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(seeder:track("stale_after_denial"))
	assert_equal(seeder:flush(), false)
	assert_true(storage.save(spool_scope, { anonymous_id = seeder.anonymous_id, consent_analytics = "denied" }))

	reset()
	local heal = break_spool_saves()
	local client = assert(sdk.restart(seeder, config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied")
	assert_equal(client.spool_purge_pending, true)
	assert_equal(#client.spool_batches, 0, "a pending purge must never load the record")
	assert_equal(#client.spool_record, 0)
	client:flush()
	assert_equal(#requests, 0, "nothing may re-send while a purge is owed")
	assert_equal(#storage.load_spool(spool_scope), 1, "the record survives until the purge lands")

	heal()
	client:update(client.config.flush_interval_seconds)
	assert_equal(client.spool_purge_pending, false)
	assert_equal(#storage.load_spool(spool_scope), 0, "the retried init purge cleared the record")
	restore()
	storage.reset()
end

-- A failed ack-removal rewrite keeps the settled entries pending (mirror and
-- disk) and retries the rewrite at the next dispatch point, so the record
-- converges as soon as storage recovers.
local function test_failed_ack_removal_keeps_entries_and_retries_rewrite()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("acked_later"))
	assert_equal(client:flush(), false)
	assert_equal(#client.spool_record, 1)

	-- the batch is acknowledged but the removal rewrite fails
	local heal = break_spool_saves()
	next_status = 202
	assert_true(client:flush(), "the publish itself succeeded")
	assert_equal(#requests, 2)
	assert_equal(client.spool_rewrite_pending, true)
	assert_equal(#client.spool_record, 1, "the mirror keeps the settled entry while removal is pending")
	assert_equal(#storage.load_spool(spool_scope), 1, "the entry is still on disk")

	-- storage recovers: the retried rewrite settles the entry without waiting
	-- for an unrelated write or the next launch
	heal()
	client:update(client.config.flush_interval_seconds)
	assert_equal(client.spool_rewrite_pending, false)
	assert_equal(#client.spool_record, 0)
	assert_equal(#storage.load_spool(spool_scope), 0, "the retried rewrite removed the settled entry")
	restore()
	storage.reset()
end

-- The CURRENT caps are reapplied to a previously persisted record at load: a
-- lowered budget trims the oldest entries, durably.
local function test_loaded_record_reapplies_current_caps()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(seeder:identify("user-example"))
	assert_true(seeder:track("cap_one"))
	assert_true(seeder:track("cap_two"))
	assert_true(seeder:track("cap_three"))
	assert_equal(seeder:flush(), false)
	assert_equal(#storage.load_spool(spool_scope), 3)

	reset()
	local lowered = assert(sdk.restart(seeder, config({ flush_interval_seconds = 9999, spool_max_events = 1 })))
	assert_equal(#lowered.spool_record, 1, "the lowered cap trims the loaded record")
	assert_equal(lowered.spool_record[1].event_name, "cap_three", "the oldest entries are trimmed first")
	assert_equal(lowered:snapshot().spool_evicted, 2)
	assert_equal(#lowered.spool_batches, 1)
	assert_equal(#lowered.spool_batches[1], 1)
	local disk = storage.load_spool(spool_scope)
	assert_equal(#disk, 1, "the trim is durable")
	assert_equal(disk[1].event_name, "cap_three")
	restore()
	storage.reset()
end

-- A 429 Retry-After on a spooled batch stores the deadline with the record; a
-- relaunch inside the window defers the startup resend, an expired deadline
-- does not.
local function test_persisted_retry_after_defers_startup_resend()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 429
	next_response_headers = { ["retry-after"] = "600" }
	local first = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(first:identify("user-example"))
	assert_true(first:track("backpressured_event"))
	assert_equal(first:flush(), false)
	next_response_headers = nil
	local record = stored_spool_record(stores)
	assert_true(record ~= nil)
	assert_equal(#record.events, 1)
	assert_true(type(record.retry_after_until_ms) == "number", "the Retry-After deadline must be stored")
	assert_true(record.retry_after_until_ms > math.floor(socket.now * 1000), "the stored deadline lies in the future")

	-- relaunch inside the window: the startup resend waits it out
	reset()
	local second = assert(sdk.restart(first, config({ flush_interval_seconds = 9999 })))
	assert_equal(#second.spool_batches, 1)
	assert_true(second:publish_deferred(), "a still-future stored deadline must defer the resend")
	assert_equal(second:flush(), false)
	assert_equal(#requests, 0, "no resend inside the server-requested window")

	-- once the window passes, the resend proceeds and the ack clears the record
	second.publish_retry_after_ms = nil
	assert_true(second:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"backpressured_event"')
	assert_equal(#storage.load_spool(spool_scope), 0)

	-- an EXPIRED stored deadline does not delay the startup resend
	reset()
	storage.reset()
	local eligible = { event_id = "expired-e1", event_name = "expired_deadline_event", anonymous_id = "anon-x" }
	require("shardpilot.analytics_retry").start(eligible)
	assert_true(storage.save_spool(spool_scope, { eligible }, 500, 262144, 1000) ~= nil)
	local third = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(#third.spool_batches, 1)
	assert_true(not third:publish_deferred(), "an expired stored deadline must not defer")
	assert_true(third:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"event_name":"expired_deadline_event"')

	-- A shorter server Retry-After arriving while a LONGER client backoff is
	-- already armed must persist the SERVER's own deadline, not the effective
	-- wait. The two diverge exactly there: defer_publish keeps the later of
	-- the pair as the effective window, so persisting that stores a deadline
	-- the server never asked for — and the loader restores whatever it finds
	-- as SERVER-owned, which is the one kind an explicit flush may not
	-- bypass. A relaunch would then hold explicit flushes off for the
	-- remainder of OUR backoff, on the server's authority.
	--
	-- Folded in here rather than given its own function because the file is
	-- at Lua's 200-local ceiling for a main chunk, and this is the same
	-- subject: what the spool record's deadline means.
	reset()
	storage.reset()
	next_status = 500
	local backed_off = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(backed_off:identify("user-example"))
	assert_true(backed_off:track("backoff_then_hint_event"))
	assert_equal(backed_off:flush(), false)
	assert_true(backed_off.publish_retry_after_ms ~= nil, "a hint-less failure arms a client backoff")

	-- Stretch OUR backoff well past anything the server is about to ask for.
	local client_deadline = math.floor(socket.now * 1000) + 60000
	backed_off.publish_retry_after_ms = client_deadline

	-- An explicit flush bypasses a client-owned window; this one comes back
	-- with a much shorter server instruction.
	next_status = 429
	next_response_headers = { ["retry-after"] = "2" }
	assert_equal(backed_off:flush(), false)
	next_response_headers = nil

	assert_true(backed_off.publish_server_retry_after_ms ~= nil, "the server hint is recorded")
	assert_true(backed_off.publish_retry_after_ms >= client_deadline,
		"the effective wait is still the longer client backoff")
	assert_equal(backed_off.spool_retry_after_ms, backed_off.publish_server_retry_after_ms,
		"the record must carry the SERVER deadline, not the effective one")
	local overlapped = stored_spool_record(stores)
	assert_true(overlapped ~= nil)
	assert_true(overlapped.retry_after_until_ms < client_deadline,
		"persisting the effective deadline relaunches a client backoff as a server instruction")

	-- The relaunch is where that costs something: the restored deadline is
	-- server-owned by construction, so it holds explicit flushes off for
	-- exactly as long as the SERVER asked, and no longer.
	reset()
	local relaunched = assert(sdk.restart(backed_off, config({ flush_interval_seconds = 9999 })))
	assert_equal(#relaunched.spool_batches, 1)
	assert_true(relaunched.publish_server_retry_after_ms ~= nil,
		"the stored deadline restores as server-owned")
	assert_true(relaunched.publish_server_retry_after_ms < client_deadline,
		"the relaunch inherited our own backoff window as a server instruction")
	restore()
	storage.reset()
end

-- The denied/disabled init purge must run even when the record cannot be
-- read: a failed/corrupt read is not "nothing to purge" — the stale file
-- would otherwise survive and replay after a later grant/re-enable.
local function test_init_purge_runs_even_when_record_unreadable()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(seeder:track("stale_unreadable"))
	assert_equal(seeder:flush(), false)
	assert_equal(#stored_spool_record(stores).events, 1)
	assert_true(storage.save(spool_scope, { anonymous_id = seeder.anonymous_id, consent_analytics = "denied" }))

	-- clear the in-memory shadow and make the spool file unreadable, so a
	-- read-gated purge would see "nothing" while the stale file persists
	storage.reset()
	local real_load = sys.load
	sys.load = function(path)
		if path:sub(-6) == "-spool" then
			error("unreadable spool file")
		end
		return real_load(path)
	end
	reset()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied")
	assert_equal(client.spool_purge_pending, false)
	assert_equal(#stored_spool_record(stores).events, 0,
		"the stale record must be purged even when it cannot be read")
	sys.load = real_load
	restore()
	storage.reset()
end

-- A grant while a purge from an earlier revocation is still owed must not be
-- applied: the pending flag is memory-only, and a persisted grant would let a
-- relaunch replay the pre-revocation record. Revocation cleanup completes
-- before a new grant takes effect.
local function test_grant_blocked_until_owed_purge_lands()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("pre_denial_event"))
	assert_equal(client:flush(), false)

	local heal = break_spool_saves()
	next_status = 202
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "spool_purge_failed")
	assert_equal(#requests, 2, "the denial receipt is still reported")

	-- the grant is refused while the purge is owed; the persisted decision
	-- stays denied and no grant receipt goes out
	ok, err = client:set_consent(true)
	assert_equal(ok, false)
	assert_equal(err, "spool_purge_failed")
	assert_equal(client.consent_state, "denied", "the grant must not be applied")
	assert_equal(storage.load(spool_scope).consent_analytics, "denied",
		"the persisted decision must stay denied")
	assert_equal(#requests, 2, "no grant receipt while the purge is owed")

	-- a relaunch before the purge lands stays fail-closed: the persisted
	-- denial re-runs the purge at init and never loads the record
	local relaunch = assert(sdk.restart(client, config({ flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_state, "denied")
	assert_equal(relaunch.spool_purge_pending, true)
	assert_equal(#relaunch.spool_batches, 0)

	client = relaunch -- continue on the current launch
	-- storage recovers: the grant retries the purge, lands it, and applies
	heal()
	ok, err = client:set_consent(true)
	assert_true(ok, err)
	assert_equal(client.consent_state, "granted")
	assert_equal(client.spool_purge_pending, false)
	assert_equal(#storage.load_spool(spool_scope), 0)
	assert_equal(storage.load(spool_scope).consent_analytics, "granted")
	assert_equal(#requests, 3, "the applied grant is reported")
	restore()
	storage.reset()
end

-- A terminal rejection during the final flush drops the batch, so there is
-- nothing to spool: shutdown must surface the failure instead of finalizing
-- through a vacuously successful capture of nothing. A repeated shutdown()
-- call still completes teardown (the queue is already clean).
local function test_shutdown_surfaces_terminal_failure_not_vacuous_spool()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 400
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("terminally_rejected"))

	local ok = client:shutdown("app_final")
	assert_equal(ok, false, "a terminal final-flush failure must not report a clean teardown")
	assert_equal(client.initialized, true)
	assert_equal(#storage.load_spool(spool_scope), 0, "a permanent reject is never spooled")
	assert_equal(client:snapshot().dropped, 2, "the tracked event and session_end were dropped")
	assert_equal(#requests, 1)

	-- retrying shutdown completes normally, as before the spool existed
	next_status = 202
	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)
	assert_equal(#requests, 1, "nothing is left to send on the retry")
	restore()
	storage.reset()
end

-- ── consent-receipt outbox + denied_forced_minor ─────────────────────────────

local function stored_consent_outbox_record(stores)
	for path, record in pairs(stores) do
		if path:sub(-15) == "-consent-outbox" then
			return record, path
		end
	end
	return nil
end

-- In a forced-minor session the
-- ONLY analytics-plane request permitted on the wire is the
-- denied_forced_minor receipt POST to /v1/consent — asserted as EXACTLY one
-- captured request across init, the decision, gameplay-shaped SDK usage,
-- update ticks, flush, session teardown, and shutdown; zero batch requests.
local function test_ac8_forced_minor_sole_request_is_the_receipt()
	reset()
	storage.reset()
	-- init dark: no persisted decision — a consent-first client transmits
	-- nothing at construction
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-minor"))
	assert_equal(#requests, 0, "a dark init must produce zero requests")

	assert_true(client:set_consent("denied_forced_minor"))
	assert_equal(client.consent_state, "denied_forced_minor")

	-- the rest of the forced-minor session: everything analytics stays closed
	local ok, err = client:track("match_started")
	assert_equal(ok, false)
	assert_equal(err, "consent_denied", "forced minor gates exactly like denied")
	ok, err = client:session_start()
	assert_equal(ok, false)
	assert_equal(err, "consent_denied")
	client:observe_ping_ms(42)
	client:observe_disconnect("net_drop")
	client:update(client.config.flush_interval_seconds)
	client:update(client.config.flush_interval_seconds)
	assert_true(client:flush())
	assert_true(client:session_end("minor_session_end"))
	assert_true(client:shutdown("app_final"))

	-- exactly ONE request left the device: the consent receipt
	assert_equal(#requests, 1, "the sole permitted analytics-plane request is the receipt POST")
	local receipt = requests[1]
	assert_equal(receipt.url, "http://localhost:8080/v1/consent")
	assert_equal(receipt.method, "POST")
	assert_contains(receipt.body, '"categories":{"analytics":false}')
	assert_contains(receipt.body, '"reason":"denied_forced_minor"')
	assert_contains(receipt.body, '"actor_identifier":"user-minor"')
	assert_contains(receipt.body, '"kind":"user_verified"')
	assert_contains(receipt.body, '"idempotency_key":"')
	assert_contains(receipt.body, '"decided_at":"')
	-- the retention-metadata anon snapshot stored on the outbox entry never
	-- reaches the wire
	assert_not_contains(receipt.body, '"anonymous_id"')
	for _, request in ipairs(requests) do
		assert_not_contains(request.url, "/v1/events:batch")
	end
	assert_equal(client:snapshot().consent_recorded, 1)
	storage.reset()
end

-- denied_forced_minor is persisted, reloads as the same state, discards a
-- retained batch when it lands mid-flight, purges the durable spool exactly
-- like a denial, and an ordinary grant remains refused after restart.
local function test_forced_minor_persists_and_gates_like_denied()
	reset()
	storage.reset()
	seed_granted_consent()
	local _, restore = install_stub_sys_storage()

	next_status = 500
	local first = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(first:identify("user-example"))
	assert_true(first:track("pre_minor_event"))
	assert_equal(first:flush(), false)
	assert_true(first.in_flight_batch ~= nil, "the transient failure retains the batch")
	assert_equal(#first.spool_record, 1, "the transient failure spools the batch")

	next_status = 202
	assert_true(first:set_consent("denied_forced_minor"))
	assert_equal(first.in_flight_batch, nil, "a forced-minor denial discards the retained batch")
	assert_equal(#storage.load_spool(spool_scope), 0, "a forced-minor denial purges the durable spool")
	assert_equal(requests[#requests].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[#requests].body, '"reason":"denied_forced_minor"')

	-- "next launch": the persisted forced-minor state reloads and keeps gating
	reset()
	local second = assert(sdk.restart(first, config({ flush_interval_seconds = 9999 })))
	assert_equal(second.consent_state, "denied_forced_minor")
	local ok, err = second:track("still_blocked")
	assert_equal(ok, false)
	assert_equal(err, "consent_denied")
	assert_equal(#second.spool_batches, 0, "no spool may load under a forced-minor init")
	assert_equal(#requests, 0, "a forced-minor launch with an empty outbox transmits nothing")

	-- only the exact forced-minor string is a valid decision
	ok, err = second:set_consent("denied")
	assert_equal(ok, false)
	assert_equal(err, "invalid_consent")

	-- An ordinary grant is not an authorized age-band reversal.
	ok, err = second:set_consent(true)
	assert_equal(ok, false)
	assert_equal(err, "consent_forced_minor")
	assert_equal(second.consent_state, "denied_forced_minor")
	assert_equal(#requests, 0, "refused grant sends no receipt")
	restore()
	storage.reset()
end

-- The outbox's core durability contract: a receipt that could not be
-- delivered (500s / network errors) survives process death, re-sends at the
-- next init VERBATIM (same idempotency_key), keeps retrying with backoff, is
-- delivered even while the persisted consent state is DENIED (a receipt
-- documents the decision itself — consent-plane egress, not analytics), and
-- leaves the durable record the moment the server acknowledges it.
local function test_consent_receipt_survives_restart_and_retries_until_acked()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()

	next_status = 500
	local first = assert(sdk.new(config()))
	-- Anon-keyed on purpose: a user_verified receipt would park on the
	-- pre-identify relaunches below; this test pins the restart/retry/ack
	-- mechanics themselves.
	assert_true(first:set_consent(false))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	local record = stored_consent_outbox_record(stores)
	assert_true(record ~= nil, "an undelivered receipt must be durably retained")
	assert_equal(#record.receipts, 1)
	local original_key = record.receipts[1].idempotency_key
	assert_equal(record.receipts[1].categories.analytics, false)
	assert_equal(record.receipts[1].kind, "anon")

	-- "next launch": init re-attempts delivery immediately — while the
	-- persisted state is denied
	reset()
	next_status = 500
	local second = assert(sdk.restart(first, config()))
	assert_equal(second.consent_state, "denied")
	assert_equal(#requests, 1, "init must re-attempt the retained receipt")
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[1].body, '"idempotency_key":"' .. original_key .. '"',
		"the receipt re-sends verbatim")
	assert_equal(#second.consent_outbox, 1, "a failed re-send stays retained")
	assert_equal(second.consent_backoff_attempt, 1)
	-- The first failure arms the receipt's own window now. It armed
	-- nothing before, which meant the retry happened whenever the next
	-- dispatch point came round — the flush tick, in practice — so the
	-- receipt's schedule described nothing.
	assert_true(second:consent_send_deferred(), "the first failure defers on the receipt's own clock")

	-- a second consecutive failure (network error this time) backs off
	next_status = 0
	socket.now = socket.now + 2
	second:update(0)
	assert_equal(#requests, 2)
	assert_equal(second:snapshot().last_consent_error, "http_0")
	assert_equal(second.consent_backoff_attempt, 2)
	assert_true(second:consent_send_deferred(), "sustained receipt failures back off")
	second:update(second.config.flush_interval_seconds)
	assert_equal(#requests, 2, "an open backoff window must hold the retry")

	-- recovery: the acknowledged receipt is pruned from the durable record
	second.consent_retry_after_ms = nil
	next_status = 202
	second:update(second.config.flush_interval_seconds)
	assert_equal(#requests, 3)
	assert_equal(second:snapshot().consent_recorded, 1)
	assert_equal(second.consent_backoff_attempt, 0)
	assert_equal(#second.consent_outbox, 0)
	record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 0, "an acknowledged receipt must leave the durable record")

	second:update(second.config.flush_interval_seconds)
	assert_equal(#requests, 3, "nothing replays after the prune")
	restore()
	storage.reset()
end

-- With a durable backend, an undelivered receipt no longer blocks teardown:
-- it is safe on disk (that durability is the outbox's point), so shutdown()
-- completes and the next launch delivers it. Hosts without durable storage
-- keep the consent_pending contract (test_shutdown_waits_for_deferred_consent).
local function test_shutdown_completes_with_durable_outbox_and_next_launch_delivers()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			callback(nil, nil, "token backend down")
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:set_consent(true))
	assert_equal(#requests, 0, "no token — nothing dispatched")
	assert_equal(#client.consent_outbox, 1)

	assert_true(client:shutdown("app_final"), "a durably retained receipt must not block teardown")
	assert_equal(client.initialized, false)
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the receipt survives teardown on disk")

	-- next launch (working token backend): the verified-keyed receipt stays
	-- parked until the session vouches for its actor; identify() delivers it
	reset()
	local second = assert(sdk.new(config()))
	assert_equal(#requests, 0, "a verified receipt stays parked before identify")
	assert_true(second:identify("user-example"))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[1].body, '"categories":{"analytics":true}')
	assert_equal(second:snapshot().consent_recorded, 1)
	record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 0)
	restore()
	storage.reset()
end

-- A durably retained grant receipt parked
-- in a server-requested Retry-After window must NOT block teardown when there
-- is nothing to publish — the receipt is safe on disk and re-sends at the
-- next launch, exactly like any other durably retained receipt.
local function test_shutdown_completes_with_only_deferred_grant_receipt()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	next_status = 503
	next_response_headers = { ["retry-after"] = "30" }
	client:set_consent(true)
	assert_equal(#requests, 1)
	assert_true(client:consent_send_deferred(), "the receipt is parked in the server window")
	-- No events queued: the deferred durable receipt alone must not hold
	-- shutdown hostage for the window.
	next_status = 202
	next_response_headers = nil
	assert_true(client:shutdown(), "a durably retained deferred receipt must not block teardown")
	assert_equal(client.initialized, false)
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the receipt survives teardown on disk")
	restore()
	storage.reset()
end

-- An in-flight head grant releases the gate
-- only for itself. With grant→deny→grant queued before the first receipt
-- settles, the LATER grant is still undispatched — events tracked under the
-- second grant must wait until that receipt's own handoff, or they would
-- overtake the deny+grant pair on the wire.
local function test_toggled_grant_behind_in_flight_head_still_holds_events()
	reset()
	storage.reset()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		callbacks[#callbacks + 1] = callback
	end
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	client:set_consent(true) -- dispatched, in flight
	assert_equal(#requests, 1)
	client:set_consent(false) -- queued behind the in-flight head
	client:set_consent(true) -- queued behind the deny
	assert_equal(#requests, 1)
	assert_true(client:track("post_toggle_event"))

	-- The head grant is in flight, but the SECOND grant is undispatched:
	-- the batch stays held.
	local flushed, reason = client:flush()
	assert_equal(flushed, false)
	assert_equal(reason, "consent_receipt_pending")
	assert_equal(#requests, 1, "no batch while the toggled grant awaits dispatch")

	-- Head settles; the chained drain hands over the deny, then the grant.
	callbacks[1](nil, nil, { status = 202, response = "{}" })
	assert_equal(#requests, 2)
	assert_contains(requests[2].body, '"analytics":false')
	local mid_flushed, mid_reason = client:flush()
	assert_equal(mid_flushed, false)
	assert_equal(mid_reason, "consent_receipt_pending")
	assert_equal(#requests, 2, "still held while the deny is in flight and the grant queued")
	callbacks[2](nil, nil, { status = 202, response = "{}" })
	assert_equal(#requests, 3)
	assert_contains(requests[3].body, '"analytics":true')

	-- The second grant is now in flight (unacknowledged): the batch follows.
	local publish_flushed, publish_reason = client:flush()
	assert_equal(publish_flushed, false)
	assert_equal(publish_reason, "pending")
	assert_equal(#requests, 4)
	assert_true(requests[4].url:find("/v1/events:batch", 1, true) ~= nil, "the batch follows the dispatched second grant")
	callbacks[3](nil, nil, { status = 202, response = "{}" })
	callbacks[4](nil, nil, { status = 202, response = '{"accepted":1}' })
	http.request = original_request
	storage.reset()
end

-- A relaunch mid-window reloads the durable
-- outbox but no deferral state — the gate needs none: the retained
-- verified-keyed grant is handed to the transport the moment the session
-- vouches for its actor again (identify() is that dispatch point; until
-- then it is parked), ahead of anything the fresh process can publish, so
-- the first post-restart batch always follows the receipt on the wire (and
-- is never ack-gated on it).
local function test_restart_dispatches_retained_grant_before_first_batch()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- First launch: the grant receipt is held by a server Retry-After and
	-- the app closes with the receipt durably retained.
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	next_status = 503
	next_response_headers = { ["retry-after"] = "3600" }
	client:set_consent(true)
	assert_equal(#requests, 1)
	next_status = 202
	next_response_headers = nil
	assert_true(client:shutdown())
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the deferred grant survives on disk")

	-- Relaunch (async transport): the verified receipt stays parked until
	-- the session vouches for its actor; identify() hands it over first.
	reset()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		callbacks[#callbacks + 1] = callback
	end
	local second = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_equal(#requests, 0, "a verified receipt stays parked until the session vouches for it")
	assert_true(second:identify("user-example"))
	assert_equal(#requests, 1, "identify hands the retained grant to the transport")
	assert_true(requests[1].url:find("/v1/consent", 1, true) ~= nil)
	assert_true(second:track("post_restart_event"), "the persisted grant reopens the pipeline")
	local flushed, reason = second:flush()
	assert_equal(flushed, false)
	assert_equal(reason, "pending")
	assert_equal(#requests, 2, "the first batch follows the already-dispatched receipt")
	assert_true(requests[2].url:find("/v1/events:batch", 1, true) ~= nil)
	callbacks[1](nil, nil, { status = 202, response = "{}" })
	callbacks[2](nil, nil, { status = 202, response = '{"accepted":1}' })
	http.request = original_request
	restore()
	storage.reset()
end

-- Builds a well-formed outbox entry for the cap/eviction tests. Odd indices
-- are denials (analytics=false, eviction-protected), even indices pure
-- grants (analytics=true, evictable).
local function cap_test_receipt(i)
	return {
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "user-example",
		kind = "anon",
		anonymous_id = "user-example",
		categories = { analytics = (i % 2) == 0 },
		decided_at = "2026-07-11T00:00:00Z",
		idempotency_key = "receipt-" .. tostring(i),
	}
end

-- The outbox is bounded (cap 32) with DENIAL-PREFERRING eviction: overflow
-- evicts the OLDEST PURE-GRANT receipts first — a recorded denial is the
-- compliance-critical write (a lost denial fail-opens the actor
-- server-side; a lost grant only delays pipeline opening and is
-- re-writable) — and the client surfaces the eviction of a
-- still-undelivered receipt via stats/diagnostics. Rewrites the retired
-- plain-FIFO cap pin.
local function test_consent_outbox_cap_evicts_oldest_pure_grants_first()
	reset()
	storage.reset()
	local entries = {}
	for i = 1, 40 do
		entries[i] = cap_test_receipt(i)
	end
	local saved = storage.save_consent_outbox(identity_scope, entries)
	assert_equal(#saved, 32, "the outbox must hold at most 32 receipts")
	-- 8 over cap: the 8 OLDEST GRANTS (even 2..16) go; every denial stays.
	assert_equal(saved[1].idempotency_key, "receipt-1", "the oldest DENIAL must survive the cap")
	assert_equal(saved[2].idempotency_key, "receipt-3", "grants older than it are evicted instead")
	assert_equal(saved[32].idempotency_key, "receipt-40")
	local denials = 0
	for i = 1, #saved do
		if saved[i].categories.analytics == false then
			denials = denials + 1
		end
	end
	assert_equal(denials, 20, "cap pressure must never evict a denial while grants remain")

	-- the client mirror adopts the trim and counts the eviction
	--
	-- RE-EXPRESSED FOR THE OPERATIONS SHAPE, not weakened. This block used to
	-- mutate the mirror directly and let the whole-list write apply the cap --
	-- which asserted the old REPRESENTATION (a caller hands over a list and
	-- storage trims it) rather than the property. The property is that the cap
	-- is enforced and the eviction is counted and surfaced, and it is now
	-- enforced where the receipt arrives: at the append.
	reset()
	storage.reset()
	local issues = {}
	local client = assert(sdk.new(config({
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	for i = 1, 33 do
		assert_true(storage.append_consent_receipt(client.config, cap_test_receipt(100 + i)),
			"every receipt is accepted; the 33rd is what forces the eviction")
	end
	client.consent_outbox = storage.consent_outbox_receipts(client.config)
	assert_equal(#client.consent_outbox, 32)
	assert_equal(client.consent_outbox[1].idempotency_key, "receipt-101",
		"the denial head survives; the oldest grant was evicted")
	assert_equal(client.consent_outbox[2].idempotency_key, "receipt-103")

	-- AND THE CLIENT COUNTS AND SURFACES IT. That half is the client's
	-- contract, not the store's, so it is exercised against the client's own
	-- reporting path rather than inferred from a list length -- which is what
	-- the old block did, and why it could not tell an eviction from a prune.
	assert_true(client:record_outbox_op(true, nil, 1))
	assert_equal(client:snapshot().consent_outbox_evicted, 1)
	assert_equal(issues[#issues].scope, "consent")
	assert_equal(issues[#issues].code, "outbox_overflow")
	assert_equal(issues[#issues].count, 1)
	-- A DROP REPORTS NOTHING HERE, which is the distinction the old shared
	-- parameter could not carry: removing an acknowledged receipt is not an
	-- overflow, and counting it as one would page on ordinary delivery.
	local before = client:snapshot().consent_outbox_evicted
	assert_true(client:flush_consent_outbox())
	client:remove_consent_receipt(client.consent_outbox[1].idempotency_key)
	assert_equal(#client.consent_outbox, 31)
	assert_equal(client:snapshot().consent_outbox_evicted, before)
	assert_true(client:record_outbox_op(true, nil, nil))
	assert_equal(client:snapshot().consent_outbox_evicted, before,
		"a drop is not an eviction")
	storage.reset()
end

-- The denial-preferring fallback: a denial-carrying receipt is evicted —
-- oldest first — ONLY when everything over the cap carries denials. The
-- forced-minor reason-bearing denial is denial-carrying too (its category
-- map is analytics=false), so it enjoys the same protection.
local function test_consent_outbox_cap_denial_evicted_only_among_denials()
	reset()
	storage.reset()
	local entries = {}
	for i = 1, 33 do
		local entry = cap_test_receipt(i)
		entry.categories = { analytics = false }
		if i == 1 then
			entry.reason = "denied_forced_minor"
		end
		entries[i] = entry
	end
	local saved = storage.save_consent_outbox(identity_scope, entries)
	assert_equal(#saved, 32)
	assert_equal(saved[1].idempotency_key, "receipt-2",
		"with nothing but denials over cap, the oldest denial goes")
	assert_equal(saved[32].idempotency_key, "receipt-33")
	storage.reset()
end

-- GRANT-APPEND FAILS CLOSED ON A DENIAL-FULL OUTBOX: when appending a
-- grant's receipt would overflow the 32-entry cap with no pre-existing pure
-- grant for the denial-preferring loop to evict, the loop's only candidates
-- are denial-carrying receipts or the just-appended grant itself — so
-- set_consent(true) is REFUSED with the distinct consent_outbox_full:
-- the state does not flip, nothing is evicted, every denial stays, and no
-- wire traffic results. A DENIAL append at the same cap keeps the shipped
-- semantics (the all-denials overflow evicts the OLDEST denial — a fresh
-- denial outranks a stale one). Once the outbox drains below the cap, the
-- same grant succeeds and dispatches.
local function test_grant_refused_on_denial_full_outbox_fails_closed()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	next_status = 500
	local client = assert(sdk.new(config_mode_a()))
	for _ = 1, 32 do
		assert_true(client:set_consent(false))
	end
	assert_equal(#client.consent_outbox, 32, "32 undelivered denials retained")

	local wire_before = #requests
	local ok, err = client:set_consent(true)
	assert_equal(ok, false)
	assert_equal(err, "consent_outbox_full")
	assert_equal(client.consent_state, "denied", "a refused grant must not flip the state")
	assert_equal(#client.consent_outbox, 32, "a refused grant evicts nothing")
	for i = 1, #client.consent_outbox do
		assert_equal(client.consent_outbox[i].categories.analytics, false,
			"every retained denial survives the refused grant")
	end
	assert_equal(#requests, wire_before, "a refused grant produces no wire traffic")
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 32, "the durable record is untouched")

	-- a DENIAL append still applies at the same cap: the all-denials
	-- overflow evicts the OLDEST denial in favor of the fresh one
	local oldest_key = client.consent_outbox[1].idempotency_key
	assert_true(client:set_consent(false))
	assert_equal(#client.consent_outbox, 32)
	assert_not_equal(client.consent_outbox[1].idempotency_key, oldest_key,
		"a fresh denial evicts the oldest denial, never the reverse")

	-- drain below the cap: the same grant now succeeds and dispatches
	next_status = 202
	client.consent_retry_after_ms = nil
	client:update(client.config.flush_interval_seconds)
	assert_equal(#client.consent_outbox, 0, "the outbox drains once the transport recovers")
	assert_true(client:set_consent(true), "the grant succeeds once the outbox drained")
	assert_equal(client.consent_state, "granted")
	assert_contains(requests[#requests].body, '"categories":{"analytics":true}')
	assert_equal(#client.consent_outbox, 0, "the grant receipt delivered")
	restore()
	storage.reset()
end

-- The refusal is scoped exactly to the denial-full case: with a
-- pre-existing pure grant available to absorb the overflow, a new grant
-- append proceeds and the shipped denial-preferring loop evicts that
-- OLDEST grant — the fresh grant is retained and every denial survives.
local function test_grant_append_proceeds_when_old_grant_evictable()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	next_status = 500
	local client = assert(sdk.new(config_mode_a()))
	for _ = 1, 31 do
		assert_true(client:set_consent(false))
	end
	assert_true(client:set_consent(true), "under the cap the grant appends normally")
	assert_equal(#client.consent_outbox, 32)
	local old_grant_key = client.consent_outbox[32].idempotency_key
	assert_true(client:set_consent(true),
		"with an old pure grant evictable, a new grant is not refused")
	assert_equal(#client.consent_outbox, 32)
	local denials = 0
	for i = 1, #client.consent_outbox do
		if client.consent_outbox[i].categories.analytics == false then
			denials = denials + 1
		end
	end
	assert_equal(denials, 31, "every denial survives the grant-for-grant eviction")
	assert_equal(client.consent_outbox[32].categories.analytics, true,
		"the fresh grant is retained")
	assert_not_equal(client.consent_outbox[32].idempotency_key, old_grant_key,
		"the OLD grant is the one evicted")
	assert_equal(client:snapshot().consent_outbox_evicted, 1)
	restore()
	storage.reset()
end

-- A malformed outbox record on disk is fail-safe: garbled entries are dropped
-- at load — never sent, never a crash into game code — and they never block
-- the deliverable receipts stored around them.
-- The outbox load-side
-- drops — the sanitizer inside load_consent_outbox and the M.new
-- identity/vouch drop — run BEFORE any cap enforcement, which lives only in
-- save_consent_outbox. Were the 32-cap applied to the loaded file first, the
-- stale to-be-dropped entries would count against it and the
-- denial-preferring eviction would take the ONE deliverable receipt (worst
-- case: the only current-anon pure grant among 39 stale denials — the first
-- pure grant the eviction loop scans). Pinned: zero cap evictions, the grant
-- survives the drops and delivers.
local function test_outbox_load_drops_run_before_cap_enforcement()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Learn the outbox path (and pin the current anon) with a real receipt.
	next_status = 500
	local seeder = assert(sdk.new(config({ anonymous_id = "anon-current" })))
	assert_true(seeder:set_consent(false))
	local _, outbox_path = stored_consent_outbox_record(stores)
	assert_true(outbox_path ~= nil)
	-- Hand-write an OVER-CAP record: 39 stale old-anon denials (Mode-B-only
	-- identity_changed fodder) with the one deliverable current-anon pure
	-- GRANT newest, behind all of them.
	local receipts = {}
	for i = 1, 39 do
		receipts[i] = {
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "anon-old",
			kind = "anon",
			categories = { analytics = false },
			decided_at = "2026-07-01T00:00:00Z",
			idempotency_key = "receipt-stale-" .. i,
			anonymous_id = "anon-old",
		}
	end
	receipts[40] = {
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-current",
		kind = "anon",
		categories = { analytics = true },
		decided_at = "2026-07-01T00:00:01Z",
		idempotency_key = "receipt-deliverable-grant",
		anonymous_id = "anon-current",
	}
	stores[outbox_path] = { receipts = receipts }
	storage.reset() -- the hand-written FILE is what loads

	reset()
	next_status = 500 -- keep the grant RETAINED so retention is observable
	local issues = {}
	local client = assert(sdk.new(config({
		anonymous_id = "anon-current",
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_equal(#client.consent_outbox, 1,
		"the 39 stale entries drop; the deliverable grant survives")
	assert_equal(client.consent_outbox[1].idempotency_key,
		"receipt-deliverable-grant")
	assert_equal(client:snapshot().consent_outbox_evicted, 0,
		"zero cap evictions: the drops run before the cap can see an overflow")
	local saw_overflow = false
	local identity_drop = nil
	for i = 1, #issues do
		if issues[i].code == "outbox_overflow" then
			saw_overflow = true
		end
		if issues[i].code == "identity_changed" then
			identity_drop = issues[i]
		end
	end
	assert_equal(saw_overflow, false, "no outbox_overflow may fire at load")
	assert_true(identity_drop ~= nil and identity_drop.count == 39,
		"the stale entries leave as identity_changed drops")
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the persisted record keeps only the grant")
	assert_equal(record.receipts[1].idempotency_key, "receipt-deliverable-grant")

	-- The surviving grant actually delivers once the endpoint recovers. The
	-- clock advance waits out the receipt's own retry window, which its first
	-- failure now arms; the consent gate is ordering, not pacing, so an
	-- explicit flush honours it.
	reset()
	next_status = 202
	socket.now = socket.now + 2
	assert_true(client:flush())
	assert_equal(#requests, 1)
	assert_contains(requests[1].body,
		'"idempotency_key":"receipt-deliverable-grant"')
	restore()
	storage.reset()
end

local function test_malformed_consent_outbox_dropped_failsafe()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()

	-- persist one real receipt (a transient failure keeps it retained;
	-- anon-keyed so the pre-identify relaunch below can dispatch it)
	next_status = 500
	local first = assert(sdk.new(config()))
	assert_true(first:set_consent(false))
	local record, path = stored_consent_outbox_record(stores)
	assert_true(record ~= nil and path ~= nil)
	local valid = record.receipts[1]

	-- corrupt the record around the one valid entry
	stores[path] = { receipts = {
		"not-a-table",
		42,
		{ idempotency_key = "" },
		{ idempotency_key = "half-a-receipt" },
		{
			idempotency_key = "bad-categories",
			workspace_id = "w",
			app_id = "a",
			environment_id = "e",
			actor_identifier = "u",
			kind = "anon",
			anonymous_id = "u",
			decided_at = "2026-07-11T00:00:00Z",
			categories = { analytics = "yes" },
		},
		valid,
	} }
	storage.reset() -- drop the in-memory shadow so the corrupt FILE is what loads

	reset()
	next_status = 202
	local second = assert(sdk.new(config()))
	assert_equal(#requests, 1, "only the well-formed receipt may send")
	assert_contains(requests[1].body, '"idempotency_key":"' .. valid.idempotency_key .. '"')
	assert_equal(second:snapshot().consent_recorded, 1)
	assert_equal(#second.consent_outbox, 0)

	-- a wholly garbled record (not even a table) starts clean, never throws
	stores[path] = "garbage"
	storage.reset()
	reset()
	local third = assert(sdk.new(config()))
	assert_equal(#requests, 0, "a garbled outbox record must load as empty")
	assert_equal(#third.consent_outbox, 0)
	restore()
	storage.reset()
end

-- A failed post-delivery prune keeps the acknowledged receipt on disk; until
-- the retried rewrite lands, a Mode B anon rotation stays refused — a later
-- launch would reload the stale receipt and replay the OLD actor under a
-- token minted for the new anon.
local function test_rotation_blocked_while_prune_rewrite_owed()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local outbox_writes = 0
	local fail_from_second_write = true
	local plain_save = sys.save
	sys.save = function(path, record)
		if path:sub(-15) == "-consent-outbox" then
			outbox_writes = outbox_writes + 1
			if fail_from_second_write and outbox_writes >= 2 then
				return false
			end
		end
		return plain_save(path, record)
	end

	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	-- enqueue write (1) succeeds; the delivery acks; the prune rewrite (2) fails
	assert_true(client:set_consent(true), "a delivered receipt needs no durability error")
	assert_equal(#client.consent_outbox, 0, "the ack removed the receipt from the mirror")
	assert_equal(client.consent_outbox_dirty, true, "the failed prune stays owed")
	assert_true(client:consent_outbox_pending(), "an owed prune rewrite counts as pending")

	local ok, err = client:set_anonymous_id("anon-new")
	assert_equal(ok, false)
	assert_equal(err, "events_pending", "rotation must wait for the owed prune rewrite")

	-- storage recovers: the next dispatch point lands the rewrite and
	-- rotation proceeds
	fail_from_second_write = false
	client:update(client.config.flush_interval_seconds)
	assert_equal(client.consent_outbox_dirty, false)
	assert_true(client:set_anonymous_id("anon-new"))
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 0, "the prune rewrite must land once storage recovers")
	restore()
	storage.reset()
end

-- The identity-changed anti-wedge drop at load is scoped to receipts that
-- could NEVER send on any configured credential: ANON-keyed receipts with a
-- rotated anon snapshot, in a Mode-B-ONLY configuration (the minted token
-- binds the CURRENT anon, so replaying them would wedge the trail behind a
-- guaranteed rejection; diagnosed as identity_changed, like the event
-- spool). Everything else keeps delivering: Mode A re-sends the historic
-- actor unchanged, a Mode B + publishable_key configuration dispatches
-- HISTORIC-anon receipts under the publishable key (the historic actor is
-- the correct subject of those decisions, and the key is the one
-- credential that can still carry it — a current-anon receipt rides the
-- minted token instead, most-vouching), and a user_verified-keyed receipt
-- is never dropped for a merely-absent identity.
local function test_outbox_identity_drop_narrowed_to_unsendable_anon_receipts()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()

	-- Mode-B-only: retain an anon-keyed receipt under the original anon,
	-- then relaunch with an identity override
	next_status = 500
	local first = assert(sdk.new(config()))
	assert_true(first:set_consent(false))
	assert_equal(#first.consent_outbox, 1)
	local record = stored_consent_outbox_record(stores)
	assert_equal(record.receipts[1].anonymous_id, first.anonymous_id,
		"the entry must carry its decision-time anon snapshot")
	assert_equal(record.receipts[1].kind, "anon")

	reset()
	next_status = 202
	local issues = {}
	local second = assert(sdk.restart(first, config({
		anonymous_id = "anon-override",
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_equal(#second.consent_outbox, 0, "a mismatched anon receipt must be dropped at load")
	assert_equal(#requests, 0, "a dropped receipt must not be dispatched")
	assert_equal(issues[#issues].scope, "consent")
	assert_equal(issues[#issues].code, "identity_changed")
	record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 0, "the drop must be persisted")

	-- Mode-B-only, user_verified-keyed: the same anon rotation must NOT drop
	-- the receipt (it may be the only record of that actor's decision); it
	-- parks until the session vouches for its actor, then delivers under the
	-- minted token.
	reset()
	storage.reset()
	next_status = 500
	local verified_first = assert(sdk.new(config()))
	assert_true(verified_first:identify("user-verified-example"))
	assert_true(verified_first:set_consent(false))
	assert_equal(#verified_first.consent_outbox, 1)

	reset()
	next_status = 202
	local verified_issues = {}
	local verified_second = assert(sdk.restart(verified_first, config({
		anonymous_id = "anon-override",
		diagnostics = function(issue)
			verified_issues[#verified_issues + 1] = issue
		end,
	})))
	for i = 1, #verified_issues do
		-- The override boot may surface its own fresh-identity reset
		-- (identity_override_changed); what must NEVER appear is an
		-- identity_changed DROP of the verified-keyed receipt.
		assert_not_equal(verified_issues[i].code, "identity_changed",
			"a verified-keyed receipt must never drop as identity_changed")
	end
	assert_equal(#verified_second.consent_outbox, 1, "the verified receipt is retained")
	assert_equal(#requests, 0, "and parked until the session vouches for its actor")
	assert_true(verified_second:identify("user-verified-example"))
	assert_equal(#requests, 1, "identify delivers the retained verified receipt")
	assert_contains(requests[1].body, '"actor_identifier":"user-verified-example"')
	assert_contains(requests[1].body, '"kind":"user_verified"')
	assert_equal(verified_second:snapshot().consent_recorded, 1)

	-- Mode B + publishable_key (the remote-config dual-credential configuration): an
	-- anon-keyed receipt with a rotated anon KEEPS delivering — a HISTORIC
	-- anon actor is one the minted token cannot vouch for, so it goes under
	-- the publishable key, which has no token binding. (The explicit anon
	-- makes the first launch's actor genuinely historic on the relaunch:
	-- the stubbed sys stores survive storage.reset(), so a generated-or-
	-- inherited anon could collide with the relaunch override and read as
	-- CURRENT — which would ride the token instead.)
	reset()
	storage.reset()
	next_status = 500
	local dual_config = {
		app_url = "http://localhost:9090", remote_config_enabled = true,
		publishable_key = "sp_ingest_publishable_key",
		anonymous_id = "anon-dual-historic",
	}
	local dual_first = assert(sdk.new(config(dual_config)))
	local dual_historic_anon = dual_first.anonymous_id
	assert_true(dual_first:set_consent(false))
	assert_equal(#dual_first.consent_outbox, 1)

	reset()
	next_status = 202
	local dual_second = assert(sdk.restart(dual_first, config({
		app_url = "http://localhost:9090", remote_config_enabled = true,
		publishable_key = "sp_ingest_publishable_key",
		anonymous_id = "anon-override",
	})))
	assert_equal(#requests, 1, "Mode B + publishable_key must re-send the historic anon receipt")
	assert_equal(requests[1].headers["Authorization"], "Bearer sp_ingest_publishable_key")
	assert_contains(requests[1].body, '"actor_identifier":"' .. dual_historic_anon .. '"')
	assert_equal(dual_second:snapshot().consent_recorded, 1)

	-- Mode A: same retained-receipt situation re-sends the historic actor
	reset()
	storage.reset()
	next_status = 500
	local third = assert(sdk.new(config_mode_a()))
	local historic_anon = third.anonymous_id
	assert_true(third:set_consent(false))
	assert_equal(#third.consent_outbox, 1)

	reset()
	next_status = 202
	local fourth = assert(sdk.restart(third, config_mode_a({ anonymous_id = "anon-override" })))
	assert_equal(#requests, 1, "Mode A must re-send the retained receipt")
	assert_contains(requests[1].body, '"actor_identifier":"' .. historic_anon .. '"')
	assert_not_contains(requests[1].body, '"anonymous_id"')
	assert_equal(fourth:snapshot().consent_recorded, 1)
	restore()
	storage.reset()
end

-- Canonical-actor keying:
-- a Mode A self-asserted user id is NEVER the receipt actor — the
-- publishable key cannot vouch for it, and the server binds the write to
-- the caller's own anon scope regardless — so the receipt keys to the
-- SDK-managed anonymous id with kind "anon". Replaces the retired v0.9.1
-- user-first snapshot rule (which took a set user_id even in Mode A).
local function test_receipt_actor_canonical_anon_under_publishable_key()
	reset()
	storage.reset()
	local client = assert(sdk.new(config_mode_a()))
	assert_true(client:identify("user-actor"))
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_equal(requests[1].headers["Authorization"], "Bearer sp_ingest_publishable_key")
	assert_contains(requests[1].body, '"actor_identifier":"' .. client.anonymous_id .. '"')
	assert_not_contains(requests[1].body, "user-actor")
	assert_contains(requests[1].body, '"kind":"anon"')
	storage.reset()
end

-- Mode B canonical keying + default kind emission: a decision made before
-- identify() keys to the anonymous id (kind "anon"); once a token_provider-
-- backed session has an identified user, the receipt keys to the verified
-- user id with kind "user_verified" — and the kind rides the wire body BY
-- DEFAULT in both cases.
local function test_receipt_kind_verified_in_mode_b_and_emitted_by_default()
	reset()
	storage.reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"actor_identifier":"' .. client.anonymous_id .. '"')
	assert_contains(requests[1].body, '"kind":"anon"')
	assert_true(client:identify("user-verified-example"))
	assert_true(client:set_consent(true))
	assert_equal(#requests, 2)
	assert_contains(requests[2].body, '"actor_identifier":"user-verified-example"')
	assert_contains(requests[2].body, '"kind":"user_verified"')
	storage.reset()
end

-- The kind-emission escape hatch for deployments whose server still runs
-- the older strict consent decoder (which
-- 400-rejects a kind-bearing body as an unknown field):
-- consent_kind_emission_enabled = false suppresses the WIRE field only —
-- the kind is still chosen, persisted with the receipt, and drives
-- dispatch-credential selection.
local function test_consent_kind_emission_escape_hatch_suppresses_wire_field()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	next_status = 500
	local client = assert(sdk.new(config({ consent_kind_emission_enabled = false })))
	assert_true(client:identify("user-verified-example"))
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1)
	assert_not_contains(requests[1].body, '"kind"')
	assert_contains(requests[1].body, '"actor_identifier":"user-verified-example"')
	local record = stored_consent_outbox_record(stores)
	assert_equal(record.receipts[1].kind, "user_verified",
		"the suppressed kind must still be persisted with the receipt")
	restore()
	storage.reset()
end

-- Parking: a user_verified-keyed receipt
-- parks while the current session cannot VOUCH FOR ITS ACTOR — no
-- token_provider (a signed-out relaunch under the publishable key), no
-- identify() yet, or a DIFFERENT user signed in. Parked = retained,
-- persisted, excluded from dispatch, and never dispatched under the
-- publishable key or another actor's token (either would lose or wedge an
-- undelivered denial). It delivers verbatim (same idempotency_key) the
-- moment a Mode B session identifies as its actor again.
local function test_verified_receipt_parks_signed_out_and_dispatches_when_token_returns()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Launch 1 (Mode B, signed in): the denial's receipt cannot deliver (500)
	next_status = 500
	local first = assert(sdk.new(config()))
	assert_true(first:identify("user-verified-example"))
	assert_true(first:set_consent(false))
	assert_equal(#first.consent_outbox, 1)
	local record = stored_consent_outbox_record(stores)
	local original_key = record.receipts[1].idempotency_key
	assert_equal(record.receipts[1].kind, "user_verified")
	assert_true(first:shutdown("app_final"))

	-- Launch 2 (signed out: publishable key only): the receipt parks —
	-- loaded, retained, durably persisted, dispatched by NOTHING
	reset()
	next_status = 202
	local second = assert(sdk.new(config_mode_a()))
	assert_equal(#requests, 0, "a parked receipt must not dispatch under the publishable key")
	assert_equal(#second.consent_outbox, 1, "a parked receipt stays retained")
	second:update(second.config.flush_interval_seconds)
	assert_true(second:flush())
	assert_equal(#requests, 0, "no dispatch point may send a parked receipt")
	assert_true(second:shutdown("app_final"),
		"a durably retained parked receipt must not block teardown")
	record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the parked receipt survives teardown on disk")
	assert_equal(record.receipts[1].idempotency_key, original_key)

	-- Launch 3 (token_provider back, but a DIFFERENT user signs in): the
	-- receipt must STAY parked — the minted token vouches for the current
	-- user, and dispatching another actor's receipt under it would retry
	-- forever on the auth mismatch or be terminally dropped.
	reset()
	local third = assert(sdk.new(config()))
	assert_equal(#requests, 0, "a verified receipt stays parked before identify")
	assert_true(third:identify("some-other-user"))
	third:update(third.config.flush_interval_seconds)
	assert_true(third:flush())
	assert_equal(#requests, 0,
		"another user's session must not dispatch the parked receipt")
	assert_equal(#third.consent_outbox, 1, "the parked receipt stays retained")

	-- The receipt's own actor signs in: the session now vouches for it —
	-- identify() dispatches it immediately, verbatim, under the minted token.
	assert_true(third:identify("user-verified-example"))
	assert_equal(#requests, 1, "a vouching Mode B session must dispatch the parked receipt")
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[1].body, '"idempotency_key":"' .. original_key .. '"')
	assert_contains(requests[1].body, '"actor_identifier":"user-verified-example"')
	assert_contains(requests[1].body, '"kind":"user_verified"')
	assert_equal(third:snapshot().consent_recorded, 1)
	record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 0, "the delivered receipt is pruned")
	restore()
	storage.reset()
end

-- Parked receipts are excluded from dispatch selection AND from the
-- grant-dispatch gate: a parked GRANT never holds the event-batch leg
-- hostage (flush would otherwise wedge in consent_receipt_pending for as
-- long as the credential stays absent), and deliverable receipts behind a
-- parked one still deliver, under their own per-receipt credential.
local function test_parked_receipt_never_blocks_dispatch_or_gates_events()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Launch 1 (Mode B): an undeliverable GRANT receipt (verified-keyed)
	next_status = 500
	local first = assert(sdk.new(config()))
	assert_true(first:identify("user-verified-example"))
	assert_true(first:set_consent(true))
	assert_true(first:shutdown("app_final"))

	-- Launch 2 (signed out, publishable key): the verified grant parks; the
	-- persisted granted state reopens the local pipeline, and the parked
	-- grant must not gate the batch leg.
	reset()
	next_status = 202
	local second = assert(sdk.new(config_mode_a()))
	assert_equal(#second.consent_outbox, 1)
	assert_true(second:track("post_park_event"))
	assert_true(second:flush({ include_summaries = false }),
		"a parked grant must not gate the batch leg")
	assert_equal(#requests, 1)
	assert_true(requests[1].url:find("/v1/events:batch", 1, true) ~= nil)

	-- A new decision on this launch keys to the anon actor and delivers
	-- under the publishable key, past the parked verified receipt.
	assert_true(second:set_consent(false))
	assert_equal(#requests, 2)
	assert_equal(requests[2].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[2].body, '"actor_identifier":"' .. second.anonymous_id .. '"')
	assert_contains(requests[2].body, '"kind":"anon"')
	assert_equal(#second.consent_outbox, 1,
		"the delivered anon receipt is pruned; the parked one stays")
	assert_equal(second.consent_outbox[1].kind, "user_verified")
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1)
	restore()
	storage.reset()
end

-- The anon-rotation guard is scoped to work bound to the OLD anon: a
-- user_verified receipt PARKED for a signed-out actor is anon-independent
-- (it keys to the verified user and dispatches only under that user's JWT),
-- so it must not hold set_anonymous_id in events_pending — its actor may
-- never sign in again, so blocking on it could wedge rotation forever.
-- Anon-keyed receipts still block, and an owed durable rewrite still blocks
-- (test_rotation_blocked_while_prune_rewrite_owed).
local function test_rotation_allowed_with_only_parked_verified_receipts()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Launch 1 (Mode B, signed in): user A's denial cannot deliver (500) and
	-- is retained user_verified-keyed.
	next_status = 500
	local first = assert(sdk.new(config()))
	assert_true(first:identify("user-a"))
	assert_true(first:set_consent(false))
	assert_equal(#first.consent_outbox, 1)
	assert_true(first:shutdown("app_final"))

	-- Launch 2 (Mode B, signed out): the receipt parks; rotation proceeds.
	reset()
	next_status = 202
	local second = assert(sdk.new(config()))
	assert_equal(#second.consent_outbox, 1, "the verified receipt is parked, not dropped")
	assert_equal(second.consent_outbox[1].kind, "user_verified")
	assert_true(second:set_anonymous_id("anon-rotated"),
		"a parked verified receipt must not block anon rotation")
	assert_equal(second.anonymous_id, "anon-rotated")
	assert_equal(#second.consent_outbox, 1, "rotation leaves the parked receipt retained")
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the parked receipt stays durably retained")

	-- Contrast pin: an ANON-keyed retained receipt still blocks the next
	-- rotation (its actor IS the old anon).
	next_status = 500
	assert_true(second:set_consent(true))
	assert_equal(#second.consent_outbox, 2)
	assert_equal(second.consent_outbox[2].kind, "anon")
	local ok, err = second:set_anonymous_id("anon-rotated-again")
	assert_equal(ok, false)
	assert_equal(err, "events_pending")
	restore()
	storage.reset()
end

-- identify() is a consent dispatch point, and the dispatch it unlocks must
-- never ride a credential minted for a DIFFERENT session: the consent route
-- binds the actor to the token subject, and an actor/subject mismatch is
-- rejected terminally — dropping the receipt, a retained withdrawal
-- included. An identity CHANGE therefore invalidates the cached Mode B
-- token before the unpark dispatch (the dispatch mints fresh for the
-- just-identified session), and a mint still in flight across the change
-- discards its stale result instead of installing it.
local function test_identify_invalidates_stale_token_before_unpark_dispatch()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local token_calls = 0
	local counting_mode_b = function()
		return config({
			token_provider = function(callback)
				token_calls = token_calls + 1
				callback("token-" .. tostring(token_calls), nil, nil)
			end,
		})
	end
	-- Launch 1 (Mode B): user A's withdrawal cannot deliver (500) and is
	-- retained user_verified-keyed.
	next_status = 500
	local first = assert(sdk.new(counting_mode_b()))
	assert_true(first:identify("user-a"))
	assert_true(first:set_consent(false))
	assert_true(first:shutdown("app_final"))

	-- Launch 2 (Mode B): user B signs in and delivers a decision of their
	-- own, leaving a cached token that vouches for B's session only.
	reset()
	next_status = 202
	local second = assert(sdk.new(counting_mode_b()))
	assert_equal(#second.consent_outbox, 1, "A's receipt is parked, not dropped")
	assert_true(second:identify("user-b"))
	assert_true(second:set_consent(true))
	assert_equal(#requests, 1)
	local cached = second.token
	assert_true(cached ~= nil, "B's delivery leaves a cached token")

	-- The account switches to A in the same process: identify() must drop
	-- B's cached token so the unpark dispatch mints fresh — reusing it would
	-- send A's receipt under a credential that cannot vouch for A.
	assert_true(second:identify("user-a"))
	assert_equal(#requests, 2, "identify() dispatches A's parked receipt")
	assert_contains(requests[2].body, '"actor_identifier":"user-a"')
	assert_not_equal(requests[2].headers["Authorization"], "Bearer " .. cached,
		"the unpark dispatch must not ride the previous session's token")
	assert_equal(requests[2].headers["Authorization"],
		"Bearer token-" .. tostring(token_calls))
	assert_equal(#second.consent_outbox, 0, "A's receipt delivered under the fresh mint")

	-- A mint in flight ACROSS an identity change discards its stale result:
	-- the late callback settles the in-flight flag but installs nothing, and
	-- the next dispatch point mints for the current session.
	reset()
	next_status = 500
	local pending_mint = nil
	local third = assert(sdk.restart(second, config({
		token_provider = function(callback)
			pending_mint = callback
		end,
	})))
	assert_true(third:set_consent(false)) -- anon receipt; the mint stays in flight
	assert_true(third.token_request_in_flight)
	assert_true(third:identify("user-c")) -- identity changes mid-mint
	pending_mint("stale-anon-token", nil, nil)
	assert_equal(third.token_request_in_flight, false,
		"a stale mint callback still settles the in-flight flag")
	assert_equal(third.token, nil,
		"a mint from before the identity change must not install its token")
	restore()
	storage.reset()
end

-- The consent deferral is plane-wide by design — but only for heads that can
-- still retry. When identify() switches the vouched actor and thereby PARKS
-- the receipt whose failure armed the window, the window would outlive its
-- owner and hold the NEW head (possibly a fresh denial) for up to the 24h
-- clamp while the arming receipt cannot retry at all. The actor change
-- resets the plane deferral (and its backoff attempt count); the parked
-- receipt itself stays retained.
local function test_actor_change_parking_armed_head_resets_consent_deferral()
	reset()
	storage.reset()
	-- Mode B: user-a's denial hits a long Retry-After — the plane defers.
	next_status = 429
	next_response_headers = { ["retry-after"] = "3600" }
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-window-a"))
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1)
	assert_equal(#client.consent_outbox, 1, "the 429 retains the receipt")
	assert_true(client.consent_retry_after_ms ~= nil,
		"the 429 Retry-After must arm the consent deferral")

	-- A DIFFERENT user signs in: the arming receipt parks, and the window
	-- resets with it.
	reset()
	next_status = 202
	next_response_headers = nil
	assert_true(client:identify("user-window-b"))
	assert_equal(client.consent_retry_after_ms, nil,
		"parking the arming head must reset the plane deferral")
	assert_equal(client.consent_backoff_attempt, 0)
	assert_equal(#client.consent_outbox, 1, "the parked receipt stays retained")
	assert_equal(#requests, 0, "nothing dispatchable yet — the parked head is skipped")

	-- The new session's fresh denial dispatches immediately instead of
	-- waiting out the parked actor's window.
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1, "the fresh head must dispatch immediately")
	assert_contains(requests[1].body, '"actor_identifier":"user-window-b"')
	assert_equal(#client.consent_outbox, 1,
		"the delivered fresh receipt is pruned; the parked one stays")
	assert_equal(client.consent_outbox[1].actor_identifier, "user-window-a")
	storage.reset()
end

-- The reset above is scoped to the ARMING HEAD PARKING — everything else
-- keeps honoring the plane-wide window: plain same-actor retries (no
-- identity change), and an identity change that does NOT park the arming
-- receipt (an anon-keyed head never parks).
local function test_consent_window_holds_for_same_actor_and_non_parking_changes()
	reset()
	storage.reset()
	-- An ANON-keyed denial arms the window.
	next_status = 429
	next_response_headers = { ["retry-after"] = "3600" }
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1)
	assert_true(client.consent_retry_after_ms ~= nil)
	local armed_deadline = client.consent_retry_after_ms

	-- Same-actor retries keep honoring the window: no dispatch on any
	-- cadence while the deadline is open.
	reset()
	next_status = 202
	next_response_headers = nil
	client:update(client.config.flush_interval_seconds)
	assert_true(client:flush())
	assert_equal(#requests, 0, "the retained head must wait out its own window")
	assert_equal(client.consent_retry_after_ms, armed_deadline)

	-- identify() — an identity change that does NOT park the anon-keyed
	-- arming head — must leave the window in place.
	assert_true(client:identify("user-window-c"))
	assert_equal(client.consent_retry_after_ms, armed_deadline,
		"a non-parking identity change must not reset the plane deferral")
	assert_equal(#requests, 0, "the window still paces the anon head")

	-- identify() with the SAME user again: no identity change, no reset.
	assert_true(client:identify("user-window-c"))
	assert_equal(client.consent_retry_after_ms, armed_deadline)
	assert_equal(#requests, 0)
	storage.reset()
end

-- The in-flight sibling: a receipt that PARKS while its POST is on the wire
-- (identify() switches the actor before the response lands) settles retained
-- but must NOT arm the plane deferral — the wait would belong to a receipt
-- that cannot retry, and a fresh head behind it must not inherit it.
local function test_receipt_parking_in_flight_settles_without_arming_window()
	reset()
	storage.reset()
	local original_request = http.request
	local held = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		held[#held + 1] = callback
	end

	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-flight-a"))
	assert_true(client:set_consent(false))
	assert_equal(#held, 1, "the receipt POST is in flight")
	assert_equal(client.consent_send_in_flight, true)

	-- The actor switches while the POST is on the wire; then the response
	-- lands as a retryable 429 WITH a Retry-After the settle must ignore.
	assert_true(client:identify("user-flight-b"))
	held[1](nil, nil, { status = 429, headers = { ["retry-after"] = "3600" } })
	assert_equal(client.consent_send_in_flight, false)
	assert_equal(client.consent_retry_after_ms, nil,
		"a receipt parking mid-flight must settle without arming the window")
	assert_equal(client.consent_backoff_attempt, 0)
	assert_equal(#client.consent_outbox, 1, "the parked receipt stays retained")

	-- A fresh decision for the new actor dispatches immediately.
	http.request = original_request
	reset()
	next_status = 202
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1, "the fresh head dispatches with no inherited wait")
	assert_contains(requests[1].body, '"actor_identifier":"user-flight-b"')
	storage.reset()
end

-- identify() REFUSES a Mode B identity CHANGE while
-- event work snapshotted to another verified user is still undrained —
-- queued in this process, or reloaded on the durable spool. Events snapshot
-- their user at enqueue time, so accepting the switch would drop the token
-- that vouches for them and the next flush would mint for the NEW user and
-- ship the previous user's events under a credential that cannot vouch for
-- those envelopes (rejected, or worse misattributed). Same refusal family
-- as the anon-rotation guard: false, "events_pending" — the host flushes,
-- then re-identifies. Anon-snapshotted work never blocks (the mint's
-- bind_anon vouches for it regardless of the verified subject), and Mode A
-- is untouched (no per-session credential exists to mismatch).
local function test_identify_refused_while_other_user_events_pending()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	seed_granted_consent()
	local token_calls = 0
	local counting_mode_b = function(overrides)
		local out = config(overrides)
		out.token_provider = function(callback)
			token_calls = token_calls + 1
			callback("token-" .. tostring(token_calls), nil, nil)
		end
		return out
	end
	local client = assert(sdk.new(counting_mode_b()))
	assert_true(client:identify("user-a"))
	assert_true(client:track("bound_to_a"))
	next_status = 202
	assert_true(client:flush({ include_summaries = false }))
	assert_equal(token_calls, 1, "A's delivery minted A's session token")
	assert_true(client:track("second_bound_to_a"))

	-- A's event is queued: the switch to B is refused, nothing flips, and
	-- the cached token that vouches for A's work stays put.
	local ok, err = client:identify("user-b")
	assert_equal(ok, false)
	assert_equal(err, "events_pending")
	assert_equal(client.user_id, "user-a", "a refused identify must not flip the identity")
	assert_equal(client.token, "token-1", "a refused identify must not drop the vouching token")

	-- The queued event drains under A's own credential — no re-mint, the
	-- queue was left intact.
	local wire_before = #requests
	assert_true(client:flush({ include_summaries = false }))
	assert_equal(#requests, wire_before + 1, "the refused identify left the queued event in place")
	assert_contains(requests[#requests].body, '"second_bound_to_a"')
	assert_contains(requests[#requests].body, '"user_id":"user-a"')
	assert_equal(requests[#requests].headers["Authorization"], "Bearer token-1")
	assert_equal(token_calls, 1, "draining A's events must not mint a new credential")

	-- Drained: the switch succeeds, and the invalidation (now safe)
	-- still drops the cached token so B's next work mints fresh.
	assert_true(client:identify("user-b"), "identify allowed once A's events drained")
	assert_equal(client.token, nil, "an accepted identity change still drops the cached token")
	assert_true(client:track("bound_to_b"))
	assert_true(client:flush({ include_summaries = false }))
	assert_equal(requests[#requests].headers["Authorization"], "Bearer token-2")
	assert_equal(token_calls, 2, "B's work minted B's own credential")

	-- Spooled work blocks the same way ACROSS a relaunch: A's failed batch
	-- spools; the next launch starts anonymous, and identifying as B before
	-- the spool drains would re-send A's envelopes under B's mint.
	reset()
	next_status = 500
	local first = assert(sdk.restart(client, counting_mode_b({ flush_interval_seconds = 9999 })))
	assert_true(first:identify("user-a"))
	assert_true(first:track("spooled_for_a"))
	assert_equal(first:flush({ include_summaries = false }), false)

	reset()
	next_status = 202
	local second = assert(sdk.restart(first, counting_mode_b({ flush_interval_seconds = 9999 })))
	assert_equal(#second.spool_batches, 1, "A's envelope is on the spool")
	local ok2, err2 = second:identify("user-b")
	assert_equal(ok2, false, "identify must refuse while another user's spooled events pend")
	assert_equal(err2, "events_pending")
	assert_true(second:flush({ include_summaries = false }))
	assert_equal(#second.spool_batches, 0)
	assert_true(second:identify("user-b"), "identify allowed once the spool drained")

	-- Mode A: no per-session credential exists to mismatch — the switch
	-- stays allowed while A's event is queued (scoped like the rotation
	-- guard, which must not over-restrict Mode A either).
	reset()
	storage.reset()
	seed_granted_consent()
	local plain = assert(sdk.new(config_mode_a()))
	assert_true(plain:identify("user-a"))
	assert_true(plain:track("queued_mode_a"))
	assert_true(plain:identify("user-b"), "Mode A identify stays allowed while events pend")
	restore()
	storage.reset()
end

-- With parking, the dispatch head can sit BEHIND the
-- queue front, so every piece of dispatch bookkeeping must key to the
-- ACTUAL dispatch-head receipt, never to index 1 — the dispatch selection
-- skips the parked front, the grant-dispatch gate holds for an
-- undispatched grant while a DIFFERENT (non-front) receipt is in flight,
-- the in-flight exemption releases only the receipt whose idempotency_key
-- is in flight, and a settled non-front receipt chains the next
-- dispatchable one while the parked front stays untouched.
local function test_gate_and_in_flight_release_key_to_dispatch_head_not_front()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Launch 1 (Mode B, signed in): an undeliverable verified GRANT that
	-- will sit parked at the FRONT of the next launch's outbox.
	next_status = 500
	local first = assert(sdk.new(config()))
	assert_true(first:identify("user-verified-example"))
	assert_true(first:set_consent(true))
	assert_true(first:shutdown("app_final"))

	-- Launch 2 (signed out, publishable key, async transport): the parked
	-- verified grant is the front; fresh anon decisions queue behind it.
	reset()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		callbacks[#callbacks + 1] = callback
	end
	local second = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(#second.consent_outbox, 1)
	assert_true(second:set_consent(false)) -- anon denial: dispatch head, behind the parked front
	assert_equal(#requests, 1, "the dispatch head is the receipt BEHIND the parked front")
	assert_contains(requests[1].body, '"analytics":false')
	assert_true(second:set_consent(true)) -- anon grant: queued while the denial is in flight
	assert_equal(#requests, 1)
	assert_equal(#second.consent_outbox, 3)
	assert_true(second:track("post_toggle_event"))

	-- The parked front grant must not gate; the undispatched anon grant
	-- must — even though the in-flight receipt is not the front.
	local flushed, reason = second:flush({ include_summaries = false })
	assert_equal(flushed, false)
	assert_equal(reason, "consent_receipt_pending")
	assert_equal(#requests, 1, "no batch while the queued anon grant awaits dispatch")

	-- The non-front in-flight denial settles: the chain dispatches the anon
	-- grant (again skipping the parked front), whose own handoff releases
	-- the gate for itself only.
	callbacks[1](nil, nil, { status = 202, response = "{}" })
	assert_equal(#requests, 2)
	assert_contains(requests[2].body, '"analytics":true')
	local batch_flushed, batch_reason = second:flush({ include_summaries = false })
	assert_equal(batch_flushed, false)
	assert_equal(batch_reason, "pending")
	assert_equal(#requests, 3, "the batch follows the dispatched anon grant")
	assert_true(requests[3].url:find("/v1/events:batch", 1, true) ~= nil)
	callbacks[2](nil, nil, { status = 202, response = "{}" })
	callbacks[3](nil, nil, { status = 202, response = '{"accepted":1}' })

	-- The parked front was never dispatched, never released, never pruned;
	-- the settled non-front receipts reset the retry bookkeeping.
	assert_equal(#second.consent_outbox, 1, "only the parked front remains")
	assert_equal(second.consent_outbox[1].kind, "user_verified")
	assert_equal(second:snapshot().consent_recorded, 2)
	assert_equal(second.consent_backoff_attempt, 0)
	assert_true(not second:consent_send_deferred(),
		"settled non-front receipts must leave no stale deferral behind")
	http.request = original_request
	restore()
	storage.reset()
end

-- Most-vouching dispatch-credential selection in the dual-credential
-- configuration (token_provider + publishable_key via app_url): a receipt
-- rides the minted Mode B token whenever it vouches for the receipt's
-- actor — the current verified user, or the CURRENT anon the mint binds as
-- its subject — so a current-anon GRANT stays deliverable (the publishable
-- key would take the terminal grant 403). Only a receipt the token cannot
-- vouch for (a HISTORIC-anon actor) falls back to the publishable key, the
-- one credential that can still carry it, with no mint. A 401 stays
-- classified by the credential the dispatch ACTUALLY USED: a minted-token
-- 401 re-mints and retries the same receipt; a publishable-key 401 is
-- terminal (the static key can never change) and must not invalidate the
-- cached Mode B token.
local function test_most_vouching_credential_and_401_follows_credential_used()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local token_calls = 0
	local dual = function()
		return config({
			app_url = "http://localhost:9090", remote_config_enabled = true,
			publishable_key = "sp_ingest_publishable_key",
			token_provider = function(callback)
				token_calls = token_calls + 1
				callback("token-" .. tostring(token_calls), nil, nil)
			end,
		})
	end
	local client = assert(sdk.new(dual()))
	-- a current-anon receipt (pre-identify) rides the minted token — and its
	-- 401 re-mints and retries the SAME receipt
	next_status = 401
	assert_true(client:set_consent(false))
	assert_equal(#requests, 1)
	assert_equal(requests[1].headers["Authorization"], "Bearer token-1",
		"a current-anon receipt rides the minted token, not the key")
	assert_equal(#client.consent_outbox, 1, "a minted-token 401 must retain the receipt")
	next_status = 202
	client:update(client.config.flush_interval_seconds)
	assert_equal(#requests, 2)
	assert_equal(requests[2].headers["Authorization"], "Bearer token-2")
	assert_contains(requests[2].body, '"kind":"anon"')
	assert_equal(#client.consent_outbox, 0)

	-- a current-anon GRANT rides the token too and DELIVERS — under the
	-- publishable key it would be the terminal grant 403
	assert_true(client:set_consent(true))
	assert_equal(#requests, 3)
	assert_equal(requests[3].headers["Authorization"], "Bearer token-2",
		"a still-valid cached token is reused for a vouched receipt")
	assert_contains(requests[3].body, '"categories":{"analytics":true}')
	assert_equal(client:snapshot().consent_recorded, 2)

	-- a verified receipt rides the token by the vouching predicate (the
	-- identity change re-mints: identify() drops the cached token)
	assert_true(client:identify("user-verified-example"))
	assert_true(client:set_consent(true))
	assert_equal(#requests, 4)
	assert_equal(requests[4].headers["Authorization"], "Bearer token-3")
	assert_contains(requests[4].body, '"kind":"user_verified"')
	assert_equal(#client.consent_outbox, 0)

	-- relaunch with a HISTORIC-anon receipt on disk (the dual configuration
	-- keeps it at load): the token cannot vouch for that actor, so it
	-- dispatches under the publishable key, with no mint
	local _, outbox_path = stored_consent_outbox_record(stores)
	assert_true(outbox_path ~= nil)
	stores[outbox_path] = { receipts = { {
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-historic",
		kind = "anon",
		categories = { analytics = false },
		decided_at = "2026-07-01T00:00:00Z",
		idempotency_key = "receipt-historic-anon",
		anonymous_id = "anon-historic",
	} } }
	storage.reset() -- drop the in-memory shadow so the seeded FILE is what loads
	reset()
	next_status = 202
	local minted_before = token_calls
	local second = assert(sdk.new(dual()))
	assert_equal(#requests, 1, "the historic-anon receipt dispatches at boot")
	assert_equal(requests[1].headers["Authorization"], "Bearer sp_ingest_publishable_key",
		"a historic-anon actor stays on the publishable key")
	assert_contains(requests[1].body, '"actor_identifier":"anon-historic"')
	assert_equal(token_calls, minted_before, "a historic-anon dispatch must not mint")
	assert_equal(#second.consent_outbox, 0)

	-- with a token cached for current-anon work, a publishable-key 401 on a
	-- historic receipt is terminal and must NOT invalidate that token
	assert_true(second:set_consent(false))
	assert_equal(requests[2].headers["Authorization"], "Bearer token-" .. tostring(token_calls))
	local cached = second.token
	assert_true(cached ~= nil)
	second.consent_outbox = { {
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-historic-2",
		kind = "anon",
		categories = { analytics = false },
		decided_at = "2026-07-01T00:00:00Z",
		idempotency_key = "receipt-historic-anon-2",
		anonymous_id = "anon-historic-2",
	} }
	next_status = 401
	second:update(second.config.flush_interval_seconds)
	assert_equal(#requests, 3)
	assert_equal(requests[3].headers["Authorization"], "Bearer sp_ingest_publishable_key")
	assert_equal(#second.consent_outbox, 0, "a publishable-key 401 must drop the receipt")
	assert_equal(second.token, cached,
		"a publishable-key 401 must not invalidate the cached Mode B token")
	next_status = 202
	second:update(second.config.flush_interval_seconds)
	assert_equal(#requests, 3, "a publishable-key 401 must not be retried")
	restore()
	storage.reset()
end

-- Current receipts carry their actor class and decision-time anonymous snapshot.
local function test_receipt_metadata_required(field)
	reset(); storage.reset()
	local stores, restore = install_stub_sys_storage()
	next_status = 500
	local seeder = assert(sdk.new(config_mode_a()))
	assert_true(seeder:set_consent(false))
	local record, outbox_path = stored_consent_outbox_record(stores)
	assert_true(record ~= nil and outbox_path ~= nil)
	local current = record.receipts[1]
	assert_equal(current.kind, "anon")
	assert_equal(current.anonymous_id, seeder.anonymous_id)
	seeder:finish_teardown()
	local variants = field == "kind" and {
		{}, { value = "user_unverified" }, { value = 42 }, { value = false },
	} or { {} }
	for _, variant in ipairs(variants) do
		local malformed = {}
		for key, value in pairs(current) do malformed[key] = value end
		malformed.idempotency_key = "incomplete-receipt"
		malformed[field] = variant.value
		stores[outbox_path] = { receipts = { malformed, current } }
		storage.reset()
		local loaded, err = storage.load_consent_outbox(identity_scope)
		assert_equal(#loaded, 1, "incomplete " .. field .. " cannot be restored")
		assert_equal(loaded[1].idempotency_key, current.idempotency_key,
			"the complete sibling stays readable")
		assert_equal(err, "consent_outbox_read_failed",
			"a refused receipt keeps the trail unaccounted")
		local ok, reason = storage.flush_consent_outbox(identity_scope)
		assert_equal(ok, false); assert_equal(reason, "consent_outbox_held")
		assert_equal(#stores[outbox_path].receipts, 2,
			"a normal retry cannot overwrite evidence of a possible denial")
	end
	restore(); storage.reset()
end

-- A complete anon receipt with a foreign actor is still unvouchable in Mode B.
local function test_foreign_actor_receipt_dropped_mode_b_only_kept_dual()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- seed a real record once to learn the outbox path, then replace it
	-- with a complete current-shaped foreign-actor record
	next_status = 500
	local seeder = assert(sdk.new(config({ anonymous_id = "anon-current" })))
	assert_true(seeder:set_consent(false))
	local _, outbox_path = stored_consent_outbox_record(stores)
	assert_true(outbox_path ~= nil)
	local function foreign_actor_entry(key)
		return {
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "foreign-anon-example",
			kind = "anon",
			categories = { analytics = false },
			decided_at = "2026-07-01T00:00:00Z",
			idempotency_key = key,
			anonymous_id = "anon-current",
		}
	end
	local function current_anon_entry(key)
		return {
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "anon-current",
			kind = "anon",
			categories = { analytics = false },
			decided_at = "2026-07-01T00:00:01Z",
			idempotency_key = key,
			anonymous_id = "anon-current",
		}
	end
	stores[outbox_path] = { receipts = {
		foreign_actor_entry("receipt-foreign-actor"),
		current_anon_entry("receipt-current-anon"),
	} }
	storage.reset() -- drop the in-memory shadow so the planted record is what loads

	-- Mode-B-only: the user-actor entry drops at load; the current-anon
	-- entry behind it still delivers under the mint — no wedge, and the
	-- unvouchable actor never touches the wire.
	reset()
	next_status = 202
	local issues = {}
	local upgraded = assert(sdk.new(config({
		anonymous_id = "anon-current",
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_equal(#requests, 1, "the deliverable current-anon receipt still dispatches")
	assert_contains(requests[1].body, '"idempotency_key":"receipt-current-anon"')
	assert_not_contains(requests[1].body, "foreign-anon-example")
	assert_equal(issues[1].scope, "consent")
	assert_equal(issues[1].status, "dropped")
	assert_equal(issues[1].code, "identity_changed")
	assert_equal(issues[1].count, 1)
	assert_equal(#upgraded.consent_outbox, 0, "delivered plus dropped leaves nothing retained")
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 0, "the drop is persisted")

	-- Belt: an unvouchable anon receipt reaching the mirror mid-process is
	-- skipped by dispatch selection — never sent under the token — and the
	-- receipt appended behind it still delivers.
	upgraded.consent_outbox[#upgraded.consent_outbox + 1] =
		foreign_actor_entry("receipt-injected")
	local wire_before = #requests
	assert_true(upgraded:set_consent(false))
	assert_equal(#requests, wire_before + 1, "the receipt behind the unvouchable one still delivers")
	assert_contains(requests[#requests].body, '"actor_identifier":"anon-current"')
	assert_not_contains(requests[#requests].body, "foreign-anon-example")

	-- Dual (token_provider + publishable_key): the SAME complete receipt is retained
	-- at load and delivers under the publishable key — the historic-actor
	-- path, unchanged.
	reset()
	storage.reset()
	stores[outbox_path] = { receipts = { foreign_actor_entry("receipt-foreign-actor-dual") } }
	storage.reset() -- the overwritten FILE is what the dual client loads
	next_status = 202
	local dual_issues = {}
	local dual = assert(sdk.new(config({
		anonymous_id = "anon-current",
		app_url = "http://localhost:9090", remote_config_enabled = true,
		publishable_key = "sp_ingest_publishable_key",
		diagnostics = function(issue)
			dual_issues[#dual_issues + 1] = issue
		end,
	})))
	assert_equal(#dual_issues, 0, "with a publishable key the foreign-actor receipt is NOT dropped")
	assert_equal(#requests, 1, "the foreign-actor receipt re-sends under the key")
	assert_equal(requests[1].headers["Authorization"], "Bearer sp_ingest_publishable_key")
	assert_contains(requests[1].body, '"actor_identifier":"foreign-anon-example"')
	assert_contains(requests[1].body, '"kind":"anon"')
	assert_equal(dual:snapshot().consent_recorded, 1)
	restore()
	storage.reset()
end

-- Fleet rule (restore-across-override): a configured anonymous_id override
-- that REPLACES a different valid persisted actor boots a FRESH identity —
-- consent "unknown" (the old actor's persisted decision is ignored, never
-- applied to the new actor), the old actor's spool purged by the standard
-- non-granted init path, and the identity rewrite persists the override with
-- NO consent key carried over. Without this, the new actor would boot
-- "granted" without ever deciding, load the old actor's envelopes, and the
-- boot rewrite would durably re-record the old decision under the new id.
local function test_anonymous_override_mismatch_boots_fresh_identity()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Launch 1: actor "anon-one" grants (receipt acked), then a transient
	-- publish failure leaves granted-era envelopes on the durable spool.
	local first = assert(sdk.new(config({
		anonymous_id = "anon-one",
		flush_interval_seconds = 9999,
	})))
	assert_true(first:set_consent(true))
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"actor_identifier":"anon-one"')
	local first_key = requests[1].body:match('"idempotency_key":"([^"]+)"')
	local first_decided = requests[1].body:match('"decided_at":"([^"]+)"')
	assert_true(first_key ~= nil and first_decided ~= nil)
	next_status = 500
	assert_true(first:track("granted_era_event"))
	assert_equal(first:flush(), false)
	assert_true(first:shutdown("app_final"))
	local spool_before = stored_spool_record(stores)
	assert_true(spool_before ~= nil and #spool_before.events > 0,
		"launch 1 must leave a granted-era spool behind")

	-- Launch 2: a DIFFERENT override. Fresh identity: consent unknown, the
	-- old actor's spool purged unloaded, nothing laundered into the record.
	reset()
	next_status = 202
	socket.now = socket.now + 5 -- a later wall clock for the fresh decision
	local issues = {}
	local second = assert(sdk.new(config({
		anonymous_id = "anon-two",
		flush_interval_seconds = 9999,
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_equal(second.anonymous_id, "anon-two")
	assert_equal(second.consent_state, "unknown",
		"an overriding actor must not inherit the previous actor's decision")
	assert_equal(#second.spool_batches, 0, "the old actor's spool must not load")
	assert_equal(second.spool_purge_pending, false)
	assert_equal(#stored_spool_record(stores).events, 0,
		"the old actor's spool is purged by the non-granted init path")
	local blocked, blocked_err = second:track("blocked_after_override")
	assert_equal(blocked, false)
	assert_equal(blocked_err, "consent_unknown")
	assert_true(second:flush())
	assert_equal(#requests, 0, "a fresh identity boots dark")
	local identity_record = storage.load(identity_scope)
	assert_equal(identity_record.anonymous_id, "anon-two")
	assert_equal(identity_record.consent_analytics, nil,
		"the boot rewrite must not re-record the old decision under the new id")
	local saw_reset = false
	for i = 1, #issues do
		if issues[i].scope == "consent"
			and issues[i].code == "identity_override_changed" then
			saw_reset = true
		end
	end
	assert_true(saw_reset, "the fresh-identity reset must surface via diagnostics")

	-- A grant after the mismatch is the NEW actor's own decision: fresh
	-- receipt, fresh idempotency key, its own decided_at.
	assert_true(second:set_consent(true))
	assert_equal(#requests, 1)
	assert_equal(requests[1].url, "http://localhost:8080/v1/consent")
	assert_contains(requests[1].body, '"actor_identifier":"anon-two"')
	local fresh_key = requests[1].body:match('"idempotency_key":"([^"]+)"')
	local fresh_decided = requests[1].body:match('"decided_at":"([^"]+)"')
	assert_not_equal(fresh_key, first_key,
		"a fresh decision mints a fresh idempotency key")
	assert_not_equal(fresh_decided, first_decided,
		"a fresh decision stamps its own decided_at")
	restore()
	storage.reset()
end

-- The override rule is a MISMATCH rule: an override matching the persisted
-- actor restores the persisted decision (and the granted-era spool) exactly
-- like an override-less relaunch.
local function test_anonymous_override_match_restores_unchanged()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	local first = assert(sdk.new(config({
		anonymous_id = "anon-stable",
		flush_interval_seconds = 9999,
	})))
	assert_true(first:set_consent(true))
	next_status = 500
	assert_true(first:track("granted_era_event"))
	assert_equal(first:flush(), false)
	assert_true(first:shutdown("app_final"))

	reset()
	next_status = 202
	local second = assert(sdk.new(config({
		anonymous_id = "anon-stable",
		flush_interval_seconds = 9999,
	})))
	assert_equal(second.consent_state, "granted",
		"a matching override restores the persisted decision unchanged")
	assert_true(#second.spool_batches > 0,
		"the granted-era spool loads for re-send under the same actor")
	assert_true(second:flush())
	assert_true(#requests > 0)
	local resent = false
	for i = 1, #requests do
		if requests[i].body
			and requests[i].body:find('"event_name":"granted_era_event"', 1, true) then
			resent = true
		end
	end
	assert_true(resent, "the same actor's envelopes re-send unchanged")
	restore()
	storage.reset()
end

-- The owed-wipe rule applies to the override-mismatch purge like to every
-- other non-granted init purge: a failed wipe fails closed — the old actor's
-- record never loads, set_consent(true) is refused (spool_purge_failed) until
-- the retried wipe lands, and only then does the new actor's grant apply.
local function test_override_mismatch_purge_failure_fails_closed()
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	local first = assert(sdk.new(config({
		anonymous_id = "anon-one",
		flush_interval_seconds = 9999,
	})))
	assert_true(first:set_consent(true))
	next_status = 500
	assert_true(first:track("granted_era_event"))
	assert_equal(first:flush(), false)
	assert_true(first:shutdown("app_final"))

	reset()
	next_status = 202
	local heal = break_spool_saves()
	local second = assert(sdk.new(config({
		anonymous_id = "anon-two",
		flush_interval_seconds = 9999,
	})))
	assert_equal(second.consent_state, "unknown")
	assert_equal(second.spool_purge_pending, true,
		"a failed override-mismatch purge fails closed")
	assert_equal(#second.spool_batches, 0)
	local ok, err = second:set_consent(true)
	assert_equal(ok, false)
	assert_equal(err, "spool_purge_failed",
		"the grant is refused while the wipe is owed")
	assert_equal(second.consent_state, "unknown")
	heal()
	assert_true(second:set_consent(true))
	assert_equal(second.consent_state, "granted")
	assert_equal(#second.spool_batches, 0,
		"nothing of the old actor's spool survives the retried purge")
	assert_equal(#storage.load_spool(spool_scope), 0,
		"the retried purge cleared the old actor's record")
	restore()
	storage.reset()
end

-- A failed durable append is SURFACED, not silent: set_consent returns
-- true, nil, "consent_outbox_persist_failed" while the undelivered receipt exists
-- only in memory (delivery is still attempted — the server-side record is the
-- point; durability is the process-death backstop). persist() retries the
-- owed write even with the event spool disabled — the outbox is independent
-- of event spooling.
local function test_set_consent_surfaces_receipt_persist_failure()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local outbox_writes_fail = true
	local plain_save = sys.save
	sys.save = function(path, record)
		if outbox_writes_fail and path:sub(-15) == "-consent-outbox" then
			return false
		end
		return plain_save(path, record)
	end

	next_status = 500
	local client = assert(sdk.new(config({ spool_enabled = false })))
	assert_true(client:identify("user-example"))
	local ok, err, warning = client:set_consent(false)
	assert_equal(ok, true)
	assert_equal(warning, "consent_outbox_persist_failed",
		"an undelivered receipt without a durable copy must be surfaced")
	assert_equal(client:snapshot().consent_outbox_persist_failed >= 1, true)
	assert_equal(#client.consent_outbox, 1, "the receipt still delivers from memory")
	assert_equal(client.consent_state, "denied", "the decision itself applied")

	-- storage recovers; the focus-loss persist() retries the owed write even
	-- though the event spool is disabled
	outbox_writes_fail = false
	local persist_ok, persist_err = client:persist()
	assert_equal(persist_ok, false)
	assert_equal(persist_err, "spool_disabled", "the persist result stays about the event snapshot")
	assert_equal(client.consent_outbox_dirty, false, "persist() must retry the owed outbox write")
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the retained receipt is durable after the retry")

	-- and a delivery that acks synchronously needs no durability error even
	-- while outbox writes fail. The clock advance waits out the receipt
	-- window an earlier failure in this fixture armed.
	reset()
	outbox_writes_fail = true
	next_status = 202
	socket.now = socket.now + 2
	assert_true(client:set_consent(true),
		"a synchronously acknowledged receipt has nothing left to lose")
	restore()
	storage.reset()
end

-- A transient storage failure must never evict a receipt: a failed write
-- FAILS the save (the caller keeps the receipt in its mirror, marked owed)
-- instead of evicting toward an empty record whose write then "succeeds" —
-- which would silently drop the receipt while reporting success. And when
-- the dispatch path's immediate retry lands the owed write, set_consent
-- reports success on the CURRENT durability state, not the first attempt.
local function test_transient_outbox_save_failure_never_evicts()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local fail_next_outbox_write = true
	local plain_save = sys.save
	sys.save = function(path, record)
		if fail_next_outbox_write and path:sub(-15) == "-consent-outbox" then
			fail_next_outbox_write = false
			return false
		end
		return plain_save(path, record)
	end

	-- storage level: the fail-then-succeed sequence must fail the save and
	-- leave nothing evicted, not write an empty record and report the list
	local entry = {
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "user-example",
		kind = "anon",
		anonymous_id = "user-example",
		categories = { analytics = false },
		decided_at = "2026-07-12T00:00:00Z",
		idempotency_key = "receipt-transient",
	}
	local saved = storage.save_consent_outbox(identity_scope, { entry })
	assert_equal(saved, nil, "a failed write must fail the save, never evict toward success")
	local record = stored_consent_outbox_record(stores)
	assert_true(record == nil, "the failed write must not have produced an emptied record")
	saved = storage.save_consent_outbox(identity_scope, { entry })
	assert_equal(#saved, 1, "the retried save keeps the receipt")
	assert_equal(saved[1].idempotency_key, "receipt-transient")

	-- client level: a first-write failure healed by the dispatch path's
	-- immediate retry is durable by the time set_consent returns — success,
	-- with the receipt retained on disk for the 500-failed delivery
	reset()
	storage.reset()
	fail_next_outbox_write = true
	next_status = 500
	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:set_consent(false),
		"an append made durable by the in-call retry must not be reported as a failure")
	assert_equal(client.consent_outbox_dirty, false)
	assert_equal(#client.consent_outbox, 1, "the transiently failed delivery stays retained")
	record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the receipt is durable despite the first failed write")
	restore()
	storage.reset()
end

-- Host-supplied identifiers are clamped to 512 bytes at acceptance: the
-- identity record and every consent receipt persist them verbatim, so an
-- unbounded identifier could push those sys.save records past the engine's
-- save-file record cap (see max_identifier_bytes in client.lua). An
-- exactly-max identifier is accepted and round-trips through the identity
-- record and the receipt's actor_identifier/anonymous_id snapshot; max+1 is
-- rejected with the previous identity retained — never truncated, since
-- truncation could collide distinct identities. Out-of-bounds config
-- identities follow the same invalid-input fallback rules.
local function test_identifier_byte_clamp_boundary()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local max_user = "u" .. string.rep("x", 511)
	local over_user = "u" .. string.rep("x", 512)
	local max_anon = "a" .. string.rep("y", 511)
	local over_anon = "a" .. string.rep("y", 512)
	assert_equal(#max_user, 512)
	assert_equal(#over_user, 513)

	local client = assert(sdk.new(config()))
	-- exactly-max anonymous_id accepted; it persists to the identity record
	assert_true(client:set_anonymous_id(max_anon))
	assert_equal(client.anonymous_id, max_anon)
	assert_equal(storage.load(identity_scope).anonymous_id, max_anon)
	-- max+1 rejected; the previous identity is retained, not truncated
	local ok, err = client:set_anonymous_id(over_anon)
	assert_equal(ok, false)
	assert_equal(err, "invalid_anonymous_id")
	assert_equal(client.anonymous_id, max_anon, "the previous anonymous_id must be retained")
	assert_equal(storage.load(identity_scope).anonymous_id, max_anon)

	-- exactly-max user_id accepted; max+1 rejected with the previous retained
	assert_true(client:identify(max_user))
	assert_equal(client.user_id, max_user)
	ok, err = client:identify(over_user)
	assert_equal(ok, false)
	assert_equal(err, "invalid_user_id")
	assert_equal(client.user_id, max_user, "the previous user_id must be retained")

	-- the receipt snapshots the accepted max-length identifiers verbatim and
	-- they round-trip through the durable outbox (500 keeps it retained)
	next_status = 500
	assert_true(client:set_consent(true))
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1)
	assert_equal(record.receipts[1].actor_identifier, max_user)
	assert_equal(record.receipts[1].anonymous_id, max_anon)
	local loaded = storage.load_consent_outbox(identity_scope)
	assert_equal(loaded[1].actor_identifier, max_user, "a max-length actor must round-trip the outbox")

	-- config-supplied identities over the bound fall back like any other
	-- invalid config identity: user_id unset, anonymous_id from the store
	local follower = assert(sdk.restart(client, config({ user_id = over_user, anonymous_id = over_anon })))
	assert_equal(follower.user_id, nil, "an out-of-bounds config user_id must be ignored")
	assert_equal(follower.anonymous_id, max_anon,
		"an out-of-bounds config anonymous_id must fall back to the stored identity")


	restore()
	storage.reset()
end

-- The wedge the identifier clamp exists to prevent (a follow-up to #30's
-- SECURITY caveats): Defold's sys.save caps a record at ~512 KB and a
-- failed consent-outbox write deliberately never evicts, so ONE receipt
-- carrying an oversized host-supplied identifier used to fail the outbox
-- write on every retry — the record stayed owed (dirty) forever and
-- shutdown() wedged in consent_pending. Simulated with a size-capped
-- sys.save standing in for the engine's record cap: (a) at the storage
-- level an entry with an out-of-bounds actor still fails persistently (the
-- wedge vector the unclamped acceptance path used to feed); (b) at the
-- client level the clamp keeps such an identifier from ever entering, the
-- outbox record stays byte-sane and writable, and shutdown() completes over
-- the durably retained receipt.
local function test_oversized_identifier_cannot_wedge_consent_teardown()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	-- Scaled-down stand-in for the engine's fixed save-record cap: a record
	-- whose encoded size exceeds it fails to save, exactly like sys.save
	-- refusing a > 512 KB table.
	local record_cap = 4096
	local plain_save = sys.save
	sys.save = function(path, record)
		if #json.encode(record) > record_cap then
			return false
		end
		return plain_save(path, record)
	end

	-- (a) storage level: an entry with an oversized actor_identifier used to
	-- fail the outbox write on EVERY attempt (a failed write never evicts, so
	-- the record could never converge — the wedge). The sanitizer now drops
	-- it fail-safe, like any malformed entry, so the write SUCCEEDS without
	-- it and the persisted record stays byte-sane
	local oversized_entry = {
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = string.rep("x", record_cap),
		kind = "anon",
		anonymous_id = "anon-current",
		categories = { analytics = true },
		decided_at = "2026-07-19T00:00:00Z",
		idempotency_key = "receipt-oversized",
	}
	local saved = storage.save_consent_outbox(identity_scope, { oversized_entry })
	assert_true(saved ~= nil, "the write must succeed once the oversized entry is dropped")
	assert_equal(#saved, 0, "the oversized entry must be dropped at sanitize, never persisted")
	local seeded = stored_consent_outbox_record(stores)
	assert_true(seeded ~= nil and #seeded.receipts == 0,
		"the durable record persists without the oversized entry")

	-- (b) client level: the clamp rejects the oversized identifier at
	-- acceptance, so no receipt can ever carry it
	local oversized_user = string.rep("x", record_cap)
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			callback(nil, nil, "token backend down")
		end,
	})))
	local ok, err = client:identify(oversized_user)
	assert_equal(ok, false)
	assert_equal(err, "invalid_user_id")
	assert_equal(client.user_id, nil, "the oversized identifier must not enter")

	-- the decision's receipt snapshots the in-bounds anonymous_id instead
	-- and is durably retained (no token: delivery waits for the next launch)
	assert_true(client:set_consent(true), "the outbox write must succeed with clamped identifiers")
	assert_equal(client.consent_outbox_dirty, false)
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1)
	assert_equal(record.receipts[1].actor_identifier, client.anonymous_id)
	assert_true(#json.encode(record) <= record_cap, "the persisted outbox record stays byte-sane")

	-- and teardown COMPLETES over the durable receipt instead of wedging in
	-- consent_pending
	assert_true(client:shutdown("app_final"),
		"shutdown must not wedge in consent_pending when identifiers are clamped")
	assert_equal(client.initialized, false)


	restore()
	storage.reset()
end

-- A receipt in flight when shutdown() tears the client down settles its own
-- bookkeeping, but must NOT chain the next retained receipt onto the wire —
-- the SDK is torn down; the remaining durable receipts re-send next launch.
local function test_no_receipt_chaining_after_shutdown()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	local original_request = http.request
	local callbacks = {}
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		callbacks[#callbacks + 1] = callback
	end

	local client = assert(sdk.new(config()))
	assert_true(client:identify("user-example"))
	assert_true(client:set_consent(false))
	local ok = client:set_consent(true)
	assert_true(ok, "the queued second receipt is durably retained")
	assert_equal(#requests, 1, "the second receipt queues behind the in-flight first")
	assert_equal(#client.consent_outbox, 2)

	-- both receipts are safely on disk, so teardown completes over the
	-- in-flight send
	assert_true(client:shutdown("app_final"))
	assert_equal(client.initialized, false)

	-- the late ack settles the first receipt but must not dispatch the second
	callbacks[1](nil, nil, { status = 202, response = "" })
	assert_equal(#requests, 1, "no receipt may be dispatched after teardown")
	assert_equal(client:snapshot().consent_recorded, 1)
	local record = stored_consent_outbox_record(stores)
	assert_equal(#record.receipts, 1, "the remaining receipt stays durably retained")

	-- the next launch delivers it once the session vouches for its verified
	-- actor again (parked until then)
	reset()
	callbacks = {}
	http.request = original_request
	next_status = 202
	local second = assert(sdk.new(config()))
	assert_equal(#requests, 0, "the verified receipt stays parked before identify")
	assert_true(second:identify("user-example"))
	assert_equal(#requests, 1)
	assert_contains(requests[1].body, '"categories":{"analytics":true}')
	assert_equal(second:snapshot().consent_recorded, 1)
	restore()
	storage.reset()
end

-- Synthetic conflict responses still use ordinary terminal handling and diagnostics.
local function test_schema_revision_mismatch_409_is_terminal()
	reset()
	storage.reset()
	seed_granted_consent()
	local served = "sha256:" .. string.rep("cd", 32)
	local issues = {}
	next_status = 409
	next_response_body = '{"error":{"code":"schema_revision_mismatch",'
		.. '"message":"the declared schema revision does not match the schema revision this server serves",'
		.. '"details":[{"field":"X-ShardPilot-Schema-Revision","code":"schema_revision_mismatch"}]}}'
	next_response_headers = { ["x-shardpilot-schema-revision"] = served }
	local client = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	assert_true(client:identify("user-example"))
	assert_true(client:track("boot"))
	local logged = {}
	local function capture_print(...)
		local parts = {}
		for i = 1, select("#", ...) do
			parts[#parts + 1] = tostring((select(i, ...)))
		end
		logged[#logged + 1] = table.concat(parts, "\t")
	end
	local real_print = print
	print = capture_print
	local ok = client:flush({ include_summaries = false })
	print = real_print
	assert_equal(ok, false)
	assert_equal(#requests, 1, "a schema-revision 409 must never trigger an immediate retry")
	assert_equal(client:snapshot().last_error, "http_409:schema_revision_mismatch")
	-- Terminal: dropped, not retained for retry, no deferral or backoff.
	assert_equal(client.in_flight_batch, nil)
	assert_equal(client.publish_retry_after_ms, nil)
	assert_equal(client.publish_backoff_attempt, 0)
	assert_equal(client:snapshot().dropped, 1)
	-- Never spooled: a terminal reject must not re-send on a later launch.
	assert_equal(#client.spool_record, 0)
	-- Surfaced through diagnostics like every batch-level rejection.
	assert_equal(#issues, 1)
	assert_equal(issues[1].scope, "batch")
	assert_equal(issues[1].code, "schema_revision_mismatch")
	-- No revision-specific configuration or log advice remains.
	assert_equal(#logged, 0, "no obsolete configuration advice")
	-- The pipeline is not wedged: a fresh batch publishes immediately.
	reset()
	assert_true(client:track("after"))
	assert_true(client:flush({ include_summaries = false }))
	assert_equal(#requests, 1)

	-- A DIFFERENT 409 code: same terminal transport handling, no
	-- schema-revision log line.
	reset()
	next_status = 409
	next_response_body = '{"error":{"code":"workspace_override_conflict","message":"conflict"}}'
	assert_true(client:track("other"))
	logged = {}
	print = capture_print
	local other_ok = client:flush({ include_summaries = false })
	print = real_print
	assert_equal(other_ok, false)
	assert_equal(client:snapshot().last_error, "http_409:workspace_override_conflict")
	assert_equal(client.in_flight_batch, nil)
	assert_equal(#logged, 0, "ordinary conflicts do not print configuration advice")
	storage.reset()
end

local function test_supports_capability_discovery()
	assert_equal(sdk.supports("consent_receipt_outbox"), true)
	assert_equal(sdk.supports("consent_state_denied_forced_minor"), true)
	assert_equal(sdk.supports("consent_policy_age_ads_rules"), true)
	assert_equal(sdk.supports("schema_revision_declaration"), false)
	assert_equal(sdk.supports("time_travel"), false)
	assert_equal(sdk.supports(nil), false)
	assert_equal(sdk.supports(42), false)
end

-- A successful pause upload can move the session start to the wire
-- before the resume. Count both locations without deduplicating them.
local function sent_and_queued(client)
	local events = {}
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do events[#events + 1] = event end
	end
	for _, event in ipairs(client.queue.items) do events[#events + 1] = event end
	return events
end

local tests = {
	function()
		local old_info, old_print = sys.get_engine_info, print
		local function run(debug_build, rejected)
			reset()
			storage.reset()
			local lines = {}
			sys.get_engine_info = function() return { is_debug = debug_build } end
			print = function(line) lines[#lines + 1] = line end
			local core = require("test.inspect_client").wrap(dofile("shardpilot/client.lua"))
			local c = assert(core.new(config()))
			assert_equal(c:track("no_choice"), false)
			assert_equal(c:session_start(), false)
			assert_equal(#requests, 0)
			assert_true(c:shutdown())
			for i = 1, 4 do
				reset()
				storage.reset()
				seed_granted_consent()
				-- Route the separate per-event diagnostics to the host.
				local sender = assert(core.new(config({ diagnostics = function() end })))
				if rejected then
					next_status = 202
					next_response_body = '{"accepted":0,"rejected":1,"events":[{"status":"rejected","code":"private_input"}]}'
				elseif i <= 2 then
					next_status = 400
					next_response_body = '{"error":{"code":"validation_failed","message":"private details"}}'
				else
					next_response_body = '{"accepted":1,"rejected":0,"duplicates":0}'
				end
				assert_true(sender:track("first"))
				sender:flush()
				sender:shutdown()
			end
			sys.get_engine_info, print = old_info, old_print
			storage.reset()
			return lines
		end
		assert_equal(#run(false), 0)
		assert_equal(#run("true"), 0)
		local rejected = run(true, true)
		assert_equal(#rejected, 2, "a rejected event in a 202 is never a connection confirmation")
		assert_equal(rejected[2], "ShardPilot was refused (202, request_refused): check the SDK key and the environment develop.")
		local lines = run(true)
		assert_equal(#lines, 3, "one line per debug outcome across clients")
		assert_true(lines[1]:find("no analytics choice was made", 1, true) ~= nil)
		assert_equal(lines[2], "ShardPilot was refused (400, validation_failed): check the SDK key and the environment develop.")
		assert_equal(lines[3], "ShardPilot is connected: the first events reached app-example, develop.")
	end,
	function()
		for _, explicit in ipairs({ true, false }) do
			reset()
			storage.reset()
			seed_granted_consent()
			local c = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
			if explicit then assert_true(c:session_start()) else assert_true(c:track("first_action")) end
			c:update(0)
			assert_equal(#requests, 1, "the first admitted event must not wait for the interval")
			local first = json_decode(requests[1].body).events
			assert_equal(#first, 1)
			assert_equal(first[1].event_name, explicit and "app.session_started" or "first_action")
			assert_true(c:track("later_action"))
			c:update(0.1)
			assert_equal(#requests, 1, "the second event waits for normal batching")
			assert_true(c:session_start())
			c:update(0)
			assert_equal(#requests, 2, "a replacement session gets its own immediate delivery")
			local events = json_decode(requests[2].body).events
			local starts = 0
			for _, event in ipairs(events) do
				if event.event_name == "app.session_started" then
					assert_equal(event.session_id, c.session_id)
					starts = starts + 1
				end
			end
			assert_equal(starts, 1)
			c:shutdown()
			storage.reset()
		end
	end,
	function()
		local previous, gettime = window, socket.gettime
		window = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
		socket.gettime = function() return socket.now end
		reset()
		storage.reset()
		local stores, restore_disk = install_stub_sys_storage()
		seed_granted_consent()
		local c = assert(sdk.new(config({ platform = "android", batch_size = 2, flush_interval_seconds = 9999 })))
		assert_true(c:session_start())
		local session = c.session_id
		assert_true(c:track("level_completed"))
		socket.now = socket.now + 20
		local held, restore = hold_http_requests()
		assert_true(c:on_window_event(1))
		assert_equal(#held, 1, "pause must start a send before any update")
		local first = json_decode(requests[1].body).events
		local disk = stored_spool_record(stores)
		assert_equal(#disk.events, 3)
		assert_equal(disk.events[1].event_id, first[1].event_id)
		assert_equal(first[1].event_name, "app.session_started")
		assert_equal(first[2].event_name, "level_completed")
		assert_true(c:on_window_event(1))
		release_held_request(held)
		assert_equal(#held, 1, "the partial tail must follow a completed batch without a frame")
		local tail = json_decode(requests[2].body).events
		assert_equal(#tail, 1)
		assert_equal(tail[1].event_id, disk.events[3].event_id)
		assert_equal(tail[1].event_name, "app.backgrounded")
		assert_equal(tail[1].props.active_seconds, 20)
		assert_equal(tail[1].session_id, session)
		release_held_request(held)
		assert_equal(#held, 0)
		local acked = stored_spool_record(stores)
		assert_true(not acked or not acked.events or #acked.events == 0, "ack removed the durable copies")
		socket.now = socket.now + 4
		assert_true(c:on_window_event(2))
		socket.now = socket.now + 3
		assert_true(c:on_window_event(1))
		assert_equal(json_decode(requests[3].body).events[1].props.active_seconds, 23)
		release_held_request(held)
		assert_true(c:on_window_event(2))
		assert_true(c:track("app.backgrounded", { from_host = true }))
		assert_true(c:on_window_event(1))
		local host = json_decode(requests[4].body).events
		assert_equal(#host, 1)
		assert_true(host[1].props.from_host)
		release_held_request(held)
		assert_equal(#requests, 4)
		assert_equal(c.session_id, session)
		restore()
		window, socket.gettime = previous, gettime
		c:shutdown()
		restore_disk()
		storage.reset()
	end,
	function()
		local previous = window
		window = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
		reset()
		storage.reset()
		seed_granted_consent()
		local answer
		local c = assert(sdk.new(config({ platform = "ios", spool_enabled = false,
			token_provider = function(done) answer = done end, flush_interval_seconds = 9999 })))
		assert_true(c:session_start())
		local saved, reason = c:on_window_event(1)
		assert_equal(saved, false)
		assert_equal(reason, "spool_disabled")
		assert_equal(#requests, 0)
		answer("client-token-placeholder")
		assert_equal(#requests, 1, "the pending token must release the pause upload before another frame")
		assert_equal(json_decode(requests[1].body).events[2].event_name, "app.backgrounded")
		assert_true(c:on_window_event(2))
		next_status, next_response_headers = 429, { ["Retry-After"] = "300" }
		assert_true(c:track("level_finished"))
		assert_equal(c:flush(), false)
		assert_equal(#requests, 2)
		c:on_window_event(1)
		assert_equal(#requests, 2, "a pause must keep the server deadline")
		window = previous
		c:shutdown()
		storage.reset()
	end,
	test_config_validation,
	test_singleton_guard,
	test_id_generator_seeds_without_caller,
	test_platform_maps_html5_to_web,
	test_app_first_payload,
	test_screen_view_does_not_mutate_caller_props,
	progression_tests.emit_the_canonical_events,
	progression_tests.optional_keys_are_absent_not_zero,
	progression_tests.props_in_the_optional_slot_are_props,
	progression_tests.refuse_the_schema_bounds,
	progression_tests.inherit_the_consent_gate,
	progression_tests.refuse_a_non_client_source,
	progression_tests.ad_emits_the_canonical_event,
	progression_tests.ad_omits_the_empty_optional_strings,
	progression_tests.ad_refuses_the_schema_bounds,
	progression_tests.ad_refuses_non_finite_revenue,
	progression_tests.ad_measures_lengths_in_code_points,
	progression_tests.ad_whitespace_optional_is_absent_not_fatal,
	progression_tests.ad_inherits_the_consent_gate_and_the_source_pin,
	test_session_start_renews_session_and_resets_sequence,
	test_session_start_rolls_back_on_enqueue_failure,
	test_session_start_rolls_back_on_invalid_props,
	test_track_snapshots_identity_session_and_time,
	test_track_snapshots_timestamp_props_context_and_sequence_order,
	test_track_rejects_cyclic_or_too_deep_snapshots,
	test_bounded_queue_drop,
	test_token_provider_failure,
	test_identity_validation,
	test_anonymous_id_in_memory_round_trip,
	test_configured_anonymous_id_overrides_and_persists,
	test_consent_tri_state_gating_and_queue_clear,
	test_consent_denied_clears_retained_batch,
	test_consent_send_failure_is_quiet,
	test_consent_denied_drops_in_flight_batch_on_retryable_failure,
	test_consent_decision_defers_until_token_arrives,
	test_session_end_while_denied_completes_locally,
	test_consent_retained_after_unauthorized_and_resent_with_fresh_token,
	test_lazy_session_rolls_back_on_enqueue_failure,
	test_mode_a_401_drops_batch_without_retry,
	test_mode_a_401_drops_pending_consent,
	test_set_anonymous_id_rejected_while_events_pending_mode_b,
	test_set_anonymous_id_allowed_while_pending_mode_a,
	test_set_anonymous_id_remints_token_after_rotation_mode_b,
	test_diagnose_tolerates_non_string_fields,
	test_set_anonymous_id_rejected_while_token_request_in_flight,
	test_consent_denial_clears_stale_publish_deferral,
	test_denied_in_flight_429_sets_no_stale_deferral,
	test_set_anonymous_id_rejected_while_consent_pending_mode_b,
	test_consent_receipts_deliver_serially_in_decision_order,
	test_shutdown_waits_for_deferred_consent,
	test_set_consent_reports_persist_failure,
	test_storage_namespace_varies_with_app_config,
	test_storage_uses_app_scoped_save_file,
	test_shutdown_completes_when_consent_denied,
	test_async_token_provider_retains_queued_events,
	test_unauthorized_invalidates_token_and_retains_batch,
	test_retryable_failures_retain_batch,
	test_non_retryable_failure_drops_batch,
	test_token_expiry_refresh,
	test_token_provider_rejects_non_numeric_expiry,
	test_update_honors_flush_interval,
	test_perf_and_ping_samples_are_bounded,
	test_perf_and_network_summaries,
	test_shutdown_emits_session_end,
	test_session_end_queue_full_keeps_session_active,
	test_shutdown_queue_full_completes_after_final_flush,
	test_flush_and_shutdown_wait_for_async_publish,
	test_singleton_shutdown_tears_down_at_the_deadline_after_retryable_failure,
	test_batch_response_surfaces_per_event_outcomes,
	test_batch_response_surfaces_suppressed_no_consent,
	test_batch_response_without_events_array_keeps_accepted,
	test_retry_after_defers_next_publish,
	test_503_retry_after_defers_next_publish,
	test_flush_sends_consent_receipt_before_event_batch,
	test_grant_receipt_retry_after_defers_event_publish,
	test_shutdown_completes_with_only_deferred_grant_receipt,
	test_grant_behind_deferred_head_receipt_holds_events,
	test_grant_behind_head_holds_events_until_dispatched,
	test_toggled_grant_behind_in_flight_head_still_holds_events,
	test_restart_dispatches_retained_grant_before_first_batch,
	test_successful_publish_clears_deferral,
	test_backoff_on_sustained_transient_failures,
	test_retry_wake_republishes_without_a_flush_tick,
	test_error_envelope_is_surfaced,
	test_diagnostics_hook_errors_are_swallowed,
	test_invalid_diagnostics_rejected,
	test_mode_a_publishable_key_is_bearer,
	test_mode_a_consent_uses_publishable_key_bearer,
	test_client_source_keeps_anonymous_id_both_modes,
	test_get_anonymous_id_matches_wire,
	test_track_before_session_start_lazily_opens_session,
	spool_tests.persists_transient_failure_and_resends_next_launch,
	spool_tests.overflow_evicts_oldest_first,
	spool_tests.corrupted_record_starts_clean,
	-- Inline to preserve the main chunk's Lua 5.4 local-variable headroom.
	function()
		reset(); storage.reset()
		local saved = { get_save_file = sys.get_save_file, save = sys.save, load = sys.load }
		local stores = {}
		sys.get_save_file = function(scope, name) return scope .. "/" .. name end
		sys.save = function(path, record) stores[path] = record; return true end
		sys.load = function(path) return stores[path] end
		local ok, err = pcall(function()
			local names = { "app.session_ended", "session_end", "tutorial_start", "tutorial_step_complete", "tutorial_complete" }
			local events = {}
			for i, name in ipairs(names) do events[i] = { event_id = "current-" .. i, event_name = name } end
			assert_true(storage.save_spool(spool_scope, events, 100, 100000))
			storage.reset()
			local loaded = storage.load_spool(spool_scope)
			assert_equal(#loaded, #events, "current writer envelopes survive reload")
			for i, name in ipairs(names) do
				assert_equal(loaded[i].event_name, name, "spool replay preserves caller event names")
				assert_equal(loaded[i].event_id, "current-" .. i)
			end
		end)
		sys.get_save_file, sys.save, sys.load = saved.get_save_file, saved.save, saved.load
		assert_true(ok, err)
	end,
	spool_tests.cleared_by_denied_consent,
	test_consent_unknown_blocks_all_analytics_egress,
	test_blocked_period_samples_never_summarized,
	test_consent_unknown_purges_unproven_spool_at_init,
	test_identity_read_failure_purges_spool,
	spool_tests.permanent_reject_removes_entry_and_diagnoses,
	test_shutdown_spools_undelivered_and_finalizes,
	test_shutdown_full_queue_spools_session_end_and_summaries,
	test_persist_snapshots_queue_while_running,
	test_persist_captures_owed_summaries_across_relaunch,
	test_owed_summary_preserves_actor_across_identify_mode_a,
	test_identify_refused_while_owed_summary_pending_mode_b,
	test_set_anonymous_id_rejected_while_owed_summary_pending_mode_b,
	test_flush_drains_owed_summaries_within_same_call,
	test_persist_single_write_keeps_whole_remnant_under_caps,
	test_denial_marker_imposes_over_stale_granted_record,
	test_denial_marker_preserves_forced_minor_flavor,
	test_foreign_actor_denial_marker_stays_inert_and_undeleted,
	test_newer_denial_receipt_blocks_granted_restore,
	test_same_second_denial_tie_imposes_fail_closed,
	test_a_new_answer_is_later_than_the_one_before_it,
	test_same_second_regrant_outranks_undelivered_denial,
	test_stale_denial_marker_never_beats_newer_grant,
	test_unreadable_marker_fail_closed_stays_transient,
	-- Declared inline rather than as `local function`: Lua caps a chunk at
	-- 200 locals and this file sits at the ceiling, so one more top-level
	-- local breaks the 5.4 job while 5.1/LuaJIT still pass. The limit is per
	-- FUNCTION, so this is a function and not a do-block.
	-- The consent receipt outbox is the THIRD accepted denial witness -- shutdown
	-- finalizes on a retained receipt alone when the record and the marker both
	-- failed to write -- but its loader collapsed every failure into a bare empty
	-- list. An unreadable trail therefore read as "nothing was ever refused" and a
	-- granted record restored unconditionally. It now fails closed like the marker
	-- arm, for the session only, on BOTH shapes: a read that throws, and a file
	-- that parses while holding a receipt this build cannot understand.
	function()
	reset()
	storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-outbox-unreadable",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	-- WHOLE-TRAIL: the outbox read throws while every other file reads fine.
	local real_load = sys.load
	sys.load = function(path)
		if path:sub(-15) == "-consent-outbox" then
			error("corrupt consent outbox")
		end
		return real_load(path)
	end
	local client = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client.consent_state, "denied",
		"an unreadable receipt trail fails closed over the granted restore")
	local tok, terr = client:track("gated_event")
	assert_equal(tok, false)
	assert_equal(terr, "consent_denied")
	-- ROTATION IS REFUSED while the evidence is unreadable. The unread trail
	-- may hold a denial for the CURRENT anon; carrying the restored grant onto
	-- a new one would make that denial foreign when the file heals -- the
	-- marker reads as another actor's and the belt skips it on the anon
	-- mismatch -- so analytics would reopen under B despite A's refusal.
	local rok, rerr = client:set_anonymous_id("anon-rotated-while-imposed")
	assert_equal(rok, false)
	assert_equal(rerr, "consent_evidence_unreadable",
		"identity rotation cannot launder a denial the trail may still hold")
	-- MEMORY ONLY. persist_identity is the single place consent reaches disk,
	-- so the shadow is asserted at its own boundary: without it this call
	-- stamps the manufactured denial durably and the grant never returns.
	-- (That every write funnels through here is what makes one guard enough;
	-- the rotation refusal above is the belt on the one caller that could
	-- also carry the grant onto a different actor.)
	assert_true(client:persist_identity())
	local identity_record = nil
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil
			and identity_record.consent_analytics == "granted",
		"a maintenance identity write must not make the session refusal durable")
	-- A fresh decision ends the imposition and persists ITSELF, not the
	-- shadowed grant.
	assert_true(client:set_consent(false))
	for path, record in pairs(stores) do
		if path:sub(-9) == "-identity" then
			identity_record = record
		end
	end
	assert_true(identity_record ~= nil
			and identity_record.consent_analytics == "denied",
		"an explicit decision persists as itself once the imposition ends")
	sys.load = real_load
	restore()
	storage.reset()

	-- PARTIAL: the trail parses and holds one receipt this build refuses.
	-- The whole-record guard cannot see this, and the salvageable subset is
	-- not a complete trail.
	reset()
	storage.reset()
	local stores2, restore2 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-outbox-partial",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	for path, record in pairs(stores2) do
		if path:sub(-15) == "-consent-outbox" then
			record.receipts = { "this-entry-is-not-a-table" }
		end
	end
	storage.reset()
	local partial = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(partial.consent_state, "denied",
		"a trail holding an unreadable ENTRY fails closed too")
	-- THE DAMAGED FILE IS NOT REPLACED BY ITS SALVAGEABLE SUBSET. The mirror
	-- holds what could be read; writing that over the trail would leave a
	-- CLEAN file and the next launch would restore the grant -- the evidence
	-- destroyed by an ordinary dispatch acknowledgment rather than by anything
	-- resembling a decision. The write is refused and marked owed.
	assert_equal(partial:flush_consent_outbox(), false,
		"the outbox rewrite is held while the trail is unreadable")
	assert_true(partial.consent_outbox_dirty, "and the held write is recorded as owed")
	local on_disk = nil
	for path, record in pairs(stores2) do
		if path:sub(-15) == "-consent-outbox" then
			on_disk = record
		end
	end
	assert_true(on_disk ~= nil and on_disk.receipts[1] == "this-entry-is-not-a-table",
		"the damaged entry is still on disk, unreplaced")
	restore2()
	storage.reset()

	-- A HOLE IS NOT THE END OF THE TABLE. `#entries` measures the array prefix
	-- only, so a receipt sitting past a hole (or under a non-array key) is
	-- never visited by the shape loop and would never be counted -- the loader
	-- would report a fully understood trail while a denial sat unread behind
	-- the gap.
	reset()
	storage.reset()
	local stores4, restore4 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-outbox-hole",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	for path, record in pairs(stores4) do
		if path:sub(-15) == "-consent-outbox" then
			-- Index 2 is absent: #receipts is 1, and index 3 lives past it.
			record.receipts = {
				[1] = {
					idempotency_key = "key-visible",
					workspace_id = "ws",
					app_id = "app",
					environment_id = "env",
					actor_identifier = "anon-outbox-hole",
					kind = "anon",
					decided_at = "2026-07-08T00:00:00Z",
					decision_seq = 2,
					categories = { analytics = true },
					anonymous_id = "anon-outbox-hole",
				},
				[3] = "a receipt the prefix loop never reaches",
			}
		end
	end
	storage.reset()
	local holed = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(holed.consent_state, "denied",
		"a receipt hidden past a hole still makes the trail unreadable")
	-- A no-op id assignment rotates nothing and can launder nothing: refusing
	-- it would make a safe re-sync read as a failure.
	assert_true(holed:set_anonymous_id(holed.anonymous_id),
		"re-asserting the CURRENT id is a no-op, not a rotation")
	restore4()
	storage.reset()

	-- A NONEMPTY RECORD WITH NO receipts KEY IS NOT AN ABSENT FILE. An absent
	-- file loads as an empty table here, which is why a missing key normally
	-- means honestly empty; a record carrying something else entirely is a
	-- record this build cannot make sense of.
	reset()
	storage.reset()
	local stores5, restore5 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-outbox-nokey",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	for path, record in pairs(stores5) do
		if path:sub(-15) == "-consent-outbox" then
			record.receipts = nil
			record.something_else = "a record shape this build does not know"
		end
	end
	storage.reset()
	local nokey = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(nokey.consent_state, "denied",
		"a nonempty record without receipts is unreadable, not empty")
	restore5()
	storage.reset()

	-- THE WRITE HOLD IS THE OUTBOX'S OWN FACT, NOT THE SHARED IMPOSITION. An
	-- unreadable MARKER imposes the same session denial, but it says nothing
	-- about the outbox -- which here read perfectly. Holding the outbox write
	-- on the shared flag left an acknowledged receipt's rewrite owed forever
	-- and wedged shutdown() on consent_pending.
	reset()
	storage.reset()
	local stores6, restore6 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-marker-only",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	-- Present but not a valid denial: the marker's own unreadable arm.
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "granted",
		anonymous_id = "anon-not-a-denial",
	}))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	local marker_only = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(marker_only.consent_state, "denied",
		"the unreadable marker still imposes its session denial")
	assert_true(marker_only:flush_consent_outbox(),
		"but a READABLE outbox is not held hostage to it")
	assert_true(not marker_only.consent_outbox_dirty,
		"and its write is not left owed")
	restore6()
	storage.reset()

	-- PRESERVING THE EVIDENCE IS NOT CONDITIONAL ON HAVING A GRANT TO WITHHOLD.
	-- A denied restore imposes nothing -- there is no grant to hold back -- but
	-- it still dispatches the salvageable receipts, and their acknowledgment
	-- would rewrite the mirror over an entry that may be an undelivered denial.
	reset()
	storage.reset()
	local stores7, restore7 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-denied-restore",
		consent_analytics = "denied",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	storage.save_consent_outbox(identity_scope, {})
	for path, record in pairs(stores7) do
		if path:sub(-15) == "-consent-outbox" then
			record.receipts = { "this-entry-is-not-a-table" }
		end
	end
	storage.reset()
	local denied_restore = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(denied_restore.consent_state, "denied",
		"the denied restore stands; nothing is imposed over it")
	assert_equal(denied_restore:flush_consent_outbox(), false,
		"but the damaged trail is still held -- evidence outlives the state that read it")
	restore7()
	storage.reset()

	-- A REGENERATED ACTOR MUST NOT INHERIT THE SHADOWED GRANT. When the stored
	-- anon is missing or corrupt this boot mints a new one, which ordinarily
	-- just inherits this install's record. Combined with an imposition it stops
	-- being harmless: shadowing only the consent fields would write (new actor,
	-- restored grant), and the healed evidence's denial -- which belongs to the
	-- OLD actor -- then reads as foreign and analytics reopen. The whole write
	-- is refused, not just its consent half.
	reset()
	storage.reset()
	local stores8, restore8 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		-- Oversized: valid_identity caps the byte length, so this fails the
		-- check and the boot mints a fresh id.
		anonymous_id = string.rep("x", 600),
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	for path, record in pairs(stores8) do
		if path:sub(-15) == "-consent-outbox" then
			record.receipts = { "this-entry-is-not-a-table" }
		end
	end
	storage.reset()
	local regen = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_true(regen.anonymous_id_regenerated,
		"the corrupt stored anon really was replaced this boot")
	assert_equal(regen.consent_state, "denied",
		"and the unreadable trail withholds the inherited grant")
	assert_equal(regen:persist_identity(), false,
		"no identity write may bind the shadowed grant to an actor that never made it")
	-- AND THE BOOT'S OWN SELF-HEAL MUST NOT HAVE FIRED EITHER. That rewrite runs
	-- during construction, so it is not enough for an explicit call to be
	-- refused -- the guard has to EXIST by then, which is why the outbox is read
	-- before the identity consolidation rather than after it. If the ordering
	-- regresses, the record reaches disk as (generated id, restored grant) here,
	-- before anything can refuse it.
	local healed_record = nil
	for path, record in pairs(stores8) do
		if path:sub(-9) == "-identity" then
			healed_record = record
		end
	end
	assert_true(healed_record ~= nil and #tostring(healed_record.anonymous_id) == 600,
		"the boot self-heal did not rewrite the record under the generated id")
	restore8()
	storage.reset()

	-- SALVAGEABLE EVIDENCE STILL WINS. A damaged trail that ALSO holds a
	-- readable, strictly-newer denial receipt must not simply be refused for
	-- the session: that receipt is concrete, and concrete evidence outranks
	-- an unknown -- including by being written down, which the imposition
	-- alone must never be. If the belt compared against the IMPOSED state it
	-- would never run (that state is no longer "granted") and the stale grant
	-- would survive on disk for the next launch to restore.
	reset()
	storage.reset()
	local stores3, restore3 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-outbox-belt",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-07T00:00:00Z",
		consent_decision_seq = 1,
	}))
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	for path, record in pairs(stores3) do
		if path:sub(-15) == "-consent-outbox" then
			record.receipts = {
				"this-entry-is-not-a-table",
				{
					idempotency_key = "key-belt-denial",
					workspace_id = "ws",
					app_id = "app",
					environment_id = "env",
					actor_identifier = "anon-outbox-belt",
					kind = "anon",
					decided_at = "2026-07-08T00:00:00Z",
					decision_seq = 2,
					categories = { analytics = false },
					anonymous_id = "anon-outbox-belt",
				},
			}
		end
	end
	storage.reset()
	local belt = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(belt.consent_state, "denied",
		"the damaged trail refuses either way -- this leg is about what gets WRITTEN")
	local belt_record = nil
	for path, record in pairs(stores3) do
		if path:sub(-9) == "-identity" then
			belt_record = record
		end
	end
	assert_true(belt_record ~= nil
			and belt_record.consent_analytics == "denied"
			and belt_record.consent_decided_at == "2026-07-08T00:00:00Z",
		"the readable newer denial supersedes the imposition and IS persisted")
	restore3()
	storage.reset()
	end,
	test_belt_convergence_failure_writes_marker_witness,
	test_shutdown_refuses_while_witness_receipt_in_flight,
	test_ack_prune_hands_witness_to_marker,
	test_shutdown_refuses_denial_with_no_durable_witness,
	test_set_anonymous_id_rejected_while_spool_pending_mode_b,
	test_shutdown_fails_when_remnant_evicted_by_caps,
	spool_tests.identity_mismatch_dropped_mode_b_kept_mode_a,
	test_shutdown_without_durable_backend_keeps_old_contract,
	test_disabled_spool_clears_persisted_record_at_init,
	test_set_consent_denied_reports_failed_spool_purge_and_retries,
	test_init_purge_failure_fails_closed_and_retries,
	test_failed_ack_removal_keeps_entries_and_retries_rewrite,
	test_loaded_record_reapplies_current_caps,
	test_persisted_retry_after_defers_startup_resend,
	test_init_purge_runs_even_when_record_unreadable,
	test_grant_blocked_until_owed_purge_lands,
	test_shutdown_surfaces_terminal_failure_not_vacuous_spool,
	test_ac8_forced_minor_sole_request_is_the_receipt,
	test_forced_minor_persists_and_gates_like_denied,
	test_consent_receipt_survives_restart_and_retries_until_acked,
	test_shutdown_completes_with_durable_outbox_and_next_launch_delivers,
	test_consent_outbox_cap_evicts_oldest_pure_grants_first,
	test_consent_outbox_cap_denial_evicted_only_among_denials,
	test_grant_refused_on_denial_full_outbox_fails_closed,
	test_grant_append_proceeds_when_old_grant_evictable,
	test_outbox_load_drops_run_before_cap_enforcement,
	test_malformed_consent_outbox_dropped_failsafe,
	test_rotation_blocked_while_prune_rewrite_owed,
	test_outbox_identity_drop_narrowed_to_unsendable_anon_receipts,
	test_receipt_actor_canonical_anon_under_publishable_key,
	test_receipt_kind_verified_in_mode_b_and_emitted_by_default,
	test_consent_kind_emission_escape_hatch_suppresses_wire_field,
	test_verified_receipt_parks_signed_out_and_dispatches_when_token_returns,
	test_parked_receipt_never_blocks_dispatch_or_gates_events,
	test_rotation_allowed_with_only_parked_verified_receipts,
	test_identify_invalidates_stale_token_before_unpark_dispatch,
	test_actor_change_parking_armed_head_resets_consent_deferral,
	test_consent_window_holds_for_same_actor_and_non_parking_changes,
	test_receipt_parking_in_flight_settles_without_arming_window,
	test_identify_refused_while_other_user_events_pending,
	test_gate_and_in_flight_release_key_to_dispatch_head_not_front,
	test_most_vouching_credential_and_401_follows_credential_used,
	function() test_receipt_metadata_required("kind") end,
	function() test_receipt_metadata_required("anonymous_id") end,
	test_foreign_actor_receipt_dropped_mode_b_only_kept_dual,
	test_anonymous_override_mismatch_boots_fresh_identity,
	test_anonymous_override_match_restores_unchanged,
	test_override_mismatch_purge_failure_fails_closed,
	test_set_consent_surfaces_receipt_persist_failure,
	test_transient_outbox_save_failure_never_evicts,
	test_identifier_byte_clamp_boundary,
	test_oversized_identifier_cannot_wedge_consent_teardown,
	test_no_receipt_chaining_after_shutdown,
	test_schema_revision_mismatch_409_is_terminal,
	test_supports_capability_discovery,
	-- Declared inline rather than as `local function`: Lua 5.4 caps a chunk at
	-- 200 locals and this file is at the ceiling, so a new top-level local per
	-- test breaks the 5.4 job while 5.1/LuaJIT still pass.
	function()
	-- The getter is wired into crash config, so its contract matters: a crash
	-- emitted between session_end and the next session_start must not be
	-- attributed to the session that already closed. session_end clears
	-- session_active but deliberately RETAINS session_id, so the getter has to
	-- gate on the flag rather than return the raw field.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))

	assert_equal(client:get_session_id(), nil, "no session has been opened yet")

	assert_true(client:session_start())
	local open_id = client:get_session_id()
	assert_true(type(open_id) == "string" and #open_id > 0, "an open session must expose its id")
	assert_equal(open_id, client.session_id)

	assert_true(client:session_end("complete"))
	assert_equal(client:get_session_id(), nil, "a CLOSED session must not be reported as current")

	assert_true(client:session_start())
	assert_true(type(client:get_session_id()) == "string", "a renewed session exposes its id again")
	end,
	function()
	-- AFTER AN END, THE HOST'S NEXT EVENT OPENS A NEW SESSION, announced by its
	-- own app.session_started. It used to carry the ENDED session's id, after
	-- that session's app.session_ended: the lazy open fires only on a nil id,
	-- and session_end keeps the id. A session's length is read from its first
	-- and last events, so every event played after a manual end stretched the
	-- ended session over it.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local ended = client.session_id
	assert_true(client:track("before_end"))
	assert_true(client:session_end("complete"))
	assert_true(client:track("after_end"))

	local items = client.queue.items
	assert_equal(#items, 5, "start, before_end, end, the next session's start, after_end")
	assert_equal(items[3].event_name, "app.session_ended")
	assert_equal(items[3].session_id, ended)
	assert_equal(items[4].event_name, "app.session_started",
		"the event after an end announces the session it opens")
	local renewed = items[4].session_id
	assert_true(type(renewed) == "string" and renewed ~= ended, "a NEW session, not the ended one")
	assert_equal(items[5].event_name, "after_end")
	assert_equal(items[5].session_id, renewed)
	assert_equal(items[4].session_sequence, 1)
	assert_equal(items[5].session_sequence, 2)
	assert_equal(client:get_session_id(), renewed, "and the new session is current")
	end,
	function()
	-- THE RETAINED ID IS LOAD-BEARING. Shutdown ends the session first and
	-- builds the perf and network summaries afterwards; they describe the
	-- session that collected their samples and stay in it. Clearing the id at
	-- the end would open a session for them instead.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config()))
	assert_true(client:session_start())
	local ended = client.session_id
	client:update(0.016)
	client:update(0.016)
	client:observe_ping_ms(40)
	assert_true(client:shutdown())

	local summaries, starts = 0, 0
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if event.event_name == "perf_summary" or event.event_name == "network_summary" then
				summaries = summaries + 1
				assert_equal(event.session_id, ended, event.event_name .. " describes the ended session")
			elseif event.event_name == "app.session_started" then
				starts = starts + 1
			end
		end
	end
	assert_equal(summaries, 2, "both summaries were built at shutdown")
	assert_equal(starts, 1, "and no session was opened for them")
	end,
	function()
	-- A SECOND END IS A NO-OP: exactly one app.session_ended per session. It
	-- used to emit a second end into the retained session; with the next
	-- session now opened by the next event, it would open a session only to
	-- end it.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	assert_true(client:session_end("complete"))
	assert_true(client:session_end("again"))
	local ends, starts = 0, 0
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "app.session_ended" then ends = ends + 1 end
		if event.event_name == "app.session_started" then starts = starts + 1 end
	end
	assert_equal(ends, 1, "exactly one end per session")
	assert_equal(starts, 1, "and no session was opened to be ended")
	end,
	function()
	-- A REFUSED START REFUSES THE EVENT THAT OWED IT. Today the start can only
	-- meet the same full queue the event would meet, so the event's own push
	-- would refuse it anyway; this pins the rule for a refusal that is not a
	-- full queue, so the event never lands in the ended session.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local ended = client.session_id
	assert_true(client:session_end("complete"))
	local before = #client.queue.items
	client.start_session = function()
		return false, "start_refused_for_test"
	end
	local ok, err = client:track("after_end")
	client.start_session = nil
	assert_equal(ok, false, "the event is refused with its start")
	assert_equal(err, "start_refused_for_test")
	assert_equal(#client.queue.items, before, "and nothing landed in the ended session")
	assert_true(client:track("after_end"))
	local last = client.queue.items[#client.queue.items]
	assert_equal(last.event_name, "after_end")
	assert_true(last.session_id ~= ended, "a later event opens the next session")
	end,
	function()
	-- A REFUSED OWED START IS NOT A DROPPED EVENT: the next event retries it.
	-- A host event refused together with its start counts ONCE, as any
	-- refused event does. Counting the start as well made one refused event
	-- read as two drops, and a refused retryable experiment fact as one.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999, buffer_size = 2 })))
	assert_true(client:session_start())
	assert_true(client:session_end("complete"))
	local before = client:snapshot().dropped
	local ok, err = client:track("after_end")
	assert_equal(ok, false, "the full queue refuses the start, and the event with it")
	assert_equal(err, "queue_full")
	assert_equal(client:snapshot().dropped, before + 1, "one refused event, not its start as well")
	end,
	function()
	-- A BACKEND CLIENT THAT OPENED AND ENDED A SESSION RENEWS LIKE ANY OTHER.
	-- The owed start excluded the backend source, so after an explicit
	-- start/end its next event kept the ended id. A backend client that never
	-- opened a session still gets none: nothing is owed without an ended id.
	reset()
	storage.reset()
	seed_granted_consent()
	local backend = assert(sdk.new(config({ source = "backend", flush_interval_seconds = 9999 })))
	assert_true(backend:identify("user-example"))
	assert_true(backend:session_start())
	local ended = backend.session_id
	assert_true(backend:session_end("complete"))
	assert_true(backend:track("backend_after_end"))
	local last = backend.queue.items[#backend.queue.items]
	assert_equal(last.event_name, "backend_after_end")
	assert_true(type(last.session_id) == "string" and last.session_id ~= ended,
		"a backend event after an explicit end opens the next session")

	-- control: a backend client that never opened one stays sessionless
	reset()
	storage.reset()
	seed_granted_consent()
	local sessionless = assert(sdk.new(config({ source = "backend", flush_interval_seconds = 9999 })))
	assert_true(sessionless:identify("user-example"))
	assert_true(sessionless:track("backend_event"))
	assert_equal(sessionless.session_id, nil, "no session is invented for a sessionless backend client")
	storage.reset()
	end,
	function()
	-- THE SAMPLERS ARE PER SESSION. A session's perf and network summaries are
	-- built when it ENDS, under its id, and the next session starts with empty
	-- samplers. The owed start used to change the session id under running
	-- samplers, so the next summary stamped both sessions' frames with the new
	-- id, and its duration ran from before the gap.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:update(0.016)
	client:update(0.016)
	client:update(0.016)
	assert_true(client:session_end("complete"))
	socket.now = socket.now + 600   -- ten minutes with no session open
	assert_true(client:track("after_end"))
	local b = client.session_id
	client:update(0.016)
	client:update(0.016)
	assert_true(client:shutdown())

	local summaries = {}
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if event.event_name == "perf_summary" then
				summaries[#summaries + 1] = event
			end
		end
	end
	assert_equal(#summaries, 2, "one perf summary per session")
	assert_equal(summaries[1].session_id, a)
	assert_equal(summaries[1].props.frames_sampled, 3, "the first session's frames only")
	assert_true(summaries[1].props.duration_ms < 600000, "the gap is not the first session's duration")
	assert_equal(summaries[2].session_id, b)
	assert_equal(summaries[2].props.frames_sampled, 2, "the next session starts with empty samplers")
	assert_true(summaries[2].props.duration_ms < 600000, "nor the next session's")
	end,
	function()
	-- A LIVE RENEWAL ENDS THE SESSION IT REPLACES, FOR THE SAMPLERS TOO: an
	-- explicit session_start while a session is open finalizes the open
	-- session's summaries under its own id first.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:update(0.016)
	client:update(0.016)
	assert_true(client:session_start())
	local found = nil
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "perf_summary" then found = event end
	end
	assert_true(found ~= nil, "the replaced session's perf summary is built at the renewal")
	assert_equal(found.session_id, a)
	assert_equal(found.props.frames_sampled, 2)
	end,
	function()
	-- AN OLDER OWED SUMMARY DOES NOT KEEP THE ENDED SESSION'S SAMPLES. With a
	-- summary still owed to a full queue, the end left the ended session's
	-- fresh samples in the live sampler, and the next session's summary
	-- carried them under its own id. The closing session's samples are now
	-- taken with it whatever is owed.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999, buffer_size = 3 })))
	assert_true(client:session_start())
	local a = client.session_id
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.016)
	assert_true(client:track("filler_1"))
	assert_true(client:track("filler_2"))
	client:enqueue_summaries()                 -- the queue is full: this summary is owed
	assert_true(#client.owed_summaries > 0, "an older summary is owed")
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.016)                       -- three more frames in A
	table.remove(client.queue.items)           -- room for the end event
	assert_true(client:session_end("complete"))
	client.queue.items = {}
	assert_true(client:track("after_end"))
	local b = client.session_id
	client:update(0.016)                       -- one frame in B
	assert_true(client:shutdown())
	local frames = {}
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if event.event_name == "perf_summary" then
				frames[event.session_id] = (frames[event.session_id] or 0) + event.props.frames_sampled
			end
		end
	end
	assert_equal(frames[a], 5, "all of A's frames are A's")
	assert_equal(frames[b], 1, "and B's summary holds B's frame alone")
	end,
	function()
	-- A REFUSED RENEWAL LEAVES THE OPEN SESSION UNTOUCHED: its samplers, its
	-- queue, its sequence. The renewal used to build the open session's
	-- summaries before its own start was validated; a refused start then left
	-- the samplers consumed, the summaries queued, and the sequence rolled back
	-- under them, so the next event reused a summary's number.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:update(0.016)
	client:update(0.016)
	client:observe_ping_ms(40)
	local queued = #client.queue.items
	local cyclic = {}
	cyclic.self = cyclic
	local ok = client:session_start(cyclic)
	assert_equal(ok, false, "a start with cyclic props is refused")
	assert_equal(client.session_id, a, "the open session stays")
	assert_equal(#client.queue.items, queued, "nothing was queued for the refused renewal")
	assert_equal(#client.perf.frames, 2, "its frames are still its own")
	assert_true(client:track("after_refusal"))
	local seen = {}
	for _, event in ipairs(client.queue.items) do
		if event.session_id == a then
			assert_true(not seen[event.session_sequence],
				"sequence " .. tostring(event.session_sequence) .. " is used once")
			seen[event.session_sequence] = true
		end
	end
	end,
	function()
	-- BETWEEN AN END AND THE NEXT START, SAMPLES BELONG TO NO SESSION, and are
	-- dropped. A ping or a disconnect observed after the end used to be summed
	-- into a summary stamped with the ENDED id, after that session's end.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	assert_true(client:session_end("complete"))
	client:observe_ping_ms(40)
	client:observe_disconnect("gap")
	assert_true(client:flush({ include_summaries = true }))
	local starts = 0
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			assert_true(event.event_name ~= "network_summary",
				"no network summary is built from samples taken with no session open")
			if event.event_name == "app.session_started" then starts = starts + 1 end
		end
	end
	assert_equal(starts, 1, "and the flush opened no session")
	assert_equal(client.session_id, a, "the ended session is still the last one")
	end,
	function()
	-- WHAT WAS SAMPLED BEFORE THE FIRST SESSION IS SUMMARIZED IN IT. The
	-- first session adopts the samplers that were waiting for it, as it
	-- adopts owed pre-session exposures; later sessions start empty.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	client:observe_ping_ms(40)
	assert_true(client:session_start())
	local first = client.session_id
	assert_true(client:flush({ include_summaries = true }))
	local found = nil
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if event.event_name == "network_summary" then found = event end
		end
	end
	assert_true(found ~= nil, "the pre-session ping is summarized")
	assert_equal(found.session_id, first, "in the first session")
	assert_equal(found.props.ping_sample_count, 1)
	end,
	function()
	-- THE SESSION IS ONE VALUE. Across a renewal every per-session part -- the
	-- id, the sequence, the perf and network samplers -- changes together, and
	-- nothing of the replaced session is still reachable from the client.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local before = client.session
	assert_true(type(before) == "table", "the open session is a table")
	local perf, network = client.perf, client.network
	assert_true(perf == before.perf and network == before.network, "the samplers are the session's")
	assert_true(client:session_start())
	local after = client.session
	assert_true(after ~= before, "a renewal is a new session value")
	assert_true(after.id ~= before.id, "with a new id")
	assert_true(client.perf ~= perf and client.network ~= network, "and new samplers")
	assert_true(client.perf == after.perf and client.network == after.network,
		"which are the new session's")
	assert_equal(client.session_id, after.id)
	assert_equal(client.session_sequence, after.sequence)
	-- and across an end and the owed start
	assert_true(client:session_end("complete"))
	local ended = client.session
	assert_equal(ended, nil, "no session is open after an end")
	assert_true(client:track("after_end"))
	assert_true(client.session ~= nil and client.session ~= after, "the next session is a new value")
	assert_true(client.perf == client.session.perf, "and the samplers follow it")
	end,
	function()
	-- A DROP-TIME EXPERIMENT CAPTURE AFTER AN END REFUSES, as it does with no
	-- session at all. It read the retained id and spooled the fact into the
	-- ended session. A capture that carries its arm-time session keeps it.
	reset()
	seed_granted_consent()
	storage.clear_spool(spool_scope)
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999, spool_enabled = true })))
	assert_true(client:session_start())
	assert_true(client:session_end("complete"))
	assert_equal(client:capture_experiment_fact("experiment_exposure",
		{ experiment_key = "exp" }, "fact-after-end", {}), false,
		"no session is open to capture into")
	for _, env in ipairs(storage.load_spool(spool_scope)) do
		assert_true(env.event_id ~= "fact-after-end", "nothing was captured into the ended session")
	end
	assert_true(client:capture_experiment_fact("experiment_exposure",
		{ experiment_key = "exp" }, "fact-armed", { session_id = "session-armed" }),
		"the arm-time session still decides when the fact carries one")
	storage.clear_spool(spool_scope)
	end,
	function()
	-- AN OWED SUMMARY IS NUMBERED IN THE SESSION THAT COLLECTED IT. A closing
	-- session's summary refused by a full queue drained after the next session
	-- had opened, and took its number from the NEW session's counter while
	-- keeping the old id: the ended session got a second event 4, its own end.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999, buffer_size = 4 })))
	assert_true(client:session_start())                 -- A 1
	local a = client.session_id
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.016)
	assert_true(client:track("a_2"))
	assert_true(client:track("a_3"))
	assert_true(client:session_end("complete"))         -- A 4, and the queue is full
	assert_true(#client.owed_summaries > 0, "its perf summary is owed")
	local used = {}
	for _, event in ipairs(client.queue.items) do
		if event.session_id == a then used[event.session_sequence] = true end
		if event.event_name == "app.session_ended" then
			assert_equal(event.session_sequence, 4, "the old session ended at 4")
		end
	end
	client.queue.items = {}
	assert_true(client:track("b_2"))                    -- B 1 and 2
	assert_true(client:track("b_3"))                    -- B 3
	assert_equal(client.session_sequence, 3, "the new session reached 3")
	assert_true(client:drain_owed_summaries())
	local drained = nil
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "perf_summary" then drained = event end
	end
	assert_true(drained ~= nil, "the owed summary drained")
	assert_equal(drained.session_id, a, "in the session that collected it")
	assert_true(not used[drained.session_sequence],
		"its number is not one the old session already used")
	assert_equal(drained.session_sequence, 5, "it is the old session's fifth event")
	assert_equal(client.session_sequence, 3, "and the new session's counter did not move")
	end,
	function()
	-- Passive telemetry does not renew the foreground deadline or reopen it.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "linux", flush_interval_seconds = 9999 })))
	local ticking, started = socket.gettime, socket.now
	socket.gettime = function() return socket.now end
	assert_true(client:session_start())
	local original = client:get_session_id()
	socket.now = socket.now + 900
	client:update(0.016)
	client:observe_ping_ms(32)
	client:enqueue_summaries()
	assert_true(client:track("heartbeat", {}, nil, { session_activity = false, schema_version = 2 }))
	assert_equal(client:get_session_id(), original, "open before the foreground deadline")
	socket.now = started + 1799
	client:update(0.016)
	assert_equal(client:get_session_id(), original, "open one second before expiry")
	socket.now = started + 1800
	client:update(0.016)
	assert_equal(client:get_session_id(), nil, "passive events cannot defer foreground expiry")
	client:update(0.016)
	client:observe_ping_ms(33)
	client:enqueue_summaries()
	local accepted, err = client:track("heartbeat", {}, nil, { session_activity = false })
	assert_equal(accepted, false)
	assert_equal(err, "session_inactive")
	assert_equal(client:get_session_id(), nil, "passive events cannot reopen an idle session")
	local ends = 0
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "app.session_ended" then
			ends = ends + 1
			assert_equal(event.session_id, original)
			assert_equal(event.props.reason, "idle_timeout")
			assert_equal(require("shardpilot.clock").from_iso(event.event_ts), math.floor(started * 1000) + 1800000)
		end
	end
	assert_equal(ends, 1)
	assert_true(client:track("player_action"))
	local start, action = client.queue.items[#client.queue.items - 1], client.queue.items[#client.queue.items]
	assert_equal(start.event_name, "app.session_started")
	assert_equal(start.session_id, action.session_id)
	assert_equal(action.session_sequence, 2)
	assert_true(action.session_id ~= original)
	socket.gettime = ticking
	end,
	function()
	-- Activity during a wall-clock rollback survives the correction, and
	-- still expires on frame time if the wall clock moves backward again.
	local inspect = require "test.inspect_client"
	local public = inspect.wrap(require "shardpilot.sdk", true)
	local ticking = socket.gettime
	socket.gettime = function() return socket.now end
	for _, action in ipairs({ "track", "mark_activity" }) do
		reset()
		seed_granted_consent()
		local client = assert(public.new(config({ foreground_idle_timeout_seconds = 10, flush_interval_seconds = 9999 })))
		assert_true(client:session_start())
		local original = client:get_session_id()
		socket.now = socket.now + 6
		client:update(6)
		local recovery = socket.now
		socket.now = recovery - 60
		if action == "track" then
			assert_true(client:track("player_action"))
		else
			assert_true(client:mark_activity())
			assert_equal(#sent_and_queued(inspect.state(client)), 1, "an activity marker emits nothing")
		end
		socket.now = recovery
		client:update(0)
		assert_equal(client:get_session_id(), original, action .. " survives wall-clock recovery")
		socket.now = recovery - 60
		client:update(9)
		assert_equal(client:get_session_id(), original, "host input moved the frame deadline")
		client:update(1)
		assert_equal(client:get_session_id(), nil, "frame time reached the configured deadline")
		assert_equal(client:mark_activity(), false, "a marker cannot reopen an ended session")
		inspect.state(client):finish_teardown()
	end
	socket.gettime = ticking
	end,
	function()
	-- A refused end stays owed. Neither input markers nor passive tracks can
	-- refresh it while the queue is full.
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ foreground_idle_timeout_seconds = 10, buffer_size = 1,
		batch_size = 100, flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local original = client:get_session_id()
	client:update(10)
	assert_equal(#sent_and_queued(client), 1)
	assert_equal(client:mark_activity(), false)
	local ok, err = client:track("network_summary", {}, nil)
	assert_equal(ok, false)
	assert_equal(err, "session_inactive")
	assert_true(client:flush({ include_summaries = false }))
	client:update(0)
	client:update(0)
	assert_equal(client:get_session_id(), nil)
	assert_true(client:flush({ include_summaries = false }))
	local ends = 0
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if event.event_name == "app.session_ended" then
				ends = ends + 1
				assert_equal(event.session_id, original)
			end
		end
	end
	assert_equal(ends, 1, "exactly one end reached the wire after retry")
	end,
	function()
	-- BOUNDARY: A RESUME BELOW THE TIMEOUT CHANGES NOTHING. The session paused
	-- on a background signal continues; no end, no start.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(sent_and_queued(client)) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 10
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	assert_true(client:track("after"))
	assert_equal(#named(client, "app.session_ended"), 0, "no end below the timeout")
	assert_equal(#named(client, "app.session_started"), 1, "and no new start")
	assert_equal(client.session_id, a, "the session continues")
	window = nil
	end,
	function()
	-- BOUNDARY: A RESUME AT OR PAST THE TIMEOUT ENDS THE PAUSED SESSION AT THE
	-- LOGICAL BOUNDARY (pause + 30 s, reason idle_timeout). Activity opens the
	-- replacement. Repeated desktop deiconify signals cannot discharge it.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(sent_and_queued(client)) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "linux", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	assert_true(client:track("before"))
	client:on_window_event(W.WINDOW_EVENT_ICONFIED)
	local paused_ms = client.paused.wall_ms
	socket.now = socket.now + 40
	assert_true(client:on_window_event(W.WINDOW_EVENT_DEICONIFIED))
	assert_true(client:on_window_event(W.WINDOW_EVENT_DEICONIFIED))
	assert_equal(#named(client, "app.session_started"), 1, "deiconify owes a start until activity")
	assert_equal(client:get_session_id(), nil)
	assert_true(client:track("after"))
	local ends = named(client, "app.session_ended")
	assert_equal(#ends, 1, "one end")
	assert_equal(ends[1].session_id, a, "of the paused session")
	assert_equal(ends[1].props.reason, "idle_timeout")
	assert_equal(require("shardpilot.clock").from_iso(ends[1].event_ts), paused_ms + 30000,
		"stamped at the pause plus the timeout, not at the resume")
	local starts = named(client, "app.session_started")
	assert_equal(#starts, 2, "and the next session started")
	local b = starts[2].session_id
	assert_true(b ~= a, "a new session")
	assert_equal(client.session_id, b)
	local after = named(client, "after")[1]
	assert_equal(after.session_id, b, "what the host does after the resume lands in it")
	local order = {}
	for i, event in ipairs(client.queue.items) do order[event.event_name .. (event.session_id == b and "@b" or "@a")] = i end
	assert_true(order["app.session_ended@a"] < order["app.session_started@b"], "the end precedes the start")
	window = nil
	end,
	function()
	-- BOUNDARY: A SECOND BACKGROUND SIGNAL KEEPS THE FIRST PAUSE. Its deadline is
	-- measured from when the session was first left, not moved later by a
	-- repeated signal.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 20
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 20
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	local ended = 0
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "app.session_ended" then ended = ended + 1 end
	end
	assert_equal(ended, 1, "40 s since the session was left is past the timeout")
	window = nil
	end,
	function()
	-- BOUNDARY: THE END IS NEVER BEFORE THE SESSION'S LATEST EVENT, even when a
	-- later event was stamped under a clock that had stepped back. The latest
	-- instant was overwritten by the corrected, earlier one.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	window = W
	reset()
	seed_granted_consent()
	socket.now = socket.now + 7200                      -- the shared clock stays net forward
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	assert_true(client:track("at_t"))
	local at_t
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "at_t" then at_t = event end
	end
	socket.now = socket.now - 600                       -- the wall clock steps back
	assert_true(client:track("after_step_back"))
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 40
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	local ended
	for _, event in ipairs(client.queue.items) do
		if event.event_name == "app.session_ended" then ended = event end
	end
	assert_true(ended ~= nil, "the boundary ended the session")
	assert_true(ended.event_ts >= at_t.event_ts, "the end is not before the session's latest event")
	window = nil
	end,
	function()
	-- BOUNDARY: THE PAUSED SESSION'S SAMPLERS STOP AT ITS DEADLINE. Frames and
	-- network samples taken after it, while still in the background, belong to
	-- no session, and the summary's duration ends at the end instant rather than
	-- at the resume.
	local W = { WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "linux", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	local start_ms = client.session.perf.start_ms
	client:update(0.016)
	client:update(0.016)
	client:on_window_event(W.WINDOW_EVENT_ICONFIED)
	local paused_ms = client.paused.wall_ms
	socket.now = socket.now + 40
	for _ = 1, 5 do client:update(0.016) end            -- a minimised desktop game keeps ticking
	client:observe_ping_ms(40)
	client:observe_disconnect("late")
	assert_true(client:on_window_event(W.WINDOW_EVENT_DEICONIFIED))
	local perf, network
	for _, event in ipairs(client.queue.items) do
		if event.session_id == a and event.event_name == "perf_summary" then perf = event end
		if event.session_id == a and event.event_name == "network_summary" then network = event end
	end
	assert_true(perf ~= nil, "the paused session's summary")
	assert_equal(perf.props.frames_sampled, 2, "only the frames before the deadline")
	assert_equal(perf.props.duration_ms, paused_ms + 30000 - start_ms, "its duration ends at the deadline")
	assert_equal(network, nil, "nothing observed after the deadline is the paused session's")
	window = nil
	end,
	function()
	-- BOUNDARY: THE STARTUP FOCUS GAIN IS NOTHING. The engine sends a focus
	-- gain when the game starts; a foreground with no recorded pause is neither
	-- a boundary nor anything else.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local before = #client.queue.items
	socket.now = socket.now + 40
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	assert_equal(#client.queue.items, before, "nothing was queued")
	assert_true(client.session_active, "and the session is untouched")
	window = nil
	end,
	function()
	-- BOUNDARY: ON DESKTOP, ICONIFY IS THE BACKGROUND, IN EITHER SPELLING, AND A
	-- FOCUS LOSS IS NOT. The engine exports the iconify constant misspelt
	-- (WINDOW_EVENT_ICONFIED) while its prose documents WINDOW_EVENT_ICONIFIED;
	-- the SDK accepts whichever the engine defines. Alt-tab keeps playing.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	for _, spelling in ipairs({ "WINDOW_EVENT_ICONFIED", "WINDOW_EVENT_ICONIFIED" }) do
		window = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2, WINDOW_EVENT_DEICONIFIED = 4 }
		window[spelling] = 3
		reset()
		seed_granted_consent()
		local client = assert(sdk.new(config({ platform = "windows", flush_interval_seconds = 9999 })))
		assert_true(client:session_start())
		client:on_window_event(1)
		socket.now = socket.now + 40
		assert_true(client:on_window_event(2))
		assert_equal(#named(client, "app.session_ended"), 0, spelling .. ": a focus loss is not a background on desktop")
		client:on_window_event(3)
		socket.now = socket.now + 40
		assert_true(client:on_window_event(4))
		assert_equal(#named(client, "app.session_ended"), 1, spelling .. ": iconify is")
	end
	window = nil
	end,
	function()
	-- BOUNDARY: A SESSION REPLACED BEFORE THE RESUME IS NOT ENDED BY IT. The
	-- boundary ends only the session it paused, which it holds by reference.
	-- The replacement opens in the background, so it is paused from its OWN
	-- start: the resume comes after the first session's deadline (35 s) and
	-- before the replacement's (15 s), so only the reference can end anything.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 20
	assert_true(client:session_start())
	local b = client.session_id
	socket.now = socket.now + 15
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	local ends = named(client, "app.session_ended")
	assert_equal(#ends, 1, "only the replacement end, no extra idle end")
	assert_equal(ends[1].props.reason, "session_start", "the host replacement owns the end")
	assert_equal(client.session_id, b, "and the replacement stays open")
	window = nil
	end,
	function()
	-- BOUNDARY: HOST ACTIVITY PAST THE DEADLINE, STILL IN THE BACKGROUND,
	-- ROTATES FIRST. An event accepted after the deadline used to land in the
	-- session that had already timed out.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(sent_and_queued(client)) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 40
	assert_true(client:track("late"))
	local ends = named(client, "app.session_ended")
	assert_equal(#ends, 1, "the boundary ran first")
	assert_equal(ends[1].session_id, a)
	local late = named(client, "late")[1]
	assert_true(late.session_id ~= a, "the event is in the next session")
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	assert_equal(#named(client, "app.session_ended"), 1, "and the resume ends nothing more")
	assert_equal(#named(client, "app.session_started"), 2)
	window = nil
	end,
	function()
	-- BOUNDARY: AN EXPLICIT session_start() PAST THE DEADLINE ENDS THE PAUSED
	-- SESSION FIRST. It replaced the timed-out session as a live renewal, which
	-- emits no end, and finalized its samples at the new start, after its own
	-- deadline.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:update(0.016)
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 40
	assert_true(client:session_start())
	local ended, starts, perf = nil, 0, nil
	for _, event in ipairs(sent_and_queued(client)) do
		if event.event_name == "app.session_ended" then ended = event end
		if event.event_name == "app.session_started" then starts = starts + 1 end
		if event.event_name == "perf_summary" then perf = event end
	end
	assert_true(ended ~= nil and ended.session_id == a, "the timed-out session is ended")
	assert_equal(ended.props.reason, "idle_timeout")
	assert_equal(perf.event_ts, ended.event_ts, "its samples are stamped at its end")
	assert_equal(starts, 2, "and the host's start is the one next session")
	window = nil
	end,
	function()
	-- BOUNDARY: A SESSION OPENED WHILE THE APP IS STILL IN THE BACKGROUND OPENS
	-- PAUSED. Host activity past the deadline rotated to a replacement and
	-- cleared the only pause, so a second background stay never ended the
	-- replacement: the resume found no pause, and one session held the whole
	-- idle interval. Every way a session opens is driven here: the rotation's
	-- replacement, a host session_start(), a lazy open, and an owed start.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	local paths = {
		{ "the rotation's replacement", function(client)
			client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
			socket.now = socket.now + 40
			assert_true(client:track("late"))              -- A ends, B opens
		end },
		{ "a host session_start()", function(client)
			client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
			socket.now = socket.now + 40
			assert_true(client:session_start())             -- A ends, B opens
		end },
		{ "a lazy open", function(client)
			client:session_end("complete")                  -- A ends, in front
			client.ended_session = nil                      -- as before any session
			client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
			socket.now = socket.now + 40
			assert_true(client:track("first"))             -- B opens lazily
		end },
		{ "an owed start", function(client)
			client:session_end("complete")                  -- A ends, in front
			client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
			socket.now = socket.now + 40
			assert_true(client:track("next"))              -- the owed B opens
		end },
	}
	for _, path in ipairs(paths) do
		reset()
		seed_granted_consent()
		local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
		assert_true(client:session_start())
		path[2](client)
		local b = client.session_id
		assert_true(b ~= nil, path[1] .. ": a session is open in the background")
		local opened_at = client.paused.wall_ms
		local ends_before = #named(client, "app.session_ended")
		socket.now = socket.now + 40                        -- still in the background
		assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
		local ends = named(client, "app.session_ended")
		assert_equal(#ends, ends_before + 1, path[1] .. ": the resume ends the session opened in the background")
		local last = ends[#ends]
		assert_equal(last.session_id, b, path[1] .. ": it is that session that ends")
		assert_equal(last.props.reason, "idle_timeout", path[1])
		assert_equal(require("shardpilot.clock").from_iso(last.event_ts), opened_at + 30000,
			path[1] .. ": at its own boundary, 30 s after it opened")
		assert_equal(client:get_session_id(), nil, path[1] .. ": the next start is owed")
		assert_true(client.paused == nil, path[1] .. ": the old pause is cleared")
	end
	window = nil
	end,
	function()
	-- BOUNDARY: WITH CONSENT NOT GRANTED, THE BOUNDARY IS A LOCAL TEARDOWN.
	-- Nothing reaches the queue; the session is closed.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	client:set_consent(false)
	client.queue.items = {}
	socket.now = socket.now + 40
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	assert_equal(#client.queue.items, 0, "nothing on the wire")
	assert_equal(client.session_active, false, "the paused session is closed")
	window = nil
	end,
	function()
	-- BOUNDARY: A BACKWARD WALL-CLOCK CORRECTION ON DESKTOP IS COVERED BY THE
	-- FRAME TIME. Elapsed is the larger of wall time and summed update(dt); a
	-- minimised desktop game keeps ticking, so the sum reaches the timeout.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(sent_and_queued(client)) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	-- The shared harness clock must stay positive and monotonic for the scenes
	-- after this one, so the correction is taken back from a forward step.
	socket.now = socket.now + 7200
	local client = assert(sdk.new(config({ platform = "linux", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:on_window_event(W.WINDOW_EVENT_ICONFIED)
	socket.now = socket.now - 3600
	for _ = 1, 31 do client:update(1) end
	assert_true(client:on_window_event(W.WINDOW_EVENT_DEICONIFIED))
	local ends = named(client, "app.session_ended")
	assert_equal(#ends, 1, "the frame time reached the timeout")
	assert_equal(ends[1].session_id, a)
	assert_equal(ends[1].props.reason, "idle_timeout")
	local start = named(client, "app.session_started")[1]
	assert_true(ends[1].event_ts >= start.event_ts,
		"the end is never stamped before the session's own events, whatever the wall clock says")
	window = nil
	end,
	function()
	-- BOUNDARY, AN ACCEPTED LIMIT: A BACKWARD WALL-CLOCK CORRECTION DURING A
	-- MOBILE BACKGROUND STAY CAN HIDE AN EXPIRED BOUNDARY, AND THE TWO SESSIONS
	-- MERGE. No frames run while a mobile app is suspended, so the summed frame
	-- time cannot cover the correction, and pure Lua reaches no monotonic clock.
	-- Pinned so that closing it (a native clock) is a visible change.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	socket.now = socket.now + 7200                      -- as above: net forward
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now - 3600
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	assert_equal(#named(client, "app.session_ended"), 0, "the correction hid the boundary")
	assert_equal(client.session_id, a, "and the session continues across it")
	window = nil
	end,
	function()
	-- BOUNDARY AND SHUTDOWN END A SESSION ONCE. An expired pause met by
	-- shutdown() is the boundary's end (idle_timeout, at the boundary instant);
	-- shutdown opens no replacement just to end it.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	next_status = 202
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 40
	assert_true(client:shutdown())
	local ends, starts = {}, 0
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if event.event_name == "app.session_ended" then ends[#ends + 1] = event end
			if event.event_name == "app.session_started" then starts = starts + 1 end
		end
	end
	assert_equal(#ends, 1, "exactly one end")
	assert_equal(ends[1].session_id, a)
	assert_equal(ends[1].props.reason, "idle_timeout")
	assert_equal(starts, 1, "and no session was opened only to be ended")
	window = nil
	end,
	function()
	-- BOUNDARY: THE PAUSED SESSION'S SAMPLES STAY IN IT, STAMPED AT ITS END. A
	-- summary point while an expired pause is pending builds nothing; the
	-- boundary finalizes the samples under the paused id, at the end instant, so
	-- the session does not stretch past its own end.
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2,
		WINDOW_EVENT_ICONFIED = 3, WINDOW_EVENT_DEICONIFIED = 4 }
	local function named(client, name)
		local out = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then out[#out + 1] = event end
		end
		return out
	end
	window = W
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	local a = client.session_id
	client:update(0.016)
	client:update(0.016)
	client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
	socket.now = socket.now + 40
	client:enqueue_summaries()
	assert_equal(#named(client, "perf_summary"), 0, "no summary is built past the deadline")
	assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
	local ends = named(client, "app.session_ended")
	local perf = named(client, "perf_summary")
	assert_equal(#perf, 1, "the paused session's summary")
	assert_equal(perf[1].session_id, a, "under its id")
	assert_equal(perf[1].event_ts, ends[1].event_ts, "stamped at its end")
	window = nil
	end,
	function()
	-- AN OWED SUMMARY'S NUMBER IS RESERVED WHEN THE QUEUE REFUSES IT. persist()
	-- wrote each still-refused summary with a tentative number that did not
	-- advance its stream, so two summaries of one session reached the durable
	-- spool with the same number, and a replay after a process death shipped
	-- both. The number is taken at the refusal, and the drain reuses it.
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ buffer_size = 1, flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	client:observe_ping_ms(42)
	assert_equal(client:flush(), false)
	assert_equal(#client.owed_summaries, 2, "both built summaries are owed")
	assert_true(client:track("filler_event"))
	assert_true(client:persist(), "the owed summaries are durably captured")
	local seen, spooled = {}, {}
	for i = 1, #client.spool_record do
		local env = client.spool_record[i]
		local key = tostring(env.session_id) .. "#" .. tostring(env.session_sequence)
		assert_true(not seen[key], "number " .. key .. " is on disk once")
		seen[key] = true
		spooled[env.event_id] = env.session_sequence
	end
	client.queue.limit = 50
	next_status = 202
	for _ = 1, 5 do
		if #client.owed_summaries == 0 and #client.queue.items == 0 then break end
		client:flush()
	end
	local delivered = 0
	for _, request in ipairs(requests) do
		for _, event in ipairs(json_decode(request.body).events or {}) do
			if spooled[event.event_id] and (event.event_name == "perf_summary"
				or event.event_name == "network_summary") then
				assert_equal(event.session_sequence, spooled[event.event_id],
					"delivered with the number its durable copy carries")
				delivered = delivered + 1
			end
		end
	end
	assert_equal(delivered, 2, "both owed summaries were delivered")
	restore()
	storage.reset()
	end,
	function()
	-- THE OWED-SUMMARY CAP NEVER DROPS AN ENTRY WITH A DURABLE COPY. A summary
	-- that persist() had written to the spool was dropped by the cap; its
	-- in-memory original was the only pending-work signal for that spool
	-- record, so once the rest drained a Mode B anonymous-id rotation passed its
	-- guard with an old-anon envelope still on disk, to be replayed at the next
	-- launch under a token bound to the new id.
	reset()
	storage.reset()
	local _, restore = install_stub_sys_storage()
	seed_granted_consent()
	next_status = 500
	local client = assert(sdk.new(config({ buffer_size = 1, flush_interval_seconds = 9999 })))
	assert_true(client:session_start())
	sampling.sample_frame(client.perf, 0.016)
	sampling.sample_frame(client.perf, 0.020)
	client:observe_ping_ms(42)
	assert_equal(client:flush(), false)
	assert_equal(#client.owed_summaries, 2, "both built summaries are owed")
	assert_true(client:track("filler_event"))
	assert_true(client:persist(), "the owed summaries are durably captured")
	local spooled_ids = {}
	for i = 1, #client.owed_summaries do
		spooled_ids[client.owed_summaries[i].event.event_id] = true
	end
	local template = client.owed_summaries[2].event
	for i = 1, 7 do
		local event = {}
		for k, v in pairs(template) do event[k] = v end
		event.event_id = "capped-" .. i
		client:owe_summary("network_summary", event)
	end
	local kept = 0
	for i = 1, #client.owed_summaries do
		if spooled_ids[client.owed_summaries[i].event.event_id] then kept = kept + 1 end
	end
	assert_equal(kept, 2, "the cap kept both entries whose copy is on disk")
	local old_anon = client.anonymous_id
	client.queue.limit = 50
	next_status = 202
	for _ = 1, 5 do
		if #client.owed_summaries == 0 and #client.queue.items == 0 then break end
		client:flush()
	end
	local ok = client:set_anonymous_id("anon-rotated")
	local old_left = 0
	for i = 1, #client.spool_record do
		local env = client.spool_record[i]
		if env.anonymous_id == old_anon and not client.spool_settled[env.event_id] then
			old_left = old_left + 1
		end
	end
	assert_true(not (ok and old_left > 0),
		"the rotation guard never passes over an old-anon record on disk")
	restore()
	storage.reset()
	end,
	function()
	-- The module-level getter is a VALUE read, so "no client" must read as nil,
	-- not as the false/"not_initialized" pair a command returns. A caller using
	-- the documented `if id ~= nil then ... end` would otherwise treat false as a
	-- present id and pass a boolean downstream.
	reset()
	sdk.shutdown()
	assert_equal(sdk.get_session_id(), nil, "no default client must read as nil")

	seed_granted_consent()
	assert_true(sdk.init(config()))
	assert_equal(sdk.get_session_id(), nil, "initialized but no session open is still nil")
	assert_true(sdk.session_start())
	assert_true(type(sdk.get_session_id()) == "string", "an open session exposes its id")
	sdk.shutdown()
	assert_equal(sdk.get_session_id(), nil, "after shutdown it is nil again")
	end,
	-- Declared inline: Lua caps a chunk at 200 locals and this file is at it.
	--
	-- THE OUTBOX'S STATE IS RESOLVED ONCE, AND THE READ BEHIND IT HAS FOUR
	-- ANSWERS. "The store did not reply" and "the store replied with something
	-- unusable" used to be one value; they send an operator to different places,
	-- so they are not one value.
	function()
	local function outbox_path(stores)
		for path in pairs(stores) do
			if path:sub(-15) == "-consent-outbox" then return path end
		end
	end
	local function denial(key)
		return {
			idempotency_key = key,
			workspace_id = "ws", app_id = "app", environment_id = "env",
			actor_identifier = "anon-fv",
			kind = "anon",
			decided_at = "2026-07-09T00:00:00Z",
			categories = { analytics = false },
			anonymous_id = "anon-fv",
		}
	end

	-- A. THE FOUR STATES, one assertion per fact, and the two that used to share
	--    a value asserted against EACH OTHER rather than only against "clean".
	reset(); storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save_consent_outbox(identity_scope, { denial("held") }))
	local path = outbox_path(stores)
	storage.reset()

	-- readable
	assert_equal(select(2, storage.load_consent_outbox(identity_scope)), nil,
		"a record this build understands is not unaccounted")
	assert_equal(storage.consent_outbox_unaccounted_cause(identity_scope), nil,
		"and there is nothing to diagnose")

	-- absent
	stores[path] = nil; storage.reset()
	assert_equal(select(2, storage.load_consent_outbox(identity_scope)), nil,
		"an absent trail is honestly empty, not unaccounted")
	assert_equal(storage.consent_outbox_unaccounted_cause(identity_scope), nil)

	-- unusable: the store REPLIED, with something that is not a record
	stores[path] = "garbage"; storage.reset()
	assert_equal(select(2, storage.load_consent_outbox(identity_scope)),
		"consent_outbox_read_failed", "an unusable reply is unaccounted")
	assert_equal(storage.consent_outbox_unaccounted_cause(identity_scope), "record",
		"and it names the RECORD: the store answered, so the device is fine")

	-- silent: the store did not reply at all
	stores[path] = { receipts = { denial("held") } }
	storage.reset()
	local real_load = sys.load
	sys.load = function() error("the store does not reply") end
	assert_equal(select(2, storage.load_consent_outbox(identity_scope)),
		"consent_outbox_read_failed", "a silent store is unaccounted too")
	assert_equal(storage.consent_outbox_unaccounted_cause(identity_scope), "store",
		"but it names the STORE -- nothing was answered, so nothing accuses the file")
	sys.load = real_load
	restore(); storage.reset()

	-- B. A SESSION IS NOT A PROCESS. One transient failure must not fail closed
	--    for every later client until the ENGINE restarts -- which on a game
	--    engine means until the editor is relaunched.
	reset(); storage.reset()
	local stores2, restore2 = install_stub_sys_storage()
	assert_true(storage.save_consent_outbox(identity_scope, {}))
	storage.reset()
	local real_load2 = sys.load
	sys.load = function(p)
		if p:sub(-15) == "-consent-outbox" then error("this session cannot read it") end
		return real_load2(p)
	end
	local client_a = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client_a.consent_outbox_unreadable, true,
		"the first session fails closed, correctly, while the read is failing")
	assert_equal(client_a:snapshot().consent_denial_possibly_undelivered, 1,
		"and the alarm fires: there may be undeleted data behind an unaccounted denial")
	sys.load = real_load2
	local client_b = assert(sdk.restart(client_a, config_mode_a({ flush_interval_seconds = 9999 })))
	assert_equal(client_b.consent_outbox_unreadable, nil,
		"a NEW session re-reads: recovery must not require restarting the engine")
	assert_equal(client_b:snapshot().consent_denial_possibly_undelivered, 0,
		"and a healthy client reports ZERO, not nothing -- an alarm you cannot see is not one")
	restore2(); storage.reset()

	-- C. THE RESOLUTION HANDS OUT COPIES. Returning its own list made the
	--    caller's mirror and the resolution the same table, so the two could not
	--    disagree even where they should.
	reset(); storage.reset()
	local stores3, restore3 = install_stub_sys_storage()
	assert_true(storage.save_consent_outbox(identity_scope, { denial("a"), denial("b") }))
	storage.reset()
	local first = storage.load_consent_outbox(identity_scope)
	assert_equal(#first, 2)
	table.remove(first)
	assert_equal(#storage.load_consent_outbox(identity_scope), 2,
		"mutating what the loader handed back leaves the resolution whole")
	local returned = storage.save_consent_outbox(identity_scope, { denial("a"), denial("b"), denial("c") })
	assert_equal(#returned, 3)
	table.remove(returned)
	assert_equal(#storage.load_consent_outbox(identity_scope), 3,
		"and so does mutating what the write handed back")
	restore3(); storage.reset()
	end,
	-- Declared inline: Lua caps a chunk at 200 locals and this file is at it.
	--
	-- THE CALLER NAMES AN OPERATION. A whole-list write could not say WHY a
	-- receipt was missing from what it was handed -- acknowledged and pruned,
	-- never seen by this caller, or removed on purpose because no credential
	-- this session holds can ever send it. Three facts, one representation, and
	-- the store had to guess between them.
	function()
	local function opath(stores)
		for p in pairs(stores) do
			if p:sub(-15) == "-consent-outbox" then return p end
		end
	end
	local function rec(key, grant)
		return {
			idempotency_key = key,
			workspace_id = "ws", app_id = "app", environment_id = "env",
			actor_identifier = "anon-op",
			kind = "anon",
			decided_at = "2026-07-09T00:00:00Z",
			categories = { analytics = grant == true },
			anonymous_id = "anon-op",
		}
	end
	local function keys_of()
		local out = {}
		for _, r in ipairs(storage.consent_outbox_receipts(identity_scope)) do
			out[r.idempotency_key] = true
		end
		return out
	end

	-- A. APPEND is ONE receipt, and the cap is decided where it arrives.
	reset(); storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("first")))
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 1)
	local okbad, whybad = storage.append_consent_receipt(identity_scope, { idempotency_key = "bad" })
	assert_equal(okbad, false)
	assert_equal(whybad, "consent_outbox_invalid",
		"a receipt this build would not keep is refused, not stored half-formed")
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 1, "and nothing landed")

	-- the cap evicts a pure GRANT before any denial
	stores[opath(stores)] = nil; storage.reset()
	assert_true(storage.append_consent_receipt(identity_scope, rec("old-grant", true)))
	for i = 1, 31 do assert_true(storage.append_consent_receipt(identity_scope, rec("d-" .. i))) end
	local ok32, _, ev = storage.append_consent_receipt(identity_scope, rec("d-32"))
	assert_true(ok32)
	assert_equal(ev, 1, "one eviction")
	assert_true(not keys_of()["old-grant"], "and it is the pure grant that went")
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 32)

	-- with only denials over the cap, a FRESH denial evicts the oldest denial
	local oldest = storage.consent_outbox_receipts(identity_scope)[1].idempotency_key
	assert_true(storage.append_consent_receipt(identity_scope, rec("d-fresh")))
	assert_true(not keys_of()[oldest], "a fresh denial outranks a stale one")
	-- but a GRANT is REFUSED rather than admitted at a denial's expense
	local okg, whyg = storage.append_consent_receipt(identity_scope, rec("late-grant", true))
	assert_equal(okg, false)
	assert_equal(whyg, "consent_outbox_full")
	assert_true(not keys_of()["late-grant"], "and it did not land")
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 32, "nothing was evicted for it")
	restore(); storage.reset()

	-- B. DROP is BY KEY, and an unknown key is not a failure: asking twice, or
	--    about a receipt another path already removed, is not an error.
	reset(); storage.reset()
	local stores2, restore2 = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("a")))
	assert_true(storage.append_consent_receipt(identity_scope, rec("b")))
	assert_true(storage.drop_consent_receipts(identity_scope, { "a" }))
	assert_true(not keys_of()["a"] and keys_of()["b"])
	assert_true(storage.drop_consent_receipts(identity_scope, { "a", "nonexistent" }),
		"dropping what is already gone is not a failure")

	-- C. WITHHELD skips the DISK write; the OPERATION still happens. Refusing
	--    both would leave a caller re-sending a receipt the server already
	--    accepted, forever, because its mirror could never lose it.
	--
	--    The hold is set up on the TRAIL rather than passed as an argument: it
	--    is the state of a shared object, and a caller-supplied one let a client
	--    with a stale view write over a trail another client was protecting.
	-- a trail that is unaccounted AND still holds a salvageable receipt: the
	-- shadow must not answer for it, so the process memory is cleared first.
	stores2[opath(stores2)] = { receipts = { rec("b"), "an entry this build cannot read" } }
	storage.reset()
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 1, "one salvageable receipt")
	local okw, whyw = storage.drop_consent_receipts(identity_scope, { "b" })
	assert_equal(okw, false)
	assert_equal(whyw, "consent_outbox_held")
	assert_true(not keys_of()["b"], "the drop applied in memory")
	local on_disk = stores2[opath(stores2)]
	assert_true(on_disk ~= nil and #on_disk.receipts == 2
			and on_disk.receipts[2] == "an entry this build cannot read",
		"and disk is UNTOUCHED, damaged entry and all -- the WRITE was withheld, not the operation")
	restore2(); storage.reset()

	-- D. RECEIPTS ARE COPIES.
	reset(); storage.reset()
	local stores3b, restore3b = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("x")))
	local handed = storage.consent_outbox_receipts(identity_scope)
	table.remove(handed)
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 1,
		"mutating what was handed out leaves the resolution whole")
	restore3b(); storage.reset()
	end,
	-- Declared inline: Lua caps a chunk at 200 locals and this file is at it.
	--
	-- THREE FINDINGS FROM THE PREVIOUS SHAPE, SHOWN UNREACHABLE RATHER THAN
	-- UNNAMED. Each test sets up the scenario the finding described and then
	-- runs EVERY operation this API offers, asserting the bad outcome never
	-- arrives. "The merge is gone" is an absence claim about a name; this is a
	-- claim about what can be constructed.
	function()
	local function rec(key, grant)
		return {
			idempotency_key = key,
			workspace_id = "ws", app_id = "app", environment_id = "env",
			actor_identifier = "anon-un",
			kind = "anon",
			decided_at = "2026-07-09T00:00:00Z",
			categories = { analytics = grant == true },
			anonymous_id = "anon-un",
		}
	end
	local function held()
		local out = {}
		for _, r in ipairs(storage.consent_outbox_receipts(identity_scope)) do
			out[r.idempotency_key] = true
		end
		return out
	end

	-- bbOWx -- A RECEIPT DROPPED ON PURPOSE CANNOT COME BACK. The old shape
	--          inferred intent from a list it was handed, so a receipt the
	--          client had filtered for credential/identity reasons looked
	--          identical to one the caller had simply not seen, and the merge
	--          restored it: a revived anon grant then holds the event grant gate
	--          open for the session and blocks anonymous-id rotation.
	reset(); storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("keep")))
	assert_true(storage.append_consent_receipt(identity_scope, rec("filtered-on-purpose")))
	assert_true(storage.drop_consent_receipts(identity_scope, { "filtered-on-purpose" }))
	-- every operation the API offers, in turn
	assert_true(storage.append_consent_receipt(identity_scope, rec("later")))
	assert_true(storage.flush_consent_outbox(identity_scope))
	assert_true(storage.drop_consent_receipts(identity_scope, { "nothing" }))
	storage.consent_outbox_receipts(identity_scope)
	storage.begin_consent_outbox_session(identity_scope)
	storage.resolve_consent_outbox(identity_scope)
	assert_true(not held()["filtered-on-purpose"],
		"no operation restores it -- storage was TOLD, and there is no path that infers otherwise")
	assert_true(held()["keep"] and held()["later"], "and nothing else was lost proving it")
	restore(); storage.reset()

	-- bbOWt -- A REFUSAL CANNOT BE BYPASSED BY A LATER RETRY. The old shape let
	--          the next persistence replace the whole successor with the
	--          caller's mirror, so a refused write became a successful one that
	--          also deleted everything the refusal was protecting.
	reset(); storage.reset()
	local stores2, restore2 = install_stub_sys_storage()
	for i = 1, 32 do assert_true(storage.append_consent_receipt(identity_scope, rec("den-" .. i))) end
	assert_equal(select(2, storage.append_consent_receipt(identity_scope, rec("grant", true))),
		"consent_outbox_full", "the grant is refused at a denial-full cap")
	-- every operation, again, looking for one that lets the grant in or drops a denial
	assert_true(storage.flush_consent_outbox(identity_scope))
	assert_true(storage.drop_consent_receipts(identity_scope, { "not-here" }))
	storage.begin_consent_outbox_session(identity_scope)
	storage.resolve_consent_outbox(identity_scope)
	assert_equal(select(2, storage.append_consent_receipt(identity_scope, rec("grant", true))),
		"consent_outbox_full", "and it is refused again -- there is no whole-list write to bypass it with")
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 32)
	assert_true(not held()["grant"], "the grant never lands")
	for i = 1, 32 do
		assert_true(held()["den-" .. i], "and every denial the refusal protects is still here")
	end
	restore2(); storage.reset()

	-- bbOWo -- CAPACITY IS ANSWERED AGAINST THE LIST STORAGE OWNS. The old shape
	--          asked the caller's mirror, which shrinks on acknowledgment before
	--          the prune lands -- so a grant was admitted against a list that no
	--          longer matched disk, and the cap then evicted it silently.
	reset(); storage.reset()
	local stores3, restore3 = install_stub_sys_storage()
	for i = 1, 32 do assert_true(storage.append_consent_receipt(identity_scope, rec("cap-" .. i))) end
	local stale_mirror = storage.consent_outbox_receipts(identity_scope)
	for _ = 1, 30 do table.remove(stale_mirror) end
	assert_equal(#stale_mirror, 2, "a caller's mirror can be stale; that is the premise")
	assert_equal(select(2, storage.append_consent_receipt(identity_scope, rec("grant", true))),
		"consent_outbox_full",
		"and it changes nothing: the answer comes from the list storage holds, which no caller can hand it")
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 32)
	restore3(); storage.reset()
	end,
	-- Declared inline: Lua caps a chunk at 200 locals and this file is at it.
	--
	-- THREE FACTS THAT WERE STILL SHARING A CHANNEL AFTER THE OPERATIONS
	-- LANDED. Each is a case where `ok == false` or "nothing changed" was
	-- carrying two answers a caller must treat differently.
	function()
	local function opath(stores)
		for p in pairs(stores) do
			if p:sub(-15) == "-consent-outbox" then return p end
		end
	end
	local function rec(key, grant)
		return {
			idempotency_key = key,
			workspace_id = "ws", app_id = "app", environment_id = "env",
			actor_identifier = "anon-3f",
			kind = "anon",
			decided_at = "2026-07-09T00:00:00Z",
			categories = { analytics = grant == true },
			anonymous_id = "anon-3f",
		}
	end

	-- E. AN EVICTION IS REPORTED EVEN WHEN THE WRITE FAILS. The append has
	--    already evicted in memory, and a later flush commits that permanently,
	--    so counting it only on a successful write loses the one signal
	--    capacity loss has.
	reset(); storage.reset()
	local issues = {}
	local stores, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config_mode_a({
		flush_interval_seconds = 9999,
		diagnostics = function(i) issues[#issues + 1] = i end,
	})))
	assert_true(storage.append_consent_receipt(identity_scope, rec("grant-to-lose", true)))
	for i = 1, 31 do assert_true(storage.append_consent_receipt(identity_scope, rec("d-" .. i))) end
	local real_save = sys.save
	sys.save = function() return false end
	local ok, reason, evicted = storage.append_consent_receipt(identity_scope, rec("d-32"))
	sys.save = real_save
	assert_equal(ok, false, "the durable write really failed")
	assert_equal(reason, "consent_outbox_write_failed")
	assert_equal(evicted, 1, "and the eviction still happened, in memory")
	client:record_outbox_op(ok, reason, evicted)
	assert_equal(client:snapshot().consent_outbox_evicted, 1,
		"so it is counted -- a failed write does not make capacity loss silent")
	assert_equal(issues[#issues].code, "outbox_overflow")
	assert_true(client.consent_outbox_dirty, "and the write is still owed")
	restore(); storage.reset()

	-- F. A REFUSAL IS NOT AN OWED WRITE. Nothing was accepted, so nothing is
	--    owed -- marking it dirty let the next flush clear it and report success
	--    for a receipt that was never taken.
	reset(); storage.reset()
	local stores2, restore2 = install_stub_sys_storage()
	local client2 = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	client2.consent_outbox_dirty = false
	assert_equal(client2:record_outbox_op(false, "consent_outbox_full", nil), false)
	assert_true(not client2.consent_outbox_dirty,
		"a refusal owes nothing: there is no write for a later flush to converge")
	assert_equal(client2:record_outbox_op(false, "consent_outbox_write_failed", nil), false)
	assert_true(client2.consent_outbox_dirty,
		"but a failed write DOES owe one, and the two arrive on the same `ok`")
	restore2(); storage.reset()

	-- G. A NO-OP DROP STILL WRITES. "Nothing to remove" is not "disk agrees",
	--    and returning success for the first cleared the debt for the second --
	--    so a process exit resurrects an acknowledged receipt and loses a fresh
	--    decision.
	reset(); storage.reset()
	local stores3, restore3 = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("on-disk")))
	local path = opath(stores3)
	local stale = stores3[path]
	-- disk falls behind: the next append's write fails, so memory moves on
	local real_save3 = sys.save
	sys.save = function() return false end
	assert_equal(storage.append_consent_receipt(identity_scope, rec("only-in-memory")), false)
	sys.save = real_save3
	assert_equal(#stores3[path].receipts, 1, "disk is behind by one decision")
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 2, "memory has both")
	-- a drop for a key that is ALREADY gone
	assert_true(storage.drop_consent_receipts(identity_scope, { "never-existed" }))
	assert_equal(#stores3[path].receipts, 2,
		"the no-op drop performed the write, so the success it reports is true")
	restore3(); storage.reset()

	-- H. THE GRANT PRE-CHECK ASKS THE LIST THE APPEND WILL SEE. A mirror can be
	--    stale against the shared resolution -- another `sdk.new` for the same
	--    app scope fills the outbox -- and a pre-check on the stale one PASSES
	--    while the append REFUSES, by which time the state has flipped: a grant
	--    reported granted whose receipt was never retained and never dispatched.
	reset(); storage.reset()
	local stores4, restore4 = install_stub_sys_storage()
	local client4 = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	-- storage fills to the cap with denials, behind this client's back
	for i = 1, 32 do
		assert_true(storage.append_consent_receipt(identity_scope, rec("other-" .. i)))
	end
	-- this client's mirror still holds what it had at boot
	assert_true(#client4.consent_outbox < 32,
		"the mirror is stale against the resolution -- that is the premise")
	assert_true(client4:consent_outbox_denial_full(),
		"and the grant is refused anyway: the check asks the list the append will see")
	local okg, whyg = client4:set_consent(true)
	assert_equal(okg, false)
	assert_equal(whyg, "consent_outbox_full")
	assert_not_equal(client4.consent_state, "granted",
		"so the state never flips on a receipt that could not be retained")
	restore4(); storage.reset()

	-- I. A NEW SESSION MAY NOT DISCARD UN-PERSISTED WORK. Re-resolving exists so
	--    a transient READ failure does not fail closed until the engine
	--    restarts -- a reason about a resolution disk could answer better than.
	--    It says nothing about one disk is BEHIND.
	reset(); storage.reset()
	local stores5, restore5 = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("on-disk")))
	local real_save5 = sys.save
	sys.save = function() return false end
	assert_equal(storage.append_consent_receipt(identity_scope, rec("accepted-in-memory")), false,
		"the durable write fails, so the receipt lives only in the resolution")
	sys.save = real_save5
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 2)
	-- a SECOND client for the same app scope starts a session
	storage.begin_consent_outbox_session(identity_scope)
	local after = {}
	for _, r in ipairs(storage.consent_outbox_receipts(identity_scope)) do
		after[r.idempotency_key] = true
	end
	assert_true(after["accepted-in-memory"],
		"the un-persisted receipt survives: a second session must not replace the resolution with stale disk")
	assert_true(after["on-disk"])
	-- and once the debt is paid, a session DOES re-resolve again
	assert_true(storage.flush_consent_outbox(identity_scope))
	storage.begin_consent_outbox_session(identity_scope)
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 2,
		"re-resolving still happens -- it is only withheld while a write is owed")
	restore5(); storage.reset()

	-- K. THE REASON A WRITE IS OUTSTANDING DECIDES WHAT A SESSION DOES. One
	--    boolean answered two questions that come apart exactly where it
	--    matters: a REFUSED write means disk is behind and re-reading loses
	--    accepted work; a WITHHELD one means disk is deliberately untouched and
	--    re-reading is the recovery the session boundary exists for.
	reset(); storage.reset()
	local stores7, restore7 = install_stub_sys_storage()
	assert_true(storage.append_consent_receipt(identity_scope, rec("held-case")))
	-- a WITHHELD operation: no write attempted, disk deliberately untouched
	local hp
	for p in pairs(stores7) do if p:sub(-15) == "-consent-outbox" then hp = p end end
	stores7[hp] = { receipts = { rec("held-case"), "an entry this build cannot read" } }
	storage.reset()
	local okh = storage.drop_consent_receipts(identity_scope, { "held-case" })
	assert_equal(okh, false, "withheld, so it reports no durable write")
	assert_true(not storage.consent_outbox_owed(identity_scope),
		"but nothing is OWED -- no write was refused, one was declined")
	storage.begin_consent_outbox_session(identity_scope)
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 1,
		"and the session RE-RESOLVES, which is the recovery it exists for")
	restore7(); storage.reset()

	-- L. A DEBT ANOTHER CLIENT LEFT IS THIS CLIENT'S TOO. Without adopting it,
	--    a second client treats a memory-only receipt as durably retained and
	--    lets shutdown complete -- a process exit then loses the decision.
	reset(); storage.reset()
	local stores8, restore8 = install_stub_sys_storage()
	local first = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	local real_save8 = sys.save
	sys.save = function() return false end
	-- THE RECEIPT MUST NAME THIS CLIENT'S OWN ACTOR, or the boot identity filter
	-- drops it as unsendable -- correctly -- and the debt disappears with it.
	-- The first fixture named a foreign actor and tested that filter instead.
	-- `user_verified` is the one kind the boot identity filter keeps
	-- unconditionally. An anon receipt is filtered out by any client whose
	-- generated id differs -- correctly -- and the debt disappears with it, so a
	-- fixture built on one tests that filter instead of this adoption.
	local mine = rec("memory-only")
	mine.kind = "user_verified"
	mine.actor_identifier = "user-example"
	mine.anonymous_id = first.anonymous_id
	assert_equal(storage.append_consent_receipt(identity_scope, mine), false)
	sys.save = real_save8
	assert_true(storage.consent_outbox_owed(identity_scope), "the debt is real and recorded")
	local second = assert(sdk.restart(first, config_mode_a({ flush_interval_seconds = 9999 })))
	-- ASSERT THE CONSEQUENCE, not the flag. Adopting the debt is what makes the
	-- init-time retry run at all, and once it runs the write succeeds and the
	-- flag clears -- legitimately. What must be true either way is that the
	-- receipt is no longer memory-only: a client that started clean over
	-- somebody else's owed write never retries, and a process exit then loses
	-- the decision. My first version asserted the flag and failed on the fix
	-- working.
	local p8
	for p in pairs(stores8) do if p:sub(-15) == "-consent-outbox" then p8 = p end end
	local on_disk8 = {}
	for _, r in ipairs((stores8[p8] or { receipts = {} }).receipts) do
		on_disk8[r.idempotency_key] = true
	end
	assert_true(on_disk8["memory-only"],
		"the adopted debt was discharged: the receipt reached disk instead of dying with the process")
	assert_true(first ~= nil)
	restore8(); storage.reset()

	-- N. THE HOLD BELONGS TO THE TRAIL, NOT TO A CLIENT. Two clients for one
	--    scope share the resolution, so a hold taken from one client's flag let
	--    the OTHER write over a trail it was protecting.
	reset(); storage.reset()
	local stores10, restore10 = install_stub_sys_storage()
	local p10
	assert_true(storage.append_consent_receipt(identity_scope, rec("seed10")))
	for p in pairs(stores10) do if p:sub(-15) == "-consent-outbox" then p10 = p end end
	stores10[p10] = { receipts = {
		rec("undelivered-1"), rec("undelivered-2"), "an entry this build cannot read",
	} }
	storage.reset()
	assert_equal(#storage.consent_outbox_receipts(identity_scope), 2, "two salvageable receipts")
	-- a caller that believes the trail is fine cannot make it so
	local okn = storage.drop_consent_receipts(identity_scope, { "undelivered-1" })
	assert_equal(okn, false, "the write is withheld from the trail's state, not the caller's view")
	assert_equal(#stores10[p10].receipts, 3,
		"so no caller can save its shorter list over the undelivered receipts")

	-- and an explicit decision ENDS the hold, on the trail, for every client
	storage.supersede_consent_outbox_hold(identity_scope)
	assert_true(storage.drop_consent_receipts(identity_scope, { "undelivered-2" }),
		"after a decision supersedes it, writes land again")
	assert_true(#stores10[p10].receipts < 3, "and the record is rewritten")
	restore10(); storage.reset()
	end,
}

for _, test in ipairs(tests) do
	test()
	require("test.inspect_client").finish_all()
end


-- === Request compression ==================================================
--
-- Wrapped in an immediately-invoked FUNCTION on purpose. Lua caps a chunk at
-- 200 locals, this file is close to it, and the limit is per FUNCTION — a
-- plain do-block does not open a new one, so it does not help. Both of those
-- were learned the compiler's way.
--
-- What these tests DO cover: the transport plumbing — when a body is
-- compressed, what header it carries, that the compressed bytes go out
-- verbatim, and what happens when the server refuses the coding.
--
-- What they CANNOT cover, stated plainly rather than implied away: whether the
-- ENGINE's zlib.deflate actually emits RFC 1950 framing. That is an engine
-- fact, this SDK only forwards the bytes, and no interpreter in CI has the
-- module. The SERVER end of the same contract IS verified — the server
-- reads Go's zlib writer output and refuses a raw RFC 1951 body — so the
-- unproven link is exactly one: the engine's own framing. It needs an
-- on-device capture and is owed as an acceptance artifact.
--
-- The stub below therefore returns an OPAQUE shrunk string. Making it emit
-- real zlib would prove nothing extra: the production path does not do the
-- framing, it forwards it.
;(function()
	local function install_zlib_stub(behaviour)
		local saved = rawget(_G, "zlib")
		local calls = {}
		_G.zlib = {
			deflate = function(body)
				calls[#calls + 1] = body
				if behaviour == "raise" then
					error("zlib boom")
				elseif behaviour == "grow" then
					return body .. string.rep("x", 64)
				elseif behaviour == "empty" then
					return ""
				elseif behaviour == "wrong_type" then
					return 42
				end
				-- Default: a deterministic, opaque, SHRUNK stand-in.
				return "Z<" .. #body .. ">" .. body:sub(1, 8)
			end,
		}
		return calls, function()
			_G.zlib = saved
		end
	end

	-- Only the batch route matters here. A seeded consent grant dispatches a
	-- receipt to /v1/consent on init, so `requests` is not batches alone —
	-- indexing it directly made the first version of these assertions count
	-- the receipt as a publish.
	local function batch_requests()
		local out = {}
		for _, request in ipairs(requests) do
			if request.url:find("/v1/events:batch", 1, true) then
				out[#out + 1] = request
			end
		end
		return out
	end

	-- shutdown() publishes a final small batch of its own, so "how many
	-- publishes happened" is not the contract. The contract is: compress iff
	-- the body was worth compressing. assert_no_compression checks that no
	-- batch carried the coding at all.
	local function assert_no_compression(label)
		local batches = batch_requests()
		assert_true(#batches >= 1, label .. ": expected at least one publish")
		for i, request in ipairs(batches) do
			assert_equal(request.headers["Content-Encoding"], nil,
				label .. ": batch " .. tostring(i) .. " was compressed")
		end
		return batches
	end

	local function fill_batch(count)
		for i = 1, count do
			assert_true(sdk.track("level_complete", {
				level_id = "world-3-stage-" .. tostring(i % 12),
				duration_ms = 41200 + i,
				attempts = 1 + (i % 4),
				score = 18400 + i * 7,
				difficulty = "normal",
				input_device = "gamepad",
			}), "track " .. tostring(i))
		end
	end

	-- A full batch goes out compressed, and the wire body is EXACTLY what the
	-- compressor returned: the transport forwards, it does not re-frame.
	reset()
	local calls, restore = install_zlib_stub()
	seed_granted_consent()
	assert_true(sdk.init(config({ batch_size = 100 })))
	fill_batch(60)
	assert_true(sdk.flush())
	sdk.shutdown()
	restore()

	local batches = batch_requests()
	assert_true(#batches >= 1, "expected at least one publish")
	assert_equal(batches[1].headers["Content-Encoding"], "deflate",
		"a full batch must be sent compressed")
	assert_equal(#calls, 1, "the engine compressor must have been called for exactly the over-threshold batch")
	assert_true(#calls[1] >= 1024,
		"fixture must exceed the threshold for this test to mean anything")
	assert_true(#batches[1].body < #calls[1],
		"the compressed body must be smaller than the payload")
	assert_equal(batches[1].body, "Z<" .. #calls[1] .. ">" .. calls[1]:sub(1, 8),
		"the wire body must be the compressor's output verbatim")
	-- Every OTHER batch (shutdown's small final one) stayed uncompressed
	-- because it sat under the threshold — the rule is about the body, not
	-- about which publish it is.
	for i = 2, #batches do
		assert_equal(batches[i].headers["Content-Encoding"], nil,
			"batch " .. tostring(i) .. " was under the threshold and must not be compressed")
		assert_true(#batches[i].body < 1024, "batch " .. tostring(i) .. " must be sub-threshold")
	end

	-- Sub-threshold bodies: zlib framing costs 6 bytes before the deflate
	-- stream's own overhead, so a single-event batch comes out larger.
	reset()
	calls, restore = install_zlib_stub()
	seed_granted_consent()
	assert_true(sdk.init(config()))
	assert_true(sdk.track("session_start"))
	assert_true(sdk.flush())
	sdk.shutdown()
	restore()

	batches = assert_no_compression("sub-threshold")
	assert_equal(#calls, 0, "the compressor must not even be called under the threshold")
	assert_true(#batches[1].body < 1024,
		"fixture must sit under the threshold for this test to mean anything")

	-- The opt-out.
	reset()
	calls, restore = install_zlib_stub()
	seed_granted_consent()
	assert_true(sdk.init(config({ batch_size = 100, request_compression_enabled = false })))
	fill_batch(60)
	assert_true(sdk.flush())
	sdk.shutdown()
	restore()

	batches = assert_no_compression("opt-out")
	assert_equal(#calls, 0, "the opt-out must not call the compressor at all")
	assert_true(#batches[1].body >= 1024,
		"fixture must exceed the threshold for the opt-out to be exercised")

	-- No engine module: an ordinary uncompressed publish, never an error. A
	-- missing compressor is a missed optimisation, not a dropped batch. This
	-- is also the state every other test in this file runs in.
	reset()
	local saved_zlib = rawget(_G, "zlib")
	_G.zlib = nil
	seed_granted_consent()
	assert_true(sdk.init(config({ batch_size = 100 })))
	fill_batch(60)
	assert_true(sdk.flush())
	sdk.shutdown()
	_G.zlib = saved_zlib

	batches = assert_no_compression("no engine module")
	assert_true(#batches[1].body >= 1024)

	-- A compressor that raises, returns a non-string, returns nothing, or
	-- returns something no smaller than the input: all fall back to the plain
	-- body. The last is not theoretical — a high-entropy body comes back
	-- larger, and sending it would spend CPU to make the request worse.
	for _, behaviour in ipairs({ "raise", "grow", "empty", "wrong_type" }) do
		reset()
		local _, restore_stub = install_zlib_stub(behaviour)
		seed_granted_consent()
		assert_true(sdk.init(config({ batch_size = 100 })))
		fill_batch(60)
		assert_true(sdk.flush(), "flush must succeed with a " .. behaviour .. " compressor")
		sdk.shutdown()
		restore_stub()

		batches = assert_no_compression(behaviour)
		assert_true(#batches[1].body >= 1024, behaviour .. ": fixture must exceed the threshold")
	end

	-- The ordering safety net, and the reason compression can be on by
	-- default. A deployment predating the coding answers 400 with a distinct
	-- detail code. That arrives as an ORDINARY 400 — terminal by default,
	-- which would DROP the batch — so it must be kept and re-sent
	-- uncompressed, or a transport detail becomes total data loss.
	reset()
	local _, restore_refusal = install_zlib_stub()
	seed_granted_consent()
	assert_true(sdk.init(config({ batch_size = 100 })))
	fill_batch(60)

	next_status = 400
	next_response_body = '{"error":{"code":"validation_error","message":"request validation failed",'
		.. '"details":[{"field":"content-encoding","code":"unsupported_content_encoding",'
		.. '"message":"content encoding deflate is not supported"}]}}'
	-- flush() reports the publish outcome, and this one is a rejection; the
	-- assertion that matters is what happens to the BATCH, below.
	sdk.flush()
	batches = batch_requests()
	assert_equal(#batches, 1, "expected exactly the refused publish so far")
	assert_equal(batches[1].headers["Content-Encoding"], "deflate")

	next_status = 202
	next_response_body = nil
	sdk.update(0)
	batches = batch_requests()
	assert_true(#batches >= 2, "the refused batch must be retried, not dropped")
	assert_equal(batches[2].headers["Content-Encoding"], nil,
		"the retry must be uncompressed")
	assert_true(sdk.shutdown())

	-- And the same rescue must survive an EXPLICIT flush that bypassed a
	-- client-owned backoff to make the refused attempt.
	--
	-- The nudge alone does not deliver it: that backoff's deadline is still
	-- armed, so start_publish_batch refuses the automatic flush the nudge
	-- triggers, and the uncompressed retry waits out the remainder of a window
	-- approaching 60s — a transport detail becoming a minute of data loss on
	-- exactly the deployments the fallback exists to protect.
	reset()
	seed_granted_consent()
	assert_true(sdk.init(config({ batch_size = 100, flush_interval_seconds = 9999 })))
	fill_batch(60)

	next_status = 500
	next_response_body = nil
	sdk.flush()
	-- The hint-less 500 armed our own backoff. Not asserted through the
	-- client — the singleton does not expose it — but pinned by the next two
	-- steps: the explicit flush gets through it, and the tick after must too.
	next_status = 400
	next_response_body = '{"error":{"code":"validation_error","message":"request validation failed",'
		.. '"details":[{"field":"content-encoding","code":"unsupported_content_encoding",'
		.. '"message":"content encoding deflate is not supported"}]}}'
	local before_refusal = #batch_requests()
	sdk.flush()
	assert_true(#batch_requests() > before_refusal,
		"an explicit flush is not bound by our own backoff")

	next_status = 202
	next_response_body = nil
	local before_retry = #batch_requests()
	sdk.update(0)
	assert_true(#batch_requests() > before_retry,
		"the uncompressed retry must go out on the next tick, not wait out a superseded backoff")

	local before = #batches
	fill_batch(60)
	assert_true(sdk.flush())
	batches = batch_requests()
	assert_true(#batches > before, "the second batch must publish")
	for i = before + 1, #batches do
		assert_equal(batches[i].headers["Content-Encoding"], nil,
			"compression was not latched off: batch " .. tostring(i))
	end
	sdk.shutdown()
	restore_refusal()

	-- The CONTROL, and the reason the fallback matches DETAIL CODES rather
	-- than the bare 400. A status-only match would switch this client's
	-- transport off for the session in response to an unrelated defect — and
	-- would start RETAINING batches the server rejected permanently, which is
	-- its own bug: they would be re-sent and re-rejected on every later
	-- launch.
	reset()
	local _, restore_control = install_zlib_stub()
	seed_granted_consent()
	assert_true(sdk.init(config({ batch_size = 100 })))
	fill_batch(60)

	next_status = 400
	next_response_body = '{"error":{"code":"validation_error","message":"request validation failed",'
		.. '"details":[{"field":"events.0.event_name","code":"unknown_event",'
		.. '"message":"event name is not in the tracking plan"}]}}'
	sdk.flush()
	batches = batch_requests()
	assert_equal(#batches, 1, "expected exactly the rejected publish so far")

	next_status = 202
	next_response_body = nil
	fill_batch(60)
	assert_true(sdk.flush())
	batches = batch_requests()
	assert_true(#batches >= 2, "the next batch must publish")
	for i = 2, #batches do
		assert_equal(batches[i].headers["Content-Encoding"], "deflate",
			"an unrelated 400 disabled compression: batch " .. tostring(i))
	end
	sdk.shutdown()
	restore_control()

	-- The module's own predicates, including every shape that must NOT trip
	-- the refusal match.
	local compression = require "shardpilot.compression"
	assert_equal(compression.is_encoding_refusal("unsupported_content_encoding"), true)
	assert_equal(compression.is_encoding_refusal("invalid_content_encoding"), true)
	assert_equal(compression.is_encoding_refusal("unknown_field,unsupported_content_encoding"), true)
	-- WHOLE TOKENS. A substring match treats any code that merely CONTAINS a
	-- refusal code as the refusal itself, and the cost runs both ways: a
	-- terminally rejected batch is retained and retried, and compression
	-- latches off for the session. Exactness is the entire reason this
	-- discriminates on codes rather than on the bare 400.
	assert_equal(compression.is_encoding_refusal("not_invalid_content_encoding"), false)
	assert_equal(compression.is_encoding_refusal("unsupported_content_encoding_policy"), false)
	assert_equal(compression.is_encoding_refusal("a,unsupported_content_encoding,b"), true)
	assert_equal(compression.is_encoding_refusal("unknown_event"), false)
	assert_equal(compression.is_encoding_refusal("request_too_large"), false)
	assert_equal(compression.is_encoding_refusal(""), false)
	assert_equal(compression.is_encoding_refusal(nil), false)
	assert_equal(compression.is_encoding_refusal(42), false)

	saved_zlib = rawget(_G, "zlib")
	_G.zlib = nil
	assert_equal(compression.available(), false, "no module means no compressor")
	assert_equal(compression.compress(string.rep("a", 4096)), nil)
	_G.zlib = { deflate = "not a function" }
	assert_equal(compression.available(), false, "a non-callable deflate is not a compressor")
	_G.zlib = { deflate = function(body) return "z" .. body:sub(1, 4) end }
	assert_equal(compression.available(), true)
	assert_equal(compression.compress(string.rep("a", 1023)), nil, "under the threshold")
	assert_true(compression.compress(string.rep("a", 1024)) ~= nil, "at the threshold")
	assert_equal(compression.compress(nil), nil)
	assert_equal(compression.compress(42), nil)
	_G.zlib = saved_zlib

	-- A non-boolean flag fails config validation rather than being coerced.
	local bad_client, bad_err = sdk.new(config({ request_compression_enabled = "yes" }))
	assert_equal(bad_client, nil)
	assert_equal(bad_err, "invalid_request_compression_enabled")
end)()

-- === Retry ownership and wake sources =====================================
--
-- Same immediately-invoked-function trick as the block above: the main chunk
-- is at Lua's 200-local ceiling, and the limit is per FUNCTION (a `do` block
-- does not open one).
;(function()
	-- A SHORT server hint arriving inside a LONGER client window.
	--
	-- Ownership used to be recorded only when the server's deadline was the
	-- one that won, so a Retry-After: 1 landing inside a 2s client backoff
	-- left the window marked client-owned — and the next explicit flush()
	-- bypassed a server instruction outright. The two deadlines are held
	-- apart now, so the shorter server hint keeps its own expiry.
	reset()
	storage.reset()
	seed_granted_consent()

	next_status = 500
	local client = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(client:identify("user-example"))
	assert_true(client:track("overlap_event"))
	assert_equal(client:flush(), false)
	assert_true(client:publish_deferred(), "our own backoff armed a window")
	assert_equal(client:publish_server_deferred(), false, "nothing server-owned yet")
	-- Pin the client window at a minute so the arithmetic below is about the
	-- two deadlines rather than about backoff jitter, which is uniform over
	-- the ceiling and could land either side of the server's second.
	client.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000
	local client_deadline = client.publish_retry_after_ms

	-- Now an explicit flush inside that window (allowed: our own backoff does
	-- not bind a caller) comes back with a much SHORTER server hint.
	next_status = 429
	next_response_headers = { ["retry-after"] = "1" }
	assert_equal(client:flush(), false)
	next_response_headers = nil
	assert_true(client:publish_server_deferred(),
		"a server hint inside a client window is still the server asking")
	assert_equal(client.publish_retry_after_ms, client_deadline,
		"the longer window still paces the automatic retries")

	-- The instruction binds the caller for as long as the SERVER asked, and
	-- no longer: our own backoff outlives it and still does not bind. This is
	-- the pair of assertions a single deadline plus a flag cannot satisfy at
	-- once — marking the whole minute server-owned would fail the second.
	next_status = 202
	assert_equal(client:flush(), false, "an explicit flush waits out the server's second")
	socket.now = socket.now + 2
	assert_equal(client:publish_server_deferred(), false, "the server's second is up")
	assert_true(client:publish_deferred(), "our own window has not expired")
	assert_true(client:flush(), "past the server's hint, the caller is free again")

	-- A bypassed client window whose batch is then DROPPED must not keep
	-- blocking the automatic path. This became reachable only when an
	-- explicit flush gained the right to bypass our own backoff: that attempt
	-- can now run inside a live window and come back terminal.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local dropper = assert(sdk.new(config({ flush_interval_seconds = 9999 })))
	assert_true(dropper:identify("user-example"))
	assert_true(dropper:track("doomed_event"))
	assert_equal(dropper:flush(), false)
	assert_true(dropper:publish_deferred(), "the client armed its own window")

	next_status = 400
	assert_equal(dropper:flush(), false, "the bypassing flush gets a terminal answer")
	assert_equal(dropper.in_flight_batch, nil, "a terminal 400 drops the batch")
	assert_equal(dropper:publish_deferred(), false,
		"the deadline belonged to discarded work and must not block the next batch")

	next_status = 202
	assert_true(dropper:track("next_event"))
	assert_true(dropper:flush(), "the next batch publishes immediately")

	-- A retained Mode B 401 has NO wake source of its own: it arms no
	-- deadline (a freshly minted token is tried at once), and the batch has
	-- already left the queue so the batch-size trigger cannot fire for it.
	-- Under the 15s default that was a fifteen-second stall on a token
	-- refresh that completed immediately. flush_interval_seconds is 9999
	-- here, so ONLY the nudge can produce the second request.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 401
	local minted = 0
	local reauth = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			minted = minted + 1
			callback("token-" .. minted, nil, nil)
		end,
	})))
	assert_true(reauth:identify("user-example"))
	assert_true(reauth:track("stale_token_event"))
	assert_equal(reauth:flush(), false)
	assert_equal(#requests, 1)
	assert_true(reauth.in_flight_batch ~= nil, "a Mode B 401 retains the batch")
	assert_equal(reauth:publish_deferred(), false, "a 401 arms no window: the retry is immediate")

	next_status = 202
	reauth:update(0)
	assert_equal(#requests, 2, "the retained 401 batch goes out on the next tick, not the flush tick")
	assert_true(minted >= 2, "the retry mints a fresh token")

	-- ...and exactly ONE immediate retry per batch, not a standing due state:
	-- a server answering 401 forever must not mint a token every frame. The
	-- second 401 for the same batch means the fresh token did not help, so it
	-- paces like any other retryable failure.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 401
	local looping = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback) callback("token-loop", nil, nil) end,
	})))
	assert_true(looping:identify("user-example"))
	assert_true(looping:track("always_401"))
	assert_equal(looping:flush(), false)
	local after_flush = #requests
	local ticking = socket.gettime
	socket.gettime = function() return socket.now end
	looping:update(0)
	local after_nudge = #requests
	assert_equal(after_nudge, after_flush + 1, "the nudge is worth one attempt")
	assert_true(looping:publish_deferred(), "the second 401 falls back to the backoff schedule")
	looping:update(0)
	looping:update(0)
	looping:update(0)
	socket.gettime = ticking
	assert_equal(#requests, after_nudge, "and only one: the armed window holds the rest")

	-- ...and the same batch under an ASYNCHRONOUS token_provider, which is the
	-- shape the synchronous test above cannot reach.
	--
	-- The nudge is consumed by the update() that STARTS the mint: that tick
	-- zeroes the elapsed counter, can_publish returns false while the mint is
	-- in flight, and nothing publishes. So the retry has to be re-armed when
	-- the mint settles, or the batch waits out the whole interval after the
	-- token finally arrives.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 401
	local deferred_callback = nil
	local async = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback)
			deferred_callback = callback
		end,
	})))
	assert_true(async:identify("user-example"))
	assert_true(async:track("async_stale_token_event"))

	-- The mint runs at the DISPATCH point, so the first flush only starts it.
	assert_equal(async:flush(), false)
	assert_equal(#requests, 0, "nothing goes out until a token exists")
	assert_true(deferred_callback ~= nil, "the provider was asked for a token")
	deferred_callback("token-async-1", nil, nil)
	deferred_callback = nil

	-- Now the publish happens, and answers 401.
	assert_equal(async:flush(), false)
	assert_equal(#requests, 1)
	assert_true(async.in_flight_batch ~= nil, "a Mode B 401 retains the batch")

	-- The tick that starts the re-mint publishes nothing and spends the nudge.
	next_status = 202
	async:update(0)
	assert_equal(#requests, 1, "the mint is in flight: nothing published, and the nudge is spent")
	assert_true(deferred_callback ~= nil, "the retry asked for a fresh token")

	-- The token arrives out of band. THIS is what has to re-arm the wake.
	deferred_callback("token-async-2", nil, nil)
	async:update(0)
	assert_equal(#requests, 2,
		"the retained batch goes out on the tick after the async mint settled, not the flush tick")

	-- A spool restored at startup whose persisted SERVER deadline is still
	-- live, and then expires. Only a Retry-After is persisted, so this is the
	-- shape where the reload really does restore a deadline — and the wake
	-- still had nothing to notice it with, because in_flight_batch stays nil
	-- until a publish actually selects a chunk.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 429
	next_response_headers = { ["retry-after"] = "30" }
	local hinted = assert(sdk.new(config({ flush_interval_seconds = 9999, spool_enabled = true })))
	assert_true(hinted:identify("user-example"))
	assert_true(hinted:track("hinted_spool_event"))
	assert_equal(hinted:flush(), false, "the 429 spools the batch with its deadline")
	next_response_headers = nil
	hinted:shutdown()

	reset()
	next_status = 202
	local resumed = assert(sdk.restart(hinted, config({ flush_interval_seconds = 9999, spool_enabled = true })))
	assert_true(resumed:spool_pending(), "the relaunch reloaded the spooled chunk")
	assert_true(resumed:publish_deferred(), "and the server's window with it")
	assert_equal(resumed.in_flight_batch, nil, "nothing is selected until a publish runs")
	resumed:update(0)
	assert_equal(#requests, 0, "the live server window holds the resend")
	socket.now = socket.now + 31
	assert_equal(resumed:publish_deferred(), false, "the persisted window is up")
	resumed:update(0)
	assert_true(#requests > 0,
		"the expired persisted deadline wakes the spool resend, with no chunk selected yet")
	resumed:shutdown()

	-- A spool restored at startup whose persisted deadline has expired: the
	-- chunk sits in spool_batches with in_flight_batch still nil, so keying
	-- the wake on in_flight_batch alone meant nothing noticed the expiry.
	reset()
	storage.reset()
	seed_granted_consent()
	next_status = 500
	local seeder = assert(sdk.new(config({ flush_interval_seconds = 9999, spool_enabled = true })))
	assert_true(seeder:identify("user-example"))
	assert_true(seeder:track("spooled_event"))
	assert_equal(seeder:flush(), false, "the failure spools the batch")
	seeder:shutdown()

	reset()
	next_status = 202
	local relaunched = assert(sdk.restart(seeder, config({ flush_interval_seconds = 9999, spool_enabled = true })))
	assert_true(relaunched:spool_pending(), "the relaunch reloaded the spooled chunk")
	assert_equal(relaunched.in_flight_batch, nil, "nothing is selected until a publish runs")
	-- Let the retry deadline expire while the ambiguous batch remains eligible.
	socket.now = socket.now + 60
	relaunched:update(0)
	assert_true(#requests > 0,
		"an expired persisted deadline wakes the spool resend without a flush tick")
	relaunched:shutdown()
	storage.reset()
end)()

-- === Wakes that fire on work nothing can dispatch ==========================
--
-- Every case here is the same defect: a wake stays due while the thing it
-- would wake CANNOT go out, so update() calls flush() on every frame and each
-- one re-pumps the consent outbox and the deferred-storage work. Request count
-- is blind to all of it — flush() runs, the dispatch is refused, and no extra
-- request appears — so the witness throughout is flush_elapsed_seconds, which
-- flush() zeroes: three ticks of 0.1 leave it at 0.3 with the gate and at
-- exactly 0 without.
--
-- Same immediately-invoked-function trick as the blocks above: the main chunk
-- is at Lua's 200-local ceiling, and the limit is per FUNCTION.
;(function()
	-- ── A publish retry behind a DEFERRED GRANT ────────────────────────────
	--
	-- An undispatched grant receipt holds the event leg by design (ordering,
	-- not pacing), and flush() returns at that gate before it ever reaches the
	-- publish loop. So a retained batch whose own deadline has expired keeps
	-- the wake due with nothing able to answer it — for the length of a
	-- CONSENT window, where a server Retry-After runs to 24 hours.
	--
	-- Built through a relaunch because that is the shape that actually
	-- reaches it: the gate blocks publishing while a grant is undispatched, so
	-- within one launch a batch can never become retained BEHIND one. A spool
	-- restored from a previous launch is retained publish work that arrives
	-- already past the gate.
	reset()
	storage.reset()
	seed_granted_consent()

	next_status = 503
	next_response_headers = { ["retry-after"] = "3" }
	local seeder = assert(sdk.new(config_mode_a({
		flush_interval_seconds = 9999, spool_enabled = true,
	})))
	assert_true(seeder:track("gated_event"))
	assert_equal(seeder:flush(), false, "the failure spools the batch with the server's window")
	next_response_headers = nil
	seeder:shutdown()

	-- A grant receipt is durably retained from that same launch.
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "gate-grant-key",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "anon-gate-example",
		kind = "anon",
		decided_at = "2026-07-02T00:00:00.000Z",
		categories = { analytics = true },
		anonymous_id = "anon-gate-example",
	} }) ~= false)

	-- The relaunch dispatches the retained grant during init, so the server
	-- has to be failing BEFORE the client is built or the receipt is
	-- acknowledged and pruned before the test starts.
	reset()
	next_status = 503
	local gated = assert(sdk.restart(seeder, config_mode_a({
		flush_interval_seconds = 9999, spool_enabled = true,
	})))
	assert_equal(#requests, 1, "the retained grant dispatches at startup and fails")
	assert_true(gated:spool_pending(), "the relaunch reloaded the spooled chunk")
	assert_true(gated:publish_deferred(), "and the persisted server window with it")

	-- Past both the persisted publish window and the grant's first backoff.
	socket.now = socket.now + 10
	assert_equal(gated:publish_deferred(), false, "the publish deadline has expired")
	assert_equal(gated:consent_send_deferred(), false, "and so has the grant's first backoff")

	-- The grant's next attempt fails too, arming the window that now holds
	-- the event leg while the publish retry sits due behind it.
	local gated_flushed, gated_reason = gated:flush()
	assert_equal(gated_flushed, false)
	assert_equal(gated_reason, "consent_receipt_pending")
	assert_equal(#requests, 2, "the grant went out again; the batch is held behind it")
	assert_true(gated:consent_send_deferred(), "the failed grant armed the consent window")
	assert_true(gated:grant_receipt_pending_dispatch(), "and the receipt is still undispatched")

	-- Pin the consent window at a minute. The fake clock advances 0.1s on
	-- every read, so a jittered second-scale backoff can expire part-way
	-- through the ticks below and re-dispatch the grant — which would make
	-- this a test of the harness rather than of the gate.
	gated.consent_retry_after_ms = math.floor(socket.now * 1000) + 60000

	local gated_before = #requests
	gated:update(0.1)
	gated:update(0.1)
	gated:update(0.1)
	assert_equal(#requests, gated_before, "nothing can go out while the grant holds the leg")
	assert_true(gated.flush_elapsed_seconds > 0.29,
		"the publish wake must stay quiet behind a deferred grant, or flush() runs every frame for the length of a consent window")
	gated:shutdown()
	storage.reset()

	-- ── ...and behind an IN-FLIGHT consent head ────────────────────────────
	--
	-- The case above only covers a grant held by its own WINDOW. Delivery is
	-- serial, so an earlier receipt already on the wire holds the grant back
	-- just as firmly — and with it every event leg — for a whole request round
	-- trip, with no window armed anywhere. Both wakes have to test whether the
	-- outbox can dispatch AT ALL, which is the condition
	-- try_send_consent_outbox() itself refuses on.
	reset()
	storage.reset()
	seed_granted_consent()

	next_status = 503
	next_response_headers = { ["retry-after"] = "3" }
	local head_seeder = assert(sdk.new(config_mode_a({
		flush_interval_seconds = 9999, spool_enabled = true,
	})))
	assert_true(head_seeder:track("head_gated_event"))
	assert_equal(head_seeder:flush(), false, "the failure spools the batch with the server's window")
	next_response_headers = nil
	head_seeder:shutdown()

	-- Two receipts: the head dispatches and stays on the wire, the GRANT
	-- behind it cannot be handed over and goes on holding the event leg.
	-- Both keyed to historic anons, so the retained-denial convergence at load
	-- (which requires the receipt's anon to be the current one) stays out of
	-- this.
	assert_true(storage.save_consent_outbox(identity_scope, {
		{
			idempotency_key = "head-denial-key",
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "anon-head-denial",
			kind = "anon",
			decided_at = "2026-07-01T00:00:00.000Z",
			categories = { analytics = false },
			anonymous_id = "anon-head-denial",
		},
		{
			idempotency_key = "queued-grant-key",
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "anon-head-grant",
			kind = "anon",
			decided_at = "2026-07-02T00:00:00.000Z",
			categories = { analytics = true },
			anonymous_id = "anon-head-grant",
		},
	}) ~= false)

	reset()
	local head_held, head_restore = hold_http_requests()
	local headed = assert(sdk.restart(head_seeder, config_mode_a({
		flush_interval_seconds = 9999, spool_enabled = true,
	})))
	assert_equal(#head_held, 1, "the head receipt is on the wire with its callback held")
	assert_true(headed.consent_send_in_flight, "so the outbox can hand nothing else over")
	assert_equal(headed:consent_send_deferred(), false, "and no window is armed anywhere")
	assert_true(headed:grant_receipt_pending_dispatch(),
		"while the grant queued behind it still holds the event leg")
	assert_true(headed:spool_pending(), "and the relaunch reloaded the spooled chunk")
	socket.now = socket.now + 10
	assert_equal(headed:publish_deferred(), false, "the persisted publish window has expired")

	local headed_before = #requests
	headed:update(0.1)
	headed:update(0.1)
	headed:update(0.1)
	assert_equal(#requests, headed_before, "nothing can go out behind the in-flight head")
	assert_true(headed.flush_elapsed_seconds > 0.29,
		"the publish wake must stay quiet while an IN-FLIGHT receipt holds the grant, not only while the grant is deferred")
	head_restore()
	storage.reset()

	-- The full-queue trigger has the identical hole — it is the trigger that
	-- was fixed for the DEFERRED grant one round earlier, tested separately
	-- here so a mutation of either clause has its own witness.
	reset()
	storage.reset()
	seed_granted_consent()
	assert_true(storage.save_consent_outbox(identity_scope, {
		{
			idempotency_key = "head-grant-key",
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "anon-first-grant",
			kind = "anon",
			decided_at = "2026-07-01T00:00:00.000Z",
			categories = { analytics = true },
			anonymous_id = "anon-first-grant",
		},
		{
			idempotency_key = "second-grant-key",
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "anon-second-grant",
			kind = "anon",
			decided_at = "2026-07-02T00:00:00.000Z",
			categories = { analytics = true },
			anonymous_id = "anon-second-grant",
		},
	}) ~= false)

	local queue_held, queue_restore = hold_http_requests()
	local queued = assert(sdk.new(config_mode_a({
		flush_interval_seconds = 9999, batch_size = 2,
	})))
	assert_equal(#queue_held, 1, "the head grant is on the wire with its callback held")
	assert_true(queued:grant_receipt_pending_dispatch(),
		"the second grant is released by key identity only for the one in flight")
	assert_true(queued:track("queued_one"))
	assert_true(queued:track("queued_two"))

	local queued_before = #requests
	queued:update(0.1)
	queued:update(0.1)
	queued:update(0.1)
	assert_equal(#requests, queued_before, "a full queue still cannot drain past the grant")
	assert_true(queued.flush_elapsed_seconds > 0.29,
		"the full-queue trigger must be suppressed behind an in-flight consent head too")
	queue_restore()
	storage.reset()

	-- ── A retry wake while the MINT it needs is in flight ──────────────────
	--
	-- An expired backoff that starts an asynchronous token_provider puts no
	-- HTTP request on the wire, so publish_in_flight cannot see it: the
	-- deadline stays expired and the wake stays due for the whole latency of
	-- the provider.
	reset()
	storage.reset()
	seed_granted_consent()
	local pending_mint = nil
	local minting = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback) pending_mint = callback end,
	})))
	assert_true(minting:identify("user-example"))
	assert_true(minting:track("mint_spin_event"))
	assert_equal(minting:flush(), false, "the first flush only starts the mint")
	assert_true(pending_mint ~= nil, "the provider was asked for a token")
	pending_mint("token-spin-1", math.floor(socket.now * 1000) + 1000, nil)
	pending_mint = nil

	next_status = 500
	assert_equal(minting:flush(), false)
	assert_equal(#requests, 1, "the batch went out and failed")
	assert_true(minting.in_flight_batch ~= nil, "and is retained")

	-- Past both our own backoff and the token's expiry, so the retry that is
	-- now due has to mint before it can publish.
	socket.now = socket.now + 120
	assert_equal(minting:publish_deferred(), false, "the backoff window is up")

	next_status = 202
	minting:update(0)
	assert_equal(#requests, 1, "the mint is in flight, so nothing published")
	assert_true(minting.token_request_in_flight, "and it has not settled")
	minting:update(0.1)
	minting:update(0.1)
	minting:update(0.1)
	assert_equal(#requests, 1, "still nothing: there is no token to publish with")
	assert_true(minting.flush_elapsed_seconds > 0.29,
		"the retry wake must stay quiet while the mint it is waiting on is in flight")

	-- Nothing is stranded by that silence: the settlement is the wake.
	pending_mint("token-spin-2", nil, nil)
	minting:update(0)
	assert_equal(#requests, 2, "the settled mint wakes the retained batch")
	minting:shutdown()
	storage.reset()

	-- ── A mint started for an ordinary QUEUE, not for retained work ────────
	--
	-- Every mint case above starts from work that has already left the queue.
	-- The commonest shape has not: a cadence or explicit flush over a partial
	-- queue calls can_publish() BEFORE draining, so the mint settles with
	-- in_flight_batch nil and spool_batches empty. The retained predicate sees
	-- nothing to wake, the flush that started the mint already zeroed the
	-- cadence, and a below-batch_size queue cannot trigger another — so the
	-- event that caused the mint waits out the whole interval.
	reset()
	storage.reset()
	seed_granted_consent()
	local queue_mint = nil
	local queue_mint_calls = 0
	local queue_minting = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback)
			queue_mint_calls = queue_mint_calls + 1
			queue_mint = callback
		end,
	})))
	assert_true(queue_minting:identify("user-example"))
	assert_true(queue_minting:track("partial_queue_event"))
	assert_equal(queue_minting:flush(), false, "the flush starts the mint and drains nothing")
	assert_equal(queue_mint_calls, 1, "the provider was asked for a token")
	assert_equal(queue_minting.in_flight_batch, nil, "the queue is not drained until a token exists")
	assert_equal(#queue_minting.spool_batches, 0, "and nothing is spooled")
	assert_equal(queue_minting.flush_elapsed_seconds, 0, "while that flush zeroed the cadence")

	next_status = 202
	queue_mint("token-queue-1", nil, nil)
	queue_minting:update(0)
	assert_equal(#requests, 1,
		"a settled mint must wake the QUEUED event that started it, not only retained work")
	queue_minting:shutdown()
	storage.reset()

	-- The failure half of the same blind spot: no deadline was armed either,
	-- so a provider that recovers a moment later is not asked again until the
	-- cadence comes round.
	reset()
	storage.reset()
	seed_granted_consent()
	local failed_mint = nil
	local failed_mint_calls = 0
	local failing = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback)
			failed_mint_calls = failed_mint_calls + 1
			failed_mint = callback
		end,
	})))
	assert_true(failing:identify("user-example"))
	assert_true(failing:track("failed_mint_queue_event"))
	assert_equal(failing:flush(), false, "the flush starts the mint")
	assert_equal(failed_mint_calls, 1)
	assert_equal(failing:publish_deferred(), false, "no window yet")

	failed_mint(nil, nil, "provider exploded")
	assert_true(failing:publish_deferred(),
		"a failed mint over a queued event must arm the publish clock, or nothing paces the retry")

	-- And the armed window must be one something actually watches: a deadline
	-- no predicate reads is the same stall wearing a deadline.
	socket.now = socket.now + 5
	assert_equal(failing:publish_deferred(), false, "the window is up")
	failing:update(0)
	assert_equal(failed_mint_calls, 2,
		"the expired window must drive the retry, or the queued event waits out the interval anyway")
	failing:shutdown()
	storage.reset()

	-- The full-queue trigger is blind to a QUEUE-ONLY deadline unless it asks
	-- about pending work rather than a retained batch — and the queue-only
	-- deadline is exactly what the failed-mint arm above now creates. Worse
	-- than a spin: each flush calls the HOST's token_provider again before
	-- start_publish_batch can enforce the window, so the 1–60s pacing that
	-- exists to protect a failing provider is walked straight around.
	reset()
	storage.reset()
	seed_granted_consent()
	local hammer_mint = nil
	local hammer_calls = 0
	local hammering = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 2,
		token_provider = function(callback)
			hammer_calls = hammer_calls + 1
			hammer_mint = callback
		end,
	})))
	assert_true(hammering:identify("user-example"))
	assert_true(hammering:track("hammer_one"))
	assert_true(hammering:track("hammer_two"))
	assert_equal(hammering:flush(), false, "the flush starts the mint over a FULL queue")
	assert_equal(hammer_calls, 1)
	assert_equal(hammering.in_flight_batch, nil, "nothing retained: the drain never happened")

	hammer_mint(nil, nil, "provider exploded")
	assert_true(hammering:publish_deferred(), "the failed mint armed the queue-only window")
	assert_true(hammering:has_pending_publish_work(), "and the queue that armed it is still pending")

	local ticking = socket.gettime
	socket.gettime = function() return socket.now end
	for _ = 1, 3 do hammering:update(0.1) end
	socket.gettime = ticking
	assert_equal(hammer_calls, 1,
		"the full-queue trigger must respect a queue-only window, or a failing provider is called once per frame")
	assert_true(hammering.flush_elapsed_seconds > 0.29, "and flush() is not run every frame either")
	hammering:shutdown()
	storage.reset()

	-- ── The CADENCE arm mints inside a live window ─────────────────────────
	--
	-- The suppression above guards the full-queue arm only. A backoff longer
	-- than the flush interval — a 60s ladder, or a server Retry-After — is
	-- crossed by cadence ticks, and each one calls can_publish() before
	-- start_publish_batch can enforce the deadline. The dispatch is duly
	-- refused; the HOST's token_provider has already been called.
	reset()
	storage.reset()
	seed_granted_consent()
	local cadence_mint = nil
	local cadence_calls = 0
	local cadence = assert(sdk.new(config({
		flush_interval_seconds = 1,
		batch_size = 20,
		token_provider = function(callback)
			cadence_calls = cadence_calls + 1
			cadence_mint = callback
		end,
	})))
	assert_true(cadence:identify("user-example"))
	assert_true(cadence:track("cadence_event"))
	assert_equal(cadence:flush(), false, "the first flush starts the mint")
	cadence_mint("token-cadence", math.floor(socket.now * 1000) + 300000, nil)
	cadence_mint = nil

	next_status = 500
	assert_equal(cadence:flush(), false)
	assert_equal(#requests, 1, "the batch went out and failed")
	assert_true(cadence.in_flight_batch ~= nil, "and is retained")

	-- Past the token's life, then pin OUR window well beyond the cadence.
	socket.now = socket.now + 600 -- expire the token while the retained event is eligible
	cadence.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000
	assert_true(cadence:publish_deferred(), "a window far longer than the interval")
	assert_equal(cadence:publish_server_deferred(), false, "and it is ours")

	local calls_before_cadence = cadence_calls
	for _ = 1, 3 do
		cadence:update(2)
		-- A real provider settles between ticks; without this the in-flight
		-- flag alone would hide the repetition.
		if cadence_mint ~= nil then
			cadence_mint("token-cadence-again", math.floor(socket.now * 1000) + 3600000, nil)
			cadence_mint = nil
		end
	end
	assert_equal(cadence_calls, calls_before_cadence,
		"cadence ticks inside a live publish window must not mint: the deadline has to be enforced before the token, not after")
	assert_true(cadence:publish_deferred(), "the window is still live throughout")
	cadence:shutdown()
	storage.reset()

	-- ── A token that is stale the moment it arrives ────────────────────────
	--
	-- A numerically valid expires_at already inside token_refresh_lead_seconds
	-- passes the type check, installs, and is then declared stale by the very
	-- next can_publish(). Arming the settlement wake for it makes the next
	-- update() mint again, settle, wake, mint — the HOST's provider called
	-- once per frame for as long as pending work exists.
	--
	-- The token is still installed and still used: refresh_token() returns
	-- true whenever one is present, so the publish rides the old credential
	-- while the refresh runs. Only the wake is withheld.
	reset()
	storage.reset()
	seed_granted_consent()
	local stale_mint = nil
	local stale_calls = 0
	local stale = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback)
			stale_calls = stale_calls + 1
			stale_mint = callback
		end,
	})))
	assert_true(stale:identify("user-example"))
	assert_true(stale:track("stale_token_event"))
	assert_equal(stale:flush(), false, "the flush starts the mint")
	assert_equal(stale_calls, 1)

	-- Inside the 60s default lead, so stale on arrival — and still valid
	-- enough that the type guard has nothing to say about it.
	local born_stale_expiry = math.floor(socket.now * 1000) + 1000
	assert_true(stale:expiry_already_stale(born_stale_expiry), "the premise: stale on arrival")
	stale_mint("token-born-stale", born_stale_expiry, nil)
	assert_equal(stale.token, "token-born-stale", "it is still installed and still usable")

	stale:update(0.1)
	stale:update(0.1)
	stale:update(0.1)
	assert_equal(stale_calls, 1,
		"a token that is stale on arrival must not arm the wake, or the host provider is minted once per frame")

	-- The contract that keeps this from being an over-fix: a token with a
	-- healthy expiry still arms the wake.
	reset()
	storage.reset()
	seed_granted_consent()
	local fresh_mint = nil
	local fresh = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback) fresh_mint = callback end,
	})))
	assert_true(fresh:identify("user-example"))
	assert_true(fresh:track("fresh_token_event"))
	assert_equal(fresh:flush(), false)
	local healthy_expiry = math.floor(socket.now * 1000) + 3600000
	assert_equal(fresh:expiry_already_stale(healthy_expiry), false, "an hour is well outside the lead")
	next_status = 202
	fresh_mint("token-fresh", healthy_expiry, nil)
	fresh:update(0)
	assert_equal(#requests, 1, "a usable token still wakes the queued event that started the mint")
	fresh:shutdown()
	storage.reset()

	-- ── ...but only for the receipts that are actually waiting on it ───────
	--
	-- The consent plane needs the qualification the events plane does not: a
	-- mint in flight means there is no usable token AT ALL, and every publish
	-- needs one — but a historic-anon receipt rides the publishable key and
	-- is not waiting on any mint, so suppressing its wake would strand it for
	-- the flush cadence. Asserted at the predicate rather than driven end to
	-- end: this is a statement about WHICH receipt blocks, and the dual
	-- credential configuration is the only place the two answers differ.
	reset()
	storage.reset()
	local dual = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		app_url = "http://localhost:9090", remote_config_enabled = true,
		publishable_key = "sp_ingest_publishable_key",
		token_provider = function(callback) callback("token-dual", nil, nil) end,
	})))
	local function receipt(key, actor)
		return {
			idempotency_key = key,
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = actor,
			kind = "anon",
			decided_at = "2026-07-02T00:00:00.000Z",
			categories = { analytics = true },
			anonymous_id = actor,
		}
	end
	local historic = receipt("historic-anon-key", "anon-from-a-previous-launch")
	local current = receipt("current-anon-key", dual.anonymous_id)
	assert_equal(dual:receipt_dispatch_needs_token(historic), false,
		"a historic-anon receipt rides the publishable key and waits on no mint")
	assert_true(dual:receipt_dispatch_needs_token(current),
		"a receipt keyed to THIS session's anon rides the minted token")

	dual.consent_retry_after_ms = math.floor(socket.now * 1000) - 1000
	dual.token_request_in_flight = true
	dual.consent_outbox = { historic }
	assert_true(dual:consent_retry_due(),
		"a mint in flight must not silence a receipt the publishable key can carry")
	dual.consent_outbox = { current }
	assert_equal(dual:consent_retry_due(), false,
		"but the receipt that IS waiting on that mint has nothing to wake for")
	dual.token_request_in_flight = false
	dual.consent_outbox = {}
	storage.reset()

	-- ── A failed mint must not pace a receipt that was not waiting on it ───
	--
	-- A receipt already ON THE WIRE got its credential before this mint was
	-- even started: its own outcome paces it. Arming a consent window in its
	-- name double-counts the ladder, and if that in-flight request comes back
	-- terminal its receipt is dropped without clearing the window — leaving
	-- the next receipt in the trail blocked by a backoff it never earned.
	reset()
	storage.reset()
	local vouch_mint = nil
	local vouch_calls = 0
	local vouch_held, vouch_restore = hold_http_requests()
	local vouching = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback)
			vouch_calls = vouch_calls + 1
			vouch_mint = callback
		end,
	})))
	assert_true(vouching:identify("user-a"))
	assert_true(vouching:set_consent(true))
	assert_equal(vouch_calls, 1, "a user_verified receipt needs the minted token")
	vouch_mint("token-vouch", math.floor(socket.now * 1000) + 3600000, nil)
	vouch_mint = nil
	vouching:update(0)
	assert_equal(#vouch_held, 1, "the grant receipt is on the wire with its callback held")
	assert_true(vouching.consent_send_in_flight, "so the consent plane is blocked, not waiting")

	-- Event work now needs a fresh token, and that mint fails.
	assert_true(vouching:track("vouch_event"))
	socket.now = socket.now + 7200
	assert_equal(vouching:flush(), false)
	assert_equal(vouch_calls, 2, "the stale token triggered a re-mint")
	assert_true(vouch_mint ~= nil)
	vouch_mint(nil, nil, "provider exploded")

	assert_true(vouching:publish_deferred(),
		"the events plane WAS waiting on that mint, so it is paced")
	assert_equal(vouching:consent_send_deferred(), false,
		"the receipt already on the wire was not, so it must not inherit a window")
	vouch_restore()
	storage.reset()

	-- ── An explicit caller's bypass, carried across an asynchronous mint ───
	--
	-- flush() outranks our own backoff but cannot outrank a token it does not
	-- have yet: with an async provider the caller's attempt ends inside
	-- can_publish(), and what eventually publishes is the AUTOMATIC flush the
	-- settlement wake drives — refused by the very window the caller was
	-- entitled to bypass.
	reset()
	storage.reset()
	seed_granted_consent()
	local bypass_mint = nil
	local bypass = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		token_provider = function(callback) bypass_mint = callback end,
	})))
	assert_true(bypass:identify("user-example"))
	assert_true(bypass:track("bypass_event"))
	assert_equal(bypass:flush(), false, "the first flush only starts the mint")
	bypass_mint("token-bypass-1", math.floor(socket.now * 1000) + 1000, nil)
	bypass_mint = nil

	next_status = 500
	assert_equal(bypass:flush(), false)
	assert_equal(#requests, 1, "the batch went out and failed")
	assert_true(bypass.in_flight_batch ~= nil, "and is retained")

	-- Past the token's expiry, then pin OUR OWN window at a minute so the
	-- assertion below is about the bypass rather than about backoff jitter.
	socket.now = socket.now + 120
	bypass.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000
	assert_true(bypass:publish_deferred(), "our own window is live")
	assert_equal(bypass:publish_server_deferred(), false, "and it is ours, not the server's")

	next_status = 202
	assert_equal(bypass:flush(), false, "the explicit attempt ends at the mint")
	assert_equal(#requests, 1, "nothing published yet")
	assert_true(bypass_mint ~= nil, "the explicit flush asked for a token")

	bypass_mint("token-bypass-2", nil, nil)
	assert_true(bypass:publish_deferred(), "the caller's window is still live when the token lands")
	bypass:update(0)
	assert_equal(#requests, 2,
		"the caller's bypass must survive the mint, or the retry they asked for waits out a 60s window")
	bypass:shutdown()
	storage.reset()

	-- ── ...and when the CONSENT preflight is what starts the mint ──────────
	--
	-- flush() dispatches the outbox before it publishes, so a token-vouched
	-- grant can start the mint and the ordering gate then returns — above and
	-- before either events-side bypass hook. The caller's explicit intent has
	-- to survive that return path too, or the continuation hands off the grant
	-- and then refuses the retained batch against the caller's own window.
	reset()
	storage.reset()
	seed_granted_consent()
	assert_true(storage.save_consent_outbox(identity_scope, { {
		idempotency_key = "preflight-grant-key",
		workspace_id = "workspace-example",
		app_id = "app-example",
		environment_id = "develop",
		actor_identifier = "user-a",
		kind = "user_verified",
		decided_at = "2026-07-02T00:00:00.000Z",
		categories = { analytics = true },
		anonymous_id = "anon-preflight",
	} }) ~= false)

	local pre_mint = nil
	local preflight = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback) pre_mint = callback end,
	})))
	assert_equal(#requests, 0, "the verified receipt is PARKED until its actor signs in")
	assert_true(preflight:track("preflight_event"))
	assert_equal(preflight:flush(), false, "the first flush starts the mint")
	pre_mint("token-preflight", math.floor(socket.now * 1000) + 300000, nil)
	pre_mint = nil

	next_status = 500
	assert_equal(preflight:flush(), false)
	assert_equal(#requests, 1, "the batch went out and failed")
	assert_true(preflight.in_flight_batch ~= nil, "and is retained")

	-- Stale the token, then pin the caller-bypassable window at a minute.
	socket.now = socket.now + 600 -- expire the token while the retained event is eligible
	preflight.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000
	assert_equal(preflight:publish_server_deferred(), false, "the window is ours to bypass")

	-- Signing in unparks the grant and invalidates the stale token, so the
	-- receipt's own dispatch is what asks for the next one.
	assert_true(preflight:identify("user-a"))
	assert_true(preflight.token_request_in_flight, "the CONSENT dispatch started the mint")
	assert_equal(#preflight.consent_outbox, 1, "and the grant is still undispatched")

	next_status = 202
	local pre_flushed, pre_reason = preflight:flush()
	assert_equal(pre_flushed, false)
	assert_equal(pre_reason, "consent_receipt_pending",
		"the explicit attempt ends at the ordering gate, above the publish loop")
	assert_equal(#requests, 1, "nothing went out: the mint is still in flight")

	pre_mint("token-preflight-2", math.floor(socket.now * 1000) + 3600000, nil)
	assert_true(preflight:publish_deferred(), "the caller's window is still live")
	preflight:update(0)
	assert_equal(#requests, 3,
		"the grant AND the retained batch go out: an explicit bypass must survive a mint the consent preflight started")
	preflight:shutdown()
	storage.reset()

	-- ── ...and when a CHAINED handoff swallows the continuation ────────────
	--
	-- The settlement wake arms one flush. If a second dispatchable grant is
	-- still pending, that flush returns at the ordering gate, and the consent
	-- callbacks chain the remaining receipt without ever waking the events
	-- plane. The caller's window then silences the only predicates left —
	-- which is the bug: a deadline an owed bypass already overrides must not
	-- suppress the wake that would deliver it.
	reset()
	storage.reset()
	seed_granted_consent()
	local function verified_grant(key, stamp)
		return {
			idempotency_key = key,
			workspace_id = "workspace-example",
			app_id = "app-example",
			environment_id = "develop",
			actor_identifier = "user-a",
			kind = "user_verified",
			decided_at = stamp,
			categories = { analytics = true },
			anonymous_id = "anon-chained",
		}
	end
	assert_true(storage.save_consent_outbox(identity_scope, {
		verified_grant("chained-grant-one", "2026-07-02T00:00:00.000Z"),
		verified_grant("chained-grant-two", "2026-07-03T00:00:00.000Z"),
	}) ~= false)

	local chain_mint = nil
	local chained = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 20,
		token_provider = function(callback) chain_mint = callback end,
	})))
	assert_true(chained:track("chained_event"))
	assert_equal(chained:flush(), false, "the first flush starts the mint")
	chain_mint("token-chained", math.floor(socket.now * 1000) + 300000, nil)
	chain_mint = nil

	next_status = 500
	assert_equal(chained:flush(), false)
	assert_true(chained.in_flight_batch ~= nil, "the batch is retained")
	socket.now = socket.now + 600 -- expire the token while the retained event is eligible
	chained.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000
	assert_equal(chained:publish_server_deferred(), false, "the window is ours to bypass")

	-- Hold every callback from here, so the first grant genuinely stays on the
	-- wire and the gate really does stop the continuation.
	local chain_held, chain_restore = hold_http_requests()
	assert_true(chained:identify("user-a"))
	assert_true(chained.token_request_in_flight, "the consent dispatch started the mint")

	local chain_flushed, chain_reason = chained:flush()
	assert_equal(chain_flushed, false)
	assert_equal(chain_reason, "consent_receipt_pending", "the explicit attempt ends at the gate")

	chain_mint("token-chained-2", math.floor(socket.now * 1000) + 3600000, nil)
	local before_chain = #requests
	chained:update(0)
	assert_equal(#requests, before_chain + 1, "the settlement flush hands off the FIRST grant only")
	assert_true(chained:grant_receipt_pending_dispatch(), "the second grant still holds the event leg")

	-- The chain delivers the rest with no help from update().
	chain_held[#chain_held](nil, nil, { status = 202, response = "{}" })
	assert_equal(#requests, before_chain + 2, "the callback chained the second grant")
	chain_held[#chain_held](nil, nil, { status = 202, response = "{}" })
	assert_equal(#chained.consent_outbox, 0, "the outbox is drained")
	assert_true(chained:publish_deferred(), "and the caller's window is still live")

	chained:update(0.1)
	assert_equal(#requests, before_chain + 3,
		"the retained batch must still go out: a window the owed bypass overrides cannot silence its own wake")
	chain_restore()
	storage.reset()

	-- ── An owed bypass dies with the mint it was owed through ──────────────
	--
	-- The bypass was recorded against the window live when the caller was
	-- turned away. A backoff armed by a FAILED mint is fresh pacing toward a
	-- provider that just broke, and the caller never overrode that — leaving
	-- the bypass set lets the next cadence flush call itself the continuation
	-- and hit the failing provider on the batching clock.
	reset()
	storage.reset()
	seed_granted_consent()
	local dead_mint = nil
	local dead_calls = 0
	local dead = assert(sdk.new(config({
		flush_interval_seconds = 1,
		batch_size = 20,
		token_provider = function(callback)
			dead_calls = dead_calls + 1
			dead_mint = callback
		end,
	})))
	-- Tracked BEFORE any identify, so the batch is anon-keyed and identify()
	-- below is not refused for stranding user-keyed work.
	assert_true(dead:track("dead_mint_event"))
	assert_equal(dead:flush(), false)
	dead_mint("token-dead", math.floor(socket.now * 1000) + 300000, nil)
	dead_mint = nil

	next_status = 500
	assert_equal(dead:flush(), false)
	assert_true(dead.in_flight_batch ~= nil, "the batch is retained")
	socket.now = socket.now + 600 -- expire the token while the retained event is eligible
	dead.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000

	-- Signing in invalidates the stale token, so the next attempt has no
	-- credential at all and really is stopped by the mint. A token merely PAST
	-- its expiry does not stop it: refresh_token() returns true whenever one is
	-- installed, and the publish rides the old credential.
	assert_true(dead:identify("user-a"))
	assert_equal(dead.token, nil, "the stale token is gone")

	-- The caller's explicit attempt is stopped by a mint...
	assert_equal(dead:flush(), false)
	assert_true(dead.publish_bypass_owed, "the caller is owed a bypass")
	-- ...and that mint fails.
	dead_mint(nil, nil, "provider exploded")
	assert_equal(dead.publish_bypass_owed, false,
		"the bypass dies with the mint it was owed through")

	local dead_before = dead_calls
	for _ = 1, 3 do
		dead:update(2)
		if dead_mint ~= nil then
			dead_mint(nil, nil, "provider exploded again")
			dead_mint = nil
		end
	end
	assert_equal(dead_calls, dead_before,
		"a stale bypass must not let cadence ticks skip the backoff armed by the failed mint")
	dead:shutdown()
	storage.reset()

	-- ── The full-queue trigger must NOT learn about the owed bypass ────────
	--
	-- Pinning a deliberate asymmetry, because making these two symmetric is
	-- the obvious tidy-up and it is a regression. An owed bypass is set
	-- precisely WHILE a mint is in flight, so a full-queue trigger that
	-- honoured it would fire every frame until the mint settles — the spin
	-- the gate exists to stop. The retry clock can honour it safely only
	-- because it suppresses itself on token_request_in_flight.
	reset()
	storage.reset()
	seed_granted_consent()
	local asym_mint = nil
	local asym = assert(sdk.new(config({
		flush_interval_seconds = 9999,
		batch_size = 2,
		token_provider = function(callback) asym_mint = callback end,
	})))
	assert_true(asym:track("asym_first"))
	assert_equal(asym:flush(), false)
	asym_mint("token-asym", math.floor(socket.now * 1000) + 300000, nil)
	asym_mint = nil

	next_status = 500
	assert_equal(asym:flush(), false)
	assert_true(asym.in_flight_batch ~= nil, "a retained batch holds the pipeline")
	socket.now = socket.now + 600 -- expire the token while the retained event is eligible
	asym.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000

	-- A full queue behind it, and a caller stopped by a mint.
	assert_true(asym:track("asym_queued_one"))
	assert_true(asym:track("asym_queued_two"))
	assert_true(asym:identify("user-a"))
	assert_equal(asym:flush(), false)
	assert_true(asym.publish_bypass_owed, "the caller is owed a bypass")
	assert_true(asym.token_request_in_flight, "and the mint that stopped them is still in flight")

	asym:update(0.1)
	asym:update(0.1)
	asym:update(0.1)
	assert_true(asym.flush_elapsed_seconds > 0.29,
		"the full-queue trigger must stay on the bare window: honouring the owed bypass here spins every frame until the mint settles")
	asym:shutdown()
	storage.reset()

	-- ── Retry-After: 0 through a bypassed window, and its bound ────────────
	reset()
	storage.reset()
	seed_granted_consent()
	local zero = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	assert_true(zero:track("zero_event"))
	next_status = 500
	assert_equal(zero:flush(), false)
	assert_true(zero.in_flight_batch ~= nil, "the batch is retained")
	zero.publish_retry_after_ms = math.floor(socket.now * 1000) + 60000
	assert_true(zero:publish_deferred(), "our own window is live")
	assert_equal(zero:publish_server_deferred(), false, "and it is ours")

	-- The explicit flush bypasses that window, and the server says "retry now".
	next_status = 503
	next_response_headers = { ["retry-after"] = "0" }
	assert_equal(zero:flush(), false)
	next_response_headers = nil
	assert_equal(#requests, 2, "the bypassing attempt went out")
	assert_equal(zero:publish_deferred(), false,
		"a superseded client window must not outlive the server's own 'retry now'")
	assert_equal(zero.flush_elapsed_seconds, zero.config.flush_interval_seconds,
		"and the next tick is armed to answer it")

	-- The second zero for the same batch is where "retry now" stops being
	-- free: honouring it again costs a request per frame.
	next_status = 503
	next_response_headers = { ["retry-after"] = "0" }
	zero:update(0)
	next_response_headers = nil
	assert_equal(#requests, 3, "the immediate retry really goes out")
	assert_true(zero:publish_deferred(),
		"a SECOND zero for the same batch paces on the backoff instead")
	zero:update(0.1)
	zero:update(0.1)
	assert_equal(#requests, 3, "and that window holds the rest")
	zero:shutdown()
	storage.reset()

	-- The same bound one plane over, on the consent outbox.
	reset()
	storage.reset()
	local czero = assert(sdk.new(config_mode_a({ flush_interval_seconds = 9999 })))
	next_status = 503
	next_response_headers = { ["retry-after"] = "0" }
	assert_true(czero:set_consent(true))
	assert_equal(#requests, 1, "the grant went out and was told to retry now")
	assert_equal(czero:consent_send_deferred(), false,
		"no window: the server asked for an immediate retry")
	czero:update(0)
	next_response_headers = nil
	assert_equal(#requests, 2, "and the next tick answers it")
	assert_true(czero:consent_send_deferred(),
		"a SECOND zero for the same receipt paces on the consent backoff")
	czero:shutdown()
	storage.reset()
end)()

-- SUPERSEDING AN UNREADABLE TRAIL IS RECORDED, AND THE WITNESS IS ITS OWN
-- FIELD. An explicit act by the subject performed NOW supersedes a state we
-- could not read; a default, an inference and a silent restart never do. The
-- boot belt is not an exception -- what supersedes there is a RECEIPT, an
-- explicit act of the subject that we can READ -- but it was performed EARLIER,
-- and a consent record that cannot tell a fresh choice from an inference over
-- old evidence carries no provenance at the one moment it most needs some.
--
-- Leading `;`: the statement above ends in `end)()` and Lua would otherwise
-- read the `(` opening this block as its argument list.
;(function()
	local function identity_path(stores)
		for path in pairs(stores) do
			if path:sub(-9) == "-identity" then return path end
		end
	end
	local function outbox_path(stores)
		for path in pairs(stores) do
			if path:sub(-15) == "-consent-outbox" then return path end
		end
	end
	local function receipt(key, at, analytics, anon)
		return {
			idempotency_key = key,
			workspace_id = "workspace-example", app_id = "app-example",
			environment_id = "develop", actor_identifier = anon,
			kind = "anon", decided_at = at,
			categories = { analytics = analytics }, anonymous_id = anon,
		}
	end

	-- Seed a granted record over a CORRUPTED outbox, so any client constructed
	-- after this boots with a genuine imposition. Poking the flag by hand is a
	-- fixture that lies: the predicate consults the SHARED resolution, and a
	-- forced flag with a healthy trail is a state the product cannot be in.
	local function seed_unreadable(anon)
		assert_true(storage.save(identity_scope, {
			anonymous_id = anon,
			consent_analytics = "granted",
			-- STAMPED AT THE EPOCH, because the harness clock returns 1970
			-- dates: a 2026 seed is in the FUTURE relative to anything the
			-- client will write, so the stale-marker guard would retire a
			-- freshly written denial marker as older than the record. The
			-- fixture has to live in the same time as the code it drives.
			consent_decided_at = "1970-01-01T00:00:00Z",
		}))
		assert_true(storage.save_consent_outbox(identity_scope,
			{ receipt(anon .. "-seed", "1970-01-01T00:00:00Z", true, anon) }) ~= false)
	end

	-- A. THE SUBJECT ACTS NOW -> witness "decision", stamped with the ACT.
	reset(); storage.reset()
	local stores, restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-supersede",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope,
		{ receipt("sup-seed", "2026-07-01T00:00:00.000Z", true, "anon-supersede") }) ~= false)
	local opath = outbox_path(stores)
	stores[opath] = "garbage"
	storage.reset()
	local client = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-supersede", flush_interval_seconds = 9999 })))
	assert_true(client.consent_unreadable_imposed,
		"the fixture must REACH its subject: an unreadable trail imposes")
	local ipath = identity_path(stores)
	assert_equal(stores[ipath].consent_superseded_unreadable_by, nil,
		"nothing is recorded while the imposition merely STANDS -- it superseded nothing")
	assert_true(client:set_consent(false))
	assert_equal(stores[ipath].consent_superseded_unreadable_by, "decision",
		"an act performed NOW is witnessed as a decision")
	assert_equal(stores[ipath].consent_superseded_unreadable_at,
		client.consent_decided_at)
	assert_true(stores[ipath].consent_superseded_unreadable_at
		~= "2026-07-01T00:00:00.000Z",
		"and is stamped with the ACT, never with the record it replaced")

	-- B. THE FACT SURVIVES THE RESTART IT DESCRIBES, and an unrelated rewrite.
	local first_at = stores[ipath].consent_superseded_unreadable_at
	stores[opath] = nil
	reset(); storage.reset()
	local relaunch = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-supersede", flush_interval_seconds = 9999 })))
	assert_equal(relaunch.consent_unreadable_imposed, false,
		"the trail is gone, so this boot imposes nothing -- any fact below is READ BACK")
	assert_equal(relaunch.consent_superseded_unreadable_by, "decision",
		"the witness came off the record, not off this boot")
	assert_true(relaunch:set_consent(true))
	assert_equal(stores[ipath].consent_superseded_unreadable_at, first_at,
		"a later write re-emits the ORIGINAL supersession rather than restamping it")
	assert_equal(stores[ipath].consent_superseded_unreadable_by, "decision")
	assert_equal(stores[ipath].consent_analytics, "granted",
		"and the later write really landed -- otherwise the line above proves nothing")
	restore(); storage.reset()

	-- C. THE BELT READS AN EARLIER ACT -> witness "receipt", never "decision".
	--    The imposition comes from an unreadable MARKER so the outbox stays
	--    readable and the belt has a receipt to find.
	reset(); storage.reset()
	local bstores, brestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-belt-sup",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope,
		{ receipt("belt-sup", "2026-07-02T00:00:00.000Z", false, "anon-belt-sup") }) ~= false)
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", anonymous_id = "anon-belt-sup",
		decided_at = "2026-07-02T00:00:00.000Z", decision_seq = 1,
	}))
	for path in pairs(bstores) do
		if path:sub(-15) == "-consent-denial" then bstores[path] = "garbage" end
	end
	storage.reset()
	local belt = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-belt-sup", flush_interval_seconds = 9999 })))
	local bpath = identity_path(bstores)
	assert_equal(bstores[bpath].consent_superseded_unreadable_by, "receipt",
		"an act read from durable evidence is NOT an act performed now")
	assert_equal(bstores[bpath].consent_superseded_unreadable_at,
		"2026-07-02T00:00:00.000Z",
		"stamped with the receipt's own decision, not with this boot")
	brestore(); storage.reset()

	-- D. NO IMPOSITION, NO FACT -- shown reaching its subject.
	reset(); storage.reset()
	local pstores, prestore = install_stub_sys_storage()
	local plain = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-plain", flush_interval_seconds = 9999 })))
	assert_true(plain:set_consent(false))
	local ppath = identity_path(pstores)
	assert_equal(pstores[ppath].consent_analytics, "denied",
		"the write REALLY happened -- otherwise the two absences below prove nothing")
	assert_equal(pstores[ppath].consent_superseded_unreadable_by, nil)
	assert_equal(pstores[ppath].consent_superseded_unreadable_at, nil)
	prestore(); storage.reset()

	-- E. THE WITNESS IS A CLOSED SET OF TWO. An unlisted one is not adopted and
	--    not re-persisted: one damaged file must not become a permanent claim
	--    about provenance. An exclusion list would fail open on the third
	--    witness somebody invents; this enumerates what is ACCEPTED.
	reset(); storage.reset()
	local cstores, crestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-closed",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
		consent_superseded_unreadable_at = "2026-07-09T00:00:00.000Z",
		consent_superseded_unreadable_by = "guessed",
	}))
	storage.reset()
	local closed = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-closed", flush_interval_seconds = 9999 })))
	assert_equal(closed.consent_superseded_unreadable_by, nil,
		"an unlisted witness is not adopted")
	assert_equal(closed.consent_superseded_unreadable_at, nil,
		"and neither is its timestamp -- the pair travels together or not at all")
	assert_true(closed:set_consent(false))
	local cpath = identity_path(cstores)
	assert_equal(cstores[cpath].consent_analytics, "denied",
		"the rewrite REALLY happened, so the absence below is a decision not a no-op")
	assert_equal(cstores[cpath].consent_superseded_unreadable_by, nil,
		"and the unlisted witness is not written back")
	crestore(); storage.reset()

	-- F. THE BELT WITHOUT AN IMPOSITION STAMPS NOTHING. This block is reached by
	--    two roads and only one of them supersedes anything: an unreadable trail
	--    imposed a denial, or the marker and outbox both loaded cleanly and the
	--    belt is merely correcting a stale readable grant. Recording the second
	--    as a supersession would log an event that did not happen -- and would
	--    overwrite genuine earlier provenance with a fresher, false one.
	reset(); storage.reset()
	local nstores, nrestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-no-imposition",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
		consent_superseded_unreadable_at = "2026-06-01T00:00:00.000Z",
		consent_superseded_unreadable_by = "decision",
	}))
	assert_true(storage.save_consent_outbox(identity_scope,
		{ receipt("no-imp-denial", "2026-07-02T00:00:00.000Z", false,
			"anon-no-imposition") }) ~= false)
	storage.reset()
	local nobelt = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-no-imposition", flush_interval_seconds = 9999 })))
	assert_equal(nobelt.consent_unreadable_imposed, false,
		"the fixture must REACH its subject the other way: nothing was unreadable")
	local npath = identity_path(nstores)
	assert_equal(nstores[npath].consent_analytics, "denied",
		"and the belt REALLY ran -- the newer denial receipt converged the record")
	assert_equal(nstores[npath].consent_superseded_unreadable_by, "decision",
		"the earlier genuine provenance survives; the belt did not overwrite it")
	assert_equal(nstores[npath].consent_superseded_unreadable_at,
		"2026-06-01T00:00:00.000Z",
		"and its timestamp is the ORIGINAL one, not this receipt's")
	nrestore(); storage.reset()

	-- G. PROVENANCE DOES NOT CROSS ACTORS. A configured anonymous_id replacing a
	--    different valid persisted actor makes this boot ignore that actor's
	--    consent; adopting its supersession anyway would carry the OLD subject's
	--    witness under the NEW anon on the next identity write and keep it under
	--    every later decision. The record would say this actor superseded
	--    evidence it never had.
	reset(); storage.reset()
	local ostores, orestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-previous-subject",
		consent_analytics = "granted",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
		consent_superseded_unreadable_at = "2026-06-01T00:00:00.000Z",
		consent_superseded_unreadable_by = "decision",
	}))
	storage.reset()
	local override = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-new-subject", flush_interval_seconds = 9999 })))
	assert_equal(override.consent_superseded_unreadable_by, nil,
		"the new subject does not inherit the previous one's provenance")
	assert_equal(override.consent_state, "unknown",
		"the fixture REALLY overrode: the old actor's consent is ignored too")
	assert_true(override:set_consent(false))
	local opath = identity_path(ostores)
	assert_equal(ostores[opath].anonymous_id, "anon-new-subject",
		"the record is the NEW actor's -- otherwise the absence below proves nothing")
	assert_equal(ostores[opath].consent_analytics, "denied",
		"and its own decision landed")
	assert_equal(ostores[opath].consent_superseded_unreadable_by, nil,
		"carrying no witness from the subject it replaced")
	assert_equal(ostores[opath].consent_superseded_unreadable_at, nil)
	orestore(); storage.reset()

	-- H. AN UNREADABLE OUTBOX UNDER A NON-GRANTED RESTORE IS THE SECOND
	--    unreadable state this decision ends, and the fail-closed imposition
	--    never covers it: that arm fires only on a restored GRANT. The trail is
	--    just as unreadable, and set_consent replaces it just as squarely.
	reset(); storage.reset()
	local dstores, drestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-denied-unreadable",
		consent_analytics = "denied",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope,
		{ receipt("den-seed", "2026-07-01T00:00:00.000Z", false,
			"anon-denied-unreadable") }) ~= false)
	local dopath = outbox_path(dstores)
	dstores[dopath] = "garbage"
	storage.reset()
	local denied = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-denied-unreadable", flush_interval_seconds = 9999 })))
	assert_equal(denied.consent_unreadable_imposed, false,
		"the imposition arm does NOT fire here -- that is the whole point")
	assert_equal(denied.consent_outbox_unreadable, true,
		"but the trail IS unreadable, which is the state under test")
	assert_true(denied:set_consent(true))
	local dpath = identity_path(dstores)
	assert_equal(dpath ~= nil, true)
	assert_equal(dstores[dpath].consent_superseded_unreadable_by, "decision",
		"an explicit act over an unreadable trail is recorded whichever flag carried it")
	assert_equal(dstores[dpath].consent_analytics, "granted",
		"and the decision itself really landed")
	drestore(); storage.reset()

	-- I. A SIBLING CLIENT MUST NOT ROLL PROVENANCE BACK. The record is shared
	--    and every identity write is whole-record, so a client constructed
	--    BEFORE a supersession holds nil for these fields and would erase them
	--    on any later unrelated write of its own.
	reset(); storage.reset()
	local sstores, srestore = install_stub_sys_storage()
	seed_unreadable("anon-shared")
	sstores[outbox_path(sstores)] = "garbage"
	storage.reset()
	local initial_identity = storage.load(identity_scope)
	local first = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-shared", flush_interval_seconds = 9999 })))
	local spath = identity_path(sstores)
	assert_true(first.consent_unreadable_imposed,
		"the imposition is REAL, not poked -- the fixture must reach its subject")
	assert_true(first:set_consent(false))
	local stamped = sstores[spath].consent_superseded_unreadable_at
	assert_equal(sstores[spath].consent_superseded_unreadable_by, "decision",
		"the first client recorded the supersession")
	assert_true(type(stamped) == "string" and stamped ~= "")
	local external_identity = storage.load(identity_scope)
	first:finish_teardown(); storage.reset()
	assert_true(storage.save(identity_scope, initial_identity))
	sstores[outbox_path(sstores)] = "garbage"
	local second = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-shared", flush_interval_seconds = 9999 })))
	-- A stale client predates another process writing the captured record.
	assert_equal(second.consent_superseded_unreadable_by, nil,
		"the sibling never saw it -- which is the hazard, not a bug in the fixture")
	assert_true(storage.save(identity_scope, external_identity))
	second.experiments_client_id = "exp-subject-forcing-a-write"
	assert_true(second:persist_identity(),
		"an unrelated whole-record write from the stale sibling")
	assert_equal(sstores[spath].experiments_client_id, "exp-subject-forcing-a-write",
		"the sibling's write REALLY landed -- otherwise the line below proves nothing")
	assert_equal(sstores[spath].consent_superseded_unreadable_by, "decision",
		"and it did not roll the provenance back")
	assert_equal(sstores[spath].consent_superseded_unreadable_at, stamped,
		"nor rewind its stamp")
	srestore(); storage.reset()

	-- J. SAME-SECOND ORDERING. Freeze the old wire stamp to make two
	--    supersessions compare equal by timestamp. The distinguishing
	--    shape is NOT a sibling holding nil --
	--    a strict `>` merges that correctly too, which is why an earlier version
	--    of this case could not kill the mutant. It is a sibling holding the
	--    FIRST supersession while the record has moved to the SECOND, same
	--    stamp, higher seq: `durable > record` is then FALSE and the sibling
	--    writes the OLDER witness back. Ordered on the decision PAIR, as consent
	--    already is. The clock is FROZEN so the same second is a fact of the
	--    fixture rather than a race the test usually wins.
	reset(); storage.reset()
	local jstores, jrestore = install_stub_sys_storage()
	local j_clock = require "shardpilot.clock"
	local j_real_iso = j_clock.iso_utc
	local j_frozen = j_real_iso()
	j_clock.iso_utc = function() return j_frozen end
	seed_unreadable("anon-sameseq")
	jstores[outbox_path(jstores)] = "garbage"
	storage.reset()
	local ja = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-sameseq", flush_interval_seconds = 9999 })))
	local jpath = identity_path(jstores)
	assert_true(ja.consent_unreadable_imposed, "a REAL imposition, not a poked flag")
	assert_true(ja:set_consent(false))
	local first_seq = jstores[jpath].consent_superseded_unreadable_seq
	local first_at = jstores[jpath].consent_superseded_unreadable_at
	local first_identity = storage.load(identity_scope)
	-- A SECOND supersession, same frozen second, strictly higher seq.
	local ja_op = outbox_path(jstores)
	if ja_op then jstores[ja_op] = "garbage" end
	require("shardpilot.storage").reset() -- clear shadows while this producer stays live
	ja.consent_unreadable_imposed = true
	ja.consent_restored_state = "granted"
	assert_true(ja:set_consent(true))
	local second_seq = jstores[jpath].consent_superseded_unreadable_seq
	assert_equal(jstores[jpath].consent_superseded_unreadable_at, first_at,
		"same second: the stamps are EQUAL, so only the seq can order them")
	assert_true(second_seq > first_seq,
		"and the fixture REACHES its subject -- the second outranks by seq alone")
	local external_identity = storage.load(identity_scope)
	ja:finish_teardown(); storage.reset()
	assert_true(storage.save(identity_scope, first_identity))
	local jb = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-sameseq", flush_interval_seconds = 9999 })))
	assert_equal(jb.consent_superseded_unreadable_seq, first_seq,
		"the sibling holds the FIRST supersession -- not nil, which is the case a strict compare handles")
	assert_true(storage.save(identity_scope, external_identity))
	-- The stale client writes after another process's newer same-second pair.
	jb.experiments_client_id = "exp-sameseq"
	assert_true(jb:persist_identity())
	assert_equal(jstores[jpath].experiments_client_id, "exp-sameseq",
		"the sibling's write really landed")
	assert_equal(jstores[jpath].consent_superseded_unreadable_seq, second_seq,
		"and the NEWER supersession survived a same-second comparison")
	j_clock.iso_utc = j_real_iso
	jrestore(); storage.reset()

	-- K. THE DENIAL MARKER CARRIES THE PROVENANCE, because the failure it exists
	--    to survive is exactly the one that would lose it: a superseding DENIAL
	--    whose identity save fails, then a process exit. The retained receipt
	--    cannot reconstruct it -- the belt runs only against a granted restore.
	reset(); storage.reset()
	local kstores, krestore = install_stub_sys_storage()
	seed_unreadable("anon-marker-prov")
	kstores[outbox_path(kstores)] = "garbage"
	storage.reset()
	local kc = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-prov", flush_interval_seconds = 9999 })))
	assert_true(kc.consent_unreadable_imposed, "a REAL imposition, not a poked flag")
	local real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then return false end
		return real_save(path, record)
	end
	local kok, kerr, warning = kc:set_consent(false)
	sys.save = real_save
	assert_equal(kok, true, "the identity write failed, which is the path under test")
	assert_equal(warning, "consent_persist_failed")
	local mpath = nil
	for path in pairs(kstores) do
		if path:sub(-15) == "-consent-denial" then mpath = path end
	end
	assert_true(mpath ~= nil, "the write-ahead marker landed")
	assert_equal(kstores[mpath].superseded_unreadable_by, "decision",
		"and it carries the provenance the record never got to hold")
	-- Simulated exit + relaunch: the marker is imposed and the fact comes back.
	reset(); storage.reset()
	local relaunched = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-prov", flush_interval_seconds = 9999 })))
	assert_equal(relaunched.consent_state, "denied",
		"the marker really imposed -- otherwise the line below proves nothing")
	assert_equal(relaunched.consent_superseded_unreadable_by, "decision",
		"and the supersession survived the storage failure it was written for")
	krestore(); storage.reset()

	-- L. THE MARKER IS BUILT BEFORE THE RECORD MERGE RUNS, so it must merge the
	--    durable pair itself. A sibling holding OLDER provenance that makes a
	--    denial whose identity save fails would otherwise put its stale pair in
	--    the marker, and the next boot would impose it over the newer one.
	reset(); storage.reset()
	-- Observe both siblings at one instant; decision ordering uses their sequences.
	local l_clock = socket.gettime
	socket.gettime = function() return socket.now end
	local lstores, lrestore = install_stub_sys_storage()
	seed_unreadable("anon-marker-merge")
	lstores[outbox_path(lstores)] = "garbage"
	storage.reset()
	local initial_identity = storage.load(identity_scope)
	local la = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-merge", flush_interval_seconds = 9999 })))
	assert_true(la.consent_unreadable_imposed, "a REAL imposition, not a poked flag")
	assert_true(la:set_consent(false))
	local lpath = identity_path(lstores)
	local newer_at = lstores[lpath].consent_superseded_unreadable_at
	local newer_seq = lstores[lpath].consent_superseded_unreadable_seq
	local external_identity = storage.load(identity_scope)
	la:finish_teardown(); storage.reset()
	assert_true(storage.save(identity_scope, initial_identity))
	lstores[outbox_path(lstores)] = "garbage"
	local lb = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-merge", flush_interval_seconds = 9999 })))
	assert_equal(lb.consent_superseded_unreadable_by, nil,
		"the sibling holds NOTHING -- which is what makes its marker stale")
	assert_true(storage.save(identity_scope, external_identity))
	local l_real_save = sys.save
	sys.save = function(path, record)
		if path:sub(-9) == "-identity" then return false end
		return l_real_save(path, record)
	end
	local lok, _, lwarning = lb:set_consent(false)
	sys.save = l_real_save
	assert_equal(lok, true, "the denial applied")
	assert_equal(lwarning, "consent_persist_failed", "the identity save failed, which is the path under test")
	local lmpath = nil
	for path in pairs(lstores) do
		if path:sub(-15) == "-consent-denial" then lmpath = path end
	end
	assert_true(lmpath ~= nil, "the sibling's marker landed")
	assert_equal(lstores[lmpath].superseded_unreadable_at, newer_at,
		"and it carries the NEWER durable provenance, not the sibling's absence")
	assert_equal(lstores[lmpath].superseded_unreadable_seq, newer_seq)
	lrestore(); storage.reset()
	socket.gettime = l_clock

	-- M. AN UNREADABLE DENIAL MARKER UNDER A NON-GRANTED RESTORE is the THIRD
	--    member of the unreadable set. The fail-closed imposition is armed only
	--    for a restored GRANT, so this state had no flag at all and an explicit
	--    decision that replaced the unreadable marker recorded nothing.
	reset(); storage.reset()
	local mstores, mrestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-marker-unreadable",
		consent_analytics = "denied",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", anonymous_id = "anon-marker-unreadable",
		decided_at = "2026-07-01T00:00:00.000Z", decision_seq = 1,
	}))
	for path in pairs(mstores) do
		if path:sub(-15) == "-consent-denial" then mstores[path] = "garbage" end
	end
	storage.reset()
	local mc = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-unreadable", flush_interval_seconds = 9999 })))
	assert_equal(mc.consent_unreadable_imposed, false,
		"the granted-only imposition does NOT arm here -- that is the gap")
	assert_equal(mc.consent_marker_unreadable, true,
		"but the marker IS unreadable, which is the state under test")
	assert_true(mc:set_consent(true))
	local mpath2 = identity_path(mstores)
	assert_equal(mstores[mpath2].consent_superseded_unreadable_by, "decision",
		"an explicit act over an unreadable MARKER is recorded too")
	assert_equal(mstores[mpath2].consent_analytics, "granted",
		"and the decision itself landed")
	mrestore(); storage.reset()

	-- N. An ordinary decision after ownership handoff must keep the original
	-- provenance pair. Start denied so the unreadable-outbox control is explicit.
	reset(); storage.reset()
	local nstores2, nrestore2 = install_stub_sys_storage()
	local n_clock = require "shardpilot.clock"
	local n_real_iso = n_clock.iso_utc
	local n_frozen = n_real_iso()
	n_clock.iso_utc = function() return n_frozen end
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-shared-hold",
		consent_analytics = "denied",
		consent_decided_at = "2026-07-01T00:00:00.000Z",
	}))
	assert_true(storage.save_consent_outbox(identity_scope,
		{ receipt("hold-seed", "2026-07-01T00:00:00.000Z", false,
			"anon-shared-hold") }) ~= false)
	local hopath = outbox_path(nstores2)
	nstores2[hopath] = "garbage"
	storage.reset()
	local n1 = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-shared-hold", flush_interval_seconds = 9999 })))
	assert_equal(n1.consent_unreadable_imposed, false,
		"the imposition must NOT be armed, or the predicate short-circuits before the hold")
	assert_equal(n1.consent_outbox_unreadable, true,
		"the owner cached the unreadable trail -- that is the setup")
	assert_true(n1:set_consent(true))
	local npath2 = identity_path(nstores2)
	local true_at = nstores2[npath2].consent_superseded_unreadable_at
	local true_seq = nstores2[npath2].consent_superseded_unreadable_seq
	assert_equal(nstores2[npath2].consent_superseded_unreadable_by, "decision",
		"the first client recorded the real supersession")
	local n2 = assert(sdk.restart(n1, config_mode_a({
		anonymous_id = "anon-shared-hold", flush_interval_seconds = 9999 })))
	-- An ordinary decision after handoff keeps the accurate durable pair.
	assert_true(n2:set_consent(false))
	-- A stale second live client's private nil-provenance assertion was removed:
	-- in-process fan-out is unsupported with one owner per app storage scope.
	assert_equal(nstores2[npath2].consent_analytics, "denied",
		"the second decision really landed -- otherwise the lines below prove nothing")
	assert_equal(nstores2[npath2].consent_superseded_unreadable_seq, true_seq,
		"and it did NOT stamp a second, false supersession over the accurate one")
	assert_equal(nstores2[npath2].consent_superseded_unreadable_at, true_at)
	n_clock.iso_utc = n_real_iso
	nrestore2(); storage.reset()

	-- O. A BACKWARD CLOCK. The seq was added precisely so a clock moving back
	--    could not roll provenance back with it -- and the helper it was wired
	--    to compares STAMPS first, letting the seq break only a TIE. So the
	--    newer act (higher seq, EARLIER stamp) lost, which is the exact case the
	--    seq exists for. Provenance orders by SEQ first; consent still orders by
	--    stamp first, because consent is compared across installs where a
	--    foreign seq means nothing.
	reset(); storage.reset()
	local ostores2, orestore2 = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-backward",
		consent_analytics = "denied",
		consent_decided_at = "1970-01-01T00:00:00Z",
		-- The DURABLE copy: later stamp, LOWER seq. Under a timestamp-first
		-- comparison this looks newer and wins.
		consent_superseded_unreadable_at = "1970-01-01T10:00:00Z",
		consent_superseded_unreadable_by = "receipt",
		consent_superseded_unreadable_seq = 1,
	}))
	storage.reset()
	local ob = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-backward", flush_interval_seconds = 9999 })))
	assert_equal(ob.consent_superseded_unreadable_seq, 1,
		"the durable pair was adopted -- the fixture reaches its subject")
	-- The client now holds a STRICTLY NEWER act whose stamp went BACKWARD.
	ob.consent_superseded_unreadable_at = "1970-01-01T09:00:00Z"
	ob.consent_superseded_unreadable_by = "decision"
	ob.consent_superseded_unreadable_seq = 2
	assert_true(ob:persist_identity())
	local opath2 = identity_path(ostores2)
	assert_equal(ostores2[opath2].consent_superseded_unreadable_seq, 2,
		"the higher SEQ wins even though its stamp is earlier")
	assert_equal(ostores2[opath2].consent_superseded_unreadable_by, "decision")
	assert_equal(ostores2[opath2].consent_superseded_unreadable_at,
		"1970-01-01T09:00:00Z",
		"and the whole pair travels together, not just the seq")
	orestore2(); storage.reset()

	-- P. PROVENANCE DOES NOT CROSS A RUNTIME ROTATION EITHER. The boot path
	--    refuses a previous actor's provenance under a configured override; the
	--    actor also changes at RUNTIME through set_anonymous_id, and that path
	--    bypassed the boot gate entirely.
	reset(); storage.reset()
	local pstores, prestore = install_stub_sys_storage()
	seed_unreadable("anon-rot-a")
	pstores[outbox_path(pstores)] = "garbage"
	storage.reset()
	local pc = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-rot-a", flush_interval_seconds = 9999 })))
	assert_true(pc.consent_unreadable_imposed, "a real imposition")
	assert_true(pc:set_consent(false))
	local ppath = identity_path(pstores)
	assert_equal(pstores[ppath].consent_superseded_unreadable_by, "decision",
		"actor A recorded a supersession")
	assert_true(pc:set_anonymous_id("anon-rot-b"))
	assert_equal(pstores[ppath].anonymous_id, "anon-rot-b",
		"the rotation REALLY happened -- otherwise the line below proves nothing")
	assert_equal(pstores[ppath].consent_superseded_unreadable_by, nil,
		"and B carries no provenance from the subject it replaced")
	assert_equal(pstores[ppath].consent_superseded_unreadable_at, nil)
	prestore(); storage.reset()

	-- Q. THE MARKER ARM IS STALE-ABLE TOO. Two clients boot on an unreadable
	--    marker; the first one's successful decision CLEARS it, so the second's
	--    cached flag describes a file that no longer exists. I had written that
	--    this arm "stands alone" because a marker is a per-actor file -- the
	--    file is per-actor, but its STATE is shared.
	reset(); storage.reset()
	local qstores, qrestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-marker-shared",
		consent_analytics = "denied",
		consent_decided_at = "1970-01-01T00:00:00Z",
	}))
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", anonymous_id = "anon-marker-shared",
		decided_at = "1970-01-01T00:00:00Z", decision_seq = 1,
	}))
	for path in pairs(qstores) do
		if path:sub(-15) == "-consent-denial" then qstores[path] = "garbage" end
	end
	storage.reset()
	local initial_identity = storage.load(identity_scope)
	local q1 = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-shared", flush_interval_seconds = 9999 })))
	assert_true(q1:set_consent(true))
	local qpath = identity_path(qstores)
	local q_at = qstores[qpath].consent_superseded_unreadable_at
	assert_equal(qstores[qpath].consent_superseded_unreadable_by, "decision",
		"the first client recorded the real supersession")
	local external_identity = storage.load(identity_scope)
	q1:finish_teardown(); storage.reset()
	assert_true(storage.save(identity_scope, initial_identity))
	for path in pairs(qstores) do
		if path:sub(-15) == "-consent-denial" then qstores[path] = "garbage" end
	end
	local q2 = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-shared", flush_interval_seconds = 9999 })))
	assert_equal(q2.consent_marker_unreadable, true,
		"both clients cached the unreadable marker -- that is the setup")
	-- Another process replaces the unreadable marker and identity after boot.
	assert_true(storage.save(identity_scope, external_identity))
	assert_true(storage.clear_consent_denial_marker(identity_scope))
	assert_true(q2:set_consent(false))
	assert_equal(qstores[qpath].consent_analytics, "denied",
		"the sibling's decision really landed")
	assert_equal(q2.consent_superseded_unreadable_by, nil,
		"but it stamped nothing: the marker it cached was already superseded")
	assert_equal(qstores[qpath].consent_superseded_unreadable_at, q_at,
		"so the accurate provenance stands")
	qrestore(); storage.reset()

	-- Q2. THE MARKER ARM MUST FALL THROUGH, AND ITS VALIDITY TEST IS BOOT'S.
	--     Three defects in one six-line block: a helper called before it was
	--     declared (a runtime crash on a path no test reached), a validity copy
	--     WEAKER than boot's (a marker naming no actor read as healed), and an
	--     arm that ANSWERED for the whole predicate instead of falling through.
	reset(); storage.reset()
	local q2s, q2restore = install_stub_sys_storage()
	seed_unreadable("anon-marker-fallthrough")
	q2s[outbox_path(q2s)] = "garbage"
	-- A marker that is PRESENT and denial-shaped but names NO actor: boot calls
	-- that malformed, so a re-read calling it healed is the weaker copy.
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", decided_at = "1970-01-01T00:00:00Z",
		decision_seq = 1,
	}))
	storage.reset()
	local q2c = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-fallthrough", flush_interval_seconds = 9999 })))
	assert_equal(q2c.consent_marker_unreadable, true,
		"boot rejects an actor-less marker as malformed -- the state under test")
	assert_true(q2c:set_consent(false))
	local q2path = identity_path(q2s)
	assert_equal(q2s[q2path].consent_superseded_unreadable_by, "decision",
		"and the decision over it is recorded, with no crash on the way")
	q2restore(); storage.reset()

	-- Q3. THE MARKER ARM, ISOLATED. Q2 left BOTH the marker and the outbox
	--     unreadable, so the outbox arm carried the predicate and neither
	--     marker-arm mutant could be distinguished. Here the outbox is CLEAN and
	--     the restore is not a grant, so nothing but the marker arm can make the
	--     trail stand -- and the marker is denial-shaped with NO actor, which is
	--     exactly what boot calls malformed and a weaker copy calls healed.
	reset(); storage.reset()
	local q3s, q3restore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-marker-only",
		consent_analytics = "denied",
		consent_decided_at = "1970-01-01T00:00:00Z",
	}))
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", decided_at = "1970-01-01T00:00:00Z",
		decision_seq = 1,
	}))
	storage.reset()
	local q3c = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-marker-only", flush_interval_seconds = 9999 })))
	assert_equal(q3c.consent_marker_unreadable, true,
		"the marker is the ONLY unreadable artefact")
	assert_equal(q3c.consent_unreadable_imposed, false,
		"no imposition -- the restore is not a grant")
	assert_true(q3c.consent_outbox_unreadable ~= true,
		"and the outbox is clean, so no other arm can carry the predicate")
	assert_true(q3c:set_consent(true))
	local q3path = identity_path(q3s)
	assert_equal(q3s[q3path].consent_superseded_unreadable_by, "decision",
		"so the stamp proves the MARKER arm alone made the trail stand")
	q3restore(); storage.reset()

	-- Q4. THE MARKER ARM MUST FALL THROUGH. The marker HEALS between boot and the
	--     decision while the outbox stays unreadable. An arm that answers for the
	--     whole predicate would report no trail standing and skip the stamp.
	reset(); storage.reset()
	local q4s, q4restore = install_stub_sys_storage()
	seed_unreadable("anon-fallthrough")
	q4s[outbox_path(q4s)] = "garbage"
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", decided_at = "1970-01-01T00:00:00Z",
		decision_seq = 1,
	}))
	for path in pairs(q4s) do
		if path:sub(-15) == "-consent-denial" then q4s[path] = "garbage" end
	end
	storage.reset()
	local q4c = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-fallthrough", flush_interval_seconds = 9999 })))
	assert_equal(q4c.consent_marker_unreadable, true, "both reads failed at boot")
	assert_equal(q4c.consent_outbox_unreadable, true)
	-- The MARKER heals; the outbox does not.
	assert_true(storage.save_consent_denial_marker(identity_scope, {
		consent_analytics = "denied", anonymous_id = "anon-fallthrough",
		decided_at = "1970-01-01T00:00:00Z", decision_seq = 1,
	}))
	assert_true(q4c:set_consent(true))
	local q4path = identity_path(q4s)
	assert_equal(q4s[q4path].consent_superseded_unreadable_by, "decision",
		"the healed marker must not answer for the still-unreadable outbox")
	q4restore(); storage.reset()

	-- R. THE SEQ FLOOR MUST COVER THE PROVENANCE IT ADOPTS. A record can carry a
	--    VALID provenance triplet while its consent value is malformed, and then
	--    the decision seq restores as 0 while the provenance seq does not. The
	--    next genuine supersession would mint BELOW the pair it replaces, and the
	--    seq-first merge would put the older provenance straight back over it.
	reset(); storage.reset()
	local rstores, rrestore = install_stub_sys_storage()
	assert_true(storage.save(identity_scope, {
		anonymous_id = "anon-floor",
		consent_analytics = "not-a-consent-value",
		consent_superseded_unreadable_at = "1970-01-01T00:00:05Z",
		consent_superseded_unreadable_by = "receipt",
		consent_superseded_unreadable_seq = 5,
	}))
	assert_true(storage.save_consent_outbox(identity_scope,
		{ receipt("floor-seed", "1970-01-01T00:00:00Z", false, "anon-floor") }) ~= false)
	rstores[outbox_path(rstores)] = "garbage"
	storage.reset()
	local rc = assert(sdk.new(config_mode_a({
		anonymous_id = "anon-floor", flush_interval_seconds = 9999 })))
	assert_equal(rc.consent_superseded_unreadable_seq, 5,
		"the provenance was adopted -- the fixture reaches its subject")
	assert_equal(rc.consent_decision_seq, 0,
		"while the decision seq restored as 0, which is the whole setup")
	assert_equal(rc.consent_outbox_unreadable, true,
		"and the trail is unreadable, so the decision below supersedes")
	assert_true(rc:set_consent(false))
	local rpath = identity_path(rstores)
	assert_true(rstores[rpath].consent_superseded_unreadable_seq > 5,
		"the fresh supersession minted ABOVE the provenance it replaces")
	assert_equal(rstores[rpath].consent_superseded_unreadable_by, "decision",
		"so the merge did not put the older pair back")
	rrestore(); storage.reset()
end)()

-- === Spool overflow: the append must not re-measure the backlog ============
--
-- Wrapped in an immediately-invoked FUNCTION for the same 200-local reason as
-- the block above.
--
-- ⚠ THESE ASSERT A COST, NOT A BEHAVIOUR, and that is the only kind of
-- assertion that can hold this fix. The append path is a pure optimisation:
-- delete it and every behavioural test here still passes, because the
-- whole-record rewrite it falls back to produces the identical record. What
-- changes is how much work an append does, so that is what is pinned --
-- envelopes re-measured per appended envelope, counted exactly rather than
-- timed, so no machine or interpreter can be bought to satisfy it.
--
-- Baseline and bound: 437.6 per append before this, bounded at 1.0.
;(function()
	-- approx_envelope_bytes uses json.encode when a `json` global exists,
	-- which real Defold provides. Counting its calls counts exactly the work
	-- the fix removes.
	local function install_counting_json()
		local saved = rawget(_G, "json")
		local count = 0
		_G.json = {
			encode = function(value)
				count = count + 1
				return "{" .. tostring(#tostring(value)) .. "}"
			end,
		}
		return function() return count end, function() _G.json = saved end
	end

	local function drive_appends(client, n, first_index)
		for i = 1, n do
			client:spool_envelopes({ {
				event_id = string.format("a6-%06d", first_index + i),
				event_name = "overflow_probe",
				event_ts = "2026-08-25T19:00:00.000Z",
				anonymous_id = "anon-a6",
				session_id = "sess-a6",
				session_sequence = i,
				props = { level = i, mode = "campaign" },
			} })
		end
	end

	-- 1. Sustained overflow costs a constant number of estimates per append.
	reset(); storage.reset(); seed_granted_consent()
	local stores, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config({
		flush_interval_seconds = 9999, spool_max_events = 50 })))
	client.consent_state = "granted"
	drive_appends(client, 60, 0)           -- fill past the cap first
	assert_equal(#client.spool_record, 50, "the premise: the spool is at its cap")

	local encodes, restore_json = install_counting_json()
	drive_appends(client, 200, 60)
	local per_append = encodes() / 200
	assert_true(per_append <= 1.0, string.format(
		"an append must not re-measure the backlog -- %.1f estimates per "
		.. "append at a 50-entry cap (bound 1.0; it was the whole backlog)",
		per_append))
	restore_json()
	assert_equal(#client.spool_record, 50, "and the cap still holds")

	-- 2. The id index tracks eviction. Every append at a full spool evicts,
	--    and the index is updated incrementally rather than rebuilt -- so an
	--    evicted id must actually be gone from it, and a surviving one must
	--    still be there. Without this the incremental update could drift
	--    from the record and nothing above would notice.
	local indexed = 0
	for _ in pairs(client.spool_index) do indexed = indexed + 1 end
	assert_equal(indexed, 50, "the index holds exactly the record's ids")
	for i = 1, #client.spool_record do
		assert_true(client.spool_index[client.spool_record[i].event_id] == true,
			"every surviving entry is indexed")
	end
	assert_true(client.spool_index["a6-000001"] == nil,
		"and an evicted entry is not")

	-- 3. A batch that overflows the cap BY ITSELF. Its leading envelopes are
	--    evicted on arrival: admitted, then pushed straight back out. They
	--    must be reported as evictions (the count-cap skip once dropped them
	--    silently) and must NOT be left marked present in the index -- the
	--    adds-before-erases ordering.
	reset(); storage.reset(); seed_granted_consent()
	local burst = assert(sdk.new(config({
		flush_interval_seconds = 9999, spool_max_events = 3 })))
	burst.consent_state = "granted"
	local batch = {}
	for i = 1, 10 do
		batch[i] = { event_id = string.format("burst-%02d", i),
			event_name = "burst", event_ts = "2026-08-25T19:00:00.000Z",
			anonymous_id = "anon-a6", session_id = "sess-a6",
			session_sequence = i, props = {} }
	end
	local captured = burst:spool_envelopes(batch)
	assert_equal(captured, false,
		"a batch larger than the cap cannot claim it captured all of it")
	assert_equal(#burst.spool_record, 3, "the cap holds")
	assert_equal(burst.spool_record[1].event_id, "burst-08", "oldest evicted first")
	assert_equal(burst:snapshot().spool_evicted, 7,
		"and all seven evicted entries are reported, not silently dropped")
	assert_true(burst.spool_index["burst-01"] == nil,
		"an envelope evicted on arrival must not stay marked present")
	assert_true(burst.spool_index["burst-10"] == true, "and a survivor must")

	-- 4. The derived state is never trusted across a wholesale replacement of
	--    the record. A rewrite installs a different table; the append path
	--    must notice and rebuild rather than admit against the old one.
	reset(); storage.reset(); seed_granted_consent()
	local mixed = assert(sdk.new(config({
		flush_interval_seconds = 9999, spool_max_events = 4 })))
	mixed.consent_state = "granted"
	drive_appends(mixed, 2, 0)
	assert_true(mixed:write_spool_record({ mixed.spool_record[1] }),
		"a whole-record rewrite replaces the mirror")
	assert_equal(mixed.spool_state, nil, "and drops the derived state")
	drive_appends(mixed, 2, 100)
	assert_equal(#mixed.spool_record, 3,
		"the append after a rewrite starts from the rewritten record, not the old one")
	assert_equal(mixed.spool_record[1].event_id, "a6-000001")

	-- 5. And a state whose table was swapped WITHOUT the invalidation being
	--    remembered is still not trusted -- the identity check, not the
	--    bookkeeping, is what makes that safe.
	mixed.spool_record = { mixed.spool_record[1] }   -- deliberately no invalidation
	drive_appends(mixed, 1, 200)
	assert_equal(#mixed.spool_record, 2,
		"the identity check rebuilt from the swapped record")

	-- 6. ⚠ A FAILED APPEND MUST LEAVE THE MIRROR DESCRIBING THE FILE.
	--    Admission mutates the record in place, and the write retries used
	--    to shrink that same table -- so a store that stayed unavailable
	--    emptied the mirror while the FILE still held the backlog. The next
	--    append that succeeded then wrote mirror-plus-new over the top and
	--    the persisted backlog was gone.
	reset(); storage.reset(); seed_granted_consent()
	local fstores = {}
	local fail_writes = false
	sys.get_save_file = function(app, name) return app .. "/" .. name end
	sys.save = function(path, record)
		if fail_writes then return false end
		fstores[path] = record
		return true
	end
	sys.load = function(path) return fstores[path] end
	local keeper = assert(sdk.new(config({
		flush_interval_seconds = 9999, spool_max_events = 50 })))
	keeper.consent_state = "granted"
	drive_appends(keeper, 6, 300)
	assert_equal(#keeper.spool_record, 6, "the premise: six envelopes are persisted")
	local persisted = nil
	for path, record in pairs(fstores) do
		if path:sub(-6) == "-spool" then persisted = record end
	end
	assert_equal(#persisted.events, 6, "and the file holds them")

	fail_writes = true
	local ok = keeper:spool_envelopes({ {
		event_id = "a6-during-outage", event_name = "outage",
		event_ts = "2026-08-25T19:00:00.000Z", anonymous_id = "anon-a6",
		session_id = "sess-a6", session_sequence = 1, props = {} } })
	assert_equal(ok, false, "an append that cannot be written reports failure")
	assert_equal(#keeper.spool_record, 6,
		"and the mirror still describes the six envelopes the FILE still holds")
	assert_true(keeper.spool_index["a6-during-outage"] == nil,
		"the envelope that never landed is not marked present")
	assert_equal(#persisted.events, 6, "the file itself is untouched")

	fail_writes = false
	assert_true(keeper:spool_envelopes({ {
		event_id = "a6-after-outage", event_name = "recovered",
		event_ts = "2026-08-25T19:00:00.000Z", anonymous_id = "anon-a6",
		session_id = "sess-a6", session_sequence = 2, props = {} } }),
		"once the store recovers the append lands")
	for path, record in pairs(fstores) do
		if path:sub(-6) == "-spool" then persisted = record end
	end
	assert_equal(#persisted.events, 7,
		"and the six previously persisted envelopes are STILL there, not overwritten")
	assert_equal(persisted.events[1].event_id, "a6-000301",
		"with the oldest still oldest")

	-- 7. ⚠ ONE ENTRY PER ID. The loader salvages every table-shaped entry
	--    with a valid id rather than deduplicating, so a garbled file can
	--    carry the same id twice -- and a boolean id index cannot then have
	--    one copy evicted without wrongly declaring the id gone while
	--    another survives. The record is normalised instead.
	local twin = { event_id = "a6-twin", event_name = "twin",
		event_ts = "2026-08-25T19:00:00.000Z", anonymous_id = "anon-a6",
		session_id = "sess-a6", session_sequence = 1, props = {} }
	local dup_state = storage.spool_state_for({ twin, twin, {
		event_id = "a6-other", event_name = "other",
		event_ts = "2026-08-25T19:00:00.000Z", anonymous_id = "anon-a6",
		session_id = "sess-a6", session_sequence = 2, props = {} } })
	assert_equal(#dup_state.events, 2,
		"a record carrying the same id twice is normalised to one entry")
	assert_equal(dup_state.events[1].event_id, "a6-twin", "keeping the first")
	assert_equal(#dup_state.sizes, 2, "and its size estimates track the entries")
	local dup_admitted = storage.spool_admit(dup_state, { twin }, 50, 262144)
	assert_equal(#dup_admitted, 0, "nothing evicted")
	assert_equal(#dup_state.events, 2,
		"and re-admitting an id the state already holds does not duplicate it")

	sys.get_save_file = nil; sys.save = nil; sys.load = nil
	restore(); storage.reset()
end)()

;(function()
	local function with_scene(overrides, run)
		reset()
		storage.reset()
		seed_granted_consent()
		local stores, restore = install_stub_sys_storage()
		local warnings, saved_print = {}, print
		print = function(message) warnings[#warnings + 1] = tostring(message) end
		local ok, failure = pcall(function()
			local settings = { flush_interval_seconds = 9999, batch_size = 100 }
			for key, value in pairs(overrides or {}) do settings[key] = value end
			local client = assert(sdk.new(config(settings)))
			assert_true(client:identify("user-example"))
			local function publish(total, rejected, options)
				options = options or {}
				for i = 1, total do assert_true(client:track("rejection_fixture_" .. i)) end
				assert_true(client:persist())
				local record = stored_spool_record(stores)
				assert_equal(#record.events, total, "every submitted event was persisted before its verdict")
				local outcomes, ids = {}, {}
				for i, event in ipairs(record.events) do
					ids[i] = event.event_id
					outcomes[i] = { event_id = event.event_id, status = i <= rejected and (options.status or "rejected") or "accepted",
						code = options.code and options.code(i) or "event_too_large", message = "configured size limit exceeded" }
				end
				next_response_body = encode_value({ accepted = (options.status == "accepted" or options.status == "observed") and total or total - rejected,
					rejected = options.status and 0 or rejected,
					duplicates = options.status == "duplicate" and rejected or 0, events = outcomes })
				local before = #requests
				assert_true(client:flush())
				assert_equal(#requests, before + 1, "the fake endpoint received the mixed batch")
				local sent = json_decode(requests[#requests].body).events
				assert_equal(#sent, total)
				for i, event in ipairs(sent) do assert_equal(event.event_id, ids[i]) end
				return ids
			end
			run(client, warnings, publish, settings)
		end)
		print = saved_print
		restore()
		storage.reset()
		if not ok then error(failure, 0) end
	end

	local cases = {}
	function cases.mixed_batch_retains_rejected_entry()
		with_scene(nil, function(client, warnings, publish)
			local ids = publish(2, 1)
			assert_equal(client:snapshot().accepted, 1)
			assert_equal(client:snapshot().rejected, 1)
			assert_equal(type(client.get_rejections), "function", "client must expose rejection history")
			local entries = client:get_rejections()
			assert_equal(#entries, 1)
			assert_equal(entries[1].event_id, ids[1])
			assert_equal(entries[1].status, "rejected")
			assert_equal(entries[1].code, "event_too_large")
			assert_equal(entries[1].message, "configured size limit exceeded")
		end)
	end

	function cases.default_warning_without_hook()
		with_scene(nil, function(client, warnings, publish)
			local ids = publish(2, 1)
			assert_equal(#warnings, 1, "one default warning for the rejected event")
			assert_contains(warnings[1], ids[1])
			assert_contains(warnings[1], "event_too_large")
			assert_contains(warnings[1], "configured size limit exceeded")
		end)
	end

	function cases.ring_is_bounded_and_counter_is_cumulative()
		with_scene({ rejection_capacity = 2 }, function(client, warnings, publish)
			assert_equal(client.config.rejection_capacity, 2, "configured rejection capacity is retained")
			local ids = publish(4, 3)
			local entries = client:get_rejections()
			assert_equal(#entries, 2, "oldest rejection must be evicted")
			assert_equal(entries[1].event_id, ids[2])
			assert_equal(entries[2].event_id, ids[3])
			assert_equal(client:snapshot().rejected, 3)
			publish(2, 1)
			assert_equal(#client:get_rejections(), 2)
			assert_equal(client:snapshot().rejected, 4)
		end)
	end

	function cases.terminal_rejection_and_sibling_do_not_resend()
		with_scene(nil, function(client, warnings, publish, settings)
			publish(2, 1)
			local before = #requests
			assert_true(client:flush())
			assert_equal(#requests, before, "settled events must not resend in this client")
			local restarted = assert(sdk.restart(client, config(settings)))
			assert_true(restarted:flush())
			assert_equal(#requests, before, "terminal rejection and accepted sibling must not resend after restart")
		end)
	end

	function cases.default_capacity_and_snapshot_copy()
		with_scene(nil, function(client, warnings, publish)
			assert_equal(client.config.rejection_capacity, 64)
			local ids = publish(66, 65)
			local entries = client:get_rejections()
			assert_equal(#entries, 64)
			assert_equal(entries[1].event_id, ids[2])
			assert_equal(entries[64].event_id, ids[65])
			entries[1].event_id = "host mutation"
			entries[1].message = "host mutation"
			entries[2] = nil
			assert_equal(#client:get_rejections(), 64)
			assert_equal(client:get_rejections()[1].event_id, ids[2])
			assert_equal(client:get_rejections()[1].message, "configured size limit exceeded")
			assert_equal(client:snapshot().rejected, 65)
		end)
	end

	function cases.host_diagnostics_replaces_default_without_mutating_ring()
		local delivered = {}
		with_scene({ diagnostics = function(issue)
			if issue.scope == "event" then
				delivered[#delivered + 1] = issue.event_id
				issue.event_id, issue.code, issue.message = "mutated", "mutated", "mutated"
			end
		end }, function(client, warnings, publish)
			local ids = publish(2, 1)
			assert_equal(#delivered, 1)
			assert_equal(delivered[1], ids[1])
			assert_equal(#warnings, 0, "the configured host hook replaces the default channel")
			assert_equal(client:get_rejections()[1].event_id, ids[1])
			assert_equal(client:get_rejections()[1].code, "event_too_large")
			assert_equal(client:get_rejections()[1].message, "configured size limit exceeded")
		end)
	end

	function cases.throwing_diagnostics_keeps_ring_and_settles_batch()
		with_scene({ diagnostics = function() error("host hook failure") end }, function(client, warnings, publish)
			publish(2, 1)
			assert_equal(#client:get_rejections(), 1)
			assert_equal(#warnings, 0)
			assert_equal(client:snapshot().rejected, 1)
			local before = #requests
			assert_true(client:flush())
			assert_equal(#requests, before)
		end)
	end

	function cases.other_outcomes_do_not_enter_rejection_channel()
		for _, status in ipairs({ "accepted", "duplicate", "observed", "suppressed_no_consent" }) do
			with_scene(nil, function(client, warnings, publish)
				publish(2, 1, { status = status })
				assert_equal(#client:get_rejections(), 0, status .. " is not a rejection")
				assert_equal(#warnings, 0)
				assert_equal(client:snapshot().rejected, 0)
			end)
		end
	end

	function cases.warning_dedup_keeps_first_ten_and_all_ring_entries()
		with_scene(nil, function(client, warnings, publish)
			local ids = publish(13, 12)
			assert_equal(#warnings, 10)
			assert_contains(warnings[10], ids[10])
			assert_equal(#client:get_rejections(), 12)
			assert_equal(client:snapshot().rejected, 12)
		end)
	end

	function cases.warning_code_budget_bounds_memory_and_output()
		with_scene(nil, function(client, warnings, publish)
			publish(91, 90, { code = function(i) return i <= 12 and "same_code" or "code_" .. i end })
			assert_equal(#warnings, 73, "ten initial warnings plus 63 new codes")
			assert_contains(warnings[11], "code_13")
			assert_contains(warnings[73], "code_75")
			local keys = 0
			for _ in pairs(client.rejection_warning_codes) do keys = keys + 1 end
			assert_equal(keys, 64)
			assert_equal(#client:get_rejections(), 64)
			assert_equal(client:snapshot().rejected, 90)
		end)
	end

	function cases.invalid_capacity_is_refused()
		for _, value in ipairs({ 0, -1, 1.5, "2", false, math.huge, -math.huge, 0 / 0 }) do
			local client, err = sdk.new(config({ rejection_capacity = value }))
			assert_equal(client, nil)
			assert_equal(err, "invalid_rejection_capacity")
		end
	end

	function cases.singleton_accessor_follows_client_lifetime()
		with_scene(nil, function(client, warnings, publish, settings)
			local singleton = assert(loadfile("shardpilot/sdk.lua"))()
			local history, err = singleton.get_rejections()
			assert_equal(history, false)
			assert_equal(err, "not_initialized")
			client:finish_teardown()
			assert_true(singleton.init(config(settings)))
			assert_true(singleton.identify("user-example"))
			assert_true(singleton.track("singleton_fixture"))
			local held, restore_http = hold_http_requests()
			local ok, failure = pcall(function()
				local verdicts = {}
				assert_true(singleton.flush(5, function(ok, code) verdicts[#verdicts + 1] = { ok, code } end),
					"the flush is accepted")
				assert_equal(#verdicts, 0, "the asynchronous verdict is still pending")
				assert_equal(#held, 1)
				local events = json_decode(requests[#requests].body).events
				assert_equal(#events, 1)
				held[1](nil, nil, { status = 202, response = encode_value({ accepted = 0, rejected = 1, events = {
					{ event_id = events[1].event_id, status = "rejected", code = "event_too_large", message = "too large" } } }) })
				assert_true(singleton.update(0) ~= false)
				assert_equal(#verdicts, 1, "the verdict arrives on the main loop")
				assert_equal(verdicts[1][1], true, "a 202 delivers the call's events")
				assert_true(singleton.flush())
				assert_equal(singleton.get_rejections()[1].event_id, events[1].event_id)
				assert_equal(singleton.snapshot().rejected, 1)
			end)
			restore_http()
			if not ok then error(failure, 0) end
			assert_true(singleton.shutdown())
			assert_true(singleton.init(config(settings)))
			assert_equal(#singleton.get_rejections(), 0, "a new client starts fresh diagnostic history")
			assert_equal(singleton.snapshot().rejected, 0)
			assert_true(singleton.shutdown())
		end)
	end

	function cases.automatic_async_publish_retains_before_next_flush()
		with_scene({ flush_interval_seconds = 1 }, function(client, warnings)
			assert_true(client:track("async_rejection"))
			assert_true(client:track("async_sibling"))
			assert_true(client:persist())
			local held, restore_http = hold_http_requests()
			local ok, failure = pcall(function()
				client:update(1)
				assert_equal(#held, 1, "automatic update dispatched a real request into the held transport")
				assert_equal(#client:get_rejections(), 0, "there is no verdict before callback")
				local events = json_decode(requests[#requests].body).events
				assert_equal(#events, 2)
				held[1](nil, nil, { status = 202, response = encode_value({ accepted = 1, rejected = 1, events = {
					{ event_id = events[1].event_id, status = "rejected", code = "event_too_large", message = "too large" },
					{ event_id = events[2].event_id, status = "accepted" } } }) })
				assert_equal(client:get_rejections()[1].event_id, events[1].event_id)
				assert_equal(client:snapshot().rejected, 1)
				assert_equal(client:snapshot().accepted, 1)
				assert_equal(#warnings, 1)
				local before = #requests
				assert_true(client:flush({ include_summaries = false }))
				assert_equal(#requests, before)
			end)
			restore_http()
			if not ok then error(failure, 0) end
		end)
	end

	local names, failed = {}, 0
	for name in pairs(cases) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		local ok, failure = pcall(cases[name])
		print("rejection scene " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(failure)))
		if not ok then failed = failed + 1 end
	end
	assert_equal(failed, 0, "rejection scene failures")
end)()

;(function()
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	local cases = {}
	local clock = require "shardpilot.clock"
	local function fresh(source)
		reset(); storage.reset()
		seed_granted_consent()
		window = W
		return assert(sdk.new(config({ platform = "android", flush_interval_seconds = 9999,
			spool_enabled = false, source = source })))
	end
	local function pause(client)
		local ok, err = client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
		assert_equal(ok, false)
		assert_equal(err, "spool_disabled", "the memory-only fixture does not persist")
		assert_true(client.paused ~= nil, "the real lifecycle path recorded its pause")
	end
	local function named(client, name)
		local events = {}
		for _, event in ipairs(client.queue.items) do
			if event.event_name == name then events[#events + 1] = event end
		end
		return events
	end
	local function regrant(client, denial)
		local ok, code = client:set_consent(true)
		if denial == "denied_forced_minor" then
			assert_equal(ok, false); assert_equal(code, "consent_forced_minor")
			assert_equal(client:get_consent_state(), "denied_forced_minor")
			assert_equal(client:track("still_denied"), false)
			assert_equal(#client.queue.items, 0, "forced-minor grant cannot restart analytics")
			return false
		end
		assert_true(ok, code)
		return true
	end
	for _, decision in ipairs({ false, "denied_forced_minor" }) do
		local deny = decision
		for _, seconds in ipairs({ 5, 40 }) do
			local away = seconds
			cases[tostring(deny) .. " resume after " .. away] = function()
				local client = fresh()
				assert_true(client:session_start())
				local old = client:get_session_id()
				pause(client)
				assert_true(client:set_consent(deny))
				socket.now = socket.now + away
				if not regrant(client, deny) then return end
				local regrant = clock.iso_utc()
				assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
				assert_equal(#named(client, "app.session_ended"), 0, "no end for the denied interval")
				assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
				assert_equal(#named(client, "app.session_started"), 0, "resumes alone announce nothing")
				assert_true(client:track("after_regrant"))
				local starts = named(client, "app.session_started")
				assert_equal(#starts, 1, "activity announces exactly one fresh session")
				assert_true(starts[1].session_id ~= old, "the pre-denial session cannot continue")
				assert_equal(starts[1].session_sequence, 1)
				assert_true(starts[1].event_ts >= regrant, "start belongs to the new grant")
				assert_equal(named(client, "after_regrant")[1].session_id, starts[1].session_id)
			end
		end
		cases[tostring(deny) .. " tears down immediately"] = function()
			local client = fresh()
			assert_true(client:session_start())
			pause(client)
			assert_true(client:set_consent(deny))
			assert_equal(client:get_session_id(), nil, "denial closes the current session immediately")
			assert_equal(client.paused, nil, "the pre-denial deadline is discarded")
			assert_true(client:set_consent(deny), "repeated denial remains safe")
			socket.now = socket.now + 40
			assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
			assert_equal(#client.queue.items, 0, "denied resume emits nothing")
			if not regrant(client, deny) then return end
			assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
			assert_equal(#named(client, "app.session_started"), 0, "resume emits nothing")
			assert_true(client:track("after_repeated_denial"))
			assert_equal(#named(client, "app.session_started"), 1, "repeated denial preserves the fresh-start obligation")
		end
		cases[tostring(deny) .. " foreground activity"] = function()
			local client = fresh()
			assert_true(client:session_start())
			local old = client:get_session_id()
			assert_true(client:set_consent(deny))
			if not regrant(client, deny) then return end
			assert_true(client:track("after_regrant"))
			assert_equal(#named(client, "app.session_ended"), 0)
			assert_equal(#named(client, "app.session_started"), 1, "activity announces a fresh session")
			assert_true(client:get_session_id() ~= old)
			assert_true(client:session_end())
			assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
			assert_equal(#named(client, "app.session_started"), 1, "accepted start clears the consent-resume obligation")
		end
		cases[tostring(deny) .. " clears archived samples"] = function()
			local client = fresh()
			assert_true(client:session_start())
			client:update(0.016)
			client:observe_ping_ms(23)
			client:observe_disconnect("synthetic_disconnect")
			local collected = client.session
			assert_equal(#collected.perf.frames, 1, "the real sampler collected a frame")
			assert_equal(#collected.network.pings, 1)
			assert_equal(collected.network.disconnect_count, 1)
			assert_equal(collected.network.last_disconnect_reason, "synthetic_disconnect")
			assert_true(client:set_consent(deny))
			assert_equal(#collected.perf.frames, 0, "denial discards frames even after archiving")
			assert_equal(#collected.network.pings, 0, "denial discards archived pings")
			assert_equal(collected.network.disconnect_count, 0)
			assert_equal(collected.network.last_disconnect_reason, nil)
			assert_equal(#client.queue.items, 0, "cleanup emits no summary")
		end
		for _, when in ipairs({ "before grant", "after grant" }) do
			local ended_when = when
			cases[tostring(deny) .. " explicit end " .. ended_when] = function()
				local client = fresh()
				assert_true(client:session_start())
				local old = client:get_session_id()
				pause(client)
				assert_true(client:set_consent(deny))
				if ended_when == "before grant" then assert_true(client:session_end()) end
				if not regrant(client, deny) then return end
				if ended_when == "after grant" then assert_true(client:session_end()) end
				assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
				assert_equal(#client.queue.items, 0, "explicit end cancels the denied-resume obligation")
				assert_equal(client:get_session_id(), nil)
				assert_true(client:track("after_explicit_end"))
				assert_equal(#named(client, "app.session_started"), 1, "host activity still starts the next session")
				assert_true(client:get_session_id() ~= old)
			end
		end
	end
	for _, seconds in ipairs({ 5, 40 }) do
		local away = seconds
		cases["granted control " .. away] = function()
			local client = fresh()
			assert_true(client:session_start())
			local old = client:get_session_id()
			pause(client)
			socket.now = socket.now + away
			assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
			assert_equal(#named(client, "app.session_ended"), away < 30 and 0 or 1)
			assert_equal(client:get_session_id() == old, away < 30)
		end
	end
	cases["startup control"] = function()
		local client = fresh()
		assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
		assert_equal(client:get_session_id(), nil, "startup focus does not invent a session")
		assert_equal(#client.queue.items, 0)
	end
	cases["explicit end control"] = function()
		local client = fresh()
		assert_true(client:session_start())
		assert_true(client:session_end())
		local before = #client.queue.items
		assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
		assert_equal(#client.queue.items, before, "an explicit end still waits for host activity")
		assert_equal(client:get_session_id(), nil)
	end
	cases["denied resume waits for regrant"] = function()
		local client = fresh()
		assert_true(client:session_start())
		pause(client)
		assert_true(client:set_consent(false))
		socket.now = socket.now + 40
		assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED))
		assert_equal(#client.queue.items, 0)
		assert_true(client:set_consent(true))
		assert_true(client:track("after_regrant"))
		assert_equal(#named(client, "app.session_started"), 1)
		assert_equal(#named(client, "app.session_ended"), 0)
	end
	for _, source in ipairs({ "client", "backend" }) do
		local event_source = source
		cases["full queue retries resume " .. event_source] = function()
			local client = fresh(event_source)
			assert_true(client:session_start())
			pause(client)
			assert_true(client:set_consent(false))
			assert_true(client:set_consent(true))
			client.queue.limit = 1
			local dropped = client:snapshot().dropped
			for _ = 1, 3 do assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_GAINED)) end
			assert_equal(client:snapshot().dropped, dropped, "resume retries do not invent event losses")
			local ok, err = client:track("refused_host_event")
			assert_equal(ok, false)
			assert_equal(err, "queue_full")
			assert_equal(client:get_session_id(), nil, "one free slot cannot announce a lone start")
			assert_equal(#client.queue.items, 0, "both the start and action stay out of the queue")
			assert_equal(client:snapshot().dropped, dropped + 1, "a refused host event still counts")
			client.queue.limit = 2
			assert_true(client:track("accepted_host_event"))
			assert_equal(#named(client, "app.session_started"), 1)
			assert_equal(#named(client, "app.session_ended"), 0)
		end
	end
	local names, failed = {}, 0
	for name in pairs(cases) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		local ok, failure = pcall(cases[name])
		window = nil
		print("consent session scene " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(failure)))
		if not ok then failed = failed + 1 end
	end
	assert_equal(failed, 0, "consent session scene failures")
end)()

print("shardpilot defold lua tests passed")

;(function()
	local cases = {}
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	local function fresh(overrides, ungranted)
		reset()
		storage.reset()
		window = W
		if not ungranted then seed_granted_consent() end
		local options = { platform = "android", flush_interval_seconds = 9999, spool_enabled = false }
		for key, value in pairs(overrides or {}) do options[key] = value end
		return assert(sdk.new(config(options)))
	end
	local function wire_ends()
		local ends = {}
		for _, request in ipairs(requests) do
			if request.url:find("/v1/events:batch", 1, true) then
				for _, event in ipairs(json.decode(request.body).events) do
					if event.event_name == "app.session_ended" then ends[#ends + 1] = event end
				end
			end
		end
		return ends
	end
	local function one_end(reason, session_id)
		local ends = wire_ends()
		assert_equal(#ends, 1, "exactly one end reached the transport")
		assert_equal(ends[1].props.reason, reason, "wire end reason")
		assert_equal(ends[1].session_id, session_id)
		assert_equal(ends[1].props.duration_ms, nil, "the end needs no duration")
		assert_equal(ends[1].props.idle_timeout_ms, nil)
		return ends[1]
	end
	for _, entry in ipairs({
		{ name = "absent", expected = "session_end" },
		{ name = "empty", value = "", expected = "session_end" },
		{ name = "custom", value = "level_complete", expected = "level_complete" },
		{ name = "whitespace", value = " ", expected = " " },
		{ name = "false", value = false, expected = "session_end" },
		{ name = "number", value = 7, expected = "session_end" },
		{ name = "table", value = {}, expected = "session_end" },
	}) do
		local reason = entry
		cases["explicit reason " .. reason.name] = function()
			local client = fresh()
			assert_true(client:session_start())
			local original = client:get_session_id()
			assert_true(client:session_end(reason.value))
			assert_equal(client:get_session_id(), nil)
			assert_true(client:session_end("second_call"))
			assert_true(client:flush())
			one_end(reason.expected, original)
		end
		for _, capacity in ipairs({ 1, 100 }) do
			local size = capacity
			cases["shutdown reason " .. reason.name .. " capacity " .. size] = function()
				local client = fresh({ buffer_size = size })
				assert_true(client:session_start())
				local original = client:get_session_id()
				assert_equal(#client.queue.items, 1, "the single-slot control starts full")
				assert_true(client:shutdown(reason.value))
				assert_equal(client.initialized, false)
				one_end("app_final", original)
			end
		end
	end
	for _, entry in ipairs({ "session_end", "shutdown" }) do
		local method = entry
		cases[method .. " without any session"] = function()
			local client = fresh()
			assert_equal(client.session, nil)
			assert_equal(client.ended_session, nil)
			assert_true(client[method](client, "caller_reason"))
			assert_equal(client.session, nil, "no open session was invented")
			assert_equal(client.ended_session, nil, "no ephemeral session was opened and ended")
			assert_equal(#client.queue.items, 0)
			assert_equal(#wire_ends(), 0)
		end
		cases[method .. " resolves expired pause"] = function()
			local client = fresh()
			assert_true(client:session_start())
			local original = client:get_session_id()
			local ok, err = client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST)
			assert_equal(ok, false)
			assert_equal(err, "spool_disabled")
			assert_true(client.paused ~= nil, "the real host path recorded a pause")
			local pause_ms = client.paused.wall_ms
			socket.now = socket.now + 40
			assert_true(client[method](client, "caller_reason"))
			assert_equal(client:get_session_id(), nil, "an explicit end starts no replacement")
			if method == "session_end" then
				assert_true(client:session_end("second_call"))
				assert_true(client:flush())
			end
			local event = one_end("idle_timeout", original)
			assert_equal(require("shardpilot.clock").from_iso(event.event_ts), pause_ms + 30000)
		end
		for _, status in ipairs({ "unknown", "denied", "denied_forced_minor" }) do
			local consent = status
			cases[method .. " while " .. consent] = function()
				local client = fresh(nil, consent == "unknown")
				if consent ~= "unknown" then
					assert_true(client:session_start())
					local decision = consent
					if consent == "denied" then decision = false end
					assert_true(client:set_consent(decision))
				end
				assert_true(client[method](client, "caller_reason"))
				assert_equal(client:get_session_id(), nil)
				assert_equal(#client.queue.items, 0)
				assert_equal(#wire_ends(), 0, "no lifecycle event was published without consent")
			end
		end
	end
	cases["module wrapper lifecycle"] = function()
		fresh():finish_teardown()
		local singleton = assert(loadfile("shardpilot/sdk.lua"))()
		assert_true(type(singleton.session_end) == "function", "module exposes session_end")
		local ok, err = singleton.session_end()
		assert_equal(ok, false)
		assert_equal(err, "not_initialized")
		assert_true(singleton.init(config({ spool_enabled = false, flush_interval_seconds = 9999 })))
		assert_true(singleton.session_end(), "an initialized singleton can end no session")
		assert_equal(singleton.get_session_id(), nil)
		assert_true(singleton.session_start())
		local original = singleton.get_session_id()
		assert_true(type(original) == "string" and original ~= "")
		assert_true(singleton.session_end(""))
		assert_true(singleton.flush())
		one_end("session_end", original)
		assert_true(singleton.shutdown())
		ok, err = singleton.session_end()
		assert_equal(ok, false)
		assert_equal(err, "not_initialized")
	end
	cases["full queue keeps explicit end retryable"] = function()
		local client = fresh({ buffer_size = 1 })
		assert_true(client:session_start())
		local original = client:get_session_id()
		local ok, err = client:session_end("")
		assert_equal(ok, false)
		assert_equal(err, "queue_full")
		assert_equal(client:get_session_id(), original)
		assert_true(client:flush())
		assert_true(client:session_end(""))
		assert_true(client:flush())
		one_end("session_end", original)
	end
	local names, failed = {}, 0
	for name in pairs(cases) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		local ok, failure = pcall(cases[name])
		print("explicit end scene " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(failure)))
		if not ok then failed = failed + 1 end
	end
	window = nil
	assert_equal(failed, 0, "explicit end scene failures")
end)()

-- Empty event properties must not depend on the host encoder's empty-table
-- choice. The test encoder deliberately emits [] for {}, as a control.
;(function()
	assert_equal(json.encode({}), "[]")
	local failures = 0
	for _, shape in ipairs({ "absent", "empty", "nonempty" }) do
		for _, path in ipairs({ "queue", "spool" }) do
			reset()
			storage.reset()
			local _, restore_storage = install_stub_sys_storage()
			seed_granted_consent()
			local real_request = http.request
			local accepted, status, captured = 0, nil, nil
			http.request = function(url, method, callback, headers, body)
				assert_contains(url, "/v1/events:batch")
				captured = body
				-- Ingest accepts omitted/object props; an array rejects the
				-- whole batch. Inspect the wire before decoding loses {} vs [].
				status = body:find('"props":%s*%[') and 400 or 202
				if status == 202 then accepted = #json.decode(body).events end
				callback(nil, nil, { status = status, response = json.encode({ accepted = accepted }) })
			end
			local ok, err = pcall(function()
				local options = config({ flush_interval_seconds = 9999 })
				local client = assert(sdk.new(options))
				local props
				if shape == "empty" then props = {} end
				if shape == "nonempty" then props = { entry_point = "synthetic_start" } end
				assert_true(client:session_start(props))
				assert_true(client:screen_view("synthetic_screen", { enabled = false, samples = { 1, 2 } }))
				assert_true(client:track("properties_sample", props))
				if path == "spool" then
					assert_true(client:persist())
					client = assert(sdk.restart(client, options))
					assert_equal(#client.spool_record, 3, "all envelopes survived persistence")
				end
				client:flush()
				assert_true(captured ~= nil, "the actual SDK dispatched the batch")
				assert_equal(status, 202, "mixed batch wire shape is accepted")
				assert_equal(accepted, 3, "the empty-props event and its neighbors are accepted")
				local events = json.decode(captured).events
				assert_equal(events[1].event_name, "app.session_started")
				assert_equal(events[1].props.crash_reporting, "off")
				assert_equal(events[2].event_name, "app.screen_view")
				assert_equal(events[3].event_name, "properties_sample")
				if shape == "nonempty" then
					assert_equal(events[3].props.entry_point, "synthetic_start")
					assert_equal(events[3].props.crash_reporting, nil)
					assert_equal(events[1].props.entry_point, "synthetic_start", "a map is not an empty array")
				else
					assert_equal(events[3].props, nil, "empty properties are omitted")
				end
				assert_equal(events[2].props.screen_name, "synthetic_screen")
				assert_equal(events[2].props.enabled, false)
				assert_equal(events[2].props.samples[2], 2, "nested arrays retain their shape")
				assert_equal(client:snapshot().dropped, 0)
				if path == "spool" then assert_equal(#client.spool_record, 0) end
			end)
			http.request = real_request
			restore_storage()
			storage.reset()
			if not ok then failures = failures + 1 end
			print("empty props scene " .. shape .. " " .. path .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
		end
	end
	assert_equal(failures, 0, "empty props scene failures")
end)()

-- Drop-time capture must not borrow a session whose background deadline passed.
;(function()
	local failed = 0
	local W = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	local cases = {
		{ name = "active", accepted = true },
		{ name = "short pause", pause = true, elapsed = 5, accepted = true },
		{ name = "expired wall", pause = true, elapsed = 40 },
		{ name = "expired frames", pause = true, frames = 40 },
		{ name = "expired full queue", pause = true, elapsed = 40, capacity = 1 },
		{ name = "arm-time session", pause = true, elapsed = 40, armed = true, accepted = true },
		{ name = "explicitly ended", ended = true },
		{ name = "sessionless backend", backend = true, sessionless = true, accepted = true },
		{ name = "expired backend session", backend = true, pause = true, elapsed = 40 },
	}
	for _, scene in ipairs(cases) do
		reset()
		storage.reset()
		local _, restore = install_stub_sys_storage()
		seed_granted_consent()
		window = W
		local ok, err = pcall(function()
			local options = config({ platform = "android", source = scene.backend and "backend" or "client",
				buffer_size = scene.capacity or 100, flush_interval_seconds = 9999 })
			local client = assert(sdk.new(options))
			if not scene.sessionless then assert_true(client:session_start()) end
			local original = client.session
			if scene.ended then assert_true(client:session_end("complete")) end
			if scene.pause then
				assert_true(client:on_window_event(W.WINDOW_EVENT_FOCUS_LOST))
				if scene.frames then
					-- Advance the already-accumulated frame clock, with wall
					-- time corrected backward; no update sweep runs first.
					client.frame_seconds = client.frame_seconds + scene.frames
					socket.now = socket.now - 5
				else
					socket.now = socket.now + scene.elapsed
				end
			end
			local stream = client:sequence_stream()
			local sequence = stream.sequence
			local overrides = scene.armed and { session_id = "session-armed", event_ts = "2026-09-01T00:00:00Z" } or {}
			local accepted = client:capture_experiment_fact("experiment_exposure",
				{ experiment_key = "synthetic-exp" }, "synthetic-drop-fact", overrides)
			assert_equal(accepted, scene.accepted == true, "capture admission")
			local expected_session = original
			if scene.ended then expected_session = nil end
			assert_true(client.session == expected_session, "capture opens or replaces no session")
			local captured
			for _, event in ipairs(storage.load_spool(identity_scope)) do
				if event.event_id == "synthetic-drop-fact" then captured = event end
			end
			if not scene.accepted then
				assert_equal(captured, nil, "refusal persisted no misattributed fact")
				assert_equal(stream.sequence, sequence, "refusal consumed no sequence")
			else
				assert_true(captured ~= nil, "the real capture persisted its envelope")
				local expected = scene.armed and "session-armed" or (original and original.id)
				assert_equal(captured.session_id, expected, "durable session attribution")
				if scene.armed then assert_equal(captured.event_ts, overrides.event_ts) end
				reset()
				local replay = assert(sdk.restart(client, options))
				assert_true(replay:flush())
				local found
				for _, request in ipairs(requests) do
					for _, event in ipairs(json.decode(request.body).events or {}) do
						if event.event_id == "synthetic-drop-fact" then found = event end
					end
				end
				assert_true(found ~= nil, "captured fact replayed through actual transport")
				assert_equal(found.session_id, expected)
			end
		end)
		restore()
		storage.reset()
		window = nil
		if not ok then failed = failed + 1 end
		print("drop capture scene " .. scene.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	assert_equal(failed, 0, "drop capture scene failures")
end)()

-- New analytics strings match the server's replacement/count behavior; actor
-- identities and previously persisted envelopes are deliberately not rewritten.
;(function()
	local replacement = string.char(239, 191, 189)
	local bad = string.char(255, 233)
	local cases = {}
	function cases.mixed_batch(client)
		local props = { screen_name = "synthetic_" .. bad,
			nested = { ["key_" .. bad] = { bad, false, 3 } } }
		assert_true(client:track("app.screen_view", props, { label = bad }))
		assert_true(client:screen_view("synthetic_normal"))
		assert_true(client:flush())
		assert_equal(#requests, 1, "the real SDK dispatched one mixed batch")
		assert_true(not requests[1].body:find(bad, 1, true), "wire has no malformed property bytes")
		local events = json.decode(requests[1].body).events
		assert_equal(#events, 2, "replacement loses neither event")
		assert_equal(events[1].props.screen_name, "synthetic_" .. replacement:rep(2))
		local nested = events[1].props.nested["key_" .. replacement:rep(2)]
		assert_equal(nested[1], replacement:rep(2))
		assert_equal(nested[2], false)
		assert_equal(nested[3], 3)
		assert_equal(events[1].context.label, replacement:rep(2))
		assert_equal(events[2].props.screen_name, "synthetic_normal")
		assert_equal(props.nested["key_" .. bad][1], bad, "caller table is unchanged")
		assert_equal(client:snapshot().dropped, 0)
	end
	function cases.name_and_metadata(client)
		assert_true(client:track("synthetic_" .. bad))
		assert_true(client:flush())
		local event = json.decode(requests[1].body).events[1]
		assert_equal(event.event_name, "synthetic_" .. replacement:rep(2))
		assert_equal(event.app_version, "version_" .. replacement:rep(2))
		assert_equal(event.app_build, "build_" .. replacement:rep(2))
	end
	function cases.utf8_shapes(client)
		local rows = {
			{ "ASCII", "ASCII" }, { "", "" }, { string.char(0), string.char(0) },
			{ string.char(194,128), string.char(194,128) },
			{ string.char(223,191), string.char(223,191) },
			{ string.char(224,160,128), string.char(224,160,128) },
			{ string.char(237,159,191), string.char(237,159,191) },
			{ string.char(238,128,128), string.char(238,128,128) },
			{ string.char(239,191,191), string.char(239,191,191) },
			{ string.char(240,144,128,128), string.char(240,144,128,128) },
			{ string.char(244,143,191,191), string.char(244,143,191,191) },
			{ string.char(128), replacement }, { string.char(255), replacement },
			{ string.char(192,175), replacement:rep(2) },
			{ string.char(224,128,128), replacement:rep(3) },
			{ string.char(237,160,128), replacement:rep(3) },
			{ string.char(240,128,128,128), replacement:rep(4) },
			{ string.char(244,144,128,128), replacement:rep(4) },
			{ string.char(245,128,128,128), replacement:rep(4) },
			{ string.char(194), replacement }, { string.char(226,130), replacement:rep(2) },
			{ string.char(240,144,128), replacement:rep(3) },
			{ string.char(226) .. "A" .. string.char(172), replacement .. "A" .. replacement },
		}
		for _, row in ipairs(rows) do
			assert_true(client:track("synthetic_shape", { text = row[1] }))
			assert_equal(client.queue.items[#client.queue.items].props.text, row[2])
		end
	end
	function cases.required_bound(client)
		local at = string.rep("A", 127) .. string.char(128)
		assert_true(client:track_ad_impression_revenue("synthetic", at, 1, "USD"))
		assert_equal(client.queue.items[1].props.network, string.rep("A", 127) .. replacement)
		local ok, err = client:track_ad_impression_revenue("synthetic", at .. string.char(128), 1, "USD")
		assert_equal(ok, false)
		assert_equal(err, "invalid_network", "replacement code points exceed 128")
	end
	function cases.optional_bound(client)
		local at = string.rep("A", 255) .. string.char(128)
		assert_true(client:track_ad_impression_revenue("synthetic", "network", 1, "USD", nil, nil, nil, at))
		assert_equal(client.queue.items[1].props.placement, string.rep("A", 255) .. replacement)
		local ok, err = client:track_ad_impression_revenue("synthetic", "network", 1, "USD", nil, nil, nil, at .. string.char(128))
		assert_equal(ok, false)
		assert_equal(err, "invalid_placement", "replacement code points exceed 256")
	end
	function cases.currency_count(client)
		assert_true(client:track_ad_impression_revenue("synthetic", "network", 1, string.char(192,175) .. "A"))
		assert_equal(client.queue.items[1].props.currency, replacement:rep(2) .. "A")
		local ok, err = client:track_ad_impression_revenue("synthetic", "network", 1, string.char(192,175))
		assert_equal(ok, false)
		assert_equal(err, "invalid_currency")
	end
	function cases.valid_multibyte_bound(client)
		local scalar = string.char(240,144,128,128)
		assert_true(client:track_ad_impression_revenue("synthetic", scalar:rep(128), 1, "USD"))
		assert_equal(client.queue.items[1].props.network, scalar:rep(128))
		local ok, err = client:track_ad_impression_revenue("synthetic", scalar:rep(129), 1, "USD")
		assert_equal(ok, false)
		assert_equal(err, "invalid_network")
	end
	function cases.identities_unchanged(client)
		local anon = client:get_anonymous_id()
		assert_true(client:identify("synthetic_" .. bad))
		assert_true(client:track("synthetic_identity", { text = bad }))
		assert_equal(client.queue.items[1].user_id, "synthetic_" .. bad)
		assert_equal(client:get_anonymous_id(), anon)
		assert_equal(client.consent_state, "granted")
		assert_true(client:flush())
		assert_equal(json.decode(requests[1].body).events[1].user_id, "synthetic_" .. bad)
	end
	function cases.anonymous_identity_unchanged(client, options)
		local actor = "synthetic_" .. bad
		assert_true(storage.save(identity_scope, { anonymous_id = actor, consent_analytics = "granted" }))
		local restored = assert(sdk.restart(client, options))
		assert_true(restored:set_anonymous_id(actor))
		assert_equal(restored:get_anonymous_id(), actor, "stored identity is not repaired")
		assert_equal(restored.consent_state, "granted", "consent stays with its exact actor")
	end
	function cases.key_collision(client)
		assert_true(client:track("synthetic_keys", { [string.char(255)] = "left", [string.char(254)] = "right", normal = "kept" }))
		local props = client.queue.items[1].props
		assert_true(props[replacement] == "left" or props[replacement] == "right")
		assert_equal(props.normal, "kept")
		assert_equal(props[string.char(255)], nil)
		assert_equal(props[string.char(254)], nil)
	end
	function cases.persist_new(client)
		assert_true(client:track("synthetic_" .. bad, { value = bad }))
		assert_true(client:persist())
		local event = storage.load_spool(identity_scope)[1]
		assert_equal(event.event_name, "synthetic_" .. replacement:rep(2))
		assert_equal(event.props.value, replacement:rep(2))
	end
	function cases.capture_new(client)
		assert_true(client:session_start())
		assert_true(client:capture_experiment_fact("synthetic_" .. bad, { value = bad }, "synthetic_fact"))
		local event = storage.load_spool(identity_scope)[1]
		assert_equal(event.event_name, "synthetic_" .. replacement:rep(2))
		assert_equal(event.props.value, replacement:rep(2))
	end
	function cases.persisted_history(client, options)
		assert_true(client:track("synthetic_old", { value = "old" }))
		assert_true(client:persist())
		local old = storage.load_spool(identity_scope)
		old[1].props.value = bad
		assert_true(storage.save_spool(identity_scope, old, options))
		local replay = assert(sdk.restart(client, options))
		assert_true(replay:flush())
		assert_equal(json.decode(requests[1].body).events[1].props.value, bad, "historic envelope stays verbatim")
	end
	local failed = 0
	for name, scene in pairs(cases) do
		reset()
		storage.reset()
		local _, restore = install_stub_sys_storage()
		seed_granted_consent()
		local options = config({ flush_interval_seconds = 9999, batch_size = 100,
			app_version = "version_" .. bad, app_build = "build_" .. bad })
		local ok, err = pcall(scene, assert(sdk.new(options)), options)
		restore()
		storage.reset()
		if not ok then failed = failed + 1 end
		print("UTF-8 scene " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	assert_equal(failed, 0, "UTF-8 scene failures")
end)()

-- Exercise every early refusal in the four progression/ad entrypoints, then
-- prove that delegated refusals and successful calls are not counted twice.
;(function()
	local cases = {}
	local function add(name, method, args, code, source)
		cases[#cases + 1] = { name = name, method = method, args = args, code = code, source = source }
	end
	for _, method in ipairs({ "track_level_start", "track_level_complete", "track_level_fail" }) do
		add(method .. " source", method, { "synthetic", 1, 1 }, "source_not_client", "backend")
		add(method .. " level", method, { "", 1, 1 }, "level_id_required")
		add(method .. " attempt", method, { "synthetic", 0, 1 }, "invalid_attempt")
	end
	add("complete duration", "track_level_complete", { "synthetic", 1, -1 }, "invalid_duration")
	add("complete score", "track_level_complete", { "synthetic", 1, 1, math.huge }, "invalid_score")
	add("fail duration", "track_level_fail", { "synthetic", 1, -1 }, "invalid_duration")
	add("fail reason", "track_level_fail", { "synthetic", 1, 1, false }, "invalid_fail_reason")
	local ad = "track_ad_impression_revenue"
	add("ad source", ad, { "synthetic", "network", 1, "USD" }, "source_not_client", "server")
	add("impression type", ad, { false, "network", 1, "USD" }, "invalid_impression_id")
	add("impression empty", ad, { " ", "network", 1, "USD" }, "invalid_impression_id")
	add("network type", ad, { "synthetic", false, 1, "USD" }, "invalid_network")
	add("network length", ad, { "synthetic", string.rep("N", 129), 1, "USD" }, "invalid_network")
	add("revenue", ad, { "synthetic", "network", math.huge, "USD" }, "invalid_revenue_micros")
	add("currency type", ad, { "synthetic", "network", 1, false }, "invalid_currency")
	add("currency length", ad, { "synthetic", "network", 1, "US" }, "invalid_currency")
	for offset, field in ipairs({ { "revenue_precision", 64 }, { "ad_unit", 256 }, { "ad_format", 64 }, { "placement", 256 } }) do
		for _, kind in ipairs({ "type", "length" }) do
			local args = { "synthetic", "network", 1, "USD", n = 8 }
			if kind == "type" then args[4 + offset] = false
			else args[4 + offset] = string.rep("A", field[2] + 1) end
			add(field[1] .. " " .. kind, ad, args, "invalid_" .. field[1])
		end
	end
	local failed, passed = 0, 0
	local unpack_args = table.unpack or unpack
	for _, api in ipairs({ "instance", "singleton" }) do
		local function run(name, fn, source, consent, capacity)
			reset()
			storage.reset()
			local _, restore = install_stub_sys_storage()
			if consent ~= "unknown" then seed_granted_consent() end
			local options = config({ source = source or "client", buffer_size = capacity or 100,
				flush_interval_seconds = 9999 })
			local client = api == "instance" and assert(sdk.new(options)) or nil
			if not client then assert_true(sdk.init(options)) end
			local function call(method, ...)
				if client then return client[method](client, ...) end
				return sdk[method](...)
			end
			local ok, err = pcall(fn, call)
			if not client and sdk.get_anonymous_id() ~= nil then assert_true(sdk.shutdown()) end
			restore()
			storage.reset()
			if ok then passed = passed + 1 else failed = failed + 1 end
			print("refusal scene " .. api .. " " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
		end
		for _, scene in ipairs(cases) do
			run(scene.name, function(call)
				local before = call("snapshot").dropped
				local ok, err = call(scene.method, unpack_args(scene.args, 1, scene.args.n or #scene.args))
				assert_equal(ok, false)
				assert_equal(err, scene.code)
				assert_equal(call("snapshot").dropped, before + 1, "one early refusal is one dropped event")
				assert_equal(call("snapshot").last_error, scene.code, "last error names the refusal")
				assert_equal(call("snapshot").enqueued, 0)
				assert_equal(call("snapshot").rejected, 0, "not a server rejection")
				assert_equal(#storage.load_spool(identity_scope), 0)
				assert_equal(#requests, 0)
				local again = call(scene.method, unpack_args(scene.args, 1, scene.args.n or #scene.args))
				assert_equal(again, false)
				assert_equal(call("snapshot").dropped, before + 2, "the counter accumulates")
			end, scene.source)
		end
		run("accepted controls", function(call)
			assert_true(call("track_level_start", "synthetic", 1))
			assert_true(call("track_level_complete", "synthetic", 1, 0))
			assert_true(call("track_level_fail", "synthetic", 1, 0))
			assert_true(call(ad, "synthetic", "network", 1, "USD"))
			assert_equal(call("snapshot").dropped, 0)
			assert_equal(call("snapshot").enqueued, 4)
		end)
		run("delegated consent", function(call)
			local ok, err = call("track_level_start", "synthetic", 1)
			assert_equal(ok, false); assert_equal(err, "consent_unknown")
			assert_equal(call("snapshot").dropped, 1)
		end, nil, "unknown")
		run("delegated props", function(call)
			local props = {}; props.cycle = props
			local ok, err = call("track_level_complete", "synthetic", 1, 0, nil, props)
			assert_equal(ok, false); assert_equal(err, "invalid_props")
			assert_equal(call("snapshot").dropped, 1)
		end)
		run("delegated queue", function(call)
			assert_true(call("track_level_start", "synthetic", 1))
			local ok, err = call(ad, "synthetic", "network", 1, "USD")
			assert_equal(ok, false); assert_equal(err, "queue_full")
			assert_equal(call("snapshot").dropped, 1)
		end, nil, nil, 1)
		run("delegated shutdown", function(call)
			assert_true(call("shutdown"))
			local ok, err = call("track_level_fail", "synthetic", 1, 0)
			assert_equal(ok, false)
			if api == "instance" then
				assert_equal(err, "shutdown")
				assert_equal(call("snapshot").dropped, 1)
			else
				assert_equal(err, "not_initialized")
				assert_equal(call("snapshot"), false, "no client means no client counter")
			end
		end)
	end
	assert_equal(failed, 0, "refusal scene failures; passing controls " .. passed)
end)()

-- A pending consent mint must not borrow an unrelated analytics error.
;(function()
	local failed = 0
	for _, scene in ipairs({
		{ name = "pending after progression", refusal = "progression", mode = "pending" },
		{ name = "pending after ad", refusal = "ad", mode = "pending" },
		{ name = "pending without refusal", mode = "pending" },
		{ name = "synchronous success", refusal = "progression", mode = "success" },
		{ name = "synchronous mint failure", refusal = "ad", mode = "failure" },
	}) do
		reset()
		storage.reset()
		local _, restore = install_stub_sys_storage()
		local callback
		local ok, err = pcall(function()
			local client = assert(sdk.new(config({ token_provider = function(cb)
				callback = cb
				if scene.mode == "success" then cb("synthetic-consent", nil, nil) end
				if scene.mode == "failure" then cb(nil, nil, "synthetic-mint-failure") end
			end })))
			if scene.refusal == "progression" then
				local accepted, code = client:track_level_start("synthetic", 0)
				assert_equal(accepted, false); assert_equal(code, "invalid_attempt")
			elseif scene.refusal == "ad" then
				local accepted, code = client:track_ad_impression_revenue("synthetic", "network", 1, "US")
				assert_equal(accepted, false); assert_equal(code, "invalid_currency")
			end
			local analytics_error, dropped = client:snapshot().last_error, client:snapshot().dropped
			assert_true(client:set_consent(true))
			assert_equal(client:snapshot().dropped, dropped, "consent adds no analytics refusal")
			if scene.mode == "success" then
				assert_equal(client:snapshot().consent_recorded, 1)
				assert_equal(client:snapshot().last_consent_error, nil)
				assert_equal(client:snapshot().last_error, analytics_error)
			else
				assert_equal(client:snapshot().last_consent_error, "token_unavailable", "consent reports its own dispatch state")
				assert_equal(#requests, 0)
				assert_equal(#client.consent_outbox, 1, "pending receipt stays retained")
				if scene.mode == "pending" then
					assert_equal(client:snapshot().last_error, analytics_error, "analytics latch stays intact")
					callback("synthetic-consent", nil, nil)
					client:update(client.config.flush_interval_seconds)
					assert_equal(#requests, 1)
					assert_contains(requests[1].url, "/v1/consent")
					assert_equal(#client.consent_outbox, 0)
					assert_equal(client:snapshot().consent_recorded, 1)
				else
					assert_equal(client:snapshot().last_error, "token_unavailable", "real mint failures retain their existing error")
				end
			end
		end)
		restore()
		storage.reset()
		if not ok then failed = failed + 1 end
		print("consent diagnostic scene " .. scene.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	assert_equal(failed, 0, "consent diagnostic scene failures")
end)()

-- Count both wire suppression statuses once; the aggregate is not added again.
;(function()
	local failed = 0
	for _, scene in ipairs({
		{ name = "analytics suppression", statuses = { "suppressed_no_consent" }, suppressed = 1 },
		{ name = "ad suppression", statuses = { "suppressed_ad_revenue_consent" }, suppressed = 1 },
		{ name = "mixed outcomes", statuses = { "accepted", "duplicate", "rejected", "observed", "suppressed_no_consent", "suppressed_ad_revenue_consent" }, suppressed = 2, accepted = 1, rejected = 1, duplicates = 1, observed = 1 },
		{ name = "throwing hook", statuses = { "suppressed_ad_revenue_consent" }, suppressed = 1, throws = true },
		{ name = "code is not status", statuses = { "accepted" }, code = "suppressed_ad_revenue_consent", accepted = 1 },
		{ name = "legacy observed", statuses = { "observed" }, observed = 1 },
		{ name = "unknown prefix", statuses = { "suppressed_future_status" } },
	}) do
		reset()
		storage.reset()
		seed_granted_consent()
		local issues = {}
		local ok, err = pcall(function()
			local client = assert(sdk.new(config({ flush_interval_seconds = 9999,
				diagnostics = function(issue)
					issues[#issues + 1] = issue
					if scene.throws then error("synthetic host failure") end
				end,
			})))
			assert_true(client:session_start())
			assert_true(client:flush())
			local before = client:snapshot()
			requests = {}
			local per_batch_issues = 0
			for batch = 1, 2 do
				local entries = {}
				for i, status in ipairs(scene.statuses) do
					assert_true(client:track_ad_impression_revenue("synthetic-" .. batch .. "-" .. i, "network", 1, "USD"))
					entries[i] = { event_id = client.queue.items[i].event_id, status = status, code = scene.code or "synthetic", message = "synthetic outcome" }
					if batch == 1 and status ~= "accepted" then per_batch_issues = per_batch_issues + 1 end
				end
				next_response_body = json.encode({ accepted = scene.accepted or 0, rejected = scene.rejected or 0,
					duplicates = scene.duplicates or 0, suppressed = scene.suppressed or 0, events = entries })
				assert_true(client:flush())
				assert_equal(#requests, batch, "real publish callback ran exactly once")
				local wire = json.decode(requests[batch].body)
				assert_equal(#wire.events, #entries)
				assert_equal(wire.events[#entries].event_id, entries[#entries].event_id)
				assert_equal(#client.queue.items, 0, "terminal response clears the queue")
				assert_equal(client:spool_pending(), false, "terminal response creates no retry spool")
				assert_equal(#issues, batch * per_batch_issues, "diagnostics remain observable")
				if per_batch_issues > 0 then
					assert_equal(issues[#issues].status, scene.statuses[#scene.statuses])
					assert_equal(client:snapshot().last_event_issue, issues[#issues].status .. ":synthetic")
				end
				for _, key in ipairs({ "accepted", "rejected", "duplicates", "observed", "suppressed" }) do
					assert_equal(client:snapshot()[key], before[key] + batch * (scene[key] or 0), key .. " accumulates without double counting")
				end
				assert_equal(client:snapshot().dropped, before.dropped)
			end
			assert_true(client:flush())
			assert_equal(#requests, 2, "settled suppressions are not retried")
		end)
		storage.reset()
		if not ok then failed = failed + 1 end
		print("suppression scene " .. scene.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	assert_equal(failed, 0, "suppression scene failures")
end)()

-- Boot callbacks belong to the adopted client, including configuration warnings
-- emitted before the client object exists and multiple issues from one boot.
;(function()
	local scenes = {}
	local function scene(name, body) scenes[#scenes + 1] = { name = name, body = body } end
	local function with_boot(kind, body, keep_previous)
		reset(); storage.reset()
		local saved = { get_save_file = sys.get_save_file, save = sys.save, load = sys.load }
		local stores, clients = {}, {}
		local core = require "shardpilot.client"
		local real_new = core.new
		local facade = require("test.inspect_client").wrap(dofile("shardpilot/sdk.lua"))
		local function cfg(app, hook)
			return config({ app_key = app, anonymous_id = app .. "-actor", diagnostics = hook })
		end
		sys.get_save_file = function(app, name) return app .. "/" .. name end
		sys.save = function(path, value) stores[path] = value; return true end
		sys.load = function(path) return stores[path] or {} end
		-- Instrument only the returned instances; all construction and callbacks
		-- execute the real factory. Preserve the optional deferred-delivery return.
		core.new = function(...)
			local client, err, flush = real_new(...)
			if client then clients[client.config.app_id] = client end
			return client, err, flush
		end
		local ok, err = pcall(function()
			assert_true(facade.init(cfg("boot-previous")))
			if not keep_previous then assert_true(facade.shutdown()) end
			local outer = cfg("boot-outer")
			assert_true(storage.save(record_scope(outer), { anonymous_id = outer.anonymous_id, consent_analytics = "granted" }))
			if kind == "identity" or kind == "both" then
				local prior = { event_id = "boot-prior", event_name = "boot_activity", anonymous_id = "boot-prior-actor", platform = "other" }
				require("shardpilot.analytics_retry").start(prior)
				assert_true(storage.save_spool(record_scope(outer), { prior }, 100, 100000))
			end
			if kind == "platform" or kind == "both" then outer.platform = "synthetic-unmapped" end
			body(facade, outer, clients, cfg)
		end)
		core.new = real_new
		sys.get_save_file, sys.save, sys.load = saved.get_save_file, saved.save, saved.load
		storage.reset()
		assert_true(ok, err)
	end
	for _, kind in ipairs({ "identity", "platform", "both" }) do
		for _, action in ipairs({ "shutdown", "init" }) do
			scene(kind .. " " .. action, function()
				with_boot(kind, function(facade, outer, clients, cfg)
					local seen, action_ok = {}, nil
					outer.diagnostics = function(issue)
						seen[#seen + 1] = { actor = facade.get_anonymous_id(), code = issue.code }
						if #seen == 1 then
							if action == "shutdown" then action_ok = facade.shutdown()
							else
								assert_true(facade.shutdown())
								action_ok = facade.init(cfg("boot-nested"))
							end
						else
							-- A second OLD callback must not reach and shut down the replacement.
							facade.shutdown()
						end
					end
					assert_true(facade.init(outer))
					local before_tick = #seen
					facade.update(0.25)
					assert_equal(#seen, 1, "stop stale delivery after the hook changes adoption")
					assert_true(action_ok, "the requested facade action executed")
					if action == "shutdown" then
						assert_equal(clients["boot-outer"].initialized, false, "shutdown closes the newly adopted client")
						assert_not_initialized("hook shutdown cleared the new client", function() return facade.snapshot() end)
					else
						assert_equal(facade.get_anonymous_id(), "boot-nested-actor", "outer init cannot overwrite nested adoption")
						assert_equal(clients["boot-nested"].flush_elapsed_seconds, 0, "replacement waits for its own tick")
					end
					assert_equal(seen[1].actor, "boot-outer-actor", "hook acts on this client, not the previous one")
					assert_equal(before_tick, 0, "init returns before invoking host diagnostics")
					assert_equal(clients["boot-previous"].initialized, false, "previous client completed shutdown before replacement")
					assert_equal(clients["boot-outer"].flush_elapsed_seconds, 0, "last hook cannot fall through to the old pump")
				end)
			end)
		end
	end
	for _, action in ipairs({ "observe", "throw", "update", "diagnose" }) do
		scene("multiple " .. action, function()
			with_boot("both", function(facade, outer, clients)
				local seen = {}
				outer.diagnostics = function(issue)
					seen[#seen + 1] = issue.code
					if action == "throw" then error("synthetic boot hook error") end
					if action == "update" and #seen == 1 then facade.update(0) end
					if action == "diagnose" and #seen == 1 then
						clients["boot-outer"]:diagnose({ status = "observed", code = "during-drain" })
					end
				end
				local original_hook = outer.diagnostics
				assert_true(facade.init(outer))
				assert_equal(#seen, 0, "all boot hooks are deferred")
				assert_equal(facade.snapshot().last_event_issue, "dropped:identity_changed", "latch is immediate, not replayed by the drain")
				facade.update(0)
				local count = action == "diagnose" and 3 or 2
				assert_equal(#seen, count, "deliver each queued issue once, including after a throwing or reentrant hook")
				assert_equal(seen[1], "platform_unmapped")
				assert_equal(seen[count], "identity_changed")
				if action == "diagnose" then
					assert_equal(seen[2], "during-drain", "runtime diagnostics stay synchronous")
					assert_equal(facade.snapshot().last_event_issue, "observed:during-drain", "queued hooks do not overwrite a newer latch")
				end
				facade.update(0)
				assert_equal(#seen, count, "later ticks do not replay boot issues")
				clients["boot-outer"]:diagnose({ status = "observed", code = "runtime-control" })
				assert_equal(#seen, count + 1, "runtime diagnostics remain live after the boot drain")
				assert_equal(seen[count + 1], "runtime-control")
				assert_equal(outer.diagnostics, original_hook, "caller config is not rewritten")
			end)
		end)
	end
	scene("runtime before tick control", function()
		with_boot("identity", function(facade, outer, clients)
			local seen = {}
			outer.diagnostics = function(issue) seen[#seen + 1] = issue.code end
			assert_true(facade.init(outer))
			clients["boot-outer"]:diagnose({ status = "observed", code = "before-tick" })
			assert_equal(#seen, 1, "runtime delivery does not wait for the boot drain")
			assert_equal(seen[1], "before-tick")
			facade.update(0)
			assert_equal(seen[2], "identity_changed")
			assert_equal(facade.snapshot().last_event_issue, "observed:before-tick")
		end)
	end)
	scene("failed reinit preserves pending", function()
		with_boot("identity", function(facade, outer)
			local calls = 0
			outer.diagnostics = function() calls = calls + 1 end
			assert_true(facade.init(outer))
			assert_equal(facade.init({}), false)
			assert_equal(calls, 0)
			facade.update(0)
			assert_equal(calls, 1, "failed init keeps the adopted client's pending hook")
			assert_equal(facade.get_anonymous_id(), "boot-outer-actor")
		end)
	end)
	for _, action in ipairs({ "shutdown", "replace" }) do
		scene("before tick " .. action, function()
			with_boot("both", function(facade, outer, clients, cfg)
				local calls = 0
				outer.diagnostics = function() calls = calls + 1 end
				assert_true(facade.init(outer))
				if action == "shutdown" then assert_true(facade.shutdown())
				else
					assert_true(facade.shutdown())
					assert_true(facade.init(cfg("boot-replacement")))
				end
				facade.update(0)
				assert_equal(calls, 0, "an unadopted client's pending boot hooks are discarded")
			end)
		end)
	end
	for _, constructor in ipairs({ "facade new", "core new" }) do
		scene(constructor .. " control", function()
			with_boot("both", function(facade, outer, clients)
				local seen = {}
				outer.diagnostics = function(issue) seen[#seen + 1] = issue.code end
				local client
				if constructor == "facade new" then client = assert(facade.new(outer))
				else client = assert(require("shardpilot.client").new(outer)) end
				assert_equal(#seen, 2, "standalone construction still delivers before returning")
				assert_equal(seen[1], "platform_unmapped")
				assert_equal(seen[2], "identity_changed")
				assert_equal(client:snapshot().last_event_issue, "dropped:identity_changed")
				assert_equal(facade.get_anonymous_id(), "boot-previous-actor", "new never adopts the singleton")
			end, true)
		end)
	end
	scene("invalid config control", function()
		with_boot("platform", function(facade, outer)
			outer.diagnostics = 42
			local ok, err = facade.init(outer)
			assert_equal(ok, false)
			assert_equal(err, "invalid_diagnostics")
			assert_equal(facade.get_anonymous_id(), nil, "invalid first init adopts no client")
		end)
	end)
	scene("deferred core drain once", function()
		with_boot("both", function(facade, outer)
			local calls = 0
			outer.diagnostics = function() calls = calls + 1 end
			local client, err, flush = require("shardpilot.client").new(outer, true)
			assert_true(client, err)
			assert_equal(calls, 0, "internal deferred construction invokes no host hooks")
			assert_true(type(flush) == "function")
			flush()
			assert_equal(calls, 2)
			flush()
			assert_equal(calls, 2, "the construction delivery handle is consumed once")
		end)
	end)
	scene("nested init keeps its pending hook", function()
		with_boot("identity", function(facade, outer, clients, cfg)
			local seen = {}
			outer.diagnostics = function(issue)
				seen[#seen + 1] = issue.code
				local nested = cfg("boot-nested", function(next_issue)
					seen[#seen + 1] = next_issue.code
				end)
				nested.platform = "synthetic-unmapped"
				assert_true(facade.shutdown())
				assert_true(facade.init(nested))
			end
			assert_true(facade.init(outer))
			facade.update(0)
			assert_equal(#seen, 1, "nested init does not deliver in the old drain")
			assert_equal(facade.get_anonymous_id(), "boot-nested-actor")
			facade.update(0)
			assert_equal(#seen, 2, "outer drain preserves the replacement's pending hook")
			assert_equal(seen[2], "platform_unmapped")
		end)
	end)
	scene("shutdown callback cannot replace a closing client", function()
		with_boot("identity", function(facade, outer, clients, cfg)
			local request = http.request
			local attempted, shutdown_ok, nested_ok, nested_code = false, nil, nil, nil
			http.request = function(url, method, callback, headers, body)
				local events = json.decode(body).events
				local outcomes = {}
				for _, event in ipairs(events) do
					outcomes[#outcomes + 1] = { event_id = event.event_id, status = "rejected", code = "shutdown-reentry" }
				end
				callback(nil, nil, { status = 202, response = json.encode({ rejected = #events, events = outcomes }) })
			end
			local ok, err = pcall(function()
				outer.diagnostics = function(issue)
					if issue.code == "identity_changed" then
						assert_true(facade.track("boot_activity", { synthetic = true }))
						shutdown_ok = facade.shutdown()
					elseif issue.code == "shutdown-reentry" and not attempted then
						attempted = true
						nested_ok, nested_code = facade.init(cfg("boot-nested"))
					end
				end
				assert_true(facade.init(outer))
				facade.update(0)
				assert_true(attempted, "real shutdown publish response invoked the host hook")
				assert_true(shutdown_ok)
				assert_equal(nested_ok, false)
				assert_equal(nested_code, "already_initialized")
				assert_equal(clients["boot-nested"], nil, "response hook cannot construct a replacement")
				assert_equal(facade.get_anonymous_id(), nil, "completed shutdown releases ownership")
				assert_true(facade.init(cfg("boot-nested")))
			end)
			http.request = request
			assert_true(ok, err)
		end)
	end)

	scene("positive reentrant update counts one frame", function()
		with_boot("both", function(facade, outer, clients)
			local calls = 0
			outer.diagnostics = function(issue)
				if issue.code == "platform_unmapped" then calls = calls + 1; facade.update(0.75) end
			end
			assert_true(facade.init(outer))
			facade.update(0.25)
			assert_equal(calls, 1, "reentrant host hook really ran")
			assert_equal(clients["boot-outer"].frame_seconds, 0.25, "nested update must not add frame time")
			facade.update(0.5)
			assert_equal(clients["boot-outer"].frame_seconds, 0.75, "later ordinary updates still pump")
		end)
	end)
	scene("drain finishes before reentrant publish", function()
		with_boot("both", function(facade, outer)
			outer.flush_interval_seconds = 0.5
			local at_second_hook, boot_calls = nil, 0
			outer.diagnostics = function(issue)
				if issue.code == "platform_unmapped" then boot_calls = boot_calls + 1; facade.update(1)
				elseif issue.code == "identity_changed" then boot_calls = boot_calls + 1; at_second_hook = #requests end
			end
			assert_true(facade.init(outer))
			assert_true(facade.track("boot_publish", { synthetic = true }))
			facade.update(0.5)
			assert_equal(boot_calls, 2)
			assert_equal(at_second_hook, 0, "nested update cannot publish before boot delivery finishes")
			assert_equal(#requests, 1, "outer update publishes after the drain")
			local found = 0
			for _, event in ipairs(json.decode(requests[1].body).events) do
				if event.event_name == "boot_publish" then found = found + 1 end
			end
			assert_equal(found, 1, "the real tracked event was published")
		end)
	end)
	scene("nested update cannot drain replacement", function()
		with_boot("identity", function(facade, outer, clients, cfg)
			local calls = 0
			outer.diagnostics = function()
				local nested = cfg("boot-nested", function() calls = calls + 1 end)
				nested.platform = "synthetic-unmapped"
				assert_true(facade.shutdown())
				assert_true(facade.init(nested))
				facade.update(0.75)
			end
			assert_true(facade.init(outer))
			facade.update(0.25)
			assert_equal(calls, 0, "replacement's boot drain waits for an ordinary update")
			assert_equal(clients["boot-nested"].frame_seconds, 0)
			facade.update(0.5)
			assert_equal(calls, 1)
			assert_equal(clients["boot-nested"].frame_seconds, 0.5)
		end)
	end)
	for _, kind in ipairs({ "platform", "both" }) do
		scene("failed shutdown aborts " .. kind, function()
			with_boot(kind, function(facade, outer, clients)
				local save = sys.save
				local boot_calls, first_ok, first_err, pending_after_failure = 0, nil, nil, false
				outer.diagnostics = function(issue)
					if issue.code == "platform_unmapped" or issue.code == "identity_changed" then
						boot_calls = boot_calls + 1
						if boot_calls == 1 then
							next_status = 500
							sys.save = function(path, value)
								if path:sub(-6) == "-spool" then return false end
								return save(path, value)
							end
							first_ok, first_err = facade.shutdown()
							pending_after_failure = clients["boot-outer"].in_flight_batch ~= nil
							sys.save = save
							next_status = 202
						else facade.shutdown() end
					end
				end
				assert_true(facade.init(outer))
				assert_true(facade.track("boot_pending", { synthetic = true }))
				facade.update(0.75)
				assert_equal(first_ok, true, "the shutdown is taken and closes by its deadline")
				assert_true(pending_after_failure, "failed shutdown retained the undurable batch")
				assert_true(#requests > 0, "shutdown ran the real publisher")
				assert_equal(boot_calls, 1, "failed shutdown also stops remaining boot hooks")
				assert_equal(clients["boot-outer"].frame_seconds, 0, "failed shutdown aborts this update pump")
				assert_equal(clients["boot-outer"].initialized, true, "failed shutdown leaves retryable client installed")
				assert_equal(facade.get_anonymous_id(), "boot-outer-actor")
				facade.update(0)
				assert_equal(boot_calls, 1, "aborted boot issues never replay")
			end)
		end)
	end
	scene("a refused shutdown keeps the client and its boot delivery", function()
		with_boot("both", function(facade, outer, clients)
			local seen, refusals = {}, {}
			outer.diagnostics = function(issue)
				seen[#seen + 1] = issue.code
				if #seen == 1 then
					refusals[1] = { facade.shutdown(1, {}) }
					refusals[2] = { facade.shutdown(0) }
				end
			end
			assert_true(facade.init(outer))
			facade.update(0)
			assert_equal(refusals[1][1], false); assert_equal(refusals[1][2], "invalid_callback")
			assert_equal(refusals[2][1], false); assert_equal(refusals[2][2], "invalid_timeout_seconds")
			assert_equal(#seen, 2, "the boot delivery goes on after a refused shutdown")
			assert_equal(clients["boot-outer"].initialized, true, "nothing was torn down")
			assert_equal(facade.get_anonymous_id(), "boot-outer-actor", "the module keeps its client")
		end)
	end)
	local failed = 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.body)
		if not ok then failed = failed + 1 end
		print("init diagnostic scene " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	assert_equal(failed, 0, "init diagnostic scene failures")
end)()

-- Compare the real publisher output with the retained handler capture.
;(function()
	local file = assert(io.open("test/golden/analytics-vocabulary.json", "rb"))
	local capture = json.decode(file:read("*a"))
	file:close()
	assert_equal(#capture, 35, "complete vocabulary capture")
	local fallback
	for _, row in ipairs(capture) do
		if row.name == "canonical/other" then fallback = row.published[1].platform end
	end
	assert_true(fallback ~= nil, "captured fallback witness")
	local passed, failed = 0, 0
	local function observe(actual, expected, name)
		if actual == expected then passed = passed + 1
		else failed = failed + 1; print("vocabulary mismatch: " .. name) end
	end
	local detected = sys.get_sys_info
	sys.get_sys_info = function() return { system_name = "synthetic-unsupported" } end
	for _, row in ipairs(capture) do
		if row.status == "accepted" and row.country == "" then
			local expected = row.published[1].platform
			if expected == "" then expected = fallback end
			for _, restored in ipairs({ false, true }) do
				reset()
				storage.reset()
				local _, restore = install_stub_sys_storage()
				assert_true(storage.save(identity_scope, {
					anonymous_id = "synthetic-vocabulary-actor", consent_analytics = "granted",
				}))
				local options = config_mode_a({
					ingest_url = "https://ingest.example.invalid", platform = row.platform,
					flush_interval_seconds = 9999,
				})
				local client = assert(sdk.new(options))
				assert_true(client:session_start())
				local event_id, event_ts = client.queue.items[1].event_id, client.queue.items[1].event_ts
				if restored then
					assert_true(client:persist(), "current client writes the replay fixture")
					client:finish_teardown()
					storage.reset()
					client = assert(sdk.new(options))
				end
				assert_true(client:flush())
				assert_equal(#requests, 1, "real publisher called once")
				assert_equal(requests[1].method, "POST", "real publisher method")
				local batch = json.decode(requests[1].body)
				assert_equal(#batch.events, 1, "real publisher carries one event")
				local sent = batch.events[1]
				observe(sent.platform, expected, row.name .. (restored and "/spool" or "/fresh"))
				assert_equal(sent.source, row.published[1].source, "source default witness")
				assert_equal(sent.country, nil, "country default remains omitted")
				if restored then
					assert_equal(sent.event_id, event_id, "restored event identity")
					assert_equal(sent.event_ts, event_ts, "restored event time")
				end
				restore()
			end
		end
	end
	-- An unset detector result uses the same fallback; known detection is retained.
	for _, entry in ipairs({ { "synthetic-unsupported", fallback }, { "Linux", "linux" } }) do
		sys.get_sys_info = function() return { system_name = entry[1] } end
		reset(); storage.reset(); seed_granted_consent()
		local client = assert(sdk.new(config_mode_a({ ingest_url = "https://ingest.example.invalid" })))
		assert_true(client:session_start()); assert_true(client:flush())
		observe(json.decode(requests[1].body).events[1].platform, entry[2], "detected/" .. entry[1])
	end
	sys.get_sys_info = detected
	storage.reset()
	print(string.format("Captured vocabulary: %d passed, %d failed", passed, failed))
	assert_equal(passed + failed, 60, "all captured and detected cases executed")
	assert_equal(failed, 0, "captured vocabulary matches actual publisher")
end)()

-- The singleton owns its client until teardown succeeds; construction reserves
-- that ownership before invoking configuration or storage hooks.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function fresh(run)
		reset(); storage.reset()
		local facade = require("test.inspect_client").wrap(dofile("shardpilot/sdk.lua"))
		local core = require "shardpilot.client"
		local real_new, real_load, calls = core.new, storage.load, 0
		core.new = function(...)
			calls = calls + 1
			return real_new(...)
		end
		local ok, err = pcall(run, facade, function() return calls end)
		core.new = real_new
		storage.load = real_load
		storage.reset()
		assert_true(ok, err)
	end
	local function cfg(actor)
		return config({ app_key = "synthetic-init", anonymous_id = actor })
	end
	scene("identity getter has a nullable value shape", function()
		fresh(function(facade)
			assert_equal(facade.get_anonymous_id(), nil, "no identity before init")
			assert_true(facade.init(cfg("synthetic-first")))
			assert_equal(facade.get_anonymous_id(), "synthetic-first")
			assert_true(facade.shutdown())
			assert_equal(facade.get_anonymous_id(), nil, "no identity after shutdown")
		end)
	end)
	scene("live client refuses replacement before constructing", function()
		fresh(function(facade, calls)
			assert_true(facade.init(cfg("synthetic-first")))
			local ok, code = facade.init(cfg("synthetic-replacement"))
			assert_equal(ok, false, "live client cannot be orphaned")
			assert_equal(code, "already_initialized")
			assert_equal(calls(), 1, "refusal does not construct a replacement")
			assert_equal(facade.get_anonymous_id(), "synthetic-first")
			ok, code = facade.init({})
			assert_equal(ok, false)
			assert_equal(code, "already_initialized", "ownership refusal precedes config validation")
			assert_equal(calls(), 1)
			assert_true(facade.shutdown())
			assert_true(facade.init(cfg("synthetic-next")), "completed shutdown releases the facade")
			assert_equal(calls(), 2)
			assert_equal(facade.get_anonymous_id(), "synthetic-next")
		end)
	end)
	scene("invalid first configuration releases construction", function()
		fresh(function(facade)
			local ok, code = facade.init({})
			assert_equal(ok, false)
			assert_equal(code, "ingest_url_required")
			assert_true(facade.init(cfg("synthetic-after-invalid")))
			assert_equal(facade.get_anonymous_id(), "synthetic-after-invalid")
		end)
	end)
	scene("reentrant construction cannot adopt another client", function()
		fresh(function(facade, calls)
			local entered, nested_ok, nested_code = false, nil, nil
			local real_load = storage.load
			storage.load = function(...)
				if not entered then
					entered = true
					nested_ok, nested_code = facade.init(cfg("synthetic-inner"))
				end
				return real_load(...)
			end
			assert_true(facade.init(cfg("synthetic-outer")))
			assert_true(entered, "real constructor reached the storage hook")
			assert_equal(nested_ok, false)
			assert_equal(nested_code, "already_initialized")
			assert_equal(calls(), 1)
			assert_equal(facade.get_anonymous_id(), "synthetic-outer")
		end)
	end)
	scene("throwing construction releases its reservation", function()
		fresh(function(facade)
			local real_load = storage.load
			storage.load = function() error("synthetic storage hook failed") end
			local ok, err = pcall(facade.init, cfg("synthetic-poison"))
			storage.load = real_load
			assert_equal(ok, false)
			assert_contains(tostring(err), "synthetic storage hook failed")
			assert_true(facade.init(cfg("synthetic-after-error")))
			assert_equal(facade.get_anonymous_id(), "synthetic-after-error")
		end)
	end)
	scene("a closing client keeps facade ownership until its close ends", function()
		fresh(function(facade, calls)
			local original = cfg("synthetic-pending")
			original.spool_enabled = false
			seed_granted_consent(original)
			assert_true(facade.init(original))
			assert_true(facade.session_start())
			next_status = 500
			local answer
			assert_true(facade.shutdown(nil, function(done, code) answer = { done, code } end), "the shutdown is taken")
			assert_true(#requests > 0, "real publisher ran")
			assert_equal(answer, nil, "the close still has work left")
			local ok, code = facade.init(cfg("synthetic-replacement"))
			assert_equal(ok, false)
			assert_equal(code, "already_initialized")
			assert_equal(calls(), 1)
			assert_equal(facade.get_anonymous_id(), "synthetic-pending")
			next_status = 202
			for _ = 1, 400 do
				if answer then break end
				facade.update(0.1)
			end
			assert_true(answer ~= nil, "the close ends by its deadline")
			assert_true(facade.init(cfg("synthetic-next")))
		end)
	end)
	scene("standalone construction does not replace the facade", function()
		fresh(function(facade)
			assert_true(facade.init(cfg("synthetic-default")))
			local other = assert(facade.new(config({ app_key = "synthetic-other", anonymous_id = "synthetic-independent" })))
			assert_equal(other:get_anonymous_id(), "synthetic-independent")
			assert_equal(facade.get_anonymous_id(), "synthetic-default")
		end)
	end)
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("facade ownership scene " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Facade ownership: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "facade ownership scene failures")
end)()

-- Consent reads expose the current decision without changing or delivering it.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function fresh(run)
		reset(); storage.reset()
		local facade = require("test.inspect_client").wrap(dofile("shardpilot/sdk.lua"))
		local options = config({ app_key = "synthetic-consent-getter", anonymous_id = "synthetic-reader" })
		local ok, err = pcall(run, facade, options)
		storage.reset()
		assert_true(ok, err)
	end
	local function read_only(read, expected)
		local before, saved = #requests, {}
		for _, name in ipairs({ "save", "save_consent_outbox", "save_consent_denial_marker", "clear_spool" }) do
			saved[name] = storage[name]
			storage[name] = function() error("consent read attempted storage write") end
		end
		local ok, err = pcall(function()
			assert_equal(read(), expected)
			assert_equal(read(), expected, "repeated read is stable")
			assert_equal(#requests, before, "getter does not dispatch")
		end)
		for name, original in pairs(saved) do storage[name] = original end
		assert_true(ok, err)
	end
	scene("uninitialized facade is unknown", function()
		fresh(function(facade)
			read_only(function() return facade.get_consent_state() end, "unknown")
		end)
	end)
	for _, api in ipairs({ "instance", "facade" }) do
		scene(api .. " live decisions and rejected input", function()
			fresh(function(facade, options)
				local client
				if api == "instance" then client = assert(facade.new(options))
				else assert_true(facade.init(options)) end
				local function call(method, ...)
					if client then return client[method](client, ...) end
					return facade[method](...)
				end
				local function read() return call("get_consent_state") end
				read_only(read, "unknown")
				for _, entry in ipairs({ { true, "granted" }, { false, "denied" }, { "denied_forced_minor", "denied_forced_minor" } }) do
					assert_true(call("set_consent", entry[1]))
					read_only(read, entry[2])
					local ok, code = call("set_consent", "synthetic-invalid")
					assert_equal(ok, false); assert_equal(code, "invalid_consent")
					read_only(read, entry[2])
				end
				assert_true(call("shutdown"))
				read_only(read, client and "denied_forced_minor" or "unknown")
			end)
		end)
		scene(api .. " restored decisions", function()
			for _, state in ipairs({ "unknown", "granted", "denied", "denied_forced_minor" }) do
				fresh(function(facade, options)
					assert_true(storage.save(record_scope(options), { anonymous_id = options.anonymous_id, consent_analytics = state }))
					local client
					if api == "instance" then client = assert(facade.new(options))
					else assert_true(facade.init(options)) end
					read_only(function()
						if client then return client:get_consent_state() end
						return facade.get_consent_state()
					end, state)
				end)
			end
		end)
	end
	scene("applied denial remains readable after failed purge", function()
		fresh(function(facade, options)
			local client = assert(facade.new(options))
			assert_true(client:set_consent(true))
			local real_clear = storage.clear_spool
			storage.clear_spool = function() return false end
			local ok, code, warning = client:set_consent(false)
			storage.clear_spool = real_clear
			assert_equal(ok, true); assert_equal(code, nil); assert_equal(warning, "spool_purge_failed")
			assert_true(require("test.inspect_client").state(client).spool_purge_pending, "real denial retains purge debt")
			read_only(function() return client:get_consent_state() end, "denied")
			assert_true(require("test.inspect_client").state(client).spool_purge_pending, "getter does not settle purge debt")
		end)
	end)
	scene("a closing client keeps the current facade state until its close ends", function()
		fresh(function(facade, options)
			options.spool_enabled = false
			seed_granted_consent(options)
			assert_true(facade.init(options)); assert_true(facade.session_start())
			next_status = 500
			local answer
			assert_true(facade.shutdown(nil, function(done, code) answer = { done, code } end))
			assert_true(#requests > 0, "real shutdown publisher ran")
			assert_equal(answer, nil, "the close still has work left")
			read_only(function() return facade.get_consent_state() end, "granted")
			next_status = 202
			for _ = 1, 400 do
				if answer then break end
				facade.update(0.1)
			end
			assert_true(answer ~= nil, "the close ends by its deadline")
			read_only(function() return facade.get_consent_state() end, "unknown")
		end)
	end)
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("consent getter scene " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Consent getter: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "consent getter scene failures")
end)()

-- Applied consent decisions carry warnings; forced-minor exclusion survives denial.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function fresh(api, run, mode)
		reset(); storage.reset()
		local _, restore = install_stub_sys_storage()
		local saved = {}
		for _, key in ipairs({ "save", "clear_spool", "save_consent_outbox", "save_consent_denial_marker" }) do
			saved[key] = storage[key]
		end
		local facade = require("test.inspect_client").wrap(dofile("shardpilot/sdk.lua"))
		local options = config({ app_key = "synthetic-consent-results", anonymous_id = "synthetic-actor" })
		if mode == "publishable" then options.token_provider = nil; options.publishable_key = "sp_ingest_synthetic" end
		local ok, err = pcall(function()
			local client
			if api == "instance" then client = assert(facade.new(options))
			else assert_true(facade.init(options)) end
			local function call(method, ...)
				if client then return client[method](client, ...) end
				return facade[method](...)
			end
			run(call, options, facade, saved, client)
		end)
		for key, original in pairs(saved) do storage[key] = original end
		restore(); storage.reset()
		assert_true(ok, err)
	end
	local function result(call, decision, applied, code, warning)
		local ok, err, warn = call("set_consent", decision)
		assert_equal(ok, applied, "decision applied result")
		assert_equal(err, code, "refusal code")
		assert_equal(warn, warning, "applied warning")
	end
	local function no_analytics()
		for _, request in ipairs(requests) do
			assert_not_contains(request.url, "/v1/events:batch")
			assert_not_contains(request.body or "", '"consent_forced_minor"')
		end
	end
	for _, api in ipairs({ "instance", "facade" }) do
		scene(api .. " healthy and refused controls", function()
			fresh(api, function(call)
				result(call, false, true)
				assert_equal(call("get_consent_state"), "denied")
				result(call, "invalid-synthetic", false, "invalid_consent")
				assert_equal(call("get_consent_state"), "denied")
				result(call, true, true)
				assert_true(call("track", "synthetic_granted_event"))
				assert_true(call("flush"))
				local dispatched = false
				for _, request in ipairs(requests) do
					if request.url:find("/v1/events:batch", 1, true) then dispatched = true end
				end
				assert_true(dispatched, "real analytics publisher ran in the passing control")
				assert_true(call("shutdown"))
				result(call, false, false, api == "instance" and "shutdown" or "not_initialized")
			end)
		end)
		for _, decision in ipairs({ true, false }) do
			scene(api .. " identity warning " .. tostring(decision), function()
				fresh(api, function(call)
					storage.save = function() return false end
					result(call, decision, true, nil, "consent_persist_failed")
					assert_equal(call("get_consent_state"), decision and "granted" or "denied")
					assert_true(#requests > 0, "actual consent receipt dispatch ran")
				end)
			end)
		end
		scene(api .. " outbox warning", function()
			fresh(api, function(call, options, _, saved)
				next_status = 500
				local plain_save = sys.save
				sys.save = function(path, record)
					if path:sub(-15) == "-consent-outbox" then return false end
					return plain_save(path, record)
				end
				result(call, false, true, nil, "consent_outbox_persist_failed")
				assert_equal(call("get_consent_state"), "denied")
				assert_true(#requests > 0, "actual receipt delivery attempted")
				sys.save = plain_save
				call("persist")
				assert_true(#storage.load_consent_outbox(record_scope(options)) > 0, "owed receipt becomes durable")
				no_analytics()
			end)
		end)
		for _, decision in ipairs({ false, "denied_forced_minor" }) do
			scene(api .. " purge warning " .. tostring(decision), function()
				fresh(api, function(call)
					result(call, true, true)
					storage.clear_spool = function() return false end
					result(call, decision, true, nil, "spool_purge_failed")
					assert_equal(call("get_consent_state"), decision == false and "denied" or decision)
					local ok, code = call("track", "synthetic_denied_event")
					assert_equal(ok, false); assert_equal(code, "consent_denied")
					call("flush"); no_analytics()
				end)
			end)
		end
		scene(api .. " ordinary purge refusal and recovery", function()
			fresh(api, function(call, _, _, saved)
				result(call, true, true)
				storage.clear_spool = function() return false end
				call("set_consent", false)
				result(call, true, false, "spool_purge_failed")
				assert_equal(call("get_consent_state"), "denied")
				no_analytics()
				local cleared = false
				storage.clear_spool = function(options)
					assert_equal(call("get_consent_state"), "denied", "purge runs before grant")
					cleared = true; return saved.clear_spool(options)
				end
				result(call, true, true)
				assert_true(cleared); assert_equal(call("get_consent_state"), "granted")
			end)
		end)
		scene(api .. " forced-minor refusal and ordinary denial", function()
			fresh(api, function(call, options, _, saved)
				storage.clear_spool = function() return false end
				call("set_consent", "denied_forced_minor")
				result(call, true, false, "consent_forced_minor")
				assert_equal(call("get_consent_state"), "denied_forced_minor")
				storage.clear_spool = saved.clear_spool
				result(call, true, false, "consent_forced_minor")
				call("flush")
				result(call, true, false, "consent_forced_minor")
				result(call, false, true)
				assert_equal(call("get_consent_state"), "denied_forced_minor")
				assert_equal(storage.load(record_scope(options)).consent_analytics, "denied_forced_minor", "ordinary denial keeps persisted state")
				result(call, true, false, "consent_forced_minor")
				no_analytics()
			end)
		end)
	end
	for _, witness in ipairs({ "identity", "marker", "receipt" }) do
		for _, prior in ipairs({ "unknown", "denied", "granted" }) do
		scene(witness .. " retains forced-minor state over " .. prior .. " after denial and restart", function()
			fresh("instance", function(call, options, facade, saved)
				if prior ~= "unknown" then result(call, prior == "granted", true) end
				if witness ~= "identity" then storage.save = function() return false end end
				if witness == "receipt" then storage.save_consent_denial_marker = function() return false end end
				next_status = witness == "receipt" and 500 or 202
				call("set_consent", "denied_forced_minor")
				local applied = call("set_consent", false)
				assert_equal(applied, true, "ordinary denial applies even if a write fails")
				assert_equal(call("get_consent_state"), "denied_forced_minor")
				for key, original in pairs(saved) do storage[key] = original end
				storage.reset(); reset()
				local restored = assert(facade.new(options))
				local ok, code = restored:set_consent(true)
				assert_equal(ok, false); assert_equal(code, "consent_forced_minor", witness .. " restores exclusion")
				assert_true(restored:get_consent_state() ~= "granted")
				assert_equal(restored.spool_purge_pending, false, "storage is healthy after restart")
				no_analytics()
			end)
		end)
	end
	end
	scene("ordinary receipt does not impose on unknown", function()
		fresh("instance", function(call, options, facade, saved)
			storage.save = function() return false end
			storage.save_consent_denial_marker = function() return false end
			next_status = 500; call("set_consent", false)
			for key, original in pairs(saved) do storage[key] = original end
			storage.reset(); reset()
			local restored = assert(facade.new(options))
			assert_equal(restored:get_consent_state(), "unknown", "ordinary receipt cannot manufacture an unknown actor's state")
			assert_true(restored:set_consent(true))
		end)
	end)
	scene("receipt exclusion hands off before its acknowledgement", function()
		fresh("instance", function(call, options, facade, saved)
			storage.save = function() return false end
			storage.save_consent_denial_marker = function() return false end
			next_status = 500; call("set_consent", "denied_forced_minor")
			call("set_consent", false)
			storage.save_consent_denial_marker = saved.save_consent_denial_marker
			storage.reset(); reset()
			local restored = assert(facade.new(options))
			assert_equal(restored:set_consent(true), false)
			assert_equal(#storage.load_consent_outbox(record_scope(options)), 0, "real receipt acknowledgement retired outbox")
			storage.save = saved.save
			storage.reset(); reset()
			local again = assert(facade.new(options))
			local ok, code = again:set_consent(true)
			assert_equal(ok, false); assert_equal(code, "consent_forced_minor", "marker survives receipt retirement")
			no_analytics()
		end)
	end)
	scene("forced-minor exclusion is scoped to the actor", function()
		fresh("instance", function(call, options, facade, _, client)
			assert_true(call("set_consent", "denied_forced_minor"))
			assert_true(call("set_consent", false))
			options.anonymous_id = "synthetic-other-actor"
			local other = assert(facade.restart(client, options))
			assert_equal(other:get_consent_state(), "unknown")
			assert_true(other:set_consent(true), "different actor does not inherit exclusion")
		end)
	end)
	for _, mode in ipairs({ "token", "publishable" }) do
		for _, ordinary_denial in ipairs({ false, true }) do
			for _, reboot in ipairs({ false, true }) do
				scene(mode .. " rotation after ordinary denial=" .. tostring(ordinary_denial) .. " restart=" .. tostring(reboot), function()
					fresh("instance", function(call, options, facade, _, client)
						result(call, "denied_forced_minor", true)
						if ordinary_denial then result(call, false, true) end
						assert_equal(#client.consent_outbox, 0, "A's receipt drained before rotation")
						assert_true(call("set_anonymous_id", "synthetic-actor-b"))
						local record = storage.load(record_scope(options))
						assert_equal(record.anonymous_id, "synthetic-actor-b")
						assert_equal(record.consent_analytics, nil, "A's state is not written under B")
						if reboot then
							options.anonymous_id = nil
							storage.reset(); reset()
							client = assert(facade.new(options))
						end
						assert_equal(client:get_consent_state(), "unknown", "replacement actor has no inherited restriction")
						local ok, code = client:set_consent(true)
						assert_true(ok, code)
						assert_equal(client:get_consent_state(), "granted")
					end, mode)
				end)
			end
		end
		scene(mode .. " same or invalid actor retains exclusion", function()
			fresh("instance", function(call, options)
				result(call, "denied_forced_minor", true)
				assert_true(call("set_anonymous_id", options.anonymous_id))
				result(call, true, false, "consent_forced_minor")
				local ok, code = call("set_anonymous_id", "")
				assert_equal(ok, false); assert_equal(code, "invalid_anonymous_id")
				result(call, true, false, "consent_forced_minor")
				assert_equal(storage.load(record_scope(options)).consent_analytics, "denied_forced_minor")
			end, mode)
		end)
	end
	scene("refused pending rotation retains exclusion", function()
		fresh("instance", function(call, options)
			next_status = 500
			result(call, "denied_forced_minor", true)
			local ok, code = call("set_anonymous_id", "synthetic-actor-b")
			assert_equal(ok, false); assert_equal(code, "events_pending")
			assert_equal(call("get_anonymous_id"), options.anonymous_id)
			result(call, true, false, "consent_forced_minor")
			assert_equal(storage.load(record_scope(options)).consent_analytics, "denied_forced_minor")
		end)
	end)
	for _, mode in ipairs({ "token", "publishable" }) do
		for _, api in ipairs({ "instance", "facade" }) do
			for _, pending in ipairs({ false, true }) do
				scene(mode .. " " .. api .. " repeated denial preserves receipt pending=" .. tostring(pending), function()
					fresh(api, function(call, options, facade)
						next_status = pending and 500 or 202
						result(call, "denied_forced_minor", true)
						local record = storage.load(record_scope(options))
						local count, sent = #storage.load_consent_outbox(record_scope(options)), #requests
						result(call, false, true)
						assert_equal(call("get_consent_state"), "denied_forced_minor")
						assert_equal(#storage.load_consent_outbox(record_scope(options)), count, "no new receipt retained")
						assert_equal(#requests, sent, "no new receipt dispatched")
						assert_equal(storage.load(record_scope(options)).consent_decision_seq, record.consent_decision_seq, "no new decision")
						result(call, true, false, "consent_forced_minor")
						storage.reset(); reset()
						local restored = assert(facade.new(options))
						assert_equal(restored:get_consent_state(), "denied_forced_minor", "disk state survives a fresh client")
						for _, request in ipairs(requests) do
							if request.url:find("/v1/consent", 1, true) then
								assert_contains(request.body, '"reason":"denied_forced_minor"', "retained receipt still names forced denial")
							end
						end
						local after_reload = #requests
						assert_true(restored:set_consent(false))
						assert_equal(restored:get_consent_state(), "denied_forced_minor")
						assert_equal(#requests, after_reload, "no post-reload replacement receipt")
						local ok, code = restored:set_consent(true)
						assert_equal(ok, false); assert_equal(code, "consent_forced_minor")
						no_analytics()
					end, mode)
				end)
			end
		end
	end
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("consent result scene " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Consent results: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "consent result scene failures")
end)()

-- Configuration rejects unsupported keys and non-string network labels before effects.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function fresh(run)
		reset(); storage.reset()
		local _, restore = install_stub_sys_storage()
		local counts = { reads = 0, writes = 0, tokens = 0 }
		local load, save = sys.load, sys.save
		sys.load = function(...) counts.reads = counts.reads + 1; return load(...) end
		sys.save = function(...) counts.writes = counts.writes + 1; return save(...) end
		local ok, err = pcall(run, counts)
		restore(); storage.reset()
		assert_true(ok, err)
	end
	local function options(kind, counts)
		if kind == "analytics" then
			return config({ app_key = "synthetic-config", anonymous_id = "synthetic-actor", token_provider = function(cb)
				counts.tokens = counts.tokens + 1; cb("synthetic-fixture", nil, nil)
			end })
		end
		return { crash_url = "http://localhost:8080", app_key = "synthetic-config-crash", crash_key = "synthetic-fixture", previous_crash_capture_enabled = false }
	end
	local function facade(kind) return require("test.inspect_client").wrap(dofile(kind == "analytics" and "shardpilot/sdk.lua" or "shardpilot/crash.lua"), true) end
	local function refused(module, api, opts, code, counts)
		local ok, err = module[api](opts)
		assert_equal(not not ok, false, "constructor must refuse")
		assert_equal(err, code)
		assert_equal(counts.reads, 0, "no storage read before refusal")
		assert_equal(counts.writes, 0, "no storage write before refusal")
		assert_equal(counts.tokens, 0, "no token callback before refusal")
		assert_equal(#requests, 0, "no HTTP before refusal")
	end
	for _, kind in ipairs({ "analytics", "crash" }) do
		for _, api in ipairs({ "new", "init" }) do
			for _, entry in ipairs({ { "arbitrary", "synthetic_unknown_option" }, { "typo", "diagnositcs" }, { "empty", "" }, { "numeric", 1 }, { "boolean", false }, { "table", {} }, { "other-plane", kind == "analytics" and "crash_url" or "workspace_id" } }) do
				scene(kind .. " " .. api .. " unknown " .. entry[1], function()
					fresh(function(counts)
						local opts = options(kind, counts); opts[entry[2]] = true
						refused(facade(kind), api, opts, "unknown_config_key", counts)
					end)
				end)
			end
			scene(kind .. " " .. api .. " raw keys ignore pairs masking", function()
				fresh(function(counts)
					local opts = options(kind, counts); opts.synthetic_hidden_key = true
					setmetatable(opts, { __pairs = function() return next, {}, nil end })
					refused(facade(kind), api, opts, "unknown_config_key", counts)
				end)
			end)
			scene(kind .. " " .. api .. " supported key census", function()
				fresh(function(counts)
					local opts = options(kind, counts)
					local extra
					if kind == "analytics" then
						extra = {
							publishable_key = "sp_ingest_synthetic",
							app_url = "http://localhost:8081", remote_config_enabled = true,
							user_id = "synthetic-user",
							app_version = "1.0",
							app_build = "1",
							source = "client",
							consent_kind_emission_enabled = false,
							request_compression_enabled = false,
							platform = "linux",
							transport = "websocket",
							experiments_enabled = true,
							remote_config_attributes_enabled = true,
							diagnostics = function() end,
							rejection_capacity = 8,
							batch_size = 10,
							buffer_size = 20,
							flush_interval_seconds = 5,
							session_timeout_seconds = 30,
							http_timeout_seconds = 2,
							token_refresh_lead_seconds = 0.1,
							spool_enabled = false,
							spool_max_events = 50,
							spool_max_bytes = 4096,
						}
					else
						extra = {
							app_version = "1.0",
							app_build = "1",
							crash_component = "synthetic-component",
							platform = "Linux",
							crash_sample_every = 1,
							crash_http_timeout_seconds = 2,
							diagnostics = function() end,
							sampler = function() return true end,
							anonymous_id = function() return "synthetic-actor" end,
							session_id = function() return "synthetic-session" end,
							crash_hooks_enabled = false,
						}
					end
					for key, value in pairs(extra) do opts[key] = value end
					local count = 0; for _ in pairs(opts) do count = count + 1 end
					assert_equal(count, kind == "analytics" and 30 or 15, "all supported caller keys are exercised")
					local ok, err = facade(kind)[api](opts); assert_true(ok, err)
					assert_true(counts.reads > 0, "real accepted constructor reached storage")
				end)
			end)
			scene(kind .. " " .. api .. " invalid known field control", function()
				fresh(function(counts)
					local opts = options(kind, counts); local key = kind == "analytics" and "ingest_url" or "crash_url"; opts[key] = 12
					refused(facade(kind), api, opts, "invalid_" .. key, counts)
				end)
			end)
		end
	end
	for _, api in ipairs({ "new", "init" }) do
		for _, entry in ipairs({ { "false", false }, { "true", true }, { "number", 4 }, { "object", { synthetic = "object" } }, { "function", function() end }, { "thread", coroutine.create(function() end) } }) do
			scene("analytics " .. api .. " invalid transport " .. entry[1], function()
				fresh(function(counts)
					local opts = options("analytics", counts); opts.transport = entry[2]
					refused(facade("analytics"), api, opts, "invalid_transport", counts)
				end)
			end)
		end
		for _, label in ipairs({ "omitted", "", "websocket", "synthetic-protocol" }) do
			scene("analytics " .. api .. " transport wire control " .. label, function()
				fresh(function(counts)
					local opts = options("analytics", counts); if label ~= "omitted" then opts.transport = label end
					local mod = facade("analytics"); local client, err = mod[api](opts); assert_true(client, err)
					local function call(name, ...) if api == "new" then return client[name](client, ...) end; return mod[name](...) end
					assert_true(call("set_consent", true)); assert_true(call("session_start")); call("observe_ping_ms", 12); assert_true(call("flush"))
					local found = false
					for _, request in ipairs(requests) do
						if request.url:find("/v1/events:batch", 1, true) and request.body:find('"event_name":"network_summary"', 1, true) then
							found = true
							if label == "omitted" then assert_not_contains(request.body, '"transport":')
							else assert_contains(request.body, '"transport":' .. encode_string(label)) end
						end
					end
					assert_true(found, "real client emitted network summary")
				end)
			end)
		end
	end
	for _, kind in ipairs({ "analytics", "crash" }) do
		for _, api in ipairs({ "new", "init" }) do
			scene(kind .. " " .. api .. " ignores stateful inherited options", function()
				fresh(function(counts)
					local opts = options(kind, counts)
					local reads = 0
					setmetatable(opts, { __index = function()
						reads = reads + 1
						if reads > 1 then return {} end
					end })
					local ok, err = facade(kind)[api](opts); assert_true(ok, err)
					assert_equal(reads, 0, "only raw entries supply configuration")
					assert_true(counts.reads > 0, "real constructor reached storage")
				end)
			end)
			scene(kind .. " " .. api .. " inherited required fields are absent", function()
				fresh(function(counts)
					local inherited = options(kind, counts)
					local reads = 0
					local opts = setmetatable({}, { __index = function(_, key)
						reads = reads + 1
						if reads > 1 then return {} end
						return inherited[key]
					end })
					refused(facade(kind), api, opts, kind == "analytics" and "ingest_url_required" or "crash_url_required", counts)
					assert_equal(reads, 0, "required fields cannot invoke __index")
				end)
			end)
		end
	end
	for _, api in ipairs({ "new", "init" }) do
		scene("analytics " .. api .. " stateful transport never reaches wire", function()
			fresh(function(counts)
				local opts = options("analytics", counts)
				local reads = 0
				setmetatable(opts, { __index = function(_, key)
					if key == "transport" then
						reads = reads + 1
						if reads > 1 then return { synthetic = "object" } end
					end
				end })
				local mod = facade("analytics"); local client, err = mod[api](opts); assert_true(client, err)
				local function call(name, ...) if api == "new" then return client[name](client, ...) end; return mod[name](...) end
				assert_true(call("set_consent", true)); assert_true(call("session_start")); call("observe_ping_ms", 12); assert_true(call("flush"))
				local found = false
				for _, request in ipairs(requests) do
					if request.url:find("/v1/events:batch", 1, true) and request.body:find('"event_name":"network_summary"', 1, true) then
						found = true; assert_not_contains(request.body, '"transport":')
					end
				end
				assert_true(found, "real client emitted network summary")
			end)
		end)
		scene("analytics " .. api .. " actor snapshot precedes storage callbacks", function()
			fresh(function(counts)
				local opts = options("analytics", counts)
				local load = sys.load
				sys.load = function(...)
					opts.anonymous_id = "synthetic-replaced-actor"
					return load(...)
				end
				local mod = facade("analytics"); local client, err = mod[api](opts); assert_true(client, err)
				local actor = api == "new" and client:get_anonymous_id() or mod.get_anonymous_id()
				assert_equal(actor, "synthetic-actor", "constructor keeps the actor captured at entry")
				assert_true(counts.reads > 0, "storage callback really ran")
			end)
		end)
	end
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("config validation scene " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Config validation: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "config validation scene failures")
end)()

-- Notice identifiers belong to each decision and survive its receipt lifecycle.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function notice()
		return { notice_version = "nv_2026_10_1", notice_locale = "en", policy_version = "pv_2026_10_1" }
	end
	local function receipt()
		for i = #requests, 1, -1 do
			if requests[i].url:find("/v1/consent", 1, true) then return json.decode(requests[i].body), requests[i].body end
		end
		error("real consent request was not emitted")
	end
	local function tuple_equal(actual, expected)
		for _, key in ipairs({ "notice_version", "notice_locale", "policy_version" }) do
			assert_equal(actual[key], expected and expected[key] or nil, key)
		end
		assert_equal(actual.notice, nil, "notice text is never sent")
	end
	local function new_public(opts)
		return require("test.inspect_client").track(assert(dofile("shardpilot/sdk.lua").new(opts)))
	end
	local function fresh(api, mode, run)
		reset(); storage.reset()
		local _, restore = install_stub_sys_storage()
		next_status = 200; next_response_body = '{"recorded":true,"replayed":false}'
		local opts = config({ app_key = "synthetic-notice", anonymous_id = "synthetic-actor" })
		if mode == "publishable" then opts.token_provider = nil; opts.publishable_key = "sp_ingest_synthetic" end
		local mod = dofile("shardpilot/sdk.lua")
		local client = require("test.inspect_client").track(assert(mod[api](opts)), mod)
		local function call(name, ...)
			if api == "new" then return client[name](client, ...) end
			return mod[name](...)
		end
		local ok, err = pcall(run, call, opts, mod, api == "new" and client or nil)
		restore(); storage.reset(); assert_true(ok, err)
	end
	local malformed = {
		{ "missing-notice", { notice_locale = "en", policy_version = "p1" } },
		{ "missing-locale", { notice_version = "n1", policy_version = "p1" } },
		{ "missing-policy", { notice_version = "n1", notice_locale = "en" } },
		{ "empty-version", { notice_version = "", notice_locale = "en", policy_version = "p1" } },
		{ "long-version", { notice_version = string.rep("n", 65), notice_locale = "en", policy_version = "p1" } },
		{ "text-version", { notice_version = "notice text", notice_locale = "en", policy_version = "p1" } },
		{ "invalid-policy", { notice_version = "n1", notice_locale = "en", policy_version = false } },
		{ "locale-separators", { notice_version = "n1", notice_locale = "en--US", policy_version = "p1" } },
		{ "locale-underscore", { notice_version = "n1", notice_locale = "en_US", policy_version = "p1" } },
		{ "long-locale", { notice_version = "n1", notice_locale = "x-abcdefgh-abcdefgh-abcdefgh-abcdefg", policy_version = "p1" } },
		{ "non-table", "synthetic notice text" },
	}
	for _, api in ipairs({ "new", "init" }) do
		for _, mode in ipairs({ "publishable", "token" }) do
			for _, decision in ipairs({ true, false, "denied_forced_minor" }) do
				for _, supplied in ipairs({ true, false }) do
					scene(api .. " " .. mode .. " " .. tostring(decision) .. " tuple=" .. tostring(supplied), function()
						fresh(api, mode, function(call)
							local tuple = supplied and notice() or nil
							local ok, code, warning = call("set_consent", decision, tuple)
							assert_equal(ok, true); assert_equal(code, nil); assert_equal(warning, nil)
							local payload = receipt(); tuple_equal(payload, tuple)
							assert_equal(payload.categories.analytics, decision == true)
							assert_equal(payload.reason, decision == "denied_forced_minor" and decision or nil)
						end)
					end)
				end
				for _, invalid in ipairs(malformed) do
					scene(api .. " " .. mode .. " " .. tostring(decision) .. " malformed " .. invalid[1], function()
						fresh(api, mode, function(call, opts)
							local before = storage.load(record_scope(opts)); local wire_before = #requests
							local ok, code, warning = call("set_consent", decision, invalid[2])
							if decision == true then
								assert_equal(ok, false); assert_equal(code, "consent_notice_invalid"); assert_equal(warning, nil)
								assert_equal(call("get_consent_state"), "unknown")
								assert_equal(#requests, wire_before, "refused grant emits nothing")
								assert_equal(encode_value(storage.load(record_scope(opts))), encode_value(before), "refused grant preserves identity")
							else
								assert_equal(ok, true); assert_equal(code, nil); assert_equal(warning, "consent_notice_invalid")
								assert_equal(call("get_consent_state"), decision == false and "denied" or decision)
								tuple_equal(receipt(), nil)
							end
						end)
					end)
				end
			end
		end
	end
	for _, mode in ipairs({ "publishable", "token" }) do
		scene(mode .. " retry and disk reload preserve decision tuple", function()
			fresh("new", mode, function(call, opts, _, client)
				next_status = 500; next_response_body = "{}"
				local tuple = notice(); assert_true(call("set_consent", false, tuple))
				local first = receipt(); tuple_equal(first, notice())
				tuple.notice_version = "synthetic-changed"; tuple.notice_locale = "fr"; tuple.policy_version = "synthetic-changed"
				socket.now = socket.now + 60; client:update(0)
				local retry = receipt(); tuple_equal(retry, notice()); assert_equal(retry.idempotency_key, first.idempotency_key)
				storage.reset(); requests = {}; next_status = 200; next_response_body = '{"recorded":true,"replayed":false}'
				new_public(opts)
				local restored = receipt(); tuple_equal(restored, notice()); assert_equal(restored.idempotency_key, first.idempotency_key)
			end)
		end)
		scene(mode .. " forced-minor ordinary denial preserves original tuple", function()
			fresh("new", mode, function(call, opts)
				next_status = 500; next_response_body = "{}"
				assert_true(call("set_consent", "denied_forced_minor", notice()))
				tuple_equal(receipt(), notice())
				local before = encode_value(storage.load_consent_outbox(record_scope(opts))); local wire_before = #requests
				assert_true(call("set_consent", false, { notice_version = "invalid-partial" }))
				assert_equal(#requests, wire_before); assert_equal(call("get_consent_state"), "denied_forced_minor")
				assert_equal(encode_value(storage.load_consent_outbox(record_scope(opts))), before)
			end)
		end)
	end
	for _, locale in ipairs({ "zz", "abcd", "en-foobar", "zh-Hant-TW", "de-1901", "en-u-ca-gregory", "i-klingon", "sgn-BE-FR", "en-GB-oed", "x-abcdefgh-abcdefgh-abcdefgh-abcdef" }) do
		scene("grammar-only locale " .. locale, function()
			fresh("new", "token", function(call)
				local tuple = notice(); tuple.notice_locale = locale
				local ok, code, warning = call("set_consent", false, tuple)
				assert_equal(ok, true); assert_equal(code, nil); assert_equal(warning, nil)
				tuple_equal(receipt(), tuple)
			end)
		end)
	end
	for _, locale in ipairs({ "-en", "en-", "e", "abcdefghi", "en-12", "abcd-efg", "en-US-Latn", "en-abc-def-ghi-jkl", "en-abcde-ABCDE", "en-a-foo-A-bar", "en-u", "en-x", "x" }) do
		scene("malformed locale grammar " .. locale, function()
			fresh("new", "token", function(call)
				local tuple = notice(); tuple.notice_locale = locale
				local ok, code = call("set_consent", true, tuple)
				assert_equal(ok, false); assert_equal(code, "consent_notice_invalid")
				local applied, err, warning = call("set_consent", false, tuple)
				assert_equal(applied, true); assert_equal(err, nil); assert_equal(warning, "consent_notice_invalid")
				tuple_equal(receipt(), nil)
			end)
		end)
	end
	for _, locale in ipairs({ "EN-lAtN-us", "en-abc-def-ghi-Latn-123-1994", "en-a-foo-b-bar-x-a", "x-a", "abcde", "en-1234" }) do
		scene("locale branches and version bounds " .. locale, function()
			fresh("new", "token", function(call)
				local tuple = { notice_version = string.rep("n", 64), notice_locale = locale, policy_version = "_" }
				assert_true(call("set_consent", false, tuple)); tuple_equal(receipt(), tuple)
			end)
		end)
	end
	scene("notice carrier rejects text and inherited fields", function()
		fresh("new", "token", function(call)
			local tuple = notice(); tuple.notice = "synthetic text"
			local ok, code = call("set_consent", true, tuple)
			assert_equal(ok, false); assert_equal(code, "consent_notice_invalid")
			local reads = 0
			local inherited = setmetatable({}, { __index = function() reads = reads + 1; return "en" end })
			ok, code = call("set_consent", true, inherited)
			assert_equal(ok, false); assert_equal(code, "consent_notice_invalid"); assert_equal(reads, 0)
		end)
	end)
	scene("snapshot precedes persistence callback mutation", function()
		fresh("new", "token", function(call)
			local tuple = notice(); local save = sys.save
			local called = false
			sys.save = function(...)
				called = true; tuple.notice_version = "synthetic-mutated"
				return save(...)
			end
			assert_true(call("set_consent", false, tuple)); assert_true(called)
			tuple_equal(receipt(), notice())
		end)
	end)
	scene("later decisions cannot relabel retained receipts", function()
		fresh("new", "token", function(call, opts)
			next_status = 500; next_response_body = "{}"
			assert_true(call("set_consent", false, notice()))
			local next_notice = notice(); next_notice.notice_version = "synthetic-next"
			assert_true(call("set_consent", false, next_notice))
			local retained = storage.load_consent_outbox(record_scope(opts))
			assert_equal(#retained, 2); tuple_equal(retained[1], notice()); tuple_equal(retained[2], next_notice)
			assert_not_equal(retained[1].idempotency_key, retained[2].idempotency_key)
		end)
	end)
	scene("corrupt durable tuple is not rewritten under the old key", function()
		fresh("new", "token", function(call, opts)
			next_status = 500; next_response_body = "{}"
			assert_true(call("set_consent", false, notice()))
			local load = sys.load
			sys.load = function(...)
				local record = load(...)
				if type(record) == "table" and record.receipts and record.receipts[1] then
					record.receipts[1].notice_locale = nil
				end
				return record
			end
			storage.reset(); requests = {}
			local restored = new_public(opts)
			assert_equal(#requests, 0, "corrupted tuple must not be resent without provenance")
			assert_true(require("test.inspect_client").state(restored).consent_outbox_unreadable, "existing malformed-receipt hold applies")
		end)
	end)
	scene("accepted server golden request and response bytes", function()
		fresh("new", "token", function()
			local function read(path) local f = assert(io.open(path)); local data = f:read("*a"); f:close(); return data end
			local expected = read("test/golden/consent-notice-request.json")
			local payload = json.decode(expected)
			local clock, id = require "shardpilot.clock", require "shardpilot.id"
			local old_time, old_id = clock.iso_utc, id.uuid_v7
			clock.iso_utc = function() return payload.decided_at end
			id.uuid_v7 = function() return payload.idempotency_key end
			local ok, err = pcall(function()
				local client = new_public(config({
					workspace_key = payload.workspace_key, app_key = payload.app_key, environment_key = payload.environment_key,
					anonymous_id = payload.actor_identifier, consent_kind_emission_enabled = true,
				}))
				next_status = 200; next_response_body = read("test/golden/consent-notice-response.json")
				assert_true(client:set_consent(false, notice()))
				local _, body = receipt(); assert_equal(body, expected, "wire must match the accepted server bytes")
				assert_equal(#require("test.inspect_client").state(client).consent_outbox, 0, "accepted response acknowledged the real receipt")
			end)
			clock.iso_utc, id.uuid_v7 = old_time, old_id
			assert_true(ok, err)
		end)
	end)
	for _, api in ipairs({ "new", "init" }) do
		for _, fault in ipairs({ "identity", "purge", "outbox", "purge+identity" }) do
			scene(api .. " notice with " .. fault .. " warning and recovery", function()
				fresh(api, "token", function(call)
					local save, clear, disk = storage.save, storage.clear_spool, sys.save
					if fault == "identity" or fault == "purge+identity" then storage.save = function() return false end end
					if fault == "purge" or fault == "purge+identity" then storage.clear_spool = function() return false end end
					if fault == "outbox" then
						next_status = 500; next_response_body = "{}"
						sys.save = function(path, record)
							if path:sub(-15) == "-consent-outbox" then return false end
							return disk(path, record)
						end
					end
					local ok, code, warning = call("set_consent", false, { notice_version = "partial" })
					storage.save, storage.clear_spool, sys.save = save, clear, disk
					assert_equal(ok, true); assert_equal(code, nil)
					local expected = fault == "identity" and "consent_persist_failed" or
						(fault == "outbox" and "consent_outbox_persist_failed" or "spool_purge_failed")
					assert_equal(warning, expected, "single-slot priority")
					assert_equal(call("get_consent_state"), "denied"); tuple_equal(receipt(), nil)
					next_status = 200; next_response_body = '{"recorded":true,"replayed":false}'
					socket.now = socket.now + 60
					ok, code, warning = call("set_consent", false, { notice_version = "partial" })
					assert_equal(ok, true); assert_equal(code, nil); assert_equal(warning, "consent_notice_invalid", "notice warning reappears after recovery")
				end)
			end)
		end
	end
	for _, api in ipairs({ "new", "init" }) do
		for _, decision in ipairs({ true, false }) do
			for _, value in ipairs({ "strict-fallback/1", "build+7/patch_1", string.rep("v", 64), "space value", string.rep("v", 65) }) do
				scene(api .. " policy version " .. value .. " decision=" .. tostring(decision), function()
					fresh(api, "token", function(call)
						local tuple = { notice_version = value, notice_locale = "en", policy_version = value }
						local valid = value ~= "space value" and #value <= 64
						local ok, code, warning = call("set_consent", decision, tuple)
						if not valid and decision then
							assert_equal(ok, false); assert_equal(code, "consent_notice_invalid")
							assert_equal(#requests, 0, "invalid version grant has no wire effect")
						else
							assert_equal(ok, true); assert_equal(code, nil)
							assert_equal(warning, not valid and "consent_notice_invalid" or nil)
							tuple_equal(receipt(), valid and tuple or nil)
						end
					end)
				end)
			end
		end
	end
	for _, granted in ipairs({ true, false }) do
		scene("actual example unsigned-policy golden stays closed decision=" .. tostring(granted), function()
			reset(); storage.reset()
			local _, restore = install_stub_sys_storage()
			local saved, globals = {}, {}
			for _, name in ipairs({ "shardpilot.sdk", "shardpilot.crash", "shardpilot.platform", "shardpilot.consent_policy" }) do saved[name] = package.loaded[name] end
			for _, name in ipairs({ "init", "update", "final", "on_message", "on_input", "host_age_band", "present_consent_notice", "window", "print" }) do globals[name] = _G[name] end
			local request = http.request
			local ok, err = pcall(function()
				local file = assert(io.open("test/golden/consent-policy-resolved.json", "rb"))
				local body = file:read("*a"); file:close()
				-- Only scope is adapted to the shipped example; identifier bytes stay exact.
				body = body:gsub('"ws_1"', '"workspace-example"'):gsub('"app_1"', '"app-example"'):gsub('"env_1"', '"develop"')
				http.request = function(url, method, callback, headers, payload)
					requests[#requests + 1] = { url = url, body = payload }
					local response = url:find("/api/cp/v1/consent/policy", 1, true) and body or '{"recorded":true,"replayed":false}'
					callback(nil, nil, { status = 200, response = response })
				end
				package.loaded["shardpilot.consent_policy"] = dofile("shardpilot/consent_policy.lua")
				package.loaded["shardpilot.sdk"] = dofile("shardpilot/sdk.lua")
				package.loaded["shardpilot.platform"] = { detect = function() return "windows" end }
				package.loaded["shardpilot.crash"] = { shutdown = function() return true end }
				window = { set_listener = function() end }
				local logs, answer, init_calls = {}, nil, 0
				local actual_sdk = package.loaded["shardpilot.sdk"]
				local actual_init = actual_sdk.init
				actual_sdk.init = function(...)
					init_calls = init_calls + 1
					return actual_init(...)
				end
				print = function(...) local parts = {}; for i = 1, select("#", ...) do parts[i] = tostring(select(i, ...)) end; logs[#logs + 1] = table.concat(parts, " ") end
				assert(loadfile("examples/minimal/main.script"))()
				host_age_band = function() return "adult" end
				present_consent_notice = function(_, callback)
					answer = callback
					callback(granted)
				end
				init(nil); update(nil, 0)
				assert_equal(init_calls, 0, "unknown restrictions must stop real SDK initialization")
				assert_equal(answer, nil, "an unsigned plan must not open the notice flow")
				assert_equal(#requests, 1, "only the policy request is sent; no receipt or SDK wire")
				assert_true(table.concat(logs, " "):find("operation restrictions are unknown; no lane opened", 1, true) ~= nil,
					"the example must report its unknown restriction set")
			end)
			http.request = request
			for _, name in ipairs({ "shardpilot.sdk", "shardpilot.crash", "shardpilot.platform", "shardpilot.consent_policy" }) do package.loaded[name] = saved[name] end
			for _, name in ipairs({ "init", "update", "final", "on_message", "on_input", "host_age_band", "present_consent_notice", "window", "print" }) do _G[name] = globals[name] end
			restore(); storage.reset(); assert_true(ok, err)
		end)
	end
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("consent notice scene " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Consent notice: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "consent notice scene failures")
end)()

-- Replacing a live session admits its end and the new start as one boundary.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function events()
		local out = {}
		for _, request in ipairs(requests) do
			if request.url:find("events:batch", 1, true) then
				for _, event in ipairs(json.decode(request.body).events or {}) do out[#out + 1] = event end
			end
		end
		return out
	end
	local function fresh(api, options, run, consent)
		reset(); storage.reset()
		local _, restore = install_stub_sys_storage()
		local facade = require("test.inspect_client").wrap(dofile("shardpilot/sdk.lua"))
		local client = assert(facade[api](config(options)))
		local function call(name, ...)
			if api == "new" then return client[name](client, ...) end
			return facade[name](...)
		end
		local ok, err = pcall(function()
			if consent ~= "unknown" then
				next_status = 200; next_response_body = '{"recorded":true,"replayed":false}'
				assert_true(call("set_consent", consent ~= "denied"))
			end
			next_status = 202; next_response_body = '{"accepted":100}'
			run(call)
		end)
		restore(); storage.reset(); assert_true(ok, err)
	end
	for _, api in ipairs({ "new", "init" }) do
		for _, lazy in ipairs({ false, true }) do
			scene(api .. " " .. (lazy and "lazy" or "explicit") .. " replacement wire", function()
				fresh(api, {}, function(call)
					assert_true(call(lazy and "track" or "session_start", lazy and "synthetic-play" or nil))
					local old_id = call("get_session_id")
					assert_true(call("session_start", { label = "synthetic-new" }))
					local new_id = call("get_session_id"); assert_not_equal(new_id, old_id)
					call("flush"); local wire = events()
					assert_equal(#wire, 3, "replacement must add exactly end+start")
					assert_equal(wire[2].event_name, "app.session_ended"); assert_equal(wire[2].props.reason, "session_start")
					assert_equal(wire[2].session_id, old_id); assert_equal(wire[2].session_sequence, 2)
					assert_equal(wire[3].event_name, "app.session_started"); assert_equal(wire[3].session_id, new_id)
					assert_equal(wire[3].session_sequence, 1); assert_equal(wire[3].props.label, "synthetic-new")
					assert_equal(wire[2].event_ts, wire[3].event_ts, "replacement has one boundary instant")
				end)
			end)
		end
		for _, timing in ipairs({ { delta = -30 }, { delta = 0 }, { delta = 30 }, { delta = -30, again = true } }) do
			scene(api .. " replacement clock delta " .. timing.delta .. (timing.again and " then rollback again" or ""), function()
				fresh(api, {}, function(call)
					local gettime, previous_now = socket.gettime, socket.now
					socket.gettime = function() return socket.now end
					local ok, err = pcall(function()
						socket.now = 1700000000
						assert_true(call("session_start")); local old_id = call("get_session_id")
						socket.now = socket.now + 60
						assert_true(call("track", "synthetic-last-activity"))
						socket.now = socket.now + timing.delta
						assert_true(call("session_start"))
						-- Observe the captured boundary after the delivery clock recovers.
						socket.now = math.max(socket.now, 1700000060)
						call("flush"); local wire = events()
						assert_equal(#wire, 4); assert_equal(wire[2].event_name, "synthetic-last-activity")
						assert_equal(wire[3].event_name, "app.session_ended"); assert_equal(wire[3].session_id, old_id)
						assert_true(wire[3].event_ts >= wire[2].event_ts, "replacement end must not predate old activity")
						assert_equal(wire[3].event_ts, os.date("!%Y-%m-%dT%H:%M:%S.000Z", 1700000060 + math.max(0, timing.delta)))
						assert_equal(wire[4].event_name, "app.session_started"); assert_equal(wire[4].event_ts, wire[3].event_ts)
						assert_equal(wire[3].session_sequence, 3); assert_equal(wire[4].session_sequence, 1)
						if timing.again then
							socket.now = socket.now - 120
							assert_true(call("session_start"))
							socket.now = math.max(socket.now, 1700000060)
							call("flush"); wire = events()
							assert_equal(#wire, 6); assert_equal(wire[5].session_id, wire[4].session_id)
							assert_equal(wire[5].event_name, "app.session_ended")
							assert_true(wire[5].event_ts >= wire[4].event_ts, "replacement must retain the clamped start high-water mark")
							assert_equal(wire[6].event_ts, wire[5].event_ts)
						end
					end)
					socket.gettime, socket.now = gettime, previous_now; assert_true(ok, err)
				end)
			end)
		end
		scene(api .. " one free slot refuses whole pair then retry", function()
			fresh(api, { buffer_size = 2, batch_size = 2 }, function(call)
				assert_true(call("session_start")); local old_id = call("get_session_id")
				local ok, code = call("session_start")
				assert_equal(ok, false, "one slot cannot admit a two-event boundary"); assert_equal(code, "queue_full")
				assert_equal(call("get_session_id"), old_id); call("flush")
				assert_equal(#events(), 1, "refusal queues neither boundary event")
				assert_true(call("session_start")); call("flush"); local wire = events()
				assert_equal(#wire, 3); assert_equal(wire[2].session_id, old_id)
				assert_equal(wire[2].session_sequence, 2, "refusal consumes no old sequence")
				assert_equal(wire[2].props.reason, "session_start"); assert_equal(wire[3].session_sequence, 1)
			end)
		end)
		scene(api .. " capacity one retains session and explicit end control", function()
			fresh(api, { buffer_size = 1, batch_size = 1 }, function(call)
				assert_true(call("session_start")); local old_id = call("get_session_id")
				local ok, code = call("session_start"); assert_equal(ok, false); assert_equal(code, "queue_full")
				call("flush"); ok, code = call("session_start")
				assert_equal(ok, false, "even empty capacity one cannot fit the pair"); assert_equal(code, "queue_full")
				assert_equal(call("get_session_id"), old_id)
				assert_true(call("session_end", "synthetic-explicit-end")); call("flush")
				local wire = events(); assert_equal(#wire, 2)
				assert_equal(wire[2].props.reason, "synthetic-explicit-end"); assert_equal(wire[2].session_sequence, 2)
				assert_true(call("session_start")); call("flush"); assert_equal(#events(), 3)
			end)
		end)
		scene(api .. " replaced summaries retain their old session under pressure", function()
			fresh(api, { buffer_size = 3, batch_size = 3 }, function(call)
				assert_true(call("session_start")); local old_id = call("get_session_id")
				call("observe_ping_ms", 42)
				assert_true(call("session_start")); local new_id = call("get_session_id")
				call("flush"); call("flush"); local summaries, ends = 0, 0
				for _, event in ipairs(events()) do
					if event.event_name == "network_summary" then
						summaries = summaries + 1; assert_equal(event.session_id, old_id)
						assert_equal(event.session_sequence, 3, "summary follows its old session end")
					elseif event.event_name == "app.session_ended" then ends = ends + 1 end
				end
				assert_equal(ends, 1); assert_equal(summaries, 1, "retained summary delivered exactly once")
				assert_equal(call("get_session_id"), new_id)
			end)
		end)
		scene(api .. " invalid props leave old session untouched", function()
			fresh(api, {}, function(call)
				assert_true(call("session_start")); local old_id = call("get_session_id"); call("flush")
				local cyclic = {}; cyclic.self = cyclic
				local ok, code = call("session_start", cyclic); assert_equal(ok, false); assert_equal(code, "invalid_props")
				assert_equal(call("get_session_id"), old_id); call("flush"); assert_equal(#events(), 1)
				assert_true(call("session_end", "synthetic-control")); call("flush")
				assert_equal(events()[2].session_sequence, 2)
			end)
		end)
		for _, consent in ipairs({ "unknown", "denied" }) do
			scene(api .. " " .. consent .. " emits no session boundary", function()
				fresh(api, {}, function(call)
					local ok, code = call("session_start"); assert_equal(ok, false); assert_equal(code, "consent_" .. consent)
					call("flush"); assert_equal(#events(), 0)
				end, consent)
			end)
		end
		scene(api .. " no open session end is a no-op", function()
			fresh(api, {}, function(call)
				assert_true(call("session_end")); call("flush"); assert_equal(#events(), 0)
				assert_true(call("session_start")); call("flush"); assert_equal(#events(), 1)
			end)
		end)
		scene(api .. " expired pause keeps idle boundary", function()
			local previous = window; window = { WINDOW_EVENT_ICONFIED = "synthetic-background" }
			local ok, err = pcall(function()
				fresh(api, { session_timeout_seconds = 10, platform = "linux" }, function(call)
					assert_true(call("session_start")); local old_id = call("get_session_id")
					call("on_window_event", "synthetic-background"); socket.now = socket.now + 11
					assert_true(call("session_start")); call("flush"); local wire = events()
					assert_equal(#wire, 4)
					assert_equal(wire[2].event_name, "app.backgrounded")
					assert_equal(wire[2].session_id, old_id)
					assert_equal(wire[3].props.reason, "idle_timeout")
					assert_equal(wire[3].session_id, old_id); assert_equal(wire[4].event_name, "app.session_started")
				end)
			end)
			window = previous; assert_true(ok, err)
		end)
	end
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("session replacement " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Session replacement: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "session replacement failures")
end)()

-- Public names are refused before queue, spool or session work; typed producers
-- keep their dedicated admission path. Exercise the client and facade APIs.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function fresh(api, run, consent)
		reset(); storage.reset()
		local _, restore = install_stub_sys_storage()
		local facade = require("test.inspect_client").wrap(dofile("shardpilot/sdk.lua"))
		local client = assert(facade[api](config()))
		local function call(name, ...)
			if api == "new" then return client[name](client, ...) end
			return facade[name](...)
		end
		local ok, err = pcall(function()
			if consent ~= "unknown" then
				next_status = 200; next_response_body = '{"recorded":true,"replayed":false}'
				assert_true(call("set_consent", consent ~= "denied"))
			end
			reset()
			run(call)
		end)
		restore(); storage.reset(); assert_true(ok, err)
	end
	local reserved = {
		"experiment_exposure", "experiment_outcome", "governed_action_result",
		"app_runtime_ping", "monitor_evaluation_recorded", "llm_usage",
		"support_assistant_feedback", "ad_impression_revenue", "session_started", "session_ended",
	}
	local names = {}
	for _, name in ipairs(reserved) do
		for _, spelling in ipairs({ name, "app." .. name, " \t\n\v\f\rapp." .. name .. "\r\n\v\f\t " }) do
			names[#names + 1] = { spelling, "reserved_event_name" }
		end
	end
	for _, name in ipairs({ "", " ", "\t\r\n\v\f" }) do
		names[#names + 1] = { name, "event_name_required" }
	end
	for _, name in ipairs({
		"ordinary_control", "app.screen_view", "level_start", "level_complete", "level_fail",
		"perf_summary", "network_summary", "purchase", "economy_tx", "Session_started",
		"APP.session_started", "app.app.session_started", "app. session_started", "session_started_suffix",
		"\194\160session_started\194\160",
	}) do names[#names + 1] = { name, nil, name } end
	names[#names + 1] = { "\t ordinary_control \r\n", nil, "ordinary_control" }
	for _, api in ipairs({ "new", "init" }) do
		for i, entry in ipairs(names) do
			scene(api .. " name " .. i, function()
				fresh(api, function(call)
					local summary = entry[1] == "perf_summary" or entry[1] == "network_summary"
					if summary then assert_true(call("session_start")) end
					local before = call("snapshot")
					local session = call("get_session_id")
					local ok, code = call("track", entry[1], { probe = true })
					if entry[2] then
						assert_equal(ok, false, "reserved/empty name must be refused")
						assert_equal(code, entry[2], "stable name refusal")
						assert_equal(call("get_session_id"), session, "refusal must not open a session")
						local after = call("snapshot")
						assert_equal(after.dropped - before.dropped, 1, "one dropped event")
						assert_equal(after.last_error, entry[2], "name diagnostic")
						assert_equal(after.enqueued, before.enqueued, "refusal must not queue")
						assert_equal(after.spooled, before.spooled, "refusal must not spool")
						call("flush")
						assert_equal(#requests, 0, "refusal must not send")
						assert_equal(call("snapshot").failed_batches, before.failed_batches, "not a failed batch")
					else
						assert_true(ok, code)
						call("flush")
						assert_equal(#requests, 1, "ordinary event must reach transport")
						local events = json.decode(requests[1].body).events
						assert_equal(#events, summary and 2 or 1)
						assert_equal(events[#events].event_name, entry[3], "exact normalized wire name")
						assert_equal(call("snapshot").dropped, before.dropped)
					end
				end)
			end)
		end
		for _, consent in ipairs({ "unknown", "denied" }) do
			scene(api .. " consent " .. consent, function()
				fresh(api, function(call)
					for _, name in ipairs({ "app.session_started", " \t\r\n" }) do
						local before = call("snapshot")
						local ok, code = call("track", name)
						assert_equal(ok, false); assert_equal(code, "consent_" .. consent)
						assert_equal(call("snapshot").dropped - before.dropped, 1)
					end
					call("flush"); assert_equal(#requests, 0)
				end, consent)
			end)
		end
		scene(api .. " typed session", function()
			fresh(api, function(call)
				assert_true(call("session_start")); assert_true(call("session_end", "control"))
				call("flush"); local events = json.decode(requests[1].body).events
				assert_equal(#events, 2); assert_equal(events[1].event_name, "app.session_started")
				assert_equal(events[2].event_name, "app.session_ended")
			end)
		end)
		scene(api .. " typed ad revenue", function()
			fresh(api, function(call)
				assert_true(call("track_ad_impression_revenue", "impression-control", "network", 25, "USD"))
				call("flush"); local events = json.decode(requests[1].body).events
				assert_equal(#events, 1); assert_equal(events[1].event_name, "ad_impression_revenue")
			end)
		end)
	end
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("event name " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Event name admission: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "event name admission failures")
end)()

-- Host configuration uses one vocabulary and explicit consumer switches.
;(function()
	local public_sdk = require "shardpilot.sdk"
	local public_crash = require "shardpilot.crash"
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function options(kind)
		if kind == "crash" then return {
			crash_url = "http://localhost:8086", crash_key = "synthetic-crash-key",
			app_key = "synthetic-app", previous_crash_capture_enabled = false,
		} end
		return { ingest_url = "http://localhost:8080", workspace_key = "synthetic-ws",
			app_key = "synthetic-app", environment_key = "develop", publishable_key = "sp_ingest_synthetic" }
	end
	local function fresh(kind, api, opts, run)
		local mod = kind == "crash" and public_crash or public_sdk
		mod.shutdown(); reset(); storage.reset()
		local client, err = mod[api](opts); assert_true(client, err)
		local function call(name, ...)
			if api == "init" then return mod[name](...) end
			return client[name](client, ...)
		end
		local ok, failure = pcall(run, call, client)
		if api == "init" then mod.shutdown() else client:shutdown() end
		assert_true(ok, failure)
	end
	local removed = {
		analytics = { api_key = "sp_ingest_synthetic", remote_config_url = "http://localhost:8081",
			publish_timeout_seconds = 2, token_refresh_lead_ms = 50 },
		crash = { crash_api_key = "synthetic-key", crash_ingest_url = "http://localhost:8086",
			crash_source = "synthetic-component", publish_timeout_seconds = 2, sample_every = 10,
			script_error_capture_enabled = false, capture_previous_on_boot = false },
	}
	for _, kind in ipairs({ "analytics", "crash" }) do
		for _, api in ipairs({ "new", "init" }) do
			for key, value in pairs(removed[kind]) do
				scene(kind .. " " .. api .. " rejects " .. key, function()
					local mod = kind == "crash" and public_crash or public_sdk
					mod.shutdown(); reset(); storage.reset()
					local opts = options(kind); opts[key] = value
					local result, err = mod[api](opts)
					assert_true(not result, "removed configuration must not construct a client")
					assert_equal(err, "unknown_config_key"); assert_equal(#requests, 0)
				end)
			end
			scene(kind .. " " .. api .. " canonical configuration dispatch", function()
				local opts = options(kind)
				if kind == "analytics" then opts.http_timeout_seconds = 1.25; opts.token_refresh_lead_seconds = 0.05
				else opts.crash_http_timeout_seconds = 1.25; opts.crash_sample_every = 1; opts.crash_component = "synthetic-component"; opts.crash_hooks_enabled = false end
				fresh(kind, api, opts, function(call)
					if kind == "analytics" then
						assert_true(call("set_consent", true)); requests = {}
						assert_true(call("track", "synthetic_event")); call("flush")
					else
						assert_true(call("emit_fatal", { exception = { type = "synthetic_error", reason = "synthetic failure" }, threads = { { id = "main", crashed = true, frames = { { ["function"] = "synthetic.update" } } } } }))
					end
					assert_equal(#requests, 1, "the real transport must run")
					assert_contains(requests[1].url, kind == "analytics" and "http://localhost:8080/" or "http://localhost:8086/")
					assert_equal(requests[1].options.timeout, 1.25)
					assert_equal(requests[1].headers.Authorization, "Bearer " .. (kind == "analytics" and "sp_ingest_synthetic" or "synthetic-crash-key"))
				end)
			end)
		end
	end

	for _, enabled in ipairs({ false, true }) do
		scene("app origin does not imply remote config " .. tostring(enabled), function()
			local opts = options("analytics"); opts.app_url = "http://localhost:8081"; opts.remote_config_enabled = enabled
			fresh("analytics", "new", opts, function(call)
				next_status = 200; next_response_body = '{"version":"synthetic","values":{}}'
				local ok, err = call("fetch_remote_config", function() end)
				if enabled then assert_equal(#requests, 1); assert_contains(requests[1].url, "http://localhost:8081/config/v1/")
				else assert_equal(ok, false); assert_equal(err, "remote_config_not_configured"); assert_equal(#requests, 0) end
			end)
		end)
	end
	for _, custom in ipairs({ false, true }) do
		scene("zero crash sampling, custom=" .. tostring(custom), function()
			local opts = options("crash"); opts.crash_sample_every = 0
			local sampled = 0
			if custom then opts.sampler = function() sampled = sampled + 1; return true end end
			fresh("crash", "new", opts, function(call)
				local event = { exception = { type = "synthetic_error" }, threads = { { id = "main", crashed = true, frames = { { ["function"] = "synthetic.update" } } } } }
				call("emit", event); assert_equal(#requests, 0, "zero sends no non-fatal reports")
				assert_equal(sampled, 0, "zero does not call a custom sampler")
				assert_true(call("emit_fatal", event)); assert_equal(#requests, 1, "fatal bypasses zero sampling")
			end)
		end)
	end
	scene("refresh lead is seconds", function()
		local opts = options("analytics"); opts.publishable_key = nil; opts.token_refresh_lead_seconds = 60
		local calls, expiry = 0, 0
		opts.token_provider = function(done)
			calls = calls + 1; expiry = socket.now * 1000 + 120000; done("synthetic-token", expiry)
		end
		fresh("analytics", "new", opts, function(call)
			assert_true(call("set_consent", true)); assert_equal(calls, 1)
			assert_true(call("track", "control")); call("flush"); assert_equal(calls, 1, "fresh token control")
			socket.now = (expiry - 30000) / 1000
			assert_true(call("track", "refresh")); call("flush")
			assert_equal(calls, 2, "60 seconds refreshes 30 seconds before expiry")
		end)
	end)
	scene("remote-config enablement requires an address", function()
		local opts = options("analytics"); opts.remote_config_enabled = true
		local client, err = public_sdk.new(opts); assert_equal(client, nil); assert_equal(err, "remote_config_requires_app_url")
	end)
	scene("remote-config switch is boolean", function()
		local opts = options("analytics"); opts.remote_config_enabled = 1
		local client, err = public_sdk.new(opts); assert_equal(client, nil); assert_equal(err, "invalid_remote_config_enabled")
	end)
	scene("experiments do not require remote config enabled", function()
		local opts = options("analytics"); opts.app_url = "http://localhost:8081"; opts.experiments_enabled = true
		fresh("analytics", "new", opts, function(call)
			assert_true(call("set_consent", true)); requests = {}
			call("fetch_remote_config", function() end); assert_equal(#requests, 0, "remote config defaults off")
			call("fetch_experiment_assignment", "synthetic-experiment", {}, function() end)
			assert_equal(#requests, 1); assert_contains(requests[1].url, "http://localhost:8081/")
		end)
	end)
	scene("consent-policy origin uses the application name", function()
		local policy = require "shardpilot.consent_policy"
		local ctx = { app_url = "https://policy.example", workspace_key = "synthetic-ws", app_key = "synthetic-app",
			environment_key = "develop", app_version = "1", locale = "en", platform = "windows" }
		local ok, err = policy.validate_context(ctx); assert_true(ok, err)
		ctx.endpoint = "https://policy.example"
		assert_equal(policy.validate_context(ctx), false, "old context key must be refused")
	end)
	for _, key in ipairs({ "consent_receipt_outbox", "consent_state_denied_forced_minor", "experiments_assignment", "experiments_age_band" }) do
		scene("capability control " .. key, function() assert_equal(public_sdk.supports(key), true) end)
	end
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("host surface " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Host surface: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "host surface failures")
end)()

-- Public schema surface: exercise the real constructors and HTTP dispatch.
;(function()
	local scenes = {}
	local function scene(name, run) scenes[#scenes + 1] = { name = name, run = run } end
	local function fresh(api, mode, run)
		sdk.shutdown()
		reset(); storage.reset(); seed_granted_consent()
		local opts = mode == "publishable" and config_mode_a() or config()
		local client = assert(sdk[api](opts))
		local function call(method, ...)
			if api == "init" then return sdk[method](...) end
			return client[method](client, ...)
		end
		local ok, err = pcall(run, call)
		if api == "init" then sdk.shutdown() else client:shutdown() end
		reset(); storage.reset()
		assert_true(ok, err)
	end
	for _, api in ipairs({ "new", "init" }) do
		for _, mode in ipairs({ "publishable", "token" }) do
			scene(api .. " " .. mode .. " batch omits declaration", function()
				fresh(api, mode, function(call)
					assert_true(call("identify", "synthetic-user"))
					assert_true(call("track", "synthetic_event"))
					assert_true(call("flush"))
					assert_equal(#requests, 1)
					local request = requests[1]
					assert_contains(request.url, "/v1/events:batch")
					assert_equal(json.decode(request.body).events[1].event_name, "synthetic_event")
					assert_equal(request.headers.Authorization, "Bearer " ..
						(mode == "publishable" and "sp_ingest_publishable_key" or "client-token-placeholder"))
					assert_equal(request.headers["X-ShardPilot-Schema-Revision"], nil, "batch must omit declaration")
					assert_not_contains(request.body, "schema_revision")
				end)
			end)
			scene(api .. " " .. mode .. " consent control", function()
				fresh(api, mode, function(call)
					assert_true(call("set_consent", true))
					assert_equal(#requests, 1)
					assert_contains(requests[1].url, "/v1/consent")
					assert_equal(requests[1].headers["X-ShardPilot-Schema-Revision"], nil)
				end)
			end)
		end
		for index, value in ipairs({ false, "", "sha256:" .. string.rep("ab", 32), true, 42, {} }) do
			scene(api .. " refuses removed setting " .. index .. " (" .. type(value) .. ")", function()
				sdk.shutdown(); reset(); storage.reset()
				local called = 0
				local opts = config({ schema_revision = value, token_provider = function() called = called + 1 end })
				local client, err = sdk[api](opts)
				if client then
					if api == "init" then sdk.shutdown() else client:shutdown() end
				end
				if api == "init" then assert_equal(client, false, "removed setting must refuse init")
				else assert_equal(client, nil, "removed setting must refuse construction") end
				assert_equal(err, "unknown_config_key", "removed setting uses unknown-key refusal")
				assert_equal(called, 0); assert_equal(#requests, 0)
			end)
		end
	end
	scene("capability census", function()
		assert_equal(sdk.supports("schema_revision_declaration"), false, "declaration capability must be false")
		for _, name in ipairs({ "consent_receipt_outbox", "consent_state_denied_forced_minor",
			"experiments_assignment", "experiments_age_band" }) do
			assert_equal(sdk.supports(name), true, name)
		end
		assert_equal(sdk.supports("SCHEMA_REVISION_DECLARATION"), false)
		assert_equal(sdk.supports("synthetic_unknown"), false)
		assert_equal(sdk.supports(nil), false)
	end)
	scene("no exported revision module", function()
		local source = io.open("shardpilot/schema_revision.lua", "r")
		if source then source:close() end
		assert_equal(source, nil, "default revision module must be absent")
	end)
	scene("conflict diagnostics without obsolete advice", function()
		fresh("new", "token", function(call)
			next_status = 409
			next_response_body = '{"error":{"code":"schema_revision_mismatch","message":"synthetic refusal"}}'
			assert_true(call("track", "synthetic_event"))
			local lines, old_print = {}, print
			print = function(line) lines[#lines + 1] = line end
			local executed, result = pcall(call, "flush", { include_summaries = false })
			print = old_print
			assert_true(executed, result); assert_equal(result, false)
			assert_equal(#requests, 1)
			assert_equal(call("snapshot").last_error, "http_409:schema_revision_mismatch")
			assert_equal(call("snapshot").dropped, 1)
			assert_equal(#lines, 0, "no advice for a removed setting")
		end)
	end)
	local passed, failed = 0, 0
	for _, entry in ipairs(scenes) do
		local ok, err = pcall(entry.run)
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("schema surface " .. entry.name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	print(string.format("Schema surface: %d passed, %d failed", passed, failed))
	assert_equal(failed, 0, "schema surface failures")
end)()


-- Public instance handles expose only the documented operations.
;(function()
 local passed, failed = 0, 0
 local function scene(name, run)
  reset(); storage.reset()
  local original_sys = sys
  local ok, err = pcall(run)
  sys = original_sys; storage.reset()
  if ok then passed=passed+1 else failed=failed+1 end
  print("client-boundary "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 for _, kind in ipairs({"analytics", "crash"}) do
  scene(kind.." public handle", function()
   local public = require(kind=="analytics" and "shardpilot.sdk" or "shardpilot.crash")
   local cfg = kind=="analytics" and config() or {
    crash_url="http://localhost:8086", crash_key="synthetic-crash-key", app_key="synthetic"}
   local client=assert(public.new(cfg))
   assert_true(client.config==nil and client.stats==nil and client.remote_config==nil and client.experiments==nil,
    "implementation state must not escape")
   assert_true(getmetatable(client)==nil, "no implementation metatable")
   local count=0
   for name in pairs(client) do
    assert_true(type(client[name])=="function" and type(public[name])=="function", "supported operations only: "..name)
    assert_true(name~="new" and name~="init" and name~="supports", "instance operations only")
    count=count+1
   end
   local expected=0
   for name,value in pairs(public) do
    if type(value)=="function" and name~="new" and name~="init" and name~="supports" then
     assert_equal(type(client[name]),"function","missing public operation: "..name);expected=expected+1
    end
   end
   assert_equal(count,expected,"complete public operation census")
   local snapshot=client:snapshot();snapshot.last_error="synthetic mutation"
   assert_not_equal(client:snapshot().last_error,"synthetic mutation","snapshot is a value")
   assert_true(client:shutdown())
  end)
 end
 for _, module in ipairs({{"shardpilot.client","Client"},{"shardpilot.crash.client","Client"},
  {"shardpilot.experiments","Experiments"},{"shardpilot.remote_config","RemoteConfig"}}) do
  scene(module[1].." class private",function() assert_equal(require(module[1])[module[2]],nil,"implementation class not exported") end)
 end
 scene("public flush takes only a timeout and a callback",function()
  seed_granted_consent()
  local client=assert(require("shardpilot.sdk").new(config()))
  assert_true(client:session_start());client:observe_ping_ms(25)
  local refused,code=client:flush({include_summaries=false})
  assert_equal(refused,false);assert_equal(code,"invalid_timeout_seconds","implementation options are not a timeout")
  assert_true(client:flush())
  local found=false
  for _, request in ipairs(requests) do if request.body and request.body:find('"network_summary"',1,true) then found=true end end
  assert_true(found,"public flush includes summaries")
  assert_true(client:shutdown())
 end)
 for _, kind in ipairs({"analytics", "crash"}) do
  scene(kind.." unknown-key control", function()
   local module=require(kind=="analytics" and "shardpilot.sdk" or "shardpilot.crash")
   local cfg=kind=="analytics" and config() or {crash_url="http://localhost:8086",crash_key="synthetic-crash-key",app_key="synthetic"}
   cfg.synthetic_unknown=true
   local client,err=module.new(cfg);assert_equal(client,nil);assert_equal(err,"unknown_config_key")
  end)
 end
 scene("capability control",function() assert_equal(require("shardpilot.sdk").supports("schema_revision_declaration"),false) end)
 print(string.format("Public handles: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"public handle scenes")
end)()

-- Token settlement and shared storage scope boundaries.
;(function()
 local passed, failed = 0, 0
 local function scene(name, run)
  reset(); storage.reset()
  local original_sys = sys
  local ok, err = pcall(run)
  sys = original_sys; storage.reset()
  if ok then passed=passed+1 else failed=failed+1 end
  print("client-boundary "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 for _, reply in ipairs({{"valid","synthetic-late-token",nil,nil},{"empty","",nil,nil},
  {"error",nil,nil,"synthetic failure"},{"bad-expiry","synthetic-late-token","bad",nil}}) do
  scene("closed token "..reply[1],function()
   local held, calls
   calls=0
   local client=assert(require("shardpilot.client").new(config({token_provider=function(callback)calls=calls+1;held=callback end})))
   client:refresh_token();assert_equal(calls,1,"real provider called");assert_equal(type(held),"function")
   assert_true(client:shutdown());assert_equal(client.initialized,false)
   local before=json.encode(client:snapshot());local wakes=0
   client.wake_pending_publish_work=function()wakes=wakes+1 end
   held(reply[2],reply[3],reply[4])
   assert_equal(client.token,nil,"closed client must not install token")
   assert_equal(client.token_expires_at_ms,nil,"closed client must not install expiry")
   assert_equal(json.encode(client:snapshot()),before,"closed completion must not change diagnostics")
   assert_equal(wakes,0,"closed completion must not wake work")
   assert_equal(client.token_request_in_flight,false,"completion settles the in-flight marker")
  end)
 end
 scene("live token control",function()
  local held
  local client=assert(require("shardpilot.client").new(config({token_provider=function(callback)held=callback end})))
  client:refresh_token();held("synthetic-live-token",nil,nil)
  assert_equal(client.token,"synthetic-live-token","live completion still installs")
  assert_true(client:shutdown())
 end)
 for _, workspace in ipairs({"synthetic",false}) do
 for _, durable in ipairs({false,true}) do
  for _, pair in ipairs({{"com.game","com_game"},{"Game","game"},{"a/b","a_b"},{"a.b","a%2eb"}}) do
   scene((workspace and "workspace " or "app-only ")..(durable and "durable " or "memory ")..pair[1].." / "..pair[2],function()
    local records={}
    sys={get_sys_info=function()return {system_name="Linux"} end}
    if durable then
     sys.get_save_file=function(ns,file)return string.lower(ns).."/"..file end
     sys.save=function(path,record)records[path]=record;return true end
     sys.load=function(path)return records[path] end
    end
    local a={workspace_id=workspace or nil,app_id=pair[1]};local b={workspace_id=workspace or nil,app_id=pair[2]}
    assert_true(storage.save(a,{anonymous_id="synthetic-first",consent_analytics="granted"}))
    if durable then storage.reset() end -- read the persisted record after clearing shadows
    assert_equal(storage.load(b),nil,"distinct raw scopes must not inherit identity/consent")
    assert_equal(storage.load(a).anonymous_id,"synthetic-first","same scope retains identity")
   end)
  end
 end
 end
 for _, scope in ipairs({{workspace_id="synthetic/workspace",app_id="synthetic.game"},{app_id="synthetic.game"}}) do
  scene("shared namespace "..(scope.workspace_id or "app-only"),function()
   local current, paths={},{}
   sys={get_save_file=function(ns,file)current[#current+1]=ns;return ns.."/"..file end,
    save=function()return true end,load=function()return nil end}
   for _, read in ipairs({"load","load_consent_denial_marker","load_spool","load_consent_outbox",
    "load_remote_config","load_experiments","load_experiments_clear","load_withdrawn_facts",
    "load_pending_crashes","load_crash_settings"}) do
    current={};storage[read](scope);assert_true(#current>0,"real storage read: "..read)
    paths[read]=current[1]:gsub("%.pending%-crashes$",""):gsub("%.crash%-settings$","")
    assert_equal(paths[read],paths.load,"same raw scope for "..read)
   end
   assert_not_equal(paths.load,"shardpilot","app-only scope is not global")
   assert_equal(paths.load:find("/",1,true),nil,"no path separators")
   assert_equal(paths.load:find("..",1,true),nil,"no traversal")
  end)
 end

 scene("failed shutdown token control",function()
  seed_granted_consent();local held
  local client=assert(require("shardpilot.client").new(config({spool_enabled=false,token_provider=function(cb)held=cb end})))
  assert_true(client:session_start());assert_equal(client:shutdown(),false,"undelivered work keeps client live")
  assert_equal(type(held),"function","real provider in flight")
  held("synthetic-retry-token",nil,nil)
  assert_equal(client.token,"synthetic-retry-token","retryable teardown still accepts completion")
  assert_true(client:shutdown())
 end)

 for _, pair in ipairs({
  {{workspace_id="tenant.one",app_id="app"},{workspace_id="tenant_one",app_id="app"}},
  {{workspace_id="Tenant",app_id="app"},{workspace_id="tenant",app_id="app"}},
  {{workspace_id="a",app_id="bc"},{workspace_id="ab",app_id="c"}},
  {{workspace_id="a\0b",app_id="c"},{workspace_id="a",app_id="b\0c"}},
 }) do
  scene("scope framing "..pair[1].workspace_id.." / "..pair[2].workspace_id,function()
   assert_true(storage.save(pair[1],{anonymous_id="synthetic-first",consent_analytics="granted"}))
   assert_equal(storage.load(pair[2]),nil,"raw workspace/app tuple must remain distinct")
  end)
 end

 scene("provider throws after closing client",function()
  local client,before,wakes
  wakes=0
  client=assert(require("shardpilot.client").new(config({token_provider=function()
   assert_true(client:shutdown());before=json.encode(client:snapshot())
   error("synthetic provider failure after closure")
  end})))
  client.wake_pending_publish_work=function()wakes=wakes+1 end
  assert_equal(client:refresh_token(),false)
  assert_equal(client.initialized,false)
  assert_equal(json.encode(client:snapshot()),before,"provider failure must not change closed diagnostics")
  assert_equal(wakes,0,"provider failure must not wake closed work")
  assert_equal(client.token_request_in_flight,false,"provider failure settles in-flight marker")
 end)
 scene("closed stale-epoch token",function()
  local held
  local client=assert(require("shardpilot.client").new(config({token_provider=function(callback)held=callback end})))
  client:refresh_token();assert_equal(type(held),"function","real provider called")
  assert_true(client:identify("synthetic-next-user"));assert_true(client:shutdown())
  local before=json.encode(client:snapshot());local wakes=0
  client.wake_pending_publish_work=function()wakes=wakes+1 end
  held("synthetic-old-epoch-token",nil,nil)
  assert_equal(client.token,nil);assert_equal(json.encode(client:snapshot()),before)
  assert_equal(wakes,0,"stale completion must not wake closed work")
  assert_equal(client.token_request_in_flight,false)
 end)
 scene("live provider exception control",function()
  local calls=0
  local client=assert(require("shardpilot.client").new(config({token_provider=function()
   calls=calls+1;error("synthetic live provider failure")
  end})))
  assert_equal(client:refresh_token(),false);assert_equal(calls,1,"real provider called")
  assert_equal(client:snapshot().last_error,"token_unavailable","live exception still records failure")
  assert_equal(client.token_request_in_flight,false)
  assert_true(client:shutdown())
 end)
 print(string.format("client-boundary total: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"client-boundary scenes")
end)()

-- Complete-event admission scenes: the serializer is the transport's encoder.
;(function()
 local Client=require("test.inspect_client").wrap(require "shardpilot.client")
 local envelope=require "shardpilot.envelope"
 local facts=require "shardpilot.experiment_facts"
 local clock=require "shardpilot.clock"
 local saved={sys=sys,http=http,json=json,socket=socket}
 local passed,failed=0,0
 local function reset()
  storage.reset()
  sys={get_sys_info=function()return {system_name="Linux"}end}
  json={encode=encode_value,decode=json_decode}
  socket={now=1000,gettime=function()socket.now=socket.now+0.1;return socket.now end}
  requests={}
  http={request=function(url,method,callback,headers,body,options)
   requests[#requests+1]={url=url,body=body}
   callback(nil,nil,{status=202,response='{"accepted":1}'})
  end}
 end
 local function scene(name,fn)
  reset()
  local ok,err=pcall(fn)
  if ok then passed=passed+1;print("event-size PASS "..name)
  else failed=failed+1;print("event-size FAIL "..name..": "..tostring(err))end
 end
 local function fresh(options)
  local cfg=config({source="backend",flush_interval_seconds=9999})
  for k,v in pairs(options or {})do cfg[k]=v end
  local client=assert(Client.new(cfg));assert_true(client:set_consent(true))
  requests={}
  return client
 end
 local function event(client,props,context,name)
  return {event_id="01900000-0000-7000-8000-000000000001",event_name=name or "limit_probe",
   event_ts=clock.iso_utc(),anonymous_id=client.anonymous_id,user_id=client.user_id,
   session_id=client.session and client.session.id or nil,
   session_sequence=client:sequence_stream().sequence+1,props=props,context=context}
 end
 local function wire(client,value)return facts.encode_event(envelope.build(client.config,client,value))end
 local function sized_props(client,bytes)
  local props={pad=""};local base=#wire(client,event(client,props))
  assert_true(bytes>=base);props.pad=string.rep("x",bytes-base)
  assert_equal(#wire(client,event(client,props)),bytes,"complete calibration")
  return props
 end
 local function refused(client,ok,err,code,before_queue,before_dropped)
  assert_equal(ok,false);assert_equal(err,code)
  assert_equal(#client.queue.items,before_queue,"refused event never queued")
  assert_equal(client.stats.dropped,before_dropped+1,"one terminal refusal")
  assert_equal(client.stats.last_error,code)
  local clocks=0;for _ in pairs(client.delivery_clocks)do clocks=clocks+1 end
  assert_equal(clocks,before_queue,"refusal registers no delivery clock")
 end
 for _,bytes in ipairs({2047,2048,2049})do
  scene("complete boundary "..bytes,function()
   local c=fresh();local props=sized_props(c,bytes)
   local ok,err=c:track("limit_probe",props)
   if bytes<=2048 then
    assert_true(ok,err);assert_equal(#c.queue.items,1)
    assert_equal(#wire(c,c.queue.items[1]),bytes,"actual accepted wire size")
   else refused(c,ok,err,"event_too_large",0,0)end
  end)
 end
 scene("canonical scope member names spend three more bytes",function()
  local c=fresh();local props=sized_props(c,2049)
  local value=envelope.build(c.config,c,event(c,props))
  local canonical=wire(c,event(c,props))
  for _,axis in ipairs({"workspace","app","environment"})do
   value[axis.."_id"]=value[axis.."_key"];value[axis.."_key"]=nil
  end
  assert_equal(#canonical,#facts.encode_event(value)+3,"three longer member names count")
  assert_equal(#facts.encode_event(value),2046,"old spelling would fit")
  local ok,err=c:track("limit_probe",props);refused(c,ok,err,"event_too_large",0,0)
 end)
 scene("envelope overhead counts",function()
  local c=fresh();local props={pad=string.rep("x",1800)}
  assert_true(#encode_value(props)<2048);assert_true(#wire(c,event(c,props))>2048)
  local ok,err=c:track("limit_probe",props);refused(c,ok,err,"event_too_large",0,0)
 end)
 scene("context counts",function()
  local c=fresh();local context={pad=string.rep("x",2000)}
  local ok,err=c:track("limit_probe",{small=true},context);refused(c,ok,err,"event_too_large",0,0)
 end)
 for name,pad in pairs({utf8=string.rep("é",900),escaping=string.rep('"',900)})do
  scene(name.." uses encoded bytes",function()
   local c=fresh();local props={pad=pad};assert_true(#wire(c,event(c,props))>2048)
   local ok,err=c:track("limit_probe",props);refused(c,ok,err,"event_too_large",0,0)
  end)
 end
 scene("outer whitespace does not spend event budget",function()
  local c=fresh();local props=sized_props(c,2048)
  json.encode=function(value)return " \r\n\t"..encode_value(value).." \n\t" end
  assert_true(c:track("limit_probe",props));assert_equal(#c.queue.items,1)
  assert_true(#wire(c,c.queue.items[1])>2048,"wire really carries outer whitespace")
 end)
 scene("interior whitespace spends event budget",function()
  local c=fresh()
  json.encode=function(value)local encoded=encode_value(value);return encoded:sub(1,1)..string.rep(" ",2048)..encoded:sub(2)end
  local ok,err=c:track("limit_probe",{small=true});refused(c,ok,err,"event_too_large",0,0)
 end)
 for name,encoder in pairs({throws=function()error("synthetic encoding failure")end,
  nonstring=function()return 42 end})do
  scene("encoder "..name.." refuses locally",function()
   local c=fresh();json.encode=encoder
   local ok,err=c:track("limit_probe",{});refused(c,ok,err,"json_encode_failed",0,0)
  end)
 end
 scene("missing encoder refuses locally",function()
  local c=fresh();json=nil
  local ok,err=c:track("limit_probe",{});refused(c,ok,err,"json_unavailable",0,0)
 end)
 scene("consent refusal still precedes size admission",function()
  local c=fresh();assert_true(c:set_consent(false));json=nil
  local ok,err=c:track("limit_probe",{pad=string.rep("x",3000)})
  assert_equal(ok,false);assert_equal(err,"consent_denied");assert_equal(#c.queue.items,0)
 end)
 scene("lazy session is rolled back",function()
  local c=fresh({source="client"});assert_equal(c.session,nil)
  local sequence=c:sequence_stream().sequence
  local ok,err=c:track("limit_probe",{pad=string.rep("x",3000)})
  refused(c,ok,err,"event_too_large",0,0);assert_equal(c.session,nil)
  assert_equal(c:sequence_stream().sequence,sequence)
  assert_true(c:track("small_control",{}));assert_equal(c.session.sequence,1)
 end)
 scene("live session and good neighbour survive",function()
  local c=fresh({source="client"});assert_true(c:track("small_control",{}))
  local session=c.session;local sequence=session.sequence;local dropped=c.stats.dropped
  local ok,err=c:track("limit_probe",{pad=string.rep("x",3000)})
  refused(c,ok,err,"event_too_large",1,dropped)
  assert_equal(c.session,session);assert_equal(session.sequence,sequence)
  assert_true(c:flush());local sent=json_decode(requests[#requests].body).events
  assert_equal(#sent,1);assert_equal(sent[1].event_name,"small_control")
 end)
 scene("staged session replacement refuses atomically",function()
  local c=fresh({source="client"});assert_true(c:session_start({small=true}))
  local session=c.session;local sequence=session.sequence;local before=#c.queue.items
  local ok,err=c:session_start({pad=string.rep("x",3000)})
  refused(c,ok,err,"event_too_large",before,0)
  assert_equal(c.session,session);assert_equal(session.sequence,sequence)
 end)
 scene("queue full does not mask terminal size refusal",function()
  local c=fresh({buffer_size=1});assert_true(c:track("small_control",{}))
  local ok,err=c:track("limit_probe",{pad=string.rep("x",3000)})
  refused(c,ok,err,"event_too_large",1,0)
 end)
 scene("owed summary cannot bypass admission",function()
  local c=fresh();c.owed_summaries={{event=event(c,{pad=string.rep("x",3000)})},
   {event=event(c,{small=true},nil,"small_control")}}
  assert_true(c:drain_owed_summaries());assert_equal(#c.owed_summaries,0)
  assert_equal(#c.queue.items,1);assert_equal(c.queue.items[1].event_name,"small_control")
  assert_equal(c.stats.dropped,1);assert_equal(c.stats.last_error,"event_too_large")
 end)
 local function sealed(padding)
  local value={event_id="01900000-0000-7000-8000-000000000002",event_name="experiment_exposure",
   event_ts="2026-01-01T00:00:00.000Z",workspace_key="workspace-example",app_key="app-example",
   environment_key="develop",props={pad=padding}}
  value.raw=encode_value(value);value.seal="synthetic-seal"
  return value
 end
 for _,size in ipairs({16,3000})do
  scene("sealed wire admission "..size,function()
   local c=fresh();local fact=sealed(string.rep("x",size))
   -- The decoded props are small on purpose: the signed raw bytes own size.
   fact.props={small=true}
   local ok,err=c:enqueue_event(fact.event_name,fact.props,nil,{sealed_fact=fact,omit_user_id=true})
   if size==16 then assert_true(ok,err);assert_equal(#c.queue.items,1)
   else refused(c,ok,err,"event_too_large",0,0)end
  end)
  scene("direct fact capture "..size,function()
   local c=fresh();local fact=sealed(string.rep("x",size));fact.props={small=true}
   local writes=0;c.spool_envelopes=function(_,batch)writes=writes+1;assert_equal(#batch,1);return true end
   local sequence=c:sequence_stream().sequence
   local ok,err=c:capture_experiment_fact(fact.event_name,fact.props,fact.event_id,{sealed_fact=fact})
   if size==16 then assert_true(ok,err);assert_equal(writes,1)
   else assert_equal(ok,false);assert_equal(err,"event_too_large");assert_equal(writes,0)
    assert_equal(c:sequence_stream().sequence,sequence);assert_equal(c.stats.dropped,0,"capture keeps the source fact owed")end
  end)
 end
 for _,bytes in ipairs({2048,2049})do
  scene("sealed complete boundary "..bytes,function()
   local c=fresh();local fact=sealed("");fact.props={small=true}
   local probe=event(c,fact.props,nil,fact.event_name);probe.sealed_fact=fact
   local base=#wire(c,probe);fact=sealed(string.rep("x",bytes-base));fact.props={small=true}
   probe.sealed_fact=fact;assert_equal(#wire(c,probe),bytes,"sealed raw calibration")
   local ok,err=c:enqueue_event(fact.event_name,fact.props,nil,{sealed_fact=fact,omit_user_id=true})
   if bytes==2048 then assert_true(ok,err);assert_equal(#wire(c,c.queue.items[1]),bytes)
   else refused(c,ok,err,"event_too_large",0,0)end
  end)
 end
 scene("missing encode function refuses locally",function()
  local c=fresh();json={}
  local ok,err=c:track("limit_probe",{});refused(c,ok,err,"json_unavailable",0,0)
 end)
 scene("terminal oversized fact does not block next fact",function()
  local c=fresh({source="client",experiments_enabled=true,app_url="https://config.example",publishable_key="sp_ingest_synthetic"})
  assert_true(c:session_start());local before=#c.queue.items
  local large=sealed(string.rep("x",3000));local small=sealed("small")
  c.experiments.pending_exposure.synthetic={
   {sealed_fact=large,session_id=c.session.id,anonymous_id=c.anonymous_id},
   {sealed_fact=small,session_id=c.session.id,anonymous_id=c.anonymous_id}}
  c.experiments:sweep_pending("synthetic","background")
  assert_equal(c.experiments.pending_exposure.synthetic,nil,"terminal head retired")
  assert_equal(#c.queue.items,before+1,"following valid fact admitted")
  assert_equal(c.stats.dropped,1)
  c.experiments:sweep_pending("synthetic","background");assert_equal(c.stats.dropped,1)
 end)
 scene("full queue retains a valid owed fact",function()
  local c=fresh({source="client",buffer_size=1,experiments_enabled=true,app_url="https://config.example",publishable_key="sp_ingest_synthetic"})
  assert_true(c:session_start());local small=sealed("small")
  c.experiments.pending_exposure.synthetic={{sealed_fact=small,session_id=c.session.id,anonymous_id=c.anonymous_id}}
  c.experiments:sweep_pending("synthetic","background")
  assert_equal(#c.experiments.pending_exposure.synthetic,1)
  assert_equal(#c.queue.items,1);assert_equal(c.stats.dropped,0)
 end)
 for _,boundary in ipairs({"ended","expired"})do
  scene("refused activity preserves "..boundary.." session boundary",function()
   local c=fresh({source="client",session_timeout_seconds=10})
   assert_true(c:session_start())
   if boundary=="ended" then assert_true(c:session_end("finished"))
   else c.backgrounded=true;c.paused={session=c.session,wall_ms=clock.unix_ms()-11000,frames=c.frame_seconds}end
   local session,ended,paused=c.session,c.ended_session,c.paused
   local before,enqueued,dropped=#c.queue.items,c.stats.enqueued,c.stats.dropped
   local ok,err=c:track("limit_probe",{pad=string.rep("x",3000)})
   refused(c,ok,err,"event_too_large",before,dropped)
   assert_equal(c.stats.enqueued,enqueued);assert_equal(c.session,session)
   assert_equal(c.ended_session,ended);assert_equal(c.paused,paused)
   assert_true(c:track("small_control",{}));assert_true(c.session~=session)
   assert_equal(c.queue.items[#c.queue.items].event_name,"small_control")
   assert_equal(c.queue.items[#c.queue.items].session_id,c.session.id,"measured session is committed")
   assert_equal(c.session.sequence,2)
   assert_equal(c.queue.items[#c.queue.items].session_sequence,2)
  end)
 end
 for _,mode in ipairs({"missing","throws"})do
  scene("retained fact encoding "..mode.." never counts a drop",function()
   local c=fresh({source="client",experiments_enabled=true,app_url="https://config.example",publishable_key="sp_ingest_synthetic"})
   assert_true(c:session_start());local fact=sealed("small");local before=#c.queue.items
   c.experiments.pending_exposure.synthetic={{sealed_fact=fact,session_id=c.session.id,anonymous_id=c.anonymous_id}}
   if mode=="missing" then json=nil else json.encode=function()error("synthetic encoder failure")end end
   for _=1,3 do c.experiments:sweep_pending("synthetic","background")end
   assert_equal(c.stats.dropped,0,"retained retries are not losses")
   assert_equal(#c.queue.items,before);assert_equal(#c.experiments.pending_exposure.synthetic,1)
   json={encode=encode_value,decode=json_decode}
   c.experiments:sweep_pending("synthetic","background")
   assert_equal(c.stats.dropped,0);assert_equal(c.experiments.pending_exposure.synthetic,nil)
   assert_equal(#c.queue.items,before+1)
  end)
 end
 for _,mode in ipairs({"missing","throws","oversize"})do
  scene("direct capture retains without recounting "..mode,function()
   local c=fresh({source="client",experiments_enabled=true,app_url="https://config.example",publishable_key="sp_ingest_synthetic"})
   assert_true(c:session_start());local fact=sealed(mode=="oversize" and string.rep("x",3000) or "small")
   local before=#c.queue.items;local sequence=c.session.sequence
   local own={sealed_fact=fact,session_id=c.session.id,anonymous_id=c.anonymous_id,event_ts=fact.event_ts}
   c.experiments.pending_exposure.synthetic={own}
   if mode=="missing" then json=nil elseif mode=="throws" then json.encode=function()error("synthetic encoder failure")end end
   local writes=0;c.spool_envelopes=function()writes=writes+1;return true end
   for _=1,3 do assert_equal(c:capture_experiment_fact(fact.event_name,fact.props,fact.event_id,own),false)end
   assert_equal(writes,0);assert_equal(c.stats.dropped,0,"source fact remains owed")
   assert_equal(#c.experiments.pending_exposure.synthetic,1);assert_equal(c.session.sequence,sequence)
   json={encode=encode_value,decode=json_decode};c.experiments:sweep_pending("synthetic","background")
   assert_equal(c.experiments.pending_exposure.synthetic,nil)
   assert_equal(c.stats.dropped,mode=="oversize" and 1 or 0)
   assert_equal(#c.queue.items,before+(mode=="oversize" and 0 or 1))
  end)
 end
 for _,boundary in ipairs({"ended","expired"})do
  for _,mode in ipairs({"missing","throws"})do
   scene(boundary.." boundary remains unchanged on encoder "..mode,function()
    local c=fresh({source="client",session_timeout_seconds=10});assert_true(c:session_start())
    if boundary=="ended" then assert_true(c:session_end("finished"))
    else c.backgrounded=true;c.paused={session=c.session,wall_ms=clock.unix_ms()-11000,frames=c.frame_seconds}end
    local session,ended,paused=c.session,c.ended_session,c.paused
    local before,enqueued,dropped=#c.queue.items,c.stats.enqueued,c.stats.dropped
    if mode=="missing" then json=nil else json.encode=function()error("synthetic encoder failure")end end
    local ok,err=c:track("small_control",{})
    refused(c,ok,err,mode=="missing" and "json_unavailable" or "json_encode_failed",before,dropped)
    assert_equal(c.stats.enqueued,enqueued);assert_equal(c.session,session)
    assert_equal(c.ended_session,ended);assert_equal(c.paused,paused)
    json={encode=encode_value,decode=json_decode};assert_true(c:track("small_control",{}))
    assert_equal(c.queue.items[#c.queue.items].session_sequence,2)
   end)
  end
 end
 for _,entry in ipairs({"resume","start","end"})do
  for _,failure in ipairs({"missing","throws","oversize"})do
   scene("retained lifecycle "..entry.." "..failure,function()
    local c=fresh({source="client",platform="android",session_timeout_seconds=10})
    assert_true(c:session_start());local session=c.session
    c.backgrounded=true;c.paused={session=session,wall_ms=clock.unix_ms()-11000,frames=c.frame_seconds}
    local before,dropped,paused=#c.queue.items,c.stats.dropped,c.paused
    local saved_window=window;window={WINDOW_EVENT_FOCUS_GAINED=901,WINDOW_EVENT_FOCUS_LOST=902}
    local function attempt()
     if entry=="start" then return c:session_start()
     elseif entry=="end" then return c:session_end("finished")
     else return c:on_window_event(901)end
    end
    if failure=="missing" then json=nil
    elseif failure=="throws" then json.encode=function()error("synthetic encoder failure")end
    else json.encode=function(v)local b=encode_value(v);return b:sub(1,1)..string.rep(" ",3000)..b:sub(2)end end
    for _=1,3 do local ok=attempt();assert_equal(ok,false)end
    window=saved_window
    assert_equal(c.stats.dropped,dropped,"retained lifecycle is not a loss")
    assert_equal(#c.queue.items,before);assert_equal(c.paused,paused)
    json={encode=encode_value,decode=json_decode};window={WINDOW_EVENT_FOCUS_GAINED=901,WINDOW_EVENT_FOCUS_LOST=902}
    assert_true(attempt());window=saved_window
    assert_equal(c.stats.dropped,dropped);assert_true(#c.queue.items>before)
   end)
  end
 end
 for _,closing in ipairs({false,true})do
  for _,kind in ipairs({"perf","network"})do
  scene(kind.." summary retires encoder failure closing="..tostring(closing),function()
   local c=fresh({source="client"});assert_true(c:session_start())
   if kind=="perf" then c:update(0.016);c:update(0.016) else c:observe_ping_ms(40)end
   local dropped=c.stats.dropped;json=nil
   if closing then c:finalize_session(c.session) else c:enqueue_summaries()end
   assert_equal(c.stats.dropped,dropped+1,"terminal summary counted once")
   assert_equal(#c.owed_summaries,0)
   if closing then c:finalize_session(c.session) else c:enqueue_summaries()end
   assert_equal(c.stats.dropped,dropped+1,"consumed summary not recounted")
  end)
  end
 end
 for _,invalid in ipairs({"props","name"})do
  scene("retained experiment validation "..invalid,function()
   local c=fresh({source="client",experiments_enabled=true,app_url="https://config.example",publishable_key="sp_ingest_synthetic"})
   assert_true(c:session_start());local fact=sealed("small");local before=#c.queue.items
   if invalid=="props" then fact.props.loop=fact.props else fact.event_name=""end
   c.experiments.pending_exposure.synthetic={{sealed_fact=fact,session_id=c.session.id,anonymous_id=c.anonymous_id}}
   for _=1,3 do c.experiments:sweep_pending("synthetic","background")end
   assert_equal(c.stats.dropped,0,"retained validation attempts are not losses")
   assert_equal(#c.queue.items,before);assert_equal(#c.experiments.pending_exposure.synthetic,1)
   fact.props={pad="small"};fact.event_name="experiment_exposure"
   c.experiments:sweep_pending("synthetic","background")
   assert_equal(c.stats.dropped,0);assert_equal(c.experiments.pending_exposure.synthetic,nil)
   assert_equal(#c.queue.items,before+1)
  end)
 end
 for _,retained in ipairs({false,true})do
  for _,reason in ipairs({"shutdown","consent_denied","consent_unknown","event_name_required","identity_required","invalid_props","invalid_context","queue_full"})do
   scene("shared refusal "..reason.." retained="..tostring(retained),function()
    local c=fresh({buffer_size=1});local name,props,context="control",{},nil
    if reason=="shutdown" then c.initialized=false
    elseif reason=="consent_denied" then c.consent_state="denied"
    elseif reason=="consent_unknown" then c.consent_state="unknown"
    elseif reason=="event_name_required" then name=""
    elseif reason=="identity_required" then c.user_id=nil;c.anonymous_id=nil
    elseif reason=="invalid_props" then props.loop=props
    elseif reason=="invalid_context" then context={};context.loop=context
    else assert_true(c:track("existing",{}))end
    local before=#c.queue.items;local dropped=c.stats.dropped
    local ok,err=c:enqueue_event(name,props,context,retained and {retryable=true} or nil)
    assert_equal(ok,false);assert_equal(err,reason);assert_equal(#c.queue.items,before)
    assert_equal(c.stats.dropped,dropped+(retained and 0 or 1),"shared retention policy owns accounting")
   end)
  end
 end
 sys,http,json,socket=saved.sys,saved.http,saved.json,saved.socket
 print(string.format("event-size total: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"event-size admission scenes")
end)()

-- Bounded flush: flush(timeout_seconds, callback) drains what this client
-- holds at the call, to completion or to the deadline, and answers once.
;(function()
 local saved_socket=socket
 local passed,failed=0,0
 local function scene(name,run)
  reset();storage.reset()
  local real_request=http.request
  socket={now=1000,gettime=function()return socket.now end}
  local ok,err=pcall(run)
  socket=saved_socket;http.request=real_request
  sys.get_save_file,sys.save,sys.load=nil,nil,nil
  storage.reset()
  if ok then passed=passed+1 else failed=failed+1 end
  print("bounded-flush "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 local function answers()
  local calls={}
  return calls,function(ok,code)calls[#calls+1]={ok=ok,code=code}end
 end
 local function client_with(overrides)
  seed_granted_consent()
  local cfg=config({flush_interval_seconds=9999})
  for k,v in pairs(overrides or {})do cfg[k]=v end
  local client=assert(sdk.new(cfg))
  assert_true(client:identify("user-example"))
  return client
 end
 local function batches()
  local n=0
  for _,r in ipairs(requests)do if r.url:find("/v1/events:batch",1,true)then n=n+1 end end
  return n
 end
 local function answered(calls,ok,code,message)
  assert_equal(#calls,1,(message or "answer").." count")
  assert_equal(calls[1].ok,ok,(message or "answer").." result")
  assert_equal(calls[1].code,code,(message or "answer").." code")
 end

 scene("drains every held batch on the next tick and answers success once",function()
  local client=client_with({batch_size=2})
  for i=1,5 do assert_true(client:track("drain_"..i))end
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_equal(client:bounded_flush(5,cb),true)
  assert_equal(batches(),1,"one batch on the wire")
  assert_equal(#calls,0,"a dispatched request is not the result")
  release_held_request(held)
  assert_equal(#calls,0,"settled on the main loop")
  client:update(0)
  assert_equal(batches(),2,"the next batch goes on the next tick, not on the flush cadence")
  release_held_request(held);client:update(0)
  assert_equal(batches(),3,"the short last batch goes on the next tick too")
  assert_equal(#calls,0,"the last batch is still out")
  release_held_request(held);client:update(0)
  answered(calls,true,nil,"drained")
  client:update(0);assert_equal(#calls,1,"exactly once")
 end)

 scene("the deadline answers pending and keeps the remnant",function()
  local client=client_with()
  assert_true(client:track("late"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(2,cb))
  socket.now=socket.now+1;client:update(0)
  assert_equal(#calls,0,"not before the deadline")
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"pending","deadline")
  assert_true(client.in_flight_batch~=nil,"the remnant is kept for the next send")
  release_held_request(held);client:update(0)
  assert_equal(#calls,1,"exactly once");assert_equal(client.in_flight_batch,nil)
 end)

 for _,writes in ipairs({true,false})do
  scene("a durable spool "..(writes and "keeping" or "refusing").." the remnant at the deadline",function()
   local stores=install_stub_sys_storage()
   local client=client_with()
   assert_true(client:track("spooled"))
   hold_http_requests()
   local calls,cb=answers()
   assert_true(client:bounded_flush(1,cb))
   for path in pairs(stores)do if path:sub(-6)=="-spool" then stores[path]=nil end end
   if not writes then sys.save=function()return false end end
   socket.now=socket.now+1;client:update(0)
   answered(calls,false,writes and "pending" or "spool_persist_failed","spool")
   local record=stored_spool_record(stores)
   if writes then assert_true(record~=nil and #record.events>0,"the remnant is on disk")
   else assert_equal(record,nil,"nothing reached the disk")end
  end)
 end

 scene("a terminal refusal during the call answers its code",function()
  local client=client_with()
  assert_true(client:track("refused_now"))
  next_status=400;next_response_body='{"error":{"code":"validation_failed","message":"synthetic"}}'
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  answered(calls,false,"http_400","synchronous refusal")
 end)

 scene("a terminal refusal after the call answers its code",function()
  local client=client_with()
  assert_true(client:track("refused_later"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(5,cb))
  table.remove(held,1)(nil,nil,{status=422,response='{"error":{"code":"validation_failed","message":"synthetic"}}'})
  client:update(0)
  answered(calls,false,"http_422","held refusal")
 end)

 scene("a refused batch of the call's own summaries answers its code",function()
  local client=client_with()
  assert_true(client:session_start());assert_true(client:flush())
  client:update(0.016);client:observe_ping_ms(25)
  assert_equal(#client.queue.items,0,"nothing queued before the call")
  next_status=400;next_response_body='{"error":{"code":"validation_failed","message":"synthetic"}}'
  local before=batches()
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  assert_equal(batches(),before+1,"the call built and sent its summaries")
  answered(calls,false,"http_400","summary refusal")
 end)

 scene("a consent purge during the drain answers success",function()
  local client=client_with({batch_size=1})
  assert_true(client:track("purged_1"));assert_true(client:track("purged_2"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(5,cb))
  assert_true(client:set_consent(false))
  release_held_request(held);client:update(0)
  answered(calls,true,nil,"purged")
  assert_equal(#client.queue.items,0,"the queued event was purged locally")
 end)

 scene("a grant receipt still undispatched at the deadline answers consent_receipt_pending",function()
  local client=assert(sdk.new(config({flush_interval_seconds=9999})))
  assert_true(client:identify("user-example"))
  next_status=503;next_response_headers={["retry-after"]="30"}
  client:set_consent(true)
  next_status=202;next_response_headers=nil
  assert_true(client:track("behind_the_receipt"))
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  assert_equal(#calls,0)
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"consent_receipt_pending","receipt")
  assert_equal(batches(),0,"the event waits behind the receipt")
 end)

 scene("shutdown ends a waiting call and refuses a later one",function()
  install_stub_sys_storage()
  local client=client_with()
  assert_true(client:track("at_shutdown"))
  hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(5,cb))
  assert_true(client:shutdown())
  answered(calls,false,"shutdown","teardown")
  local later,cb2=answers()
  local ok,code=client:bounded_flush(5,cb2)
  assert_equal(ok,false);assert_equal(code,"shutdown")
  answered(later,false,"shutdown","after teardown")
 end)

 scene("the module without a client answers not_initialized",function()
  local module=require("shardpilot.sdk")
  local calls,cb=answers()
  local ok,code=module.flush(1,cb)
  assert_equal(ok,false);assert_equal(code,"not_initialized")
  answered(calls,false,"not_initialized","module")
 end)

 for _,bad in ipairs({0,-1,0/0,math.huge,"5",true})do
  scene("timeout "..tostring(bad).." is refused",function()
   local client=client_with()
   assert_true(client:track("unflushed"))
   local calls,cb=answers()
   local ok,code=client:bounded_flush(bad,cb)
   assert_equal(ok,false);assert_equal(code,"invalid_timeout_seconds")
   answered(calls,false,"invalid_timeout_seconds","refusal")
   assert_equal(batches(),0,"a refused call sends nothing")
  end)
 end

 scene("a callback that is not a function is refused",function()
  local client=client_with()
  assert_true(client:track("unflushed"))
  local ok,code=client:bounded_flush(1,"callback")
  assert_equal(ok,false);assert_equal(code,"invalid_callback")
  assert_equal(batches(),0,"a refused call sends nothing")
 end)

 scene("the default timeout is ten seconds and the callback is optional",function()
  local client=client_with()
  assert_true(client:track("default_deadline"))
  hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(nil,cb))
  assert_true(client:bounded_flush())
  socket.now=socket.now+9;client:update(0)
  assert_equal(#calls,0,"not before ten seconds")
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"pending","default deadline")
  assert_equal(#client.flush_drains,0,"the uncalled drain ends too")
 end)

 scene("events tracked after the call do not extend its drain",function()
  local client=client_with({batch_size=1})
  assert_true(client:track("before_the_call"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(5,cb))
  assert_true(client:track("after_the_call"))
  release_held_request(held);client:update(0)
  answered(calls,true,nil,"own events only")
  assert_true(#client.queue.items+(client.in_flight_batch and #client.in_flight_batch or 0)==1,"the later event is still held")
 end)

 scene("a throwing callback runs once and leaves the client working",function()
  local client=client_with()
  assert_true(client:track("thrower"))
  local held=hold_http_requests()
  local count=0
  assert_true(client:bounded_flush(5,function()count=count+1;error("synthetic host failure")end))
  release_held_request(held);client:update(0);client:update(0)
  assert_equal(count,1,"exactly once")
  assert_true(client:track("still_working"))
 end)

 scene("two calls keep their own deadlines",function()
  local client=client_with()
  assert_true(client:track("shared"))
  local held=hold_http_requests()
  local first,cb1=answers();local second,cb2=answers()
  assert_true(client:bounded_flush(1,cb1));assert_true(client:bounded_flush(3,cb2))
  socket.now=socket.now+1;client:update(0)
  answered(first,false,"pending","first");assert_equal(#second,0,"the second still waits")
  release_held_request(held);client:update(0)
  answered(second,true,nil,"second")
 end)

 scene("summaries built by the call are part of it",function()
  local client=client_with({buffer_size=1})
  assert_true(client:session_start())
  client:update(0.016);client:update(0.020);client:observe_ping_ms(42)
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(5,cb))
  assert_true(#client.owed_summaries>0,"the summaries are owed behind the full queue")
  release_held_request(held);client:update(0)
  assert_equal(#calls,0,"the owed summaries are still undelivered")
  while held[1] do release_held_request(held);client:update(0)end
  answered(calls,true,nil,"summaries delivered")
  assert_equal(#client.owed_summaries,0)
 end)

 scene("spool chunks from an earlier launch are part of the call",function()
  install_stub_sys_storage()
  local first=client_with()
  assert_true(first:track("from_the_last_launch_1"));assert_true(first:track("from_the_last_launch_2"))
  hold_http_requests()
  assert_true(first:persist())
  first:finish_teardown()
  http.request=function(url,method,callback,headers,body,options)
   requests[#requests+1]={url=url,body=body};callback(nil,nil,{status=202,response='{"accepted":1}'})
  end
  local client=assert(sdk.new(config({flush_interval_seconds=9999,batch_size=1})))
  assert_equal(#client.spool_batches,2,"the earlier launch left two spool chunks")
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(5,cb))
  assert_equal(#calls,0,"the first spooled chunk is on the wire")
  release_held_request(held);client:update(0)
  assert_equal(#calls,0,"the second spooled chunk is still out")
  while held[1] do release_held_request(held);client:update(0)end
  answered(calls,true,nil,"spool drained")
 end)

 scene("a tick after the deadline answers before it dispatches more",function()
  local client=client_with({batch_size=2})
  assert_true(client:track("on_time_1"));assert_true(client:track("on_time_2"));assert_true(client:track("too_late"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  release_held_request(held)
  http.request=function(url,method,callback,headers,body,options)
   requests[#requests+1]={url=url,body=body};callback(nil,nil,{status=202,response='{"accepted":1}'})
  end
  local sent=batches()
  client.flush_elapsed_seconds=0 -- the batching cadence is not due: only the drain could send
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"pending","the deadline bounds the work")
  assert_equal(batches(),sent,"nothing is dispatched for an expired call")
 end)

 for _, elapsed in ipairs({ 1, 1.25 }) do
  scene("a synchronous bridge stops dispatching at "..elapsed.." seconds",function()
   local client=client_with({batch_size=1})
   for i=1,3 do assert_true(client:track("sync_deadline_"..i))end
   local request=http.request
   http.request=function(...)
    socket.now=socket.now+elapsed
    return request(...)
   end
   local calls,cb=answers()
   assert_true(client:bounded_flush(1,cb))
   answered(calls,false,"pending","the first response reaches the deadline")
   assert_equal(batches(),1,"no later batch starts after the deadline")
   assert_equal(#client.queue.items,2,"unsent events stay queued")
  end)
 end

 for _, driver in ipairs({ "update", "pump_flush_drains" }) do
  scene(driver.." dispatch stops when synchronous responses reach the deadline",function()
   local client=client_with({batch_size=2})
   for i=1,7 do assert_true(client:track("sync_tick_"..i))end
   local held=hold_http_requests()
   local calls,cb=answers()
   assert_true(client:bounded_flush(1,cb))
   release_held_request(held)
   http.request=function(url,method,callback,headers,body,options)
    socket.now=socket.now+1
    requests[#requests+1]={url=url,body=body}
    callback(nil,nil,{status=202,response='{"accepted":2}'})
   end
   client[driver](client,0)
   answered(calls,false,"pending","the update reaches the deadline")
   assert_equal(batches(),2,"only one additional batch starts on the update")
   assert_equal(#client.queue.items,3,"the rest stays queued")
  end)
 end

 for _, retained in ipairs({ false, true }) do
  scene("a synchronous token provider expires before "..(retained and "retry" or "queue").." dispatch",function()
   local armed=false
   local client=client_with({token_provider=function(callback)
    if armed then socket.now=socket.now+1 end
    callback("client-token-placeholder",nil,nil)
   end})
   assert_true(client:track("token_deadline"))
   if retained then
    next_status=503
    assert_equal(client:flush(),false)
    assert_true(client.in_flight_batch~=nil,"the failed batch is retained")
    next_status=202
   end
   client.token=nil
   armed=true
   local sent=batches()
   local calls,cb=answers()
   assert_true(client:bounded_flush(1,cb))
   answered(calls,false,"pending","token acquisition reached the deadline")
   assert_equal(batches(),sent,"the batch must not start after token acquisition")
   if not retained then
    assert_equal(#client.queue.items,1,"the unsent event stays in the queue")
   end
  end)
 end

 scene("a response after the deadline does not turn the call into success",function()
  local client=client_with()
  assert_true(client:track("late_response"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  socket.now=socket.now+1
  release_held_request(held)
  client:update(0)
  answered(calls,false,"pending","the deadline came first")
 end)

 scene("the deadline spool keeps owed summaries too",function()
  local stores=install_stub_sys_storage()
  local client=client_with({buffer_size=1})
  assert_true(client:session_start())
  client:update(0.016);client:update(0.020);client:observe_ping_ms(42)
  hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  assert_true(#client.owed_summaries>0,"summaries are owed behind the full queue")
  local owed={}
  for i=1,#client.owed_summaries do owed[client.owed_summaries[i].event.event_id]=true end
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"pending","owed summaries kept")
  local record=stored_spool_record(stores)
  local kept=0
  for _,env in ipairs(record and record.events or {}) do if owed[env.event_id] then kept=kept+1 end end
  local want=0;for _ in pairs(owed) do want=want+1 end
  assert_equal(kept,want,"every owed summary is in the durable spool")
 end)

 scene("a revocation after the deadline does not turn the call into success",function()
  local client=client_with()
  assert_true(client:track("revoked_late"))
  next_status=503;next_response_headers={["retry-after"]="30"}
  local calls,cb=answers()
  assert_true(client:bounded_flush(1,cb))
  next_status=202;next_response_headers=nil
  assert_equal(#calls,0,"the batch is kept for its retry")
  socket.now=socket.now+1
  assert_true(client:set_consent(false))
  client:update(0)
  answered(calls,false,"pending","the deadline came before the purge")
 end)

 scene("an event a host hook tracks during the call is not part of it",function()
  seed_granted_consent()
  local client
  local armed=false
  local cfg=config({flush_interval_seconds=9999,batch_size=1,token_provider=function(callback)
   if armed then armed=false;assert_true(client:track("tracked_by_the_hook")) end
   callback("client-token-placeholder",nil,nil)
  end})
  client=assert(sdk.new(cfg))
  assert_true(client:identify("user-example"))
  assert_true(client:track("held_at_the_call"))
  local held=hold_http_requests()
  local calls,cb=answers()
  armed=true
  assert_true(client:bounded_flush(5,cb))
  assert_equal(armed,false,"the hook ran inside the call")
  release_held_request(held);client:update(0)
  answered(calls,true,nil,"only the call's own events")
 end)

 print(string.format("bounded flush: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"bounded flush scenes")
end)()

-- Per-event schema version: track()'s fourth argument is an options table
-- whose one key, schema_version, selects an integer 1..65535; 1 when absent.
;(function()
 local passed,failed=0,0
 local function scene(name,run)
  reset();storage.reset()
  local ok,err=pcall(run)
  storage.reset()
  if ok then passed=passed+1 else failed=failed+1 end
  print("schema-version "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 local function client_with(overrides)
  seed_granted_consent()
  local cfg=config({flush_interval_seconds=9999})
  for k,v in pairs(overrides or {})do cfg[k]=v end
  local client=assert(sdk.new(cfg))
  assert_true(client:identify("user-example"))
  return client
 end
 local function sent_versions()
  local out={}
  for _,event in ipairs(json_decode(requests[#requests].body).events)do out[event.event_name]=event.schema_version end
  return out
 end

 scene("the capability is advertised under its exact key",function()
  assert_equal(sdk.supports("event_schema_version"),true)
  assert_equal(sdk.supports("Event_schema_version"),false)
  assert_equal(sdk.supports("event_schema_versions"),false)
 end)

 scene("an omitted or empty option sends version 1",function()
  local client=client_with()
  assert_true(client:track("plain"))
  assert_true(client:track("empty",{},nil,{}))
  assert_true(client:track("nil_version",{},nil,{schema_version=nil}))
  client:flush()
  local versions=sent_versions()
  assert_equal(versions.plain,1);assert_equal(versions.empty,1);assert_equal(versions.nil_version,1)
 end)

 scene("a selected version reaches the wire beside the default in one batch",function()
  local client=client_with()
  assert_true(client:track("v2",{level=1},nil,{schema_version=2}))
  assert_true(client:track("vmax",nil,nil,{schema_version=65535}))
  assert_true(client:track("v1"))
  assert_true(client:track("float",nil,nil,{schema_version=7.0}))
  client:flush()
  assert_equal(#requests,1,"one mixed batch")
  local versions=sent_versions()
  assert_equal(versions.v2,2);assert_equal(versions.vmax,65535);assert_equal(versions.v1,1);assert_equal(versions.float,7)
  assert_contains(requests[1].body,'"schema_version":7,')
  assert_not_contains(requests[1].body,'"schema_version":7.0')
 end)

 scene("an invalid option is refused before anything is queued",function()
  local client=client_with()
  local bad={
   {schema_version=0},{schema_version=65536},{schema_version=-1},{schema_version=1.5},
   {schema_version="2"},{schema_version=true},{schema_version=0/0},{schema_version=math.huge},
   {schema_version={}},{schemaVersion=2},{session_activity="false"},{schema_version=2,extra=1},{[1]=2},"options",5,true,
  }
  local dropped=client:snapshot().dropped
  for i,options in ipairs(bad)do
   local ok,err=client:track("refused_"..i,nil,nil,options)
   assert_equal(ok,false,"refused option "..i)
   assert_equal(err,"schema_version_invalid","code for option "..i)
  end
  assert_equal(#client.queue.items,0,"nothing was queued")
  assert_equal(client.session,nil,"a refused event opens no session")
  assert_equal(client:snapshot().dropped,dropped+#bad,"each refusal counts as a drop")
  assert_equal(client:snapshot().last_error,"schema_version_invalid")
 end)

 scene("the existing gates answer first",function()
  storage.reset()
  local unknown=assert(sdk.new(config({flush_interval_seconds=9999})))
  local ok,err=unknown:track("e",nil,nil,{schema_version=0})
  assert_equal(err,"consent_unknown","consent is checked first")
  unknown:finish_teardown()
  local client=client_with()
  ok,err=client:track("app.session_started",nil,nil,{schema_version=0})
  assert_equal(err,"reserved_event_name","the reserved name is checked first")
  ok,err=client:track("",nil,nil,{schema_version=0})
  assert_equal(err,"event_name_required","the name is checked first")
 end)

 scene("the selection is a snapshot",function()
  local client=client_with()
  local options={schema_version=3}
  assert_true(client:track("snap",nil,nil,options))
  options.schema_version=9
  client:flush()
  assert_equal(sent_versions().snap,3)
 end)

 scene("the option is read from the table's own entries",function()
  local client=client_with()
  local throwing={__index=function()error("index consulted")end}
  assert_true(client:track("inherited",nil,nil,setmetatable({},{__index={schema_version=2}})))
  assert_true(client:track("guarded",nil,nil,setmetatable({},throwing)))
  assert_true(client:track("own",nil,nil,setmetatable({schema_version=3},throwing)))
  local hidden=setmetatable({schema_version=2,extra=1},{__pairs=function()return next,{schema_version=2},nil end})
  local ok,err=client:track("hidden",nil,nil,hidden)
  assert_equal(ok,false,"a key hidden by __pairs is still seen")
  assert_equal(err,"schema_version_invalid")
  client:flush()
  local versions=sent_versions()
  assert_equal(versions.inherited,1,"an inherited value is not an option")
  assert_equal(versions.guarded,1,"an absent option does not reach __index")
  assert_equal(versions.own,3)
  assert_equal(versions.hidden,nil)
 end)

 scene("a retried and spooled event keeps its version",function()
  local stores,restore=install_stub_sys_storage()
  next_status=500
  local first=client_with()
  assert_true(first:track("kept",nil,nil,{schema_version=4}))
  first:flush()
  assert_contains(requests[1].body,'"schema_version":4')
  local record=stored_spool_record(stores)
  assert_equal(record.events[1].schema_version,4,"the spool keeps the version")
  next_status=500
  socket.now=socket.now+600
  first:flush()
  assert_contains(requests[#requests].body,'"schema_version":4')
  reset()
  local second=assert(sdk.restart(first, config({flush_interval_seconds=9999})))
  assert_true(second:flush())
  assert_equal(sent_versions().kept,4,"the next launch resends the same version")
  restore()
 end)

 scene("the module and the handle pass the option through",function()
  local module=require("shardpilot.sdk")
  seed_granted_consent()
  assert_true(module.init(config({flush_interval_seconds=9999})))
  assert_true(module.identify("user-example"))
  assert_true(module.track("module_event",nil,nil,{schema_version=5}))
  local ok,err=module.track("module_bad",nil,nil,{schema_version=0})
  assert_equal(err,"schema_version_invalid")
  module.flush()
  assert_equal(sent_versions().module_event,5)
  assert_true(module.shutdown())
  reset()
  seed_granted_consent()
  local handle=assert(module.new(config({flush_interval_seconds=9999})))
  assert_true(handle:identify("user-example"))
  assert_true(handle:track("handle_event",nil,nil,{schema_version=6}))
  handle:flush()
  assert_equal(sent_versions().handle_event,6)
 end)

 scene("typed producers keep version 1",function()
  local client=client_with()
  assert_true(client:screen_view("menu"))
  assert_true(client:track_level_start("1-1",1))
  client:flush()
  for name,version in pairs(sent_versions())do assert_equal(version,1,name)end
 end)

 print(string.format("schema version: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"schema version scenes")
end)()

-- The SDK identity header: its name, and its value's grammar.
;(function()
 local sdk_header=require "shardpilot.sdk_header"
 assert_equal(sdk_header.NAME,"X-ShardPilot-SDK")
 assert_equal(sdk_header.VALUE,"defold/"..require("shardpilot.version").VERSION,"the value is the release constant")
 assert_equal(sdk_header.value_for("1.2.3+build.7"),"defold/1.2.3","build metadata is not sent")
 assert_equal(sdk_header.value_for("0.12.0-alpha.1"),"defold/0.12.0-alpha.1","a pre-release is kept")
 for _,bad in ipairs({"v0.12.0","0.12","0.12.0-","","0.12.0 ",false,
  string.rep("1",30).."."..string.rep("2",30)..".3"}) do
  assert_true(not pcall(sdk_header.value_for,bad),"refused release version: "..tostring(bad))
 end
 print("sdk header: PASS")
end)()

-- Retry classes and Retry-After: a 408 is retried like a 429 or a 5xx on the
-- batch and consent routes, and Retry-After may be delta-seconds or an HTTP
-- date, capped at 24 hours.
;(function()
 local saved_socket=socket
 local passed,failed=0,0
 local function scene(name,run)
  reset();storage.reset()
  local real_request=http.request
  socket={now=1791763200,gettime=function()return socket.now end}
  local ok,err=pcall(run)
  socket=saved_socket;http.request=real_request
  storage.reset()
  if ok then passed=passed+1 else failed=failed+1 end
  print("retry-status "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 local function http_date(seconds,format)
  return os.date(format or "!%a, %d %b %Y %H:%M:%S GMT",seconds)
 end

 scene("the parser reads delta-seconds and all three HTTP-date forms",function()
  local retry_after=require "shardpilot.retry_after"
  local now=socket.now
  local function at(value) return retry_after.seconds({headers={["retry-after"]=value}}) end
  assert_equal(at("120"),120);assert_equal(at(" 120 "),120);assert_equal(at(7),7)
  assert_equal(retry_after.seconds({headers={["Retry-After"]="9"}}),9,"either header spelling")
  assert_equal(at(http_date(now+120)),120,"IMF-fixdate")
  assert_equal(at(http_date(now+120,"!%A, %d-%b-%y %H:%M:%S GMT")),120,"RFC 850")
  assert_equal(at(http_date(now+120,"!%a %b %e %H:%M:%S %Y")),120,"asctime")
  assert_equal(at(http_date(now-60)),0,"a past date asks for no wait")
  assert_equal(at("172800"),86400,"capped at 24 hours");assert_equal(at(http_date(now+3*86400)),86400)
  for _,bad in ipairs({"-1","1.5","soon","",string.rep("1",129),"Fri, 31 Feb 2026 00:00:00 GMT",
   "Xyz, 01 Jan 2026 00:00:00 GMT","Thu, 01 Jan 2026 24:00:00 GMT",-3,0/0,true})do
   assert_equal(at(bad),nil,"refused "..tostring(bad))
  end
  assert_equal(retry_after.seconds(nil),nil);assert_equal(retry_after.seconds({}),nil)
 end)

 scene("a 408 batch is kept and sent again",function()
  seed_granted_consent()
  local client=assert(sdk.new(config_mode_a({flush_interval_seconds=9999})))
  assert_true(client:identify("user-example"))
  assert_true(client:track("timed_out"))
  next_status=408
  client:flush()
  assert_equal(#requests,1)
  assert_true(client.in_flight_batch~=nil,"a 408 keeps the batch")
  assert_equal(client:snapshot().dropped,0)
  assert_equal(client:snapshot().last_error,"transient_408")
  next_status=202
  socket.now=socket.now+600
  client:flush()
  assert_equal(#requests,2,"the kept batch is sent again")
  assert_contains(requests[2].body,'"event_name":"timed_out"')
  assert_equal(client.in_flight_batch,nil)
 end)

 scene("a 408 consent receipt is kept and sent again",function()
  next_status=408
  local client=assert(sdk.new(config({flush_interval_seconds=9999})))
  assert_true(client:set_consent(true))
  assert_equal(#requests,1)
  assert_equal(#client.consent_outbox,1,"a 408 keeps the receipt")
  assert_equal(client:snapshot().last_consent_error,"transient_408")
  next_status=202
  socket.now=socket.now+600
  client:update(0)
  assert_equal(#requests,2,"the kept receipt is sent again")
  assert_equal(requests[2].url,"http://localhost:8080/v1/consent")
  assert_equal(#client.consent_outbox,0)
 end)

 scene("an HTTP-date Retry-After holds the batch",function()
  seed_granted_consent()
  local client=assert(sdk.new(config_mode_a({flush_interval_seconds=9999})))
  assert_true(client:identify("user-example"))
  assert_true(client:track("held"))
  next_status=429;next_response_headers={["retry-after"]=http_date(socket.now+120)}
  client:flush()
  assert_equal(client.publish_server_retry_after_ms,(socket.now+120)*1000,"the date is the server's floor")
 end)

 scene("an HTTP-date Retry-After beyond 24 hours holds the batch for 24 hours",function()
  seed_granted_consent()
  local client=assert(sdk.new(config_mode_a({flush_interval_seconds=9999})))
  assert_true(client:identify("user-example"))
  assert_true(client:track("held"))
  next_status=503;next_response_headers={["Retry-After"]=http_date(socket.now+3*86400)}
  client:flush()
  assert_equal(client.publish_server_retry_after_ms,(socket.now+86400)*1000)
 end)

 scene("an HTTP-date Retry-After holds a consent receipt",function()
  next_status=503;next_response_headers={["retry-after"]=http_date(socket.now+300)}
  local client=assert(sdk.new(config({flush_interval_seconds=9999})))
  assert_true(client:set_consent(true))
  assert_equal(#client.consent_outbox,1)
  assert_equal(client.consent_retry_after_ms,(socket.now+300)*1000,"the date is the receipt's floor")
 end)

 scene("an unreadable Retry-After falls back to the SDK's own backoff",function()
  seed_granted_consent()
  local client=assert(sdk.new(config_mode_a({flush_interval_seconds=9999})))
  assert_true(client:identify("user-example"))
  assert_true(client:track("held"))
  next_status=429;next_response_headers={["retry-after"]="soon"}
  client:flush()
  assert_equal(client.publish_server_retry_after_ms,nil,"no server floor from an unreadable value")
  assert_true(client.publish_retry_after_ms~=nil,"the SDK's backoff still paces the retry")
  assert_true(client.in_flight_batch~=nil)
 end)

 print(string.format("retry status: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"retry status scenes")
end)()

-- Bounded shutdown: shutdown(timeout_seconds, callback) ends the open session,
-- drains what is held like flush(), and tears the client down once that
-- settles, or at the deadline whatever is left, answering every caller once.
;(function()
 local saved_socket=socket
 local passed,failed=0,0
 local function scene(name,run)
  reset();storage.reset()
  local real_request,real_remove=http.request,os.remove
  socket={now=1000,gettime=function()return socket.now end}
  local ok,err=pcall(run)
  socket=saved_socket;http.request=real_request;os.remove=real_remove
  sys.get_save_file,sys.save,sys.load=nil,nil,nil
  storage.reset()
  if ok then passed=passed+1 else failed=failed+1 end
  print("bounded-shutdown "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 local function answers()
  local calls={}
  return calls,function(ok,code)calls[#calls+1]={ok=ok,code=code}end
 end
 local function answered(calls,ok,code,message)
  assert_equal(#calls,1,(message or "answer").." count")
  assert_equal(calls[1].ok,ok,(message or "answer").." result")
  assert_equal(calls[1].code,code,(message or "answer").." code")
 end
 local function client_with(overrides)
  seed_granted_consent()
  local cfg=config({flush_interval_seconds=9999})
  for k,v in pairs(overrides or {})do cfg[k]=v end
  local client=assert(sdk.new(cfg))
  assert_true(client:identify("user-example"))
  return client
 end
 local function session_ends()
  local reasons={}
  for _,r in ipairs(requests)do
   for reason in (r.body or ""):gmatch('"event_name":"app.session_ended".-"reason":"([%w_]+)"') do reasons[#reasons+1]=reason end
  end
  return reasons
 end

 scene("ends the session, drains, then tears down and answers success",function()
  local client=client_with()
  assert_true(client:session_start());assert_true(client:track("before_quit"))
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_equal(client:bounded_shutdown(5,cb),true)
  assert_equal(#session_ends(),1,"the session ends before the final drain goes out")
  assert_equal(#calls,0,"the close waits for the network")
  assert_true(client.initialized,"the client lives while it closes")
  while held[1] do release_held_request(held);client:update(0) end
  answered(calls,true,nil,"drained")
  assert_equal(client.initialized,false,"torn down")
  local ends=session_ends()
  assert_equal(#ends,1,"one session end");assert_equal(ends[1],"app_final")
 end)

 scene("a pause past its deadline ends with idle_timeout",function()
  local client=client_with({session_timeout_seconds=10})
  assert_true(client:session_start())
  client.backgrounded=true
  client.paused={session=client.session,wall_ms=require("shardpilot.clock").unix_ms()-11000,frames=client.frame_seconds}
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(5,cb))
  answered(calls,true,nil,"closed")
  local ends=session_ends()
  assert_equal(#ends,1,"one session end");assert_equal(ends[1],"idle_timeout")
 end)

 scene("no open session sends no end",function()
  local client=client_with()
  assert_true(client:track("in_a_session"));assert_true(client:session_end("finished"))
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(5,cb))
  answered(calls,true,nil,"closed")
  local ends=session_ends()
  assert_equal(#ends,1,"only the host's own end");assert_equal(ends[1],"finished")
 end)

 scene("the deadline spools the remnant, tears down and answers pending",function()
  local stores=install_stub_sys_storage()
  local client=client_with()
  assert_true(client:track("unsent"))
  hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(1,cb))
  assert_equal(#calls,0)
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"pending","deadline")
  assert_equal(client.initialized,false,"torn down at the deadline")
  local record=stored_spool_record(stores)
  assert_true(record~=nil and #record.events>0,"the remnant is kept for the next launch")
 end)

 scene("a spool write that outlasts the deadline still answers pending",function()
  local stores=install_stub_sys_storage()
  local client=client_with()
  assert_true(client:track("unsent"))
  hold_http_requests()
  local save=sys.save
  sys.save=function(path,record)
   if path:sub(-6)=="-spool" then socket.now=socket.now+2 end
   return save(path,record)
  end
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(1,cb))
  answered(calls,false,"pending","a write past the deadline")
  assert_equal(client.initialized,false,"torn down at the deadline")
  local record=stored_spool_record(stores)
  assert_true(record~=nil and #record.events>0,"the remnant is kept for the next launch")
 end)

 scene("what the close holds is on disk before any answer",function()
  local stores=install_stub_sys_storage()
  local client=client_with()
  assert_true(client:session_start());assert_true(client:track("exit_now"))
  hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(5,cb))
  assert_equal(#calls,0,"the close is still waiting")
  local record=stored_spool_record(stores)
  local names={}
  for _,env in ipairs(record and record.events or {}) do names[env.event_name]=true end
  assert_true(names.exit_now,"a process exit now still keeps the event")
  assert_true(names["app.session_ended"],"and the session end")
 end)

 scene("the deadline without durable storage answers spool_persist_failed",function()
  local issues={}
  local client=client_with({spool_enabled=false,diagnostics=function(issue)issues[#issues+1]=issue end})
  assert_true(client:track("unkept"))
  hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(1,cb))
  socket.now=socket.now+1;client:update(0)
  answered(calls,false,"spool_persist_failed","deadline")
  assert_equal(client.initialized,false,"no client is kept alive past the deadline")
  local told=false
  for _,issue in ipairs(issues)do if issue.scope=="shutdown" and issue.code=="spool_persist_failed" then told=true end end
  assert_true(told,"a diagnostic names the loss")
 end)

 scene("a terminal refusal answers its code and tears down",function()
  local client=client_with()
  assert_true(client:track("refused"))
  next_status=400;next_response_body='{"error":{"code":"validation_failed","message":"synthetic"}}'
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(5,cb))
  answered(calls,false,"http_400","refusal")
  assert_equal(client.initialized,false)
 end)

 scene("a concurrent call joins and a later call gets the first answer",function()
  local client=client_with()
  assert_true(client:track("shared"))
  local held=hold_http_requests()
  local first,cb1=answers();local second,cb2=answers()
  assert_true(client:bounded_shutdown(5,cb1))
  assert_equal(client:bounded_shutdown(1,cb2),true,"a concurrent call is taken")
  assert_equal(#second,0,"and waits for the same close")
  while held[1] do release_held_request(held);client:update(0) end
  answered(first,true,nil,"first");answered(second,true,nil,"second")
  local third,cb3=answers()
  local ok,code=client:bounded_shutdown(5,cb3)
  assert_equal(ok,true);assert_equal(code,nil)
  answered(third,true,nil,"after the close")
 end)

 scene("a closing client admits nothing new",function()
  local client=client_with()
  assert_true(client:session_start());assert_true(client:track("before_quit"))
  client:observe_ping_ms(40)
  local held=hold_http_requests()
  local calls,cb=answers()
  assert_true(client:bounded_shutdown(5,cb))
  for _,attempt in ipairs({
   {"track",function()return client:track("after_quit")end},
   {"screen_view",function()return client:screen_view("after_quit_screen")end},
   {"session_start",function()return client:session_start()end},
   {"track_exposure",function()return client:track_exposure("exp_after_quit")end},
   {"track_outcome",function()return client:track_outcome("exp_after_quit","won",1)end},
   {"fetch_experiment_assignment",function()return client:fetch_experiment_assignment("exp_after_quit",nil,function()end)end},
   {"track_ad_impression_revenue",function()return client:track_ad_impression_revenue("imp_after_quit","network",1000,"USD","exact","unit","banner","menu")end},
   {"apply_experiment_variant",function()return client:apply_experiment_variant("exp_after_quit")end,returns_nil=true},
  })do
   local ok,code=attempt[2]()
   local refused=false
   if attempt.returns_nil then refused=nil end
   assert_equal(ok,refused,attempt[1].." is refused while closing")
   assert_equal(code,"shutdown",attempt[1].." code")
  end
  assert_true(client.initialized,"the close still drains")
  while held[1] do release_held_request(held);client:update(0) end
  answered(calls,true,nil,"drained")
  local wire={}
  for _,r in ipairs(requests)do wire[#wire+1]=r.body or "" end
  wire=table.concat(wire,"\n")
  assert_true(wire:find("before_quit",1,true)~=nil,"what was held is delivered")
  assert_true(wire:find('"event_name":"network_summary"',1,true)~=nil,"the close's own summary still goes out")
  assert_equal(session_ends()[1],"app_final","and its own session end")
  assert_true(wire:find("after_quit",1,true)==nil,"nothing tracked after the call travels")
  assert_equal(select(2,wire:gsub('"event_name":"app.session_started"',"")),1,"no session opens after the end")
 end)

 scene("a refused call keeps the client",function()
  local client=client_with()
  local calls,cb=answers()
  local ok,code=client:bounded_shutdown(0,cb)
  assert_equal(ok,false);assert_equal(code,"invalid_timeout_seconds")
  answered(calls,false,"invalid_timeout_seconds","refusal")
  ok,code=client:bounded_shutdown(1,"callback")
  assert_equal(ok,false);assert_equal(code,"invalid_callback")
  assert_true(client.initialized,"nothing was torn down")
  assert_true(client:track("still_open"))
 end)

 for _,delete_works in ipairs({true,false})do
  scene("an unstored denial at the deadline "..(delete_works and "deletes the stored grant" or "is reported when nothing can be written"),function()
   local stores=install_stub_sys_storage()
   local issues={}
   local client=client_with({diagnostics=function(issue)issues[#issues+1]=issue end})
   local save=sys.save
   sys.save=function(path,record)
    if not delete_works then return false end
    if path:sub(-9)=="-identity" or path:sub(-15)=="-consent-denial" then return false end
    return save(path,record)
   end
   os.remove=function(path)
    if delete_works then stores[path]=nil;return true end
    return nil,"synthetic remove failure"
   end
   assert_true(client:set_consent(false))
   assert_true(client.consent_denial_record_pending and client.consent_denial_marker_pending,"neither write landed")
   local calls,cb=answers()
   assert_true(client:bounded_shutdown(1,cb))
   assert_equal(#calls,0,"storage is retried until the deadline")
   socket.now=socket.now+1;client:update(0)
   answered(calls,false,"spool_persist_failed","deadline")
   assert_equal(client.initialized,false,"torn down at the deadline")
   local said
   for _,issue in ipairs(issues)do if issue.scope=="shutdown" then said=issue.message end end
   assert_true(said~=nil,"a diagnostic names the loss")
   assert_contains(said,delete_works and "denial_stored_as_unknown" or "denial_not_stored")
   if delete_works then
    sys.save=save;storage.reset()
    local relaunched=assert(sdk.new(config({flush_interval_seconds=9999})))
    assert_equal(relaunched.consent_state,"unknown","the next launch does not restore the grant")
   end
  end)
 end

 scene("the module releases its client when the close ends",function()
  local module=require("shardpilot.sdk")
  local calls,cb=answers()
  local ok,code=module.shutdown(1,cb)
  assert_equal(ok,false);assert_equal(code,"not_initialized")
  answered(calls,false,"not_initialized","before init")
  seed_granted_consent()
  assert_true(module.init(config({flush_interval_seconds=9999})))
  local held=hold_http_requests()
  assert_true(module.track("on_the_way_out"))
  local closed,cb2=answers()
  assert_true(module.shutdown(5,cb2))
  assert_equal(module.init(config()),false,"the closing client still owns the module")
  while held[1] do release_held_request(held);module.update(0) end
  answered(closed,true,nil,"closed")
  assert_true(module.init(config({flush_interval_seconds=9999})),"a new client after the close")
  assert_true(module.shutdown())
 end)

 scene("the public handle takes a timeout and a callback",function()
  seed_granted_consent()
  local handle=assert(require("shardpilot.sdk").new(config({flush_interval_seconds=9999})))
  local calls,cb=answers()
  assert_true(handle:shutdown(5,cb))
  answered(calls,true,nil,"closed")
  local ok,code=handle:track("after")
  assert_equal(ok,false);assert_equal(code,"shutdown")
 end)

 print(string.format("bounded shutdown: %d pass, %d fail",passed,failed))
 assert_equal(failed,0,"bounded shutdown scenes")
end)()

-- Consent scope keys pass through public handles without changing private records.
;(function()
	local public = require("test.inspect_client").wrap(require "shardpilot.sdk", true)
	local passed, failed = 0, 0
	local notice = { notice_version = "notice-7", notice_locale = "en", policy_version = "policy-9" }
	local function options()
		return config({ workspace_key = "literal-workspace", app_key = "literal-app",
			environment_key = "release-blue", flush_interval_seconds = 9999 })
	end
	local function scene(name, run)
		reset(); storage.reset()
		local stores, restore = install_stub_sys_storage()
		local ok, err = pcall(run, stores)
		restore(); storage.reset()
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("consent scope " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	local function wire(request, raw)
		assert_true(request.url:sub(-11) == "/v1/consent", "actual consent HTTP request")
		local body = json.decode(request.body)
		for _, axis in ipairs({ "workspace", "app", "environment" }) do
			assert_equal(body[axis .. "_key"], raw[axis .. "_key"], axis .. " literal key")
			assert_equal(body[axis .. "_id"], nil, axis .. " retired selector absent")
		end
		assert_equal(body.anonymous_id, nil, "private retention identity stays private")
		assert_equal(body.decision_seq, nil, "private ordering metadata stays private")
		assert_true(type(body.idempotency_key) == "string" and #body.idempotency_key > 0)
		return body
	end
	for _, decision in ipairs({ true, false, "denied_forced_minor" }) do
		scene("verified decision " .. tostring(decision), function()
			local raw = options()
			local client = assert(public.new(raw))
			assert_true(client:identify("user-example"))
			assert_equal(client:track("blocked_before_decision"), false)
			assert_equal(#requests, 0, "undecided client sends nothing")
			assert_true(client:set_consent(decision, notice))
			assert_equal(#requests, 1)
			local body = wire(requests[1], raw)
			assert_equal(body.actor_identifier, "user-example")
			assert_equal(body.kind, "user_verified")
			assert_equal(body.categories.analytics, decision == true)
			assert_equal(body.reason, decision == "denied_forced_minor" and decision or nil)
			for key, value in pairs(notice) do assert_equal(body[key], value) end
		end)
	end
	for _, carrying in ipairs({ true, false }) do
		scene("anonymous denial kind=" .. tostring(carrying), function()
			local raw = options()
			raw.token_provider = nil; raw.publishable_key = "sp_ingest_publishable_key"
			raw.consent_kind_emission_enabled = carrying
			local client = assert(public.new(raw))
			local actor = client:get_anonymous_id()
			assert_true(client:set_consent(false, notice))
			assert_equal(#requests, 1)
			local body = wire(requests[1], raw)
			assert_equal(body.actor_identifier, actor, "anonymous actor value is unchanged")
			assert_equal(body.kind, carrying and "anon" or nil)
			assert_equal(body.categories.analytics, false)
		end)
	end
	scene("fresh durable decisions keep values and order after restart", function()
		local raw = options()
		local client = assert(public.new(raw))
		assert_true(client:identify("user-example"))
		next_status = 503
		assert_true(client:set_consent(true, notice))
		assert_equal(#requests, 1)
		local first = requests[1].body
		wire(requests[1], raw)
		assert_true(client:set_consent(false, notice))
		local retained = storage.load_consent_outbox(record_scope(raw))
		assert_equal(#retained, 2, "both fresh decisions are durable")
		for _, receipt in ipairs(retained) do
			for _, axis in ipairs({ "workspace", "app", "environment" }) do
				assert_equal(receipt[axis .. "_id"], raw[axis .. "_key"], "private scope value")
				assert_equal(receipt[axis .. "_key"], nil, "private record name is unchanged")
			end
		end
		storage.reset(); reset(); socket.now = socket.now + 60
		local restored = assert(public.new(raw))
		assert_true(restored:identify("user-example"))
		restored:update(0)
		assert_equal(#requests, 2, "both decisions reach HTTP in order")
		assert_equal(requests[1].body, first, "retry bytes are identical")
		for index, request in ipairs(requests) do
			local body = wire(request, raw)
			assert_equal(body.idempotency_key, retained[index].idempotency_key)
			assert_equal(body.decided_at, retained[index].decided_at)
			assert_equal(body.actor_identifier, retained[index].actor_identifier)
			assert_equal(body.categories.analytics, retained[index].categories.analytics)
		end
		assert_equal(#storage.load_consent_outbox(record_scope(raw)), 0, "acknowledged records retire")
	end)
	print("consent scope total: " .. passed .. " pass, " .. failed .. " fail")
	assert_equal(failed, 0, "consent scope key scenes")
end)()

-- The policy fixture supplies authority only for this later integration flow;
-- the real resolver's unknown-restriction barrier remains covered separately.
;(function()
	local passed, failed, errors = 0, 0, {}
	for _, case in ipairs({
		{ name = "SOFT explicit Off after restored grant", choice = false, explicit = true, seed = true, state = "denied", receipt = false },
		{ name = "SOFT untouched default", state = "unknown" },
		{ name = "SOFT explicit On", choice = true, explicit = true, state = "granted", receipt = true },
		{ name = "SOFT explicit On survives STRICT", choice = true, explicit = true, state = "granted", receipt = true, strict = true },
	}) do
		reset(); storage.reset()
		local stores, restore = install_stub_sys_storage()
		local modules, globals = {}, {}
		for _, name in ipairs({ "shardpilot.sdk", "shardpilot.crash", "shardpilot.platform", "shardpilot.consent_policy" }) do modules[name] = package.loaded[name] end
		for _, name in ipairs({ "init", "update", "final", "on_message", "on_input", "host_age_band", "present_consent_notice", "window", "print" }) do globals[name] = _G[name] end
		local request, actual = http.request, nil
		local result
		local ok, err = pcall(function()
			http.request = function(url, method, callback, headers, body)
				requests[#requests + 1] = { url = url, method = method, body = body }
				local consent = url:find("/v1/consent", 1, true) ~= nil
				callback(nil, nil, { status = consent and 200 or 202,
					response = consent and '{"recorded":true,"replayed":false}' or '{"accepted":1}' })
			end
			if case.seed then
				local seed = dofile("shardpilot/sdk.lua")
				assert_true(seed.init(config()), "setup: actual SDK initializes")
				assert_true(seed.identify("user-example"))
				assert_true(seed.set_consent(true), "setup: actual grant is recorded")
				assert_equal(storage.load(identity_scope).consent_analytics, "granted", "setup: durable grant")
				local closed = false
				seed.shutdown(nil, function(value) closed = value end)
				assert_true(closed, "setup: the seed client fully closes")
				storage.reset(); requests = {}
			end
			local policy = require("shardpilot.consent_policy")
			local decision = {
				regime = policy.SOFT_OPT_OUT, plan_used = true,
				consent_text_version = "fixture-notice", presented_language = "en", policy_version = "fixture-policy",
				explicit_grant_required = false, analytics_choice_default = policy.CHOICE_DEFAULT_ON,
				crash_profile = policy.CRASH_OFF, valid_for_seconds = 1000, operation_blocks = {},
			}
			package.loaded["shardpilot.consent_policy"] = setmetatable({
				prepare = function(_, callback) callback(decision) end, invalidate = function() end,
			}, { __index = policy })
			actual = dofile("shardpilot/sdk.lua")
			local initialize, init_calls, restored = actual.init, 0, nil
			actual.init = function(...)
				init_calls = init_calls + 1
				local value, reason = initialize(...)
				restored = actual.get_consent_state()
				return value, reason
			end
			package.loaded["shardpilot.sdk"] = actual
			package.loaded["shardpilot.platform"] = { detect = function() return "windows" end }
			package.loaded["shardpilot.crash"] = { shutdown = function() return true end }
			local listener, notices, pending_answer = nil, 0, nil
			window = { WINDOW_EVENT_FOCUS_GAINED = "focus_gained", set_listener = function(value) listener = value end }
			print = function() end
			assert(loadfile("examples/minimal/main.script"))()
			host_age_band = function() return "adult" end
			if case.explicit then
				present_consent_notice = function(_, callback)
					notices = notices + 1
					pending_answer = function() callback(case.choice, true) end
				end
			end
			init(nil)
			assert_equal(init_calls, 0, "setup: no real SDK client before the screen's final answer")
			if pending_answer then
				local deliver = pending_answer
				pending_answer = nil
				deliver()
			end
			update(nil, 0)
			assert_equal(init_calls, 1, "setup: real example initializes the actual SDK exactly once")
			assert_equal(restored, case.seed and "granted" or "unknown", "setup: persisted decision really restores")
			local state = actual.get_consent_state()
			local persisted = storage.load(identity_scope).consent_analytics
			local receipts = {}
			for _, sent in ipairs(requests) do
				if sent.url:find("/v1/consent", 1, true) then receipts[#receipts + 1] = json.decode(sent.body) end
			end
			local from = #requests
			local tracked, reason = actual.track("soft_consent_fixture", { synthetic = true })
			local flushed, flush_reason
			local flush_started, start_reason = actual.flush(1, function(value, code)
				flushed, flush_reason = value, code
			end)
			assert_true(flush_started, "setup: the public bounded flush starts: " .. tostring(start_reason))
			actual.update(0)
			local batches = 0
			for i = from + 1, #requests do if requests[i].url:find("events:batch", 1, true) then batches = batches + 1 end end
			result = string.format("%s restored=%s state=%s durable=%s receipts=%d event_batches=%d tracked=%s/%s flush=%s/%s",
				case.name, tostring(restored), tostring(state), tostring(persisted), #receipts, batches,
				tostring(tracked), tostring(reason), tostring(flushed), tostring(flush_reason))
			assert_equal(state, case.state, "the actual SDK follows the player's SOFT choice")
			if case.state == "unknown" then
				assert_true(persisted ~= "granted", "the untouched default cannot write a grant")
			else
				assert_equal(persisted, case.state, "the decision is durable")
			end
			assert_equal(#receipts, case.receipt ~= nil and 1 or 0, "only an explicit decision creates a receipt")
			if case.receipt ~= nil then assert_equal(receipts[1].categories.analytics, case.receipt) end
			if case.state == "granted" then
				assert_true(tracked and batches > 0, "explicit On really opens transmission")
			else
				assert_true(not tracked and batches == 0, "Off/default cannot open transmission")
				assert_equal(reason, case.state == "denied" and "consent_denied" or "consent_unknown")
			end
			if case.strict then
				decision.regime = policy.STRICT_OPT_IN
				decision.explicit_grant_required = true
				decision.analytics_choice_default = policy.CHOICE_DEFAULT_OFF
				assert_true(listener ~= nil, "setup: the real example installs its lifecycle listener")
				listener(nil, window.WINDOW_EVENT_FOCUS_GAINED, nil)
				update(nil, 0); update(nil, 0)
				assert_equal(notices, 1, "an explicit SOFT grant already satisfies the later strict choice")
				assert_equal(init_calls, 1, "the explicit grant's client is not needlessly replaced")
				assert_equal(actual.get_consent_state(), "granted")
				local count = 0
				for _, sent in ipairs(requests) do if sent.url:find("/v1/consent", 1, true) then count = count + 1 end end
				assert_equal(count, 1, "the same explicit grant must not be recorded twice")
			end
		end)
		if actual then actual.shutdown(nil, function() end) end
		http.request = request
		for _, name in ipairs({ "shardpilot.sdk", "shardpilot.crash", "shardpilot.platform", "shardpilot.consent_policy" }) do package.loaded[name] = modules[name] end
		for _, name in ipairs({ "init", "update", "final", "on_message", "on_input", "host_age_band", "present_consent_notice", "window", "print" }) do _G[name] = globals[name] end
		restore(); storage.reset()
		print("SOFT consent scene " .. (result or case.name) .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
		if ok then passed = passed + 1 else failed = failed + 1; errors[#errors + 1] = case.name .. ": " .. tostring(err) end
	end
	print(string.format("SOFT consent total: %d pass, %d fail", passed, failed))
	assert_equal(failed, 0, table.concat(errors, "\n"))
end)()

-- Actual public shutdown, transport acknowledgement and storage adapter; the
-- sys persistence backend is the existing table-backed test fixture.
;(function()
 local passed, failed = 0, 0
 for _, mode in ipairs({ "healthy", "recover", "deadline" }) do
  reset(); storage.reset()
  local previous_socket, previous_http = socket, http.request
  local _, restore = install_stub_sys_storage()
  socket = { now = 1000, gettime = function() return socket.now end }
  local handle, state, detail
  local ok, err = pcall(function()
   seed_granted_consent()
   local issues, calls = {}, {}
   local public = require("shardpilot.sdk")
   handle = assert(public.new(config({ flush_interval_seconds = 9999,
    diagnostics = function(issue) issues[#issues + 1] = issue end })))
   state = require("test.inspect_client").state(handle)
   assert_true(handle:identify("user-example"))
   assert_true(handle:track("shutdown_ack_fixture", { synthetic = true }))
   local held = hold_http_requests()
   assert_true(handle:shutdown(1, function(value, code)
    calls[#calls + 1] = { value = value, code = code }
   end))
   assert_equal(#calls, 0, "setup: shutdown really waits for the held HTTP response")
   local target
   for _, event in ipairs(storage.load_spool(identity_scope)) do
    if event.event_name == "shutdown_ack_fixture" then target = event.event_id end
   end
   assert_true(target ~= nil, "setup: the actual shutdown captured the target before acknowledgement")
   local writable, writes = mode == "healthy", 0
   local save = sys.save
   sys.save = function(path, record)
    if path:sub(-6) == "-spool" and not writable then writes = writes + 1; return false end
    return save(path, record)
   end
   while held[1] do release_held_request(held); handle:update(0) end
   assert_true(handle:snapshot().published > 0, "setup: the actual SDK processed an acknowledgement")
   local function retained()
    for _, event in ipairs(storage.load_spool(identity_scope)) do
     if event.event_id == target then return true end
    end
    return false
   end
   detail = string.format("mode=%s callbacks=%d live=%s rewrite=%s retained=%s writes=%d",
    mode, #calls, tostring(state.initialized), tostring(state.spool_rewrite_pending), tostring(retained()), writes)
   if mode ~= "healthy" then
    assert_true(writes > 0, "setup: the acknowledged-copy removal rewrite really failed")
    assert_true(state.spool_rewrite_pending and retained(), "setup: the acknowledged copy remains in the persisted fixture")
    assert_equal(#calls, 0, "shutdown must wait for acknowledged-copy cleanup")
    assert_true(state.initialized, "the close must stay alive while cleanup is owed")
    local attempts = writes
    handle:update(0)
    assert_true(writes > attempts, "closing retries storage even before the batching cadence")
    assert_equal(#calls, 0, "a failed retry still cannot complete shutdown")
    if mode == "recover" then
     writable = true; socket.now = socket.now + 0.25; handle:update(0)
    else
     socket.now = socket.now + 1; handle:update(0)
    end
   end
   assert_equal(#calls, 1, "the close answers once")
   assert_equal(calls[1].value, mode ~= "deadline", "the answer reflects completed cleanup")
   assert_equal(calls[1].code, mode == "deadline" and "spool_persist_failed" or nil, "cleanup deadline code")
   assert_equal(state.initialized, false, "every completed or expired close tears down")
   if mode == "deadline" then
    assert_true(retained(), "a failed cleanup is reported rather than pretending the stale copy is gone")
    local shutdown_issues = 0
    for _, issue in ipairs(issues) do
     if issue.scope == "shutdown" and issue.code == "spool_persist_failed" then shutdown_issues = shutdown_issues + 1 end
    end
    assert_equal(shutdown_issues, 1, "the deadline produces one shutdown storage diagnostic")
   else
    assert_equal(state.spool_rewrite_pending, false, "successful shutdown has no acknowledged-copy debt")
    assert_equal(retained(), false, "successful cleanup removed the persisted target")
    storage.reset(); http.request = previous_http
    local replacement = assert(public.new(config({ flush_interval_seconds = 9999 })))
    local replacement_state = require("test.inspect_client").state(replacement)
    assert_equal(replacement_state:spool_pending(), false, "a replacement cannot replay the acknowledged target")
    local replacement_calls = {}
    assert_true(replacement:shutdown(1, function(value, code) replacement_calls[#replacement_calls + 1] = { value, code } end))
    assert_equal(#replacement_calls, 1); assert_equal(replacement_calls[1][1], true); assert_equal(replacement_calls[1][2], nil)
   end
   socket.now = socket.now + 2; handle:update(0)
   assert_equal(#calls, 1, "later ticks do not answer again")
   print("shutdown ack result " .. mode .. " value=" .. tostring(calls[1].value) .. " code=" .. tostring(calls[1].code))
  end)
  if state and state.initialized then state:finish_teardown() end
  http.request, socket = previous_http, previous_socket
  restore(); storage.reset()
  print("shutdown ack scene " .. (detail or mode) .. ": " .. (ok and "PASS" or "FAIL " .. tostring(err)))
  if ok then passed = passed + 1 else failed = failed + 1 end
 end
 print(string.format("shutdown ack total: %d pass, %d fail", passed, failed))
 assert_equal(failed, 0, "acknowledged-copy shutdown scenes")
end)()

-- A bounded flush owns exact summaries built by its step, across host reentry.
;(function()
 local failures = {}
 for _, rejected in ipairs({ false, true }) do
  reset(); storage.reset(); seed_granted_consent()
  local _, restore = install_stub_sys_storage()
  local client, post_id, hooks = nil, nil, 0
  client = assert(sdk.new(config({ batch_size = 1, flush_interval_seconds = 9999,
   request_compression_enabled = false, token_provider = function(callback)
    hooks = hooks + 1
    client:observe_ping_ms(37)
    assert_true(client:session_end("hook_end"))
    for _, event in ipairs(client.queue.items) do
     if event.event_name == "network_summary" then post_id = event.event_id end
    end
    assert_true(post_id ~= nil, "the hook built its own summary")
    callback("synthetic-provider-token", nil, nil)
   end })))
  assert_true(client:session_start()); assert_true(client:track("held_before_flush"))
  local original = client:pending_delivery_ids()
  local request, held = http.request, {}
  http.request = function(url, method, callback, headers, body)
   local payload = json.decode(body)
   if body:find("network_summary", 1, true) then
    if rejected then callback(nil, nil, { status = 400, response = "{}" })
    else held[#held + 1] = callback end
   else callback(nil, nil, { status = 202, response = json.encode({ accepted = #payload.events }) }) end
  end
  local calls = {}
  assert_true(client:bounded_flush(60, function(ok, code) calls[#calls + 1] = { ok, code } end))
  assert_equal(hooks, 1); assert_true(not original[post_id], "the summary was created after the call")
  local pending = client:pending_delivery_ids()
  for event_id in pairs(original) do assert_equal(pending[event_id], nil, "every call-time event delivered") end
  local correct = #calls == 1 and calls[1][1] == true and calls[1][2] == nil
  socket.now = socket.now + 61; client:update(0)
  http.request = request; client:finish_teardown(); restore(); storage.reset()
  if not correct then failures[#failures + 1] = rejected and "a host summary's rejection contaminated the call" or "the call waited for a host summary" end
  assert_equal(#calls, 1, "the call answers exactly once")
  print("bounded flush excludes host summary " .. tostring(rejected) .. ": " .. tostring(correct))
 end
 assert_equal(#failures, 0, table.concat(failures, "; "))
end)()

-- The bundle asserts the full wire profile; SDK capture deliberately checks
-- the closed host fields and structural locale grammar, not registry membership.
;(function()
	local validator = require "shardpilot.non_objection"
	local file = assert(io.open("test/golden/advisory-non-objection.v1.json", "rb"))
	local bundle = json_decode(file:read("*a")); file:close()
	local host_fields = { "advisory", "age_evidence_class", "attestation", "notice_version", "notice_locale", "policy_version" }
	local host_set = {}; for _, key in ipairs(host_fields) do host_set[key] = true end
	local passed, failures = 0, {}
	local function scene(name, run)
		local ok, err = pcall(run)
		print("non-objection validation " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
		if ok then passed = passed + 1 else failures[#failures + 1] = name .. ": " .. tostring(err) end
	end
	local function fresh()
		local request, record = json_decode(bundle.golden.request), {}
		for _, key in ipairs(host_fields) do record[key] = request[key] end
		return record
	end
	local function at(record, path)
		for i = 1, #path do record = record[path[i]] end
		return record
	end
	local function refuse(record)
		local copy, err = validator.snapshot(record)
		assert_equal(copy, nil); assert_equal(err, "non_objection_invalid")
	end
	scene("exact profile and decoded goldens", function()
		assert_equal(bundle.version, 1); assert_equal(bundle.status, "contract_only")
		assert_equal(bundle.method, "POST"); assert_equal(bundle.path, "/v1/consent")
		local expected = { assert_formats = true, required_formats = {
			date = { kind = "date" }, ["date-time"] = { kind = "date-time" },
			["utf8-bytes-512"] = { kind = "utf8_bytes", min_bytes = 1, max_bytes = 512 },
			["utf8-bytes-128"] = { kind = "utf8_bytes", min_bytes = 1, max_bytes = 128 },
			["bcp47-2-35-bytes"] = { kind = "bcp47", min_bytes = 2, max_bytes = 35 },
		} }
		assert_equal(encode_value(bundle.validation_profile), encode_value(expected))
		local function formats(node)
			if type(node) ~= "table" then return end
			if node.format then assert_true(expected.required_formats[node.format] ~= nil, "known required format") end
			for _, child in pairs(node) do formats(child) end
		end
		formats(bundle.request_schema); formats(bundle.response_schema)
		assert_equal(bundle.request_schema.additionalProperties, false)
		assert_equal(#bundle.request_schema.required, 15)
		local request = json_decode(bundle.golden.request)
		for _, key in ipairs(bundle.request_schema.required) do assert_true(request[key] ~= nil, "golden requires " .. key) end
		assert_equal(request.admission_basis, "advisory_non_objection"); assert_equal(request.purpose, "analytics")
		assert_equal(request.kind, "anon"); assert_equal(request.categories, nil)
		assert_equal(encode_value(assert(validator.snapshot(fresh()))), encode_value(fresh()))
		assert_equal(bundle.golden.response, '{"recorded":true,"replayed":false,"admission_basis":"advisory_non_objection"}\n')
		assert_equal(encode_value(assert(validator.response(json_decode(bundle.golden.response)))), encode_value(json_decode(bundle.golden.response)))
	end)
	local function required(node, path)
		for _, key in ipairs(node.required or {}) do
			if #path > 0 or host_set[key] then
				scene("missing " .. table.concat(path, ".") .. "." .. key, function()
					local record = fresh(); at(record, path)[key] = nil; refuse(record)
				end)
				local next_path = {}; for i, part in ipairs(path) do next_path[i] = part end
				next_path[#next_path + 1] = key
				required(node.properties[key], next_path)
			end
		end
	end
	required(bundle.request_schema, {})
	for _, path in ipairs({ {}, { "advisory" }, { "advisory", "matrix" }, { "attestation" } }) do
		scene("unknown field in " .. table.concat(path, "."), function()
			local record = fresh(); at(record, path).unexpected = true; refuse(record)
		end)
	end
	for _, key in ipairs({ "workspace_key", "app_key", "environment_key", "actor_identifier", "kind", "decided_at", "idempotency_key", "purpose", "admission_basis", "categories" }) do
		scene("host cannot supply " .. key, function() local record = fresh(); record[key] = "override"; refuse(record) end)
	end
	for _, key in ipairs(bundle.request_schema.properties.attestation.required) do
		for _, value in ipairs({ false, 1, "true" }) do
			scene("attestation " .. key .. "=" .. tostring(value), function()
				local record = fresh(); record.attestation[key] = value; refuse(record)
			end)
		end
	end
	for case_index, case in ipairs({
		{ { "age_evidence_class" }, "child" }, { { "age_evidence_class" }, "unknown" },
		{ { "advisory", "jurisdiction" }, "gb" }, { { "advisory", "jurisdiction" }, "OTHER" },
		{ { "advisory", "matrix", "docs_commit" }, string.rep("a", 39) },
		{ { "advisory", "matrix", "file_sha256" }, string.rep("A", 64) },
		{ { "advisory", "matrix", "date" }, "2026-02-30" }, { { "advisory", "matrix", "date" }, "1900-02-29" },
		{ { "advisory", "row_id" }, "" }, { { "advisory", "row_id" }, string.char(255) },
		{ { "notice_version" }, "invalid notice" }, { { "policy_version" }, string.rep("p", 65) },
		{ { "notice_locale" }, "x" }, { { "notice_locale" }, "en_US" },
		{ { "notice_locale" }, "en--US" }, { { "notice_locale" }, "en-a" },
	}) do
		scene("invalid " .. case_index .. " " .. table.concat(case[1], "."), function()
			local record, path = fresh(), case[1]
			local parent = {}; for i = 1, #path - 1 do parent[i] = path[i] end
			at(record, parent)[path[#path]] = case[2]; refuse(record)
		end)
	end
	scene("row bound counts Unicode scalars", function()
		local record = fresh(); record.advisory.row_id = string.rep(string.char(240, 159, 152, 128), 64)
		assert_true(validator.snapshot(record) ~= nil)
		record.advisory.row_id = record.advisory.row_id .. "a"; refuse(record)
	end)
	scene("structural locale subset and valid leap date", function()
		for _, locale in ipairs({ "zz", "zh-Hant-TW", "i-klingon", "x-abcdefgh-abcdefgh-abcdefgh-abcdef" }) do
			local record = fresh(); record.notice_locale = locale; record.advisory.matrix.date = "2000-02-29"
			assert_true(validator.snapshot(record) ~= nil, "registry membership remains a server decision")
		end
	end)
	scene("snapshot is detached and validation sends nothing", function()
		local count, record = #requests, fresh(); local captured = assert(validator.snapshot(record))
		record.advisory.matrix.date = "bad"; record.attestation.did_not_object = false; record.notice_locale = "bad!"
		assert_equal(captured.advisory.matrix.date, "2026-10-07"); assert_equal(captured.attestation.did_not_object, true)
		assert_equal(captured.notice_locale, "en"); assert_equal(#requests, count)
	end)
	for _, field in ipairs({ "recorded", "replayed", "admission_basis" }) do
		scene("acknowledgement requires " .. field, function()
			local value = json_decode(bundle.golden.response); value[field] = nil
			local copy, err = validator.response(value); assert_equal(copy, nil); assert_equal(err, "non_objection_response_invalid")
		end)
	end
	for _, pair in ipairs({ { "recorded", false }, { "replayed", "false" }, { "admission_basis", "consent" }, { "categories", true } }) do
		scene("invalid acknowledgement " .. pair[1], function()
			local value = json_decode(bundle.golden.response); value[pair[1]] = pair[2]; assert_equal(validator.response(value), nil)
		end)
	end
	scene("replay acknowledgement is accepted", function()
		local value = json_decode(bundle.golden.response); value.replayed = true
		assert_equal(assert(validator.response(value)).replayed, true)
	end)
	print(string.format("non-objection validation total: %d pass, %d fail", passed, #failures))
	assert_equal(#failures, 0, table.concat(failures, "; "))
end)()

-- Real client, transport and storage scenes for separate non-objection admission.
;(function()
	local file = assert(io.open("test/golden/advisory-non-objection.v1.json", "rb"))
	local bundle = json_decode(file:read("*a")); file:close()
	local profile_file = assert(io.open("test/golden/advisory-non-objection.publishable.v1.json", "rb"))
	local publishable = json_decode(profile_file:read("*a")); profile_file:close()
	local clock, ids = require "shardpilot.clock", require "shardpilot.id"
	local function record(source)
		local request, out = json_decode((source or bundle).golden.request), {}
		for _, key in ipairs({ "advisory", "age_evidence_class", "attestation", "notice_version", "notice_locale", "policy_version" }) do out[key] = request[key] end
		return out
	end
	local passed, failures = 0, {}
	local function scene(name, run)
		reset(); storage.reset()
		local previous_socket, previous_request = socket, http.request
		local previous_iso, previous_uuid = clock.iso_utc, ids.uuid_v7
		local stores, restore = install_stub_sys_storage()
		socket = { now = 1000, gettime = function() return socket.now end }
		local held = hold_http_requests()
		local function answer(index, status, body)
			assert_true(held[index] ~= nil, "a real request must precede its response")
			held[index](nil, nil, { status = status or 200, response = body or bundle.golden.response })
		end
		local function start(client, value)
			local calls = {}
			local ok, code = client:record_non_objection(value or record(), function(value, err) calls[#calls + 1] = { value, err } end)
			return calls, ok, code
		end
		local ok, err = pcall(run, start, answer, held, stores)
		storage.reset(); restore(); socket, http.request = previous_socket, previous_request
		clock.iso_utc, ids.uuid_v7 = previous_iso, previous_uuid
		clock.learn(clock.unix_ms() / 1000)
		print("non-objection recording " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
		if ok then passed = passed + 1 else failures[#failures + 1] = name .. ": " .. tostring(err) end
	end
	local function new(options) return assert(sdk.new(options or config({ flush_interval_seconds = 9999 }))) end
	local function settled(calls, ok, code)
		assert_equal(#calls, 1, "one bounded answer"); assert_equal(calls[1][1], ok); assert_equal(calls[1][2], code)
	end
	scene("decoded golden wire and ACK open ordinary analytics without a grant", function(start, answer)
		local golden = json_decode(bundle.golden.request)
		local c = new(config({ workspace_key = golden.workspace_key, app_key = golden.app_key,
			environment_key = golden.environment_key, anonymous_id = golden.actor_identifier,
			consent_kind_emission_enabled = false, flush_interval_seconds = 9999 }))
		clock.iso_utc = function() return golden.decided_at end
		ids.uuid_v7 = function() return golden.idempotency_key end
		local calls, ok = start(c); assert_true(ok); assert_equal(#requests, 1)
		assert_equal(encode_value(json_decode(requests[1].body)), encode_value(golden))
		assert_equal(requests[1].headers.Authorization, "Bearer client-token-placeholder")
		answer(1); settled(calls, true)
		assert_equal(c.consent_state, "unknown"); assert_equal(c.consent_decided_at, nil)
		assert_equal(c:snapshot().consent_recorded, 0); assert_equal(c:snapshot().consent_failed, 0)
		assert_true(c:track("after_trusted_ack"))
		assert_equal(type(require("shardpilot.sdk").record_non_objection), "function")
		assert_equal(#c.consent_outbox, 0)
	end)
	scene("every event is later than the declaration", function(start, answer)
		for _, ms in ipairs({ 0, 951782400000, 1709164800000, 1709251199000, 1735689599000, 1789905600000, 4107542400000 }) do
			assert_equal(clock.from_iso(clock.iso_utc(ms)), ms)
		end
		assert_equal(clock.from_iso("2026-09-20"), nil)
		socket.now = 1789905600.4
		local c = new(); start(c); assert_true(c:session_start()); assert_true(c:track("same_second"))
		socket.now = 1789905601.2; assert_true(c:track("next_second"))
		socket.now = 1789905603.9; assert_true(c:track("later"))
		socket.now = 1789819200; assert_true(c:track("clock_set_back"))
		answer(1); c:flush()
		local declared, times = json_decode(requests[1].body).decided_at, {}
		for _, event in ipairs(json_decode(requests[2].body).events) do
			assert_true(event.event_ts > declared, event.event_name .. " at " .. event.event_ts)
			times[#times + 1] = event.event_ts:sub(-8)
		end
		assert_equal(declared:sub(-8), ":00.400Z")
		assert_equal(table.concat(times, " "), ":00.401Z :00.401Z :01.200Z :03.900Z :00.401Z")
	end)
	-- One launch of a player whose device clock is wrong: the policy answer, the
	-- receipt, the token and the first event. v0.22.2 to v0.25.0 refuse the
	-- answer when the clock is five minutes ahead, and nothing after it runs.
	local policy_file = assert(io.open("test/golden/consent-policy-resolved-advisory.json", "rb"))
	local policy_body = policy_file:read("*a"); policy_file:close()
	local served, dated = 1789905600, { date = "Sun, 20 Sep 2026 12:00:00 GMT" }
	for _, case in ipairs({ { "right", 0 }, { "10 minutes ahead", 600 }, { "1 day ahead", 86400 }, { "1 year ahead", 31536000 },
		{ "10 minutes behind", -600 }, { "1 day behind", -86400 } }) do
		for _, refused in ipairs({ false, true }) do
			scene("device clock " .. case[1] .. (refused and ", analytics refused" or ""), function(start, answer, held)
				socket.now = served + case[2]
				local function reply(status, body) held[#held](nil, nil, { status = status, response = body, headers = dated }) end
				local decision
				require("shardpilot.consent_policy").prepare({ app_url = "https://policy.example", workspace_key = "ws_1",
					app_key = "app_1", environment_key = "env_1", app_version = "1.2.3", locale = "en-GB", platform = "windows",
					advisory = true }, function(value) decision = value end)
				reply(200, policy_body)
				assert_equal(decision.reason, "plan_unsigned"); assert_equal(decision.advisory.estimate, "SOFT_OPT_OUT")
				local mints = 0
				local c = new(config({ flush_interval_seconds = 9999, token_provider = function(cb)
					mints = mints + 1; cb("token", (served + 300) * 1000)
				end }))
				local value = record(); value.advisory.matrix = decision.advisory.matrix
				value.advisory.row_id, value.advisory.jurisdiction = decision.advisory.row_id, decision.advisory.jurisdiction
				if refused then
					assert_true(c:set_consent(false)); reply(200, '{"recorded":true}')
					local before = #requests
					local _, ok = start(c, value); assert_equal(ok, false, "a refusal is not reopened")
					c:track("unheard"); c:flush(); assert_equal(#requests, before)
					return
				end
				local calls = start(c, value); reply(200, bundle.golden.response); settled(calls, true)
				for i = 1, 3 do
					assert_true(c:track("heard")); c:flush(); assert_true(requests[#requests].url:find("/v1/events:batch", 1, true) ~= nil)
					reply(202, '{"accepted":1}')
				end
				assert_equal(#requests, 5); assert_equal(mints, 1, "a token of the server's time is minted once")
				socket.now = socket.now + 250; assert_true(c:track("later")); c:flush()
				assert_equal(mints, 2, "and replaced before the server ends it")
			end)
		end
	end
	for _, mode in ipairs({ "failed mint", "dual failed mint" }) do
		scene(mode .. " cannot use a publishable fallback", function(start)
			local mints = 0
			local opts = config({ publishable_key = "sp_ingest_publishable_key", token_provider = function(cb) mints = mints + 1; cb(nil, nil, "unavailable") end })
			if mode == "failed mint" then opts.publishable_key = nil end
			if mode == "dual failed mint" then opts.app_url = "https://config.example.invalid" end
			local c = new(opts); local calls, ok = start(c)
			assert_equal(#requests, 0)
			assert_true(ok); assert_equal(mints, 1, "the real recording path attempted a trusted mint")
			assert_true(c.non_objection ~= nil); assert_equal(#c.consent_outbox, 1)
			socket.now = socket.now + 3; c:update(0); settled(calls, false, "non_objection_timeout")
		end)
	end
	scene("transient retry preserves exact body and key", function(start, answer)
		local c = new(config({ http_timeout_seconds = 30 })); local calls = start(c)
		local body = requests[1].body; answer(1, 503); assert_equal(#calls, 0)
		socket.now = socket.now + 2; c:try_send_consent_outbox()
		assert_equal(#requests, 2); assert_equal(requests[2].body, body)
		answer(2, 200, bundle.golden.response:gsub('"replayed":false', '"replayed":true'))
		settled(calls, true); answer(2); settled(calls, true)
	end)
	for _, response in ipairs({ { "locale refusal", 400, '{"error":{"code":"notice_locale_invalid"}}', "http_400" },
		{ "false ACK", 200, '{"recorded":false,"replayed":false,"admission_basis":"advisory_non_objection"}', "non_objection_response_invalid" },
		{ "malformed ACK", 200, "garbled", "non_objection_response_invalid" } }) do
		scene(response[1] .. " is terminal for this record", function(start, answer)
			local c, value = new(), record(); value.notice_locale = "zz"
			local calls = start(c, value); answer(1, response[2], response[3]); settled(calls, false, response[4])
			socket.now = socket.now + 30; c:try_send_consent_outbox()
			assert_equal(#requests, 1); assert_equal(#c.consent_outbox, 0); assert_equal(c.consent_state, "unknown")
			assert_equal(c:track("terminal_record_stays_closed"), false)
		end)
	end
	scene("restore parks until a fresh matching host call", function(start, answer)
		local c = new(); local old_calls = start(c); local original = requests[1].body
		c:finish_teardown(); settled(old_calls, false, "shutdown"); storage.reset()
		local restored = new(); restored:update(10); restored:try_send_consent_outbox()
		assert_equal(#requests, 1); assert_equal(#restored.consent_outbox, 1)
		local fresh_calls = start(restored); assert_equal(#requests, 2); assert_equal(requests[2].body, original)
		answer(1); assert_equal(#fresh_calls, 0, "old launch ACK has no authority")
		answer(2); settled(fresh_calls, true)
	end)
	scene("failed append persists later but stays parked", function(start)
		local c, save = new(), sys.save
		sys.save = function(path, value) if path:find("consent%-outbox$") then return false end; return save(path, value) end
		local calls, ok, code = start(c); assert_equal(ok, false); assert_equal(code, "consent_outbox_write_failed")
		settled(calls, false, code); assert_equal(#requests, 0); assert_equal(#c.consent_outbox, 1)
		sys.save = save; c:try_send_consent_outbox(); assert_equal(#requests, 0)
		local fresh = start(c); assert_equal(#requests, 1); assert_equal(#fresh, 0)
	end)
	for _, decision in ipairs({ false, "denied_forced_minor" }) do
		scene("prior refusal " .. tostring(decision) .. " wins", function(start)
			local c = new(); assert_true(c:set_consent(decision))
			local count = #requests; local calls, ok = start(c)
			assert_equal(ok, false); settled(calls, false, "non_objection_ineligible"); assert_equal(#requests, count)
		end)
		scene("new refusal " .. tostring(decision) .. " fences a late ACK", function(start, answer)
			local c = new(); local calls = start(c); assert_true(c:set_consent(decision))
			settled(calls, false, "non_objection_superseded"); assert_equal(#requests, 2, "denial can dispatch after cancellation")
			assert_equal(json_decode(requests[2].body).categories.analytics, false)
			answer(1); settled(calls, false, "non_objection_superseded")
			assert_equal(c.consent_in_flight_key, json_decode(requests[2].body).idempotency_key, "late ACK cannot clear denial in flight")
			assert_equal(c.consent_state, decision == false and "denied" or decision)
		end)
	end
	scene("capacity never sacrifices a denial", function(start)
		local c = new()
		for i = 1, storage.max_consent_outbox_entries do
			assert_true(storage.append_consent_receipt(c.config, { workspace_id = c.config.workspace_id,
				app_id = c.config.app_id, environment_id = c.config.environment_id, actor_identifier = "other-actor",
				kind = "anon", anonymous_id = "other-actor", decided_at = "2026-10-22T12:00:00Z",
				idempotency_key = "denial-" .. i, categories = { analytics = false } }))
		end
		local calls, ok = start(c); assert_equal(ok, false); settled(calls, false, "consent_outbox_full")
		assert_equal(#storage.consent_outbox_receipts(c.config), 32); assert_equal(#requests, 0)
	end)
	for _, fence in ipairs({ "identity", "notice", "deadline", "shutdown" }) do
		scene(fence .. " fences old completion and allows no stale success", function(start, answer)
			local c = new(); local calls = start(c)
			local code = "non_objection_superseded"
			if fence == "identity" then assert_true(c:identify("new-user"))
			elseif fence == "notice" then local value = record(); value.notice_version = "notice-2"; start(c, value)
			elseif fence == "deadline" then socket.now = socket.now + 3; c:update(0); code = "non_objection_timeout"
			else c:shutdown(); code = "shutdown" end
			settled(calls, false, code); answer(1); settled(calls, false, code)
			assert_equal(c.consent_state, "unknown"); assert_equal(c:snapshot().consent_recorded, 0)
		end)
	end
	scene("a synchronous mint that takes too long answers the host and still sends the receipt", function(start, answer)
		local c = new(config({ token_provider = function(cb) socket.now = socket.now + 3; cb("client-token-placeholder") end }))
		local calls, ok, code = start(c)
		assert_true(ok, code); settled(calls, false, "non_objection_timeout"); assert_equal(#requests, 1)
		answer(1); settled(calls, false, "non_objection_timeout"); assert_true(c.non_objection_admission.acknowledged)
	end)
	scene("an asynchronous mint after the deadline still sends the receipt", function(start)
		local mint
		local c = new(config({ token_provider = function(cb) mint = cb end }))
		local calls = start(c); assert_true(mint ~= nil); socket.now = socket.now + 3; c:update(0)
		settled(calls, false, "non_objection_timeout"); mint("client-token-placeholder"); c:try_send_consent_outbox()
		assert_equal(#requests, 1)
	end)
	scene("a slow encoder answers the host and still sends the receipt", function(start)
		local c, encode = new(), json.encode
		json.encode = function(value) local encoded = encode(value); if value.admission_basis then socket.now = socket.now + 3 end; return encoded end
		local ok, calls = pcall(start, c); json.encode = encode
		assert_true(ok, calls); settled(calls, false, "non_objection_timeout"); assert_equal(#requests, 1)
	end)
	scene("completion reentrancy and duplicate transport answers", function(start, answer)
		local c, calls, between = new(), {}, nil
		assert_true(c:record_non_objection(record(), function(ok)
			calls[#calls + 1] = ok; assert_true(c:record_non_objection(record(), function(value) calls[#calls + 1] = value end))
			between = { c:track("between_ack_episodes") }
		end))
		answer(1); assert_equal(#requests, 2); answer(1); assert_equal(#calls, 1)
		assert_equal(between[1], true, "the same declaration goes on with the same events")
		answer(2); assert_equal(#calls, 2); assert_equal(calls[1], true); assert_equal(calls[2], true)
	end)
	scene("historic anonymous records never use the dual-mode key", function(start)
		local c = new(); start(c); c:finish_teardown(); storage.reset()
		local restored = new(config({ anonymous_id = "replacement-anon", publishable_key = "sp_ingest_publishable_key",
			app_url = "https://config.example.invalid" }))
		restored:try_send_consent_outbox(); assert_equal(#requests, 1); assert_equal(#restored.consent_outbox, 1)
		assert_equal(restored.consent_outbox[1].idempotency_key, json_decode(requests[1].body).idempotency_key)
		assert_true(restored:receipt_parked(restored.consent_outbox[1]), "the historic record reached the parking gate")
		assert_equal(restored:receipt_credential_available(restored.consent_outbox[1]), false)
		assert_true(restored:set_anonymous_id("third-anon"), "parked basis cannot wedge rotation")
		assert_equal(#requests, 1)
	end)
	scene("unknown state cannot supersede a retained refusal", function(start)
		local c = new()
		assert_true(storage.append_consent_receipt(c.config, { workspace_id = c.config.workspace_id,
			app_id = c.config.app_id, environment_id = c.config.environment_id, actor_identifier = c.anonymous_id,
			kind = "anon", anonymous_id = c.anonymous_id, decided_at = "2026-10-22T12:00:00Z",
			idempotency_key = "retained-refusal", categories = { analytics = false } }))
		c.consent_outbox = storage.consent_outbox_receipts(c.config)
		local calls, ok = start(c); assert_equal(ok, false); settled(calls, false, "non_objection_ineligible")
		assert_equal(#requests, 0)
	end)
	scene("verified actor and anonymous rotation fence", function(start, answer)
		local c = new(); assert_true(c:identify("verified-example")); local calls = start(c)
		assert_equal(json_decode(requests[1].body).kind, "user_verified")
		assert_equal(json_decode(requests[1].body).actor_identifier, "verified-example")
		assert_true(c:set_anonymous_id("new-anonymous-example")); settled(calls, false, "non_objection_superseded")
		answer(1); settled(calls, false, "non_objection_superseded")
	end)
	scene("scope change and close reject reentrant recording", function(start, answer)
		local c = new(); local calls = start(c); c.config.environment_id = "different-scope"
		c:try_send_consent_outbox(); settled(calls, false, "non_objection_superseded"); answer(1)
		local closed = {}
		assert_true(c:record_non_objection(record(), function(ok, code)
			closed[#closed + 1] = { ok, code }
			local accepted = c:record_non_objection(record()); assert_equal(accepted, false)
		end))
		assert_equal(json_decode(requests[2].body).environment_key, "different-scope")
		c:bounded_shutdown(1, function() end); settled(closed, false, "shutdown")
		assert_equal(#requests, 2)
	end)
	scene("unreadable basis never becomes a consent receipt", function(start, answer, held, stores)
		local c = new(); start(c); c:finish_teardown()
		local damaged
		for path, value in pairs(stores) do
			if path:find("consent%-outbox$") then value.receipts[1].attestation.eligible = false; damaged = value end
		end
		assert_true(damaged ~= nil); storage.reset(); local restored = new()
		assert_true(restored:outbox_write_held()); local calls, ok = start(restored)
		assert_equal(ok, false); settled(calls, false, "non_objection_ineligible"); assert_equal(#requests, 1)
		assert_equal(damaged.receipts[1].attestation.eligible, false, "unaccounted evidence was not overwritten")
	end)
	scene("undurable shutdown before fixed inverse restored", function(start)
		sys.get_save_file, sys.save, sys.load = nil, nil, nil
		local inspect = require "test.inspect_client"
		local class = inspect.class(require("shardpilot.client").new)
		local fixed = class.shutdown
		local file = assert(io.open("shardpilot/client.lua", "rb")); local source = file:read("*a"); file:close()
		local call = "\tnon_objection_recording.discard_undurable(self)\n"
		local first, last = source:find(call, 1, true)
		assert_true(first ~= nil and not source:find(call, last + 1, true), "one owned retirement call")
		local inverse = source:sub(1, first - 1) .. source:sub(last + 1)
		local compiled = assert((loadstring or load)(inverse, "@shutdown-retirement-inverse"))()
		local before = inspect.class(compiled.new).shutdown
		assert_true(before ~= fixed, "the actual inverse compiled into a distinct method")
		local results = {}
		for _, phase in ipairs({ "before", "fixed", "inverse", "restored" }) do
			class.shutdown = (phase == "before" or phase == "inverse") and before or fixed
			results[#results + 1] = { pcall(function()
				storage.reset(); local recovered, issues = false, {}
				local c = new(config({ token_provider = function(cb) cb(recovered and "client-token-placeholder" or nil, nil, "unavailable") end,
					diagnostics = function(issue) issues[#issues + 1] = issue end }))
				local calls, accepted = start(c); assert_true(accepted); assert_true(c.non_objection ~= nil)
				assert_equal(#c.consent_outbox, 1); assert_equal(#requests, 0, "setup reached a retained unsent basis")
				local done, code = c:shutdown(); recovered = true
				if not done then done, code = c:shutdown() end
				settled(calls, false, "shutdown"); assert_equal(c.consent_state, "unknown"); assert_equal(#requests, 0)
				if not done then
					assert_equal(#c.consent_outbox, 1); error("shutdown_pending_basis:" .. tostring(code), 0)
				end
				assert_equal(#c.consent_outbox, 0); assert_equal(c.initialized, false)
				local dropped = 0
				for _, issue in ipairs(issues) do if issue.scope == "non_objection" and issue.code == "shutdown_undurable" then dropped = dropped + issue.count end end
				assert_equal(dropped, 1, "retirement has an explicit reason")
			end) }
		end
		class.shutdown = fixed -- Inverse assignment restores the method before inspecting any result.
		for index, phase in ipairs({ "before", "fixed", "inverse", "restored" }) do
			local expected = phase == "fixed" or phase == "restored"
			print("non-objection shutdown " .. phase .. ": " .. (results[index][1] and "PASS" or "expected FAIL " .. tostring(results[index][2])))
			assert_equal(results[index][1], expected, phase)
			if not expected then assert_equal(results[index][2], "shutdown_pending_basis:consent_pending") end
		end
		assert_equal(class.shutdown, fixed)
	end)
	scene("undurable shutdown preserves denial and ignores late basis ACK", function(start, answer)
		storage.reset(); sys.get_save_file, sys.save, sys.load = nil, nil, nil
		local c = new(); local calls = start(c); assert_true(c:set_consent(false))
		settled(calls, false, "non_objection_superseded"); assert_equal(#requests, 2)
		local done, code = c:shutdown(); assert_equal(done, false); assert_equal(code, "consent_pending")
		assert_equal(#c.consent_outbox, 1); assert_equal(c.consent_outbox[1].categories.analytics, false)
		answer(1); assert_equal(c.consent_state, "denied"); assert_true(c.consent_send_in_flight)
		settled(calls, false, "non_objection_superseded"); answer(2); assert_true(c:shutdown())
	end)
	local function public_client(options)
		local handle = assert(require("test.inspect_client").wrap(require "shardpilot.sdk", true).new(options or config({ flush_interval_seconds = 9999 })))
		return handle, require("test.inspect_client").state(handle)
	end
	local function event_ack(answer, index)
		assert_contains(requests[index].url, "/v1/events:batch")
		answer(index, 202, json.encode({ accepted = #json_decode(requests[index].body).events }))
	end
	scene("publishable contract profile and golden receipt", function()
		assert_equal(publishable.profile, "advisory_non_objection_publishable"); assert_equal(publishable.version, 1)
		assert_equal(publishable.base_contract.artifact, "advisory-non-objection.v1.json")
		assert_equal(publishable.base_contract.sha256, "9463140ce26330158cee663fe2a11ffe1b601b88001c3562802af6c29cdaabe6")
		assert_equal(publishable.method, bundle.method); assert_equal(publishable.path, bundle.path)
		assert_equal(publishable.authentication.header, "Authorization"); assert_equal(publishable.authentication.scheme, "Bearer")
		assert_equal(publishable.authentication.credential, "workspace_publishable_ingest_key")
		assert_equal(publishable.actor.kind, "anon"); assert_equal(publishable.golden.response, bundle.golden.response)
	end)
	for _, identified in ipairs({ false, true }) do
		scene("publishable golden ACK with identified=" .. tostring(identified), function(start, answer)
			local golden = json_decode(publishable.golden.request)
			local h, c = public_client(config_mode_a({ workspace_key = golden.workspace_key, app_key = golden.app_key,
				environment_key = golden.environment_key, anonymous_id = golden.actor_identifier,
				spool_enabled = true, flush_interval_seconds = 9999 }))
			if identified then assert_true(h:identify("self-asserted-player")) end
			clock.iso_utc = function() return golden.decided_at end
			ids.uuid_v7 = function() return golden.idempotency_key end
			local calls, accepted = start(h, record(publishable)); assert_true(accepted); assert_equal(#requests, 1)
			assert_equal(requests[1].method, bundle.method); assert_contains(requests[1].url, bundle.path)
			assert_equal(requests[1].headers.Authorization, "Bearer sp_ingest_publishable_key")
			assert_equal(encode_value(json_decode(requests[1].body)), encode_value(golden))
			assert_true(h:track("before_device_ack")); h:flush(); assert_equal(#requests, 1, "it waits for the answer"); assert_equal(#calls, 0)
			answer(1); settled(calls, true); assert_equal(h:get_consent_state(), "unknown")
			assert_equal(c:snapshot().consent_recorded, 0); assert_true(h:track("after_device_ack"))
			assert_true(h:persist())
			assert_true(h:track_ad_impression_revenue("impression", "network", 1, "USD"))
			assert_true(h:flush(2)); assert_equal(#requests, 2)
			assert_contains(requests[2].body, '"event_name":"ad_impression_revenue"')
			event_ack(answer, 2); h:update(0)
			assert_true(c:snapshot().published > 0)
			assert_true(h:set_consent(false)); assert_equal(h:get_consent_state(), "denied")
			assert_equal(h:track("after_device_denial"), false)
			local denied, admitted = start(h, record(publishable)); assert_equal(admitted, false); settled(denied, false, "non_objection_ineligible")
		end)
	end
	for _, response in ipairs({ { 403, "http_403" }, { 200, "non_objection_response_invalid" } }) do
		scene("publishable refusal " .. response[2], function(start, answer)
			local h, c = public_client(config_mode_a()); local calls, accepted = start(h, record(publishable)); assert_true(accepted)
			answer(1, response[1], '{}'); settled(calls, false, response[2])
			assert_equal(h:track("refused_basis"), false); assert_equal(#c.consent_outbox, 0)
			assert_equal(h:get_consent_state(), "unknown")
		end)
	end
	for _, mode in ipairs({ "publishable", "token", "dual" }) do
		scene(mode .. " 401 follows credential refresh capability", function(start, answer)
			local mints = 0
			local opts = config({ http_timeout_seconds = 30, token_provider = function(cb)
				mints = mints + 1; cb("client-token-placeholder-" .. mints)
			end })
			if mode == "publishable" then opts = config_mode_a({ http_timeout_seconds = 30 }) end
			if mode == "dual" then opts.publishable_key = "sp_ingest_publishable_key"; opts.app_url = "https://config.example.invalid" end
			local h, c = public_client(opts); local calls, accepted = start(h, record(publishable)); assert_true(accepted)
			local body = requests[1].body; answer(1, 401)
			if mode == "publishable" then
				settled(calls, false, "unauthorized"); assert_equal(#c.consent_outbox, 0)
				assert_equal(c.non_objection, nil); assert_equal(h:track("unauthorized_basis"), false)
				socket.now = socket.now + 2; c:try_send_consent_outbox(); assert_equal(#requests, 1)
				answer(1, 401); settled(calls, false, "unauthorized")
			else
				assert_equal(#calls, 0); assert_equal(#c.consent_outbox, 1)
				assert_equal(requests[1].headers.Authorization, "Bearer client-token-placeholder-1")
				socket.now = socket.now + 2; c:try_send_consent_outbox(); assert_equal(#requests, 2)
				assert_equal(mints, 2); assert_equal(requests[2].headers.Authorization, "Bearer client-token-placeholder-2")
				assert_equal(requests[2].body, body); answer(2); settled(calls, true)
				assert_true(h:track("refreshed_basis"))
			end
			assert_equal(h:get_consent_state(), "unknown")
		end)
	end
	scene("publishable retry and relaunch require a current ACK", function(start, answer)
		local opts = config_mode_a({ http_timeout_seconds = 30, flush_interval_seconds = 9999 })
		local h, c = public_client(opts); local old, accepted = start(h, record(publishable)); assert_true(accepted)
		local body = requests[1].body; answer(1, 503); assert_equal(#old, 0)
		socket.now = socket.now + 2; c:try_send_consent_outbox(); assert_equal(#requests, 2)
		assert_equal(requests[2].body, body); c:finish_teardown(); settled(old, false, "shutdown"); storage.reset()
		local fresh, state = public_client(opts); fresh:update(0); assert_equal(#requests, 2)
		assert_equal(fresh:track("restored_without_ack"), false)
		local current, admitted = start(fresh, record(publishable)); assert_true(admitted); assert_equal(#requests, 3)
		assert_equal(requests[3].body, body); answer(2); assert_equal(#current, 0)
		answer(3); settled(current, true); assert_true(fresh:track("fresh_device_ack"))
		assert_equal(state.consent_state, "unknown")
	end)
	for _, acknowledged in ipairs({ false, true }) do
		scene("publishable identity fence after ACK=" .. tostring(acknowledged), function(start, answer)
			local h, c = public_client(config_mode_a()); local calls, accepted = start(h, record(publishable)); assert_true(accepted)
			if acknowledged then answer(1); settled(calls, true); assert_true(h:track("before_identity_change")) end
			assert_true(h:identify("another-self-asserted-player")); answer(1)
			if not acknowledged then settled(calls, false, "non_objection_superseded") end
			assert_equal(h:track("old_identity_ack"), false); assert_equal(c.non_objection_admission, nil)
			assert_equal(require("shardpilot.queue").size(c.queue), 0)
		end)
	end
	scene("publishable denial fences a pending ACK", function(start, answer)
		local h, c = public_client(config_mode_a()); local calls, accepted = start(h, record(publishable)); assert_true(accepted)
		assert_true(h:set_consent(false)); settled(calls, false, "non_objection_superseded")
		answer(1); settled(calls, false, "non_objection_superseded")
		assert_equal(h:track("late_device_ack"), false); assert_equal(c.non_objection_admission, nil)
		assert_equal(json_decode(requests[2].body).categories.analytics, false)
	end)
	scene("the declaration opens ordinary analytics and its answer delivers it", function(start, answer)
		local h, c = public_client(); local calls, from_callback = {}, nil
		local ok, code = h:track("before_declaration"); assert_equal(ok, false); assert_equal(code, "consent_unknown")
		assert_equal(h:session_start(), false); h:observe_ping_ms(100); h:observe_disconnect("before"); h:update(1)
		assert_equal(c:snapshot().enqueued, 0); assert_equal(c.session, nil); assert_equal(#requests, 0)
		assert_equal(#c.perf.frames, 0); assert_equal(#c.network.pings, 0); assert_equal(c.network.disconnect_count, 0)
		assert_true(h:record_non_objection(record(), function(value, err)
			calls[#calls + 1] = { value, err }; if value then from_callback = h:track("in_ack_callback") end
		end))
		assert_true(h:track("before_ack")); for _ = 1, 5 do h:update(1) end
		assert_equal(#requests, 1, "nothing but the declaration leaves before the answer")
		answer(1); settled(calls, true); assert_true(from_callback); assert_true(h:track("after_ack")); assert_equal(h:get_consent_state(), "unknown")
		h:observe_ping_ms(50); h:observe_disconnect("after"); h:update(0.1)
		assert_equal(#c.perf.frames, 6, "five frames while waiting and one after"); assert_equal(#c.network.pings, 1); assert_equal(c.network.disconnect_count, 1)
		assert_equal(c:snapshot().consent_recorded, 0); assert_equal((storage.load(c.config) or {}).consent_analytics, nil)
		local delivered = {}; assert_true(h:flush(2, function(value, err) delivered[#delivered + 1] = { value, err } end))
		assert_equal(#requests, 2); event_ack(answer, 2); h:update(0)
		assert_equal(#requests, 3, "the bounded flush also drains the later summaries")
		event_ack(answer, 3); h:update(0); settled(delivered, true)
		assert_true(c:snapshot().published > 0, "the real transport delivered admitted events")
	end)
	scene("singleton API and bounded shutdown drain", function(start, answer)
		local api = require "shardpilot.sdk"; api.shutdown()
		assert_true(api.supports("analytics_non_objection")); local missing = {}
		local ok, code = api.record_non_objection(record(), function(value, err) missing[#missing + 1] = { value, err } end)
		assert_equal(ok, false); assert_equal(code, "not_initialized"); settled(missing, false, code)
		assert_true(sdk.init(config({ spool_enabled = true, flush_interval_seconds = 9999 })))
		local calls = {}; assert_true(api.record_non_objection(record(), function(value, err) calls[#calls + 1] = { value, err } end))
		answer(1); settled(calls, true); assert_true(api.track("singleton_basis"))
		local closed = {}; assert_true(api.shutdown(2, function(value, err) closed[#closed + 1] = { value, err } end))
		local allowed, reason = api.track("too_late"); assert_equal(allowed, false); assert_equal(reason, "shutdown")
		assert_equal(#closed, 0); event_ack(answer, 2); api.update(0); settled(closed, true)
		assert_equal(api.track("after_close"), false); assert_equal(api.get_consent_state(), "unknown")
		assert_true(sdk.init(config())); assert_equal(api.track("relaunch_without_ack"), false); assert_equal(#requests, 2); api.shutdown()
	end)
	scene("events of a declaration are saved without a grant, and a denial deletes them", function(start, answer, held, stores)
		local h, c = public_client(config({ spool_enabled = true, flush_interval_seconds = 9999 }))
		start(h); assert_true(h:track("saved_while_waiting")); assert_true(h:persist())
		assert_contains(encode_value(stored_spool_record(stores)), "saved_while_waiting")
		assert_true(h:set_consent(false)); assert_not_contains(encode_value(stored_spool_record(stores) or {}), "saved_while_waiting")
		answer(1); h:update(1); for _, request in ipairs(requests) do assert_not_contains(request.body, "saved_while_waiting") end
	end)
	-- Launch 1 declares and gets no answer. What it saved belongs to that
	-- declaration and that player.
	for _, next_launch in ipairs({ "same", "other", "player", "refuses", "grants", "player grants", "undeclared" }) do
		scene("a wait survives the end of the game: " .. next_launch, function(start, answer, held, stores)
			local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
			local h, c = public_client(config(options))
			start(h); assert_true(h:track("launch_one_a")); socket.now = socket.now + 1; assert_true(h:track("launch_one_b"))
			local saved = {}; for i, event in ipairs(c.queue.items) do saved[i] = { event.event_id, event.event_ts } end
			assert_equal(select(2, c:flush()), "consent_receipt_pending"); assert_equal(#requests, 1)
			local closed = {}; h:shutdown(2, function(value, code) closed[#closed + 1] = { value, code } end)
			settled(closed, false, "pending"); local receipt = requests[1].body
			assert_contains(encode_value(stored_spool_record(stores)), "launch_one_b")

			socket.now = socket.now + 3600; storage.reset(); local before = #requests
			if next_launch:find("player", 1, true) then options.anonymous_id = "player-2" end
			h, c = public_client(config(options)); assert_equal(h:track("before_declaration"), false); h:flush(); h:update(1)
			assert_equal(#requests, before); assert_contains(encode_value(stored_spool_record(stores)), "launch_one_a", "it waits for this launch's declaration")
			if next_launch == "undeclared" then return end
			if next_launch == "refuses" then assert_true(h:set_consent(false)); answer(#requests, 200, '{"recorded":true}')
			elseif next_launch:find("grants", 1, true) then assert_true(h:set_consent(true)); answer(#requests, 200, '{"recorded":true}')
			else
				local value = record(); if next_launch == "other" then value.notice_version = "notice-2" end
				local calls = start(h, value); assert_equal(#requests, before + 1)
				assert_equal(requests[#requests].body == receipt, next_launch == "same", "the same receipt keeps the time of the first declaration")
				assert_true(h:track("launch_two")); h:flush(); assert_equal(#requests, before + 1)
				answer(#requests); settled(calls, true)
			end
			local sent = {}
			for _ = 1, 4 do
				local count = #requests; h:update(1); h:flush()
				if #requests == count then break end
				for _, event in ipairs(json_decode(requests[#requests].body).events or {}) do sent[#sent + 1] = event end
				event_ack(answer, #requests)
			end
			local names, expected = {}, {}
			for _, event in ipairs(sent) do
				if event.event_name ~= "perf_summary" then names[#names + 1] = event.event_name end
			end
			if next_launch == "same" or next_launch == "grants" then expected = { "launch_one_a", "launch_one_b", "app.session_ended" } end
			if next_launch == "same" or next_launch == "other" or next_launch == "player" then expected[#expected + 1] = "launch_two" end
			assert_equal(table.concat(names, ","), table.concat(expected, ","))
			for i = 1, expected[1] == "launch_one_a" and 2 or 0 do
				assert_equal(sent[i].event_id, saved[i][1]); assert_equal(sent[i].event_ts, saved[i][2], "its true time")
			end
			h:update(1); assert_not_contains(encode_value(stored_spool_record(stores) or {}), "launch_one")
		end)
	end
	for _, who in ipairs({ "player-1", "player-2" }) do
		scene("a grant stored before the launch covers only its own player: " .. who, function(start, answer, held, stores)
			local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
			local h, c = public_client(config_mode_a(options)); start(h, record(publishable)); assert_true(h:track("launch_one")); assert_true(h:persist()); c:finish_teardown(); storage.reset()
			local saved = encode_value(stored_spool_record(stores)); assert_contains(saved, "launch_one")
			options.anonymous_id, options.spool_enabled = who, false
			local kept, path = stored_spool_record(stores); h, c = public_client(config_mode_a(options)); assert_true(h:set_consent(true)); answer(#requests, 200, '{"recorded":true}')
			c:finish_teardown(); storage.reset(); stores[path] = kept
			options.spool_enabled = true; h, c = public_client(config_mode_a(options)); assert_equal(h:get_consent_state(), "granted")
			local before = #requests; assert_true(h:track("launch_two")); h:flush(); h:update(1)
			local body = ""; for i = before + 1, #requests do body = body .. requests[i].body end
			assert_equal(body:find("launch_one", 1, true) ~= nil, who == "player-1")
			assert_equal(encode_value(stored_spool_record(stores) or {}):find("launch_one", 1, true) ~= nil, who == "player-1")
		end)
	end
	for _, order in ipairs({ "persist", "flush, persist", "persist, flush" }) do
		scene("another player's grant ends what waited and keeps the fresh events: " .. order, function(start, answer, held, stores)
			local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
			local h, c = public_client(config_mode_a(options)); start(h, record(publishable)); assert_true(h:track("launch_one")); assert_true(h:persist()); c:finish_teardown(); storage.reset()
			options.anonymous_id = "player-2"; h, c = public_client(config_mode_a(options)); local before = #requests
			assert_true(h:set_consent(true)); assert_true(h:track("fresh_event"))
			for step in order:gmatch("%a+") do h[step](h) end
			local saved = encode_value(stored_spool_record(stores) or {})
			assert_not_contains(saved, "launch_one"); assert_contains(saved, "fresh_event", "a fresh event of the granting player stays on disk")
			answer(before + 1, 200, '{"recorded":true}'); h:flush()
			local body = ""; for i = before + 1, #requests do body = body .. requests[i].body end
			assert_contains(body, "fresh_event"); assert_not_contains(body, "launch_one")
		end)
	end
	scene("a record that cannot be read is still cleared by a denial", function(start, answer)
		local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
		local h, c = public_client(config(options)); start(h); answer(1); assert_true(storage.load_non_objection(c.config) ~= nil)
		local load = sys.load
		sys.load = function(path) if path:find("non-objection", 1, true) then error("synthetic read refusal") end return load(path) end
		local ok, err = pcall(h.set_consent, h, false); sys.load = load; assert_true(ok, err)
		assert_equal(storage.load_non_objection(c.config), nil)
	end)
	scene("an ineligible player ends what an earlier launch saved", function(start, answer, held, stores)
		local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
		local h, c = public_client(config(options)); start(h); answer(1); assert_true(h:track("launch_one")); assert_true(h:persist()); c:finish_teardown(); storage.reset()
		h, c = public_client(config(options)); assert_contains(encode_value(stored_spool_record(stores)), "launch_one"); assert_true(storage.load_non_objection(c.config) ~= nil)
		c.outbox_write_held = function() return true end
		local calls, accepted, code = start(h); assert_equal(accepted, false); assert_equal(code, "non_objection_ineligible"); settled(calls, false, code)
		assert_not_contains(encode_value(stored_spool_record(stores) or {}), "launch_one"); assert_equal(storage.load_non_objection(c.config), nil)
	end)
	for _, change in ipairs({ "denial", "minor", "stored denial", "environment" }) do
		scene("a recorded declaration ends with the choice: " .. change, function(start, answer)
			local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
			local h, c = public_client(config(options)); start(h); answer(1); assert_true(storage.load_non_objection(c.config) ~= nil)
			local mark = storage.load_non_objection(c.config)
			if change == "denial" then assert_true(h:set_consent(false)) elseif change == "minor" then assert_true(h:set_consent("denied_forced_minor"))
			elseif change == "stored denial" then
				assert_true(h:set_consent(false)); assert_true(storage.save_non_objection(c.config, mark)); c:finish_teardown(); storage.reset(); h, c = public_client(config(options))
			else
				c:finish_teardown(); storage.reset(); options.environment_key = "another-environment"; h, c = public_client(config(options))
				local before = #requests; start(h); assert_true(h:track("elsewhere")); h:flush(); assert_equal(#requests, before + 1, "another environment waits for its own answer")
				return
			end
			assert_equal(storage.load_non_objection(c.config), nil)
		end)
	end
	for _, status in ipairs({ 200, 400 }) do
		scene("a declaration recorded in an earlier launch sends at once, then " .. status, function(start, answer)
			local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
			local h, c = public_client(config(options)); start(h); answer(1); c:finish_teardown(); storage.reset()
			h, c = public_client(config(options)); local calls = start(h); assert_equal(#requests, 2)
			assert_true(h:track("at_once")); h:flush(); assert_equal(#requests, 3); assert_contains(requests[3].body, "at_once"); assert_equal(#calls, 0)
			event_ack(answer, 3); answer(2, status); settled(calls, status == 200, status == 400 and "http_400" or nil)
			assert_equal(h:track("after_the_answer"), status == 200); c:finish_teardown(); storage.reset()
			h = public_client(config(options)); start(h); local count = #requests
			assert_true(h:track("third_launch")); h:flush(); assert_equal(#requests > count, status == 200, "a refusal ends the earlier answer too")
		end)
	end
	for _, back in ipairs({ 0, 600, 86400 }) do
		scene("a clock set back by " .. back .. " s during a launch delays nothing", function(start, answer)
			socket.now = served; local h, c = public_client(); h:update(1); start(h); assert_true(h:track("on_time")); answer(1, 503)
			socket.now = socket.now - back
			for _ = 1, 4 do socket.now = socket.now + 1; h:update(1) end
			assert_equal(#requests, 2, "the receipt is tried again after its own pause"); answer(2); h:update(1)
			assert_equal(#requests, 3); answer(3, 503, "{}")
			socket.now = socket.now - back
			for _ = 1, 4 do socket.now = socket.now + 1; h:update(1) end
			assert_equal(#requests, 4, "and so is the batch"); assert_contains(requests[4].body, "on_time")
		end)
	end
	scene("the server's clock stands when the device's is corrected", function()
		socket.now = served + 3600; clock.unix_ms(); clock.learn(served); assert_equal(clock.server_ms(), served * 1000)
		socket.now = served; assert_equal(clock.server_ms(), served * 1000, "corrected back by an hour")
		assert_equal(clock.server_ms(clock.unix_ms() - 5000), (served - 5) * 1000)
	end)
	for _, healed in ipairs({ "at once", "at the next flush", "at persist", "at shutdown" }) do
		scene("a recorded declaration the disk would not clear does not count: healed " .. healed, function(start, answer, held, stores)
			local h, c = public_client(config({ spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }))
			local function saved() for path, value in pairs(stores) do if path:find("non-objection", 1, true) then return value.mark end end end
			start(h); answer(1); assert_true(saved() ~= nil)
			local save = sys.save
			sys.save = function(path, value) if path:find("non-objection", 1, true) then return false end return save(path, value) end
			start(h); answer(2, 400); assert_true(saved() ~= nil, "the disk refused the clear")
			if healed == "at once" then sys.save = save end
			start(h); assert_true(h:track("must_wait")); h:flush(); assert_equal(#requests, 3, "nothing leaves before the new answer")
			if healed ~= "at once" then
				sys.save = save
				if healed == "at the next flush" then h:flush() elseif healed == "at persist" then h:persist() else h:shutdown() end
			end
			assert_equal(saved(), nil); sys.save = save
		end)
	end
	scene("only a write that lands settles a clear that is owed", function(start, answer)
		local h = public_client(config({ spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }))
		local other = record(); other.notice_version = "notice-2"
		start(h); answer(1)
		local save = sys.save
		sys.save = function(path, value) if path:find("non-objection", 1, true) then return false end return save(path, value) end
		start(h); answer(2, 400); start(h, other); answer(3); start(h); assert_true(h:track("must_wait")); h:flush()
		assert_equal(#requests, 4, "the refused declaration waits for its own answer"); sys.save = save
	end)
	scene("an event taken right after a correction of the clock keeps its own age", function(start, answer)
		socket.now = served; local h, c = public_client(); h:update(1); start(h); answer(1); h:update(1)
		assert_true(h:track("before")); socket.now = socket.now - 8 * 86400
		assert_true(h:track("after")); h:flush(); assert_equal(#requests, 2)
		assert_contains(requests[2].body, "before"); assert_contains(requests[2].body, "after"); assert_equal(c:snapshot().spool_expired, 0)
	end)
	scene("the server's pause survives the end of the game for events that wait", function(start, answer, held)
		local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
		local h, c = public_client(config(options)); start(h); answer(1); assert_true(h:track("paused")); h:flush(); assert_equal(#requests, 2)
		held[2](nil, nil, { status = 429, headers = { ["retry-after"] = "600" }, response = "{}" }); h:persist(); c:finish_teardown(); storage.reset()
		socket.now = socket.now + 60; h, c = public_client(config(options)); start(h); assert_equal(#requests, 3); answer(3)
		h:flush(); h:update(1); assert_equal(#requests, 3, "540 seconds are left of the pause")
		socket.now = socket.now + 541; h:update(1); h:flush(); assert_equal(#requests, 4); assert_contains(requests[4].body, "paused")
	end)
	for _, back in ipairs({ 30, 86400 }) do
		scene("the server's pause is over when the clock was set back behind it: " .. back .. " s", function(start, answer, held)
			socket.now = served
			local options = { spool_enabled = true, flush_interval_seconds = 9999, anonymous_id = "player-1" }
			local h, c = public_client(config(options)); start(h); answer(1); assert_true(h:track("paused")); h:flush(); assert_equal(#requests, 2)
			held[2](nil, nil, { status = 429, headers = { ["retry-after"] = "600" }, response = "{}" }); h:persist(); c:finish_teardown(); storage.reset()
			socket.now = socket.now - back; h, c = public_client(config(options)); start(h); assert_equal(#requests, 3); answer(3)
			for _ = 1, 3 do h:update(1); h:flush() end
			assert_equal(#requests, back == 30 and 3 or 4, "a saved pause holds only on a clock that is not behind it")
			if back ~= 30 then assert_contains(requests[4].body, "paused") end
		end)
	end
	scene("the recording goes on after its callback ran out of time", function(start, answer)
		local h, c = public_client(); local calls = start(h); assert_true(h:track("slow_network"))
		socket.now = socket.now + 3; h:update(1); settled(calls, false, "non_objection_timeout")
		answer(1, 503); assert_true(h:track("still_waiting"))
		for _ = 1, 4 do socket.now = socket.now + 1; h:update(1) end
		assert_equal(#requests, 2); assert_equal(requests[2].body, requests[1].body); answer(2)
		h:update(1); assert_equal(#requests, 3); assert_contains(requests[3].body, "slow_network"); assert_contains(requests[3].body, "still_waiting")
		settled(calls, false, "non_objection_timeout")
	end)
	for _, cause in ipairs({ "identity", "notice", "invalid", "scope", "denial", "minor", "teardown" }) do
		scene("admitted episode invalidation " .. cause, function(start, answer)
			local h, c = public_client(); start(h); answer(1); assert_true(h:track("old_episode")); h:observe_ping_ms(20)
			assert_true(require("shardpilot.queue").size(c.queue) > 0)
			local expected = "consent_unknown"
			if cause == "identity" then assert_true(h:identify("replacement-user"))
			elseif cause == "notice" then local value = record(); value.notice_version = "notice-2"; start(h, value)
			elseif cause == "invalid" then local value = record(); value.attestation.did_not_object = false; assert_equal(h:record_non_objection(value), false)
			elseif cause == "scope" then c.config.environment_id = "replacement-scope"; h:update(0)
			elseif cause == "denial" then assert_true(h:set_consent(false)); expected = "consent_denied"
			elseif cause == "minor" then assert_true(h:set_consent("denied_forced_minor")); expected = "consent_denied"
			else c:finish_teardown(); expected = "shutdown" end
			assert_equal(require("shardpilot.queue").size(c.queue), 0)
			if cause == "notice" then
				assert_true(h:track("new_episode")); h:flush(); assert_equal(#requests, 2, "the new declaration has no answer yet")
				return
			end
			local ok, code = h:track("blocked_episode"); assert_equal(ok, false); assert_equal(code, expected)
			assert_equal(c.non_objection_admission, nil); assert_equal(require("shardpilot.queue").size(c.queue), 0)
			assert_equal(#c.network.pings, 0); assert_equal(#c.perf.frames, 0)
			if expected == "consent_unknown" then assert_equal(h:get_consent_state(), "unknown") end
		end)
	end
	scene("new notice ACK fences the old response", function(start, answer)
		local h, c = public_client(); local old = start(h)
		local value = record(); value.notice_version = "notice-2"; local current = start(h, value)
		settled(old, false, "non_objection_superseded"); answer(1); assert_true(h:track("old_ack")); h:flush()
		assert_equal(c.non_objection_admission.acknowledged, false); assert_equal(#requests, 2); assert_equal(#current, 0)
		answer(2); settled(current, true); assert_true(h:track("new_ack"))
	end)
	scene("invalid new attestation fences a pending ACK", function(start, answer)
		local h, c = public_client(); local old = start(h); local value = record(); value.attestation.did_not_object = false
		local failed, accepted, code = start(h, value); assert_equal(accepted, false); settled(failed, false, code)
		settled(old, false, "non_objection_superseded"); answer(1)
		assert_equal(h:track("late_invalidated_ack"), false); assert_equal(c.non_objection_admission, nil)
	end)
	scene("decoder reentrancy cannot install an older ACK", function(start, answer)
		local h, c = public_client(); local old = start(h); local decode, current, entered = json.decode, nil, false
		json.decode = function(body)
			local decoded = decode(body)
			if body == bundle.golden.response and not entered then
				entered = true; local value = record(); value.notice_version = "notice-2"; current = start(h, value)
			end
			return decoded
		end
		local ok, err = pcall(answer, 1); json.decode = decode; assert_true(ok, err); assert_true(entered)
		assert_equal(#requests, 2); settled(old, false, "non_objection_superseded")
		assert_true(h:track("decoder_old_ack")); h:flush(); assert_equal(#requests, 2); assert_equal(c.non_objection_admission.acknowledged, false)
		answer(2); settled(current, true); assert_true(h:track("decoder_current_ack"))
	end)
	for _, cause in ipairs({ "identity", "denial", "minor", "replacement" }) do
		scene("revenue retires with its recording " .. cause, function(start, answer)
			local h, c = public_client()
			local function revenue(id) return h:track_ad_impression_revenue(id, "network", 1, "USD") end
			local size = require("shardpilot.queue").size
			local ok, code = revenue("pre-declaration")
			assert_equal(ok, false); assert_equal(code, "consent_unknown"); assert_equal(size(c.queue), 0)
			start(h); assert_true(revenue("retired-while-waiting"))
			answer(1); assert_true(revenue("retired-impression")); assert_true(size(c.queue) > 0)
			local expected = "consent_unknown"
			if cause == "identity" then assert_true(h:identify("different-user"))
			elseif cause == "replacement" then
				local value = record(); value.notice_version = "notice-2"; start(h, value)
			else
				local decision = false
				if cause == "minor" then decision = "denied_forced_minor" end
				assert_true(h:set_consent(decision)); expected = "consent_denied"
			end
			assert_equal(size(c.queue), 0)
			if cause ~= "replacement" then
				ok, code = revenue("stale-impression")
				assert_equal(ok, false); assert_equal(code, expected)
			end
			if cause == "replacement" then
				answer(2); assert_true(revenue("fresh-impression")); assert_true(h:flush(2))
				assert_contains(requests[3].body, "fresh-impression"); event_ack(answer, 3)
			else
				h:flush(2)
			end
			for _, request in ipairs(requests) do
				assert_not_contains(request.body, "retired-")
				assert_not_contains(request.body, "stale-impression")
			end
		end)
	end
	scene("protected consumers still need explicit consent", function(start, answer)
		local h, c = public_client(config({ app_url = "https://config.example.invalid", publishable_key = "sp_ingest_publishable_key",
			experiments_enabled = true, remote_config_enabled = true, flush_interval_seconds = 9999 }))
		start(h); answer(1)
		for _, name in ipairs({ "ad_impression_revenue", "app.ad_impression_revenue" }) do
			local ok, code = h:track(name)
			assert_equal(ok, false); assert_equal(code, "reserved_event_name")
		end
		local fetched
		h:fetch_experiment_assignment_with_age_band("basis_experiment", "adult", {}, function(result) fetched = result end)
		assert_equal(fetched.error, "consent_unknown"); assert_equal(#requests, 1)
		assert_true(h:track("ordinary_control"), "ordinary positive control reached its admission gate")
		assert_true(h:set_consent(true)); assert_true(h:track_ad_impression_revenue("valid-impression", "valid-network", 1, "USD"))
		h:fetch_experiment_assignment_with_age_band("basis_experiment", "adult", {}, function() end)
		assert_true(#requests > 2, "same valid experiment inputs reach HTTP under a grant")
		assert_equal(c.consent_state, "granted")
	end)
	scene("bounded shutdown deadline never reopens the episode", function(start, answer)
		local h, c = public_client(config({ spool_enabled = true, flush_interval_seconds = 9999 }))
		start(h); answer(1); assert_true(h:track("bounded_basis")); local closed = {}
		assert_true(h:shutdown(1, function(value, code) closed[#closed + 1] = { value, code } end))
		assert_equal(#requests, 2); assert_equal(h:record_non_objection(record()), false)
		socket.now = socket.now + 2; h:update(0); assert_equal(#closed, 1); assert_equal(closed[1][1], false)
		assert_equal(c.initialized, false); assert_equal(c.non_objection_admission, nil); event_ack(answer, 2)
		assert_equal(#closed, 1); assert_equal(h:track("late_drain"), false); assert_equal(c.consent_state, "unknown")
	end)
	scene("ordinary admission before fixed inverse restored", function(start, answer)
		local h, c = public_client(); start(h); answer(1); assert_true(c.non_objection_admission ~= nil)
		local inspect = require "test.inspect_client"; local class = inspect.class(require("shardpilot.client").new)
		local fixed = class.analytics_admitted
		local file = assert(io.open("shardpilot/client.lua", "rb")); local source = file:read("*a"); file:close()
		local tail = " or non_objection_recording.admitted(self)"; local first, last = source:find(tail, 1, true)
		assert_true(first ~= nil and not source:find(tail, last + 1, true), "one separate admission branch")
		local compiled = assert((loadstring or load)(source:sub(1, first - 1) .. source:sub(last + 1), "@ordinary-admission-inverse"))()
		local before = inspect.class(compiled.new).analytics_admitted; local results = {}
		for _, phase in ipairs({ "before", "fixed", "inverse", "restored" }) do
			class.analytics_admitted = (phase == "before" or phase == "inverse") and before or fixed
			results[#results + 1] = { h:track("admission_probe_" .. phase) }
		end
		class.analytics_admitted = fixed
		for index, phase in ipairs({ "before", "fixed", "inverse", "restored" }) do
			local expected = phase == "fixed" or phase == "restored"
			print("ordinary admission " .. phase .. ": " .. tostring(results[index][1]) .. "/" .. tostring(results[index][2]))
			assert_equal(results[index][1], expected)
			if not expected then assert_equal(results[index][2], "consent_unknown") end
		end
		assert_equal(h:get_consent_state(), "unknown")
	end)
	scene("new eligibility during a receipt write invalidates the older generation", function(start, answer)
		local h, c, entered, nested = nil, nil, false, nil
		h, c = public_client(config({ diagnostics = function(issue)
			if issue.code == "outbox_overflow" and not entered then
				entered = true; local value = record(); value.notice_version = "notice-2"; nested = { h:record_non_objection(value) }
			end
		end }))
		for index = 1, storage.max_consent_outbox_entries do
			assert_true(storage.append_consent_receipt(c.config, { workspace_id = c.config.workspace_id,
				app_id = c.config.app_id, environment_id = c.config.environment_id, actor_identifier = "foreign-" .. index,
				kind = "anon", anonymous_id = "foreign-" .. index, decided_at = "2026-10-22T12:00:00Z",
				idempotency_key = "evictable-" .. index, categories = { analytics = true } }))
		end
		c.consent_outbox = storage.consent_outbox_receipts(c.config)
		local old, accepted = start(h); assert_true(entered); assert_equal(accepted, false)
		assert_equal(nested[1], false); assert_equal(nested[2], "non_objection_pending")
		settled(old, false, "non_objection_superseded"); assert_equal(#requests, 0); assert_equal(h:track("old_generation"), false)
		local value = record(); value.notice_version = "notice-2"; local current = start(h, value)
		assert_equal(#requests, 1); answer(1); settled(current, true); assert_true(h:track("fresh_generation"))
	end)
	scene("synchronous replacement completion keeps the newest host call", function(start, answer)
		local h, c = public_client(); local old, newest = {}, {}
		assert_true(h:record_non_objection(record(), function(ok, code)
			old[#old + 1] = { ok, code }
			local value = record(); value.notice_version = "notice-3"
			h:record_non_objection(value, function(value, err) newest[#newest + 1] = { value, err } end)
		end))
		local request = http.request
		http.request = function(url, method, callback, headers, body, options)
			request(url, method, callback, headers, body, options)
			if body and json_decode(body).notice_version == "notice-3" then
				callback(nil, nil, { status = 200, response = bundle.golden.response })
			end
		end
		local value = record(); value.notice_version = "notice-2"
		local ok, replacement, accepted, code = pcall(start, h, value); http.request = request
		assert_true(ok, replacement); assert_equal(accepted, false); assert_equal(code, "non_objection_superseded")
		settled(replacement, false, code); settled(old, false, "non_objection_superseded"); settled(newest, true)
		assert_equal(#requests, 2); assert_equal(c.non_objection_admission.snapshot.notice_version, "notice-3")
		answer(1); assert_true(h:track("newest_generation")); assert_equal(c.non_objection_admission.snapshot.notice_version, "notice-3")
	end)
	scene("closing backend drains only samples admitted before shutdown", function(start, answer)
		local h, c = public_client(config({ source = "backend", flush_interval_seconds = 9999 }))
		start(h); answer(1); assert_true(c:sampling_open()); h:observe_ping_ms(10)
		assert_equal(#c.network.pings, 1); assert_true(h:track("backend_before_close")); local closed = {}
		assert_true(h:shutdown(2, function(value, code) closed[#closed + 1] = { value, code } end))
		assert_equal(#requests, 2); assert_true(c:sampling_open(), "the backend window alone would still accept samples")
		h:observe_ping_ms(999); h:observe_disconnect("after_close"); h:update(0)
		assert_equal(#c.network.pings, 0); assert_equal(c.network.disconnect_count, 0)
		assert_equal(h:screen_view("new_host_activity"), false); assert_equal(#closed, 0)
		event_ack(answer, 2); h:update(0); settled(closed, true); assert_equal(#requests, 2)
		assert_equal(h:get_consent_state(), "unknown")
	end)
	-- Whatever way an undelivered event takes to the disk, one taken under a
	-- declaration keeps its mark there, and the wire form stays unchanged.
	for _, path in ipairs({ "persist_queue", "persist_retained", "persist_owed_direct", "owed_requeue",
		"transient_failure", "flush_deadline", "shutdown", "shutdown_owed", "bounded_shutdown",
		"bounded_shutdown_owed", "whole_record", "retry_rewrite", "declared_only" }) do
		scene("saved with its mark: " .. path, function(start, answer, held, stores)
			local is_owed = path == "persist_owed_direct" or path == "owed_requeue"
				or path == "shutdown_owed" or path == "bounded_shutdown_owed"
			local h, c = public_client(config({ source = "backend", spool_enabled = true,
				buffer_size = is_owed and 1 or 20, flush_interval_seconds = 9999 }))
			local calls, accepted = start(h); assert_true(accepted); answer(1); settled(calls, true)
			assert_true(h:track("basis_disk_probe")); local a = c.queue.items[1]
			if is_owed then
				h:observe_ping_ms(10); c:enqueue_summaries()
				assert_true(#c.owed_summaries > 0, "real sampling reached the full-queue owed path")
				a = c.owed_summaries[1].event
				require("shardpilot.queue").drain(c.queue, #c.queue.items)
			elseif path == "persist_retained" then
				assert_true(h:flush(2, function() end)); assert_true(c.publish_in_flight)
			end
			assert_true(h:set_consent(true)); assert_equal(h:get_consent_state(), "granted")
			assert_equal(c.non_objection_admission, nil, "the original client-state guard is bypassed")
			for index, request in ipairs(requests) do
				if request.url:find("/v1/consent", 1, true) and index > 1 then answer(index, 200, "{}") end
			end
			if path == "declared_only" then assert_true(h:persist(), "a remnant without a grant is durable too") end
			if path == "owed_requeue" then
				assert_true(c:drain_owed_summaries()); assert_equal(c.queue.items[1], a)
				assert_true(h:flush(2, function() end)); assert_true(c.publish_in_flight)
			end
			assert_true(h:track("grant_disk_control")); local b = c.queue.items[#c.queue.items]
			local retry = require "shardpilot.analytics_retry"
			assert_true(#retry.mark(a) == 32, "the mark survived the grant and any re-queue")
			assert_equal(retry.mark(b), nil, "an event taken under a grant has no mark")
			local function publish()
				assert_true(h:flush(1, function() end)); local index = #requests
				assert_contains(requests[index].url, "/v1/events:batch"); return index
			end
			if path == "transient_failure" then
				answer(publish(), 503, "{}")
			elseif path == "flush_deadline" then
				publish(); socket.now = socket.now + 1.1; h:update(0)
			elseif path == "shutdown" or path == "shutdown_owed" then
				c:shutdown()
			elseif path == "bounded_shutdown" or path == "bounded_shutdown_owed" then
				assert_true(h:shutdown(1, function() end)); socket.now = socket.now + 2; h:update(0)
			elseif path == "whole_record" then
				local envelope = require "shardpilot.envelope"
				assert_true(c:write_spool_record({ envelope.build(c.config, c, a), envelope.build(c.config, c, b) }))
			else
				h:persist()
				if path == "retry_rewrite" then c.spool_rewrite_pending = true; assert_true(c:retry_spool_rewrite()) end
			end
			local disk = assert(stored_spool_record(stores), "a real spool write reached sys.save")
			local a_stored, b_stored = false, false
			for _, event in ipairs(disk.events) do
				a_stored = a_stored or event.event_id == a.event_id
				b_stored = b_stored or event.event_id == b.event_id
				assert_equal(event.admission_basis, nil, "local stamp never changes the wire/storage format")
			end
			assert_true(a_stored and b_stored, "both undelivered events are on disk")
			assert_equal(disk.delivery_age[a.event_id].mark, retry.mark(a)); assert_equal(disk.delivery_age[b.event_id].mark, nil)
			c:finish_teardown()
		end)
	end
	print(string.format("non-objection recording total: %d pass, %d fail", passed, #failures))
	assert_equal(#failures, 0, table.concat(failures, "; "))
end)()
-- Promotions keep only one retryable transition on the original handle.
do
(function()
	local old_clock = socket.gettime
	socket.gettime = function() return socket.now end
	local function scene(mode)
		storage.reset()
		reset()
		socket.now = 1795185600
		local client = assert(sdk.new(config_mode_a({ platform = "android", source = "client",
			promotions_enabled = true, app_url = "https://app.example.com", buffer_size = 4,
			foreground_idle_timeout_seconds = 30, session_timeout_seconds = 30, spool_enabled = false })))
		local granted = mode ~= "unknown"
		if granted then assert_true(client:set_consent(true)) end
		local shown = 0
		local actions = client:_new_promotions_actions({record = function(_, card)
			shown = shown + 1
			if mode == "idle" or mode == "ordinary" then socket.now = socket.now + 3 end
			return card
		end})
		local source_card = { placement_key = "home", promotion_key = "game", promoted_game_key = "example",
			creative_version_id = "creative", store = "google_play", rendition = {} }
		local handle = actions:bind(source_card)
		client.promotions.actions = actions
		local function fill()
			while #client.queue.items < 4 do assert_true(client:track("playing", {})) end
		end
		local function drain() require("shardpilot.queue").drain(client.queue) end
		if mode == "unknown" then
			assert_true(actions:report_promotion_shown(handle, {}))
			assert_true(actions:report_promotion_closed(handle))
			assert_true(client:set_consent(true))
			assert_true(not actions:report_promotion_shown(handle, {}))
			assert_true(not actions:report_promotion_closed(handle))
			assert_equal(#client.queue.items, 0)
			return
		end
		assert_true(client:session_start())
		if mode == "owed" then
			assert_true(client:track("playing", {}))
			assert_true(client:session_end())
			local ok, err = actions:report_promotion_shown(handle, {})
			assert_true(not ok and err == "queue_full")
			assert_equal(#client.owed_summaries, 0)
			assert_equal(#client.queue.items, 3)
			drain()
			socket.now = socket.now + 2
			assert_true(actions:report_promotion_shown(handle, {}))
			local start, event = client.queue.items[1], client.queue.items[2]
			assert_equal(start.event_name, "app.session_started")
			assert_equal(event.session_id, start.session_id)
			assert_true(event.event_ts >= start.event_ts)
			assert_equal(shown, 1)
			return
		end
		if mode == "idle" or mode == "ordinary" or mode == "rollback" then
			local original = client.queue.items[1]
			socket.now = socket.now + (mode == "idle" and 29 or mode == "rollback" and -5 or 2)
			local occurred = require("shardpilot.clock").iso_utc(socket.now * 1000)
			assert_true(actions:report_promotion_shown(handle, {}))
			local items = client.queue.items
			local start, event = items[#items-1], items[#items]
			assert_equal(start.event_name, "app.session_started")
			assert_equal(event.session_id, start.session_id)
			assert_equal(event.event_name, "promotion_shown")
			if mode == "idle" then assert_not_equal(start.session_id, original.session_id) end
			assert_true(event.event_ts >= start.event_ts, mode .. " promotion preceded session start")
			if mode == "ordinary" then
				assert_equal(event.event_ts, occurred)
				assert_equal(client.session.activity_ms, socket.now * 1000)
			end
			return
		end
		fill()
		local drops = client.stats.dropped
		-- Four visible cards can close before the next flush. Reserve their
		-- exact reports and reject duplicate local transitions.
		for i = 1, 4 do
			local card = actions:bind(source_card)
			assert_true(actions:report_promotion_shown(card, {}), "full queue lost shown report")
			assert_true(not actions:report_promotion_shown(card, {}))
			assert_true(actions:report_promotion_closed(card), "full queue lost close report")
			assert_true(not actions:report_promotion_closed(card))
			assert_equal(#client.owed_summaries, 2 * i)
		end
		for _ = 1, 256 do
			local ok, err = client.promotions:report_promotion_shown(handle, {})
			assert_true(not ok and err == "queue_full", "shown must be retryable")
		end
		assert_equal(shown, 5)
		assert_equal(#client.owed_summaries, 8)
		assert_equal(#client.queue.items, 4)
		if mode == "withdraw" then
			assert_true(client:set_consent(false))
			assert_true(client:set_consent(true))
			actions:report_promotion_shown(handle, {})
			assert_equal(#client.queue.items, 0, "withdrawn impression replayed")
			assert_equal(#client.owed_summaries, 0)
			return
		end
		local function flush_reports()
			requests = {}
			assert_true(client:flush())
			assert_equal(#client.queue.items, 0)
			assert_equal(#client.owed_summaries, 0)
			local delivered = {}
			for _, request in ipairs(requests) do
				if request.url:find("/v1/events:batch", 1, true) then
					for _, event in ipairs(json.decode(request.body).events) do
						if event.event_name:find("^promotion_") then delivered[#delivered + 1] = event end
					end
				end
			end
			return delivered
		end
		if mode == "shelf" or mode == "dismissed" or mode:match("^shelf_") then
			local png = "\137PNG\13\10\26\10\0\0\0\13IHDR\0\0\0\2\0\0\0\3" .. string.rep("\0", 9)
			local item = { kind = "shelf", title = "Example", placement_key = "more", promotion_key = "shelf-game",
				promoted_game_key = "example", creative_version_id = "icon", store = "google_play", window = {basis = "utc"},
				rendition = {width_px = 2, height_px = 3, content_type = "image/png", bytes = #png} }
			local visible, removed = false, 0
			local renderer = { max_cards = 1, decode = function() return {width = 2, height = 3, buffer = "pixels"} end,
				set_open = function() end, add = function() visible = true; return "node" end,
				remove = function() visible = false; removed = removed + 1 end }
			client.promotions.selection.promotion_lineup = function() return {item} end
			client.promotions.selection.lineup.cached_media = function() return png end
			client.promotions.selection.lineup.shelf_identity = function() return nil, nil end
			client.promotions.lineup.needs_refresh = function() return false end
			local context = {presentation_allowed = true}
			local view = client.promotions:show_more_games_shelf("google_play", "more", context, renderer)
			assert_true(view and visible and removed == 0, "full queue hid a rendered shelf card")
			assert_true(view:update(context) and visible)
			client.promotions:tick()
			assert_true(visible and removed == 0)
			if mode == "shelf_late_dismiss" then
				assert_equal(#actions.shelf_reports, 1)
				local shown_at = actions.shelf_reports[1].time_ms
				-- Free room for the session end without ticking the shelf.
				assert_equal(#flush_reports(), 8)
				assert_true(client:session_end("logout"))
				assert_equal(#flush_reports(), 0)
				socket.now = socket.now + 2
				assert_true(view:dismiss() and not visible)
				assert_equal(#flush_reports(), 0, "close overtook the deferred impression")
				client.promotions:tick()
				assert_true(not client.session_active and not client.session, "dismissal reopened the session")
				assert_equal(#actions.shelf_reports, 2)
				assert_equal(actions.shelf_reports[1].time_ms, shown_at)
				assert_equal(actions.shelf_reports[2].time_ms, socket.now * 1000)
				socket.now = socket.now + 3
				assert_true(client:track("playing", {}))
				local activity = client.session.activity_ms
				socket.now = socket.now + 1
				client.promotions:tick()
				client.promotions:tick()
				assert_equal(client.session.activity_ms, activity, "retry renewed the session")
				local sent = flush_reports()
				assert_equal(#sent, 2)
				assert_equal(sent[1].event_name, "promotion_shown")
				assert_equal(sent[2].event_name, "promotion_closed")
				assert_equal(sent[1].session_id, sent[2].session_id)
				assert_true(sent[1].event_ts <= sent[2].event_ts)
				assert_equal(#actions.shelf_reports, 0)
				assert_equal(client.stats.dropped, drops)
				return
			end
			if mode ~= "shelf" then
				assert_true(view:dismiss() and not visible)
				assert_equal(#actions.shelf_reports, 2)
				if mode == "shelf_withdraw" then
					assert_true(client:set_consent(false))
					assert_equal(#actions.shelf_reports, 0)
					assert_true(client:set_consent(true))
					client.promotions:tick()
					assert_equal(#client.queue.items, 0)
					return
				end
				if mode ~= "dismissed" then
					assert_equal(#flush_reports(), 8)
					if mode == "shelf_buffered" then fill() end
					local prior = client.session.activity_ms
					if mode == "shelf_focus" then
						local previous = window
						window = {WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2}
						client:on_window_event(1)
						socket.now = socket.now + 40
						client:on_window_event(2)
						window = previous
					else
						if mode == "shelf_ended" then assert_true(client:session_end("logout")) end
						socket.now = socket.now + (mode == "shelf_idle" and 40 or 25)
						client:update(0.016)
					end
					if mode == "shelf_active" or mode == "shelf_buffered" then
						assert_equal(client.session.activity_ms, prior, "shelf retry renewed activity")
					else
						assert_true(not client.session_active and not client.session, "shelf retry opened a session")
						assert_equal(#actions.shelf_reports, 2)
						assert_equal(#flush_reports(), 0)
						assert_true(client:track("playing", {}))
						client.promotions:tick()
					end
					local sent = flush_reports()
					assert_equal(#sent, 2)
					assert_equal(sent[1].event_name, "promotion_shown")
					assert_equal(sent[2].event_name, "promotion_closed")
					assert_equal(client.stats.dropped, drops)
					return
				end
				for _ = 1, 20 do
					assert_true(view:show("google_play", "more", context) and visible)
					assert_true(view:dismiss() and not visible)
				end
				assert_equal(#actions.shelf_reports, 40)
				assert_equal(client.stats.dropped - drops, 2)
				assert_equal(#flush_reports(), 8)
				local sent = 0
				for _ = 1, 5 do
					client.promotions:tick()
					for _, event in ipairs(flush_reports()) do
						sent = sent + 1
						assert_equal(event.event_name, sent % 2 == 1 and "promotion_shown" or "promotion_closed")
					end
				end
				assert_equal(sent, 40)
				assert_equal(#actions.shelf_reports, 0)
				return
			end
			assert_equal(#flush_reports(), 8)
			client.promotions:tick()
			client.promotions:tick()
			assert_true(visible and removed == 0)
			assert_true(view:dismiss())
			assert_equal(removed, 1)
			local reports = flush_reports()
			assert_equal(#reports, 2)
			assert_equal(reports[1].event_name, "promotion_shown")
			assert_equal(reports[2].event_name, "promotion_closed")
			assert_equal(shown, 6)
			return
		end
		local first = flush_reports()
		assert_equal(#first, 8)
		for i, event in ipairs(first) do
			assert_equal(event.event_name, i % 2 == 1 and "promotion_shown" or "promotion_closed")
			assert_equal(event.session_sequence, 4 + i)
		end
		if mode == "identity" then
			assert_true(client:identify("other-player"))
			assert_true(not actions:report_promotion_shown(handle, {}))
			assert_equal(#client.queue.items, 0, "stale impression crossed actors")
			return
		end
		assert_true(actions:report_promotion_shown(handle, {}))
		assert_true(not actions:report_promotion_shown(handle, {}))
		assert_equal(shown, 5)
		assert_equal(#client.queue.items, 1)
		assert_equal(client.queue.items[1].event_name, "promotion_shown")
		fill()
		for _ = 1, 4 do
			local other = actions:bind(source_card)
			assert_true(actions:report_promotion_shown(other, {}))
			assert_true(actions:report_promotion_closed(other))
		end
		for _ = 1, 256 do
			local ok, err = client.promotions:report_promotion_closed(handle)
			assert_true(not ok and err == "queue_full", "close must be retryable")
		end
		assert_equal(#client.queue.items, 4)
		assert_equal(#flush_reports(), 9)
		assert_true(actions:report_promotion_closed(handle))
		assert_true(not actions:report_promotion_closed(handle))
		assert_equal(#client.queue.items, 1)
		assert_equal(client.queue.items[1].event_name, "promotion_closed")
		assert_equal(#flush_reports(), 1)
		assert_equal(client.stats.dropped, drops)
	end
	local failures = {}
	for _, mode in ipairs({"ordinary", "idle", "rollback", "unknown", "withdraw", "identity", "owed", "pressure",
		"shelf", "dismissed", "shelf_withdraw", "shelf_focus", "shelf_idle", "shelf_ended", "shelf_active", "shelf_buffered",
		"shelf_late_dismiss"}) do
		local ok, err = pcall(scene, mode)
		if not ok then failures[#failures + 1] = mode .. " " .. tostring(err) end
	end
	socket.gettime = old_clock
	storage.reset()
	assert_equal(#failures, 0, table.concat(failures, "; "))
	print("Promotions delivery: 17 passed")
end)()
end
do
(function()
	local actions_mod = require "shardpilot.promotions_actions"
	local fixture = assert(io.open("test/golden/promotions-events-v1.json", "rb"))
	local bytes = fixture:read("*a")
	fixture:close()
	assert_equal(require("shardpilot.sha256")(bytes), "fcc507d2d0a2cc04cfecc6e07151964a2744e5bdea940508bc432764be7f857d")
	local expected = assert(json.decode(bytes)).events
	local props = expected[1].props
	local card = { placement_key = props.placement_key, promotion_key = props.promotion_key,
		creative_version_id = props.creative_version_id, promoted_game_key = props.promoted_app_key,
		store = props.store, title = "Example", line = "Example body", store_id = "com.example.game",
		rendition = { width_px = 32, height_px = 64, content_type = "image/png" } }
	assert_equal(encode_value(actions_mod.properties(card, false)), encode_value(expected[1].props))
	assert_equal(encode_value(actions_mod.properties(card, true)), encode_value(expected[3].props))

	storage.reset()
	reset()
	local stores, restore = install_stub_sys_storage()
	local client = assert(sdk.new(config_mode_a({ source = "client", platform = "android",
		promotions_enabled = true, app_url = "https://app.example.com", spool_enabled = true, flush_interval_seconds = 9999 })))
	local eligible, delay = true, false
	local selection = { record = function(_, selected, context)
		if delay then socket.now = socket.now + 3 end
		if eligible and context and context.presentation_allowed then return selected end
	end }
	local addresses, open_succeeds = {}, false
	local actions = client:_new_promotions_actions(selection, function(url)
		addresses[#addresses + 1] = url
		return open_succeeds
	end)
	local context = { presentation_allowed = true }
	local advisory = require "shardpilot.non_objection_recording"
	local admitted = advisory.admitted
	advisory.admitted = function(candidate) return candidate == client end
	assert_true(client:analytics_admitted())
	local unknown = actions:bind(card)
	assert_true(actions:report_promotion_shown(unknown, context))
	assert_true(actions:report_promotion_closed(unknown))
	advisory.admitted = admitted
	assert_equal(#client.queue.items, 0)
	assert_true(client:set_consent(true))

	local handle = actions:bind(card)
	handle.promotion_key, handle.store = "changed", "app_store"
	assert_true(not actions:report_promotion_closed(handle))
	assert_true(not actions:open_promotion_store(handle, context))
	socket.now, delay = 1795185600, true
	-- The test clock advances by 100 ms on the first read, before the delayed lookup.
	local shown_at = os.date("!%Y-%m-%dT%H:%M:%S.100Z", socket.now)
	assert_true(actions:report_promotion_shown(handle, context))
	delay = false
	assert_true(not actions:report_promotion_shown(handle, context))
	assert_true(not actions:open_promotion_store(handle, { presentation_allowed = false }))
	local queued = #client.queue.items
	assert_true(not actions:report_promotion_clicked(handle, { presentation_allowed = false }), "withdrawn presentation accepted a click")
	assert_equal(#client.queue.items, queued, "withdrawn presentation enqueued a click")
	eligible = false
	assert_true(not actions:open_promotion_store(handle, context))
	assert_true(actions:report_promotion_clicked(handle, context))
	assert_equal(#addresses, 0)
	eligible = true
	assert_true(not actions:open_promotion_store(handle, context), "store failure still records the eligible click")
	assert_equal(addresses[1], "https://play.google.com/store/apps/details?id=com.example.game")
	assert_true(actions:report_promotion_closed(handle))
	assert_true(not actions:report_promotion_closed(handle))
	assert_true(not actions:report_promotion_clicked(handle, context))
	assert_true(not actions:report_promotion_shown({}, context))

	for _, name in ipairs({"promotion_shown", "app.promotion_clicked", "promotion_closed", "promotion_reward_given", "app.promotion_install_matched"}) do
		local ok, err = client:track(name, {})
		assert_true(not ok)
		assert_equal(err, "reserved_event_name")
	end
	assert_true(client:persist())
	local durable = assert(stored_spool_record(stores))
	local persisted = 0
	for _, event in ipairs(durable.events) do
		if actions_mod.reserved(event.event_name) then persisted = persisted + 1 end
	end
	assert_equal(persisted, 4)
	local promotions = {}
	assert_true(client:flush())
	for _, request in ipairs(requests) do
		if request.url:find("/v1/events:batch", 1, true) then
			for _, event in ipairs(json.decode(request.body).events) do
				if actions_mod.reserved(event.event_name) then promotions[#promotions + 1] = event end
			end
		end
	end
	assert_equal(#promotions, 4)
	assert_equal(promotions[1].event_ts, shown_at)
	expected[3].props.preview = false
	for i, index in ipairs({1, 2, 2, 3}) do
		local event, golden = promotions[i], expected[index]
		assert_equal(event.event_name, golden.event_name)
		assert_equal(event.source, "client")
		assert_equal(event.schema_version, 1)
		assert_equal(event.app_key, client.config.app_id)
		assert_true(type(event.session_sequence) == "number")
		assert_equal(event.context, nil)
		assert_equal(encode_value(event.props), encode_value(golden.props))
	end

	local ios = { store = "app_store", store_id = "123456789", rendition = card.rendition }
	for key, value in pairs(card) do if ios[key] == nil then ios[key] = value end end
	local apple = actions:bind(ios)
	assert_true(actions:report_promotion_shown(apple, context))
	open_succeeds = true
	assert_true(actions:open_promotion_store(apple, context))
	assert_equal(addresses[2], "https://apps.apple.com/app/id123456789")
	ios.store_id = "not-a-listing"
	assert_true(not actions:open_promotion_store(apple, context))
	local counts = client.promotions.selection.counters
	local ad = { kind = "interstitial", place_count_key = "p", promo_count_key = "c",
		placement_caps = {per_session = 1, per_day = 5, minimum_gap_minutes = 0},
		caps = {per_day = 5, lifetime = 10, rest_after_click_days = 0} }
	local function show_ad() return counts:record(ad, socket.now * 1000, 20261120, false) end
	assert_true(client:session_start() and show_ad() and not show_ad())
	assert_true(client:session_end() and client:track("level_started", {}))
	assert_true(show_ad(), "new activity session retained the previous promotion cap")
	assert_true(client:track("level_finished", {}) and not show_ad())
	local previous_window = window
	window = {WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2}
	assert_true(client:on_window_event(1))
	socket.now = socket.now + client.config.session_timeout_seconds + 1
	assert_true(client:on_window_event(2) and show_ad())
	assert_true(client:track("level_started", {}) and not show_ad(), "resumed session reset promotion caps twice")
	window = previous_window
	assert_true(client:session_end() and actions.live() and show_ad(), "first promotion after session end retained the old cap")
	assert_true(client:track("level_started", {}) and not show_ad(), "activity lost the new session's first impression")
	client.config.promotions_enabled = false
	assert_true(not actions:report_promotion_clicked(apple, context))
	storage.reset()
	restore()
	print("Promotions actions and wire: passed")
end)()

local function test_anonymous_grant_403_recovery()
	local refusal = '{"error":{"code":"forbidden","details":[{"field":"categories","code":"consent_grant_requires_verified_credential"}]}}'
	local notice = { notice_version = "v1", notice_locale = "en", policy_version = "2026-10" }
	local original_request = http.request

	local function with_async_http(fn)
		local pending = {}
		http.request = function(url, method, callback, headers, body, options)
			requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
			pending[#requests] = callback
		end
		local function answer(idx, status, body, headers)
			local cb = assert(pending[idx], "missing request #" .. tostring(idx))
			pending[idx] = nil
			cb(nil, nil, { status = status, response = body or "", headers = headers or {} })
		end
		local ok, err = pcall(fn, answer)
		http.request = original_request
		assert(ok, err)
	end

	-- 1. Qualifying 403 defers across restart, honours Retry-After, wakes early, preserves kind, escalates backoff, settles on 200.
	for _, emit_kind in ipairs({ true, false }) do
		reset(); storage.reset(); socket.now = 1790000000
		local _, restore_fs = install_stub_sys_storage()
		with_async_http(function(answer)
			local cfg = config_mode_a({ flush_interval_seconds = 3600, consent_kind_emission_enabled = emit_kind })
			cfg.purchase_reference_enabled = true
			local c1 = assert(sdk.new(cfg))
			assert_true(c1:set_consent(true, notice))
			assert_equal(#requests, 1)
			local original_body = requests[1].body
			local earliest_ms = (socket.now + 7200) * 1000
			answer(1, 403, refusal, { ["Retry-After"] = "7200" })
			assert_equal(#c1.consent_outbox, 1)
			assert_true(c1.consent_outbox[1].grant_retry_at_ms >= earliest_ms)
			assert_equal(c1.consent_outbox[1].grant_retry_attempt, 1)
			assert_equal(c1.consent_outbox[1].grant_emitted_kind, emit_kind)
			local fetch, reason = c1:fetch_purchase_reference()
			assert(not fetch and reason == "consent_required")
			-- Same start holds even past deadline and gates analytics without spinning update().
			socket.now = socket.now + 10000
			assert_true(c1:track("held_1") and c1:track("held_2"))
			c1:update(1)
			assert_equal(#requests, 1, "same start must not retry deferred grant or spin")
			local flushed, reason = c1:flush()
			assert_equal(flushed, false); assert_equal(reason, "consent_receipt_pending")
			assert_equal(#requests, 1)
			-- Early restart respects Retry-After, then wakes when deadline elapses before 1h flush_interval.
			storage.reset()
			socket.now = 1790000000 + 3600
			local cfg_flip = config_mode_a({ flush_interval_seconds = 3600, consent_kind_emission_enabled = not emit_kind })
			cfg_flip.purchase_reference_enabled = true
			local c2 = assert(sdk.new(cfg_flip))
			assert_equal(c2.consent_state, "granted")
			fetch, reason = c2:fetch_purchase_reference()
			assert(not fetch and reason == "consent_required")
			assert_equal(#requests, 1, "early restart must respect Retry-After")
			socket.now = 1790000000 + 7205
			c2:update(1)
			assert_equal(#requests, 2, "early restart must wake when restored deadline elapses")
			assert_equal(requests[2].body, original_body, "replay must preserve wire body and kind emission")
			local second_floor = (socket.now + 120) * 1000
			answer(2, 403, refusal)
			assert_true(c2.consent_outbox[1].grant_retry_at_ms >= second_floor)
			assert_equal(c2.consent_outbox[1].grant_retry_attempt, 2)
			-- Third start settles on 200.
			storage.reset()
			socket.now = socket.now + 4000
			local c3 = assert(sdk.new(cfg_flip))
			assert_equal(#requests, 3)
			assert_equal(requests[3].body, original_body)
			answer(3, 200, "{}")
			assert_equal(#c3.consent_outbox, 0)
		end)
		restore_fs(); storage.reset()
	end

	-- 1b. A restart on a clock that was set back behind the refusal does not wait: the end of the
	-- pause would come that much too late, and no upper limit holds it.
	for _, back in ipairs({ 30, 30 * 86400 }) do
		reset(); storage.reset(); socket.now = 1790000000
		local _, restore_fs = install_stub_sys_storage()
		with_async_http(function(answer)
			local cfg = config_mode_a({ flush_interval_seconds = 3600 })
			local c1 = assert(sdk.new(cfg))
			assert_true(c1:set_consent(true, notice))
			answer(1, 403, refusal, { ["Retry-After"] = "7200" })
			storage.reset(); socket.now = socket.now - back
			local c2 = assert(sdk.new(cfg)); c2:update(1)
			assert_equal(#requests, back == 30 and 1 or 2, "a clock set back by " .. back .. " s")
		end)
		restore_fs(); storage.reset()
	end

	-- 2. Subsequent denial bypasses deferred grant immediately and supersedes it across restart.
	reset(); storage.reset(); socket.now = 1790000000
	local _, restore_fs = install_stub_sys_storage()
	with_async_http(function(answer)
		local cfg = config_mode_a({ flush_interval_seconds = 3600 })
		local c1 = assert(sdk.new(cfg))
		assert_true(c1:set_consent(true, notice))
		answer(1, 403, refusal)
		assert_true(c1:set_consent(false))
		assert_equal(#requests, 2)
		assert_contains(requests[2].body, '"analytics":false')
		answer(2, 200, "{}")
		storage.reset()
		socket.now = socket.now + 10000
		local c2 = assert(sdk.new(config({ flush_interval_seconds = 3600 })))
		assert_equal(c2.consent_state, "denied")
		c2:update(1); c2:update(1); c2:update(1)
		assert_equal(#requests, 2, "superseded deferred grant must never retry")
		local ok_rot, err_rot = c2:set_anonymous_id("anon-rotated-after-supersede")
		assert_true(ok_rot, "superseded grant must not block rotation: " .. tostring(err_rot))
	end)
	restore_fs(); storage.reset()

	-- 2b. Superseding a deferred grant whose replay armed a 24h Retry-After clears pacing so denial sends immediately.
	reset(); storage.reset(); socket.now = 1790000000
	local _, restore_429 = install_stub_sys_storage()
	with_async_http(function(answer)
		local cfg = config_mode_a({ flush_interval_seconds = 3600 })
		local c1 = assert(sdk.new(cfg))
		assert_true(c1:set_consent(true, notice)); answer(1, 403, refusal)
		storage.reset(); socket.now = socket.now + 10000
		local c2 = assert(sdk.new(cfg))
		assert_equal(#requests, 2, "deferred grant replays after restart")
		answer(2, 429, "{}", { ["Retry-After"] = "86400" })
		assert_true(c2:consent_send_deferred(), "429 Retry-After armed consent deferral")
		assert_true(c2:set_consent(false))
		assert_equal(#requests, 3, "superseding denial must bypass superseded grant's 429 Retry-After")
		assert_contains(requests[3].body, '"analytics":false')
		answer(3, 200, "{}")
		assert_equal(#c2.consent_outbox, 0)
		-- Opposite ordering: supersede while deferred grant replay is still in flight, then replay answers 429 Retry-After:86400.
		assert_true(c2:set_consent(true, notice)); answer(4, 403, refusal)
		storage.reset(); socket.now = socket.now + 10000
		local c3 = assert(sdk.new(cfg))
		assert_equal(#requests, 5, "in-flight deferred grant replay")
		assert_true(c3:set_consent(false))
		assert_equal(#requests, 5, "denial waits while old grant is in flight")
		answer(5, 429, "{}", { ["Retry-After"] = "86400" })
		assert_true(not c3:consent_send_deferred(), "removed in-flight grant must not arm deferral")
		assert_equal(#requests, 6, "denial dispatches immediately after removed grant settles")
		assert_contains(requests[6].body, '"analytics":false')
		answer(6, 200, "{}")
		assert_equal(#c3.consent_outbox, 0)
	end)
	restore_429(); storage.reset()

	-- 3. Non-qualifying 403s stay terminal (malformed/ambiguous bodies, non-durable, JWT, denial).
	local bad_bodies = {
		refusal:gsub('"categories"', '"kind"'),
		refusal:gsub('"forbidden"', '"unauthorized"'),
		refusal:gsub('"categories"', '"categories","field":"categories"'),
		refusal:gsub('"categories"', '"categories"},{"field":"categories"'),
		refusal:gsub("%]}", ",null]}"),
		refusal:gsub("%[{", "[null,{"),
		'{"error":{"code":"consent_grant_requires_verified_credential"}}',
	}
	for _, body in ipairs(bad_bodies) do
		reset(); storage.reset(); socket.now = 1790000000
		local _, restore_bad = install_stub_sys_storage()
		with_async_http(function(answer)
			local c = assert(sdk.new(config_mode_a({ flush_interval_seconds = 3600 })))
			assert_true(c:set_consent(true, notice))
			answer(1, 403, body)
			assert_equal(#c.consent_outbox, 0, "non-qualifying 403 must drop: " .. body)
		end)
		restore_bad(); storage.reset()
	end
	reset(); storage.reset()
	with_async_http(function(answer)
		local cnd = assert(sdk.new(config_mode_a({ flush_interval_seconds = 3600 })))
		assert_true(cnd:set_consent(true, notice)); answer(1, 403, refusal)
		assert_equal(#cnd.consent_outbox, 0)
	end)
	reset(); storage.reset()
	local _, restore_m = install_stub_sys_storage()
	with_async_http(function(answer)
		local cjwt = assert(sdk.new(config({ flush_interval_seconds = 3600 })))
		assert_true(cjwt:set_consent(true, notice)); answer(1, 403, refusal)
		assert_equal(#cjwt.consent_outbox, 0)
		local cd = assert(sdk.new(config_mode_a({ workspace_key = "ws-d", flush_interval_seconds = 3600 })))
		assert_true(cd:set_consent(false)); answer(2, 403, refusal)
		assert_equal(#cd.consent_outbox, 0)
	end)
	restore_m(); storage.reset()

	-- 4. Changed actor parks deferred grant; corrupt metadata fails closed; empty outbox never synthesizes.
	reset(); storage.reset(); socket.now = 1790000000
	local disk, restore_a = install_stub_sys_storage()
	with_async_http(function(answer)
		local cfg = config_mode_a({ flush_interval_seconds = 3600 })
		local c1 = assert(sdk.new(cfg))
		assert_true(c1:set_consent(true, notice)); answer(1, 403, refusal)
		for p, rec in pairs(disk) do
			if p:sub(-9) == "-identity" then rec.anonymous_id = "anon-other" end
		end
		storage.reset()
		socket.now = socket.now + 10000
		local c2 = assert(sdk.new(cfg))
		assert_equal(#requests, 1, "different actor must not replay deferred grant")
		for p, rec in pairs(disk) do
			if p:find("consent-outbox", 1, true) and rec.receipts and rec.receipts[1] then
				rec.receipts[1].grant_retry_attempt = 99
			end
		end
		storage.reset()
		local c3 = assert(sdk.new(cfg))
		assert_true(c3.consent_outbox_unreadable == true, "corrupt retry metadata must fail closed")
		assert_equal(#requests, 1)
	end)
	restore_a(); storage.reset()
	reset(); storage.reset(); socket.now = 1790000000
	local _, restore_ns = install_stub_sys_storage()
	with_async_http(function(answer)
		local cfg = config_mode_a({ flush_interval_seconds = 3600 })
		local c1 = assert(sdk.new(cfg))
		assert_true(c1:set_consent(true, notice)); answer(1, 403, '{"error":{"code":"forbidden"}}')
		assert_equal(#c1.consent_outbox, 0)
		storage.reset()
		local c2 = assert(sdk.new(cfg))
		assert_equal(c2.consent_state, "granted"); assert_equal(#requests, 1)
	end)
	restore_ns(); storage.reset()
	print("Anonymous grant 403 recovery: passed")
end
test_anonymous_grant_403_recovery()
end

;(function()
	local public = require "shardpilot.sdk"
	assert(type(public.fetch_purchase_reference) == "function", "explicit checkout fetch")
	assert(type(public.get_purchase_reference) == "function", "checkout getter")
	assert(public.supports("purchase_reference"))
	local id = "aabbccdd-0000-7000-8abc-123456789abc"
	local body = '{"purchase_reference":"' .. id .. '"}'
	local answers = {}
	local function done(r) answers[#answers + 1] = r end
	local function expect(reason)
		assert_equal(answers[#answers].error, reason)
		assert_equal(answers[#answers].reference, nil)
	end
	storage.reset(); reset()
	assert(not public.fetch_purchase_reference(done))
	expect("not_initialized")
	assert(sdk.init(config_mode_a()))
	assert(not public.fetch_purchase_reference(done))
	expect("disabled")
	public.shutdown()
	storage.reset(); reset()
	local cfg = config_mode_a({ purchase_reference_enabled = true, flush_interval_seconds = 3600 })
	local client = assert(public.new(cfg))
	assert(not client:fetch_purchase_reference(done))
	expect("consent_required")
	assert_equal(#requests, 0)
	assert(client:identify("player"))
	assert(client:set_consent(true))
	reset()
	local held, release = hold_http_requests()
	local function reply(i, status, raw)
		held[i](nil, nil, { status = status, response = raw })
	end
	assert(client:fetch_purchase_reference(function() error("caller failed") end))
	assert(client:fetch_purchase_reference(done))
	assert_equal(#requests, 1)
	local req = requests[1]
	assert_equal(req.method, "POST")
	assert_equal(req.url, cfg.ingest_url .. "/v1/purchase-references")
	assert_equal(req.headers.Authorization, "Bearer " .. cfg.publishable_key)
	local wire = json.decode(req.body)
	assert_equal(wire.actor_identifier, client:get_anonymous_id())
	assert_equal(wire.workspace_key, cfg.workspace_key)
	assert_equal(wire.app_key, cfg.app_key)
	assert_equal(wire.environment_key, cfg.environment_key)
	assert(not req.body:find("player", 1, true))
	reply(1, 200, body)
	assert_equal(answers[#answers].reference, id)
	assert_equal(client:get_purchase_reference(), id)
	for _, row in ipairs({
		{ 0, "", "offline" },
		{ 403, '{"error":"consent_required"}', "consent_required" },
		{ 403, '{"error":"forbidden"}', "unavailable" },
		{ 503, '{"error":"purchase_reference_disabled"}', "disabled" },
		{ 200, '{"purchase_reference":"' .. id:upper() .. '"}', "unavailable" },
		{ 200, '{"purchase_reference":"00000000-0000-0000-0000-000000000000"}', "unavailable" },
		{ 200, body .. "x", "unavailable" },
		{ 403, '{"error":"purchase_reference_disabled"}', "unavailable" },
		{ 429, body, "unavailable" },
		{ 200, '{"purchase_reference":"x",' .. body:sub(2), "unavailable" },
		{ 302, body, "unavailable" },
	}) do
		local n = #answers
		assert(client:fetch_purchase_reference(done))
		reply(#held, row[1], row[2])
		assert_equal(#answers, n + 1)
		expect(row[3])
		assert_equal(client:get_purchase_reference(), row[1] == 0 and id or nil)
	end
	assert(client:fetch_purchase_reference(done))
	local actor = client:get_anonymous_id()
	assert(client:set_anonymous_id("another")); assert(client:set_anonymous_id(actor))
	reply(#held, 200, body)
	expect("consent_required")
	assert(client:fetch_purchase_reference(done))
	local last = #held
	socket.now = socket.now - 86400
	client:update(0)
	socket.now = socket.now + 10
	client:update(0)
	expect("offline")
	local n = #answers
	reply(last, 200, body)
	assert_equal(#answers, n)
	assert_equal(client:get_purchase_reference(), nil)
	assert(client:fetch_purchase_reference(function() client:set_consent(false) end))
	assert(client:fetch_purchase_reference(done))
	reply(#held, 200, body)
	expect("consent_required")
	assert_equal(client:get_purchase_reference(), nil)
	assert(requests[#held].url:match("/v1/consent$"))
	reply(#held, 202, "{}")
	release()
	client:shutdown()
	storage.reset(); reset()
	assert(sdk.init(cfg))
	assert(public.set_consent(true))
	next_status, next_response_body = 200, body
	assert(public.fetch_purchase_reference(done))
	assert_equal(public.get_purchase_reference(), id)
	local pending, resume = hold_http_requests()
	assert(public.fetch_purchase_reference(done))
	resume()
	public.shutdown()
	expect("not_initialized")
	local closed = #answers
	pending[1](nil, nil, { status = 200, response = body })
	assert_equal(#answers, closed)
	assert_equal(public.get_purchase_reference(), nil)
	storage.reset(); reset()
	local jwt = assert(public.new(config({ purchase_reference_enabled = true })))
	assert(not jwt:fetch_purchase_reference(done))
	expect("unavailable")
	assert_equal(#requests, 0)
	jwt:shutdown()
	storage.reset(); reset()
	cfg.token_provider = config().token_provider
	local web = assert(public.new(cfg))
	assert(web:set_consent(true))
	local old_sys, old_html = sys.get_sys_info, html5
	sys.get_sys_info = function() return { system_name = "HTML5" } end
	local launch, web_response
	html5 = { run = function(script)
		if script:find("fetch(input.url", 1, true) then
			launch = script
			return "started"
		end
		return json.encode(web_response)
	end }
	local function answer(response)
		web_response = response
		local before = #answers
		assert(web:fetch_purchase_reference(done))
		assert_contains(launch, 'redirect: "error"')
		assert_contains(launch, "received_status")
		assert_contains(launch, "Bearer " .. cfg.publishable_key)
		assert_equal(#answers, before)
		web:update(0)
		assert_equal(#answers, before + 1)
	end
	for _, status in ipairs({ 403, 200 }) do
		answer({ status = 200, response = body })
		answer({ status = 0 })
		expect("offline")
		assert_equal(web:get_purchase_reference(), id)
		answer({ status = 0, received_status = status })
		expect("unavailable")
		assert_equal(web:get_purchase_reference(), nil)
	end
	sys.get_sys_info, html5 = old_sys, old_html
	web:shutdown()
	storage.reset(); reset()
	print("Purchase references passed")
end)()

require("test.play_install_cases")(config_mode_a)
