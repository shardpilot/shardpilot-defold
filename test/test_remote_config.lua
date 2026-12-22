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
local next_status = 200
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
		local response = { status = next_status, response = next_response_body }
		if next_response_headers then
			response.headers = next_response_headers
		end
		callback(nil, nil, response)
	end,
}

-- The same minimal JSON encoder/decoder the analytics harness uses. Real
-- Defold ships json.encode/json.decode; the SDK uses them only when present.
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

	local parsed = parse_value()
	skip_ws()
	if pos <= #text then
		error("trailing content")
	end
	return parsed
end

json = {
	encode = encode_value,
	decode = json_decode,
}

local sdk = require("test.inspect_client").wrap(require "shardpilot.sdk")
local remote_config = require "shardpilot.remote_config"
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

local function assert_nil(value, message)
	if value ~= nil then
		error((message or "expected nil") .. ": got " .. tostring(value), 2)
	end
end

local function reset()
	requests = {}
	next_status = 200
	next_response_body = nil
	next_response_headers = nil
	storage.reset()
end

-- A fake sys persistence layer (mirrors shardpilot/storage.lua's contract) so
-- restart-shaped tests exercise the real durable path, not just the memory
-- fallback. Returns (restore, stores).
local function install_fake_sys_storage()
	local stores = {}
	local saved_get = sys.get_save_file
	local saved_save = sys.save
	local saved_load = sys.load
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
	return function()
		sys.get_save_file = saved_get
		sys.save = saved_save
		sys.load = saved_load
	end, stores
end

-- A Mode A (publishable-key) config with remote config enabled — the default
-- shape for these tests.
local function private_config(overrides)
	local out = {
		ingest_url = "http://localhost:8080",
		app_url = "http://localhost:18081", remote_config_enabled = true,
		workspace_id = "workspace-test",
		app_id = "app-test",
		environment_id = "develop",
		anonymous_id = "anon-client",
		publishable_key = "sp_ingest_publishable_key",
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

local anonymous_fetch_url = config().app_url .. "/config/v1/workspace-test/develop"

local function values_body(values, version)
	return json.encode({ version = version or 1, values = values })
end

-- Drive one fetch to completion (the http stub answers synchronously) and
-- return the result the callback received.
local function fetch(client)
	local result = nil
	client:fetch_remote_config(function(value)
		result = value
	end)
	assert_true(result ~= nil, "the fetch callback must have been invoked")
	return result
end

local function last_request()
	return requests[#requests]
end

-- ── URL and scope building ────────────────────────────────────────────────────

local function test_build_url_joins_and_escapes_segments()
	assert_equal(
		remote_config.build_url("http://localhost:18081/", "ws 1", "env/dev"),
		"http://localhost:18081/config/v1/ws%201/env%2Fdev")
end

local function test_build_scope_keeps_distinct_tuples_distinct()
	assert_true(
		remote_config.build_scope("ws", "env-a", "anon", "http://localhost:18081")
			~= remote_config.build_scope("ws", "env", "a-anon", "http://localhost:18081"),
		"shifting one identifier boundary must not collide two scopes")
	assert_true(
		remote_config.build_scope("ws", "env", "anon", "http://localhost:18081")
			~= remote_config.build_scope("ws", "env", "anon", "http://localhost:28081"),
		"the same identity against two endpoints must not share one scope")
	assert_true(
		remote_config.build_scope("ws\31env", "x", "anon", "http://localhost:18081")
			~= remote_config.build_scope("ws", "env\31x", "anon", "http://localhost:18081"),
		"a separator byte inside a component must not shift the tuple boundaries")
	assert_equal(
		remote_config.build_scope("ws", "env", "anon", "http://localhost:18081"),
		remote_config.build_scope("ws", "env", "anon", "http://localhost:18081/"),
		"a trailing slash must not split one endpoint into two scopes")
end

-- ── configuration validation ──────────────────────────────────────────────────

-- Another process can publish this same per-app save-file shape.
local function external_config(client, values, version)
	local _, record = remote_config.apply(nil, { status = 200,
		response = values_body(values, version), headers = { etag = '"v' .. version .. '"' } },
		require("shardpilot.clock").unix_ms())
	record.scope = client.remote_config:scope_for(client.remote_config:request_client_id())
	assert_true(storage.save_remote_config(client.config, record))
end

local function test_config_validation()
	reset()
	local invalid_cases = {
		{ { app_url = 42 }, "invalid_app_url" },
		{ { app_url = "" }, "invalid_app_url" },
		{ { app_url = "https://config.example.com/path" }, "invalid_app_url" },
		{ { app_url = "https://config.example.com?x" }, "invalid_app_url" },
		{ { app_url = "http://example.com" }, "invalid_app_url" },
	}
	for _, entry in ipairs(invalid_cases) do
		local client, err = sdk.new(config(entry[1]))
		assert_equal(client, nil, entry[2])
		assert_equal(err, entry[2])
	end

	-- Remote config authenticates with the publishable publishable_key only, so a
	-- Mode B config that enables it must also carry the key...
	-- (Overriding with nil through config() is a no-op in Lua, so absent
	-- fields are removed explicitly.)
	local mode_b_only = config({
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
	})
	mode_b_only.publishable_key = nil
	local client, err = sdk.new(mode_b_only)
	assert_equal(client, nil)
	assert_equal(err, "remote_config_publishable_key_required")

	-- ...and that is the ONE configuration where both credentials are valid
	-- together. Without remote config, both-set stays rejected.
	client, err = sdk.new(config({
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
	}))
	assert_true(client, err)
	local both_without_rc = config({
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
	})
	both_without_rc.app_url = nil
	both_without_rc.remote_config_enabled = false
	client, err = sdk.new(both_without_rc)
	assert_equal(client, nil)
	assert_equal(err, "auth_mode_conflict")

	-- Mode A with remote config is the plain single-credential shape.
	client, err = sdk.new(config())
	assert_true(client, err)
end

local function test_mode_b_with_remote_config_splits_credentials()
	reset()
	-- Consent-first: the event publish below only flows under a persisted
	-- grant (the fetch itself is not consent-gated).
	storage.save({ workspace_id = "workspace-test", app_id = "app-test" }, { consent_analytics = "granted" })
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			callback("minted-ingest-token", nil, nil)
		end,
	})))

	-- The ingest publish keeps the minted token as its Bearer...
	next_status = 202
	next_response_body = '{"accepted":1}'
	assert_true(client:track("boot"))
	client:flush({ include_summaries = false })
	local publish = last_request()
	assert_equal(publish.method, "POST")
	assert_equal(publish.headers["Authorization"], "Bearer minted-ingest-token",
		"the ingest Bearer must stay the minted token when both credentials are set")

	-- ...and the remote-config fetch uses the publishable key.
	next_status = 200
	next_response_body = values_body({ flag_x = true })
	local result = fetch(client)
	assert_true(result.ok, result.error)
	local request = last_request()
	assert_equal(request.method, "GET")
	assert_equal(request.headers["Authorization"], "Bearer sp_ingest_publishable_key",
		"the remote-config Bearer must be the publishable publishable_key, never the ingest token")
end

-- ── fetch outcomes ────────────────────────────────────────────────────────────

local function test_fresh_fetch_serves_values_and_writes_cache()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ flag_x = true, limit = 5 }, 3)
	next_response_headers = { etag = '"rcfg-3-abc"' }

	local result = fetch(client)

	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, false)
	assert_nil(result.error)
	assert_equal(result.values.flag_x, true)
	assert_equal(result.values.limit, 5)
	assert_equal(result.version, 3)

	local request = last_request()
	assert_equal(request.method, "GET")
	assert_equal(request.url, anonymous_fetch_url)
	assert_equal(request.headers["Authorization"], "Bearer sp_ingest_publishable_key")
	assert_equal(request.headers["X-ShardPilot-SDK"], "defold/" .. require("shardpilot.version").VERSION,
		"the remote-config fetch names this SDK")
	assert_nil(request.headers["If-None-Match"], "the first fetch must not revalidate")
	-- The schema-revision declaration belongs to events:batch
	-- ingest only; the remote-config fetch must never carry it.
	assert_nil(request.headers["X-ShardPilot-Schema-Revision"],
		"the remote-config fetch must not carry the schema-revision header")
	assert_nil(request.body, "a config fetch carries no request body")
	assert_equal(request.options.timeout, 2)

	-- The getter snapshot serves the fetched values...
	assert_equal(client:remote_config_boolean("flag_x", false), true)
	assert_equal(client:remote_config_number("limit", 0), 5)
	assert_equal(client:remote_config_version(), 3)

	-- ...and the cache record was persisted for this exact scope.
	local record = storage.load_remote_config(client.config)
	assert_true(record ~= nil, "the fetch must persist a cache record")
	assert_equal(record.etag, '"rcfg-3-abc"')
	assert_equal(record.scope,
		remote_config.build_scope("workspace-test", "develop", "", config().app_url))
end

local function test_revalidation_304_serves_cached_snapshot()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 }, 7)
	next_response_headers = { etag = '"v7"' }
	fetch(client)

	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	local result = fetch(client)

	assert_equal(last_request().headers["If-None-Match"], '"v7"',
		"a fetch with a cached snapshot must revalidate by ETag")
	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, true)
	assert_nil(result.error)
	assert_equal(result.values.a, 1)
	assert_equal(result.version, 7)
end

local function test_transient_failure_serves_cache_with_error()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)

	local transient_cases = {
		{ 0, "http_0" },
		{ 408, "transient_408" },
		{ 429, "transient_429" },
		{ 503, "transient_503" },
	}
	for _, entry in ipairs(transient_cases) do
		next_status = entry[1]
		next_response_body = nil
		local result = fetch(client)
		assert_true(result.ok, "a transient failure with a cache must serve the snapshot")
		assert_equal(result.from_cache, true)
		assert_equal(result.error, entry[2])
		assert_equal(result.values.a, 1)
	end
end

local function test_transient_failure_without_cache_fails()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 0
	local result = fetch(client)

	assert_equal(result.ok, false)
	assert_equal(result.from_cache, false)
	assert_equal(result.error, "http_0")
	assert_nil(result.values)
	assert_nil(client:remote_config_values(), "no snapshot may appear out of a failed fetch")
end

local function test_timeout_408_is_transient()
	reset()
	local client = assert(sdk.new(config()))

	-- With no cache, a request timeout fails like any other transient...
	next_status = 408
	local result = fetch(client)
	assert_equal(result.ok, false)
	assert_equal(result.error, "transient_408")

	-- ...and with one it serves the last-known-good snapshot: a timed-out
	-- refresh is exactly the moment the cached configuration is needed, and
	-- retrying can plausibly fix it — it must not fail like a permanent 4xx.
	next_status = 200
	next_response_body = values_body({ a = 1 }, 1)
	fetch(client)
	next_status = 408
	next_response_body = nil
	result = fetch(client)
	assert_true(result.ok, "a request timeout with a cache must serve the snapshot")
	assert_equal(result.from_cache, true)
	assert_equal(result.error, "transient_408")
	assert_equal(result.values.a, 1)
end

local function test_unauthorized_fails_closed_and_never_serves_cache()
	reset()
	for _, status in ipairs({ 401, 403 }) do
		storage.reset()
		local client = assert(sdk.new(config()))
		next_status = 200
		next_response_body = values_body({ a = 1 })
		fetch(client)

		next_status = status
		next_response_body = nil
		local result = fetch(client)

		assert_equal(result.ok, false, "an unauthorized fetch must fail closed")
		assert_equal(result.from_cache, false)
		assert_equal(result.error, "unauthorized")
		assert_nil(result.values, "a revoked or wrong key must not keep serving cached config")

		-- The cache FILE is kept for the next session, and a later
		-- authorized fetch can revalidate against its ETag, but the getters
		-- serve the host's defaults for the rest of this one.
		assert_true(storage.load_remote_config(client.config) ~= nil,
			"an unauthorized response must not delete the cache record")
		assert_equal(client:remote_config_number("a", 0), 0,
			"the getters serve the host default after a terminal answer")
	end
end

local function test_malformed_response_serves_cache_or_fails()
	reset()
	local client = assert(sdk.new(config()))

	-- With no cache, a 200 whose body is not a JSON object fails...
	for _, body in ipairs({ "not json", "[1,2]", "[]", "" }) do
		next_status = 200
		next_response_body = body
		local result = fetch(client)
		assert_equal(result.ok, false, "a malformed body with no cache must fail")
		assert_equal(result.error, "malformed_response")
	end

	-- ...and with a cache it degrades to the snapshot, like any transient —
	-- including `[]`, which decodes to the same Lua table as an empty object
	-- and must not be accepted as a fresh empty configuration.
	next_status = 200
	next_response_body = values_body({ a = 2 })
	fetch(client)
	for _, body in ipairs({ "garbage", "[]" }) do
		next_status = 200
		next_response_body = body
		local result = fetch(client)
		assert_true(result.ok)
		assert_equal(result.from_cache, true)
		assert_equal(result.error, "malformed_response")
		assert_equal(result.values.a, 2,
			"a malformed body must not overwrite the last-known-good configuration")
	end
end

local function test_permanent_http_error_fails_without_serving_cache()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)

	-- A 404/410/other-4xx is authoritative, not transient: retrying cannot
	-- help, so stale values must not masquerade as a healthy `ok = true`.
	for _, status in ipairs({ 400, 404, 410 }) do
		next_status = status
		next_response_body = nil
		local result = fetch(client)
		assert_equal(result.ok, false, "a permanent HTTP error must fail the fetch")
		assert_equal(result.from_cache, false)
		assert_equal(result.error, "http_" .. tostring(status))
		assert_nil(result.values)
	end

	-- Like the unauthorized outcome, the getters serve the host's defaults
	-- while the record is kept, and a later healthy fetch revalidates it and
	-- reopens the scope.
	assert_equal(client:remote_config_number("a", 0), 0)
	assert_true(storage.load_remote_config(client.config) ~= nil,
		"a permanent error must not delete the cache record")
	next_status = 304
	local revalidated = fetch(client)
	assert_true(revalidated.ok, revalidated.error)
	assert_equal(revalidated.from_cache, true)
	assert_equal(revalidated.values.a, 1)
	assert_equal(client:remote_config_number("a", 0), 1)
end

local function test_out_of_order_responses_do_not_install_stale_config()
	reset()
	local client = assert(sdk.new(config()))

	-- Hold the http callbacks so two fetches are in flight at once and the
	-- responses can be delivered out of order.
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held[#held + 1] = callback
	end
	local results = {}
	client:fetch_remote_config(function(result)
		results.older = result
	end)
	client:fetch_remote_config(function(result)
		results.newer = result
	end)
	http.request = saved_request
	assert_equal(#held, 2)

	-- The NEWER request answers first...
	held[2](nil, nil, {
		status = 200,
		response = values_body({ v = 2 }, 2),
		headers = { etag = '"v2"' },
	})
	assert_equal(client:remote_config_number("v", 0), 2)

	-- ...then the older one completes late with an older body: its caller
	-- still receives that response, but nothing is installed over the newer
	-- configuration.
	held[1](nil, nil, {
		status = 200,
		response = values_body({ v = 1 }, 1),
		headers = { etag = '"v1"' },
	})
	assert_true(results.older.ok)
	assert_equal(results.older.values.v, 1, "the older fetch still reports its own response")
	assert_equal(client:remote_config_number("v", 0), 2,
		"an out-of-order response must not roll the snapshot back")
	assert_equal(client:remote_config_version(), 2)

	-- The kept cache is the newer one: the next fetch revalidates its ETag.
	next_status = 304
	next_response_body = nil
	local result = fetch(client)
	assert_equal(last_request().headers["If-None-Match"], '"v2"',
		"the stale response must not have overwritten the cache record")
	assert_true(result.ok, result.error)
	assert_equal(result.values.v, 2)
end

local function test_fail_closed_fences_older_inflight_success()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)

	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end
	local results = {}
	client:fetch_remote_config(function(result)
		results.older = result
	end)
	client:fetch_remote_config(function(result)
		results.newer = result
	end)
	http.request = saved_request

	-- The NEWER fetch fails closed first (a revoked key)...
	held[2](nil, nil, { status = 401 })
	assert_equal(results.newer.ok, false)
	assert_equal(results.newer.error, "unauthorized")

	-- ...so the older in-flight success must not install after it: the
	-- latest outcome for this configuration was "you may not read it".
	held[1](nil, nil, {
		status = 200,
		response = values_body({ a = 99 }, 9),
		headers = { etag = '"late"' },
	})
	assert_true(results.older.ok, "the older fetch still reports its own response")
	assert_equal(client:remote_config_number("a", 0), 0,
		"values must not sneak in after a newer fail-closed outcome")
	assert_nil(client:remote_config_version())
end

local function test_identity_rotation_drops_inflight_response()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end
	local result = nil
	client:fetch_remote_config(function(value)
		result = value
	end)
	http.request = saved_request

	-- The identity rotates while the GET for the previous client id is in
	-- flight; that response is another client's rollout bucket.
	assert_true(client:set_anonymous_id("anon-other"))
	held[1](nil, nil, {
		status = 200,
		response = values_body({ bucket = "old" }),
		headers = { etag = '"old"' },
	})

	assert_true(result.ok, "the caller still receives the response it asked for")
	assert_nil(client:remote_config_values(),
		"a response for the previous identity must not be served after rotation")
	assert_nil(storage.load_remote_config(client.config),
		"a response for the previous identity must not be persisted after rotation")
end

local function test_transient_cache_hit_does_not_fence_inflight_fresh()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 }, 1)
	fetch(client)

	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end
	local results = {}
	client:fetch_remote_config(function(result)
		results.older = result
	end)
	client:fetch_remote_config(function(result)
		results.newer = result
	end)
	http.request = saved_request

	-- The NEWER fetch hits a transient error first and serves the cache;
	-- that fallback is not authoritative and must not fence anything.
	held[2](nil, nil, { status = 0 })
	assert_true(results.newer.ok)
	assert_equal(results.newer.from_cache, true)
	assert_equal(results.newer.values.a, 1)

	-- The OLDER fetch then lands a fresh 200: it must still install.
	held[1](nil, nil, {
		status = 200,
		response = values_body({ a = 7 }, 7),
		headers = { etag = '"v7"' },
	})
	assert_true(results.older.ok)
	assert_equal(client:remote_config_number("a", 0), 7,
		"a cache-served fallback must not block a fresh response still in flight")
	assert_equal(client:remote_config_version(), 7)
end

local function test_malformed_wrapped_values_member_is_rejected()
	reset()
	local client = assert(sdk.new(config()))

	-- With no cache, a wrapper whose `values` member is not a keyed object
	-- must fail rather than serve the wrapper itself as configuration.
	-- `[null,1]` is the decoder-hostile shape: a decoder that maps null to
	-- nil leaves index 1 empty, so only the body text can call it an array.
	for _, body in ipairs({
		'{"version":3,"values":"oops"}',
		'{"version":3,"values":42}',
		'{"version":3,"values":[1,2]}',
		'{"version":3,"values":[null,1]}',
	}) do
		next_status = 200
		next_response_body = body
		local result = fetch(client)
		assert_equal(result.ok, false, "a malformed wrapper must fail: " .. body)
		assert_equal(result.error, "malformed_response")
	end
	assert_nil(client:remote_config_value("version"),
		"wrapper fields must never surface as configuration values")

	-- ...and with a cache it degrades to the snapshot without overwriting it.
	next_status = 200
	next_response_body = values_body({ a = 2 }, 2)
	fetch(client)
	next_status = 200
	next_response_body = '{"version":9,"values":"oops"}'
	local result = fetch(client)
	assert_true(result.ok)
	assert_equal(result.from_cache, true)
	assert_equal(result.error, "malformed_response")
	assert_equal(result.values.a, 2)
	assert_equal(client:remote_config_version(), 2,
		"a malformed wrapper must not overwrite the last-known-good configuration")
end

local function test_null_values_member_is_malformed()
	reset()
	local client = assert(sdk.new(config()))

	-- With no cache, a wrapper whose `values` member is null must fail: the
	-- decoder maps null to nil, which looks like an absent member, and the
	-- unwrapped fallback would otherwise serve wrapper fields as config.
	next_status = 200
	next_response_body = '{"version":3,"values":null}'
	local result = fetch(client)
	assert_equal(result.ok, false)
	assert_equal(result.error, "malformed_response")
	assert_nil(client:remote_config_value("version"),
		"wrapper fields must never surface as configuration values")

	-- With a cache it degrades to the snapshot without overwriting it.
	next_response_body = values_body({ a = 2 }, 2)
	fetch(client)
	next_response_body = '{"version":9,"values":null}'
	result = fetch(client)
	assert_true(result.ok)
	assert_equal(result.from_cache, true)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:remote_config_number("a", 0), 2)
end

local function test_stale_scope_response_does_not_fence_current_scope()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end

	-- Fetch for the original identity, rotate away, fetch again, rotate
	-- back: two requests in flight, one per scope.
	local results = {}
	client:fetch_remote_config(function(result)
		results.original = result
	end)
	assert_true(client:set_anonymous_id("anon-other"))
	client:fetch_remote_config(function(result)
		results.other = result
	end)
	assert_true(client:set_anonymous_id("anon-client"))
	http.request = saved_request

	-- The stale-scope request fails closed AFTER the rotation back. It is
	-- void end-to-end: it must not settle the fence for the current scope.
	held[2](nil, nil, { status = 401 })
	assert_equal(results.other.ok, false)

	-- The current-scope response — an older sequence — must still install.
	held[1](nil, nil, {
		status = 200,
		response = values_body({ a = 3 }, 3),
		headers = { etag = '"v3"' },
	})
	assert_true(results.original.ok)
	assert_equal(client:remote_config_number("a", 0), 3,
		"a stale-scope outcome must not fence off the current scope's fetch")
	assert_equal(client:remote_config_version(), 3)
end

local function test_304_revalidation_fences_older_inflight_response()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 2 }, 2)
	next_response_headers = { etag = '"v2"' }
	fetch(client)

	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end
	local results = {}
	client:fetch_remote_config(function(result)
		results.older = result
	end)
	client:fetch_remote_config(function(result)
		results.newer = result
	end)
	http.request = saved_request

	-- The NEWER fetch revalidates: the endpoint just confirmed the cached
	-- ETag as current...
	held[2](nil, nil, { status = 304 })
	assert_true(results.newer.ok)
	assert_equal(results.newer.from_cache, true)

	-- ...so an older in-flight 200 carrying a different body must not
	-- overwrite what was just confirmed.
	held[1](nil, nil, {
		status = 200,
		response = values_body({ v = 1 }, 1),
		headers = { etag = '"v1"' },
	})
	assert_equal(client:remote_config_number("v", 0), 2,
		"a stale 200 must not overwrite a configuration a newer 304 just confirmed")
	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	local revalidated = fetch(client)
	assert_true(revalidated.ok, revalidated.error)
	assert_equal(last_request().headers["If-None-Match"], '"v2"',
		"the cache record must still carry the confirmed ETag")
end

local function test_scope_fence_survives_rotation_cycle()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end

	-- Two fetches in flight for the original identity; the newer installs.
	local results = {}
	client:fetch_remote_config(function(result)
		results.stale = result
	end)
	client:fetch_remote_config(function(result)
		results.fresh = result
	end)
	held[2](nil, nil, {
		status = 200,
		response = values_body({ v = 2 }, 2),
		headers = { etag = '"v2"' },
	})
	assert_equal(client:remote_config_number("v", 0), 2)

	-- Rotate away, settle something under the intermediate identity, and
	-- rotate back: the original scope's own fence must survive the cycle.
	assert_true(client:set_anonymous_id("anon-other"))
	client:fetch_remote_config(function() end)
	held[3](nil, nil, {
		status = 200,
		response = values_body({ bucket = "other" }),
		headers = { etag = '"other"' },
	})
	assert_true(client:set_anonymous_id("anon-client"))
	http.request = saved_request

	-- The stale original-scope response is still OLDER than the response
	-- already installed for that scope, so it stays dropped.
	held[1](nil, nil, {
		status = 200,
		response = values_body({ v = 1 }, 1),
		headers = { etag = '"v1"' },
	})
	assert_nil(client:remote_config_value("v"),
		"a scope's fence must survive a rotation away and back")
	assert_equal(client:remote_config_string("bucket", "?"), "other",
		"the last served configuration stays until a newer one installs")
end

local function test_newer_durable_record_from_sibling_client_is_preferred()
	reset()
	local first = assert(sdk.new(config()))

	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(first)
	assert_equal(first:remote_config_number("v", 0), 1)

	-- An external writer for the same scope persists a newer
	-- configuration...
	external_config(first, { v = 2 }, 2)

	-- ...so the first client's next offline fetch serves the per-app
	-- FRESHEST record, not the older one it still holds in-process.
	next_status = 0
	next_response_body = nil
	next_response_headers = nil
	local offline = fetch(first)
	assert_true(offline.ok)
	assert_equal(offline.from_cache, true)
	assert_equal(offline.values.v, 2,
		"the freshest per-app record must win over an older in-process one")
	assert_equal(first:remote_config_number("v", 0), 2,
		"the adopted record must also reach the getters")
end

local function test_intermediate_scope_outcome_does_not_fence_original_scope()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end

	-- Fetch for the original identity, rotate away and fetch again; the
	-- second response lands WHILE its scope is current, so it installs and
	-- raises the fence.
	local results = {}
	client:fetch_remote_config(function(result)
		results.original = result
	end)
	assert_true(client:set_anonymous_id("anon-other"))
	client:fetch_remote_config(function(result)
		results.other = result
	end)
	held[2](nil, nil, {
		status = 200,
		response = values_body({ bucket = "other" }, 2),
		headers = { etag = '"other"' },
	})
	assert_equal(client:remote_config_string("bucket", "?"), "other")

	-- Rotating back re-enters the original scope: the fence settled for the
	-- intermediate identity must not drop the original response.
	assert_true(client:set_anonymous_id("anon-client"))
	http.request = saved_request
	held[1](nil, nil, {
		status = 200,
		response = values_body({ bucket = "original" }, 1),
		headers = { etag = '"original"' },
	})
	assert_true(results.original.ok)
	assert_equal(client:remote_config_string("bucket", "?"), "original",
		"an outcome settled under an intermediate identity must not fence the scope rotated back to")
end

local function test_cache_discovered_at_fetch_time_is_adopted()
	reset()
	-- This client exists before another process writes the configuration...
	local reader = assert(sdk.new(config()))
	assert_nil(reader:remote_config_values())

	-- ...one fetches fresh and persists the record...
	external_config(reader, { a = 5 }, 5)

	-- ...and the other's next fetch discovers that record: the 304 serves
	-- it, and the getters must agree with what the callback just reported.
	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	local result = fetch(reader)
	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, true)
	assert_equal(last_request().headers["If-None-Match"], '"v5"')
	assert_equal(reader:remote_config_number("a", 0), 5,
		"a cache discovered at fetch time must reach the getter snapshot")
	assert_equal(reader:remote_config_version(), 5)
end

local function test_304_revalidation_renews_the_records_freshness()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(client)
	local before = storage.load_remote_config(client.config)

	-- A revalidation confirms the cached body as current NOW: the renewed
	-- stamp is persisted (best-effort), so restarts and same-app clients
	-- rank the record by its latest confirmation, not by its first fetch.
	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	local result = fetch(client)

	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, true)
	local after = storage.load_remote_config(client.config)
	assert_equal(after.etag, '"v1"')
	assert_equal(after.body, before.body,
		"a revalidation renews the stamp; the body is unchanged")
	assert_true(after.fetched_at_ms > before.fetched_at_ms,
		"a 304 must renew the durable record's freshness stamp")

	restore()
end

local function test_delayed_304_does_not_restamp_over_a_newer_body()
	reset()
	local restore = install_fake_sys_storage()
	local first = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(first)

	-- Hold a revalidation in flight on the first client...
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held[#held + 1] = callback
	end
	local result = nil
	first:fetch_remote_config(function(value)
		result = value
	end)
	http.request = saved_request
	assert_equal(last_request().headers["If-None-Match"], '"v1"')

	-- ...while an external writer persists a DIFFERENT body...
	external_config(first, { v = 2 }, 2)

	-- ...and the held 304 then arrives late. It validated the OLD body at
	-- server handling time — possibly BEFORE the sibling's fetch was served
	-- — and delivery order cannot order the two. The revalidated values are
	-- still served to this fetch's caller, but the fresher different-body
	-- record keeps the durable slot: restamping the old body over it could
	-- roll the configuration back for restarts and siblings.
	held[1](nil, nil, { status = 304 })
	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, true)
	assert_equal(result.values.v, 1, "the caller still receives its own fetch's outcome")
	local durable = storage.load_remote_config(first.config)
	assert_equal(durable.etag, '"v2"',
		"a delayed revalidation must not displace a fresher different-body record")
	local relaunched = assert(sdk.restart(first, config()))
	assert_equal(relaunched:remote_config_number("v", 0), 2,
		"a restart keeps the freshest different-body configuration")

	restore()
end

local function test_failed_304_restamp_keeps_the_same_body_durable()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(client)

	-- The disk still accepts a tiny tombstone write but refuses the record
	-- write, so the revalidation serves and renews the stamp in memory only.
	-- The durable record carries the SAME body the endpoint just confirmed —
	-- only its stamp is stale — so it must survive: trading the confirmed
	-- body for a tombstone would be worse.
	local fake_save = sys.save
	sys.save = function(path, record)
		if record ~= nil and record.body ~= nil then
			return false
		end
		return fake_save(path, record)
	end
	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	local result = fetch(client)
	sys.save = fake_save

	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, true)
	assert_true(storage.load_remote_config(client.config) ~= nil,
		"a failed restamp must not delete the record whose body was just confirmed")
	local relaunched = assert(sdk.restart(client, config()))
	assert_equal(relaunched:remote_config_number("v", 0), 1)

	restore()
end

local function test_failed_304_restamp_clears_a_lingering_stale_body()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(client)

	-- The disk dies entirely: a fresh configuration is served but neither
	-- persists nor clears the older durable record, which lingers.
	local fake_save = sys.save
	sys.save = function()
		return false
	end
	next_response_body = values_body({ v = 2 }, 2)
	next_response_headers = { etag = '"v2"' }
	fetch(client)

	-- The disk now accepts the tiny tombstone write but still refuses the
	-- record write; a revalidation confirms the SECOND body as current. The
	-- lingering record carries a DIFFERENT, no-fresher body than the one
	-- just confirmed: a restart would revive it over the confirmed
	-- configuration, so it must be cleared.
	sys.save = function(path, record)
		if record ~= nil and record.body ~= nil then
			return false
		end
		return fake_save(path, record)
	end
	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	local result = fetch(client)
	sys.save = fake_save

	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, true)
	assert_nil(storage.load_remote_config(client.config),
		"a lingering stale body must not survive the revalidation that outdated it")
	local relaunched = assert(sdk.restart(client, config()))
	assert_nil(relaunched:remote_config_values(),
		"a restart starts from the game's defaults, not the rolled-back configuration")

	restore()
end

local function test_backward_clock_jump_cannot_rank_fresh_config_below_stale()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(client)

	-- The wall clock jumps backward (an NTP correction, a user time change)
	-- and the disk dies, so the fresher configuration can neither carry a
	-- naturally newer stamp nor displace the durable record.
	socket.now = socket.now - 600
	local saved_save = sys.save
	sys.save = function()
		return false
	end
	next_response_body = values_body({ v = 2 }, 2)
	next_response_headers = { etag = '"v2"' }
	local fresh = fetch(client)
	assert_true(fresh.ok, fresh.error)
	assert_equal(client:remote_config_number("v", 0), 2)

	-- Offline now: the fallback must be the configuration just served — its
	-- stamp was raised above the records it superseded — not the older
	-- durable record the clock jump left with a higher wall-clock stamp.
	next_status = 0
	next_response_body = nil
	next_response_headers = nil
	local offline = fetch(client)
	sys.save = saved_save
	restore()

	assert_true(offline.ok)
	assert_equal(offline.from_cache, true)
	assert_equal(offline.values.v, 2,
		"a backward clock jump must not rank the fresh configuration below the stale one")
end

local function test_failed_write_tombstone_spares_a_fresher_sibling_record()
	reset()
	local restore = install_fake_sys_storage()
	local first = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(first)

	-- Hold a fetch in flight on the first client...
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		held[#held + 1] = callback
	end
	local result = nil
	first:fetch_remote_config(function(value)
		result = value
	end)
	http.request = saved_request

	-- ...while an external writer persists a FRESHER configuration...
	external_config(first, { v = 2 }, 2)

	-- ...and the held fetch then lands fresh values too large for the
	-- save-file budget: served, but they cannot persist.
	held[1](nil, nil, {
		status = 200,
		response = values_body({ v = 3, blob = string.rep("x", 400000) }, 3),
		headers = { etag = '"v3"' },
	})
	assert_true(result.ok, result.error)
	assert_equal(first:remote_config_number("v", 0), 3,
		"the served configuration still backs the getters in this process")

	-- The tombstone must spare the sibling's record: it is FRESHER than the
	-- record this fetch captured, and clearing it would lose the freshest
	-- successfully persisted configuration.
	local durable = storage.load_remote_config(first.config)
	assert_true(durable ~= nil, "the sibling's fresher record must survive the failed write")
	assert_equal(durable.etag, '"v2"')
	local relaunched = assert(sdk.restart(first, config()))
	assert_equal(relaunched:remote_config_number("v", 0), 2,
		"a restart falls back to the freshest persisted record, not to defaults")

	restore()
end

local function test_empty_array_values_member_is_malformed()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 2 }, 2)
	fetch(client)

	-- `{"values":[]}` decodes to the same Lua table as `{"values":{}}`; the
	-- body text disambiguates, and the array form must not overwrite the
	-- last-known-good configuration with an empty one.
	next_status = 200
	next_response_body = '{"version":9,"values":[]}'
	local result = fetch(client)
	assert_true(result.ok)
	assert_equal(result.from_cache, true)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:remote_config_number("a", 0), 2)

	-- A string value spelled "values" must not decoy the scan.
	next_response_body = '{"a":"values","values":[]}'
	result = fetch(client)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:remote_config_number("a", 0), 2)

	-- The empty OBJECT form is a legitimate (cleared) configuration...
	next_response_body = '{"version":9,"values":{}}'
	result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, false)
	assert_nil(result.error)
	assert_equal(client:remote_config_number("a", 42), 42)
	assert_equal(client:remote_config_version(), 9)

	-- ...and a nested key named "values" inside the map is ordinary data,
	-- untouched by the top-level scan.
	next_response_body = '{"version":10,"values":{"ui":{"values":[1,2]}}}'
	result = fetch(client)
	assert_true(result.ok, result.error)
	local ui = client:remote_config_value("ui")
	assert_equal(ui.values[1], 1)
	assert_equal(client:remote_config_version(), 10)
end

local function test_fetch_after_shutdown_is_rejected()
	reset()
	next_status = 200
	next_response_body = values_body({ a = 1 })
	local client = assert(sdk.new(config()))
	fetch(client)

	next_status = 202
	next_response_body = '{"accepted":0}'
	assert_true(client:shutdown("test_teardown"))

	-- Like every other network-producing call on a torn-down client.
	local result = nil
	local requests_before = #requests
	local ok, err = client:fetch_remote_config(function(value)
		result = value
	end)
	assert_equal(ok, false)
	assert_equal(err, "shutdown")
	assert_equal(result.error, "shutdown")
	assert_equal(#requests, requests_before, "no request may be dispatched after shutdown")

	-- The read-only getters stay usable, like snapshot().
	assert_equal(client:remote_config_number("a", 0), 1)
end

local function test_callback_mutation_cannot_corrupt_the_snapshot()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ limit = 5 })
	local seen = nil
	client:fetch_remote_config(function(result)
		-- Game code may normalize or strip the result it was handed...
		result.values.limit = 99
		result.values.injected = true
		seen = result
	end)
	assert_equal(seen.values.limit, 99)

	-- ...without corrupting what later getters read.
	assert_equal(client:remote_config_number("limit", 0), 5,
		"a callback mutation must not reach the getter snapshot")
	assert_nil(client:remote_config_value("injected"))
end

local function test_values_wrapper_required(mode)
	for _, body in ipairs({ '{"flag_x":true,"limit":5}', '{}', '{"version":42,"flag_x":true}' }) do
		reset(); storage.reset()
		local restore, stores = install_fake_sys_storage()
		local client = assert(sdk.new(config()))
		local record, good_body = nil, values_body({ keep = true }, 7)
		if mode ~= "cold" then
			next_status, next_response_body = 200, good_body
			next_response_headers = { etag = '"seed-v7"' }
			assert_true(fetch(client).ok)
			record = assert(storage.load_remote_config(client.config))
			assert_equal(record.body, good_body, "cache preserves the server's exact wrapper")
			assert_equal(record.etag, '"seed-v7"', "restore starts with a real validator")
		end
		if mode == "restore" then
			client:finish_teardown()
			local path = nil
			for key in pairs(stores) do if key:find("remote-config", 1, true) then path = key end end
			assert_true(path ~= nil)
			record.body = body; stores[path] = record; storage.reset()
			client = assert(sdk.new(config()))
			assert_nil(client:remote_config_values(), "unwrapped cache is unusable")
			next_status, next_response_body = 0, nil
			assert_equal(fetch(client).ok, false)
			assert_nil(last_request().headers["If-None-Match"], "unusable cache contributes no validator")
		else
			next_status, next_response_body = 200, body
			local result = fetch(client)
			assert_equal(result.error, "malformed_response", "a values wrapper is required")
			assert_equal(result.ok, mode == "warm")
			if mode == "warm" then
				assert_true(result.from_cache); assert_true(result.values.keep)
				assert_equal(storage.load_remote_config(client.config).body, good_body)
			else
				assert_nil(result.values); assert_nil(storage.load_remote_config(client.config))
			end
		end
		assert_nil(client:remote_config_value("flag_x"), "unwrapped fields never become configuration")
		client:finish_teardown(); restore(); storage.reset()
	end
end

local function test_wrapped_version_key_is_configuration_and_metadata_stays_separate()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ version = 42, flag_x = true }, 7)
	local result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(result.version, 7)
	assert_equal(client:remote_config_version(), 7)
	assert_equal(client:remote_config_number("version", 0), 42)
	assert_equal(client:remote_config_boolean("flag_x", false), true)
end

-- ── cache scope ───────────────────────────────────────────────────────────────

local function test_cache_from_another_scope_is_a_miss_and_gets_overwritten()
	reset()
	local restore, stores = install_fake_sys_storage()

	local original = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	next_response_headers = { etag = '"scope-a"' }
	fetch(original)

	-- Another environment must not read this scope's cache: no snapshot at
	-- construction, no ETag on its fetch.
	local other = assert(sdk.restart(original, config({ environment_key = "production" })))
	assert_nil(other:remote_config_values(), "another scope must not serve this cache")
	next_status = 200
	next_response_body = values_body({ b = 2 })
	next_response_headers = { etag = '"scope-b"' }
	local result = fetch(other)
	assert_nil(last_request().headers["If-None-Match"],
		"a different scope must not revalidate with the previous scope's ETag")
	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, false)

	-- The successful fetch overwrote the record with the new scope, so the
	-- original scope now misses it.
	local reborn = assert(sdk.restart(other, config()))
	assert_nil(reborn:remote_config_values(),
		"the original scope must miss the overwritten cache")

	restore()
end

local function test_transient_failure_never_serves_another_scopes_cache()
	reset()
	local restore = install_fake_sys_storage()

	local original = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(original)

	local other = assert(sdk.restart(original, config({ environment_key = "production" })))
	next_status = 0
	next_response_body = nil
	local result = fetch(other)

	assert_equal(result.ok, false, "the other scope has no usable cache, so the fetch must fail")
	assert_nil(result.values)

	restore()
end

local function test_restart_serves_last_known_good_and_offline_fetch_uses_it()
	reset()
	local restore = install_fake_sys_storage()

	local first_launch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ spawn_rate = 2.5 }, 4)
	next_response_headers = { etag = '"v4"' }
	fetch(first_launch)

	-- "Restart": a new client for the same scope serves the persisted
	-- snapshot immediately, before any fetch...
	local second_launch = assert(sdk.restart(first_launch, config()))
	assert_equal(second_launch:remote_config_number("spawn_rate", 1.0), 2.5,
		"the cached snapshot must survive a restart")
	assert_equal(second_launch:remote_config_version(), 4)

	-- ...and an offline fetch degrades to that snapshot.
	next_status = 0
	next_response_body = nil
	next_response_headers = nil
	local result = fetch(second_launch)
	assert_true(result.ok)
	assert_equal(result.from_cache, true)
	assert_equal(result.error, "http_0")
	assert_equal(result.values.spawn_rate, 2.5)

	restore()
end

local function test_corrupt_cache_record_reads_as_a_miss()
	reset()
	local restore, stores = install_fake_sys_storage()

	-- Prime a valid record to learn its path, then corrupt it in place.
	local seed = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(seed)
	local record_path = nil
	for path in pairs(stores) do
		if path:find("remote-config", 1, true) then
			assert_nil(record_path, "the cache record must live in its own save file")
			record_path = path
		end
	end
	assert_true(record_path ~= nil)

	-- A record missing its required fields is a miss...
	storage.reset()
	stores[record_path] = { body = "" }
	local client = assert(sdk.new(config()))
	assert_nil(client:remote_config_values(), "a corrupt record must read as a miss")
	next_status = 0
	local result = fetch(client)
	assert_equal(result.ok, false, "a corrupt record must not be served offline")

	-- ...and so is a well-shaped record whose body no longer decodes: it
	-- must not contribute an If-None-Match either, or the 304 it provokes
	-- would have no body to recover from.
	storage.reset()
	stores[record_path] = {
		scope = remote_config.build_scope(
			"workspace-test", "develop", "", config().app_url),
		etag = '"stale-etag"',
		body = "garbage",
		fetched_at_ms = 1,
	}
	local reborn = assert(sdk.new(config()))
	assert_nil(reborn:remote_config_values(), "an undecodable record must read as a miss")
	next_status = 200
	next_response_body = values_body({ b = 2 })
	local refreshed = fetch(reborn)
	assert_nil(last_request().headers["If-None-Match"],
		"an undecodable record must not contribute its ETag")
	assert_true(refreshed.ok, refreshed.error)
	assert_equal(refreshed.from_cache, false)

	restore()
end

local function test_failed_cache_write_keeps_the_freshest_fallback()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	next_response_headers = { etag = '"v1"' }
	fetch(client)

	-- The disk dies; a newer configuration is served but cannot persist.
	local saved_save = sys.save
	sys.save = function()
		return false
	end
	next_response_body = values_body({ v = 2 }, 2)
	next_response_headers = { etag = '"v2"' }
	local fresh = fetch(client)
	assert_true(fresh.ok, fresh.error)
	assert_equal(fresh.from_cache, false)

	-- Offline now: the fallback must be the FRESHEST served configuration —
	-- the in-process record — not the older record still on disk.
	next_status = 0
	next_response_body = nil
	next_response_headers = nil
	local offline = fetch(client)
	sys.save = saved_save
	restore()

	assert_true(offline.ok)
	assert_equal(offline.from_cache, true)
	assert_equal(offline.values.v, 2,
		"a failed cache write must not revive the older on-disk configuration")
	assert_equal(offline.version, 2)
end

local function test_unpersistable_fresh_config_clears_stale_durable_record()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ v = 1 }, 1)
	fetch(client)

	-- A fresh configuration too large for the save-file budget is served but
	-- cannot persist; the OLDER durable record must not survive it, or a
	-- restart would revive rolled-back values.
	next_response_body = values_body({ v = 2, blob = string.rep("x", 400000) }, 2)
	local fresh = fetch(client)
	assert_true(fresh.ok, fresh.error)
	assert_equal(fresh.from_cache, false)
	assert_equal(client:remote_config_number("v", 0), 2)
	assert_nil(storage.load_remote_config(client.config),
		"the stale durable record must be cleared when the overwrite cannot land")

	-- Same process: the freshest configuration is still the offline fallback.
	next_status = 0
	next_response_body = nil
	local offline = fetch(client)
	assert_true(offline.ok)
	assert_equal(offline.values.v, 2)

	-- After a restart there is nothing to revive: getters serve defaults (an
	-- honest miss) rather than the rolled-back configuration.
	local relaunched = assert(sdk.restart(client, config()))
	assert_nil(relaunched:remote_config_values())

	restore()
end

local function test_anonymous_id_rotation_moves_the_scope()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	next_response_headers = { etag = '"anon-1"' }
	fetch(client)

	-- Rotating the identity re-scopes the NEXT fetch: new client id in the
	-- header, and the old identity's cache is a scope miss (no revalidation).
	assert_true(client:set_anonymous_id("anon-other"))
	next_response_headers = nil
	fetch(client)
	local request = last_request()
	assert_equal(request.url, anonymous_fetch_url)
	assert_equal(request.headers["X-ShardPilot-Anonymous-Id"], "anon-other")
	assert_nil(request.headers["If-None-Match"],
		"the previous identity's ETag must not ride a rotated fetch")
end

-- ── typed getters ─────────────────────────────────────────────────────────────

local function test_typed_getters_serve_defaults_on_miss_and_type_mismatch()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({
		title = "hello",
		limit = 5,
		enabled = true,
		disabled = false,
		tuning = { depth = 2 },
	})
	fetch(client)

	assert_equal(client:remote_config_string("title", "fallback"), "hello")
	assert_equal(client:remote_config_number("limit", 0), 5)
	assert_equal(client:remote_config_boolean("enabled", false), true)
	assert_equal(client:remote_config_boolean("disabled", true), false,
		"a stored false must be served, not collapsed into the default")

	-- Missing keys and type mismatches both serve the default.
	assert_equal(client:remote_config_string("absent", "fallback"), "fallback")
	assert_equal(client:remote_config_string("limit", "fallback"), "fallback")
	assert_equal(client:remote_config_number("title", 7), 7)
	assert_equal(client:remote_config_boolean("title", true), true)
	assert_nil(client:remote_config_value("absent"))

	-- Table values come out as copies: mutating one must not corrupt what a
	-- later getter serves.
	local tuning = client:remote_config_value("tuning")
	assert_equal(tuning.depth, 2)
	tuning.depth = 99
	assert_equal(client:remote_config_value("tuning").depth, 2)

	local all = client:remote_config_values()
	assert_equal(all.limit, 5)
	all.limit = 99
	assert_equal(client:remote_config_values().limit, 5)
end

local function test_getters_without_remote_config_serve_defaults()
	reset()
	local no_remote_config = config()
	no_remote_config.app_url = nil
	no_remote_config.remote_config_enabled = false
	local client = assert(sdk.new(no_remote_config))
	assert_equal(client:remote_config_string("title", "fallback"), "fallback")
	assert_equal(client:remote_config_number("limit", 7), 7)
	assert_equal(client:remote_config_boolean("enabled", true), true)
	assert_nil(client:remote_config_value("anything"))
	assert_nil(client:remote_config_values())
	assert_nil(client:remote_config_version())

	local result = nil
	local ok, err = client:fetch_remote_config(function(value)
		result = value
	end)
	assert_equal(ok, false)
	assert_equal(err, "remote_config_not_configured")
	assert_equal(result.error, "remote_config_not_configured")
end

-- ── consent posture ───────────────────────────────────────────────────────────

local function test_denied_consent_does_not_gate_the_fetch()
	reset()
	next_status = 202
	next_response_body = '{"accepted":1}'
	local client = assert(sdk.new(config()))
	client:set_consent(false)

	-- Configuration delivery carries no analytics payload, so a denied
	-- analytics consent does not block it (consistent across our SDKs).
	next_status = 200
	next_response_body = values_body({ a = 1 })
	local result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(result.values.a, 1)
end

-- ── targeting attributes (dark opt-in) ──────────────────────────────

local attributeless_fetch_url = anonymous_fetch_url

local function test_build_url_appends_escaped_attribute_query()
	assert_equal(
		remote_config.build_url("http://localhost:18081", "ws", "env", {
			{ name = "geo", value = "U S" },
			{ name = "custom_attribute_x", value = "a&b=c" },
		}),
		"http://localhost:18081/config/v1/ws/env?geo=U%20S&custom_attribute_x=a%26b%3Dc",
		"both query sides must ride the injective escaper")
	-- Absent and empty attribute lists leave the URL byte-identical to the
	-- attribute-less path — the dark posture's whole claim.
	assert_equal(
		remote_config.build_url("http://localhost:18081", "ws", "env"),
		"http://localhost:18081/config/v1/ws/env")
	assert_equal(
		remote_config.build_url("http://localhost:18081", "ws", "env", {}),
		"http://localhost:18081/config/v1/ws/env")
end

local function test_attributes_config_validation()
	reset()
	local client, err = sdk.new(config({ remote_config_attributes_enabled = 42 }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_remote_config_attributes_enabled")

	client, err = sdk.new(config({ remote_config_attributes_enabled = "yes" }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_remote_config_attributes_enabled")

	-- Without the base URL there is no fetch for attributes to ride.
	local no_base = config({ remote_config_attributes_enabled = true })
	no_base.app_url = nil
	no_base.remote_config_enabled = false
	client, err = sdk.new(no_base)
	assert_equal(client, nil)
	assert_equal(err, "remote_config_attributes_requires_app_url")
end

local function test_attributes_never_ride_while_the_opt_in_is_off()
	reset()
	next_status = 202
	next_response_body = '{"accepted":1}'
	local client = assert(sdk.new(config()))
	client:set_consent(true)
	assert_true(client:set_remote_config_attributes({ geo = "US" }))

	next_status = 200
	next_response_body = values_body({ a = 1 })
	local result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(last_request().url, attributeless_fetch_url,
		"the default-off flag must keep the fetch URL byte-identical")
end

local function test_opted_in_attributes_stay_off_the_wire_without_a_grant()
	reset()
	local client = assert(sdk.new(config({ remote_config_attributes_enabled = true })))
	assert_true(client:set_remote_config_attributes({ geo = "US" }))

	-- Unknown consent: the fetch happens (config delivery is consent-
	-- neutral) but carries zero attribute bytes.
	next_status = 200
	next_response_body = values_body({ a = 1 })
	local result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(last_request().url, anonymous_fetch_url,
		"unknown consent must fetch attribute-less")

	-- Both denied states, the forced-minor denial included.
	for _, decision in ipairs({ false, "denied_forced_minor" }) do
		next_status = 202
		next_response_body = '{"accepted":1}'
		client:set_consent(decision)
		next_status = 200
		next_response_body = values_body({ a = 1 })
		result = fetch(client)
		assert_true(result.ok, result.error)
		assert_equal(last_request().url, anonymous_fetch_url,
			"denied consent (" .. tostring(decision) .. ") must fetch attribute-less")
	end
end

local function test_opted_in_granted_fetch_carries_the_normalized_attributes()
	reset()
	next_status = 202
	next_response_body = '{"accepted":1}'
	local client = assert(sdk.new(config({ remote_config_attributes_enabled = true })))
	client:set_consent(true)
	assert_true(client:set_remote_config_attributes({
		geo = "US",
		app_version = "1.2.3",
		custom_attribute_vip = "yes",
		invented_name = "dropped",
	}))

	next_status = 200
	next_response_body = values_body({ a = 1 })
	local result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(
		last_request().url,
		attributeless_fetch_url .. "?app_version=1.2.3&custom_attribute_vip=yes&geo=US",
		"a granted opted-in fetch must carry the sorted vocabulary; out-of-vocabulary names never ride")

	-- nil clears the set: the next fetch is attribute-less again.
	assert_true(client:set_remote_config_attributes(nil))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)
	assert_equal(last_request().url, attributeless_fetch_url,
		"a cleared attribute set must leave no query behind")
end

local function test_consent_downgrade_strips_attributes_from_the_next_fetch()
	reset()
	next_status = 202
	next_response_body = '{"accepted":1}'
	local client = assert(sdk.new(config({ remote_config_attributes_enabled = true })))
	client:set_consent(true)
	assert_true(client:set_remote_config_attributes({ geo = "US" }))

	next_status = 200
	next_response_body = values_body({ a = 1 }, 7)
	next_response_headers = { etag = '"v7"' }
	fetch(client)
	assert_equal(last_request().url, attributeless_fetch_url .. "?geo=US")

	-- The downgrade is read at dispatch time: the very next fetch is
	-- identifier-free; the identified cache validator cannot ride either.
	next_status = 202
	next_response_body = '{"accepted":1}'
	next_response_headers = nil
	client:set_consent(false)
	next_status = 200
	next_response_body = values_body({ a = 2 }, 8)
	local result = fetch(client)
	assert_true(result.ok, result.error)
	assert_equal(result.from_cache, false)
	assert_equal(last_request().url, anonymous_fetch_url,
		"a consent downgrade must strip attributes from the very next fetch")
	assert_nil(last_request().headers["If-None-Match"],
		"identified validator must not ride after denial")
end

-- ── degraded runtimes ─────────────────────────────────────────────────────────

local function test_missing_transport_serves_cache_and_reports()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)

	local saved_http = http
	http = nil
	local result = nil
	local dispatched, dispatch_err = client:fetch_remote_config(function(value)
		result = value
	end)
	http = saved_http

	assert_equal(dispatched, false)
	assert_equal(dispatch_err, "http_unavailable",
		"the non-dispatch reason must also come back to the caller")
	assert_true(result.ok, "no transport degrades to the cached snapshot")
	assert_equal(result.from_cache, true)
	assert_equal(result.error, "http_unavailable")
	assert_equal(result.values.a, 1)
end

local function test_missing_json_decoder_fails_the_fetch()
	reset()
	local client = assert(sdk.new(config()))
	local saved_json = json
	json = nil
	local result = nil
	local dispatched, dispatch_err = client:fetch_remote_config(function(value)
		result = value
	end)
	json = saved_json

	assert_equal(dispatched, false)
	assert_equal(dispatch_err, "json_unavailable")
	assert_equal(result.ok, false)
	assert_equal(result.error, "json_unavailable")
end

local function test_cache_persist_failure_is_best_effort_and_diagnosed()
	reset()
	local restore = install_fake_sys_storage()
	local saved_save = sys.save
	sys.save = function()
		return false
	end

	local issues = {}
	local client = assert(sdk.new(config({
		diagnostics = function(issue)
			issues[#issues + 1] = issue
		end,
	})))
	next_status = 200
	next_response_body = values_body({ a = 1 })
	local result = fetch(client)

	sys.save = saved_save
	restore()

	assert_true(result.ok, "a failed cache write must not fail the fetch")
	assert_equal(result.values.a, 1)
	local diagnosed = false
	for _, issue in ipairs(issues) do
		if issue.scope == "remote_config" and issue.status == "cache_persist_failed" then
			diagnosed = true
		end
	end
	assert_true(diagnosed, "the lost offline copy must be surfaced through diagnostics")
end

-- ── singleton facade ──────────────────────────────────────────────────────────

local function test_facade_serves_defaults_when_not_initialized()
	reset()
	assert_equal(sdk.remote_config_string("title", "fallback"), "fallback")
	assert_equal(sdk.remote_config_number("limit", 7), 7)
	assert_equal(sdk.remote_config_boolean("enabled", true), true)
	assert_nil(sdk.remote_config_value("anything"))
	assert_nil(sdk.remote_config_values())
	assert_nil(sdk.remote_config_version())

	local result = nil
	local ok, err = sdk.fetch_remote_config(function(value)
		result = value
	end)
	assert_equal(ok, false)
	assert_equal(err, "not_initialized")
	assert_equal(result.error, "not_initialized")
end

local function test_facade_delegates_to_the_default_client()
	reset()
	assert_true(sdk.init(config()))
	next_status = 200
	next_response_body = values_body({ flag_x = true }, 2)

	local result = nil
	sdk.fetch_remote_config(function(value)
		result = value
	end)
	assert_true(result.ok, result.error)
	assert_equal(sdk.remote_config_boolean("flag_x", false), true)
	assert_equal(sdk.remote_config_version(), 2)

	next_status = 202
	next_response_body = '{"accepted":1}'
	assert_true(sdk.shutdown(1))
end

-- Every consent state still fetches configuration. Inspect the entire request,
-- including headers and body, with distinct anonymous and host user markers.
local function test_config_identity_requires_granted_consent()
	local failures = {}
	for _, state in ipairs({ "unknown", "granted", "denied", "denied_forced_minor" }) do
		local ok, err = pcall(function()
			reset()
			local client = assert(sdk.new(config({ remote_config_attributes_enabled = true })))
			assert_true(client:identify("host-user-marker"))
			if state ~= "unknown" then
				local decision = state
				if state == "granted" then decision = true end
				if state == "denied" then decision = false end
				assert_true(client:set_consent(decision))
			end
			assert_equal(client:get_consent_state(), state)
			assert_true(client:set_remote_config_attributes({ geo = "US" }))
			next_status = 200
			next_response_body = values_body({ available = true })
			assert_true(fetch(client).ok)
			local request = last_request()
			local expected = anonymous_fetch_url
			if state == "granted" then expected = expected .. "?geo=US" end
			assert_equal(request.url, expected, state .. " complete request URL")
			assert_equal(request.headers["X-ShardPilot-Anonymous-Id"],
				state == "granted" and "anon-client" or nil)
			assert_equal(request.method, "GET")
			assert_nil(request.body, state .. " config body")
			assert_equal(request.headers.Authorization, "Bearer sp_ingest_publishable_key")
			local wire = request.url .. json.encode(request.headers) .. (request.body or "")
			assert_nil(wire:find("host-user-marker", 1, true), "host user must never ride")
			if state ~= "granted" then
				assert_nil(wire:find("anon-client", 1, true), "anonymous ID must not ride")
			end
			assert_true(client:remote_config_boolean("available", false))
		end)
		if not ok then failures[#failures + 1] = state .. ": " .. tostring(err) end
	end
	assert_equal(#failures, 0, table.concat(failures, "\n"))
end

local function test_anonymous_config_cache_is_separate_across_restart_and_regrant()
	reset()
	local restore = install_fake_sys_storage()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	next_status = 200
	next_response_body = values_body({ v = 1 })
	next_response_headers = { etag = '"identified"' }
	assert_true(fetch(client).ok)
	assert_true(client:set_consent(false))
	storage.reset()
	local restarted = assert(sdk.new(config()))
	assert_equal(restarted:get_consent_state(), "denied")
	assert_nil(restarted:remote_config_values(), "denied startup must not load identified config")
	next_status = 200
	next_response_body = values_body({ v = 2 })
	next_response_headers = { etag = '"anonymous"' }
	assert_true(fetch(restarted).ok)
	assert_nil(last_request().headers["If-None-Match"], "identified validator must not ride anonymous fetch")
	local scope = remote_config.build_scope("workspace-test", "develop", "", config().app_url)
	assert_equal(storage.load_remote_config(restarted.config).scope, scope)
	storage.reset()
	local anonymous = assert(sdk.new(config()))
	assert_equal(anonymous:remote_config_number("v", 0), 2, "anonymous startup loads its own cache")
	next_status = 304
	next_response_body = nil
	next_response_headers = nil
	assert_true(fetch(anonymous).from_cache)
	assert_equal(last_request().headers["If-None-Match"], '"anonymous"')
	assert_true(anonymous:set_consent(true))
	next_status = 200
	next_response_body = values_body({ v = 3 })
	assert_true(fetch(anonymous).ok)
	assert_equal(last_request().url, anonymous_fetch_url)
	assert_equal(last_request().headers["X-ShardPilot-Anonymous-Id"], "anon-client")
	assert_nil(last_request().headers["If-None-Match"], "anonymous validator must not ride identified fetch")
	restore()
end

local function test_anonymous_response_keeps_dispatch_scope_after_grant()
	reset()
	local client = assert(sdk.new(config()))
	local pending
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body)
		pending = { url = url, callback = callback, headers = headers, body = body }
	end
	local result
	assert_true(client:fetch_remote_config(function(value) result = value end))
	http.request = saved_request
	assert_equal(pending.url, anonymous_fetch_url)
	assert_true(client:set_consent(true))
	pending.callback(nil, nil, { status = 200, response = values_body({ v = 7 }), headers = { etag = '"anonymous-late"' } })
	assert_true(result.ok)
	assert_equal(client:remote_config_number("v", 0), 7, "anonymous response must still install after grant")
	assert_equal(storage.load_remote_config(client.config).scope,
		remote_config.build_scope("workspace-test", "develop", "", config().app_url),
		"late response persists the dispatch scope")
end

-- ── Retry-After pacing ────────────────────────────────────────────────────────

local function http_date_in(seconds)
	return os.date("!%a, %d %b %Y %H:%M:%S GMT", math.floor(socket.now) + seconds)
end

local function test_retry_after_paces_the_next_fetch()
	-- Dates are built when their case runs: the clock moves between cases.
	for _, case in ipairs({ { 429, "120" }, { 429, 120 }, { 503, "60" }, { 500, 60 } }) do
		reset()
		if type(case[2]) == "number" then
			case[2] = http_date_in(case[2])
		end
		local client = assert(sdk.new(config()))
		next_status = 200
		next_response_body = values_body({ a = 1 })
		fetch(client)

		next_status = case[1]
		next_response_body = nil
		next_response_headers = { ["retry-after"] = case[2] }
		local first = fetch(client)
		assert_equal(first.error, "transient_" .. case[1])
		next_response_headers = nil

		-- Inside the window the fetch stays off the network and answers like
		-- the response that set it: the cached snapshot, flagged.
		local before = #requests
		local dispatched, code = client:fetch_remote_config()
		assert_equal(#requests, before, "a fetch inside the Retry-After window must not reach the network: " .. case[2])
		assert_equal(dispatched, false)
		assert_equal(code, "transient_" .. case[1])
		local paced = fetch(client)
		assert_true(paced.ok, "the paced fetch serves the cache")
		assert_equal(paced.from_cache, true)
		assert_equal(paced.error, "transient_" .. case[1])
		assert_equal(paced.values.a, 1)

		-- Once the window has passed, the next fetch asks the server again.
		socket.now = socket.now + 130
		next_status = 200
		next_response_body = values_body({ a = 2 })
		local after = fetch(client)
		assert_equal(#requests, before + 1, "the window ends: " .. case[2])
		assert_equal(after.values.a, 2)
	end
end

local function test_retry_after_window_keeps_its_length_on_a_clock_set_back()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "30" }
	fetch(client)
	next_status, next_response_headers = 200, nil
	next_response_body = values_body({ a = 1 })
	local before = #requests
	socket.now = socket.now - 86400
	fetch(client)
	assert_equal(#requests, before, "the window still holds")
	socket.now = socket.now + 31
	fetch(client)
	assert_equal(#requests, before + 1, "and ends when it should")
end

local function test_retry_after_window_without_cache_fails()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "30" }
	fetch(client)
	next_response_headers = nil
	local before = #requests
	local paced = fetch(client)
	assert_equal(#requests, before, "no request inside the window")
	assert_equal(paced.ok, false, "with no cache the paced fetch fails")
	assert_equal(paced.error, "transient_429")
end

local function test_retry_after_window_is_capped_at_a_day()
	reset()
	local client = assert(sdk.new(config()))
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "999999" }
	fetch(client)
	next_response_headers = nil
	local before = #requests
	socket.now = socket.now + 86390
	fetch(client)
	assert_equal(#requests, before, "still paced just under a day")
	socket.now = socket.now + 20
	fetch(client)
	assert_equal(#requests, before + 1, "a day later the fetch reaches the server")
end

local function test_absent_or_unreadable_retry_after_does_not_pace()
	for _, header in ipairs({ false, "soon", "-5", "1.5" }) do
		reset()
		local client = assert(sdk.new(config()))
		next_status = 429
		next_response_body = nil
		next_response_headers = header and { ["retry-after"] = header } or nil
		fetch(client)
		next_response_headers = nil
		local before = #requests
		fetch(client)
		assert_equal(#requests, before + 1, "no readable Retry-After, no window: " .. tostring(header))
	end
end

local function test_retry_after_window_is_per_scope()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "120" }
	fetch(client)
	next_response_headers = nil
	-- A rotated identity is another scope: the window the server set for
	-- the previous one does not pace it.
	assert_true(client:set_anonymous_id("anon-other"))
	local before = #requests
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)
	assert_equal(#requests, before + 1, "another scope is not paced")
	assert_equal(last_request().url, anonymous_fetch_url)
	assert_equal(last_request().headers["X-ShardPilot-Anonymous-Id"], "anon-other")
end

local function test_retry_after_for_a_rotated_identity_does_not_pace()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held[#held + 1] = callback
	end
	client:fetch_remote_config()
	http.request = saved_request
	-- The 429 lands after the identity rotated away: install drops it as
	-- another client's response, so it must not open a window either.
	assert_true(client:set_anonymous_id("anon-other"))
	held[1](nil, nil, { status = 429, headers = { ["retry-after"] = "120" } })
	assert_true(client:set_anonymous_id("anon-client"))
	local before = #requests
	next_status = 200
	next_response_body = values_body({ a = 1 })
	fetch(client)
	assert_equal(#requests, before + 1, "a dropped response must not pace the scope")
	assert_equal(client:remote_config_number("a", 0), 1)
end

local function test_stale_retry_after_cannot_pace_after_a_settled_answer()
	reset()
	local client = assert(sdk.new(config()))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held[#held + 1] = callback
	end
	client:fetch_remote_config()
	client:fetch_remote_config()
	http.request = saved_request
	-- The newer request settles first with fresh configuration...
	held[2](nil, nil, { status = 200, response = values_body({ a = 2 }, 2) })
	-- ...then the older one lands late with a 429. It says nothing about the
	-- server's load now, so it must not pace the next fetch.
	held[1](nil, nil, { status = 429, headers = { ["retry-after"] = "120" } })
	local before = #requests
	next_status = 304
	next_response_body = nil
	fetch(client)
	assert_equal(#requests, before + 1, "a stale 429 must not arm the window")
end

local function test_a_later_retry_after_never_shortens_the_window()
	reset()
	local client = assert(sdk.new(config()))
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held[#held + 1] = callback
	end
	client:fetch_remote_config()
	client:fetch_remote_config()
	http.request = saved_request
	held[1](nil, nil, { status = 429, headers = { ["retry-after"] = "120" } })
	held[2](nil, nil, { status = 429, headers = { ["retry-after"] = "10" } })
	socket.now = socket.now + 30
	local before = #requests
	fetch(client)
	assert_equal(#requests, before, "the longer window stands")
end


-- ── terminal answers fail closed ──────────────────────────────────────────────

local function error_envelope(code)
	return json.encode({ error = { code = code, message = "test" } })
end

local function primed_client(overrides)
	local client = assert(sdk.new(config(overrides)))
	next_status = 200
	next_response_body = values_body({ a = 1 }, 3)
	next_response_headers = { etag = '"v3"' }
	fetch(client)
	next_response_headers = nil
	assert_equal(client:remote_config_number("a", 0), 1)
	return client
end

local function test_terminal_answer_serves_host_defaults()
	for _, status in ipairs({ 401, 403, 302, 400, 404, 410, 418 }) do
		reset()
		local client = primed_client()
		next_status = status
		next_response_body = nil
		local result = fetch(client)
		assert_equal(result.ok, false)
		assert_equal(result.from_cache, false)
		assert_nil(result.values)
		assert_equal(client:remote_config_number("a", 0), 0,
			"status " .. status .. " must serve the host default")
		assert_nil(client:remote_config_value("a"))
		assert_nil(client:remote_config_values())
		assert_nil(client:remote_config_version())
		assert_true(storage.load_remote_config(client.config) ~= nil,
			"status " .. status .. " keeps the durable record for the next session")
	end
end

local function test_closed_scope_never_serves_the_cache()
	reset()
	local client = primed_client()
	next_status = 401
	next_response_body = nil
	fetch(client)
	local cases = {
		{ 503, nil, "transient_503" },
		{ 0, nil, "http_0" },
		{ 408, nil, "transient_408" },
		{ 200, "not json", "malformed_response" },
	}
	for _, case in ipairs(cases) do
		next_status = case[1]
		next_response_body = case[2]
		local result = fetch(client)
		assert_equal(result.ok, false, case[3] .. " must not serve a closed cache")
		assert_equal(result.from_cache, false)
		assert_equal(result.error, case[3])
		assert_nil(result.values)
		assert_equal(client:remote_config_number("a", 0), 0)
	end
	local saved_request = http.request
	http.request = nil
	local offline = fetch(client)
	http.request = saved_request
	assert_equal(offline.ok, false, "no transport must not serve a closed cache")
	assert_equal(offline.error, "http_unavailable")
	assert_equal(client:remote_config_number("a", 0), 0)
end

local function test_closed_scope_paced_fetch_serves_no_cache()
	reset()
	local client = primed_client()
	next_status = 403
	next_response_body = nil
	fetch(client)
	next_status = 429
	next_response_headers = { ["retry-after"] = "120" }
	local limited = fetch(client)
	next_response_headers = nil
	assert_equal(limited.ok, false)
	assert_equal(limited.error, "transient_429")
	local before = #requests
	local paced = fetch(client)
	assert_equal(#requests, before, "the window still paces a closed scope")
	assert_equal(paced.ok, false, "a paced fetch must not serve a closed cache")
	assert_equal(paced.from_cache, false)
	assert_equal(paced.error, "transient_429")
	assert_equal(client:remote_config_number("a", 0), 0)
end

local function test_successful_refetch_reopens_the_scope()
	reset()
	local client = primed_client()
	next_status = 401
	next_response_body = nil
	fetch(client)
	next_status = 304
	local revalidated = fetch(client)
	assert_equal(last_request().headers["If-None-Match"], '"v3"',
		"the kept record still revalidates")
	assert_true(revalidated.ok, revalidated.error)
	assert_equal(revalidated.from_cache, true)
	assert_equal(revalidated.values.a, 1)
	assert_equal(client:remote_config_number("a", 0), 1, "a 304 reopens the scope")
	assert_equal(client:remote_config_version(), 3)
	next_status = 503
	local stale = fetch(client)
	assert_true(stale.ok, "a reopened scope serves its cache on a transient failure")
	assert_equal(stale.from_cache, true)

	next_status = 418
	fetch(client)
	assert_equal(client:remote_config_number("a", 0), 0)
	next_status = 200
	next_response_body = values_body({ a = 2 }, 4)
	local fresh = fetch(client)
	assert_true(fresh.ok, fresh.error)
	assert_equal(client:remote_config_number("a", 0), 2, "a 200 reopens the scope")
end

local function test_next_session_preloads_the_kept_record()
	reset()
	local client = primed_client()
	next_status = 401
	next_response_body = nil
	fetch(client)
	assert_equal(client:remote_config_number("a", 0), 0)
	local next_session = assert(sdk.restart(client, config()))
	assert_equal(next_session:remote_config_number("a", 0), 1,
		"closure lasts for the session; the next one preloads the kept record")
end

local function test_closure_is_per_scope()
	reset()
	local client = assert(sdk.new(config()))
	assert_true(client:set_consent(true))
	assert_true(client:set_anonymous_id("anon-other"))
	next_status = 200
	next_response_body = values_body({ b = 1 })
	fetch(client)
	-- The original identity is closed while the other one's record is held.
	assert_true(client:set_anonymous_id("anon-client"))
	next_status = 401
	next_response_body = nil
	fetch(client)
	assert_true(client:set_anonymous_id("anon-other"))
	next_status = 503
	local other = fetch(client)
	assert_true(other.ok, "another scope is not closed")
	assert_equal(other.from_cache, true)
	assert_equal(other.values.b, 1)
end

local function test_not_published_clears_the_cache()
	reset()
	local client = primed_client()
	next_status = 404
	next_response_body = error_envelope("remote_config_not_published")
	local result = fetch(client)
	assert_equal(result.ok, false)
	assert_equal(result.error, "http_404")
	assert_equal(client:remote_config_number("a", 0), 0)
	assert_nil(storage.load_remote_config(client.config),
		"nothing is published, so the durable record is cleared")
	next_status = 503
	next_response_body = nil
	local after = fetch(client)
	assert_equal(after.ok, false)
	assert_nil(last_request().headers["If-None-Match"],
		"the in-memory record is cleared too, so nothing is revalidated")
	local next_session = assert(sdk.restart(client, config()))
	assert_equal(next_session:remote_config_number("a", 0), 0,
		"the next session starts from the host defaults")
end

local function test_not_published_needs_the_exact_code()
	local cases = {
		{ 404, error_envelope("Remote_Config_Not_Published") },
		{ 404, error_envelope("experiment_not_found") },
		{ 404, '{"error":"published remote config not found"}' },
		{ 404, json.encode({ error = { message = "remote_config_not_published" } }) },
		{ 404, '{"error":{"code":"remote_config_not_published","code":"other"}}' },
		{ 404, "remote_config_not_published" },
		{ 410, error_envelope("remote_config_not_published") },
	}
	for i, case in ipairs(cases) do
		reset()
		local client = primed_client()
		next_status = case[1]
		next_response_body = case[2]
		fetch(client)
		assert_equal(client:remote_config_number("a", 0), 0)
		assert_true(storage.load_remote_config(client.config) ~= nil,
			"case " .. i .. " is not the exact code on a 404 and keeps the record")
	end
end

local function test_stale_terminal_answer_cannot_close_or_clear()
	for _, case in ipairs({ { 401, nil }, { 404, error_envelope("remote_config_not_published") } }) do
		reset()
		local client = assert(sdk.new(config()))
		local held = {}
		local saved_request = http.request
		http.request = function(url, method, callback, headers, body, options)
			requests[#requests + 1] = { url = url, method = method, headers = headers }
			held[#held + 1] = callback
		end
		client:fetch_remote_config()
		client:fetch_remote_config()
		http.request = saved_request
		held[2](nil, nil, { status = 200, response = values_body({ a = 2 }, 2) })
		held[1](nil, nil, { status = case[1], response = case[2] })
		assert_equal(client:remote_config_number("a", 0), 2,
			"an answer older than a settled one neither closes nor clears")
		assert_true(storage.load_remote_config(client.config) ~= nil)
		next_status = 503
		next_response_body = nil
		assert_true(fetch(client).ok, "the scope is still open")
	end
end

local function test_not_published_keeps_a_fresher_sibling_record()
	reset()
	local client = primed_client()
	local held = nil
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held = callback
	end
	client:fetch_remote_config()
	http.request = saved_request
	-- Another same-app client persists a fresher record while this request
	-- is in flight; the two answers cannot be ordered from here.
	local captured = storage.load_remote_config(client.config)
	storage.save_remote_config(client.config, {
		scope = captured.scope,
		etag = '"v9"',
		body = values_body({ a = 9 }, 9),
		fetched_at_ms = captured.fetched_at_ms + 1000,
	})
	held(nil, nil, { status = 404, response = error_envelope("remote_config_not_published") })
	assert_equal(client:remote_config_number("a", 0), 0)
	local kept = storage.load_remote_config(client.config)
	assert_true(kept ~= nil, "a fresher sibling record is not cleared")
	assert_equal(kept.etag, '"v9"')
end

local function with_clear_store(scene)
	reset()
	local restore, stores = install_fake_sys_storage()
	local ok, err = pcall(scene, stores)
	restore()
	if not ok then error(err, 0) end
end

local function refuse_cache_clears()
	local save = sys.save
	local attempts = { count = 0 }
	sys.save = function(path, record)
		if path:find("remote-config", 1, true) and next(record) == nil then
			attempts.count = attempts.count + 1
			return false
		end
		return save(path, record)
	end
	return save, attempts
end

local function unpublished_fetch(client)
	next_status = 404
	next_response_body = error_envelope("remote_config_not_published")
	fetch(client)
end

local function test_failed_unpublished_clear_recovers_and_diagnoses_once()
	with_clear_store(function()
		local issues = {}
		local client = primed_client({ diagnostics = function(issue)
			issues[#issues + 1] = issue
		end })
		local save, attempts = refuse_cache_clears()
		unpublished_fetch(client)
		next_status, next_response_body = 503, nil
		fetch(client)
		assert_equal(attempts.count, 2, "every later fetch retries the owed clear")
		assert_equal(#issues, 1, "one diagnostic per pending clear")
		assert_equal(issues[1].status, "cache_clear_failed")
		assert_equal(issues[1].scope, "remote_config")
		sys.save = save
		fetch(client)
		assert_nil(storage.load_remote_config(client.config), "recovery clears the old record")
		storage.reset()
		local restarted = assert(sdk.new(config()))
		assert_equal(restarted:remote_config_number("a", 0), 0, "restart cannot revive the removed record")
	end)
end

local function test_clear_retry_precedes_pacing_and_missing_transport()
	for _, mode in ipairs({ "paced", "no_transport", "no_json" }) do
		with_clear_store(function()
			local client = primed_client()
			local save = refuse_cache_clears()
			unpublished_fetch(client)
			if mode == "paced" then
				next_status, next_response_body = 503, nil
				next_response_headers = { ["Retry-After"] = "60" }
				fetch(client)
				next_response_headers = nil
			end
			sys.save = save
			local saved_http, saved_json = http, json
			if mode == "no_transport" then http = nil end
			if mode == "no_json" then json = nil end
			local result
			client:fetch_remote_config(function(value) result = value end)
			http, json = saved_http, saved_json
			assert_true(result ~= nil)
			assert_nil(storage.load_remote_config(client.config), mode .. " still retries the clear")
		end)
	end
end

local function test_unpublished_clear_preserves_unordered_records()
	for _, mode in ipairs({ "fresher", "foreign", "equal_stamp_different_body" }) do
		with_clear_store(function()
			local client = primed_client()
			local captured = storage.load_remote_config(client.config)
			local save, attempts = refuse_cache_clears()
			unpublished_fetch(client)
			sys.save = save
			local newer = {
				scope = mode == "foreign" and "other-scope" or captured.scope,
				body = mode == "foreign" and captured.body or values_body({ a = 9 }, 9),
				etag = mode == "foreign" and captured.etag or '"v9"',
				fetched_at_ms = captured.fetched_at_ms + (mode == "fresher" and 1000 or 0),
			}
			storage.save_remote_config(client.config, newer)
			next_status, next_response_body = 503, nil
			fetch(client)
			local kept = storage.load_remote_config(client.config)
			assert_true(kept ~= nil, mode .. " record must survive")
			assert_equal(kept.body, newer.body)
			assert_equal(attempts.count, 1, "obsolete debt does not retry a clear")
		end)
	end
end

local function test_unpublished_clear_never_uses_a_read_shadow()
	with_clear_store(function(stores)
		local client = primed_client()
		local path, captured
		for key, value in pairs(stores) do
			if key:find("remote-config", 1, true) then path, captured = key, value end
		end
		assert_true(path ~= nil)
		local load, save = sys.load, sys.save
		stores[path] = {
			scope = captured.scope, body = values_body({ a = 9 }, 9), etag = '"v9"',
			fetched_at_ms = captured.fetched_at_ms + 1000,
		}
		local clears = 0
		sys.load = function(key)
			if key == path then error("synthetic read outage") end
			return load(key)
		end
		sys.save = function(key, value)
			if key == path and next(value) == nil then clears = clears + 1 end
			return save(key, value)
		end
		unpublished_fetch(client)
		assert_equal(clears, 0, "an older memory shadow cannot authorize deletion")
		sys.load = load
		next_status, next_response_body = 503, nil
		fetch(client)
		assert_equal(clears, 0, "read recovery discovers the fresher record")
		assert_equal(stores[path].etag, '"v9"')
	end)
end

local function test_successful_fetch_cancels_owed_clear()
	for _, status in ipairs({ 200, 304 }) do
		with_clear_store(function()
			local client = primed_client()
			refuse_cache_clears()
			unpublished_fetch(client)
			next_status = status
			next_response_body = status == 200 and values_body({ a = 2 }, 4) or nil
			fetch(client)
			local clear = storage.clear_remote_config
			local clears = 0
			storage.clear_remote_config = function(...) clears = clears + 1; return clear(...) end
			next_status, next_response_body = 503, nil
			fetch(client)
			storage.clear_remote_config = clear
			assert_equal(clears, 0, "authoritative recovery cancels debt")
			assert_equal(client:remote_config_number("a", 0), status == 200 and 2 or 1)
		end)
	end
end

local function test_clear_diagnostic_reentry_preserves_recovery()
	with_clear_store(function()
		local client
		local issues = 0
		client = primed_client({ diagnostics = function(issue)
			if issue.status ~= "cache_clear_failed" then return end
			issues = issues + 1
			next_status, next_response_body = 200, values_body({ a = 7 }, 7)
			fetch(client)
		end })
		refuse_cache_clears()
		unpublished_fetch(client)
		assert_equal(issues, 1, "reporting is marked before host re-entry")
		assert_equal(client:remote_config_number("a", 0), 7, "newer hook recovery wins")
		next_status, next_response_body = 503, nil
		assert_true(fetch(client).ok, "recovered scope stays open")
	end)
end

local function test_cache_persist_diagnostic_cannot_revive_closed_scope()
	with_clear_store(function()
		local client
		client = primed_client({ diagnostics = function(issue)
			if issue.status == "cache_persist_failed" then unpublished_fetch(client) end
		end })
		sys.save = function() return false end
		next_status, next_response_body = 200, values_body({ a = 2 }, 4)
		fetch(client)
		assert_equal(client:remote_config_number("a", 0), 0, "newer terminal hook answer must keep defaults")
		assert_nil(client:remote_config_version())
	end)
end

local function test_cache_persist_diagnostic_shutdown_keeps_retired_getters()
	with_clear_store(function()
		local client, closed
		client = primed_client({ diagnostics = function(issue)
			if issue.status == "cache_persist_failed" then closed = client:shutdown() end
		end })
		local save = sys.save
		sys.save = function(path, value)
			if path:find("remote-config", 1, true) then return false end
			return save(path, value)
		end
		next_status, next_response_body = 200, values_body({ a = 2 }, 4)
		local callbacks = 0
		client:fetch_remote_config(function() callbacks = callbacks + 1 end)
		assert_equal(closed, true, "the diagnostic completed shutdown")
		assert_equal(client:remote_config_number("a", 0), 1, "shutdown freezes the retired getter snapshot")
		assert_equal(client:remote_config_version(), 3)
		assert_equal(callbacks, 0, "the fetch callback stays cancelled")
	end)
end

local function test_failed_overwrite_clear_recovers_without_rolling_back()
	with_clear_store(function()
		local client = primed_client()
		local save = sys.save
		sys.save = function(path, value)
			if path:find("remote-config", 1, true) then return false end
			return save(path, value)
		end
		next_status, next_response_body = 200, values_body({ a = 2 }, 4)
		fetch(client)
		sys.save = save
		next_status, next_response_body = 503, nil
		fetch(client)
		assert_equal(client:remote_config_number("a", 0), 2, "fresh memory remains usable")
		assert_nil(storage.load_remote_config(client.config), "owed overwrite cleanup removes the old durable body")
	end)
end

local function test_failed_overwrite_never_clears_a_read_shadow()
	with_clear_store(function(stores)
		local client = primed_client()
		local path, captured
		for key, value in pairs(stores) do
			if key:find("remote-config", 1, true) then path, captured = key, value end
		end
		stores[path] = {
			scope = captured.scope, body = values_body({ a = 9 }, 9), etag = '"v9"',
			fetched_at_ms = captured.fetched_at_ms + 1000,
		}
		local save, load = sys.save, sys.load
		sys.load = function(key)
			if key == path then error("synthetic read outage") end
			return load(key)
		end
		sys.save = function(key, value)
			if key == path and next(value) ~= nil then return false end
			return save(key, value)
		end
		next_status, next_response_body = 200, values_body({ a = 2 }, 4)
		fetch(client)
		assert_equal(stores[path].etag, '"v9"', "read shadow cannot authorize failed-overwrite cleanup")
	end)
end

local function test_open_scope_cached_fetch_restores_cleared_getters()
	with_clear_store(function()
		local client = primed_client()
		assert_true(client:set_consent(true))
		next_status, next_response_body = 401, nil
		fetch(client)
		assert_equal(client:remote_config_number("a", 0), 0)
		assert_true(client:set_consent(false))
		next_status, next_response_body = 503, nil
		local result = fetch(client)
		assert_true(result.ok and result.from_cache, "anonymous scope remains open")
		assert_equal(result.values.a, 1)
		assert_equal(client:remote_config_number("a", 0), 1, "getters match the cached fetch's values")
	end)
end

local tests = {
	test_open_scope_cached_fetch_restores_cleared_getters,
	test_failed_overwrite_clear_recovers_without_rolling_back,
	test_failed_overwrite_never_clears_a_read_shadow,
	test_cache_persist_diagnostic_cannot_revive_closed_scope,
	test_cache_persist_diagnostic_shutdown_keeps_retired_getters,
	test_failed_unpublished_clear_recovers_and_diagnoses_once,
	test_clear_retry_precedes_pacing_and_missing_transport,
	test_unpublished_clear_preserves_unordered_records,
	test_unpublished_clear_never_uses_a_read_shadow,
	test_successful_fetch_cancels_owed_clear,
	test_clear_diagnostic_reentry_preserves_recovery,
	test_config_identity_requires_granted_consent,
	test_anonymous_config_cache_is_separate_across_restart_and_regrant,
	test_anonymous_response_keeps_dispatch_scope_after_grant,
	test_build_url_joins_and_escapes_segments,
	test_build_scope_keeps_distinct_tuples_distinct,
	test_config_validation,
	test_mode_b_with_remote_config_splits_credentials,
	test_fresh_fetch_serves_values_and_writes_cache,
	test_revalidation_304_serves_cached_snapshot,
	test_transient_failure_serves_cache_with_error,
	test_transient_failure_without_cache_fails,
	test_timeout_408_is_transient,
	test_unauthorized_fails_closed_and_never_serves_cache,
	test_malformed_response_serves_cache_or_fails,
	test_permanent_http_error_fails_without_serving_cache,
	test_out_of_order_responses_do_not_install_stale_config,
	test_fail_closed_fences_older_inflight_success,
	test_identity_rotation_drops_inflight_response,
	test_transient_cache_hit_does_not_fence_inflight_fresh,
	test_malformed_wrapped_values_member_is_rejected,
	test_null_values_member_is_malformed,
	test_stale_scope_response_does_not_fence_current_scope,
	test_304_revalidation_fences_older_inflight_response,
	test_scope_fence_survives_rotation_cycle,
	test_newer_durable_record_from_sibling_client_is_preferred,
	test_intermediate_scope_outcome_does_not_fence_original_scope,
	test_cache_discovered_at_fetch_time_is_adopted,
	test_304_revalidation_renews_the_records_freshness,
	test_delayed_304_does_not_restamp_over_a_newer_body,
	test_failed_304_restamp_keeps_the_same_body_durable,
	test_failed_304_restamp_clears_a_lingering_stale_body,
	test_backward_clock_jump_cannot_rank_fresh_config_below_stale,
	test_failed_write_tombstone_spares_a_fresher_sibling_record,
	test_empty_array_values_member_is_malformed,
	test_fetch_after_shutdown_is_rejected,
	test_callback_mutation_cannot_corrupt_the_snapshot,
	function() test_values_wrapper_required("cold") end,
	function() test_values_wrapper_required("warm") end,
	function() test_values_wrapper_required("restore") end,
	test_wrapped_version_key_is_configuration_and_metadata_stays_separate,
	test_cache_from_another_scope_is_a_miss_and_gets_overwritten,
	test_transient_failure_never_serves_another_scopes_cache,
	test_restart_serves_last_known_good_and_offline_fetch_uses_it,
	test_corrupt_cache_record_reads_as_a_miss,
	test_failed_cache_write_keeps_the_freshest_fallback,
	test_unpersistable_fresh_config_clears_stale_durable_record,
	test_anonymous_id_rotation_moves_the_scope,
	test_typed_getters_serve_defaults_on_miss_and_type_mismatch,
	test_getters_without_remote_config_serve_defaults,
	test_denied_consent_does_not_gate_the_fetch,
	test_build_url_appends_escaped_attribute_query,
	test_attributes_config_validation,
	test_attributes_never_ride_while_the_opt_in_is_off,
	test_opted_in_attributes_stay_off_the_wire_without_a_grant,
	test_opted_in_granted_fetch_carries_the_normalized_attributes,
	test_consent_downgrade_strips_attributes_from_the_next_fetch,
	test_missing_transport_serves_cache_and_reports,
	test_missing_json_decoder_fails_the_fetch,
	test_cache_persist_failure_is_best_effort_and_diagnosed,
	test_facade_serves_defaults_when_not_initialized,
	test_facade_delegates_to_the_default_client,
	test_retry_after_paces_the_next_fetch,
	test_retry_after_window_keeps_its_length_on_a_clock_set_back,
	test_retry_after_window_without_cache_fails,
	test_retry_after_window_is_capped_at_a_day,
	test_absent_or_unreadable_retry_after_does_not_pace,
	test_retry_after_window_is_per_scope,
	test_retry_after_for_a_rotated_identity_does_not_pace,
	test_stale_retry_after_cannot_pace_after_a_settled_answer,
	test_a_later_retry_after_never_shortens_the_window,
	test_terminal_answer_serves_host_defaults,
	test_closed_scope_never_serves_the_cache,
	test_closed_scope_paced_fetch_serves_no_cache,
	test_successful_refetch_reopens_the_scope,
	test_next_session_preloads_the_kept_record,
	test_closure_is_per_scope,
	test_not_published_clears_the_cache,
	test_not_published_needs_the_exact_code,
	test_stale_terminal_answer_cannot_close_or_clear,
	test_not_published_keeps_a_fresher_sibling_record,
}

for _, test in ipairs(tests) do
	test()
	require("test.inspect_client").finish_all()
end

print("shardpilot defold remote-config tests passed")

-- Retired clients must not apply a response over a replacement's durable cache.
;(function()
	local public = require("test.inspect_client").wrap(require "shardpilot.sdk", true)
	local passed, failed = 0, 0
	for _, with_callback in ipairs({ true, false }) do
		for _, status in ipairs({ 200, 401 }) do
			reset()
			local restore = install_fake_sys_storage()
			local request = http.request
			local ok, err = pcall(function()
				next_response_body = values_body({ a = 1 })
				local old = assert(public.new(config()))
				fetch(old)
				local held, callbacks = nil, 0
				http.request = function(_, _, callback) held = callback end
				assert_true(old:fetch_remote_config(with_callback and function()
					callbacks = callbacks + 1
				end or nil))
				local closed
				assert_true(old:shutdown(10, function(done) closed = done end))
				assert_equal(closed, true, "shutdown completes without waiting for the fetch")
				http.request = request
				next_response_body = values_body({ a = 2 })
				local replacement = assert(public.new(config()))
				fetch(replacement)
				local body = assert(storage.load_remote_config(private_config())).body
				held(nil, nil, { status = status, response = values_body({ a = 9 }) })
				assert_equal(callbacks, 0, "the retired fetch callback is cancelled")
				assert_equal(storage.load_remote_config(private_config()).body, body,
					"the replacement's durable cache survives the late response")
				assert_equal(old:remote_config_number("a", 0), 1, "the retired snapshot is unchanged")
				assert_equal(replacement:remote_config_number("a", 0), 2)
			end)
			http.request = request
			restore()
			storage.reset()
			if ok then passed = passed + 1 else failed = failed + 1 end
			print("remote-config shutdown " .. tostring(status) .. " callback=" .. tostring(with_callback)
				.. ": " .. (ok and "PASS" or "FAIL " .. tostring(err)))
		end
	end
	assert_equal(failed, 0, "remote-config shutdown scenes")
end)()

-- Header identity uses the public facade; the final case probes the component boundary.
;(function()
	local public = require("test.inspect_client").wrap(require "shardpilot.sdk", true)
	local passed, failed = 0, 0
	local bad = {}
	for byte = 0, 31 do bad[#bad + 1] = "before" .. string.char(byte) .. "after" end
	bad[#bad + 1] = "before" .. string.char(127) .. "after"
	for _, value in ipairs({ " leading", "trailing ", "\tleading", "trailing\t" }) do
		bad[#bad + 1] = value
	end
	local function scene(name, run)
		reset()
		local restore = install_fake_sys_storage()
		local ok, err = pcall(run)
		restore(); storage.reset()
		if ok then passed = passed + 1 else failed = failed + 1 end
		print("config header " .. name .. ": " .. (ok and "PASS" or "FAIL: " .. tostring(err)))
	end
	local function endpoint(raw)
		return raw.app_url .. "/config/v1/" .. raw.workspace_key .. "/" .. raw.environment_key
	end
	for _, state in ipairs({ "unknown", "granted", "denied", "denied_forced_minor" }) do
		scene("public wire " .. state, function()
			local raw = config({ remote_config_attributes_enabled = true })
			local client = assert(public.new(raw))
			if state ~= "unknown" then
				assert_true(client:set_consent(state == "granted" and true
					or state == "denied_forced_minor" and state or false))
			end
			assert_true(client:set_remote_config_attributes({ custom_attribute_band = "blue+band" }))
			requests = {}; next_response_body = values_body({ enabled = true })
			assert_true(fetch(client).ok)
			assert_equal(#requests, 1)
			local request = last_request()
			local query = state == "granted" and "?custom_attribute_band=blue%2Bband" or ""
			assert_equal(request.url, endpoint(raw) .. query, "two literal key segments")
			assert_equal(request.headers["X-ShardPilot-Anonymous-Id"],
				state == "granted" and client:get_anonymous_id() or nil, "consent-scoped identity header")
			assert_equal(request.headers["Authorization"], "Bearer " .. raw.publishable_key)
			assert_equal(request.method, "GET"); assert_nil(request.body)
		end)
	end
	scene("setter rejects unsafe bytes before effects", function()
		local client = assert(public.new(config()))
		local original = client:get_anonymous_id()
		local writes, save = 0, sys.save
		sys.save = function(...) writes = writes + 1; return save(...) end
		for index, value in ipairs(bad) do
			local ok, err = client:set_anonymous_id(value)
			assert_equal(ok, false, "unsafe setter value " .. index)
			assert_equal(err, "invalid_anonymous_id")
			assert_equal(client:get_anonymous_id(), original)
			assert_equal(client:get_consent_state(), "unknown")
		end
		assert_equal(writes, 0); assert_equal(#requests, 0)
	end)
	for _, api in ipairs({ "new", "init" }) do
		scene(api .. " rejects unsafe configured identity before effects", function()
			local reads, writes, load, save = 0, 0, sys.load, sys.save
			sys.load = function(...) reads = reads + 1; return load(...) end
			sys.save = function(...) writes = writes + 1; return save(...) end
			for index, value in ipairs(bad) do
				local module = dofile("shardpilot/sdk.lua")
				local result, err = module[api](config({ anonymous_id = value }))
				if api == "new" then assert_nil(result, "unsafe constructor value " .. index)
				else assert_equal(result, false, "unsafe singleton value " .. index) end
				assert_equal(err, "invalid_anonymous_id")
			end
			assert_equal(reads, 0); assert_equal(writes, 0); assert_equal(#requests, 0)
		end)
	end
	scene("safe header identities remain literal", function()
		local raw = config()
		local client = assert(public.new(raw))
		for _, value in ipairs({ "safe+identity", "two words", "percent%2Fvalue" }) do
			assert_true(client:set_anonymous_id(value)); assert_true(client:set_consent(true))
			requests = {}; next_response_body = values_body({ enabled = true })
			assert_true(fetch(client).ok)
			assert_equal(last_request().url, endpoint(raw))
			assert_equal(last_request().headers["X-ShardPilot-Anonymous-Id"], value)
			assert_equal(client:get_anonymous_id(), value)
		end
	end)
	scene("same URL keeps identity and consent cache scopes separate", function()
		local raw = config()
		local client = assert(public.new(raw)); assert_true(client:set_consent(true))
		requests = {}; next_response_body = values_body({ personalized = true })
		next_response_headers = { ETag = '"identity-a"' }
		assert_true(fetch(client).ok)
		assert_equal(last_request().headers["X-ShardPilot-Anonymous-Id"], client:get_anonymous_id())
		assert_true(client:set_anonymous_id("other-identity")); assert_true(client:set_consent(true))
		requests = {}; next_status = 500; next_response_body = "{}"; next_response_headers = nil
		local result = fetch(client)
		assert_equal(result.from_cache, false, "another identity cannot read the first cache")
		assert_equal(last_request().url, endpoint(raw))
		assert_equal(last_request().headers["X-ShardPilot-Anonymous-Id"], "other-identity")
		assert_nil(last_request().headers["If-None-Match"])
		assert_true(client:set_consent(false))
		requests = {}; next_status = 500
		result = fetch(client)
		assert_equal(result.from_cache, false, "identifier-free fetch cannot read the identified cache")
		assert_equal(last_request().url, endpoint(raw))
		assert_nil(last_request().headers["X-ShardPilot-Anonymous-Id"])
		assert_nil(last_request().headers["If-None-Match"])
	end)
	-- Fault injection at the internal consumer boundary independently tests its defense.
	scene("header builder rejects unsafe identity", function()
		for index, value in ipairs(bad) do
			requests = {}
			local component = remote_config.new(private_config(), function() return value end,
				function() return "granted" end)
			local result, calls = nil, 0
			local ok, err = component:fetch(function(out) result = out; calls = calls + 1 end)
			assert_equal(ok, false, "unsafe builder identity " .. index)
			assert_equal(err, "invalid_anonymous_id")
			assert_equal(calls, 1); assert_equal(result.error, err)
			assert_equal(result.from_cache, false); assert_equal(#requests, 0)
		end
	end)
	print("config header total: " .. passed .. " pass, " .. failed .. " fail")
	assert_equal(failed, 0, "config header contract scenes")
end)()
