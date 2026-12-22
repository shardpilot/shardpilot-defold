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

local extra_tests = {}
local requests = {}
-- Scripted answer for ASSIGNMENT requests; the consent and events:batch
-- routes answer their happy-path defaults so consent receipts and fact
-- batches never interfere with the assignment scripting. A test may install
-- a `responder` for per-request scripting (held callbacks, sequences).
local next_status = 200
local next_response_body = nil
local next_response_headers = nil
local responder = nil

http = {
	request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		if url:find("/runtime/experiments/assignment", 1, true) then
			local done = callback
			callback = function(first, second, response)
				local ok, assignment = pcall(json.decode, response and response.response or "")
				if ok and assignment and assignment.assigned then
					extra_tests.fixture_fact_keys = extra_tests.fixture_fact_keys or {}
					local key = assignment.experiment_key or url:match("[?&]experiment_key=([^&]+)")
					local subject = url:match("[?&]subject_key=([^&]+)") or ""
					if key and type(assignment.version) == "number" then
						extra_tests.fixture_fact_keys[key .. ":" .. string.format("%.0f", assignment.version) .. ":" .. subject] = assignment.subject_fact_key
					end
				end
				done(first, second, response)
			end
		end
		if responder then
			local handled = responder(url, method, callback)
			if handled then
				return
			end
		end
		if url:find("/experiments/exposures", 1, true) or url:find("/experiments/outcomes", 1, true) then
			callback(nil, nil, { status = 200, response = extra_tests.sealed_answer(body) })
			return
		end
		if url:find("/v1/consent", 1, true) then
			callback(nil, nil, { status = 200, response = "{}" })
			return
		end
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 202, response = '{"accepted":1}' })
			return
		end
		local response = { status = next_status, response = next_response_body }
		if next_response_headers then
			response.headers = next_response_headers
		end
		callback(nil, nil, response)
	end,
}

-- The same minimal JSON encoder/decoder the other harnesses use. Real Defold
-- ships json.encode/json.decode; the SDK uses them only when present.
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
		pos = pos + 1
		local parts = {}
		while pos <= #text do
			local ch = string.sub(text, pos, pos)
			if ch == '"' then
				pos = pos + 1
				return table.concat(parts)
			elseif ch == "\\" then
				local esc = string.sub(text, pos + 1, pos + 1)
				if esc == "u" then
					-- Real Defold's decoder resolves \uXXXX escapes per the
					-- JSON grammar; the ASCII range is all the tests need
					-- (escaped-key spellings of scanned field names).
					parts[#parts + 1] = string.char(
						tonumber(string.sub(text, pos + 2, pos + 5), 16))
					pos = pos + 6
				else
					local map = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" }
					parts[#parts + 1] = map[esc] or esc
					pos = pos + 2
				end
			else
				parts[#parts + 1] = ch
				pos = pos + 1
			end
		end
		error("unterminated string")
	end

	local function parse_object()
		pos = pos + 1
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
			pos = pos + 1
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
		pos = pos + 1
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
local experiments = require "shardpilot.experiments"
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

local function assert_match(value, pattern, message)
	if type(value) ~= "string" or not value:match(pattern) then
		error((message or "pattern not matched") .. ": " .. tostring(pattern) .. " against " .. tostring(value), 2)
	end
end

local function reset()
	extra_tests.fixture_fact_keys = {}
	requests = {}
	next_status = 200
	next_response_body = nil
	next_response_headers = nil
	responder = nil
	storage.reset()
end

-- Advance the mock clock by whole seconds (each gettime() call additionally
-- self-advances 0.1 s; tests use generous margins around that drift).
local function advance_seconds(seconds)
	socket.now = socket.now + seconds
end

-- A fake sys persistence layer (mirrors shardpilot/storage.lua's contract) so
-- restart-shaped tests exercise the real durable path, not just the memory
-- fallback. Returns (restore, stores, state); `state.fail_save(path, record)`
-- may be set to make selected writes fail (durability-failure tests).
local function install_fake_sys_storage()
	local stores = {}
	local state = {}
	local saved_get = sys.get_save_file
	local saved_save = sys.save
	local saved_load = sys.load
	sys.get_save_file = function(application_id, file_name)
		return application_id .. "/" .. file_name
	end
	sys.save = function(path, record)
		if state.fail_save and state.fail_save(path, record) then
			return false
		end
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
	end, stores, state
end

-- A predicate for state.fail_save that fails only the experiments-cache
-- writes (the identity record keeps persisting, so sibling clients share
-- one subject id).
local function fail_experiment_saves(path)
	return path:sub(-#"-experiments") == "-experiments"
end

-- Token-shaped fixture values are built from obviously synthetic constant
-- repeats — never realistic identifier bodies.
local fixture_assignment_key = "asgn_" .. string.rep("a", 32)
local fixture_subject_fact_key = "sfk1_" .. string.rep("b", 64)

-- The default config: Mode A with remote config AND experiments enabled.
-- The flush cadence is parked far away so queued facts stay inspectable and
-- update()-driven ticks never flush mid-test.
-- Direct storage fixtures keep private scope names via the second argument.
local function config(overrides, private_scope)
	local out = {
		ingest_url = "http://localhost:8080",
		app_url = "http://localhost:18081", remote_config_enabled = true,
		workspace_id = "workspace-test",
		app_id = "app-test",
		environment_id = "develop",
		anonymous_id = "anon-client",
		publishable_key = "sp_ingest_publishable_key",
		experiments_enabled = true,
		batch_size = 100,
		flush_interval_seconds = 3600,
		http_timeout_seconds = 2,
	}
	if not private_scope then
		out.workspace_key, out.app_key, out.environment_key = out.workspace_id, out.app_id, out.environment_id
		out.workspace_id, out.app_id, out.environment_id = nil, nil, nil
	end
	for key, value in pairs(overrides or {}) do
		out[key] = value
	end
	return out
end

local storage_scope = { workspace_id = "workspace-test", app_id = "app-test" }

local function seed_granted_consent()
	storage.save(storage_scope, { consent_analytics = "granted" })
end

local function granted_client(overrides)
	seed_granted_consent()
	return assert(sdk.new(config(overrides)))
end

local function assignment_body(overrides)
	local out = {
		app_key = "app-test",
		environment_key = "develop",
		experiment_key = "exp-checkout",
		version = 3,
		served_revision = 7, served_kill_gate = false, served_at = "1970-01-01T00:16:40Z",
		assigned = true,
		assignment_key = fixture_assignment_key,
		variant_key = "treatment",
		variant_payload = { color = "blue", limit = 5 },
		subject_fact_key = fixture_subject_fact_key,
		boundary = {
			assignment_unit = "client_id",
			subject_key_kind = "client_id_pseudonymous",
			production_rollout = "flag_gated_dark",
		},
	}
	for key, value in pairs(overrides or {}) do
		out[key] = value
	end
	return json.encode(out)
end

-- Model another process writing the SDK's real record shape through storage.
function extra_tests.external_assignment(client, key, overrides)
	local cfg = client.config
	local subject = client.experiments:current_subject_id()
	local scope = client.experiments:scope_for(subject)
	local _, outcome = experiments.apply(nil, { status = 200,
		response = assignment_body(overrides) }, require("shardpilot.clock").unix_ms(),
		key, cfg.app_id, cfg.environment_id)
	local entry = assert(outcome.new_entry)
	entry.subject_key, entry.attributes = subject, {}
	local record = storage.load_experiments(cfg)
	if not record or record.scope ~= scope then record = { scope = scope, entries = {} } end
	record.entries[key] = entry
	assert_true(storage.save_experiments(cfg, record))
end

-- Stamp retained payload fixtures without re-encoding their tested JSON tokens.
function extra_tests.served_body(body)
	local opening = body:find("{", 1, true)
	assert(opening and body:sub(1, opening - 1):match("^%s*$"))
	local tail = body:sub(opening + 1)
	local comma = tail:match("^%s*}") and "" or ","
	return body:sub(1, opening)
		.. '"served_revision":7,"served_kill_gate":false,"served_at":"1970-01-01T00:16:40Z"'
		.. comma .. tail
end

local function not_assigned_body(reason)
	local out = {
		version = 3,
		served_revision = 7, served_kill_gate = false, served_at = "1970-01-01T00:16:40Z",
		assigned = false,
		boundary = { assignment_unit = "client_id" },
	}
	out.reason = reason
	return json.encode(out)
end

local function is_assignment_request(request)
	return request.url:find("/api/cp/v1/runtime/experiments/assignment", 1, true) ~= nil
end

local function assignment_requests()
	local out = {}
	for i = 1, #requests do
		if is_assignment_request(requests[i]) then
			out[#out + 1] = requests[i]
		end
	end
	return out
end

local function last_assignment_request()
	local list = assignment_requests()
	return list[#list]
end

local function decode_component(value)
	return (value:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end))
end

-- The url's query as a name → value map plus the ordered name list.
local function query_params(url)
	local out = {}
	local order = {}
	local query = url:match("%?(.*)$") or ""
	for name, value in query:gmatch("([^=&]+)=([^&]*)") do
		local decoded = decode_component(name)
		out[decoded] = decode_component(value)
		order[#order + 1] = decoded
	end
	return out, order
end

-- Drive one fetch to completion (the http stub answers synchronously) and
-- return the result the callback received.
local function fetch(client, experiment_key, attributes)
	local result = nil
	client:fetch_experiment_assignment(experiment_key, attributes, function(value)
		result = value
	end)
	assert_true(result ~= nil, "the fetch callback must have been invoked")
	return result
end

function extra_tests.apply(client, key)
	local variant, err = client:apply_experiment_variant(key)
	if client.experiments then client.experiments:sweep_owed(true) end
	return variant, err
end

function extra_tests.fetch_apply(client, key, attributes)
	local result = fetch(client, key, attributes)
	if result.ok and result.assigned then extra_tests.apply(client, key) end
	return result
end

function extra_tests.outcome(client, key, name, value)
	local ok, err = client:track_outcome(key, name, value)
	if client.experiments then client.experiments:sweep_owed(true) end
	return ok, err
end

local function queued_events(client, event_name)
	local out = {}
	for i = 1, #client.queue.items do
		local event = client.queue.items[i]
		if event_name == nil or event.event_name == event_name then
			out[#out + 1] = event
		end
	end
	return out
end

local subject_grammar = "^spcid_[%w_%-]+$"

-- ── configuration and the dark flag ───────────────────────────────────────────

local function test_config_validation()
	reset()
	local client, err = sdk.new(config({ experiments_enabled = 42 }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_experiments_enabled")

	client, err = sdk.new(config({ experiments_enabled = "yes" }))
	assert_equal(client, nil)
	assert_equal(err, "invalid_experiments_enabled")

	-- The assignment endpoint lives on the host the
	-- remote-config base names, so the flag requires that base URL.
	local no_base = config()
	no_base.app_url = nil
	no_base.remote_config_enabled = false
	client, err = sdk.new(no_base)
	assert_equal(client, nil)
	assert_equal(err, "experiments_requires_app_url")

	-- Default off: the consumer is not constructed.
	local off = config()
	off.experiments_enabled = nil
	client = assert(sdk.new(off))
	assert_nil(client.experiments, "the consumer must not exist while the flag is off")

	client = assert(sdk.restart(client, config()))
	assert_true(client.experiments ~= nil, "the consumer must exist when the flag is on")
end

local function test_flag_off_zero_paths()
	reset()
	local restore, stores = install_fake_sys_storage()
	seed_granted_consent()
	local off = config()
	off.experiments_enabled = nil
	local client = assert(sdk.new(off))

	local result = nil
	local ok, err = client:fetch_experiment_assignment("exp-checkout", nil, function(value)
		result = value
	end)
	assert_equal(ok, false)
	assert_equal(err, "experiments_not_configured")
	assert_equal(result.error, "experiments_not_configured")
	assert_nil(client:experiment_variant("exp-checkout"))
	assert_nil(client:experiment_payload("exp-checkout"))
	ok, err = client:track_exposure("exp-checkout")
	assert_equal(err, "experiments_not_configured")
	ok, err = extra_tests.outcome(client, "exp-checkout", "score", 1)
	assert_equal(err, "experiments_not_configured")
	client:update(0.016)
	client:update(0.016)

	assert_equal(#assignment_requests(), 0, "the dark flag must produce zero assignment requests")
	for path in pairs(stores) do
		assert_nil(path:match("%-experiments$"), "the dark flag must create no experiments persistence")
	end
	local identity = storage.load(storage_scope)
	assert_nil(identity.experiments_client_id, "the dark flag must not mint a subject id")
	restore()
end

-- ── fetch happy path ──────────────────────────────────────────────────────────

local function test_fetch_happy_path_and_boundary_passthrough()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()

	local result = fetch(client, "exp-checkout")

	assert_true(result.ok, result.error)
	assert_equal(result.assigned, true)
	assert_equal(result.from_cache, false)
	assert_equal(result.variant_key, "treatment")
	assert_equal(result.variant_payload.color, "blue")
	assert_equal(result.variant_payload.limit, 5)
	assert_equal(result.version, 3)
	-- Boundary passthrough: served for host introspection; only
	-- assignment_unit is contract-relevant to the SDK itself.
	assert_equal(result.boundary.assignment_unit, "client_id")
	assert_equal(result.boundary.production_rollout, "flag_gated_dark")

	local request = last_assignment_request()
	assert_equal(request.method, "GET")
	assert_match(request.url,
		"^http://localhost:18081/api/cp/v1/runtime/experiments/assignment%?")
	assert_equal(request.headers["Authorization"], "Bearer sp_ingest_publishable_key",
		"the assignment fetch authenticates with the publishable key")
	assert_equal(request.headers["X-ShardPilot-SDK"], "defold/" .. require("shardpilot.version").VERSION,
		"the assignment fetch names this SDK")
	assert_nil(request.headers["X-ShardPilot-Schema-Revision"],
		"the assignment fetch must not carry the schema-revision header")
	assert_nil(request.body, "an assignment fetch carries no request body")
	assert_equal(request.options.timeout, 2)

	local params = query_params(request.url)
	assert_equal(params.app_key, "app-test")
	assert_equal(params.environment_key, "develop")
	assert_equal(params.experiment_key, "exp-checkout")
	assert_match(params.subject_key, subject_grammar,
		"the subject key must be an SDK-minted spcid id")
	assert_equal(#params.subject_key, 38, "spcid_ + 32 hex body")

	-- Getters serve the cached assignment; payload copies are defensive.
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
	local payload = client:experiment_payload("exp-checkout")
	payload.color = "mutated"
	assert_equal(client:experiment_payload("exp-checkout").color, "blue",
		"a served payload copy must not corrupt the cached entry")

	-- The durable record was written for this exact scope.
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil, "the fetch must persist a cache record")
	assert_true(record.entries["exp-checkout"] ~= nil)
	assert_equal(record.entries["exp-checkout"].variant_key, "treatment")
	assert_equal(record.scope, experiments.build_scope(
		"workspace-test", "develop", params.subject_key,
		"http://localhost:18081", "sp_ingest_publishable_key"))
end

local function test_optional_attributes_argument_shift()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	local result = nil
	client:fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	assert_true(result ~= nil and result.ok, "the (key, callback) shape must work")
end

-- ── the SDK-managed subject id ────────────────────────────────────────────────

local function test_no_host_override_path_for_subject_id()
	reset()
	seed_granted_consent()
	local injected = "spcid_" .. string.rep("c", 32)
	-- A host-supplied subject id is outside the configuration contract.
	-- Refuse the unsupported key before any assignment request is possible.
	local invalid, err = sdk.new(config({ experiments_client_id = injected }))
	assert_equal(invalid, nil)
	assert_equal(err, "unknown_config_key")
	assert_equal(#requests, 0)
	local client = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local params = query_params(last_assignment_request().url)
	assert_true(params.subject_key ~= injected,
		"a host-supplied subject id must never reach the wire")
	assert_true(client.experiments_client_id ~= injected,
		"a host-supplied subject id must never be adopted")
end

local function test_subject_id_persists_and_reloads()
	reset()
	local restore = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	fetch(first, "exp-checkout")
	local minted = query_params(last_assignment_request().url).subject_key
	assert_match(minted, subject_grammar)
	assert_equal(storage.load(storage_scope).experiments_client_id, minted,
		"the minted subject id must persist in the identity record")

	-- A later launch reuses the persisted id verbatim (stickiness).
	local second = assert(sdk.restart(first, config()))
	fetch(second, "exp-checkout")
	assert_equal(query_params(last_assignment_request().url).subject_key, minted,
		"a relaunch must reuse the persisted subject id")
	restore()
end

local function test_no_mint_before_granted_consent()
	reset()
	local client = assert(sdk.new(config()))
	assert_equal(client.consent_state, "unknown")
	local before = #requests
	local ok, err = client:fetch_experiment_assignment("exp-checkout", function() end)
	assert_equal(ok, false)
	assert_equal(err, "consent_unknown")
	assert_equal(#requests, before, "an undecided session must produce no request")
	assert_nil(client.experiments_client_id,
		"no subject id is minted while consent is not granted")
end

local function test_corrupt_subject_id_reminted_on_load()
	reset()
	local restore = install_fake_sys_storage()
	storage.save(storage_scope, {
		consent_analytics = "granted",
		experiments_client_id = "not a subject id!",
	})
	local client = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local minted = query_params(last_assignment_request().url).subject_key
	assert_match(minted, subject_grammar)
	assert_true(minted ~= "not a subject id!",
		"a non-conforming stored id must be replaced, never sent")
	assert_equal(storage.load(storage_scope).experiments_client_id, minted)
	restore()
end

local function test_identity_rewrite_carries_subject_id_forward()
	reset()
	local restore = install_fake_sys_storage()
	local kept = "spcid_" .. string.rep("d", 32)
	storage.save(storage_scope, {
		consent_analytics = "granted",
		experiments_client_id = kept,
	})
	-- The flag is OFF here: the consumer never runs, but an identity-record
	-- rewrite (config anonymous_id differs from the stored record) must not
	-- drop the previously minted id — dropping would re-bucket the subject
	-- on a later re-enable.
	local off = config()
	off.experiments_enabled = nil
	assert(sdk.new(off))
	assert_equal(storage.load(storage_scope).experiments_client_id, kept,
		"an identity rewrite must carry the subject id forward")
	restore()
end

local function test_grammar_400_reminted_once()
	reset()
	local client = granted_client()
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body() })
		end
		return true
	end

	local result = fetch(client, "exp-checkout")
	assert_true(result.ok, result.error)
	assert_equal(result.assigned, true)
	local sent = assignment_requests()
	assert_equal(#sent, 2, "the grammar reject must re-mint once and retry")
	local first_subject = query_params(sent[1].url).subject_key
	local second_subject = query_params(sent[2].url).subject_key
	assert_match(second_subject, subject_grammar)
	assert_true(first_subject ~= second_subject,
		"the retry must carry a freshly minted subject id")

	-- A second grammar reject with a fresh mint is a bug, never a loop.
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		callback(nil, nil, { status = 400, response = grammar_reject })
		return true
	end
	local before = #assignment_requests()
	result = fetch(client, "exp-checkout")
	assert_equal(result.error, "bad_request")
	assert_equal(#assignment_requests(), before + 1,
		"a repeated grammar reject must not retry again")
end

-- ── not-assigned shapes ───────────────────────────────────────────────────────

local function test_three_not_assigned_shapes_drop_cache()
	reset()
	local shapes = {
		{ nil, "the legacy reason-absent traffic-gate miss" },
		{ "targeting_unmatched", "targeting_unmatched" },
		{ "kill_switch", "kill_switch" },
	}
	for _, shape in ipairs(shapes) do
		reset()
		local client = granted_client()
		next_response_body = assignment_body()
		fetch(client, "exp-checkout")
		assert_equal(client:experiment_variant("exp-checkout"), "treatment")

		next_response_body = not_assigned_body(shape[1])
		local result = fetch(client, "exp-checkout")
		assert_true(result.ok, result.error)
		assert_equal(result.assigned, false, shape[2])
		assert_equal(result.reason, shape[1], shape[2])
		assert_nil(result.variant_key)
		assert_nil(client:experiment_variant("exp-checkout"),
			"every not-assigned shape must stop serving the variant: " .. shape[2])
		local record = storage.load_experiments(client.config)
		assert_true(record == nil or record.entries["exp-checkout"] == nil,
			"every not-assigned shape must drop the durable entry: " .. shape[2])
	end
end

local function test_kill_switch_drops_durably_and_never_exposes()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"the applied assignment emits one exposure")

	next_response_body = not_assigned_body("kill_switch")
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"a kill must emit no further exposure")

	-- The kill survives the process: a relaunch restores nothing, serves
	-- nothing, exposes nothing.
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a killed assignment must not be revived by a relaunch")
	relaunch:update(0.016)
	assert_equal(#queued_events(relaunch, "experiment_exposure"), 0,
		"a relaunch after a kill must emit no exposure")
	restore()
end

-- ── error contract ────────────────────────────────────────────────────────────

local function test_unauthorized_fails_closed_and_halts_revalidation()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	next_status = 401
	next_response_body = json.encode({ error = "invalid runtime token" })
	local result = fetch(client, "exp-checkout")
	assert_equal(result.ok, false)
	assert_equal(result.error, "unauthorized")
	assert_nil(result.variant_key, "an unauthorized answer must never serve the cache")
	assert_nil(client:experiment_variant("exp-checkout"),
		"fail closed: serving stops after 401")
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"the durable record itself is left untouched on a plain 401")

	-- Revalidation halts while latched: no request fires on the cadence.
	local before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), before,
		"revalidation must halt after an unauthorized answer")

	-- The user-triggered path stays open and a success unlatches.
	next_status = 200
	next_response_body = assignment_body()
	next_response_headers = nil
	result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.assigned)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"a later authorized fetch resumes serving")
end

local function test_dark_server_403_is_fail_closed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	next_status = 403
	next_response_body = json.encode({ error = "experiment assignment fetch is disabled" })
	local result = fetch(client, "exp-checkout")
	assert_equal(result.error, "unauthorized")
	assert_nil(client:experiment_variant("exp-checkout"))
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"a dark-flag 403 keeps the durable record for a later re-init")
end

local function test_real_subjects_sentinel_drops_durable_cache()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	local result = fetch(client, "exp-checkout")
	assert_equal(result.error, "unauthorized")
	assert_nil(client:experiment_variant("exp-checkout"))
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the real-subjects sentinel must drop the cached assignment and its fact key")
end

local function test_404_is_permanent_and_stops_revalidating()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	next_status = 404
	next_response_body = json.encode({ error = "published experiment not found" })
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok, "a 404 answers as first-class not-assigned")
	assert_equal(result.assigned, false)
	assert_equal(result.error, "not_found")
	assert_nil(client:experiment_variant("exp-checkout"),
		"a 404 must never serve the stale assignment")

	local before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), before,
		"nothing is left cached, so revalidation must stop asking")
end

local function test_503_serves_stale_and_keeps_retrying()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	next_status = 503
	next_response_body = json.encode({ error = "kill switch state unavailable" })
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok, "the kill-state-unavailable answer serves last-known-good")
	assert_equal(result.from_cache, true)
	assert_equal(result.variant_key, "treatment")
	assert_equal(result.error, "transient_503")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"serving continues through a transient failure")

	-- The cadence keeps retrying (transient never latches).
	local before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_true(#assignment_requests() > before,
		"revalidation must keep retrying through 503")
end

local function test_offline_and_timeout_serve_stale()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	for _, case in ipairs({ { 0, "http_0" }, { 408, "transient_408" } }) do
		next_status = case[1]
		next_response_body = nil
		local result = fetch(client, "exp-checkout")
		assert_true(result.ok, "a transient failure with a cache must serve the snapshot")
		assert_equal(result.from_cache, true)
		assert_equal(result.error, case[2])
		assert_equal(result.variant_key, "treatment")
	end
	-- Without a cache the same failures fail.
	next_status = 0
	local result = fetch(client, "exp-other")
	assert_equal(result.ok, false)
	assert_equal(result.error, "http_0")
end

local function test_retry_after_paces_revalidation()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local base = #assignment_requests()

	-- The cadence fires and meets a 429 carrying Retry-After: 600.
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "600" }
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1, "the cadence must have fired once")

	-- Inside the server-requested window nothing fires, even though the
	-- jittered cadence deadline has long passed.
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1,
		"Retry-After must hold the cadence")

	-- Past the window the cadence resumes.
	next_status = 200
	next_response_body = assignment_body()
	next_response_headers = nil
	advance_seconds(300)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 2,
		"the cadence must resume after the Retry-After window")
end

-- A device clock that is set back lengthens neither the server's window nor the cadence.
function extra_tests.test_revalidation_keeps_its_times_on_a_clock_set_back()
	for _, paced in ipairs({ true, false }) do
		reset()
		local client = granted_client()
		next_response_body = assignment_body()
		fetch(client, "exp-checkout")
		local base = #assignment_requests()
		if paced then
			next_status, next_response_body = 429, nil
			next_response_headers = { ["retry-after"] = "600" }
			advance_seconds(400)
			client:update(0.016)
			assert_equal(#assignment_requests(), base + 1, "the cadence must have fired once")
			next_status, next_response_headers = 200, nil
			next_response_body = assignment_body()
		else
			client:update(0.016)
		end
		local before = #assignment_requests()
		advance_seconds(-86400)
		client:update(0.016)
		assert_equal(#assignment_requests(), before, "nothing is due yet")
		advance_seconds(paced and 610 or 400)
		client:update(0.016)
		assert_equal(#assignment_requests(), before + 1, paced and "the window ends when it should" or "the cadence goes on")
		advance_seconds(86400)
	end
end

-- Neither does it lengthen the time an exposure without an answer is held.
function extra_tests.test_unanswered_exposure_is_repeated_on_a_clock_set_back()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local asked = 0
	responder = function(url)
		if not url:find("/experiments/exposures", 1, true) then return false end
		asked = asked + 1
		return true
	end
	extra_tests.apply(client, "exp-checkout")
	client.experiments:tick(0)
	assert_equal(asked, 1, "the exposure asks for its fact once")
	advance_seconds(-86400)
	client.experiments:tick(0)
	assert_equal(asked, 1, "its answer may still come")
	advance_seconds(3)
	client.experiments:tick(0)
	advance_seconds(60)
	client.experiments:tick(0)
	assert_equal(asked, 2, "after its time and a delay the exposure asks again")
	responder = nil
	advance_seconds(86400)
end

-- The same window given as an HTTP date holds the cadence too.
local function test_http_date_retry_after_paces_revalidation()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local base = #assignment_requests()
	local arrival = math.floor(require("shardpilot.clock").unix_ms() / 1000) + 400
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = os.date("!%a, %d %b %Y %H:%M:%S GMT", arrival + 600) }
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1, "the cadence must have fired once")
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1, "an HTTP-date Retry-After must hold the cadence")
	next_status = 200
	next_response_body = assignment_body()
	next_response_headers = nil
	advance_seconds(300)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 2, "the cadence must resume after the window")
end

local function test_retry_after_honored_on_5xx()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local base = #assignment_requests()

	next_status = 503
	next_response_body = nil
	next_response_headers = { ["Retry-After"] = "900" }
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1)

	advance_seconds(600)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1,
		"a 5xx Retry-After must hold the cadence exactly like a 429")

	advance_seconds(600)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 2)
end

-- ── attributes ────────────────────────────────────────────────────────────────

local function test_attribute_passthrough_trim_and_bounds()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", {
		geo = " EU ",
		app_version = "1.2.3",
		device_type = true,
		install_date = 20260101,
		user_segment = string.rep("x", 600),
		custom_attribute_cohort = "beta",
		["custom_attribute_" .. string.rep("s", 65)] = "overlong-name",
		invented_name = "never-sent",
	})
	local params = query_params(last_assignment_request().url)
	assert_equal(params.geo, "EU", "values are trimmed")
	assert_equal(params.app_version, "1.2.3")
	assert_equal(params.device_type, "true", "booleans are stringified")
	assert_equal(params.install_date, "20260101", "numbers are stringified")
	assert_nil(params.user_segment, "an oversized value is dropped, never sent")
	assert_equal(params.custom_attribute_cohort, "beta")
	assert_nil(params["custom_attribute_" .. string.rep("s", 65)],
		"a custom name with an overlong suffix is dropped")
	assert_nil(params.invented_name, "names outside the vocabulary are never sent")
end

local function test_attribute_count_cap_in_sorted_order()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	local attributes = {}
	for i = 1, 70 do
		attributes[string.format("custom_attribute_c%03d", i)] = "v"
	end
	fetch(client, "exp-checkout", attributes)
	local params = query_params(last_assignment_request().url)
	local sent = 0
	for name in pairs(params) do
		if name:match("^custom_attribute_") then
			sent = sent + 1
		end
	end
	assert_equal(sent, 64, "at most 64 attributes ride one fetch")
	assert_equal(params.custom_attribute_c001, "v")
	assert_equal(params.custom_attribute_c064, "v")
	assert_nil(params.custom_attribute_c065,
		"the cap drops in sorted-key order, matching the server")
end

-- ── revalidation ──────────────────────────────────────────────────────────────

local function test_revalidation_cadence_jitter_and_attribute_resend()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { geo = "EU" })
	local base = #assignment_requests()

	-- Well before the window floor (270 s) nothing fires.
	advance_seconds(200)
	client:update(0.016)
	assert_equal(#assignment_requests(), base,
		"the cadence must not fire before the jittered interval")

	-- Past the window ceiling (330 s) it must have fired, re-sending the
	-- last host-supplied attributes for the entry.
	advance_seconds(200)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1,
		"the cadence must fire past the interval")
	local params = query_params(last_assignment_request().url)
	assert_equal(params.geo, "EU",
		"revalidation re-sends the last host-supplied attributes")
	assert_equal(params.experiment_key, "exp-checkout")

	-- The jitter itself stays inside ±10%.
	local ex = client.experiments
	for _ = 1, 25 do
		ex:arm_revalidation(0)
		assert_true(ex.revalidate_at_ms >= 270000 and ex.revalidate_at_ms <= 330000,
			"the jittered interval must stay within 300s ±10%")
	end
end

local function test_revalidation_kill_drops_mid_session()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- The operator kill reaches the client on the next cadence tick.
	next_response_body = not_assigned_body("kill_switch")
	advance_seconds(400)
	client:update(0.016)
	assert_nil(client:experiment_variant("exp-checkout"),
		"a kill delivered by revalidation stops serving at the next resolution")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil)
end

local function test_variant_change_applies_at_resolution()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A republish re-buckets: the next resolution applies the new variant
	-- (no mid-session guard beyond the fetch cadence).
	next_response_body = assignment_body({
		version = 4,
		variant_key = "control",
		assignment_key = "asgn_" .. string.rep("e", 32),
	})
	advance_seconds(400)
	client:update(0.016)
	assert_equal(client:experiment_variant("exp-checkout"), "control",
		"the revalidated variant applies at its resolution")
end

local function test_no_revalidation_without_consumer_state()
	reset()
	local client = granted_client()
	-- Nothing cached, nothing requested: ticks must not fetch.
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), 0)
end

-- ── exposure lane ─────────────────────────────────────────────────────────────

local function test_explicit_application_once_with_signed_id()
	reset()
	local client = granted_client()
	client:identify("user-with-account")
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")

	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1, "the first application emits exactly one exposure")
	local fact = exposures[1]
	assert_equal(fact.props.experiment_key, "exp-checkout")
	assert_equal(fact.props.experiment_version, 3)
	assert_equal(fact.props.assignment_key, fixture_subject_fact_key,
		"a client_id-unit fact carries the subject-fact key verbatim")
	assert_equal(fact.props.variant_key, "treatment")
	assert_equal(fact.props.assignment_unit, "client_id")
	assert_nil(fact.user_id, "experiment facts omit user_id even when identified")
	assert_equal(fact.anonymous_id, "anon-client",
		"the envelope identity stays the standard anonymous id")
	assert_equal(fact.event_id, fact.sealed_fact.event_id, "the exposure keeps the signed ID")

	-- Re-fetching the same assignment does not re-emit.
	extra_tests.fetch_apply(client, "exp-checkout")
	-- Exercise the assignment sweep before the frame pump sends the first batch.
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"one exposure per (experiment, version, subject) per session")

	assert_true(client:track_exposure("exp-checkout"))
	client.experiments:tick(0)
	local rearmed = queued_events(client, "experiment_exposure")
	assert_equal(#rearmed, 2)
	assert_true(rearmed[2].event_id ~= rearmed[1].event_id,
		"a re-arm derives a distinct id")
	assert_equal(rearmed[2].event_id, rearmed[2].sealed_fact.event_id)

	-- Now run the entire frame. The first session event triggers the
	-- upload, including both exposures with their original signed IDs.
	local before = #requests
	client:update(0.016)
	local count, _, wire = extra_tests.delivered_facts(before, "exp-checkout")
	assert_equal(count, 2)
	assert_equal(#queued_events(client, "experiment_exposure"), 0)
	local ids = {}
	for _, item in ipairs(wire) do ids[item.event_id] = true end
	assert_true(ids[rearmed[1].event_id] and ids[rearmed[2].event_id])
end

local function test_exposure_version_change_rearms()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	-- A republished version is a new tuple: one more exposure.
	next_response_body = assignment_body({ version = 4 })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 2,
		"a version change re-arms the exposure")
end

local function test_restart_restores_cache_serves_offline_and_exposes_once()
	reset()
	local restore = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(first, "exp-checkout", { age_band = "adult" })
	local first_exposure = queued_events(first, "experiment_exposure")[1]

	-- A relaunch serves the persisted assignment before (and without) any
	-- fetch, even offline.
	local second = assert(sdk.restart(first, config()))
	assert_equal(second:experiment_variant("exp-checkout"), "treatment",
		"the restored cache serves before any fetch")
	next_status = 0
	next_response_body = nil
	local result = fetch(second, "exp-checkout", { age_band = "adult" })
	assert_true(result.ok, "an offline relaunch serves last-known-good")
	assert_equal(result.from_cache, true)
	assert_equal(result.variant_key, "treatment")

	second:update(0.016)
	second:update(0.016)
	assert_equal(#queued_events(second, "experiment_exposure"), 0,
		"the pre-session snapshot is unsweepable by the background tick")
	assert_nil(second.session_id,
		"and the tick opened no phantom analytics session")
	assert_true(second:session_start())
	extra_tests.apply(second, "exp-checkout")
	second.experiments:tick(0.016)
	local exposures = queued_events(second, "experiment_exposure")
	assert_equal(#exposures, 1, "a restored assignment exposes once per session")
	assert_equal(exposures[1].session_id, second.session_id,
		"attributed to the first real session by the migration")
	assert_true(exposures[1].event_id ~= first_exposure.event_id,
		"each session derives its own exposure id")
	restore()
end

local function test_corrupt_cache_record_is_a_miss()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local path = nil
	for key in pairs(stores) do
		if key:match("%-experiments$") then
			path = key
		end
	end
	assert_true(path ~= nil, "the durable record must exist")
	stores[path] = { scope = 42, entries = "garbled" }
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a corrupt cache record reads as a miss")
	restore()
end

-- ── consent integration ───────────────────────────────────────────────────────

local function test_fetch_requires_granted_consent()
	reset()
	local client = assert(sdk.new(config()))
	local before = #requests
	local result = nil
	local ok, err = client:fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	assert_equal(ok, false)
	assert_equal(err, "consent_unknown")
	assert_equal(result.error, "consent_unknown")
	assert_equal(#requests, before)

	assert_true(client:set_consent(false))
	ok, err = client:fetch_experiment_assignment("exp-checkout", function() end)
	assert_equal(err, "consent_denied")
	local list = assignment_requests()
	assert_equal(#list, 0, "no assignment request under unknown or denied")
end

local function test_consent_downgrade_stops_serving_and_regrant_resumes()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	assert_true(client:set_consent(false))
	assert_nil(client:experiment_variant("exp-checkout"),
		"a downgrade serves nothing")
	assert_nil(client:experiment_payload("exp-checkout"))
	local ok, err = client:track_exposure("exp-checkout")
	assert_equal(ok, false)
	assert_equal(err, "consent_denied", "the emit path refuses with the distinct code")
	assert_equal(#queued_events(client), 0, "nothing is queued while denied")
	local spooled = storage.load_spool(client.config)
	assert_equal(#spooled, 0, "nothing is spooled while denied")
	local before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), before,
		"the revalidation timer does not run while denied")
	-- The cache record is retained unserved (fail closed, not destroyed).
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"the durable record is retained through a downgrade")

	assert_true(client:set_consent(true))
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"a re-grant serves the retained assignment again")
end

local function test_forced_minor_zero_traffic_on_both_planes()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	assert_true(client:set_consent("denied_forced_minor"))
	local baseline = #requests

	-- Assignment plane: nothing fetches, nothing revalidates, nothing
	-- serves, nothing mints.
	local ok, err = client:fetch_experiment_assignment("exp-checkout", function() end)
	assert_equal(ok, false)
	assert_equal(err, "consent_denied")
	assert_nil(client:experiment_variant("exp-checkout"))
	advance_seconds(400)
	client:update(0.016)
	advance_seconds(400)
	client:update(0.016)

	-- Analytics plane: no exposure, no outcome, nothing queued or spooled.
	ok, err = client:track_exposure("exp-checkout")
	assert_equal(ok, false)
	assert_equal(err, "consent_denied")
	ok, err = extra_tests.outcome(client, "exp-checkout", "score", 1)
	assert_equal(ok, false)
	assert_equal(err, "consent_denied")
	assert_equal(#queued_events(client), 0)
	assert_equal(#storage.load_spool(client.config), 0)
	assert_equal(#requests, baseline,
		"a forced-minor session produces zero experiment requests on both planes")
end

-- ── outcome facts ─────────────────────────────────────────────────────────────

local function test_track_outcome_stamps_cached_assignment()
	reset()
	local client = granted_client()
	client:identify("user-with-account")
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")

	assert_true(extra_tests.outcome(client, "exp-checkout", "score", 12))
	local outcomes = queued_events(client, "experiment_outcome")
	assert_equal(#outcomes, 1)
	local fact = outcomes[1]
	assert_equal(fact.props.experiment_key, "exp-checkout")
	assert_equal(fact.props.experiment_version, 3)
	assert_equal(fact.props.assignment_key, fixture_subject_fact_key)
	assert_equal(fact.props.variant_key, "treatment")
	assert_equal(fact.props.assignment_unit, "client_id")
	assert_equal(fact.props.outcome_key, "score")
	assert_equal(fact.props.outcome_value, 12)
	assert_nil(fact.user_id, "outcome facts omit user_id")

	-- Each call is a distinct fact.
	assert_true(extra_tests.outcome(client, "exp-checkout", "score", 13))
	local again = queued_events(client, "experiment_outcome")
	assert_equal(#again, 2)
	assert_true(again[2].event_id ~= again[1].event_id)

	local ok, err = extra_tests.outcome(client, "exp-unknown", "score", 1)
	assert_equal(ok, false)
	assert_equal(err, "no_assignment")
	ok, err = extra_tests.outcome(client, "exp-checkout", "", 1)
	assert_equal(err, "invalid_outcome_key")
	ok, err = extra_tests.outcome(client, "exp-checkout", "score", "twelve")
	assert_equal(err, "invalid_outcome_value")

	-- Non-finite numbers are rejected BEFORE enqueue. They are Lua numbers
	-- but have no JSON representation, so one accepted here would poison the
	-- whole batch it lands in (a terminal encode failure drops the batch,
	-- unrelated events included, and permanent failures are never spooled).
	local before = #queued_events(client, "experiment_outcome")
	for _, bad in ipairs({ 0 / 0, math.huge, -math.huge, 12.5, 9007199254740994 }) do
		ok, err = extra_tests.outcome(client, "exp-checkout", "score", bad)
		assert_equal(ok, false)
		assert_equal(err, "invalid_outcome_value")
	end
	assert_equal(#queued_events(client, "experiment_outcome"), before,
		"a non-finite outcome value must not enqueue a fact")
end

-- ── ordering, teardown, facade ────────────────────────────────────────────────

local function test_out_of_order_responses_do_not_roll_back()
	reset()
	local client = granted_client()

	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local results = {}
	client:fetch_experiment_assignment("exp-checkout", function(result)
		results.older = result
	end)
	client:fetch_experiment_assignment("exp-checkout", function(result)
		results.newer = result
	end)
	responder = nil
	assert_equal(#held, 2)

	-- The NEWER request answers first with version 4...
	held[2](nil, nil, { status = 200, response = assignment_body({
		version = 4, variant_key = "control",
	}) })
	assert_equal(client:experiment_variant("exp-checkout"), "control")

	-- ...then the older one completes late with the older assignment:
	-- nothing installs over the newer one, and the fenced-out caller
	-- receives the SETTLED current assignment — what the getters serve —
	-- never its own superseded body.
	held[1](nil, nil, { status = 200, response = assignment_body() })
	assert_true(results.older.ok and results.older.from_cache)
	assert_equal(results.older.variant_key, "control",
		"the fenced-out fetch reports the settled assignment")
	assert_equal(results.older.error, "superseded")
	assert_equal(client:experiment_variant("exp-checkout"), "control",
		"an out-of-order response must not roll the assignment back")
end

local function test_fail_closed_fences_older_inflight_success()
	reset()
	local client = granted_client()
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-checkout", function() end)
	client:fetch_experiment_assignment("exp-checkout", function() end)
	responder = nil

	-- The newer fetch fails closed first; the older success lands late and
	-- must not sneak a variant in behind it.
	held[2](nil, nil, { status = 401, response = json.encode({ error = "invalid runtime token" }) })
	held[1](nil, nil, { status = 200, response = assignment_body() })
	assert_nil(client:experiment_variant("exp-checkout"),
		"an older success must not undo a newer fail-closed outcome")
end

local function test_shutdown_never_blocked_by_parked_revalidation()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	-- Park the cadence behind a server-requested window, then tear down.
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "600" }
	advance_seconds(400)
	client:update(0.016)
	next_status = 202
	next_response_headers = nil
	next_response_body = nil
	assert_true(client:shutdown(),
		"a parked revalidation must never block shutdown")
	local result = nil
	client:fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	assert_equal(result.error, "shutdown",
		"a torn-down client dispatches no assignment fetch")
end

local function test_facade_and_capability()
	reset()
	assert_equal(sdk.supports("experiments_assignment"), true)
	assert_equal(sdk.supports("experiments_time_travel"), false)

	-- Before init the facade answers like the remote-config facade.
	local result = nil
	local ok, err = sdk.fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	assert_equal(ok, false)
	assert_equal(err, "not_initialized")
	assert_equal(result.error, "not_initialized")
	assert_nil(sdk.experiment_variant("exp-checkout"))
	assert_nil(sdk.experiment_payload("exp-checkout"))
	ok, err = sdk.track_exposure("exp-checkout")
	assert_equal(err, "not_initialized")
	ok, err = sdk.track_outcome("exp-checkout", "score", 1)
	assert_equal(err, "not_initialized")

	-- After init the facade delegates.
	seed_granted_consent()
	assert_true(sdk.init(config()))
	next_response_body = assignment_body()
	local delegated = nil
	sdk.fetch_experiment_assignment("exp-checkout", { geo = "EU" }, function(value)
		delegated = value
	end)
	assert_true(delegated ~= nil and delegated.ok, "the facade delegates the fetch")
	assert_equal(sdk.experiment_variant("exp-checkout"), "treatment")
	assert_equal(sdk.experiment_payload("exp-checkout").color, "blue")
	assert_true(sdk.track_exposure("exp-checkout"))
	assert_true(sdk.track_outcome("exp-checkout", "score", 1))
	next_status = 202
	next_response_body = nil
	assert_true(sdk.shutdown())
end

-- ── regressions, part 1 ───────────────────────────────────────────────────────

local function test_auth_latch_survives_prelatch_inflight_success()
	reset()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a")
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b")

	-- A batched revalidation puts both requests in flight at once.
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = { url = url, callback = callback }
		return true
	end
	advance_seconds(400)
	client:update(0.016)
	responder = nil
	assert_equal(#held, 2, "both cached entries revalidate in one batch")

	-- One sibling fails closed first...
	held[1].callback(nil, nil, {
		status = 401,
		response = json.encode({ error = "invalid runtime token" }),
	})
	assert_nil(client:experiment_variant("exp-a"))
	assert_nil(client:experiment_variant("exp-b"))

	-- ...and the other — already in flight when the latch landed — answers
	-- 200. It must neither unlatch nor reinstall the revoked assignment.
	held[2].callback(nil, nil, {
		status = 200,
		response = assignment_body({ experiment_key = "exp-b", variant_key = "beta" }),
	})
	assert_nil(client:experiment_variant("exp-b"),
		"a pre-latch in-flight success must not resume serving")
	local before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), before,
		"a pre-latch in-flight success must not unlatch revalidation")

	-- Only a fetch STARTED AFTER the latch clears it.
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	local result = fetch(client, "exp-a")
	assert_true(result.ok and result.assigned)
	assert_equal(client:experiment_variant("exp-a"), "treatment",
		"a post-latch authorized fetch unlatches and serves")
end

local function test_permanent_drop_reaches_disk_after_latch_wipe()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b", { age_band = "adult" })

	-- The latch clears the in-memory serving set; the durable record is
	-- deliberately retained.
	next_status = 401
	next_response_body = json.encode({ error = "invalid runtime token" })
	fetch(client, "exp-a", { age_band = "adult" })
	local record = storage.load_experiments(client.config)
	assert_true(record.entries["exp-a"] ~= nil and record.entries["exp-b"] ~= nil,
		"the latch retains the durable record")

	-- A post-latch permanent drop must reach the disk even though nothing
	-- is served in memory for the key.
	next_status = 404
	next_response_body = json.encode({ error = "published experiment not found" })
	fetch(client, "exp-a", { age_band = "adult" })
	record = storage.load_experiments(client.config)
	assert_nil(record.entries["exp-a"],
		"a permanent drop must reach the durable record after a latch wipe")
	assert_true(record.entries["exp-b"] ~= nil,
		"dropping one experiment must not disturb the sibling's durable entry")

	-- A post-latch reinstall must not clobber retained siblings either.
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })
	record = storage.load_experiments(client.config)
	assert_true(record.entries["exp-a"] ~= nil and record.entries["exp-b"] ~= nil,
		"installing one experiment must keep the sibling's durable entry")

	-- The disk state is what a relaunch serves.
	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-a"), "treatment")
	assert_equal(relaunch:experiment_variant("exp-b"), "beta",
		"the retained sibling survives to the next launch")
	restore()
end

local function test_remint_rearms_exposure_for_new_subject()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	local first_subject = query_params(last_assignment_request().url).subject_key

	-- The stored subject goes bad server-side; the re-minted subject gets
	-- the IDENTICAL assignment answer (same assignment key, same version).
	-- The Q4 tuple is per subject, so the new subject's first application
	-- must emit its own exposure.
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body() })
		end
		return true
	end
	local result = extra_tests.fetch_apply(client, "exp-checkout")
	responder = nil
	assert_true(result.ok and result.assigned)
	local second_subject = query_params(last_assignment_request().url).subject_key
	assert_true(second_subject ~= first_subject)

	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2,
		"the re-minted subject's first application must expose again")
	assert_true(exposures[2].event_id ~= exposures[1].event_id,
		"the new subject derives a distinct exposure id")
end

local function test_explicit_fetch_without_attributes_sends_none()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { geo = "EU" })
	assert_equal(query_params(last_assignment_request().url).geo, "EU")

	-- A host-triggered fetch that omits attributes means what it says: no
	-- attributes ride, and none become the remembered set.
	fetch(client, "exp-checkout")
	assert_nil(query_params(last_assignment_request().url).geo,
		"an explicit no-attributes fetch must not reuse the saved set")

	advance_seconds(400)
	client:update(0.016)
	assert_nil(query_params(last_assignment_request().url).geo,
		"the cadence re-sends the LAST host-supplied set — now none")
	assert_equal(query_params(last_assignment_request().url).experiment_key, "exp-checkout")
end

local function test_revalidation_remints_rejected_subject()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local first_subject = query_params(last_assignment_request().url).subject_key
	local base = #assignment_requests()

	-- The server starts rejecting the stored subject's grammar; the CADENCE
	-- must heal it (re-mint once and retry) without waiting for an explicit
	-- host fetch.
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body() })
		end
		return true
	end
	advance_seconds(400)
	client:update(0.016)
	responder = nil

	assert_equal(#assignment_requests(), base + 2,
		"the revalidation grammar reject must re-mint and retry")
	local healed_subject = query_params(last_assignment_request().url).subject_key
	assert_match(healed_subject, subject_grammar)
	assert_true(healed_subject ~= first_subject,
		"the retry must carry the freshly minted subject")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the healed subject's assignment installs")
end

local function test_queue_full_exposure_retried_by_tick()
	reset()
	local client = granted_client({ buffer_size = 1 })
	assert_true(client:track("filler"))

	-- The fresh assignment applies while the queue is full: the exposure
	-- emit fails locally and must stay armed instead of being lost.
	next_response_body = assignment_body()
	local result = extra_tests.fetch_apply(client, "exp-checkout")
	assert_true(result.ok and result.assigned)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"the full queue rejected the exposure emit")

	-- Draining the queue and ticking retries the armed exposure.
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the armed exposure must emit once the queue drains")
	assert_equal(exposures[1].props.experiment_key, "exp-checkout")

	-- Still exactly once: the retry consumed the arm.
	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
end

local function test_session_renewal_rearms_exposure()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	local first = queued_events(client, "experiment_exposure")
	assert_equal(#first, 1)
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"one exposure per session while the session lasts")

	-- An explicit session renewal re-arms the once-per-SESSION contract.
	assert_true(client:session_start())
	assert_equal(#queued_events(client, "experiment_exposure"), 1, "renewal did not apply a variant")
	extra_tests.apply(client, "exp-checkout")
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2,
		"a renewed session emits its own exposure for the applied assignment")
	assert_true(exposures[2].event_id ~= exposures[1].event_id,
		"each session derives its own signed ID")
	assert_equal(exposures[2].session_id, client.session_id,
		"the renewed session's exposure rides the new session")

	-- And once only, again.
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 2)
end

-- ── regressions, part 2 ───────────────────────────────────────────────────────

local function test_regenerated_assignment_key_does_not_reexpose()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)

	-- The same (experiment, version, subject) tuple answering with a
	-- REGENERATED assignment key is still the same exposure tuple: no
	-- over-counting.
	next_response_body = assignment_body({
		assignment_key = "asgn_" .. string.rep("f", 32),
	})
	extra_tests.fetch_apply(client, "exp-checkout")
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"a regenerated assignment key must not re-expose the same tuple")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the refreshed assignment still serves")
end

local function test_missing_fact_key_skips_facts_and_subject_never_egresses()
	reset()
	local client = granted_client()
	-- A synthetic-unit answer (or any answer without the server-minted
	-- subject-fact key): the assignment applies locally, but NO fact may be
	-- emitted — the SDK-minted subject id never rides the analytics plane
	-- and there is no server-safe key to send instead.
	next_response_body = extra_tests.served_body(json.encode({
		version = 3,
		assigned = true,
		assignment_key = fixture_assignment_key,
		variant_key = "treatment",
		variant_payload = { color = "blue" },
		boundary = { assignment_unit = "synthetic_subject_key" },
	}))
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.assigned)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the assignment still applies locally")
	client:update(0.016)
	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"no subject-fact key means no exposure fact, ever")

	local ok, err = client:track_exposure("exp-checkout")
	assert_equal(ok, false)
	assert_equal(err, "exposure_no_subject_fact_key")
	ok, err = extra_tests.outcome(client, "exp-checkout", "score", 1)
	assert_equal(ok, false)
	assert_equal(err, "no_assignment")

	-- The egress rule itself: the SDK-minted subject id appears in NO
	-- queued analytics event, in any field.
	local subject = client.experiments_client_id
	assert_true(type(subject) == "string" and subject ~= "")
	for i = 1, #client.queue.items do
		local serialized = json.encode(client.queue.items[i])
		assert_nil(serialized:find(subject, 1, true),
			"the SDK subject id must never appear in an analytics event")
	end
end

local function test_sibling_success_does_not_clear_retry_after()
	reset()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a")

	-- The cadence meets a long server Retry-After for exp-a...
	next_status = 429
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "900" }
	advance_seconds(400)
	client:update(0.016)
	local deferred_base = #assignment_requests()

	-- ...then an UNRELATED explicit fetch succeeds. The server's wait for
	-- the plane is not rescinded by one admitted request.
	next_status = 200
	next_response_headers = nil
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b")
	local base = #assignment_requests()

	next_response_body = assignment_body()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base,
		"an unrelated success must not clear the server-set Retry-After")

	-- Past the deadline the cadence resumes for every cached entry.
	advance_seconds(700)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 2,
		"the cadence resumes after the deadline expires on its own")
	assert_true(deferred_base >= 1)
end

local function test_transient_serve_reflects_current_fenced_entry()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- Hold one request in flight...
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local late = nil
	client:fetch_experiment_assignment("exp-checkout", function(result)
		late = result
	end)
	responder = nil
	assert_equal(#held, 1)

	-- ...while a kill resolves and drops the entry...
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))

	-- ...then the held request fails transiently. The serve must reflect
	-- the CURRENT fenced state (nothing), never revive the killed variant.
	held[1](nil, nil, { status = 503 })
	assert_equal(late.ok, false,
		"a transient serve must not revive a killed assignment")
	assert_equal(late.error, "transient_503")
	assert_nil(late.variant_key)
end

local function test_midflight_consent_revocation_fails_closed()
	reset()
	local client = granted_client()
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local result = nil
	client:fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	responder = nil
	assert_equal(#held, 1)
	local minted = client.experiments_client_id

	-- Consent is revoked while the response is in flight: the late 200
	-- must not install, expose, persist, or report a healthy assignment.
	assert_true(client:set_consent(false))
	held[1](nil, nil, { status = 200, response = assignment_body() })
	assert_equal(result.ok, false)
	assert_equal(result.error, "consent_denied")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"a revoked-mid-flight response must not persist an assignment")
	assert_true(client:set_consent(true))
	assert_nil(client:experiment_variant("exp-checkout"),
		"nothing was installed for the re-grant to serve")

	-- The remint branch is unreachable post-revocation too: a grammar 400
	-- landing after a revocation mints nothing.
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-checkout", function() end)
	responder = nil
	assert_true(client:set_consent(false))
	held[2](nil, nil, { status = 400, response = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	}) })
	assert_equal(client.experiments_client_id, minted,
		"no subject id is minted after a revocation")
	assert_equal(client.experiments.reminted, false)
end

local function test_prelatch_response_fails_closed_to_caller()
	reset()
	local client = granted_client()
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local results = {}
	client:fetch_experiment_assignment("exp-a", function(result)
		results.stale = result
	end)
	client:fetch_experiment_assignment("exp-b", function(result)
		results.latch = result
	end)
	responder = nil
	assert_equal(#held, 2)

	-- The latch lands while the first request is still in flight...
	held[2](nil, nil, {
		status = 401,
		response = json.encode({ error = "invalid runtime token" }),
	})
	assert_equal(results.latch.error, "unauthorized")

	-- ...and the stale 200 is discarded from state AND from the caller:
	-- the callback receives the closed result, never a healthy assignment.
	held[1](nil, nil, { status = 200, response = assignment_body({ experiment_key = "exp-a" }) })
	assert_equal(results.stale.ok, false,
		"a pre-latch response must fail closed to its caller too")
	assert_equal(results.stale.error, "unauthorized")
	assert_nil(results.stale.variant_key)
	assert_nil(client:experiment_variant("exp-a"))
end

-- ── regressions, part 3 ───────────────────────────────────────────────────────

local function test_failed_refresh_write_never_leaves_superseded_variant()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })
	local record = storage.load_experiments(client.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "treatment")

	-- The refresh write fails (only when the record carries the refreshed
	-- variant — the size-limited shape): the superseded stored entry must
	-- be tombstoned, never left as reload truth.
	state.fail_save = function(path, saved)
		if not fail_experiment_saves(path) then
			return false
		end
		local entry = saved.entries and saved.entries["exp-checkout"]
		return entry ~= nil and entry.variant_key == "control"
	end
	advance_seconds(2)
	next_response_body = assignment_body({ version = 4, variant_key = "control" })
	fetch(client, "exp-checkout", { age_band = "adult" })
	assert_equal(client:experiment_variant("exp-checkout"), "control",
		"memory serves the refreshed variant")
	record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"a failed refresh write must tombstone the superseded stored entry")

	-- The owed write converges once storage recovers.
	state.fail_save = nil
	client:update(0.016)
	record = storage.load_experiments(client.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "control",
		"the owed refresh write must land at the next tick")
	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-checkout"), "control")
	restore()
end

local function test_failed_kill_drop_retried_until_durable()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- The kill lands in memory but every durable write fails: the drop is
	-- OWED and retried, and once storage recovers the revoked assignment
	-- leaves the disk — a relaunch must not serve it.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"the failed drop leaves the entry on disk for the moment")

	state.fail_save = nil
	client:update(0.016)
	record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the owed kill drop must land at the next tick")
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a relaunch must not revive the killed assignment")
	restore()
end

local function test_drop_preserves_owed_exposure()
	reset()
	local client = granted_client({ buffer_size = 1 })
	assert_true(client:track("filler"))

	-- The assignment applies while the queue is full: the exposure fact is
	-- OWED. A kill then stops serving — but the application already
	-- happened, and its fact must still be emitted.
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"the full queue kept the exposure owed")
	next_response_body = not_assigned_body("kill_switch")
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"),
		"the kill stops serving")

	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the owed exposure for the pre-kill application must still emit")
	assert_equal(exposures[1].props.variant_key, "treatment")
	assert_equal(exposures[1].props.experiment_version, 3)

	-- Once, and no revival of serving.
	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	assert_nil(client:experiment_variant("exp-checkout"))
end

local function test_stale_sibling_write_does_not_clobber_fresher_record()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local first = granted_client()
	-- The first client's cache write fails (identity still persists, so a
	-- external writer shares the same subject id) and stays OWED with an old stamp.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_response_body = assignment_body()
	fetch(first, "exp-checkout")
	state.fail_save = nil

	-- An external writer persists FRESHER state.
	advance_seconds(10)
	extra_tests.external_assignment(first, "exp-checkout", { version = 4, variant_key = "beta" })
	local record = storage.load_experiments(first.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "beta")

	-- The first client's owed retry fires — and must NOT roll the shared
	-- record back to its older state.
	first:update(0.016)
	record = storage.load_experiments(first.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "beta",
		"an older owed write must never clobber a fresher sibling record")
	restore()
end

local function test_no_callback_install_or_persist_after_shutdown()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local result = nil
	client:fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	responder = nil
	assert_equal(#held, 1)

	next_status = 202
	next_response_body = nil
	assert_true(client:shutdown())

	-- The response lands after teardown: nothing installs, nothing
	-- persists, no exposure is queued, and game code is never called back.
	held[1](nil, nil, { status = 200, response = assignment_body() })
	assert_nil(result, "no callback may run after shutdown")
	assert_nil(client:experiment_variant("exp-checkout"),
		"nothing installs after shutdown")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"nothing persists after shutdown")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"no exposure is queued after shutdown")
	restore()
end

-- ── regressions, part 4 ───────────────────────────────────────────────────────

local function test_clock_rollback_cannot_revive_killed_variant()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local record = storage.load_experiments(client.config)
	assert_true(record.entries["exp-checkout"] ~= nil)

	-- The wall clock rolls BACK before the kill resolves: the drop's
	-- resolution stamp is older than the stored entry's, but a drop for the
	-- entry it resolves must always win — a fenced delete would revive the
	-- killed variant at the next launch.
	socket.now = socket.now - 100
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"a clock rollback must not fence the kill drop off the disk")
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a relaunch must not revive the killed variant")
	restore()
end

local function test_owed_clear_never_wipes_newer_state()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a")
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b")

	-- The real-subjects sentinel arrives while the durable clear fails:
	-- the clear is owed.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exp-a")
	state.fail_save = nil

	-- A LATER authorized fetch installs fresh state before the owed clear
	-- lands. The epoch-scoped clear must drop only what it still covers —
	-- the withdrawn sibling — never the newer install.
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-a", variant_key = "fresh" })
	fetch(client, "exp-a")
	client:update(0.016)
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-a"] ~= nil,
		"the owed clear must not wipe newer authorized state")
	assert_equal(record.entries["exp-a"].variant_key, "fresh")
	assert_nil(record.entries["exp-b"],
		"the withdrawn sibling the clear still covers must drop")
	restore()
end

local function test_consent_purge_rearms_unpublished_exposures()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	local original_event_id = exposures[1].event_id

	-- The denial purges the queued-but-unpublished exposure fact; the
	-- assignment must re-arm in the fresh session after re-grant.
	assert_true(client:set_consent(false))
	assert_equal(#queued_events(client), 0, "the purge cleared the queue")
	assert_true(client:set_consent(true))
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"a background sweep cannot reopen the denied session")
	assert_true(client:track("after_regrant"))
	extra_tests.apply(client, "exp-checkout")
	client.experiments:tick(0.016)
	exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the purged exposure must re-emit after a re-grant")
	assert_true(exposures[1].event_id ~= original_event_id,
		"the fresh session gets its own signed exposure ID")

	-- Still once per session: no growth on further ticks.
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
end

local function test_pre_remint_response_reports_stale_subject()
	reset()
	local client = granted_client()
	local held = {}
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if url:find("experiment_key=exp%-a", 1) then
			held[#held + 1] = callback
			return true
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, {
				status = 200,
				response = assignment_body({ experiment_key = "exp-b", variant_key = "beta" }),
			})
		end
		return true
	end
	local stale = nil
	client:fetch_experiment_assignment("exp-a", function(result)
		stale = result
	end)
	assert_equal(#held, 1)

	-- A grammar reject on ANOTHER experiment re-mints the subject while the
	-- first request is still in flight.
	local result = fetch(client, "exp-b")
	responder = nil
	assert_true(result.ok and result.assigned)

	-- The pre-re-mint 200 lands late: the install discards it, and the
	-- caller must receive the miss, never the discarded variant.
	held[1](nil, nil, { status = 200, response = assignment_body({ experiment_key = "exp-a" }) })
	assert_equal(stale.ok, false,
		"a pre-re-mint response must not report a healthy assignment")
	assert_equal(stale.error, "stale_subject")
	assert_nil(stale.variant_key)
	assert_nil(client:experiment_variant("exp-a"))
end

local function test_owed_exposures_queue_across_replacements()
	reset()
	local client = granted_client({ buffer_size = 1 })
	assert_true(client:track("filler"))

	-- Two applications land while the analytics queue is full: BOTH facts
	-- are owed, in order — the second application must not cost the first
	-- its exposure.
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	next_response_body = assignment_body({ version = 4, variant_key = "control" })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1, "the OLDER owed exposure emits first")
	assert_equal(exposures[1].props.experiment_version, 3)
	assert_equal(exposures[1].props.variant_key, "treatment")

	-- Draining again releases the second owed fact, in order.
	assert_true(client:flush({ include_summaries = false }))
	local batch = nil
	for i = #requests, 1, -1 do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			batch = requests[i]
			break
		end
	end
	assert_true(batch ~= nil)
	local published = json.decode(batch.body).events
	assert_equal(published[1].props.experiment_version, 3,
		"the published batch carries the version-3 exposure")
	client:update(0.016)
	exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	assert_equal(exposures[1].props.experiment_version, 4,
		"the newer owed exposure follows once the queue drains")
	assert_equal(exposures[1].props.variant_key, "control")

	-- Nothing further is owed.
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 0)
end

-- ── regressions, part 5 ───────────────────────────────────────────────────────

local function test_ordinary_auth_failure_keeps_durable_cache_despite_owed_write()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })

	-- A refresh write fails and stays OWED (the tombstone save fails too, so
	-- the ORIGINAL record remains the disk truth).
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	advance_seconds(2)
	next_response_body = assignment_body({ version = 4, variant_key = "control" })
	fetch(client, "exp-checkout", { age_band = "adult" })

	-- An ORDINARY 401 then latches fail-closed while that write is still
	-- owed. The documented behavior retains the durable record: the owed
	-- WRITE — its source entry now cleared from memory — must not decay
	-- into a delete at the next retry.
	state.fail_save = nil
	next_status = 401
	next_response_body = json.encode({ error = "invalid runtime token" })
	local latched = fetch(client, "exp-checkout", { age_band = "adult" })
	assert_equal(latched.error, "unauthorized")
	client:update(0.016)
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"an ordinary auth failure must retain the durable record")
	assert_equal(record.entries["exp-checkout"].variant_key, "treatment")

	next_status = 200
	next_response_body = nil
	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-checkout"), "treatment",
		"a relaunch serves the retained last-known assignment")
	restore()
end

local function test_fenced_out_response_reports_settled_state()
	reset()
	local client = granted_client()
	local held = {}
	local hold_next = false
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if hold_next then
			hold_next = false
			held[#held + 1] = callback
			return true
		end
		return false
	end

	-- Phase 1: the newer settled outcome is a MISS (kill). The fenced-out
	-- older 200 must report that miss — never its own discarded variant.
	hold_next = true
	local stale_a = nil
	client:fetch_experiment_assignment("exp-checkout", function(result)
		stale_a = result
	end)
	assert_equal(#held, 1)
	next_response_body = not_assigned_body("kill_switch")
	local newer = fetch(client, "exp-checkout")
	assert_true(newer.ok)
	held[1](nil, nil, { status = 200, response = assignment_body() })
	assert_equal(stale_a.ok, false,
		"a fenced-out response must not deliver its discarded variant")
	assert_equal(stale_a.error, "superseded")
	assert_nil(stale_a.variant_key)
	assert_nil(client:experiment_variant("exp-checkout"))

	-- Phase 2: the newer settled outcome ASSIGNS. The fenced-out response
	-- reports the settled current assignment — exactly what the getters
	-- serve, not the older body's variant.
	hold_next = true
	local stale_b = nil
	client:fetch_experiment_assignment("exp-checkout", function(result)
		stale_b = result
	end)
	assert_equal(#held, 2)
	next_response_body = assignment_body({ version = 5, variant_key = "control" })
	fetch(client, "exp-checkout")
	held[2](nil, nil, { status = 200, response = assignment_body() })
	responder = nil
	assert_true(stale_b.ok and stale_b.assigned and stale_b.from_cache,
		"a fenced-out response reports the settled current assignment")
	assert_equal(stale_b.variant_key, "control")
	assert_equal(stale_b.error, "superseded")
	assert_equal(client:experiment_variant("exp-checkout"), "control")
end

local function test_owed_drop_retry_yields_to_fresher_sibling_write()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	fetch(first, "exp-checkout")

	-- The kill lands in memory but the durable drop write fails: OWED.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(first, "exp-checkout")
	assert_nil(first:experiment_variant("exp-checkout"))
	state.fail_save = nil

	-- An external writer then persists a NEWER assignment for the
	-- same subject and experiment.
	advance_seconds(30)
	extra_tests.external_assignment(first, "exp-checkout", { version = 9, variant_key = "beta" })
	local record = storage.load_experiments(first.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "beta")

	-- The first client's owed drop retries — and must YIELD to the fresher
	-- entry it never resolved instead of deleting it.
	first:update(0.016)
	record = storage.load_experiments(first.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"an owed drop must not delete a fresher sibling assignment")
	assert_equal(record.entries["exp-checkout"].variant_key, "beta")

	-- Settled, not looping: further ticks leave the record alone.
	first:update(0.016)
	record = storage.load_experiments(first.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "beta")
	restore()
end

local function test_rearm_while_auto_exposure_owed_emits_both()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))

	-- The assignment applies while the queue is full: the automatic
	-- exposure stays OWED.
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	assert_true(client:flush({ include_summaries = false }))
	assert_true(client:track_exposure("exp-checkout"))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2,
		"the explicit re-arm AND the owed automatic exposure both emit")
	assert_true(exposures[1].event_id ~= exposures[2].event_id,
		"distinct arms derive distinct occurrence IDs")

	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 2)
end

local function test_shutdown_sweeps_owed_exposure_after_flush()
	reset()
	local client = granted_client({ buffer_size = 2 })
	-- End the session before shutdown: session_end tracks its own event,
	-- which a deliberately FULL queue would reject, failing shutdown for
	-- reasons this test is not about. The filler goes FIRST: an event after
	-- an end opens the next session, which shutdown would then have to end.
	assert_true(client:track("filler"))
	assert_true(client:track("filler-two"))

	-- The assignment applies under a FULL queue: the exposure is owed, and
	-- no update() runs again before exit.
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- Shutdown's final flush frees the room: the owed fact must be swept
	-- and delivered with the teardown, not lost with the process.
	next_status = 202
	next_response_body = nil
	assert_true(client:shutdown())
	local published = {}
	for i = 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			local body = json.decode(requests[i].body)
			for j = 1, #(body.events or {}) do
				if body.events[j].event_name == "experiment_exposure" then
					published[#published + 1] = body.events[j]
				end
			end
		end
	end
	assert_equal(#published, 1,
		"the owed exposure must ride a shutdown batch once the flush frees room")
	assert_equal(published[1].props.experiment_key, "exp-checkout")
	assert_equal(published[1].props.variant_key, "treatment")
end

-- ── regressions, part 6 ───────────────────────────────────────────────────────

local function test_shutdown_retries_owed_durable_drop()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- The kill's durable drop fails transiently, and the game shuts down
	-- before any further update() tick runs.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	state.fail_save = nil
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"the failed drop is still reload truth before shutdown")

	-- Shutdown retries the owed durable sync before teardown: the revoked
	-- assignment must not survive as reload truth.
	next_status = 202
	next_response_body = nil
	assert_true(client:shutdown())
	record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"shutdown must land the owed durable drop")

	next_status = 200
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a relaunch must not revive the killed assignment")
	restore()
end

local function test_owed_clear_demoted_before_ordinary_latch()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a")
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b")

	-- The real-subjects sentinel lands while the durable clear fails: the
	-- whole-record clear is OWED.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exp-a")
	state.fail_save = nil

	-- A fresh authorized assignment lands, then an ORDINARY 401 latches
	-- BEFORE any tick could run the owed-clear retry. The stale clear must
	-- not wipe the fresh assignment: the ordinary-latch canon retains the
	-- durable record, and the clear's reach is only what it still covers.
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-a", variant_key = "fresh" })
	fetch(client, "exp-a")
	next_status = 401
	next_response_body = json.encode({ error = "invalid runtime token" })
	fetch(client, "exp-b")
	client:update(0.016)
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-a"] ~= nil,
		"a stale owed clear must not wipe state written after it")
	assert_equal(record.entries["exp-a"].variant_key, "fresh")
	assert_nil(record.entries["exp-b"],
		"the sibling the sentinel still covers is dropped")
	restore()
end

local function test_clock_rollback_does_not_fence_refresh_write()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })

	-- The wall clock rolls BACK before a successful refresh: the write must
	-- supersede the stored record it replaces — a fenced write would leave
	-- the OLD variant as reload truth while memory serves the new one.
	socket.now = socket.now - 100
	next_response_body = assignment_body({ version = 4, variant_key = "control" })
	fetch(client, "exp-checkout", { age_band = "adult" })
	assert_equal(client:experiment_variant("exp-checkout"), "control")
	local record = storage.load_experiments(client.config)
	assert_equal(record.entries["exp-checkout"].variant_key, "control",
		"a clock rollback must not fence the refresh off the disk")
	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-checkout"), "control",
		"a relaunch serves the refreshed variant")
	restore()
end

local function test_stale_grammar_reject_does_not_remint()
	reset()
	local client = granted_client()
	local held = {}
	local hold_next = false
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if hold_next then
			hold_next = false
			held[#held + 1] = callback
			return true
		end
		return false
	end
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})

	-- An older request is in flight when a NEWER same-key response settles.
	hold_next = true
	local stale = nil
	client:fetch_experiment_assignment("exp-checkout", function(result)
		stale = result
	end)
	assert_equal(#held, 1)
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local subject_before = query_params(last_assignment_request().url).subject_key

	-- The stale grammar reject lands late: fenced out like any other stale
	-- outcome — no subject rotation, no entry wipe, no auto retry, and the
	-- one-shot re-mint budget survives.
	local requests_before = #assignment_requests()
	held[1](nil, nil, { status = 400, response = grammar_reject })
	assert_equal(#assignment_requests(), requests_before,
		"a fenced-out grammar reject must not auto-retry")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the settled assignment keeps serving")
	assert_true(stale.ok and stale.from_cache,
		"the stale caller receives the settled state")
	assert_equal(stale.error, "superseded")

	-- The budget was not consumed: a GENUINE grammar reject still re-mints.
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body({
				experiment_key = "exp-fresh", variant_key = "beta",
			}) })
		end
		return true
	end
	local result = fetch(client, "exp-fresh")
	responder = nil
	assert_true(result.ok and result.assigned,
		"a genuine grammar reject after the stale one still heals")
	local subject_after = query_params(last_assignment_request().url).subject_key
	assert_true(subject_after ~= subject_before,
		"the genuine reject re-mints the subject (budget was not consumed)")
end

-- ── regressions, part 7 ───────────────────────────────────────────────────────

local function test_owed_exposures_stay_session_scoped()
	reset()
	local restore = install_fake_sys_storage()
	local seed = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(seed, "exp-checkout", { age_band = "adult" })
	next_status = 202
	next_response_body = nil
	assert_true(seed:shutdown())

	-- A relaunch restores the assignment, and activity REALIZES the first
	-- session (lazily) with the exposure still owed. The host then rotates
	-- the session BEFORE the tick drains it: the genuine renewal must
	-- queue the second session's exposure BEHIND the first session's owed
	-- snapshot — each session's treatment gets its own fact and id, never
	-- an overwrite.
	next_status = 200
	local client = assert(sdk.new(config()))
	assert_true(client:track("warmup"))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_true(client:session_start())
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2,
		"both sessions' treatments get their own exposure fact")
	assert_true(exposures[1].event_id ~= exposures[2].event_id,
		"each session derives its own signed ID")

	-- And exactly those two.
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 2)
	restore()
end

local function test_ordinary_latch_preserves_owed_exposure()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- An ORDINARY 401 latches: serving stops, but the treatment already
	-- ran — its owed fact is about the past and must survive the latch,
	-- draining once the queue has room.
	next_status = 401
	next_response_body = json.encode({ error = "invalid runtime token" })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))

	next_status = 200
	next_response_body = nil
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the owed exposure for a treatment that ran must survive the latch")
	assert_equal(exposures[1].props.variant_key, "treatment")
	assert_nil(client:experiment_variant("exp-checkout"),
		"serving stays latched")
end

local function test_remint_preserves_owed_exposure_of_past_treatment()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- A grammar re-mint rotates the subject: the OLD subject's applied
	-- treatment is a past fact — its owed exposure survives the rotation
	-- (each fact carries its own server-minted fact key, never the subject
	-- id).
	local other_fact_key = "sfk1_" .. string.rep("c", 64)
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body({
				experiment_key = "exp-other",
				variant_key = "beta",
				subject_fact_key = other_fact_key,
			}) })
		end
		return true
	end
	extra_tests.fetch_apply(client, "exp-other")
	responder = nil

	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2,
		"the old subject's owed exposure AND the new subject's both emit")
	local seen = {}
	seen[exposures[1].props.assignment_key] = true
	seen[exposures[2].props.assignment_key] = true
	assert_true(seen[fixture_subject_fact_key] and seen[other_fact_key],
		"each fact carries its own server-minted fact key")
end

local function test_sentinel_discards_owed_exposures()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The real-subjects sentinel withdraws the assignments AND their
	-- subject-fact keys: unlike an ordinary latch, it discards owed
	-- exposure snapshots too — a withdrawn fact key must not egress after
	-- the platform flipped real subjects off.
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	next_status = 200
	next_response_body = nil
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"no exposure fact may egress a sentinel-withdrawn fact key")
end

local function test_cadence_remint_retry_carries_attributes()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { geo = "de" })
	local params = query_params(last_assignment_request().url)
	assert_equal(params.geo, "de")
	local subject_before = params.subject_key

	-- The cadence revalidation hits the grammar sentinel: the self-heal
	-- retry must carry the SAME attribute set with the new subject — the
	-- rotation cleared the cached entry the cadence read them from, and a
	-- targeted assignment retried un-targeted would drop as
	-- targeting_unmatched.
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body() })
		end
		return true
	end
	advance_seconds(400)
	client:update(0.016)
	responder = nil
	assert_equal(answers, 2, "the cadence fetch reminted and retried")
	local retry = query_params(last_assignment_request().url)
	assert_equal(retry.geo, "de",
		"the remint retry re-sends the rejected request's attributes")
	assert_true(retry.subject_key ~= subject_before, "with the new subject")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the self-heal reinstalls the assignment")
end

local function test_stale_scope_retry_after_does_not_park_revalidation()
	reset()
	local client = granted_client()
	local held = {}
	local hold_next = false
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if hold_next then
			hold_next = false
			held[#held + 1] = callback
			return true
		end
		return false
	end

	-- An old-subject request is in flight when a grammar reject on another
	-- experiment re-mints the subject.
	hold_next = true
	client:fetch_experiment_assignment("exp-slow", function() end)
	assert_equal(#held, 1)
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body({
				experiment_key = "exp-b",
			}) })
		end
		return true
	end
	local result = fetch(client, "exp-b")
	responder = nil
	assert_true(result.ok and result.assigned)

	-- The OLD subject's 429 lands late with a huge Retry-After: install
	-- discards it on the scope check, and the PACING must be discarded
	-- with it — not park the new subject's revalidation and kill checks.
	held[1](nil, nil, {
		status = 429,
		response = "",
		headers = { ["retry-after"] = "3600" },
	})
	local before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_true(#assignment_requests() > before,
		"a stale-scope Retry-After must not park the current subject's revalidation")
end

-- ── regressions, part 8 ───────────────────────────────────────────────────────

local function test_restored_exposure_migrates_to_first_session()
	reset()
	local restore = install_fake_sys_storage()
	local seed = granted_client()
	next_response_body = assignment_body()
	fetch(seed, "exp-checkout", { age_band = "adult" })
	next_status = 202
	next_response_body = nil
	assert_true(seed:shutdown())

	next_status = 200
	local client = assert(sdk.new(config()))
	assert_true(client:session_start())
	extra_tests.apply(client, "exp-checkout")
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the restored application emits exactly ONE fact into the first session")
	assert_equal(exposures[1].session_id, client.session_id,
		"attributed to the just-started session")

	-- And stays once-only.
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	restore()
end

local function test_permanent_400_drops_cached_assignment()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { geo = "de" })
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- The cadence revalidation answers a NON-grammar 400: permanent for
	-- this input set. The cached assignment fails closed — a durable drop
	-- — instead of serving stale forever while the cadence re-sends the
	-- same rejected input.
	next_status = 400
	next_response_body = json.encode({ error = "unsupported attribute value" })
	advance_seconds(400)
	client:update(0.016)
	assert_nil(client:experiment_variant("exp-checkout"),
		"a permanent 400 stops serving the cached assignment")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the drop is durable")

	-- The cadence stops re-asking for the dropped experiment.
	local before = #assignment_requests()
	next_status = 200
	next_response_body = nil
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), before)
	restore()
end

local function test_shutdown_captures_deferred_session_end_when_flush_cannot_send()
	reset()
	local restore, stores = install_fake_sys_storage()
	-- Mode B ingest (token provider) alongside Mode A remote config:
	-- the provider cannot supply a token, so the shutdown flush fails
	-- BEFORE moving anything out of the queue.
	local client = granted_client({
		buffer_size = 2,
		token_provider = function(callback)
			callback(nil, nil, "token_unavailable")
		end,
	})
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The queue is FULL and undeliverable; the spool durably captures it.
	-- Shutdown must evict the captured remnant so the deferred session end
	-- and the owed exposure can still enqueue — and be spooled in turn —
	-- instead of silently finalizing with the session active and neither
	-- fact captured anywhere.
	next_response_body = nil
	assert_true(client:shutdown(),
		"a durably captured queue must not block teardown")
	assert_equal(client.session_active, false,
		"the deferred session end completed")
	local names = {}
	local function collect(value)
		if type(value) ~= "table" then
			return
		end
		if type(value.event_name) == "string" then
			names[value.event_name] = true
		end
		for _, child in pairs(value) do
			collect(child)
		end
	end
	for _, record in pairs(stores) do
		collect(record)
	end
	assert_true(names["app.session_ended"],
		"the deferred session end is durably captured in the spool")
	assert_true(names["experiment_exposure"],
		"the owed exposure is durably captured in the spool")
	restore()
end

local function test_shutdown_completes_with_active_session_and_full_queue()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- Active session + FULL queue — the exact scenario that owes an
	-- exposure. session_end()'s queue_full must not short-circuit the
	-- shutdown housekeeping: the flush frees the room, the session end
	-- retries, the owed exposure sweeps, and teardown completes.
	next_status = 202
	next_response_body = nil
	assert_true(client:shutdown(),
		"a full queue with an active session must not fail shutdown")
	local names = {}
	for i = 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			local body = json.decode(requests[i].body)
			for j = 1, #(body.events or {}) do
				names[body.events[j].event_name] = true
			end
		end
	end
	assert_true(names["experiment_exposure"],
		"the owed exposure rides a shutdown batch")
	assert_true(names["app.session_ended"],
		"the deferred session end rides a shutdown batch")
end

-- ── stale answers, durable state and spool recovery ─────────────────────────

local function test_stale_auth_refusal_latches_and_halts_revalidation()
	reset()
	local client = granted_client()
	local held = {}
	local hold_next = false
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if hold_next then
			hold_next = false
			held[#held + 1] = callback
			return true
		end
		return false
	end

	-- An older request is in flight when a NEWER same-key success settles.
	hold_next = true
	local stale = nil
	client:fetch_experiment_assignment("exp-checkout", function(result)
		stale = result
	end)
	assert_equal(#held, 1)
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	responder = nil

	-- Authorization governs the plane even after a newer same-key answer.
	held[1](nil, nil, {
		status = 401,
		response = json.encode({ error = "invalid runtime token" }),
	})
	assert_true(not stale.ok and stale.error == "unauthorized",
		"the delayed authorization refusal reaches its caller")
	assert_nil(client:experiment_variant("exp-checkout"), "the plane stops serving")

	-- Revalidation stays halted until a fresh authorized host fetch.
	local before = #assignment_requests()
	next_response_body = assignment_body()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), before, "the authorization latch halts cadence")
	assert_true(fetch(client, "exp-checkout").assigned)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment", "a fresh answer reauthorizes")
end

local function test_credential_swap_scopes_the_cache()
	reset()
	local restore = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	fetch(first, "exp-checkout", { age_band = "adult" })
	assert_equal(first:experiment_variant("exp-checkout"), "treatment")

	-- The scope carries a credential FINGERPRINT — never the raw key.
	local record = storage.load_experiments(first.config)
	assert_nil(record.scope:find("sp_ingest_publishable_key", 1, true),
		"the raw key must never appear in the scope")
	assert_match(record.scope, "%x%x%x%x%x%x%x%x$")

	-- An IN-PLACE key swap (same workspace/app/environment) is another
	-- tenant's plane: the previous tenant's cached assignment and its
	-- subject-fact key must be a safe scope-miss, never served.
	local swapped = assert(sdk.restart(first, config({ publishable_key = "sp_ingest_publishable_key_b" })))
	assert_nil(swapped:experiment_variant("exp-checkout"),
		"a swapped credential must not serve the previous tenant's cache")

	-- The ORIGINAL credential still restores its own record.
	local back = assert(sdk.restart(swapped, config()))
	assert_equal(back:experiment_variant("exp-checkout"), "treatment")
	restore()
end

local function test_mismatched_experiment_key_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A 200 whose body names ANOTHER experiment (routing/proxy confusion)
	-- is malformed — serve-stale transient — never installed under the
	-- requested key.
	next_response_body = assignment_body({
		experiment_key = "exp-other",
		variant_key = "beta",
		version = 9,
	})
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"a mismatched body serves the cached entry as a transient")
	assert_equal(result.error, "malformed_response")
	assert_equal(result.variant_key, "treatment")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"nothing installs from another experiment's payload")
	assert_nil(client:experiment_variant("exp-other"))
end

local function test_unknown_not_assigned_reason_clears_assignment()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- Future reason strings install the not-assigned answer as unknown.
	next_response_body = not_assigned_body("mystery_gate")
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and not result.assigned and not result.from_cache)
	assert_equal(result.reason, "unknown")
	assert_nil(client:experiment_variant("exp-checkout"))

	-- The known vocabulary still drops.
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))
end

local function test_failed_sentinel_clear_never_resurrects_serving()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- The sentinel lands while the durable clear keeps failing: the
	-- withdrawn assignment stays on DISK for the moment, but serving must
	-- never resurrect from the stale disk record while the clear is owed.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"the withdrawn record is still on disk while the clear is owed")

	-- Owed-clear retry ticks READ the disk: no resurrection.
	client:update(0.016)
	client:update(0.016)
	assert_nil(client:experiment_variant("exp-checkout"),
		"owed-clear retries must never resurrect serving from the stale record")

	-- Storage recovers: the clear lands and a relaunch serves nothing.
	state.fail_save = nil
	client:update(0.016)
	next_status = 200
	next_response_body = nil
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the landed clear leaves nothing to restore")
	restore()
end

-- ── regressions, part 10 ──────────────────────────────────────────────────────

local function test_non_string_reason_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A PRESENT but non-string reason must not coerce into the "absent"
	-- vocabulary entry and execute a drop: malformed serve-stale.
	next_response_body = extra_tests.served_body(json.encode({
		version = 3,
		assigned = false,
		reason = 123,
		boundary = { assignment_unit = "client_id" },
	}))
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"a non-string reason must not drop the cached assignment")

	-- A genuinely ABSENT reason (the traffic-gate miss) still drops.
	next_response_body = not_assigned_body(nil)
	fetch(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"))
end

local function test_sibling_write_lands_owed_drops()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b", { age_band = "adult" })

	-- exp-a's kill fails to persist: the drop is OWED and the disk record
	-- still carries the killed assignment.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-a", { age_band = "adult" })
	state.fail_save = nil
	local record = storage.load_experiments(client.config)
	assert_true(record.entries["exp-a"] ~= nil,
		"the failed drop leaves the entry on disk for the moment")

	-- A later SUCCESSFUL write for the sibling carries the owed drop with
	-- it: the record is ONE file, and an exit before the next tick must
	-- not leave the killed sibling as reload truth.
	next_response_body = assignment_body({
		experiment_key = "exp-b",
		variant_key = "beta",
		version = 4,
	})
	fetch(client, "exp-b", { age_band = "adult" })
	record = storage.load_experiments(client.config)
	assert_nil(record.entries["exp-a"],
		"a successful sibling write must land the owed drop")
	assert_equal(record.entries["exp-b"].variant_key, "beta")

	-- The swept drop SETTLED: a relaunch serves only the sibling.
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-a"))
	assert_equal(relaunch:experiment_variant("exp-b"), "beta")
	restore()
end

local function test_grammar_400_after_spent_budget_drops_entry()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 200, response = assignment_body() })
		end
		return true
	end
	-- The first grammar reject spends the one-shot budget; its retry
	-- installs the assignment for the fresh subject.
	local result = fetch(client, "exp-checkout")
	responder = nil
	assert_true(result.ok and result.assigned)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A LATER grammar reject with the budget spent is a permanent 400 for
	-- this subject: the cached assignment fails closed — a durable drop —
	-- instead of serving indefinitely against it.
	next_status = 400
	next_response_body = grammar_reject
	local rejected = fetch(client, "exp-checkout")
	assert_equal(rejected.ok, false)
	assert_equal(rejected.error, "bad_request")
	assert_nil(client:experiment_variant("exp-checkout"),
		"a budget-exhausted grammar 400 must stop serving")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the drop is durable")
	restore()
end

local function test_mismatched_app_or_environment_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A 200 echoing ANOTHER app is another scope's payload: malformed
	-- serve-stale, never an install (or drop) under this cache scope.
	next_response_body = assignment_body({
		app_key = "app-other",
		variant_key = "beta",
		version = 9,
	})
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- Same for a mismatched environment.
	next_response_body = assignment_body({
		environment_key = "prod-other",
		variant_key = "beta",
		version = 9,
	})
	result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"another environment's payload must never install")
end

-- ── regressions, part 11 ──────────────────────────────────────────────────────

local function test_non_string_scope_echo_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A PRESENT but non-string scope echo must never "agree with the
	-- request" by type accident: malformed serve-stale.
	next_response_body = extra_tests.served_body(json.encode({
		experiment_key = 123,
		version = 9,
		assigned = true,
		assignment_key = "asgn_" .. string.rep("d", 32),
		variant_key = "beta",
		boundary = { assignment_unit = "client_id" },
	}))
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache)
	assert_equal(result.error, "malformed_response")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"a wrong-typed echo must not install")
end

local function test_owed_drop_lands_against_retired_scope()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- The kill's durable drop fails: OWED, decided under the CURRENT scope.
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	state.fail_save = nil

	-- A grammar reject on ANOTHER experiment re-mints the subject (its
	-- retry answers 404 — nothing installs, no new-scope write happens).
	-- The owed drop's scope is now RETIRED, but the kill must still land
	-- against the retired record: a failed subject persist could put the
	-- old subject back at the next launch and resurrect it.
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 404, response = "" })
		end
		return true
	end
	fetch(client, "exp-other")
	responder = nil

	client:update(0.016)
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the owed kill must land against the retired scope's record")
	restore()
end

local function test_rotation_cancels_owed_writes()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A refresh write fails (owed), then the subject re-mints: the write's
	-- source data dies with the rotation — the retired record is never
	-- RESHAPED from another subject's memory (the owed version-4 refresh
	-- must not land), and the remint's own DECISIVE old-scope drops clean
	-- it instead: the server rejected the subject's grammar, so a failed
	-- identity persist must not let a relaunch under the restored old
	-- subject serve the rejected subject's assignments. (Flipped from the
	-- earlier "keeps its last durable state" pin — the tombstone
	-- rule supersedes it.)
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	advance_seconds(2)
	next_response_body = assignment_body({ version = 4, variant_key = "control" })
	fetch(client, "exp-checkout")
	state.fail_save = nil

	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = grammar_reject })
		else
			callback(nil, nil, { status = 404, response = "" })
		end
		return true
	end
	fetch(client, "exp-other")
	responder = nil

	client:update(0.016)
	client:update(0.016)
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the remint's decisive old-scope drops clean the retired record")
	restore()
end

local function test_sibling_save_folds_owed_writes()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })
	next_response_body = assignment_body({ experiment_key = "exp-b", variant_key = "beta" })
	fetch(client, "exp-b", { age_band = "adult" })

	-- exp-a's refresh write fails (owed; the tombstone save fails too, so
	-- the SUPERSEDED variant stays reload truth for the moment).
	state.fail_save = function(path)
		return fail_experiment_saves(path)
	end
	advance_seconds(2)
	next_response_body = assignment_body({
		experiment_key = "exp-a",
		version = 4,
		variant_key = "fresh",
	})
	fetch(client, "exp-a", { age_band = "adult" })
	state.fail_save = nil
	local record = storage.load_experiments(client.config)
	assert_equal(record.entries["exp-a"].variant_key, "treatment",
		"the superseded variant is reload truth until something saves")

	-- A successful save for the SIBLING (exp-b's kill) folds exp-a's owed
	-- refreshed write with it: an exit before the retry tick must not
	-- reload the superseded variant.
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-b", { age_band = "adult" })
	record = storage.load_experiments(client.config)
	assert_equal(record.entries["exp-a"].variant_key, "fresh",
		"a successful sibling save must fold the owed refreshed write")
	assert_nil(record.entries["exp-b"])
	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-a"), "fresh")
	restore()
end

local function test_shutdown_fails_when_housekeeping_events_cannot_persist()
	reset()
	local client = granted_client({ buffer_size = 2, spool_enabled = false })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The FIRST shutdown flush drains fine; the HOUSEKEEPING flush (the
	-- deferred session end + owed exposure) hits a transient 500, and with
	-- the spool disabled nothing captures it durably: shutdown must stay
	-- retryable — never silently finalize over the just-queued facts.
	local fail_housekeeping = true
	responder = function(url, _, callback)
		if not url:find("/v1/events:batch", 1, true) then
			return false
		end
		local body = requests[#requests].body or ""
		if fail_housekeeping
			and (body:find("experiment_exposure", 1, true)
				or body:find('"event_name":"app.session_ended"', 1, true)) then
			callback(nil, nil, { status = 500, response = "" })
			return true
		end
		return false
	end
	local ok = client:shutdown()
	assert_equal(ok, false,
		"neither sent nor spooled: shutdown must stay retryable")
	assert_equal(client.initialized, true,
		"the client stays alive for a host retry")

	-- The transient clears: the retried shutdown delivers and finalizes.
	fail_housekeeping = false
	assert_true(client:shutdown())
	responder = nil
	assert_equal(client.initialized, false)
end

local function test_restored_attributes_renormalize_before_revalidation()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { geo = "de", age_band = "adult" })
	next_status = 202
	next_response_body = nil
	assert_true(client:shutdown())

	-- Poison the stored attributes the way a corrupt or older-build record
	-- could: a reserved name, an out-of-vocabulary name, and an overlong
	-- value. Only the vocabulary-valid pair may ride the revalidation.
	local record = storage.load_experiments(config(nil, true))
	record.entries["exp-checkout"].attributes = {
		{ name = "experiment_key", value = "evil-key" },
		{ name = "not_in_vocabulary", value = "x" },
		{ name = "geo", value = "de" },
		{ name = "age_band", value = "adult" },
		{ name = "user_segment", value = string.rep("v", 600) },
	}
	assert_true(storage.save_experiments(config(nil, true), record))

	next_status = 200
	local relaunch = assert(sdk.new(config()))
	assert_equal(relaunch:experiment_variant("exp-checkout"), "treatment")
	next_response_body = assignment_body()
	relaunch:update(0.016)
	local before = #assignment_requests()
	advance_seconds(400)
	relaunch:update(0.016)
	assert_true(#assignment_requests() > before,
		"the revalidation must actually fire")
	local params, order = query_params(last_assignment_request().url)
	assert_equal(params.experiment_key, "exp-checkout",
		"a poisoned reserved name must not reshape the request")
	assert_equal(params.geo, "de", "the vocabulary-valid pair survives")
	assert_nil(params.not_in_vocabulary)
	assert_nil(params.user_segment, "overlong values degrade to absence")
	local occurrences = 0
	for i = 1, #order do
		if order[i] == "experiment_key" then
			occurrences = occurrences + 1
		end
	end
	assert_equal(occurrences, 1, "exactly one experiment_key parameter")
	restore()
end

local function test_consent_purge_discards_dead_owed_exposures()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The assignment is KILLED (its owed snapshot survives the drop — the
	-- facts-about-the-past retention), then consent is REVOKED: the purge
	-- discards the unpublished fact. A re-grant must never publish a
	-- treatment the server already killed.
	next_response_body = not_assigned_body("kill_switch")
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	client:update(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"a purged owed exposure for a dead assignment must never publish")
end

local function test_owed_exposure_keeps_original_session_identity()
	reset()
	local client = granted_client({ buffer_size = 4 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	assert_true(client:track("filler-c"))
	assert_true(client:track("filler-d"))
	local first_session = client.session_id
	assert_true(first_session ~= nil)
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The queue drains and the host RENEWS the session before the owed
	-- fact does: the late drain rides the session the treatment APPLIED
	-- in; the renewal's own exposure rides the new session.
	assert_true(client:flush({ include_summaries = false }))
	assert_true(client:session_start())
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2)
	assert_equal(exposures[1].session_id, first_session,
		"the owed exposure keeps the session it applied in")
	assert_equal(exposures[2].session_id, client.session_id,
		"the renewal's exposure rides the new session")
	assert_true(exposures[1].event_id ~= exposures[2].event_id)
end

local function test_shutdown_buffer_one_drains_owed_exposure_after_session_end()
	reset()
	-- buffer_size = 1 (a valid config): after the first flush, EVERY freed
	-- slot fits exactly one owed item — the deferred session end must not
	-- consume the only slot and cost the owed exposure its fact.
	local client = granted_client({ buffer_size = 1 })
	assert_true(client:session_start())
	assert_equal(#client.queue.items, 1, "session_started fills the whole queue")
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"the full queue leaves the exposure owed")
	-- The assignment is then DROPPED (404): the owed fact survives, but a
	-- relaunch would NOT re-arm it from the durable cache — shutdown is its
	-- only exit. Exactly the fatal flavor of the loop-less housekeeping.
	next_status = 404
	next_response_body = nil
	extra_tests.fetch_apply(client, "exp-checkout")
	next_status = 200

	assert_true(client:shutdown(), "shutdown completes by looping the housekeeping")
	local exposure_sent = false
	for i = 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and type(requests[i].body) == "string"
			and requests[i].body:find("experiment_exposure", 1, true) then
			exposure_sent = true
		end
	end
	assert_true(exposure_sent,
		"the owed exposure must be delivered before teardown, not dropped")
end

local function test_sibling_client_adopts_persisted_subject()
	reset()
	-- This client predates an external process's subject mint and must adopt it.
	seed_granted_consent()
	local b = assert(sdk.new(config()))
	local minted = experiments.mint_subject_id()
	assert_true(storage.save(storage_scope, { consent_analytics = "granted", experiments_client_id = minted }))
	assert_match(minted, subject_grammar)
	next_response_body = assignment_body()
	fetch(b, "exp-checkout")
	local adopted = query_params(last_assignment_request().url).subject_key
	assert_equal(adopted, minted,
		"the client must fetch under the externally persisted subject")
	assert_equal(storage.load(storage_scope).experiments_client_id, minted,
		"one install converges on one persisted subject id")
end

local function test_owed_exposure_keeps_original_anonymous_id_and_timestamp()
	reset()
	local clock_mod = require "shardpilot.clock"
	local client = granted_client({ buffer_size = 4 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	assert_true(client:track("filler-c"))
	assert_true(client:track("filler-d"))
	local ts_before_arm = clock_mod.iso_utc()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	local ts_after_arm = clock_mod.iso_utc()
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The queue drains, TIME PASSES, and the anonymous id ROTATES before
	-- the owed fact does: the late drain rides the identity of the moment
	-- the treatment applied — its own anonymous id and timestamp — while
	-- fresh events ride the rotated identity.
	assert_true(client:flush({ include_summaries = false }))
	advance_seconds(120)
	assert_true(client:set_anonymous_id("anon-rotated"))
	client:update(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	assert_equal(exposures[1].anonymous_id, "anon-client",
		"the owed exposure keeps the anonymous id it applied under")
	assert_true(ts_before_arm <= exposures[1].event_ts
		and exposures[1].event_ts <= ts_after_arm,
		"the owed exposure keeps the timestamp of the apply moment")
	assert_true(client:track("post-rotation"))
	assert_equal(queued_events(client, "post-rotation")[1].anonymous_id,
		"anon-rotated", "fresh events ride the rotated identity")
end

local function test_persist_spools_owed_exposure_fact()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client({ buffer_size = 4 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	assert_true(client:track("filler-c"))
	assert_true(client:track("filler-d"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	-- The queue drains; the host's focus-loss listener fires persist()
	-- BEFORE any tick sweeps the owed fact. The app-may-die snapshot must
	-- capture it: the sweep enqueues the fact and the spool write below
	-- carries it — an OS kill right after persist() loses nothing.
	assert_true(client:flush({ include_summaries = false }))
	assert_true(client:persist())
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"persist sweeps the owed fact into the queue (its normal emission)")
	local spooled = false
	for path, record in pairs(stores) do
		if path:sub(-#"-spool") == "-spool"
			and json.encode(record):find("experiment_exposure", 1, true) then
			spooled = true
		end
	end
	assert_true(spooled, "the spool snapshot must capture the owed exposure")
	restore()
	storage.reset()
end

local function test_persist_reports_uncaptured_experiment_state()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client({ buffer_size = 4 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	assert_true(client:track("filler-c"))
	assert_true(client:track("filler-d"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")

	-- The queue is STILL full: the sweep cannot capture the owed fact, so
	-- persist must not claim the app-may-die snapshot is safe.
	local ok, err = client:persist()
	assert_equal(ok, false)
	assert_equal(err, "experiments_pending")

	-- Drain and let the fact through; then an owed DURABLE sync (a kill
	-- drop whose cache write keeps failing) must equally fail the claim —
	-- an OS kill would leave the revoked assignment as reload truth.
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	assert_true(client:persist(), "a captured snapshot reports success")
	state.fail_save = fail_experiment_saves
	next_response_body = not_assigned_body("kill_switch")
	extra_tests.fetch_apply(client, "exp-checkout")
	local drop_ok, drop_err = client:persist()
	assert_equal(drop_ok, false)
	assert_equal(drop_err, "experiments_pending")
	state.fail_save = nil
	assert_true(client:persist(),
		"the recovered store lands the drop and the snapshot is safe")
	local record = storage.load_experiments(config(nil, true))
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the kill drop reached the disk")
	restore()
	storage.reset()
end

local function test_owed_clear_retry_preserves_sibling_fresh_write()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	seed_granted_consent()
	local a = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(a, "exp-checkout")

	-- The real-subjects sentinel lands while the experiments store cannot
	-- write: the whole-record clear is OWED. A same-app sibling then
	-- persists FRESH authorized state. The retry must remove only what the
	-- sentinel covered — never the sibling's newer record.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout")
	state.fail_save = nil
	next_status = 200
	advance_seconds(5)
	extra_tests.external_assignment(a, "exp-onboarding", { experiment_key = "exp-onboarding" })

	a:update(0.016)
	local record = storage.load_experiments(config(nil, true))
	assert_true(record ~= nil, "the sibling's record must survive the retry")
	assert_true(record.entries["exp-onboarding"] ~= nil,
		"the sibling's post-sentinel assignment survives the owed clear")
	assert_nil(record.entries["exp-checkout"],
		"the state the sentinel withdrew is gone")
	a:update(0.016)
	record = storage.load_experiments(config(nil, true))
	assert_true(record ~= nil and record.entries["exp-onboarding"] ~= nil,
		"the settled clear must not re-run against the sibling's record")
	restore()
	storage.reset()
end

local function test_owed_clear_demotion_preserves_fresh_disk_entry()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	seed_granted_consent()
	local a = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(a, "exp-checkout")

	-- Owed sentinel clear (as above), then a sibling persists a fresh
	-- OTHER experiment, then THIS instance reinstalls its own key: the
	-- install-time demotion walks the disk record and must leave the
	-- sibling's post-sentinel entry alone — only covered state drops.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout")
	state.fail_save = nil
	next_status = 200
	advance_seconds(5)
	extra_tests.external_assignment(a, "exp-onboarding", { experiment_key = "exp-onboarding" })

	next_response_body = assignment_body()
	fetch(a, "exp-checkout")
	local record = storage.load_experiments(config(nil, true))
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"the reinstalled assignment is on disk")
	assert_true(record.entries["exp-onboarding"] ~= nil,
		"the demotion must not drop the sibling's fresher entry")
	a:update(0.016)
	record = storage.load_experiments(config(nil, true))
	assert_true(record.entries["exp-onboarding"] ~= nil,
		"no owed drop may linger against the sibling's fresher entry")
	restore()
	storage.reset()
end

local function test_transient_serve_requires_matching_attributes()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	local first = fetch(client, "exp-checkout", { geo = "US" })
	assert_true(first.ok and first.assigned)

	-- Targeting is server-evaluated and the cache stores the attribute set
	-- it was evaluated under: during an outage, a request carrying a
	-- DIFFERENT set gets the closed transient failure — never a variant
	-- whose targeting condition the new context may not match.
	next_status = 503
	next_response_body = nil
	local mismatched = fetch(client, "exp-checkout", { geo = "CA" })
	assert_equal(mismatched.ok, false,
		"a geo=CA request must not serve the geo=US-evaluated cache")
	assert_true(not mismatched.from_cache)
	assert_equal(mismatched.error, "transient_503")
	local empty = fetch(client, "exp-checkout")
	assert_equal(empty.ok, false,
		"an attribute-less request is a different targeting context")
	local matched = fetch(client, "exp-checkout", { geo = "US" })
	assert_equal(matched.ok, true, "the SAME context still serves stale")
	assert_equal(matched.from_cache, true)
	assert_equal(matched.variant_key, "treatment")
	next_status = 200
end

local function test_stale_inflight_sentinel_preserves_sibling_write()
	reset()
	seed_granted_consent()
	local a = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(a, "exp-checkout")

	-- The sentinel answer is held IN FLIGHT while a sibling client lands a
	-- fresh authorized assignment: the flag flipped back on after the
	-- sentinel was served, so the sibling's write is the newer server
	-- truth. The clear's SUCCESS path must partition by its dispatch-bound
	-- stamp — withdrawing only what predates the request — not wipe the
	-- whole record.
	local held = nil
	responder = function(url, method, callback)
		if held == nil
			and url:find("/experiments/assignment", 1, true)
			and url:find("experiment_key=exp-checkout", 1, true) then
			held = callback
			return true
		end
	end
	a:fetch_experiment_assignment("exp-checkout", nil, function() end)
	assert_true(held ~= nil, "the sentinel response must be held in flight")
	responder = nil
	advance_seconds(5)
	extra_tests.external_assignment(a, "exp-onboarding", { experiment_key = "exp-onboarding" })

	held(nil, nil, { status = 403, response = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	}) })
	local record = storage.load_experiments(config(nil, true))
	assert_true(record ~= nil,
		"the successful clear must not wipe the whole shared record")
	assert_true(record.entries["exp-onboarding"] ~= nil,
		"the sibling's post-sentinel write survives the clear")
	assert_nil(record.entries["exp-checkout"],
		"the state the sentinel covered is withdrawn")
end

local function test_condemned_record_refused_after_restart()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	seed_granted_consent()
	local a = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(a, "exp-checkout")

	-- The sentinel clear cannot land (the record file's writes fail); the
	-- condemnation is persisted in the sidecar marker. A RESTART must
	-- refuse the withdrawn record — no serving, not even stale — instead
	-- of serving it until the first probe; the first tick after storage
	-- recovers lands the clear and retires the marker.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout")
	next_status = 200
	local b = assert(sdk.restart(a, config()))
	next_status = 503
	next_response_body = nil
	local stale = fetch(b, "exp-checkout")
	assert_equal(stale.ok, false,
		"a condemned record must not serve after a restart, even stale")
	assert_true(not stale.from_cache)
	next_status = 200
	state.fail_save = nil
	b:update(0.016)
	local record = storage.load_experiments(config(nil, true))
	assert_true(record == nil or record.entries["exp-checkout"] == nil,
		"the recovered store lands the owed clear")
	assert_nil(storage.load_experiments_clear(config(nil, true)),
		"the landed clear retires its condemnation marker")
	restore()
	storage.reset()
end

local function test_condemned_survivor_restores_and_converges()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	seed_granted_consent()
	local a = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(a, "exp-checkout", { age_band = "adult" })
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout", { age_band = "adult" })
	next_status = 200
	state.fail_save = nil
	advance_seconds(5)

	-- Restart under the condemnation: the covered entry must not restore,
	-- and a fresh authorized install then supersedes the whole-record form
	-- — the demotion retires the marker and the combined save converges
	-- the covered key out while the fresh entry stays.
	local b = assert(sdk.restart(a, config()))
	next_status = 503
	next_response_body = nil
	local stale = fetch(b, "exp-checkout", { age_band = "adult" })
	assert_equal(stale.ok, false, "condemned entries must not restore")
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-onboarding" })
	fetch(b, "exp-onboarding", { age_band = "adult" })
	local record = storage.load_experiments(config(nil, true))
	assert_true(record ~= nil and record.entries["exp-onboarding"] ~= nil,
		"the fresh authorized install persists")
	assert_nil(record.entries["exp-checkout"],
		"the covered key converges out with the demoted clear")
	assert_nil(storage.load_experiments_clear(config(nil, true)),
		"the authorized install disproves the sentinel state and retires the marker")
	local c = assert(sdk.restart(b, config()))
	next_status = 503
	next_response_body = nil
	local kept = fetch(c, "exp-onboarding", { age_band = "adult" })
	assert_equal(kept.ok, true, "the survivor serves normally after the next restart")
	assert_equal(kept.from_cache, true)
	next_status = 200
	restore()
	storage.reset()
end

local function test_sibling_adopts_after_corrupt_subject_heals()
	reset()
	-- The captured subject is invalid; an external writer heals it before fetch.
	storage.save(storage_scope, { consent_analytics = "granted", experiments_client_id = "not-wire-valid" })
	local b = assert(sdk.new(config()))
	local healed = experiments.mint_subject_id()
	assert_true(storage.save(storage_scope, { consent_analytics = "granted", experiments_client_id = healed }))
	assert_match(healed, subject_grammar)
	next_response_body = assignment_body()
	fetch(b, "exp-checkout")
	local adopted = query_params(last_assignment_request().url).subject_key
	assert_equal(adopted, healed,
		"the client must adopt the externally healed subject, not re-mint over it")
	assert_equal(storage.load(storage_scope).experiments_client_id, healed)
end

local function test_migrated_snapshot_keeps_apply_identity_through_session_start()
	reset()
	local restore, stores = install_fake_sys_storage()
	local seed_client = granted_client()
	next_response_body = assignment_body()
	fetch(seed_client, "exp-checkout", { age_band = "adult" })

	local clock_mod = require "shardpilot.clock"
	local ts_low = clock_mod.iso_utc()
	local client = assert(sdk.restart(seed_client, config()))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	local applied_session = client.session_id
	local ts_high = clock_mod.iso_utc()
	advance_seconds(120)
	assert_true(client:set_anonymous_id("anon-rotated"))
	assert_true(client:session_start())
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	assert_equal(exposures[1].anonymous_id, "anon-client",
		"the migrated snapshot keeps the application-moment anonymous id")
	assert_true(ts_low <= exposures[1].event_ts
		and exposures[1].event_ts <= ts_high,
		"the migrated snapshot keeps the application-moment timestamp")
	assert_equal(exposures[1].session_id, applied_session,
		"and belongs to the first real session")
	restore()
	storage.reset()
end

local function test_mode_b_rotation_blocked_while_exposure_owed()
	reset()
	seed_granted_consent()
	-- Mode B analytics (token_provider) + the publishable publishable_key for
	-- remote config: a valid dual-credential configuration. Owed exposure
	-- snapshots hold the OLD anon identity outside the queue, so a flushed
	-- queue must not admit rotation while one is owed — the later sweep
	-- would send an old-anon fact under a token minted for the new anon.
	local client = assert(sdk.new(config({
		buffer_size = 4,
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
	})))
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	assert_true(client:track("filler-c"))
	assert_true(client:track("filler-d"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_true(client:flush({ include_summaries = false }))
	assert_equal(#client.queue.items, 0, "the queue itself is drained")
	local ok, err = client:set_anonymous_id("anon-rotated")
	assert_equal(ok, false,
		"owed old-anon exposures must block Mode B rotation like queued work")
	assert_equal(err, "events_pending")
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	assert_true(client:set_anonymous_id("anon-rotated"),
		"rotation proceeds once the owed fact drained")
end

local function test_application_after_grant_pins_identity()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	client.experiments:tick(0.016)
	assert_true(client:flush({ include_summaries = false }))

	local clock_mod = require "shardpilot.clock"
	assert_true(client:set_consent(false))
	advance_seconds(120)
	assert_true(client:set_anonymous_id("anon-rotated"))
	local ts_low = clock_mod.iso_utc()
	assert_true(client:set_consent(true))
	assert_true(not client.experiments:has_owed_exposures(), "grant is not application")
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	local ts_high = clock_mod.iso_utc()
	advance_seconds(5)
	assert_true(client:track("after_regrant"))
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	assert_equal(exposures[1].anonymous_id, "anon-rotated",
		"the re-emitted exposure carries the serving-resumed identity")
	assert_true(ts_low <= exposures[1].event_ts
		and exposures[1].event_ts <= ts_high,
		"and the grant-moment timestamp, never the denied period's")
end

local function test_transient_pacing_shortens_next_revalidation()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local base = #assignment_requests()

	-- The cadence fires and meets a 503 carrying a SHORT Retry-After: the
	-- window must shorten the next attempt — the cadence deadline was
	-- re-armed a full interval out at dispatch, and without the pull-down
	-- the 5 s window is dead code swallowed by the 300 s cadence.
	next_status = 503
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "5" }
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1, "the cadence fired once")
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1,
		"inside the server window nothing fires")
	next_status = 200
	next_response_body = assignment_body()
	next_response_headers = nil
	advance_seconds(10)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 2,
		"past the SHORT window the retry fires — not after the full cadence")
end

local function test_denied_restore_arms_intent_and_exposes_at_grant_identity()
	reset()
	local restore, stores = install_fake_sys_storage()
	local seed_client = granted_client()
	next_response_body = assignment_body()
	fetch(seed_client, "exp-checkout", { age_band = "adult" })

	-- Restart with a persisted DENIED consent: the restored assignment is
	-- not being served (getters are consent-gated), so its exposure must
	-- arm as INTENT — a construction-time snapshot would stamp the future
	-- fact with the denied period's timestamp/identity. When consent is
	-- granted mid-session, the fact materializes with the grant moment's.
	local identity = storage.load(storage_scope)
	identity.consent_analytics = "denied"
	storage.save(storage_scope, identity)
	local clock_mod = require "shardpilot.clock"
	local client = assert(sdk.restart(seed_client, config()))
	advance_seconds(120)
	assert_true(client:set_anonymous_id("anon-rotated"))
	local ts_low = clock_mod.iso_utc()
	assert_true(client:set_consent(true))

	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"the grant-moment snapshot waits for the first real session")
	assert_true(client:session_start())
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	local ts_high = clock_mod.iso_utc()
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	assert_equal(exposures[1].anonymous_id, "anon-rotated",
		"the restored exposure carries the grant-moment identity")
	assert_equal(exposures[1].session_id, client.session_id,
		"attributed to the first real session")
	assert_true(ts_low <= exposures[1].event_ts
		and exposures[1].event_ts <= ts_high,
		"and the grant-moment timestamp, never the denied launch's")
	restore()
	storage.reset()
end

local function test_retryable_sweep_attempts_do_not_count_as_drops()
	reset()
	local client = granted_client({ buffer_size = 4 })
	assert_true(client:track("filler-a"))
	assert_true(client:track("filler-b"))
	assert_true(client:track("filler-c"))
	assert_true(client:track("filler-d"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")

	-- The owed exposure meets the full queue at the install sweep and at
	-- every tick until room exists: each refusal is RETRYABLE (the
	-- snapshot stays armed), so none of the attempts may count as a
	-- dropped event — the fact eventually delivers.
	client.experiments:tick(0.016)
	client.experiments:tick(0.016)
	assert_equal(client:snapshot().dropped, 0,
		"retryable owed-exposure attempts are not drops")
	assert_true(client:flush({ include_summaries = false }))
	client.experiments:tick(0.016)
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"the owed fact delivers once room exists")
	assert_equal(client:snapshot().dropped, 0,
		"a delivered fact never counted as dropped")
end

local function test_sentinel_clear_never_condemns_foreign_scope()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	seed_granted_consent()
	-- A staging-scope client persists its assignment; a develop-scope
	-- client then meets the real-subjects sentinel. The record file is
	-- shared per app, but the sentinel condemns ONLY the scope it was
	-- decided for — the staging entries (older-stamped by definition)
	-- must survive both the immediate clear and any later condemnation.
	local b = assert(sdk.new(config({ environment_key = "staging" })))
	next_response_body = assignment_body({ environment_key = "staging" })
	fetch(b, "exp-checkout", { age_band = "adult" })
	local a = assert(sdk.restart(b, config()))
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout", { age_band = "adult" })
	next_status = 200
	local record = storage.load_experiments(config({ environment_id = "staging" }, true))
	assert_true(record ~= nil and record.entries["exp-checkout"] ~= nil,
		"another scope's record must survive the sentinel's clear")
	assert_nil(storage.load_experiments_clear(config(nil, true)),
		"the foreign-scope clear settles without leaving a marker")

	-- Same collision with the record store FAILING: the scope check must
	-- settle the clear before any stamp-only condemnation can be minted,
	-- so a staging restart still restores and serves its entries.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout", { age_band = "adult" })
	next_status = 200
	state.fail_save = nil
	assert_nil(storage.load_experiments_clear(config(nil, true)),
		"no marker may condemn a record the clear's scope does not own")
	local b2 = assert(sdk.restart(a, config({ environment_key = "staging" })))
	next_status = 503
	next_response_body = nil
	local stale = fetch(b2, "exp-checkout", { age_band = "adult" })
	assert_equal(stale.ok, true)
	assert_equal(stale.from_cache, true,
		"the foreign scope's restart serves its own retained assignment")
	next_status = 200
	restore()
	storage.reset()
end

local function test_marker_survives_demotion_until_drops_durable()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	seed_granted_consent()
	local a = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(a, "exp-checkout")
	next_response_body = assignment_body({ experiment_key = "exp-onboarding" })
	fetch(a, "exp-onboarding")

	-- Sentinel with a failing record store: the clear is owed and the
	-- condemnation marker persists. A fresh authorized install then
	-- DEMOTES the clear while the store is STILL failing — the demoted
	-- per-key drops are memory-only, so the marker must survive the
	-- demotion: an exit in that window still refuses the covered state.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({
		error = { code = "real_subjects_disabled", message = "synthetic feature refusal" },
	})
	fetch(a, "exp-checkout")
	next_status = 200
	next_response_body = assignment_body()
	fetch(a, "exp-checkout")
	assert_true(storage.load_experiments_clear(config(nil, true)) ~= nil,
		"the marker must outlive the demotion while the drops are not durable")
	local b = assert(sdk.restart(a, config()))
	next_status = 503
	next_response_body = nil
	local stale = fetch(b, "exp-onboarding")
	assert_equal(stale.ok, false,
		"a restart in the window must still refuse the withdrawn state")
	next_status = 200
	state.fail_save = nil
	b:update(0.016)
	local record = storage.load_experiments(config(nil, true))
	assert_true(record == nil or record.entries["exp-onboarding"] == nil,
		"the recovered store lands the owed refusal")
	assert_nil(storage.load_experiments_clear(config(nil, true)),
		"the marker retires once nothing it condemns remains durable")
	restore()
	storage.reset()
end

local function test_shutdown_stays_retryable_while_cache_sync_owed()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A kill drop is owed with the record store failing THROUGH shutdown:
	-- tearing down would leave the revoked assignment as reload truth, so
	-- shutdown stays retryable (persist() parity) until the sync lands.
	state.fail_save = fail_experiment_saves
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout")
	local ok, err = client:shutdown()
	assert_equal(ok, false,
		"shutdown must not finalize while the kill drop is memory-only")
	assert_equal(err, "experiments_pending")
	state.fail_save = nil
	assert_true(client:shutdown(),
		"the recovered store lands the drop and shutdown completes")
	local record = storage.load_experiments(config(nil, true))
	assert_true(record == nil or record.entries["exp-checkout"] == nil)
	restore()
	storage.reset()
end

local function test_superseded_serve_requires_matching_attributes()
	reset()
	local client = granted_client()
	-- An older geo=CA request is held in flight while a newer
	-- attribute-less request wins the race and installs the settled
	-- entry. The race loser's callback must NOT receive that variant as
	-- a successful cache serve — its targeting context differs, and the
	-- superseded fallback honors the same attribute fence as the
	-- transient serves. (A caller whose context MATCHES the settled
	-- entry still gets the cache serve — the settled-state contract.)
	local held = nil
	responder = function(url, method, callback)
		if held == nil and url:find("geo=CA", 1, true) then
			held = callback
			return true
		end
	end
	local late_result = nil
	client:fetch_experiment_assignment("exp-checkout", { geo = "CA" },
		function(value)
			late_result = value
		end)
	assert_true(held ~= nil)
	responder = nil
	next_response_body = assignment_body()
	local fresh = fetch(client, "exp-checkout")
	assert_true(fresh.ok and fresh.assigned)
	held(nil, nil, { status = 200, response = assignment_body() })
	assert_true(late_result ~= nil)
	assert_equal(late_result.ok, false,
		"the fenced-out geo=CA caller must not receive the mismatched variant")
	assert_equal(late_result.error, "superseded")
	assert_nil(late_result.variant_key)

	-- The matching-context race loser still receives the settled serve.
	local held_match = nil
	responder = function(url, method, callback)
		if held_match == nil
			and url:find("/experiments/assignment", 1, true) then
			held_match = callback
			return true
		end
	end
	local match_result = nil
	client:fetch_experiment_assignment("exp-checkout", nil, function(value)
		match_result = value
	end)
	assert_true(held_match ~= nil)
	responder = nil
	next_response_body = assignment_body({ version = 4 })
	local newer = fetch(client, "exp-checkout")
	assert_true(newer.ok and newer.assigned)
	held_match(nil, nil, { status = 200, response = assignment_body() })
	assert_true(match_result ~= nil)
	assert_equal(match_result.ok, true)
	assert_equal(match_result.from_cache, true)
	assert_equal(match_result.error, "superseded")
end

local function test_rearm_during_regrant_window_keeps_auto_exposure()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	client.experiments:tick(0.016)
	assert_true(client:flush({ include_summaries = false }))

	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_true(client:track_exposure("exp-checkout"))
	client.experiments:tick(0.016)
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2,
		"the explicit re-arm and the automatic post-grant fact both emit")
	assert_true(exposures[1].event_id ~= exposures[2].event_id)
end

local function test_retry_after_arms_cadence_before_first_tick()
	reset()
	local restore, stores = install_fake_sys_storage()
	local seed_client = granted_client()
	next_response_body = assignment_body()
	fetch(seed_client, "exp-checkout", { age_band = "adult" })

	-- A restored assignment has no cadence armed before its first tick.
	-- A transient fetch with a SHORT Retry-After must arm the cadence
	-- from the pacing window (the min rule applies from birth) — not
	-- leave it nil for the first tick to arm a fresh full interval.
	local client = assert(sdk.restart(seed_client, config()))
	next_status = 503
	next_response_body = nil
	next_response_headers = { ["retry-after"] = "5" }
	local stale = fetch(client, "exp-checkout", { age_band = "adult" })
	assert_equal(stale.from_cache, true)
	local base = #assignment_requests()
	next_status = 200
	next_response_body = assignment_body()
	next_response_headers = nil
	advance_seconds(10)
	client:update(0.016)
	assert_equal(#assignment_requests(), base + 1,
		"the probe fires at the server window, not a fresh full cadence")
	restore()
	storage.reset()
end

local function test_fresh_install_outranks_pending_clear_marker()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })

	-- The sentinel lands while the record store is down: the clear cannot
	-- land, so the condemnation persists as the sidecar marker.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exp-checkout", { age_band = "adult" })

	-- The clock rolls back below the marker's stamp, storage recovers, and
	-- a LATER authorized fetch reassigns: the install must raise the fresh
	-- entry's stamp decisively above the pending clear — the demotion
	-- protects it in memory, but the constructor's partition would refuse
	-- a restored entry stamped at/below the marker and clear the fresh
	-- assignment on the next launch.
	socket.now = socket.now - 600
	state.fail_save = nil
	next_status = 200
	next_response_body = assignment_body({ variant_key = "fresh" })
	local result = fetch(client, "exp-checkout", { age_band = "adult" })
	assert_true(result.ok, "the post-sentinel authorized fetch installs")
	assert_equal(client:experiment_variant("exp-checkout"), "fresh")

	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-checkout"), "fresh",
		"the fresh assignment restores — the rolled-back install outranks the retired clear")
	restore()
	storage.reset()
end

local function test_marker_survives_unreadable_record()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- Sentinel with the record store down: marker persisted, clear owed.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exp-checkout")

	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path ~= nil and stores[marker_path] ~= nil,
		"the durable condemnation marker exists")

	-- PROCESS BOUNDARY: the in-process memory mirror dies with the exit
	-- (storage.reset), the fake disk survives. The relaunch re-arms the
	-- clear from the marker; a fresh authorized install for ANOTHER key
	-- then demotes it — with the record UNREADABLE (the store errors on
	-- read, distinct from a readable miss) and the demoted state still
	-- owed, the settle check must keep the marker: retiring on ambiguity
	-- would lose the only durable refusal, and an exit after that would
	-- let the next launch serve the withdrawn record until its first
	-- probe.
	-- The durable identity record (consent + subject id) survives the
	-- boundary in the fake store — re-seeding would REPLACE it and wipe
	-- the persisted subject, detaching the relaunch from the marker's
	-- scope entirely.
	storage.reset()
	local second = assert(sdk.new(config()))
	state.fail_save = fail_experiment_saves
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-experiments$") then
			error("io_error")
		end
		return saved_load(path)
	end
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-two" })
	fetch(second, "exp-two")
	second:update(0.016)
	assert_true(type(stores[marker_path]) == "table"
		and stores[marker_path].stamp ~= nil,
		"an unreadable record is NOT settled — the marker survives with its stamp")

	sys.load = saved_load
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the surviving marker still refuses the withdrawn record after a restart")
	restore()
	storage.reset()
end

local function test_oversized_record_write_settles_terminally()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	-- A variant payload large enough that the stored record exceeds the
	-- deterministic size cap: the write can never fit, so it must SETTLE —
	-- non-durable serving plus eviction from the record — never wedge
	-- persist()/shutdown() on an owed sync that cannot land.
	next_response_body = assignment_body({
		variant_payload = { blob = string.rep("x", 420000) },
	})
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"memory serves the oversized assignment")
	local ok, err = client:persist()
	assert_true(ok,
		"persist() settles — a deterministic oversize is terminal, not an owed retry (got "
			.. tostring(err) .. ")")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"serving is non-durable but intact")
	local relaunch = assert(sdk.restart(client, config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the evicted entry is absent durably — the next launch refetches")
	restore()
	storage.reset()
end

local function test_stale_sentinel_stamp_ignores_post_dispatch_install()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })
	next_response_body = assignment_body({ experiment_key = "exp-two", variant_key = "beta" })
	fetch(client, "exp-two", { age_band = "adult" })

	-- One revalidation batch: exp-checkout's answer is HELD in flight while
	-- exp-two's fresh 200 lands first. The held answer then reports the
	-- real-subjects sentinel — its authority is bounded by its own
	-- DISPATCH, so the fresh post-dispatch install must not raise the
	-- clear's stamp above itself and be deleted as covered.
	local held = nil
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if url:find("experiment_key=exp-checkout", 1, true)
			or url:find("exp%-checkout") then
			held = callback
			return true
		end
		callback(nil, nil, { status = 200,
			response = assignment_body({ experiment_key = "exp-two", variant_key = "beta-2" }) })
		return true
	end
	advance_seconds(400)
	client:update(0.016)
	assert_true(held ~= nil, "the sentinel answer is held in flight")
	assert_equal(client:experiment_variant("exp-two"), "beta-2",
		"the sibling key's fresh 200 installed first")
	held(nil, nil, { status = 403,
		response = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } }) })
	responder = nil

	local record_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments$") then
			record_path = key
		end
	end
	assert_true(record_path ~= nil and type(stores[record_path]) == "table",
		"the durable record survives the sentinel")
	assert_true(stores[record_path].entries ~= nil
		and stores[record_path].entries["exp-two"] ~= nil,
		"the post-dispatch install survives the sentinel's stamped partition")
	assert_nil(stores[record_path].entries["exp-checkout"],
		"while the sentinel's own key is withdrawn")

	local relaunch = assert(sdk.restart(client, config()))
	assert_equal(relaunch:experiment_variant("exp-two"), "beta-2",
		"and restores on the next launch")
	assert_nil(relaunch:experiment_variant("exp-checkout"))
	restore()
	storage.reset()
end

local function test_regrant_window_blocks_rotation_until_materialized()
	reset()
	seed_granted_consent()
	local client = assert(sdk.new(config({
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
	})))
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_true(client:flush({ include_summaries = false }))

	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_true(client:flush({ include_summaries = false }),
		"the consent receipts drain")
	local ok, err = client:set_anonymous_id("anon-rotated")
	assert_equal(ok, false,
		"rotation is blocked while the grant-materialized exposure is owed")
	assert_equal(err, "events_pending")
	assert_true(client:track("after_regrant"))
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	assert_true(client:set_anonymous_id("anon-rotated"),
		"rotation proceeds once the owed fact drained")
end

local function test_sentinel_purges_queue_resident_exposure_facts()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"the accepted exposure fact sits in the queue below batch size")

	-- The sentinel withdraws the assignments AND their subject-fact keys:
	-- facts already ACCEPTED into the analytics queue carry those keys
	-- verbatim and must not ship on the next flush — the kill switch stops
	-- egress, not just future serving.
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"queue-resident exposure facts are purged with the sentinel")
	assert_equal(#queued_events(client, "filler-host-event"), 1,
		"host events are untouched — the purge is selective, not the consent nuke")

	next_status = 200
	next_response_body = nil
	assert_true(client:flush({ include_summaries = false }))
	for i = 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"no exposure fact egresses after the sentinel")
		end
	end
end

local function test_sentinel_purges_retained_backoff_batch()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)

	-- The batch (host event + exposure fact) fails transiently and is
	-- RETAINED behind the retry backoff.
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	local flushed = client:flush({ include_summaries = false })
	assert_true(not flushed, "the 503 retains the batch for retry")
	assert_true(client.in_flight_batch ~= nil)

	-- The sentinel lands BETWEEN attempts: the retained batch must lose
	-- the withdrawn facts (and its cached wire payload must be rebuilt) or
	-- the next attempt re-sends them verbatim.
	responder = nil
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 202, response = '{"accepted":1}' })
			return true
		end
		return false
	end
	advance_seconds(60)
	local requests_before = #requests
	assert_true(client:flush({ include_summaries = false }))
	responder = nil
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the retained batch resends WITHOUT the withdrawn facts")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"and keeps the host's events")
		end
	end
end

local function test_sentinel_purges_spooled_facts_from_prior_launch()
	reset()
	local restore, stores = install_fake_sys_storage()
	local first = granted_client()
	assert_true(first:session_start())
	assert_true(first:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(first, "exp-checkout")
	assert_equal(#queued_events(first, "experiment_exposure"), 1)
	-- A transiently failing publish durably SPOOLS the batch (exposure
	-- fact included); the process then dies without a clean shutdown.
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not first:flush({ include_summaries = false }))
	responder = nil

	-- The next launch loads the spool for re-send — and the sentinel lands
	-- BEFORE the re-send window. The spooled exposure fact carries the
	-- withdrawn subject-fact key: it must leave both the loaded chunks and
	-- the durable record, or the relaunch ships it.
	local second = assert(sdk.restart(first, config()))
	assert_true(second:spool_pending(), "the spooled envelopes await re-send")
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(second, "exp-checkout")

	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(second:flush({ include_summaries = false }))
	local resent = 0
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			resent = resent + 1
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the spool re-send excludes the withdrawn facts")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"and still delivers the host's spooled events")
		end
	end
	assert_true(resent > 0, "the surviving spooled envelopes re-sent")
	restore()
	storage.reset()
end

local function test_presession_exposure_attributes_to_lazy_first_session()
	reset()
	local restore = install_fake_sys_storage()
	local seed_client = granted_client()
	next_response_body = assignment_body()
	fetch(seed_client, "exp-checkout", { age_band = "adult" })

	local second = assert(sdk.restart(seed_client, config()))
	assert_true(second:track("boot-event"))
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local lazy_session = second.session_id
	assert_true(lazy_session ~= nil, "host activity opened the lazy first session")
	assert_true(second:session_start())
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local started_session = second.session_id
	assert_true(started_session ~= lazy_session)
	second.experiments:tick(0.016)
	local exposures = queued_events(second, "experiment_exposure")
	assert_equal(#exposures, 2,
		"one fact per real session: the lazy first session's and the renewal's")
	assert_equal(exposures[1].session_id, lazy_session,
		"the pre-session application is attributed to the lazy FIRST session")
	assert_equal(exposures[2].session_id, started_session,
		"the renewal re-arm rides the new session")
	restore()
	storage.reset()
end

local function test_sentinel_purged_tuple_reexposes_on_refetch()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	local original_id = exposures[1].event_id

	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0)

	next_status = 200
	next_response_body = assignment_body()
	local refetched = extra_tests.fetch_apply(client, "exp-checkout")
	assert_true(refetched.ok, "the flag flipped back on — the plane recovers")
	exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the purged tuple re-exposes on the same-session refetch")
	assert_true(exposures[1].event_id ~= original_id,
		"a new explicit application has a new occurrence ID")
end

local function test_condemned_relaunch_filters_spooled_facts()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	-- The batch (filler + fact) spools durably on a transient failure.
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- The sentinel lands with the WHOLE store down: the record clear and
	-- the spool rewrite both fail — only the sidecar marker persists. The
	-- process then dies. The relaunch must not re-send the spooled facts:
	-- the armed condemnation is consulted at spool load and the withdrawn
	-- facts are dropped there, durably. (The clock moves past the capture
	-- second first: a same-second fact sits in the survive-biased boundary
	-- window by design.)
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil or path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	state.fail_save = nil
	storage.reset()

	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent = 0
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			resent = resent + 1
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the condemned relaunch never re-sends withdrawn facts")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"while the host's spooled events still deliver")
		end
	end
	assert_true(resent > 0, "the surviving spooled envelopes re-sent")
	restore()
	storage.reset()
end

local function test_dropped_entry_owed_exposure_replays_after_kill()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client({ buffer_size = 1 })
	assert_true(client:session_start())
	-- The queue is FULL (buffer_size 1 holds the session start), so the
	-- applied assignment's exposure stays OWED in memory.
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"the exposure is owed, not queued")

	-- The kill switch drops the entry DURABLY while the exposure is still
	-- owed only in memory: the delete removes the only persisted source
	-- the fact could re-arm from, so the drop must durably capture it —
	-- a process kill before the next sweep would otherwise lose the
	-- treatment's record entirely.
	next_response_body = not_assigned_body("kill_switch")
	extra_tests.fetch_apply(client, "exp-checkout")

	-- SIMULATED PROCESS DEATH: no shutdown, no persist — module memory
	-- dies, the fake disk survives.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the kill landed durably — nothing restores")
	assert_true(relaunch:spool_pending(),
		"the captured fact envelope survived the kill in the spool")
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local replayed = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			replayed = true
		end
	end
	assert_true(replayed,
		"the relaunch replays the dropped entry's owed exposure from the spool")
	restore()
	storage.reset()
end

local function test_unproven_status_keeps_auth_latch()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	next_status = 401
	next_response_body = nil
	fetch(client, "exp-checkout")
	assert_nil(client:experiment_variant("exp-checkout"),
		"the 401 latches fail-closed")

	-- A post-latch fetch answered by an unexpected status (a captive
	-- portal's redirect, a gateway conflict) is authoritative for the
	-- caller but carries NO authorization proof: it must not unlatch the
	-- fail-closed plane. The latch's memory wipe makes the getters nil
	-- either way today, so the LATCH FLAG itself is the pinned contract —
	-- it must not lie to any current or future serve path (the flag is
	-- the plane's fail-closed truth, the wipe merely its consequence).
	next_status = 302
	next_response_body = ""
	local result = fetch(client, "exp-checkout")
	assert_equal(result.ok, false)
	assert_equal(result.error, "http_302")
	assert_nil(client:experiment_variant("exp-checkout"),
		"an unproven status must not resume serving")
	assert_true(client.experiments.auth_blocked,
		"an unproven status must not unlatch the fail-closed plane")

	-- A genuine authorized outcome still recovers the plane.
	next_status = 200
	next_response_body = assignment_body()
	local recovered = fetch(client, "exp-checkout")
	assert_true(recovered.ok)
	assert_true(not client.experiments.auth_blocked,
		"a parsed authorized outcome still unlatches")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"a parsed authorized 200 unlatches and reinstalls")
end

local function test_unexpected_status_classification_pin()
	reset()
	-- PIN: the classification table for statuses outside the handled set —
	-- 302/409/422 and kin — on a cached assignment. Contract: a terminal
	-- answer fails closed. That call gets the closed http_<status> error
	-- with no stale serve; the getters serve the host's default; the
	-- cadence stops probing the experiment; and the record is kept for the
	-- next session. Only an answered explicit fetch reopens it. No status
	-- lands in an implicit bucket.
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	next_status = 409
	next_response_body = "{}"
	local result = fetch(client, "exp-checkout")
	assert_equal(result.ok, false)
	assert_equal(result.error, "http_409")
	assert_equal(result.from_cache, false, "no stale serve on the failing call")
	assert_nil(client:experiment_variant("exp-checkout"),
		"the closed experiment serves the host default")

	local probes_before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_equal(#assignment_requests(), probes_before,
		"the cadence stops probing the closed experiment")
	assert_nil(client:experiment_variant("exp-checkout"),
		"and nothing is served between explicit fetches")

	next_status = 422
	local unproc = fetch(client, "exp-checkout")
	assert_equal(unproc.ok, false)
	assert_equal(unproc.error, "http_422")
	assert_nil(client:experiment_variant("exp-checkout"))
end

local function test_shutdown_closes_session_opened_by_final_drain()
	reset()
	local restore = install_fake_sys_storage()
	local seed_client = granted_client()
	next_response_body = assignment_body()
	fetch(seed_client, "exp-checkout", { age_band = "adult" })

	storage.reset()
	local second = assert(sdk.new(config()))
	assert_nil(second.session_id)
	next_status = 200
	next_response_body = nil
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local requests_before = #requests
	assert_true(second:shutdown("app_final"))
	local saw_exposure_session = nil
	local saw_session_end_session = nil
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			local sid = requests[i].body:match(
				'"event_name":"experiment_exposure".-"session_id":"(session%-[^"]+)"')
				or requests[i].body:match(
				'"session_id":"(session%-[^"]+)".-"event_name":"experiment_exposure"')
			if sid then
				saw_exposure_session = sid
			end
			local esid = requests[i].body:match(
				'"event_name":"app%.session_ended".-"session_id":"(session%-[^"]+)"')
				or requests[i].body:match(
				'"session_id":"(session%-[^"]+)".-"event_name":"app%.session_ended"')
			if esid then
				saw_session_end_session = esid
			end
		end
	end
	assert_true(saw_exposure_session ~= nil,
		"the final drain delivered the owed exposure")
	assert_true(saw_session_end_session ~= nil,
		"the drain-opened session got its session_end delivered at shutdown")
	assert_equal(saw_session_end_session, saw_exposure_session,
		"and it closes exactly the session the fact rode")
	restore()
	storage.reset()
end

local function test_stale_marker_does_not_condemn_new_scope_spool()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	-- Sentinel with the record store down: the sidecar marker persists,
	-- stamped with THIS (develop) scope.
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	-- New launch under a DIFFERENT scope (environment rotated). The stale
	-- develop-scope marker cannot retire (sidecar store failing) while
	-- this scope installs, exposes, and spools its own valid facts.
	storage.reset()
	local second = assert(sdk.new(config({ environment_key = "prod" })))
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil
			or path:match("%-experiments%-clear$") ~= nil
	end
	assert_true(second:session_start())
	assert_true(second:track("filler-host-event"))
	next_status = 200
	next_response_body = assignment_body({ environment_key = "prod" })
	extra_tests.fetch_apply(second, "exp-checkout")
	assert_equal(#queued_events(second, "experiment_exposure"), 1)
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not second:flush({ include_summaries = false }))
	responder = nil
	state.fail_save = nil

	-- Process death; the relaunch (same prod scope) must NOT let the
	-- STALE develop-scope marker condemn its spooled facts: the marker
	-- condemns only its own scope and settles via the normal retire path.
	storage.reset()
	local relaunch = assert(sdk.new(config({ environment_key = "prod" })))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent_exposure = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			resent_exposure = true
		end
	end
	assert_true(resent_exposure,
		"a stale foreign-scope marker must not drop the current scope's spooled facts")
	restore()
	storage.reset()
end

local function test_numeric_payload_counts_toward_record_cap()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	-- Model the sys layer's real size limit for the record file: a write
	-- whose entry still carries the huge numeric payload fails (the
	-- estimator passed what the sys layer cannot store).
	state.fail_save = function(path, record)
		if path:sub(-#"-experiments") ~= "-experiments" then
			return false
		end
		local entries = type(record) == "table" and record.entries or nil
		local entry = entries and entries["exp-checkout"]
		local blob = entry and type(entry.variant_payload) == "table"
			and entry.variant_payload.blob
		return type(blob) == "table" and #blob > 10000
	end
	local client = granted_client()
	assert_true(client:session_start())
	local blob = {}
	for i = 1, 26000 do
		blob[i] = i
	end
	next_response_body = assignment_body({ variant_payload = { blob = blob } })
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok)
	-- A numeric-heavy payload must COUNT toward the size cap: the
	-- string-only estimate declared it fit, the sys write then failed
	-- every retry, and the owed sync wedged persist()/shutdown() forever —
	-- the estimator gap reopened the permanent wedge the eviction path
	-- exists to prevent.
	local ok, err = client:persist()
	assert_true(ok,
		"persist() settles — the eviction path engages on the counted estimate (got "
			.. tostring(err) .. ")")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"memory keeps serving the evicted assignment")
	restore()
	storage.reset()
end

local function test_stale_transient_does_not_pace_settled_key()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- Two same-key fetches in flight: the OLDER answer is held while the
	-- NEWER 200 settles the key's sequence fence. The older fetch then
	-- resolves as a 429 with a long Retry-After — stale truth for a key
	-- the server already answered newer, so it must not install
	-- plane-wide pacing.
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment("exp-checkout", nil, function() end)
	client:fetch_experiment_assignment("exp-checkout", nil, function() end)
	responder = nil
	assert_equal(#held, 2)
	-- The newer resolves first with a fresh 200 (settles the fence).
	held[2](nil, nil, { status = 200, response = assignment_body() })
	-- The older resolves after: 429 + Retry-After 600.
	held[1](nil, nil, { status = 429, response = "{}",
		headers = { ["retry-after"] = "600" } })

	-- Past the cadence (~300s) but inside the stale 600s window: the
	-- revalidation probe must FIRE — the stale Retry-After was fenced out.
	next_status = 200
	next_response_body = assignment_body()
	local probes_before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	assert_true(#assignment_requests() > probes_before,
		"a fenced-out stale transient must not pace the settled key's plane")
end

local function test_new_application_capture_survives_settled_purge()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	-- The batch spools durably on a transient failure.
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- Sentinel with the SPOOL store failing: the purge marks the spooled
	-- fact settled but the removal rewrite cannot land, so its id stays
	-- in the capture index.
	state.fail_save = function(path)
		return path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	-- The flag flips back on and the host applies again: this is a new
	-- occurrence. A failed persist does not promise durability; retrying
	-- it after storage recovers must capture the new fact alongside the
	-- removal of the withdrawn one.
	next_status = 200
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1,
		"the re-served treatment re-exposes")
	assert_true(not client:persist(),
		"persist reports the replacement not yet durable while the store is down")
	state.fail_save = nil
	assert_true(client:persist(), "the fresh occurrence becomes durable after the store recovers")

	-- The store recovers and the deferred removal rewrite lands (flush
	-- runs it first; the publish stays failing so nothing delivers live).
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	advance_seconds(60)
	client:flush({ include_summaries = false })
	responder = nil

	-- Process death before any live publish: the relaunch must replay the
	-- replacement fact from the spool — the rewrite must not have deleted
	-- the only copy of a fact whose capture was reported successful.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	assert_true(#relaunch.spool_batches > 0, "the new occurrence is durable before replay")
	advance_seconds(60)
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent_exposure = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			resent_exposure = true
		end
	end
	assert_true(resent_exposure,
		"the captured replacement fact survives the settled-purge rewrite and replays")
	restore()
	storage.reset()
end

local function test_reissued_fact_key_replaces_settled_spool_copy()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local new_fact_key = "sfk1_" .. string.rep("c", 64)
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- Sentinel with the spool store failing: the purge marks the spooled
	-- old-key fact settled but cannot rewrite it away.
	state.fail_save = function(path)
		return path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	next_status = 200
	next_response_body = assignment_body({ subject_fact_key = new_fact_key })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	state.fail_save = nil
	assert_true(client:persist(), "the replacement capture lands durably")

	-- Process death before any live publish: the relaunch replays the
	-- REPLACEMENT bytes — the withdrawn key never egresses.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local saw_new = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find(fixture_subject_fact_key, 1, true),
				"the withdrawn subject-fact key must never resend")
			if requests[i].body:find(new_fact_key, 1, true) then
				saw_new = true
			end
		end
	end
	assert_true(saw_new, "the reissued key's replacement fact replays from the spool")
	restore()
	storage.reset()
end

local function test_condemned_marker_holds_without_subject()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- Sentinel with record AND spool stores down: only the sidecar marker
	-- lands; the withdrawn fact stays spooled. (Past the capture second:
	-- same-second facts sit in the survive-biased boundary by design.)
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil or path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	state.fail_save = nil

	-- Process death, and the identity record loses its SUBJECT field
	-- (partial corruption / an older-build rewrite) while consent stays
	-- granted. The relaunch has NO provable current scope: the surviving
	-- marker must condemn conservatively — the SDK cannot demonstrate it
	-- stale, and the spooled facts carry the withdrawn keys.
	storage.reset()
	local identity_path = nil
	for key in pairs(stores) do
		if key:match("%-identity$") then
			identity_path = key
		end
	end
	assert_true(identity_path ~= nil and stores[identity_path] ~= nil)
	stores[identity_path].experiments_client_id = nil

	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent = 0
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			resent = resent + 1
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"withdrawn facts must not replay when no current scope can disprove the marker")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"the host's spooled events still deliver")
		end
	end
	assert_true(resent > 0, "the surviving envelopes re-sent")
	restore()
	storage.reset()
end

local function test_condemnation_survives_failed_spool_clear()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	-- Sentinel with record AND spool stores down: only the marker lands;
	-- the spool file keeps the withdrawn fact (its only content). (Past
	-- the capture second: the boundary is survive-biased by design.)
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil or path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	-- SECOND launch with the spool store still down: the condemnation
	-- filter drops the fact (nothing survives → nothing will ever resend
	-- or ack) and the CLEAR WRITE FAILS. That is durable work — the
	-- rewrite debt must be recorded and the marker must stay alive: the
	-- record side settles on the first tick, and a retired marker over
	-- the stale file would replay the withdrawn fact one launch later.
	storage.reset()
	state.fail_save = function(path)
		return path:match("%-spool$") ~= nil
	end
	local second = assert(sdk.new(config()))
	second:update(0.016)
	assert_true(second.condemned_spool_pending == true,
		"the failed condemnation clear is recorded as durable debt")
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path ~= nil and type(stores[marker_path]) == "table"
		and stores[marker_path].stamp ~= nil,
		"the marker outlives the stale spool file")
	state.fail_save = nil

	-- THIRD launch, store healed: the surviving marker condemns again,
	-- the clear lands this time, and nothing withdrawn replays.
	storage.reset()
	local third = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(third:flush({ include_summaries = false }))
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the withdrawn fact never replays across the failed-clear launches")
		end
	end
	restore()
	storage.reset()
end

local function test_evicted_replacement_reports_capture_failure()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local new_fact_key = "sfk1_" .. string.rep("d", 64)
	local client = granted_client({ spool_max_events = 1 })
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	state.fail_save = function(path)
		return path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	next_status = 200
	next_response_body = assignment_body({ subject_fact_key = new_fact_key })
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_true(client:track("late-host-event"))
	state.fail_save = nil

	-- The capture replaces the settled copy IN PLACE — at the FRONT of the
	-- record — and the one-event cap then evicts exactly that position to
	-- admit the appended host event. A replacement that fell out of the
	-- saved record was NOT captured: persist must not claim the fact safe.
	local ok = client:persist()
	assert_equal(ok, false,
		"an evicted in-place replacement must fail the capture report")
	restore()
	storage.reset()
end

local function test_settled_marker_spares_fresh_facts()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	-- Sentinel with the record store down mints the marker...
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	-- ...the record store heals but the SIDECAR delete fails: the clear
	-- fully settles on the first tick while the stale marker file stays.
	state.fail_save = function(path)
		return path:match("%-experiments%-clear$") ~= nil
	end
	client:update(0.016)
	assert_true(client.experiments.durable_clear_pending == false,
		"the whole-record clear settled")

	-- The platform re-enables; a FRESH post-sentinel assignment applies
	-- and its exposure spools on a transient failure.
	advance_seconds(5)
	next_status = 200
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	state.fail_save = nil

	-- Relaunch under the STALE settled marker: the spool partition must
	-- spare the post-stamp fresh fact — a fully settled condemnation
	-- condemns nothing, and eating fresh facts on its account corrupts
	-- the new assignment's delivery.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent_exposure = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			resent_exposure = true
		end
	end
	assert_true(resent_exposure,
		"a settled marker must not condemn post-sentinel fresh facts")
	restore()
	storage.reset()
end

local function test_backend_owed_fact_capture_without_session()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client({ source = "backend", buffer_size = 1 })
	assert_true(client:track("filler-backend-event"))
	-- Backend sources never open sessions — the queue is full, so the
	-- applied assignment's exposure stays OWED and sessionless.
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0,
		"the exposure is owed behind the full queue")

	-- The kill switch drops the entry durably: the drop-time capture must
	-- spool the owed fact WITHOUT a session — backend envelopes are
	-- legitimately sessionless on the normal enqueue path too, and a
	-- process kill would otherwise lose the fact with its entry.
	next_response_body = not_assigned_body("kill_switch")
	extra_tests.fetch_apply(client, "exp-checkout")

	storage.reset()
	local relaunch = assert(sdk.new(config({ source = "backend", buffer_size = 1 })))
	assert_true(relaunch:spool_pending(),
		"the sessionless backend fact was durably captured")
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local replayed = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			replayed = true
		end
	end
	assert_true(replayed, "the backend owed fact replays after the kill")
	restore()
	storage.reset()
end

local function test_spool_only_debt_persists_marker()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- Sentinel with ONLY the spool store down: the cache clear LANDS, but
	-- the purge's spool rewrite fails — the condemnation debt is
	-- spool-only. It must still persist the sidecar marker: with the
	-- cache side settled nothing else durable records the condemnation,
	-- and an exit here would leave the next launch resending the
	-- withdrawn fact from the stale file.
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path ~= nil and type(stores[marker_path]) == "table"
		and stores[marker_path].stamp ~= nil,
		"spool-only condemnation debt persists the marker")

	storage.reset()
	state.fail_save = nil
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the withdrawn fact never resends across the spool-only-debt exit")
		end
	end
	restore()
	storage.reset()
end

local function test_same_key_replacement_carries_post_sentinel_identity()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	advance_seconds(2)
	-- Sentinel with record AND spool stores down: marker persists, the
	-- spooled PRE-sentinel copy stays.
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil or path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")

	advance_seconds(2)
	state.fail_save = fail_experiment_saves
	next_status = 200
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	-- persist() reports false here — the refetched entry's cache write is
	-- owed against the still-failing record store — but its SPOOL capture
	-- (healed store) lands the replacement's post-sentinel bytes, which is
	-- what the relaunch below depends on.
	client:persist()

	storage.reset()
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent_exposure = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			resent_exposure = true
		end
	end
	assert_true(resent_exposure,
		"the same-key replacement's post-sentinel identity survives the partition and replays")
	restore()
	storage.reset()
end

local function test_same_second_fresh_fact_survives_partition()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local clock_mod = require "shardpilot.clock"
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))

	-- Anchor the clock at a fresh second, then land the sentinel inside
	-- it (record store down: the marker persists; the sidecar delete then
	-- fails so the settled marker survives the settle).
	socket.now = math.floor(socket.now) + 100
	local anchor_second = math.floor(socket.now)
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	state.fail_save = function(path)
		return path:match("%-experiments%-clear$") ~= nil
	end
	client:update(0.016)
	assert_true(client.experiments.durable_clear_pending == false)

	-- A fresh post-sentinel fact captured in the SAME UTC second as the
	-- stamp: second-granular envelope timestamps compare EQUAL, and the
	-- boundary is biased to SURVIVE — dropping it would eat a legitimate
	-- fact (the mirror-image ≤1s pre-sentinel leak is the documented
	-- residual). Roll the clock back inside the sentinel's second for the
	-- re-exposure's arm moment.
	socket.now = anchor_second + 0.5
	next_status = 200
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1)
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	state.fail_save = nil

	storage.reset()
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent_exposure = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true)
			and requests[i].body:find("experiment_exposure", 1, true) then
			resent_exposure = true
		end
	end
	assert_true(resent_exposure,
		"a same-second post-sentinel fact survives the survive-biased boundary")
	restore()
	storage.reset()
end

local function test_presettle_persist_excludes_wire_batch_facts()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)

	-- The batch goes ON THE WIRE and stays unsettled (held callback).
	local held = nil
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			held = callback
			return true
		end
		return false
	end
	client:flush({ include_summaries = false })
	assert_true(held ~= nil, "the publish is in flight")
	responder = nil

	-- The sentinel lands mid-flight: the wire attempt is past recall and
	-- the settle callback will filter the batch later — but a persist()
	-- BEFORE the settle must not snapshot the withdrawn facts into the
	-- durable spool: a crash pre-settle would replay them.
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	client:persist()

	-- CRASH before the publish ever settles.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local saw_filler = false
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"a pre-settle snapshot must not capture the wire batch's withdrawn facts")
			if requests[i].body:find("filler%-host%-event") then
				saw_filler = true
			end
		end
	end
	assert_true(saw_filler, "the host's events still capture and replay")
	restore()
	storage.reset()
end

local function test_corrupt_stored_subject_never_rides_identity_writes()
	reset()
	local restore, stores = install_fake_sys_storage()
	-- Seed an identity record whose experiments subject field is
	-- grammar-shaped but OVERSIZED (outside the wire grammar's 26-70
	-- bound): copied verbatim it would ride every later identity write —
	-- consent saves included, even with experiments OFF — and an
	-- oversized value can permanently fail those unrelated writes.
	storage.save(storage_scope, {
		consent_analytics = "granted",
		experiments_client_id = "spcid_" .. string.rep("a", 200),
	})
	local off = config()
	off.experiments_enabled = nil
	local client = assert(sdk.new(off))
	assert_true(client:set_consent(true))
	local identity_path = nil
	for key in pairs(stores) do
		if key:match("%-identity$") then
			identity_path = key
		end
	end
	assert_true(identity_path ~= nil and stores[identity_path] ~= nil)
	assert_nil(stores[identity_path].experiments_client_id,
		"an invalid stored subject reads as absent and never rides identity rewrites")

	-- With experiments ON, a fresh mint replaces it cleanly.
	storage.reset()
	storage.save(storage_scope, {
		consent_analytics = "granted",
		experiments_client_id = "spcid_" .. string.rep("a", 200),
	})
	local enabled = assert(sdk.new(config()))
	next_response_body = assignment_body()
	fetch(enabled, "exp-checkout")
	local params = query_params(last_assignment_request().url)
	assert_match(params.subject_key, "^spcid_%x+$",
		"the corrupt value is never egressed — a fresh subject mints")
	assert_true(#params.subject_key <= 70)
	restore()
	storage.reset()
end

local function test_client_id_assignment_requires_fact_key()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))

	-- A client_id-unit 200 WITHOUT the server-minted subject-fact key
	-- would serve a treatment whose facts are all terminally skipped —
	-- users in a variant with zero exposure reporting. The key is
	-- REQUIRED for client_id units: the response is malformed, nothing
	-- installs, the cached assignment serves stale.
	next_response_body = extra_tests.served_body(json.encode({
		app_key = "app-test",
		environment_key = "develop",
		experiment_key = "exp-checkout",
		version = 4,
		assigned = true,
		assignment_key = fixture_assignment_key,
		variant_key = "keyless-variant",
		boundary = { assignment_unit = "client_id" },
	}))
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"the keyless client_id answer serves stale, never installs")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the cached variant stands — the keyless variant never serves")

	-- With no cache to fall back on, the same answer fails closed.
	client:finish_teardown()
	assert_true(storage.clear_experiments(client.config))
	local cold = granted_client()
	local miss = fetch(cold, "exp-checkout")
	assert_equal(miss.ok, false)
	assert_equal(miss.error, "malformed_response")
	assert_nil(cold:experiment_variant("exp-checkout"))
end

local function test_present_null_reason_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- JSON null decodes to Lua nil, disguising a PRESENT reason as the
	-- absent traffic-gate miss: the raw-body presence scan must read it
	-- as present-and-invalid — malformed serve-stale, never a drop
	-- directive the client cannot distinguish.
	next_response_body = extra_tests.served_body('{"assigned":false,"reason":null,"version":3,'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"a present-null reason is malformed and serves stale")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the cached assignment survives the null-reason answer")

	-- A present-null scope echo is the same class: present and wrong.
	next_response_body = extra_tests.served_body('{"assigned":true,"app_key":null,'
		.. '"assignment_key":"' .. fixture_assignment_key .. '",'
		.. '"variant_key":"null-echo-variant","version":5,'
		.. '"subject_fact_key":"' .. fixture_subject_fact_key .. '",'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	local echoed = fetch(client, "exp-checkout")
	assert_true(echoed.ok and echoed.from_cache,
		"a present-null scope echo is malformed")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"and installs nothing")
end

local function test_backend_restored_exposure_drains_in_background()
	reset()
	local restore = install_fake_sys_storage()
	local seed_client = granted_client({ source = "backend" })
	next_response_body = assignment_body()
	fetch(seed_client, "exp-checkout", { age_band = "adult" })

	storage.reset()
	local second = assert(sdk.new(config({ source = "backend" })))
	assert_equal(second:experiment_variant("exp-checkout"), "treatment")
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	second:update(0.016)
	local exposures = queued_events(second, "experiment_exposure")
	assert_equal(#exposures, 1,
		"the restored backend exposure drains on the background tick")
	assert_nil(exposures[1].session_id,
		"riding a legitimately sessionless backend envelope")
	restore()
	storage.reset()
end

local function test_sync_latch_halts_remaining_cadence_dispatches()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	next_response_body = assignment_body({ experiment_key = "exp-late", variant_key = "beta" })
	fetch(client, "exp-late")

	-- One cadence tick, synchronously completing transport: the FIRST
	-- key's 401 latches mid-loop. The remaining keys must not dispatch —
	-- they would be genuinely post-latch fetches whose authorized
	-- answers unlatch and reinstall, defeating the halt.
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if url:find("exp%-checkout") then
			callback(nil, nil, { status = 401, response = "{}" })
		else
			callback(nil, nil, { status = 200,
				response = assignment_body({ experiment_key = "exp-late", variant_key = "beta-2" }) })
		end
		return true
	end
	local probes_before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	responder = nil
	assert_equal(#assignment_requests(), probes_before + 1,
		"the latch halts the remaining cadence dispatches")
	assert_true(client.experiments.auth_blocked, "the plane stays latched")
	assert_nil(client:experiment_variant("exp-late"),
		"no post-latch reinstall through the same tick's loop")
end

-- Lua 5.4 caps a chunk at 200 locals; the suite crossed it at 160 test
-- functions. New tests from here on are FIELDS of this one registry
-- table, never new locals.

function extra_tests.test_subject_echo_never_installs_as_fact_key()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	local subject = query_params(last_assignment_request().url).subject_key

	-- A buggy server echoing the DISPATCHED spcid_ subject as the fact
	-- key must never install: it would ride props.assignment_key onto the
	-- analytics plane — the exact no-egress breach the sfk1_ namespace
	-- prevents. The positive grammar (sfk1_ + 64 lowercase hex, go
	-- parity) rejects it and any other malformed key before install.
	next_response_body = assignment_body({
		subject_fact_key = subject,
		variant_key = "echoed-variant",
	})
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"the subject-echo answer is malformed and serves stale")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	next_response_body = assignment_body({
		subject_fact_key = "sfk1_" .. string.rep("b", 63),
		variant_key = "short-key-variant",
	})
	local short = fetch(client, "exp-checkout")
	assert_true(short.ok and short.from_cache,
		"a key outside the positive grammar is malformed")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
end

function extra_tests.test_sync_remint_stops_stale_cadence_keys()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	next_response_body = assignment_body({ experiment_key = "exp-late", variant_key = "beta" })
	fetch(client, "exp-late")

	-- One cadence tick with a SYNCHRONOUS transport: the first key's
	-- grammar-400 re-mints (the adopt wipes the cache under a NEW subject
	-- and retries its own key). The remaining pre-remint keys must not
	-- dispatch — they would be revalidations for the fresh subject,
	-- installing assignments the host never requested.
	local grammar_reject = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	})
	local checkout_answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		if url:find("exp%-checkout") then
			checkout_answers = checkout_answers + 1
			if checkout_answers == 1 then
				callback(nil, nil, { status = 400, response = grammar_reject })
			else
				callback(nil, nil, { status = 200, response = assignment_body() })
			end
		else
			callback(nil, nil, { status = 200,
				response = assignment_body({ experiment_key = "exp-late", variant_key = "beta-2" }) })
		end
		return true
	end
	local probes_before = #assignment_requests()
	advance_seconds(400)
	client:update(0.016)
	responder = nil
	assert_equal(#assignment_requests(), probes_before + 2,
		"only the reminting key and its retry dispatch — the batch stops")
	assert_nil(client:experiment_variant("exp-late"),
		"no pre-remint key installs under the fresh subject")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the reminting key's own retry still lands")
end

function extra_tests.test_restored_client_id_entry_requires_fact_key()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")

	-- A pre-fix or corrupted record restoring a client_id entry WITHOUT a
	-- valid fact key would serve a variant whose facts are all terminally
	-- skipped — the zero-reporting bias the live install path rejects.
	-- The restore sanitizer discards it: a safe scope-miss, refetched
	-- cleanly.
	local record_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments$") then
			record_path = key
		end
	end
	assert_true(record_path ~= nil)
	stores[record_path].entries["exp-checkout"].subject_fact_key = nil
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a keyless client_id restore reads as a scope-miss, never serves")
	restore()
	storage.reset()
end

function extra_tests.test_nested_null_never_reads_as_scope_echo()
	reset()
	local client = granted_client()
	-- A legitimate variant payload carrying a NESTED "app_key": null must
	-- not trip the top-level null-presence scan: the projection strips
	-- everything below the root object before the pattern runs.
	next_response_body = extra_tests.served_body('{"assigned":true,"experiment_key":"exp-checkout",'
		.. '"assignment_key":"' .. fixture_assignment_key .. '",'
		.. '"variant_key":"treatment","version":3,'
		.. '"subject_fact_key":"' .. fixture_subject_fact_key .. '",'
		.. '"variant_payload":{"app_key":null,"color":"blue"},'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.assigned and not result.from_cache,
		"a nested null inside the payload never reads as a scope echo")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A REAL top-level present-null echo stays malformed.
	next_response_body = extra_tests.served_body('{"assigned":true,"app_key":null,'
		.. '"assignment_key":"' .. fixture_assignment_key .. '",'
		.. '"variant_key":"null-echo","version":4,'
		.. '"subject_fact_key":"' .. fixture_subject_fact_key .. '",'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	local echoed = fetch(client, "exp-checkout")
	assert_true(echoed.ok and echoed.from_cache,
		"a top-level present-null echo is still malformed")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
end

function extra_tests.test_disabled_relaunch_filters_condemned_spool()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	-- The batch (filler + fact) spools durably on a transient failure.
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- The sentinel lands with the WHOLE store down (the record clear and
	-- the spool rewrite both fail; only the sidecar marker persists), then
	-- the process dies — the enabled-relaunch filter test's exact staging.
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil or path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	state.fail_save = nil
	storage.reset()

	-- ...but the relaunch is a ROLLBACK: experiments_enabled = false. The
	-- consumer is never constructed while the spool is still live, so the
	-- sidecar marker must be honored flag-independently — otherwise the
	-- withdrawn subject-fact keys replay on the analytics plane.
	local relaunch = assert(sdk.new(config({ experiments_enabled = false })))
	assert_nil(relaunch.experiments, "the consumer stays dark")
	next_status = 200
	next_response_body = nil
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent = 0
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			resent = resent + 1
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"a DISABLED relaunch still honors the condemnation marker")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"while the host's spooled events still deliver")
		end
	end
	assert_true(resent > 0, "the surviving spooled envelopes re-sent")
	-- The flagless path never RETIRES the marker: proving the covered
	-- record and spool durably clean takes the full machinery.
	local marker_alive = false
	for key, value in pairs(stores) do
		if key:match("%-experiments%-clear$") and type(value) == "table"
			and value.stamp ~= nil then
			marker_alive = true
		end
	end
	assert_true(marker_alive, "the disabled launch never retires the marker")
	restore()
	storage.reset()
end

function extra_tests.test_unreadable_record_read_keeps_kill_drop_owed()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- PROCESS BOUNDARY: the in-process memory mirror dies with the exit
	-- (storage.reset), the fake disk survives — a failing disk read below
	-- then has no mirror to fall back to (the unreadable-marker staging).
	storage.reset()
	local second = assert(sdk.new(config()))
	assert_true(second:session_start())
	assert_equal(second:experiment_variant("exp-checkout"), "treatment",
		"the durable record restored")
	second:update(0.016)
	second:update(0.016)

	-- The record READ starts throwing (an io error — distinct from a
	-- readable miss) and the kill lands while the store is unreadable: the
	-- absent stored entry proves nothing, so the drop must stay OWED
	-- instead of settling over the blind read.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-experiments$") then
			error("io_error")
		end
		return saved_load(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(second, "exp-checkout", { age_band = "adult" })
	assert_nil(second:experiment_variant("exp-checkout"),
		"memory dropped the killed assignment")
	local ok, err = second:persist()
	assert_equal(ok, false)
	assert_equal(err, "experiments_pending")

	-- The store heals: the next tick's owed retry lands the drop.
	sys.load = saved_load
	second:update(0.016)
	assert_true(second:persist(),
		"the owed drop settles once the record reads again")

	-- Relaunch over the healed store: the killed assignment must NOT
	-- restore from the old record.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the kill landed durably — a readable next launch restores nothing")
	restore()
	storage.reset()
end

function extra_tests.test_restored_synthetic_fact_key_is_cleared()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	-- A synthetic-unit assignment CAN carry a server-minted fact key: it
	-- installs, persists, and reports normally.
	next_response_body = assignment_body({
		boundary = { assignment_unit = "synthetic_subject_key" },
	})
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- On-disk corruption (or a pre-grammar-build leftover): the stored
	-- synthetic entry's fact key becomes an SDK-subject-shaped value the
	-- live install path would have rejected.
	local corrupted = "spcid_" .. string.rep("c", 34)
	local tampered = false
	for key, record in pairs(stores) do
		if key:match("%-experiments$") and type(record) == "table"
			and type(record.entries) == "table"
			and record.entries["exp-checkout"] then
			record.entries["exp-checkout"].subject_fact_key = corrupted
			tampered = true
		end
	end
	assert_true(tampered, "the stored record was staged")

	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_true(relaunch:session_start())
	assert_equal(relaunch:experiment_variant("exp-checkout"), "treatment",
		"the synthetic entry itself restores — fact-less posture, not a discard")
	relaunch:update(0.016)
	relaunch:update(0.016)
	assert_equal(#queued_events(relaunch, "experiment_exposure"), 0,
		"a malformed restored fact key is cleared for EVERY unit — no fact emits")
	for i = 1, #relaunch.queue.items do
		local serialized = json.encode(relaunch.queue.items[i])
		assert_nil(serialized:find(corrupted, 1, true),
			"the malformed value never egresses on the analytics plane")
	end
	restore()
	storage.reset()
end

-- Shared staging for the condemned-spool rounds: launch 1 spools a captured
-- exposure fact durably, then the real-subjects sentinel lands with the
-- record and spool stores down — only the sidecar marker persists — and the
-- process dies. Returns after storage.reset() with the fake disk holding
-- the stale spool, the condemned record, and the armed marker.
local function stage_condemned_spool_launch(state)
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-experiments$") ~= nil or path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	state.fail_save = nil
	next_status = 200
	next_response_body = nil
	storage.reset()
end

function extra_tests.test_unreadable_spool_holds_marker_retirement()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	stage_condemned_spool_launch(state)

	-- Launch 2: the SPOOL read throws (record and marker readable). The
	-- record side settles — the re-armed clear lands against the readable
	-- record — but spool cleanliness is UNPROVEN, so the marker must NOT
	-- retire on this launch's evidence.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-spool$") then
			error("io_error")
		end
		return saved_load(path)
	end
	local second = assert(sdk.new(config()))
	second:update(0.016)
	second:update(0.016)
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path ~= nil and type(stores[marker_path]) == "table"
		and stores[marker_path].stamp ~= nil,
		"an unreadable spool is unknown, not clean — the marker survives")

	-- Launch 3: the spool heals. The surviving marker filters the
	-- withdrawn fact at load; the host's spooled events still deliver.
	sys.load = saved_load
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	local resent = 0
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			resent = resent + 1
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the marker survived to condemn the withdrawn facts")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"while the host's spooled events still deliver")
		end
	end
	assert_true(resent > 0, "the surviving spooled envelopes re-sent")
	restore()
	storage.reset()
end

function extra_tests.test_midflight_revocation_still_applies_kill()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A revalidation-shaped fetch goes out under GRANT; consent is revoked
	-- while it is in flight; the server answers with the kill switch.
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local result = nil
	client:fetch_experiment_assignment("exp-checkout", function(value)
		result = value
	end)
	responder = nil
	assert_equal(#held, 1)
	assert_true(client:set_consent(false))
	held[1](nil, nil, { status = 200, response = not_assigned_body("kill_switch") })
	assert_true(result ~= nil and result.ok == false,
		"the caller receives the refusal, never a healthy result")

	-- The destructive directive still applied: a re-grant must NOT
	-- re-serve the assignment the server withdrew mid-flight.
	assert_true(client:set_consent(true))
	assert_nil(client:experiment_variant("exp-checkout"),
		"the kill applied locally despite the mid-flight revocation")

	-- And it landed durably: a relaunch restores nothing.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the withdrawal converged to disk")
	restore()
	storage.reset()
end

function extra_tests.test_unreadable_marker_fails_closed()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	stage_condemned_spool_launch(state)

	-- Launch 2: only the MARKER read throws (record and spool readable).
	-- Reading that as "no condemnation" would restore the withdrawn record
	-- AND replay the condemned spooled facts — fail closed instead.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-experiments%-clear$") then
			error("io_error")
		end
		return saved_load(path)
	end
	local second = assert(sdk.new(config()))
	assert_nil(second:experiment_variant("exp-checkout"),
		"an unreadable marker refuses restores conservatively")
	local requests_before = #requests
	assert_true(second:flush({ include_summaries = false }))
	local resent = 0
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			resent = resent + 1
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"an unreadable marker blanket-filters the spooled facts")
			assert_true(requests[i].body:find("filler%-host%-event") ~= nil,
				"while the host's spooled events still deliver")
		end
	end
	assert_true(resent > 0, "the surviving spooled envelopes re-sent")
	sys.load = saved_load
	restore()
	storage.reset()
end

function extra_tests.test_shadow_never_masks_unreadable_record()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A sibling process persists ANOTHER experiment into the shared record
	-- (simulated by replacing the stored table — the in-process shadow
	-- keeps the old object and diverges from the disk).
	local record_path = nil
	for key, stored in pairs(stores) do
		if key:match("%-experiments$") and type(stored) == "table"
			and type(stored.entries) == "table"
			and stored.entries["exp-checkout"] then
			record_path = key
		end
	end
	assert_true(record_path ~= nil, "the durable record was staged")
	local old = stores[record_path]
	local held_entry = old.entries["exp-checkout"]
	stores[record_path] = {
		scope = old.scope,
		entries = {
			["exp-checkout"] = held_entry,
			["exp-b"] = {
				assignment_key = held_entry.assignment_key,
				variant_key = "treatment-b",
				variant_payload = held_entry.variant_payload,
				version = held_entry.version,
				version_wire = held_entry.version_wire,
				served_revision_wire = held_entry.served_revision_wire,
				served_kill_gate = held_entry.served_kill_gate,
				served_at = held_entry.served_at,
				assignment_unit = held_entry.assignment_unit,
				subject_fact_key = held_entry.subject_fact_key,
				subject_key = held_entry.subject_key,
				attributes = held_entry.attributes,
				fetched_at_ms = held_entry.fetched_at_ms,
			},
		},
	}

	-- The record READ starts throwing while the shadow still exists: the
	-- kill must keep its drop OWED — settling and saving off the shadow
	-- would wipe the sibling's entry from the disk.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-experiments$") then
			error("io_error")
		end
		return saved_load(path)
	end
	next_response_body = not_assigned_body("kill_switch")
	fetch(client, "exp-checkout", { age_band = "adult" })
	assert_nil(client:experiment_variant("exp-checkout"))

	-- The store heals: the retry decides over the REAL file — the kill
	-- lands, the sibling's entry survives.
	sys.load = saved_load
	client:update(0.016)
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the kill landed against the real record")
	assert_equal(relaunch:experiment_variant("exp-b"), "treatment-b",
		"the sibling's durable entry was never wiped by a shadow-based save")
	restore()
	storage.reset()
end

function extra_tests.test_stale_epoch_kill_still_lands_durably()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })
	next_response_body = assignment_body({ experiment_key = "exp-b" })
	fetch(client, "exp-b", { age_band = "adult" })

	-- exp-b's revalidation-shaped fetch is in flight when exp-a's 401
	-- latches the plane and bumps the auth epoch...
	local held = {}
	responder = function(url, _, callback)
		if not url:find("experiment_key=exp-b", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local result_b = nil
	client:fetch_experiment_assignment("exp-b", { age_band = "adult" }, function(value)
		result_b = value
	end)
	responder = nil
	assert_equal(#held, 1)
	next_status = 401
	next_response_body = json.encode({ error = "unauthorized" })
	fetch(client, "exp-a", { age_band = "adult" })
	next_status = 200

	-- ...and exp-b's answer is the kill switch. The stale epoch suppresses
	-- every constructive effect (the caller still gets the closed result;
	-- nothing unlatches) but the destructive directive must land durably —
	-- the ordinary latch RETAINED the record, and discarding the kill
	-- would restore exp-b at the next init.
	held[1](nil, nil, { status = 200, response = not_assigned_body("kill_switch") })
	assert_true(result_b ~= nil and result_b.ok == false
		and result_b.error == "unauthorized",
		"the stale-epoch caller still receives the closed result")

	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_equal(relaunch:experiment_variant("exp-a"), "treatment",
		"the ordinary latch retained the durable record for exp-a")
	assert_nil(relaunch:experiment_variant("exp-b"),
		"the stale-epoch kill still withdrew exp-b durably")
	restore()
	storage.reset()
end

function extra_tests.test_unreadable_demotion_keeps_clear_owed()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	-- The sentinel lands with the record store down: the clear fails, the
	-- sidecar marker persists. Process death.
	advance_seconds(2)
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exp-checkout")
	state.fail_save = nil
	next_status = 200
	storage.reset()

	-- Launch 2: the record file is fully down (reads throw, writes fail).
	-- A fresh authorized install triggers demotion — which must NOT
	-- consume the whole-record clear intent over the unreadable read.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-experiments$") then
			error("io_error")
		end
		return saved_load(path)
	end
	state.fail_save = fail_experiment_saves
	local second = assert(sdk.new(config()))
	next_response_body = assignment_body({ experiment_key = "exp-two" })
	fetch(second, "exp-two")

	-- The store heals: the kept intent demotes with real evidence — the
	-- condemned entry converges out of the record and the marker retires.
	sys.load = saved_load
	state.fail_save = nil
	second:update(0.016)
	second:update(0.016)
	local record = storage.load_experiments(second.config)
	assert_true(record ~= nil and record.entries["exp-two"] ~= nil,
		"the fresh install converged durably")
	assert_true(record.entries["exp-checkout"] == nil,
		"the kept clear intent demoted and dropped the condemned entry")
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path == nil or type(stores[marker_path]) ~= "table"
		or stores[marker_path].stamp == nil,
		"the settled clear retired the marker")
	restore()
	storage.reset()
end

function extra_tests.test_invalid_wire_version_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A PRESENT version failing the positive-integer wire grammar is a
	-- garbled answer: it must never execute the not-assigned path's
	-- authoritative durable drop (the closed-vocabulary rule, applied to
	-- the version field).
	next_response_body = extra_tests.served_body(json.encode({
		version = -3,
		assigned = false,
		reason = "kill_switch",
		boundary = { assignment_unit = "client_id" },
	}))
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"a negative-version not-assigned is malformed, never a drop")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the cached assignment survives the garbled answer")

	-- The assigned path holds the same grammar: nothing installs on it.
	next_response_body = assignment_body({ version = 2.5, variant_key = "half" })
	local up = fetch(client, "exp-checkout")
	assert_true(up.ok and up.from_cache, "a fractional version is malformed")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
end

function extra_tests.test_consent_epoch_fences_late_responses()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A fetch goes out under grant; consent is revoked AND re-granted while
	-- it is in flight. The current-state check alone reads granted again —
	-- the dispatch-time consent epoch must fence the constructive half.
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local late = nil
	client:fetch_experiment_assignment("exp-checkout", function(value)
		late = value
	end)
	responder = nil
	assert_equal(#held, 1)
	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	held[1](nil, nil, { status = 200, response = assignment_body({
		version = 4, variant_key = "control",
	}) })
	assert_true(late ~= nil and late.ok == false
		and late.error == "consent_changed",
		"the late response answers closed across the consent transition")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the pre-revocation fetch installs nothing after deny+re-grant")

	-- The destructive half still lands (the partition pin): a kill riding
	-- the same window withdraws the assignment durably.
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-checkout", function() end)
	responder = nil
	assert_equal(#held, 2)
	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	held[2](nil, nil, { status = 200, response = not_assigned_body("kill_switch") })
	assert_nil(client:experiment_variant("exp-checkout"),
		"the destructive directive still lands across the transition")
	restore()
	storage.reset()
end

function extra_tests.test_spool_shadow_never_masks_unreadable()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	assert_true(client:session_start())
	assert_true(client:track("filler-host-event"))
	-- The batch spools durably: the DISK and the in-runtime shadow both
	-- hold it.
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	-- The sentinel lands with the RECORD store down: marker armed; no
	-- experiment facts are spooled, so the spool keeps its (clean) state.
	advance_seconds(2)
	state.fail_save = fail_experiment_saves
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	state.fail_save = nil
	next_status = 200
	next_response_body = nil

	-- A PRIOR process's leftover: the disk spool gains a pre-sentinel
	-- withdrawn fact this runtime never saw (fresh table — the in-process
	-- shadow keeps the old, clean object).
	local spool_path = nil
	for key, stored in pairs(stores) do
		if key:match("%-spool$") and type(stored) == "table"
			and type(stored.events) == "table" then
			spool_path = key
		end
	end
	assert_true(spool_path ~= nil, "the durable spool was staged")
	local old_spool = stores[spool_path]
	local sample = old_spool.events[1]
	assert_true(type(sample) == "table")
	local planted = {}
	for k, v in pairs(sample) do
		planted[k] = v
	end
	planted.event_id = "evt-condemned-leftover"
	planted.event_name = "experiment_exposure"
	local new_events = { planted }
	for i = 1, #old_spool.events do
		new_events[#new_events + 1] = old_spool.events[i]
	end
	stores[spool_path] = { events = new_events,
		retry_after_until_ms = old_spool.retry_after_until_ms }

	-- The spool READ throws while the shadow exists: a same-runtime
	-- sibling client's init must read UNPROVEN, not the shadow's clean
	-- snapshot — or the marker retires over the unread withdrawn fact.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-spool$") then
			error("io_error")
		end
		return saved_load(path)
	end
	local second = assert(sdk.restart(client, config()))
	second:update(0.016)
	second:update(0.016)
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path ~= nil and type(stores[marker_path]) == "table"
		and stores[marker_path].stamp ~= nil,
		"an unreadable spool is unproven even with a shadow — the marker survives")
	assert_true(second.condemned_spool_pending == true,
		"the unproven-cleanliness debt is recorded")

	-- The heal: the surviving marker condemns the leftover at the next
	-- readable launch.
	sys.load = saved_load
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	local requests_before = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	for i = requests_before + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			assert_true(not requests[i].body:find("experiment_exposure", 1, true),
				"the surviving marker condemned the leftover fact")
		end
	end
	restore()
	storage.reset()
end

function extra_tests.test_null_not_assigned_version_is_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- On null→nil decoders a PRESENT-NULL version is indistinguishable
	-- from absent without the raw-body scan: it must read as malformed,
	-- never as the authoritative drop path.
	next_response_body = extra_tests.served_body('{"assigned":false,"version":null,'
		.. '"reason":"kill_switch",'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"a present-null version is malformed, never a drop")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the cached assignment is retained")
end

function extra_tests.test_sentinel_preserves_owed_post_dispatch_write()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })

	-- The sentinel's request goes out...
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-a", { age_band = "adult" }, function() end)
	responder = nil
	assert_equal(#held, 1)

	-- ...and AFTER its dispatch a fresh authorized assignment lands whose
	-- install save FAILS: the write is owed, its only source in memory.
	advance_seconds(1)
	state.fail_save = fail_experiment_saves
	next_response_body = assignment_body({
		experiment_key = "exp-b", variant_key = "treatment-b",
	})
	fetch(client, "exp-b", { age_band = "adult" })
	assert_equal(client:experiment_variant("exp-b"), "treatment-b")

	-- The sentinel arrives (record store still down: the clear is owed and
	-- the marker persists). The post-dispatch survivor's owed write must
	-- ride out the wipe.
	next_response_body = nil
	held[1](nil, nil, { status = 403,
		response = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } }) })
	state.fail_save = nil

	-- The store heals: the clear lands against exp-a, and exp-b's owed
	-- write lands from its preserved snapshot.
	client:update(0.016)
	client:update(0.016)
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-a"),
		"the sentinel withdrew the pre-dispatch assignment")
	assert_equal(relaunch:experiment_variant("exp-b"), "treatment-b",
		"the post-dispatch survivor's owed write landed durably")
	restore()
	storage.reset()
end

function extra_tests.test_invalid_cached_version_never_restores()
	reset()
	local restore, stores = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })

	-- On-disk corruption: sibling entries whose versions fail the positive-
	-- integer wire grammar. They must drop at load; the valid one survives.
	local record_path = nil
	for key, stored in pairs(stores) do
		if key:match("%-experiments$") and type(stored) == "table"
			and type(stored.entries) == "table"
			and stored.entries["exp-checkout"] then
			record_path = key
		end
	end
	assert_true(record_path ~= nil, "the durable record was staged")
	local old = stores[record_path]
	local held_entry = old.entries["exp-checkout"]
	local function corrupt_copy(version, variant)
		local out = {}
		for k, v in pairs(held_entry) do
			out[k] = v
		end
		out.version = version
		out.variant_key = variant
		return out
	end
	stores[record_path] = {
		scope = old.scope,
		entries = {
			["exp-checkout"] = held_entry,
			["exp-neg"] = corrupt_copy(-1, "neg"),
			["exp-frac"] = corrupt_copy(2.5, "frac"),
		},
	}

	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_equal(relaunch:experiment_variant("exp-checkout"), "treatment",
		"the valid sibling restores")
	assert_nil(relaunch:experiment_variant("exp-neg"),
		"a negative cached version never restores live")
	assert_nil(relaunch:experiment_variant("exp-frac"),
		"a fractional cached version never restores live")
	restore()
	storage.reset()
end

function extra_tests.test_unreadable_record_keeps_whole_clear_owed()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })

	-- The sentinel's request goes out; a post-dispatch sibling assignment
	-- lands DURABLY (a survivor by the dispatch-bound rule).
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-a", { age_band = "adult" }, function() end)
	responder = nil
	assert_equal(#held, 1)
	advance_seconds(1)
	next_response_body = assignment_body({
		experiment_key = "exp-b", variant_key = "treatment-b",
	})
	fetch(client, "exp-b", { age_band = "adult" })

	-- The record READ starts throwing; the sentinel arrives. The owed
	-- whole-record clear must NOT blind-wipe the file it cannot read — the
	-- unreadable disk holds the post-dispatch survivor.
	local saved_load = sys.load
	sys.load = function(path)
		if path:match("%-experiments$") then
			error("io_error")
		end
		return saved_load(path)
	end
	next_response_body = nil
	held[1](nil, nil, { status = 403,
		response = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } }) })

	-- The read heals: the partition runs on real evidence — the covered
	-- entry drops, the survivor stays, and the marker retires.
	sys.load = saved_load
	client:update(0.016)
	client:update(0.016)
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-a"),
		"the sentinel withdrew the pre-dispatch assignment")
	assert_equal(relaunch:experiment_variant("exp-b"), "treatment-b",
		"the post-dispatch survivor was never blind-cleared")
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path == nil or type(stores[marker_path]) ~= "table"
		or stores[marker_path].stamp == nil,
		"the settled clear retired the marker")
	restore()
	storage.reset()
end

function extra_tests.test_remint_tombstones_old_scope_durably()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- The grammar sentinel forces a re-mint whose IDENTITY persist fails:
	-- the durable identity still names the OLD subject, so the old scope's
	-- record must be tombstoned durably or a relaunch serves the very
	-- assignments the server just rejected. (The re-mint retry answers
	-- transient so no new-scope record replaces the file.)
	state.fail_save = function(path)
		return path:match("%-identity$") ~= nil
	end
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = json.encode({
				error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
			}) })
		else
			callback(nil, nil, { status = 503, response = "{}" })
		end
		return true
	end
	fetch(client, "exp-checkout")
	responder = nil
	state.fail_save = nil
	client:update(0.016)

	-- Process death: the relaunch restores the OLD subject (its identity
	-- write failed) — and must find the old record tombstoned.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"the rejected subject's assignment never survives the re-mint")
	restore()
	storage.reset()
end

function extra_tests.test_latched_remint_tombstones_durable_entries()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- An ORDINARY 401 latches the plane: live memory is cleared while the
	-- durable record is intentionally retained.
	next_status = 401
	next_response_body = "{}"
	fetch(client, "exp-checkout")
	next_status = 200
	next_response_body = nil

	-- The grammar sentinel then forces a re-mint whose IDENTITY persist
	-- fails. The tombstones must come from the DURABLE old scope: live
	-- memory is empty post-latch, so tombstones built from it alone cover
	-- nothing — and the relaunch would restore the old subject and serve
	-- the very assignments the server just rejected. (The re-mint retry
	-- answers transient so no new-scope record replaces the file.)
	state.fail_save = function(path)
		return path:match("%-identity$") ~= nil
	end
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = json.encode({
				error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
			}) })
		else
			callback(nil, nil, { status = 503, response = "{}" })
		end
		return true
	end
	fetch(client, "exp-checkout")
	responder = nil
	state.fail_save = nil
	client:update(0.016)

	-- Process death: the relaunch restores the OLD subject (its identity
	-- write failed) — and must find the latch-retained record tombstoned.
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-checkout"),
		"a latch-cleared remint still tombstones the old durable scope")
	restore()
	storage.reset()
end

function extra_tests.test_later_sentinel_cancels_covered_snapshot_write()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-a" })
	fetch(client, "exp-a", { age_band = "adult" })

	-- Sentinel ONE goes out; after its dispatch exp-b lands with its
	-- install save failing. The first wipe preserves exp-b's owed write as
	-- a pending.entry snapshot (the pending-entry snapshot rule).
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-a", { age_band = "adult" }, function() end)
	responder = nil
	assert_equal(#held, 1)
	advance_seconds(1)
	state.fail_save = fail_experiment_saves
	next_response_body = assignment_body({
		experiment_key = "exp-b", variant_key = "treatment-b",
	})
	fetch(client, "exp-b", { age_band = "adult" })
	next_response_body = nil
	held[1](nil, nil, { status = 403,
		response = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } }) })

	-- Sentinel TWO is dispatched AFTER exp-b's stamp — its authority
	-- covers the snapshot — and a fresh exp-d lands after ITS dispatch
	-- (save still failing). The second wipe must cancel exp-b's covered
	-- snapshot while preserving exp-d's post-dispatch one.
	advance_seconds(1)
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment("exp-a", { age_band = "adult" }, function() end)
	responder = nil
	assert_equal(#held, 2)
	advance_seconds(1)
	next_response_body = assignment_body({
		experiment_key = "exp-d", variant_key = "treatment-d",
	})
	fetch(client, "exp-d", { age_band = "adult" })
	next_response_body = nil
	held[2](nil, nil, { status = 403,
		response = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } }) })
	state.fail_save = nil

	-- The store heals: sentinel TWO's clear settles first, then the owed
	-- writes retry — exp-b's withdrawn snapshot must NOT be written back
	-- after the clear, while exp-d's preserved write still lands.
	client:update(0.016)
	client:update(0.016)
	storage.reset()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-b"),
		"a later sentinel's covered snapshot is never written back")
	assert_equal(relaunch:experiment_variant("exp-d"), "treatment-d",
		"the post-dispatch survivor of the later sentinel still lands")
	restore()
	storage.reset()
end

function extra_tests.test_escaped_null_presence_keys_are_malformed()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")

	-- A valid JSON body may spell any KEY character as a \uXXXX escape:
	-- the decoder still yields reason == nil for a present null, but a
	-- literal raw-body scan misses the escaped spelling — the present-null
	-- must not slip to the ABSENT path's authoritative drop.
	next_response_body = extra_tests.served_body('{"assigned":false,"r\\u0065ason":null,'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"an escaped present-null reason is malformed, never the absent drop")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the cached assignment survives the escaped-reason null")

	-- The same class through the version scan.
	next_response_body = extra_tests.served_body('{"assigned":false,"v\\u0065rsion":null,'
		.. '"reason":"kill_switch",'
		.. '"boundary":{"assignment_unit":"client_id"}}')
	result = fetch(client, "exp-checkout")
	assert_true(result.ok and result.from_cache,
		"an escaped present-null version is malformed, never a drop")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"the cached assignment survives the escaped-version null")
end

function extra_tests.test_spool_purge_clears_condemnation_debt()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = "{}" })
			return true
		end
		return false
	end
	assert_true(not client:flush({ include_summaries = false }))
	responder = nil

	-- Sentinel with the spool store down: the cache clear lands, the
	-- purge's spool rewrite fails — condemnation debt recorded, marker
	-- persisted for the spool's sake.
	advance_seconds(2)
	state.fail_save = function(path)
		return path:match("%-spool$") ~= nil
	end
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	extra_tests.fetch_apply(client, "exp-checkout")
	next_status = 200
	next_response_body = nil
	local marker_path = nil
	for key in pairs(stores) do
		if key:match("%-experiments%-clear$") then
			marker_path = key
		end
	end
	assert_true(marker_path ~= nil and type(stores[marker_path]) == "table"
		and stores[marker_path].stamp ~= nil,
		"the spool-only condemnation debt persists the marker")

	-- Consent is revoked while the spool store is still down (the denial
	-- purge goes owed), then the store heals and the RETRIED purge empties
	-- the durable spool. An emptied spool proves cleanliness exactly like
	-- a whole-file write: the debt must clear with it, and the settled
	-- record side then retires the marker instead of keeping the sidecar
	-- alive for the rest of the process on a stale flag.
	client:set_consent(false)
	state.fail_save = nil
	client:flush({ include_summaries = false })
	client:update(0.016)
	client:update(0.016)
	assert_true(stores[marker_path] == nil
		or type(stores[marker_path]) ~= "table"
		or stores[marker_path].stamp == nil,
		"a successful spool purge lets the condemnation marker retire")
	restore()
	storage.reset()
end

function test_belt_denial_restore_records_no_application()
	reset()
	storage.reset()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { geo = "de", age_band = "adult" })
	next_status = 202
	next_response_body = nil
	assert_true(client:shutdown())
	-- A newer denial receipt sits in the durable outbox while the identity
	-- record still restores granted (its convergence never landed): the
	-- boot belt flips the relaunch to denied.
	assert_true(storage.save_consent_outbox(storage_scope, { {
		idempotency_key = "belt-exp-denial",
		workspace_id = "workspace-test",
		app_id = "app-test",
		environment_id = "develop",
		actor_identifier = "anon-client",
		kind = "anon",
		decided_at = "2099-01-01T00:00:00Z",
		decision_seq = 99,
		categories = { analytics = false },
		anonymous_id = "anon-client",
	} }) ~= false)
	local relaunch = assert(sdk.new(config()))
	assert_equal(relaunch.consent_state, "denied",
		"the belt flips the stale granted restore to the retained denial")
	local armed = 0
	for _ in pairs(relaunch.experiments.pending_exposure) do
		armed = armed + 1
	end
	assert_equal(armed, 0,
		"no live exposure snapshot arms under the belt-flipped denied boot")
	assert_nil(relaunch.experiments.applications["exp-checkout"],
		"restoration during denial does not apply the variant")
	assert_true(relaunch:shutdown())
	storage.reset()
end

function extra_tests.test_ended_session_background_tick_opens_no_session()
	reset()
	local restore = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	fetch(first, "exp-checkout", { age_band = "adult" })

	local second = assert(sdk.restart(first, config()))
	assert_true(second:track("host_event"))
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local ended = second.session_id
	assert_true(second:session_end("complete"))
	local starts = #queued_events(second, "app.session_started")
	second:update(0.016)
	second:update(0.016)
	assert_equal(#queued_events(second, "app.session_started"), starts,
		"the background tick opened no session after the end")
	assert_nil(second:get_session_id(), "no session is current after the end")

	assert_true(second:track("host_after_end"))
	local after = queued_events(second, "host_after_end")[1]
	assert_true(after.session_id ~= ended,
		"the host's next event opens the next session")
	assert_equal(#queued_events(second, "app.session_started"), starts + 1)
	restore()
end

-- AN ASSIGNMENT APPLIED AFTER AN END IS EXPOSED ONCE, IN THE NEW SESSION. The
-- snapshot used to be built with no session (the ended one is not current),
-- and emitting it started the next session inside the sweep: the start's
-- renewal armed a second snapshot for the new session while the first one
-- was already being emitted into it -- two exposure ids for one application.
-- The next session now opens BEFORE the snapshot is built, so the fact copies
-- the new session and there is one snapshot to drain.
function extra_tests.test_assignment_after_end_is_exposed_once_in_the_new_session()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	local ended = client.session_id
	assert_true(client:session_end("complete"))
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	for _ = 1, 5 do
		advance_seconds(1)
		client.experiments:tick(1)
	end
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1, "one application is exposed once")
	assert_true(exposures[1].session_id ~= ended, "not in the ended session")
	assert_equal(exposures[1].session_id, client.session_id, "in the session that opened for it")
	assert_equal(#queued_events(client, "app.session_started"), 2,
		"the ended session's start and the new one's")
end

-- ...AND WHEN THE QUEUE IS FULL AT THE FETCH. The snapshot built after the end
-- stays owed, with no session. The host's next event opened the next session,
-- whose renewal stamped that snapshot with the ENDED session's id and armed a
-- second one for the new session: one application, two exposures, one of
-- them filed under a session that had already ended.
function extra_tests.test_assignment_after_end_under_a_full_queue_is_exposed_once()
	reset()
	local client = granted_client({ buffer_size = 2 })
	assert_true(client:session_start())
	local ended = client.session_id
	assert_true(client:session_end("complete"))
	-- the start and the end fill the queue: the exposure is owed
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 0, "the exposure is owed")

	client.queue.items = {}
	client.queue.limit = 20
	assert_true(client:track("host_next"))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	for _ = 1, 5 do
		advance_seconds(1)
		client.experiments:tick(1)
	end
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1, "one application is exposed once")
	assert_true(exposures[1].session_id ~= ended, "not filed under the ended session")
	assert_equal(exposures[1].session_id, client.session_id, "in the session that opened after it")
end

-- ...AND THE SAME AFTER A DENIAL AND A RE-GRANT. A re-grant re-arms the
-- still-served treatment for exposure: after an end, that snapshot is built
-- with no session exactly like the fetch above.
function extra_tests.test_regrant_after_end_is_exposed_once_in_the_new_session()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1, "exposed in the first session")
	local ended = client.session_id
	assert_true(client:session_end("complete"))
	client:set_consent(false)
	client:set_consent(true)
	client.queue.items = {}
	assert_true(client:track("host_next"))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	for _ = 1, 5 do
		advance_seconds(1)
		client.experiments:tick(1)
	end
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 1, "the re-grant exposes the served treatment once")
	assert_true(exposures[1].session_id ~= ended, "not filed under the ended session")
	assert_equal(exposures[1].session_id, client.session_id, "in the session that opened after it")
end

function extra_tests.test_snapshot_that_lived_through_an_ended_session_is_exposed_in_it()
	reset()
	local restore = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	fetch(first, "exp-checkout", { age_band = "adult" })

	local second = assert(sdk.restart(first, config()))
	assert_true(second:track("host_event"))
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local lived = second.session_id
	assert_true(second:session_end("complete"))
	local starts = #queued_events(second, "app.session_started")
	for _ = 1, 3 do
		advance_seconds(1)
		second.experiments:tick(1)
	end
	local exposures = queued_events(second, "experiment_exposure")
	assert_equal(#exposures, 1, "the restored application is exposed once")
	assert_equal(exposures[1].session_id, lived, "in the session it lived through")
	assert_equal(#queued_events(second, "app.session_started"), starts, "and no session was opened for it")
	restore()
end

-- AN OWED SNAPSHOT FROM THE ENDED SESSION AND ONE ARMED AFTER IT STAY APART.
-- The marker rotates at the end, so the next session's start migrates only the
-- snapshot armed after the end; the one that lived through the ended session
-- keeps that session. Each application is exposed once, in its own session.
function extra_tests.test_ended_and_next_session_snapshots_stay_apart()
	reset()
	local restore = install_fake_sys_storage()
	local first = granted_client()
	next_response_body = assignment_body()
	fetch(first, "exp-checkout", { age_band = "adult" })

	local second = assert(sdk.restart(first, config({ buffer_size = 3 })))
	assert_true(second:track("host_event"))
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local lived = second.session_id
	assert_true(second:track("filler"))
	assert_true(second:session_end("complete"))   -- the queue is full now
	advance_seconds(1)
	second.experiments:tick(1)                                -- the lived-through exposure is owed
	next_response_body = assignment_body({ version = 4 })
	fetch(second, "exp-checkout", { age_band = "adult" })                   -- a new application, after the end
	assert_equal(#queued_events(second, "experiment_exposure"), 0, "both are owed")

	second.queue.items = {}
	second.queue.limit = 20
	assert_true(second:track("host_next"))
	assert_equal(second:apply_experiment_variant("exp-checkout"), "treatment")
	local next_session = second.session_id
	for _ = 1, 5 do
		advance_seconds(1)
		second.experiments:tick(1)
	end
	local by_session = {}
	for _, event in ipairs(queued_events(second, "experiment_exposure")) do
		by_session[event.session_id] = (by_session[event.session_id] or 0) + 1
	end
	assert_equal(by_session[lived], 1, "the lived-through application in the ended session")
	assert_equal(by_session[next_session], 1, "the application after the end in the next one")
	restore()
end

-- A BACKEND CLIENT'S BACKGROUND SWEEP NEVER OPENS A SESSION. Backend
-- exposures drain sessionless. After an explicit start and end, an exposure
-- re-armed by a re-grant reached the owed start through the sweep, and the
-- tick emitted app.session_started with no host activity.
function extra_tests.test_backend_background_sweep_opens_no_session()
	reset()
	local client = granted_client({ source = "backend" })
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_true(client:session_end("complete"))
	client:set_consent(false)
	client:set_consent(true)
	client.queue.items = {}
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	for _ = 1, 5 do
		advance_seconds(1)
		client:update(1)
	end
	assert_equal(#queued_events(client, "app.session_started"), 0,
		"no SDK tick opened a session for a backend client")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	for _, exposure in ipairs(queued_events(client, "experiment_exposure")) do
		assert_nil(exposure.session_id, "a backend exposure drains sessionless")
	end
end

function extra_tests.test_extra_application_after_end_has_distinct_occurrence()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	extra_tests.fetch_apply(client, "exp-checkout")
	assert_equal(#queued_events(client, "experiment_exposure"), 1, "exposed in the first session")
	assert_true(client:session_end("complete"))
	client.queue.items = {}
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_true(client:track_exposure("exp-checkout"))
	for _ = 1, 5 do
		advance_seconds(1)
		client.experiments:tick(1)
	end
	local exposures = queued_events(client, "experiment_exposure")
	assert_equal(#exposures, 2, "the application and the explicit extra one")
	assert_true(exposures[1].event_id ~= exposures[2].event_id, "with distinct ids")
	for _, exposure in ipairs(exposures) do
		assert_equal(exposure.session_id, client.session_id, "both in the new session")
	end
end

-- ...AND A BACKEND CLIENT'S EXPLICIT EXPOSURE OPENS NOTHING. Opening early
-- applies the enqueue's own rule: an SDK fact of a backend client never owes a
-- start, so the explicit exposure after an end drains sessionless, as before.
function extra_tests.test_backend_explicit_exposure_after_end_opens_no_session()
	reset()
	local client = granted_client({ source = "backend" })
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_true(client:session_end("complete"))
	client.queue.items = {}
	assert_true(client:track_exposure("exp-checkout"))
	client.experiments:tick(0)
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	assert_equal(#queued_events(client, "app.session_started"), 0,
		"the explicit exposure opened no session")
	for _, exposure in ipairs(queued_events(client, "experiment_exposure")) do
		assert_nil(exposure.session_id, "a backend exposure drains sessionless")
	end
end

-- Golden responses cover refused age bands and an adult assignment.
-- Capture/projection hashes are recorded in
-- test/fixtures/experiment-age/contract.md.
function extra_tests.test_age_golden_hashes()
	local status = os.execute("python3 test/test_experiment_age_golden.py")
	assert_true(status == 0 or status == true, "golden fixture SHA-256 must match; re-review scanner pins")
end

function extra_tests.age_golden(band)
	local file = assert(io.open("test/fixtures/experiment-age/" .. band .. ".json", "rb"))
	local body = file:read("*a")
	file:close()
	return body
end

function extra_tests.test_age_golden_adult_control()
	local result, outcome = experiments.apply(nil,
		{ status = 200, response = extra_tests.served_age_golden() }, 1000,
		"exposure-banner", "exposure-app", "develop", {})
	assert_true(result.ok and result.assigned)
	assert_equal(result.variant_key, "control")
	assert_true(outcome.authoritative)
end

function extra_tests.served_age_golden()
	local body = json.decode(extra_tests.age_golden("adult"))
	body.served_revision, body.served_kill_gate, body.served_at = 7, false, "1970-01-01T00:16:40Z"
	return json.encode(body)
end

function extra_tests.age_refusal(band)
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	next_response_body = extra_tests.served_age_golden()
	client:fetch_experiment_assignment("exposure-banner", { age_band = "adult" })
	assert_equal(client:experiment_variant("exposure-banner"), "control", "adult prefill ran")
	next_response_body = extra_tests.age_golden(band)
	local attributes = band == "undeclared" and {} or { age_band = band }
	local result
	client:fetch_experiment_assignment("exposure-banner", attributes, function(value) result = value end)
	local sent = query_params(last_assignment_request().url)
	assert_equal(sent.age_band, attributes.age_band, "wire declaration")
	assert_true(result.ok and not result.assigned and not result.from_cache, "authoritative refusal")
	assert_equal(result.reason, "age_ineligible", "reason remains its own verdict")
	assert_nil(client:experiment_variant("exposure-banner"), "memory assignment withdrawn")
	assert_nil(client:experiment_payload("exposure-banner"), "payload withdrawn")
	local before = #assignment_requests()
	advance_seconds(1000)
	client:update(0)
	assert_equal(#assignment_requests(), before, "refusal must stop revalidation")
	client:shutdown()
	storage.reset()
	local restarted = assert(sdk.new(config({ app_key = "exposure-app" })))
	restarted:set_consent(true)
	assert_nil(restarted:experiment_variant("exposure-banner"), "durable assignment withdrawn")
	restarted:shutdown()
	restore()
end

function extra_tests.test_age_golden_undeclared_refusal()
	extra_tests.age_refusal("undeclared")
end
function extra_tests.test_age_golden_unknown_refusal()
	extra_tests.age_refusal("unknown")
end
function extra_tests.test_age_golden_under_threshold_refusal()
	extra_tests.age_refusal("under_threshold")
end

function extra_tests.test_age_future_reason_clears_assignment()
	reset()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	next_response_body = extra_tests.served_age_golden()
	client:fetch_experiment_assignment("exposure-banner", {})
	-- Explicitly derived negative control, not a server-captured verdict.
	next_response_body = extra_tests.age_golden("unknown"):gsub('"age_ineligible"', '"future_age_reason"')
	local result
	client:fetch_experiment_assignment("exposure-banner", {}, function(value) result = value end)
	assert_true(result.ok and not result.assigned and not result.from_cache)
	assert_equal(result.reason, "unknown")
	assert_nil(client:experiment_variant("exposure-banner"))
	client:shutdown()
end

function extra_tests.test_age_api_contract()
	for _, band in ipairs({ "adult", "unknown", "under_threshold" }) do
		reset()
		local client = granted_client({ app_key = "exposure-app" })
		client:set_consent(true)
		local attrs = { geo = "DE" }
		next_response_body = extra_tests.age_golden(band)
		local count, result = 0, nil
		local ok = client:fetch_experiment_assignment_with_age_band("exposure-banner", band, attrs,
			function(value) count = count + 1; result = value end)
		assert_true(ok)
		assert_equal(count, 1)
		assert_equal(query_params(last_assignment_request().url).age_band, band)
		assert_equal(attrs.geo, "DE")
		assert_nil(attrs.age_band, "caller map unchanged")
		assert_equal(result.assigned, band == "adult")
		if band ~= "adult" then assert_equal(result.reason, "age_ineligible") end
		client:shutdown()
	end
end

function extra_tests.test_age_api_invalid_and_conflicting()
	reset()
	local client = granted_client()
	for _, band in ipairs({ "minor", "ADULT", " adult ", "", false, 1, {} }) do
		local count, result = 0, nil
		local ok, err = client:fetch_experiment_assignment_with_age_band("exp-checkout", band,
			function(value) count = count + 1; result = value end)
		assert_equal(ok, false)
		assert_equal(err, "invalid_experiment_age_band")
		assert_equal(result.error, err)
		assert_equal(count, 1)
	end
	for _, declared in ipairs({ "unknown", "under_threshold", "", " adult " }) do
		local ok, err = client:fetch_experiment_assignment_with_age_band("exp-checkout", "adult",
			{ age_band = declared })
		assert_equal(ok, false)
		assert_equal(err, "invalid_experiment_age_band")
	end
	assert_equal(#assignment_requests(), 0, "invalid declarations never dispatch")
	client:shutdown()
end

function extra_tests.test_age_attributes_keep_refusals()
	for _, refusal in ipairs({ "unknown", "under_threshold", "", " adult ", false, {}, string.rep(" ", 512) .. "adult" }) do
		local attrs = { age_band = "adult", custom_attribute_age_band = refusal }
		for i = 1, 70 do attrs["custom_attribute_a" .. string.format("%02d", i)] = "x" end
		local pairs_out = experiments.normalize_assignment_attributes(attrs)
		local out = {}
		for _, pair in ipairs(pairs_out) do out[pair.name] = pair.value end
		assert_equal(#pairs_out, 64)
		assert_equal(out.age_band, "adult", "canonical band survives cap")
		local expected = type(refusal) == "string" and #refusal <= 512 and refusal or "unknown"
		assert_equal(out.custom_attribute_age_band, expected, "refusing alias survives without promotion")
	end
	local out = experiments.normalize_assignment_attributes({ age_band = "under_threshold", custom_attribute_age_band = "adult" })
	assert_equal(out[1].name, "age_band")
	assert_equal(out[1].value, "under_threshold")
end

function extra_tests.test_age_restart_keeps_declarations()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	next_response_body = extra_tests.served_age_golden()
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", { geo = "DE" })
	client:shutdown()
	storage.reset()
	local restarted = assert(sdk.new(config({ app_key = "exposure-app" })))
	restarted:set_consent(true)
	assert_equal(restarted:experiment_variant("exposure-banner"), "control", "durable positive control")
	restarted:update(0) -- restore arms its first cadence on the first tick
	local before = #assignment_requests()
	advance_seconds(1000)
	restarted:update(0)
	assert_equal(#assignment_requests(), before + 1, "restored cadence executed")
	assert_equal(query_params(last_assignment_request().url).age_band, "adult", "restored declaration")
	restarted:shutdown()
	restore()
end

function extra_tests.test_age_restored_refusal_never_promoted()
	for _, refusal in ipairs({ "", " adult ", string.rep("x", 513) }) do
		reset()
		local restore = install_fake_sys_storage()
		local client = granted_client({ app_key = "exposure-app" })
		client:set_consent(true)
		next_response_body = extra_tests.served_age_golden()
		client:fetch_experiment_assignment("exposure-banner", { custom_attribute_age_band = "adult" })
		client:shutdown()
		local record = storage.load_experiments(client.config)
		for _, entry in pairs(record.entries) do
			entry.attributes = { { name = "age_band", value = "adult" },
				{ name = "custom_attribute_age_band", value = refusal },
				{ name = "custom_attribute_age_band", value = "adult" } }
		end
		storage.save_experiments(client.config, record)
		storage.reset()
		local restarted = assert(sdk.new(config({ app_key = "exposure-app" })))
		restarted:set_consent(true)
		restarted:update(0)
		advance_seconds(1000)
		restarted:update(0)
		local sent = query_params(last_assignment_request().url)
		assert_equal(sent.age_band, "adult")
		assert_equal(sent.custom_attribute_age_band, #refusal <= 512 and refusal or "unknown")
		restarted:shutdown()
		restore()
	end
end

function extra_tests.test_restored_undeclared_client_id_assignment_is_not_served()
	-- A record written by a release that sent no age declaration holds a
	-- client-id assignment with no age attribute. Client-id admission
	-- requires a declaration, so that entry is neither served nor exposed
	-- at restore; it waits for a fetch under the host's current
	-- declaration. The adult and synthetic-subject entries in the same
	-- record are the controls.
	reset()
	local restore = install_fake_sys_storage()
	local seed = granted_client()
	next_response_body = assignment_body({ experiment_key = "exp-undeclared" })
	fetch(seed, "exp-undeclared", { geo = "de" })
	next_response_body = assignment_body({ experiment_key = "exp-declared" })
	fetch(seed, "exp-declared", { age_band = "adult" })
	next_response_body = assignment_body({
		experiment_key = "exp-synthetic",
		boundary = { assignment_unit = "synthetic_subject_key" },
	})
	fetch(seed, "exp-synthetic")
	next_status = 202
	next_response_body = nil
	assert_true(seed:shutdown())
	storage.reset()

	next_status = 200
	local before = #assignment_requests()
	local relaunch = assert(sdk.new(config()))
	assert_nil(relaunch:experiment_variant("exp-undeclared"),
		"an undeclared client-id assignment is not served after a restart")
	assert_equal(relaunch:experiment_variant("exp-declared"), "treatment",
		"control: a client-id assignment declared adult restores")
	assert_equal(relaunch:experiment_variant("exp-synthetic"), "treatment",
		"control: a synthetic-subject assignment has no age gate and restores")
	assert_nil(relaunch.experiments.pending_exposure["exp-undeclared"],
		"the undeclared assignment arms no exposure")
	local armed = 0
	for _ in pairs(relaunch.experiments.pending_exposure) do
		armed = armed + 1
	end
	assert_equal(armed, 0, "restoring assignments does not apply them")
	assert_equal(#assignment_requests(), before, "the restore makes no request")

	next_response_body = assignment_body({
		experiment_key = "exp-undeclared",
		variant_key = "decided",
	})
	local result = fetch(relaunch, "exp-undeclared", { age_band = "adult" })
	assert_true(result.ok and result.assigned and result.from_cache ~= true,
		"the next fetch is decided by the server, not by the restored entry")
	assert_equal(query_params(last_assignment_request().url).age_band, "adult",
		"the fetch carries the host's current declaration")
	assert_equal(relaunch:experiment_variant("exp-undeclared"), "decided")
	relaunch:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_module_facade()
	reset()
	sdk.shutdown()
	local calls, rejected = 0, nil
	local ok, err = sdk.fetch_experiment_assignment_with_age_band("exposure-banner", "adult",
		function(value) calls = calls + 1; rejected = value end)
	assert_equal(ok, false)
	assert_equal(err, "not_initialized")
	assert_equal(rejected.error, err)
	assert_equal(calls, 1)
	local cfg = config({ app_key = "exposure-app" })
	assert(sdk.init(cfg))
	sdk.set_consent(true)
	next_response_body = extra_tests.served_age_golden()
	local result
	assert(sdk.fetch_experiment_assignment_with_age_band("exposure-banner", "adult",
		function(value) result = value end))
	assert_true(result.ok and result.assigned)
	assert_equal(query_params(last_assignment_request().url).age_band, "adult")
	sdk.shutdown()
end

function extra_tests.test_age_remote_config_keeps_targeting_rules()
	reset()
	local client = granted_client({ remote_config_attributes_enabled = true })
	local cases = {
		{ attributes = { age_band = "adult", geo = " US " }, expected = { geo = "US" } },
		{ attributes = { custom_attribute_age_band = " adult " }, expected = { custom_attribute_age_band = "adult" } },
		{ attributes = { custom_attribute_age_band = " " }, expected = {} },
		{ attributes = { custom_attribute_age_band = string.rep("x", 513) }, expected = {} },
		{ attributes = { custom_attribute_age_band = false }, expected = { custom_attribute_age_band = "false" } },
		{ attributes = { custom_attribute_age_band = {} }, expected = {} },
	}
	local capped = { age_band = "adult", custom_attribute_age_band = "under_threshold" }
	local expected = {}
	for i = 1, 64 do
		local key = string.format("custom_attribute_a%02d", i)
		capped[key], expected[key] = "value", "value"
	end
	cases[#cases + 1] = { attributes = capped, expected = expected }
	local failures = {}
	for i, case in ipairs(cases) do
		assert_true(client:set_remote_config_attributes(case.attributes))
		next_response_body = '{"version":1,"values":{}}'
		local before = #requests
		assert_true(client:fetch_remote_config())
		assert_equal(#requests, before + 1, "real remote-config dispatch ran")
		local sent = query_params(requests[#requests].url)
		for key, value in pairs(sent) do
			if case.expected[key] ~= value then failures[#failures + 1] = i .. ": unexpected " .. key end
		end
		for key, value in pairs(case.expected) do
			if sent[key] ~= value then failures[#failures + 1] = i .. ": missing " .. key end
		end
	end
	client:shutdown()
	assert_equal(#failures, 0, table.concat(failures, "; "))
end

function extra_tests.test_age_api_lifecycle_precedes_arguments()
	for _, state in ipairs({ "disabled", "shutdown" }) do
		for _, input in ipairs({ { "invalid" }, { "adult", false }, { "adult", {} } }) do
			reset()
			local client = assert(sdk.new(config({ experiments_enabled = state ~= "disabled" })))
			if state == "shutdown" then client:shutdown() end
			local expected = state == "shutdown" and "shutdown" or "experiments_not_configured"
			local calls, result, before = 0, nil, #requests
			local ok, err = client:fetch_experiment_assignment_with_age_band("exp-checkout", input[1], input[2],
				function(value) calls = calls + 1; result = value end)
			assert_equal(ok, false)
			assert_equal(err, expected, state .. " precedes argument validation")
			assert_equal(result.error, expected)
			assert_equal(result.ok, false)
			assert_equal(result.from_cache, false)
			assert_equal(calls, 1)
			assert_equal(#requests, before, "unavailable client never dispatched")
			assert_equal(pcall(function()
				client:fetch_experiment_assignment_with_age_band("exp-checkout", "invalid", function() error("host callback") end)
			end), true, "host callback remains protected")
			client:shutdown()
		end
	end
end

function extra_tests.test_age_capability_is_distinct()
	assert_equal(sdk.supports("experiments_assignment"), true, "existing capability")
	assert_equal(sdk.supports("experiments_future_unknown"), false, "unknown capability control")
	assert_equal(sdk.supports("experiments_age_band"), true, "new method needs its own capability")
	assert_equal(type(sdk.fetch_experiment_assignment_with_age_band), "function")
end

-- ── age refusal withdraws the subject's owed applications ────────────────────
--
-- An authoritative age_ineligible refusal for experiment K withdraws what the
-- refused subject still owes for K: owed exposures, accepted-but-undelivered
-- facts (queue, retained batch, loaded spool chunks, durable spool), and the
-- durable entry an owed exposure could re-arm from. Every other not-assigned
-- reason keeps the owed facts (the kill-switch control below). Scope is K and
-- that subject only.

-- The refused subject's server-minted fact key, as the golden fixtures carry it.
function extra_tests.age_fact_key()
	return json.decode(extra_tests.served_age_golden()).subject_fact_key
end

-- The captured refusal for the admitted subject; another reason is swapped in
-- for the controls.
function extra_tests.refusal_body(reason)
	local body = extra_tests.age_golden("under_threshold")
	return (body:gsub('"age_ineligible"', '"' .. reason .. '"', 1))
end

-- Experiment facts of `experiment_key` in a list of queued events or wire
-- envelopes, narrowed to one subject's facts when `fact_key` is given.
function extra_tests.count_facts(list, experiment_key, fact_key)
	list = list or {}
	local exposures, outcomes = 0, 0
	for i = 1, #list do
		local props = type(list[i]) == "table" and list[i].props or nil
		if type(props) == "table" and props.experiment_key == experiment_key
			and (fact_key == nil or props.assignment_key == fact_key) then
			if list[i].event_name == "experiment_exposure" then
				exposures = exposures + 1
			elseif list[i].event_name == "experiment_outcome" then
				outcomes = outcomes + 1
			end
		end
	end
	return exposures, outcomes
end

-- The owed exposure snapshots an experiment still holds (0 when none).
function extra_tests.owed_count(client, experiment_key)
	return #(client.experiments.pending_exposure[experiment_key] or {})
end

function extra_tests.disk_facts(client, experiment_key, fact_key)
	return extra_tests.count_facts(storage.load_spool(client.config), experiment_key, fact_key)
end

function extra_tests.chunk_facts(client, experiment_key, fact_key)
	local all = {}
	for i = 1, #client.spool_batches do
		for j = 1, #client.spool_batches[i] do
			all[#all + 1] = client.spool_batches[i][j]
		end
	end
	return extra_tests.count_facts(all, experiment_key, fact_key)
end

-- Every envelope the events:batch requests after index `from` carried, and
-- the experiment facts of `experiment_key` among them.
function extra_tests.delivered_facts(from, experiment_key, fact_key)
	local envelopes = {}
	for i = from + 1, #requests do
		if requests[i].url:find("/v1/events:batch", 1, true) then
			for _, env in ipairs(json.decode(requests[i].body).events or {}) do
				envelopes[#envelopes + 1] = env
			end
		end
	end
	local exposures, outcomes = extra_tests.count_facts(envelopes, experiment_key, fact_key)
	return exposures, outcomes, envelopes
end

function extra_tests.has_event(envelopes, event_name)
	for i = 1, #envelopes do
		if envelopes[i].event_name == event_name then
			return true
		end
	end
	return false
end

function extra_tests.batch_answer(status)
	return function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = status, response = status == 202 and '{"accepted":1}' or "{}" })
			return true
		end
		return false
	end
end

-- A client on the golden fixtures' app with durable fake storage and granted
-- analytics consent. No assignment yet.
function extra_tests.age_client(overrides)
	reset()
	local restore = install_fake_sys_storage()
	local settings = { app_key = "exposure-app" }
	for key, value in pairs(overrides or {}) do
		settings[key] = value
	end
	local client = granted_client(settings)
	client:set_consent(true)
	return client, restore
end

-- The subject is admitted (adult) to `experiment_key`: the golden adult body
-- for exposure-banner, a same-subject assignment (same fact key) otherwise.
function extra_tests.admit(client, experiment_key)
	experiment_key = experiment_key or "exposure-banner"
	if experiment_key == "exposure-banner" then
		next_response_body = extra_tests.served_age_golden()
	else
		next_response_body = assignment_body({
			app_key = "exposure-app",
			experiment_key = experiment_key,
			subject_fact_key = extra_tests.age_fact_key(),
		})
	end
	local served = json.decode(next_response_body)
	served.served_revision, served.served_kill_gate, served.served_at = 7, false, "1970-01-01T00:16:40Z"
	next_response_body = json.encode(served)
	local result
	client:fetch_experiment_assignment_with_age_band(experiment_key, "adult", nil,
		function(value) result = value end)
	assert_true(result and result.ok and result.assigned, "adult admission control: " .. experiment_key)
	extra_tests.apply(client, experiment_key)
end

function extra_tests.refuse(client, reason)
	next_response_body = extra_tests.refusal_body(reason)
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_equal(result and result.reason, reason, "authoritative refusal control")
	return result
end

-- The owed scene: the exposure is OWED in memory (the queue was full when the
-- treatment applied), an outcome is accepted in the queue, then the refusal
-- lands by explicit fetch or by the automatic revalidation.
function extra_tests.owed_scene(reason, via_revalidation)
	local client, restore = extra_tests.age_client({ buffer_size = 1 })
		extra_tests.admit(client)
	assert_true(client:flush({ include_summaries = false }))
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "an accepted outcome")
	assert_true(client:track_exposure("exposure-banner"))
	client.experiments:sweep_owed(true)
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "the full queue keeps the extra exposure owed")
	if via_revalidation then
		client:update(0) -- arms the cadence
		next_response_body = extra_tests.refusal_body(reason)
		local before = #assignment_requests()
		advance_seconds(1000)
		client:update(0.016)
		assert_equal(#assignment_requests(), before + 1, "the revalidation dispatched")
		assert_equal(query_params(last_assignment_request().url).age_band, "adult",
			"the revalidation re-sent the admitted declaration")
	else
		extra_tests.refuse(client, reason)
	end
	return client, restore
end

function extra_tests.assert_owed_withdrawn(via_revalidation)
	local path = via_revalidation and "revalidation: " or "explicit fetch: "
	local client, restore = extra_tests.owed_scene("age_ineligible", via_revalidation)
	assert_nil(client:experiment_variant("exposure-banner"), path .. "nothing is served")
	assert_nil(client.experiments.pending_exposure["exposure-banner"], path .. "no owed exposure")
	assert_nil(client.experiments.applications["exposure-banner"], path .. "no re-arm intent")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_equal(exposures + outcomes, 0, path .. "no accepted fact stays queued")
	exposures, outcomes = extra_tests.count_facts(client.spool_record, "exposure-banner")
	assert_equal(exposures + outcomes, 0, path .. "the refusal spooled no copy")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, path .. "the refusal wrote no durable copy")
	local ok, err = extra_tests.outcome(client, "exposure-banner", "score", 2)
	assert_equal(ok, false, path .. "a new outcome is refused")
	assert_equal(err, "no_assignment", path .. "refused locally")

	assert_true(client:track("host-after-refusal"))
	local from = #requests
	local assignments = #assignment_requests()
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	client:flush({ include_summaries = false })
	advance_seconds(1000)
	client:update(0.016)
	client:flush({ include_summaries = false })
	local delivered
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, path .. "no fact of the refused experiment is delivered")
	assert_true(extra_tests.has_event(delivered, "host-after-refusal"), path .. "the host's event delivers")
	assert_equal(#assignment_requests(), assignments, path .. "the refusal stopped revalidation")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_withdraws_owed_applications()
	extra_tests.assert_owed_withdrawn(false)
end

function extra_tests.test_age_revalidation_refusal_withdraws_owed_applications()
	extra_tests.assert_owed_withdrawn(true)
end

function extra_tests.test_age_refusal_leaves_nothing_to_replay()
	-- No persist: the refusal itself must write no durable copy.
	local client, restore = extra_tests.owed_scene("age_ineligible", false)
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the refusal wrote no durable copy of the owed exposure")
	storage.reset() -- SIMULATED PROCESS DEATH: memory dies, the fake disk survives
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_nil(relaunch:experiment_variant("exposure-banner"), "the withdrawal landed durably")
	assert_nil(relaunch.experiments.pending_exposure["exposure-banner"], "nothing re-arms at relaunch")
	assert_true(relaunch:track("host-after-relaunch"))
	local from = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	relaunch:update(0.016)
	relaunch:flush({ include_summaries = false })
	local delivered
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "nothing of the refused experiment replays")
	assert_true(extra_tests.has_event(delivered, "host-after-relaunch"), "the relaunch delivers")
	relaunch:shutdown()
	restore()
	storage.reset()

	-- persist() BEFORE the refusal: its durable copies must not replay.
	client, restore = extra_tests.age_client()
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	assert_true(client:session_start(), "a new session")
	extra_tests.apply(client, "exposure-banner")
	assert_true(client:track("host-before-persist"))
	assert_true(client:persist())
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_true(exposures == 2 and outcomes == 1, "persist captured the facts durably")
	extra_tests.refuse(client, "age_ineligible")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the refusal rewrote the persisted copies away")
	storage.reset() -- SIMULATED PROCESS DEATH
	relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	from = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	relaunch:update(0.016)
	relaunch:flush({ include_summaries = false })
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "copies persisted before the refusal do not replay")
	assert_true(extra_tests.has_event(delivered, "host-before-persist"), "the host's persisted event replays")
	relaunch:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_kill_switch_keeps_owed_applications()
	local client, restore = extra_tests.owed_scene("kill_switch", false)
	assert_nil(client:experiment_variant("exposure-banner"), "the kill stops serving")
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "the owed exposure survives the kill")
	local _, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_equal(outcomes, 1, "the accepted outcome stays queued")
	local exposures = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures, 1, "the drop captured the owed exposure durably")
	local from = #requests
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	client:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures, 1, "the owed exposure is delivered after the kill")
	assert_equal(outcomes, 1, "and so is the accepted outcome")
	client:shutdown()
	restore()
	storage.reset()

	client, restore = extra_tests.owed_scene("kill_switch", false)
	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_true(relaunch:spool_pending(), "the durable capture survived the death")
	from = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	exposures = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures, 1, "the captured exposure replays after relaunch")
	relaunch:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_spares_other_experiment()
	local fact_key = extra_tests.age_fact_key()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	extra_tests.admit(client, "exposure-other")
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	assert_true(extra_tests.outcome(client, "exposure-other", "score", 1))
	assert_true(client:persist())
	-- A renewal owes both exposures again, in memory.
	assert_true(client:session_start())
	assert_equal(client:apply_experiment_variant("exposure-banner"), "control")
	assert_equal(client:apply_experiment_variant("exposure-other"), "treatment")
	-- ANOTHER subject's exposure-banner application, as a subject re-mint
	-- leaves it behind (an owed exposure and an accepted outcome under its own
	-- fact key): not the refused subject's to withdraw.
	client.experiments:queue_application("exposure-banner", client.experiments:exposure_snapshot({
		version = 1, version_wire = "1", served_revision_wire = "7", served_kill_gate = false, served_at = "1970-01-01T00:16:40Z", subject_key = "spcid_" .. string.rep("c", 32),
		subject_fact_key = fixture_subject_fact_key, variant_key = "control",
		assignment_unit = "client_id",
	}))
	assert_true(client:enqueue_event("experiment_outcome", {
		experiment_key = "exposure-banner", experiment_version = 1,
		assignment_key = fixture_subject_fact_key, variant_key = "control",
		assignment_unit = "client_id", outcome_key = "score", outcome_value = 7,
	}, nil, { omit_user_id = true }))

	extra_tests.refuse(client, "age_ineligible")
	local owed = client.experiments.pending_exposure["exposure-banner"]
	assert_true(owed ~= nil and #owed == 1, "the refused experiment owes only the other subject's exposure")
	assert_equal(owed[1].entry.subject_fact_key, fixture_subject_fact_key, "which stays owed")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
	assert_equal(exposures + outcomes, 0, "the refused subject's facts left the queue")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "and the durable spool")
	assert_equal(client:experiment_variant("exposure-other"), "treatment", "the other experiment still serves")
	assert_equal(extra_tests.owed_count(client, "exposure-other"), 1, "its owed exposure stays owed")
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-other")
	assert_true(exposures == 1 and outcomes == 1, "its accepted facts stay queued")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-other")
	assert_true(exposures == 1 and outcomes == 1, "and durably spooled")
	_, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fixture_subject_fact_key)
	assert_equal(outcomes, 1, "another subject's fact for the refused experiment stays queued")

	local from = #requests
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	client:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner", fact_key)
	assert_equal(exposures + outcomes, 0, "nothing of the refused subject's experiment is delivered")
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-other")
	assert_true(exposures == 2 and outcomes == 1, "the other experiment's owed and accepted facts are delivered")
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner", fixture_subject_fact_key)
	assert_true(exposures == 1 and outcomes == 1, "another subject's facts are delivered")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_filters_retained_batch()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	extra_tests.admit(client, "exposure-other")
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	assert_true(client:track("filler-host-event"))
	responder = extra_tests.batch_answer(503)
	assert_true(not client:flush({ include_summaries = false }), "the 503 retains the batch")
	responder = nil
	assert_true(client.in_flight_batch ~= nil and not client.publish_in_flight, "retained between attempts")
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "the failed batch spooled durably")

	extra_tests.refuse(client, "age_ineligible")
	exposures, outcomes = extra_tests.count_facts(client.in_flight_batch, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the retained batch lost the refused facts")
	exposures = extra_tests.count_facts(client.in_flight_batch, "exposure-other")
	assert_equal(exposures, 1, "and kept the other experiment's")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "their durable copies are withdrawn")

	responder = extra_tests.batch_answer(202)
	advance_seconds(60)
	local from = #requests
	assert_true(client:flush({ include_summaries = false }))
	responder = nil
	local delivered
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the retry does not re-send the refused facts")
	assert_equal((extra_tests.delivered_facts(from, "exposure-other")), 1, "it delivers the other experiment's")
	assert_true(extra_tests.has_event(delivered, "filler-host-event"), "and the host's event")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_filters_restored_spool_chunks()
	local first, restore = extra_tests.age_client()
	assert_true(first:session_start())
	extra_tests.admit(first)
	assert_true(extra_tests.outcome(first, "exposure-banner", "score", 1))
	assert_true(first:track("filler-host-event"))
	responder = extra_tests.batch_answer(503)
	assert_true(not first:flush({ include_summaries = false }))
	responder = nil
	storage.reset() -- SIMULATED PROCESS DEATH

	local second = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_true(second:spool_pending(), "the spooled batch awaits re-send")
	assert_equal(second:experiment_variant("exposure-banner"), "control", "the declared assignment restored")
	local exposures, outcomes = extra_tests.chunk_facts(second, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "the loaded chunks carry the facts")
	extra_tests.refuse(second, "age_ineligible")
	exposures, outcomes = extra_tests.chunk_facts(second, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the loaded chunks lost the refused facts")
	assert_nil(second.experiments.pending_exposure["exposure-banner"], "the restore's owed exposure is withdrawn")

	local from = #requests
	assert_true(second:flush({ include_summaries = false }))
	local delivered
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the spool re-send excludes the refused facts")
	assert_true(extra_tests.has_event(delivered, "filler-host-event"), "and still delivers the host's event")
	second:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_leaves_wire_batch_unrecalled()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	assert_true(client:track("filler-host-event"))
	local held = nil
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			held = callback
			return true
		end
		return false
	end
	client:flush({ include_summaries = false })
	responder = nil
	assert_true(held ~= nil and client.publish_in_flight, "the batch is on the wire")

	-- The refusal lands mid-flight: the attempt is wire-ambiguous. It is not
	-- claimed as withdrawn, and it must not be re-sent.
	local dropped = client.stats.dropped
	extra_tests.refuse(client, "age_ineligible")
	assert_equal(client.stats.dropped, dropped, "the wire batch's facts are not counted as withdrawn")
	local exposures, outcomes = extra_tests.count_facts(client.in_flight_batch, "exposure-banner")
	assert_equal(exposures + outcomes, 2, "a batch on the wire is past recall")
	client:persist()
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "a pre-settle snapshot leaves the refused facts out")
	local captured = storage.load_spool(client.config)
	assert_true(extra_tests.has_event(captured, "filler-host-event"), "and still captures the host's event")

	held(nil, nil, { status = 503, response = "{}" })
	exposures, outcomes = extra_tests.count_facts(client.in_flight_batch, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the retained failure drops the refused facts")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "and spools none of them")
	responder = extra_tests.batch_answer(202)
	advance_seconds(60)
	local from = #requests
	assert_true(client:flush({ include_summaries = false }))
	responder = nil
	local delivered
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "the retry does not re-send them")
	assert_true(extra_tests.has_event(delivered, "filler-host-event"), "the host's event is retried")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_withdraws_across_consent_transition()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	local held = {}
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	local late = nil
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) late = value end)
	responder = nil
	assert_equal(#held, 1)
	assert_true(client:set_consent(false))
	assert_true(client:set_consent(true))
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 0,
		"the grant does not apply a variant while the declaration is pending")

	-- The refusal answers across the transition: constructive half
	-- suppressed, the withdrawal still lands.
	held[1](nil, nil, { status = 200, response = extra_tests.age_golden("under_threshold") })
	assert_equal(late and late.error, "consent_changed", "the late refusal answers closed")
	assert_nil(client:experiment_variant("exposure-banner"), "nothing is served")
	assert_nil(client.experiments.pending_exposure["exposure-banner"], "the re-armed exposure is withdrawn")
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "and not captured durably")
	assert_true(client:track("host-after-refusal"))
	local from = #requests
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	client:flush({ include_summaries = false })
	local delivered
	exposures, outcomes, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "no fact of the refused experiment is delivered")
	assert_true(extra_tests.has_event(delivered, "host-after-refusal"), "the host's event delivers")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_withdraws_on_stale_epoch()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	extra_tests.admit(client, "exposure-other")
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	-- Apply both variants again in the renewed session; an ordinary latch keeps their records.
	assert_true(client:session_start())
	assert_equal(client:apply_experiment_variant("exposure-banner"), "control")
	assert_equal(client:apply_experiment_variant("exposure-other"), "treatment")
	local held = {}
	responder = function(url, _, callback)
		if not url:find("experiment_key=exposure-banner", 1, true) then
			return false
		end
		held[#held + 1] = callback
		return true
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	responder = nil
	assert_equal(#held, 1)
	next_status = 401
	next_response_body = json.encode({ error = "unauthorized" })
	client:fetch_experiment_assignment_with_age_band("exposure-other", "adult", nil, function() end)
	next_status = 200
	assert_true(client.experiments.auth_blocked, "the sibling's 401 latched the plane")
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "the latch kept the owed exposure")

	held[1](nil, nil, { status = 200, response = extra_tests.age_golden("under_threshold") })
	assert_nil(client.experiments.pending_exposure["exposure-banner"],
		"the stale-epoch refusal withdrew the owed exposure")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "and the accepted facts")
	assert_equal(extra_tests.owed_count(client, "exposure-other"), 1, "the other experiment still owes")
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil, "the durable record is readable")
	assert_nil(record.entries["exposure-banner"], "the refused entry is dropped durably")
	assert_true(record.entries["exposure-other"] ~= nil, "the latch retained the other record")

	extra_tests.admit(client, "exposure-other") -- a new authorized fetch releases its apply latch
	local from = #requests
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "no fact of the refused experiment is delivered")
	assert_equal((extra_tests.delivered_facts(from, "exposure-other")), 2,
		"the other experiment's facts are delivered")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_withdrawn_exposure_reexposes_on_readmission()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_equal((extra_tests.count_facts(client.queue.items, "exposure-banner")), 1, "the exposure is queued")
	extra_tests.refuse(client, "age_ineligible")
	assert_equal((extra_tests.count_facts(client.queue.items, "exposure-banner")), 0, "and withdrawn")
	-- The withdrawn exposure never egressed: a later adult admission in the
	-- same session is exposed again.
	extra_tests.admit(client)
	assert_equal((extra_tests.count_facts(client.queue.items, "exposure-banner")), 1,
		"the readmission is exposed again")
	local from = #requests
	assert_true(client:flush({ include_summaries = false }))
	assert_equal((extra_tests.delivered_facts(from, "exposure-banner")), 1, "and delivered")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_without_known_key_spares_other_subject()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	-- ANOTHER subject's exposure-banner applications, as a subject re-mint
	-- leaves them behind: an accepted exposure and outcome, persisted, and an
	-- owed exposure, all under that subject's own fact key.
	local other = {
		version = 1, version_wire = "1", served_revision_wire = "7", served_kill_gate = false, served_at = "1970-01-01T00:16:40Z", subject_key = "spcid_" .. string.rep("c", 32),
		subject_fact_key = fixture_subject_fact_key, variant_key = "control",
		assignment_unit = "client_id",
	}
	local props = {
		experiment_key = "exposure-banner", experiment_version = 1,
		assignment_key = fixture_subject_fact_key, variant_key = "control",
		assignment_unit = "client_id",
	}
	assert_true(client:enqueue_event("experiment_exposure", props, nil, { omit_user_id = true }))
	props.outcome_key, props.outcome_value = "score", 7
	assert_true(client:enqueue_event("experiment_outcome", props, nil, { omit_user_id = true }))
	assert_true(client:persist())
	client.experiments:queue_application("exposure-banner", client.experiments:exposure_snapshot(other))
	-- The refused subject holds no assignment of the experiment and owes
	-- nothing for it, and the refusal names no fact key: none is known.
	assert_nil(client.experiments.entries["exposure-banner"], "no local assignment supplies a key")
	next_response_body = (extra_tests.refusal_body("age_ineligible")
		:gsub('"subject_fact_key":"[^"]*",', "", 1))
	assert_true(not next_response_body:find('"subject_fact_key"', 1, true), "the refusal names no fact key")
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_equal(result and result.reason, "age_ineligible", "authoritative refusal control")

	local owed = client.experiments.pending_exposure["exposure-banner"]
	assert_true(owed ~= nil and #owed == 1, "the other subject's owed exposure stays owed")
	assert_equal(owed[1].entry.subject_key, other.subject_key, "under its own subject")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "the other subject's accepted facts stay queued")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "and durably spooled")

	local from = #requests
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	client:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner", fixture_subject_fact_key)
	assert_true(exposures == 2 and outcomes == 1, "the other subject's owed and accepted facts are delivered")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_readmission_exposure_survives_withdrawn_batch_ack()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	local withdrawn = queued_events(client, "experiment_exposure")[1]
	assert_true(withdrawn ~= nil, "the admission's exposure is queued")
	local held = {}
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:flush({ include_summaries = false })
	assert_true(held[1] ~= nil and client.publish_in_flight, "the exposure is on the wire")
	extra_tests.refuse(client, "age_ineligible")

	-- A same-session, same-version readmission is exposed again, persisted
	-- while the withdrawn exposure's batch is still unsettled.
	extra_tests.admit(client)
	local readmitted = queued_events(client, "experiment_exposure")[1]
	assert_true(readmitted ~= nil, "the readmission is exposed again")
	assert_true(client:persist(), "persist() captured the readmission durably")
	held[1](nil, nil, { status = 202, response = '{"accepted":1}' })
	responder = nil
	local durable = false
	for _, env in ipairs(storage.load_spool(client.config) or {}) do
		durable = durable or env.event_id == readmitted.event_id
	end
	assert_true(durable, "the old batch's acknowledgment left the readmission's durable copy")

	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	local from = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	relaunch:update(0.016)
	relaunch:flush({ include_summaries = false })
	local _, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	local replayed = false
	for i = 1, #delivered do
		replayed = replayed or delivered[i].event_id == readmitted.event_id
	end
	assert_true(replayed, "the readmission's exposure is delivered after relaunch")
	assert_true(readmitted.event_id ~= withdrawn.event_id, "under an id the withdrawn exposure did not use")
	relaunch:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_readmission_kill_capture_keeps_fresh_id()
	local client, restore = extra_tests.age_client({ buffer_size = 3 })
	assert_true(client:session_start())
	extra_tests.admit(client)
	local withdrawn = queued_events(client, "experiment_exposure")[1]
	assert_true(withdrawn ~= nil, "the admission's exposure is queued")
	local held = {}
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:flush({ include_summaries = false })
	assert_true(held[1] ~= nil and client.publish_in_flight, "the exposure is on the wire")
	extra_tests.refuse(client, "age_ineligible")

	-- A full queue keeps the same-session readmission's exposure OWED, so
	-- the kill captures it durably at drop time.
	while client:track("filler-host-event") do end
	extra_tests.admit(client)
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "the readmission's exposure is owed")
	extra_tests.refuse(client, "kill_switch")
	held[1](nil, nil, { status = 202, response = '{"accepted":1}' })
	responder = nil
	local captured = {}
	for _, env in ipairs(storage.load_spool(client.config) or {}) do
		if env.event_name == "experiment_exposure" then
			captured[#captured + 1] = env.event_id
		end
	end
	assert_equal(#captured, 1, "the old batch's acknowledgment left the drop-time capture")
	assert_true(captured[1] ~= withdrawn.event_id, "the capture keeps the readmission's fresh ID")

	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	local from = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	relaunch:update(0.016)
	relaunch:flush({ include_summaries = false })
	local exposures, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures, 1, "exactly one exposure of the readmission is delivered")
	for i = 1, #delivered do
		if delivered[i].event_name == "experiment_exposure" then
			assert_equal(delivered[i].event_id, captured[1], "under the fresh id")
		end
	end
	assert_true(captured[1] ~= withdrawn.event_id, "not the withdrawn exposure's id")
	relaunch:shutdown()
	restore()
	storage.reset()
end


-- ── the fact-key history ─────────────────────────────────────────────────────
--
-- The server rotates the subject-fact key on every published version, and a
-- drop deletes the entry: facts built under an earlier entry's key (queued,
-- spooled, captured at a kill) must still be withdrawn by a later age
-- refusal. The consumer keeps, per experiment and subject, the retired keys
-- a live fact still carries — in memory and in the durable record's
-- `fact_key_history` section (shardpilot/shardpilot-go#138).

-- The republished version's key for the same subject (synthetic).
extra_tests.republished_fact_key = "sfk1_" .. string.rep("d", 64)

-- The subject is admitted to version 2 of exposure-banner: the server
-- republished the experiment and rotated the subject's fact key.
function extra_tests.admit_republished(client)
	local served = json.decode(extra_tests.served_age_golden())
	served.version, served.subject_fact_key = 2, extra_tests.republished_fact_key
	served.served_revision, served.served_kill_gate, served.served_at = 8, false, "1970-01-01T00:16:40Z"
	next_response_body = json.encode(served)
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	assert_true(result and result.ok and result.assigned and result.version == 2,
		"republished admission control")
	extra_tests.apply(client, "exposure-banner")
end

-- The age refusal of `version`, echoing `fact_key`, or no fact key at all
-- when `fact_key` is false.
function extra_tests.refuse_with(client, version, fact_key)
	local body = extra_tests.refusal_body("age_ineligible")
		:gsub('"version":1,', '"version":' .. version .. ',', 1)
	if fact_key then
		body = body:gsub(extra_tests.age_fact_key(), fact_key, 1)
	else
		body = body:gsub('"subject_fact_key":"[^"]*",', "", 1)
		assert_true(not body:find('"subject_fact_key"', 1, true), "the refusal names no fact key")
	end
	next_response_body = body
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_equal(result and result.reason, "age_ineligible", "authoritative refusal control")
end

-- The history's keys for `experiment_key`, sorted and joined ("" for none):
-- memory's, and the durable record's as the next launch reads it.
function extra_tests.memory_history(client, experiment_key)
	local keys = {}
	for key in pairs((client.experiments.fact_key_history or {})[experiment_key] or {}) do
		keys[#keys + 1] = key
	end
	table.sort(keys)
	return table.concat(keys, ",")
end

function extra_tests.disk_history(client, experiment_key)
	local record = storage.load_experiments(client.config)
	local history = record and record.fact_key_history or {}
	return table.concat(history[experiment_key] or {}, ",")
end

-- A joined key list with the scenes' two keys spelled A and B, for output.
function extra_tests.named_keys(text)
	return (text:gsub(extra_tests.age_fact_key(), "A"):gsub(extra_tests.republished_fact_key, "B"))
end

-- Exposures plus outcomes of `experiment_key` under `fact_key` delivered in
-- the events:batch requests after index `from`.
function extra_tests.delivered_count(from, experiment_key, fact_key)
	local exposures, outcomes = extra_tests.delivered_facts(from, experiment_key, fact_key)
	return exposures + outcomes
end

-- Flush everything deliverable (a host event first, as the control).
function extra_tests.deliver_all(client)
	assert_true(client:track("host-after-refusal"))
	local from = #requests
	client:update(0.016)
	assert_true(client:flush({ include_summaries = false }))
	client:update(0.016)
	client:flush({ include_summaries = false })
	local _, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	assert_true(extra_tests.has_event(delivered, "host-after-refusal"), "the host's event delivers")
	return from
end

function extra_tests.test_age_refusal_withdraws_republished_facts_in_process()
	local key_a, key_b = extra_tests.age_fact_key(), extra_tests.republished_fact_key
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	assert_true(client:persist())
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "version 1's facts are spooled under A")
	extra_tests.admit_republished(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 2))
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", key_b)
	assert_true(exposures == 1 and outcomes == 1, "version 2's facts are queued under B")

	extra_tests.refuse_with(client, 2, key_b)
	local from = extra_tests.deliver_all(client)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	local b = extra_tests.delivered_count(from, "exposure-banner", key_b)
	print(("fact-key history republish scene, same process: delivered by key: A=%d B=%d"):format(a, b))
	assert_equal(a, 0, "no fact under the republished-away key A is delivered")
	assert_equal(b, 0, "no fact under the echoed key B is delivered")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "no fact under A or B stays spooled")
	assert_equal(extra_tests.memory_history(client, "exposure-banner"), "",
		"the withdrawn facts' keys left the history")
	assert_equal(extra_tests.disk_history(client, "exposure-banner"), "", "durably")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_withdraws_republished_facts_after_relaunch()
	local key_a, key_b = extra_tests.age_fact_key(), extra_tests.republished_fact_key
	local first, restore = extra_tests.age_client()
	assert_true(first:session_start())
	extra_tests.admit(first)
	assert_true(extra_tests.outcome(first, "exposure-banner", "score", 1))
	assert_true(first:persist())
	storage.reset() -- SIMULATED PROCESS DEATH: version 1's facts are spooled under A

	-- The republish lands on a launch that RESTORED version 1's entry: only
	-- the durable record knew A when version 2 replaced it.
	local second = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_equal(second:experiment_variant("exposure-banner"), "control", "version 1's entry restored")
	assert_true(second:session_start())
	extra_tests.admit_republished(second)
	assert_true(extra_tests.outcome(second, "exposure-banner", "score", 2))
	second:persist()
	storage.reset() -- SIMULATED PROCESS DEATH: A's and B's facts are spooled

	local third = assert(sdk.new(config({ app_key = "exposure-app" })))
	local exposures, outcomes = extra_tests.chunk_facts(third, "exposure-banner", key_a)
	assert_true(exposures >= 1 and outcomes == 1, "the relaunch restored facts under A")
	exposures, outcomes = extra_tests.chunk_facts(third, "exposure-banner", key_b)
	assert_true(exposures == 1 and outcomes == 1, "and under B")
	extra_tests.refuse_with(third, 2, key_b)
	local from = extra_tests.deliver_all(third)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	local b = extra_tests.delivered_count(from, "exposure-banner", key_b)
	print(("fact-key history republish scene, after relaunch: delivered by key: A=%d B=%d"):format(a, b))
	assert_equal(a, 0, "no restored fact under A is delivered")
	assert_equal(b, 0, "no restored fact under B is delivered")
	assert_equal(extra_tests.disk_history(third, "exposure-banner"), "", "the withdrawn keys left the record")
	third:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_fact_key_history_prunes_after_the_last_fact()
	local key_a = extra_tests.age_fact_key()
	for _, fate in ipairs({ "delivered", "dropped", "purged" }) do
		local client, restore = extra_tests.age_client()
		assert_true(client:session_start())
		extra_tests.admit(client)
		assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
		assert_true(client:persist())
		extra_tests.admit_republished(client)
		assert_equal(extra_tests.memory_history(client, "exposure-banner"), key_a,
			fate .. ": the republish retired A while its facts are live")
		assert_equal(extra_tests.disk_history(client, "exposure-banner"), key_a,
			fate .. ": in the same durable write")
		local from = #requests
		if fate == "dropped" then
			-- A terminal rejection drops the batch, A's last facts with it.
			responder = extra_tests.batch_answer(400)
			assert_true(not client:flush({ include_summaries = false }), "the 400 drops the batch")
			responder = nil
			assert_nil(client.in_flight_batch, "nothing is retained")
		elseif fate == "purged" then
			-- A consent denial purges the queue and the spool; the next tick
			-- prunes.
			assert_true(client:set_consent(false))
			client:update(0.016)
		else
			assert_true(client:flush({ include_summaries = false }))
			assert_equal(extra_tests.delivered_count(from, "exposure-banner", key_a), 2,
				"A's last facts are delivered")
		end
		local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner", key_a)
		assert_equal(exposures + outcomes, 0, fate .. ": no fact under A is left")
		local memory = extra_tests.memory_history(client, "exposure-banner")
		local disk = extra_tests.disk_history(client, "exposure-banner")
		print(("fact-key history prune scene, last fact %s: memory=[%s] disk=[%s]"):format(
			fate, extra_tests.named_keys(memory), extra_tests.named_keys(disk)))
		assert_equal(memory, "", fate .. ": A left the history")
		assert_equal(disk, "", fate .. ": and the durable record")
		client:shutdown()
		restore()
		storage.reset()
	end
end

function extra_tests.test_fact_key_history_keeps_a_spooled_key_across_relaunch()
	local key_a = extra_tests.age_fact_key()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	responder = extra_tests.batch_answer(503)
	assert_true(not client:flush({ include_summaries = false }), "the 503 retains the batch")
	responder = nil
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "A's facts are spooled")
	extra_tests.admit_republished(client)
	assert_equal(extra_tests.memory_history(client, "exposure-banner"), key_a,
		"the republish keeps A while its facts are spooled")
	assert_equal(extra_tests.disk_history(client, "exposure-banner"), key_a,
		"the persisted record holds A")
	storage.reset() -- SIMULATED PROCESS DEATH

	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	exposures, outcomes = extra_tests.chunk_facts(relaunch, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "the relaunch restored A's facts")
	local memory = extra_tests.memory_history(relaunch, "exposure-banner")
	local disk = extra_tests.disk_history(relaunch, "exposure-banner")
	print(("fact-key history kept scene, after relaunch: memory=[%s] disk=[%s]"):format(
		extra_tests.named_keys(memory), extra_tests.named_keys(disk)))
	assert_equal(memory, key_a, "the relaunch keeps A while its restored facts are live")
	assert_equal(disk, key_a, "and the record keeps it past the load-time prune")
	local from = #requests
	assert_true(relaunch:flush({ include_summaries = false }))
	assert_equal(extra_tests.delivered_count(from, "exposure-banner", key_a), 2,
		"the restored facts under A are delivered")
	assert_equal(extra_tests.memory_history(relaunch, "exposure-banner"), "", "then A leaves the history")
	assert_equal(extra_tests.disk_history(relaunch, "exposure-banner"), "", "and the record")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- A record exactly as this SDK wrote it before the history section existed
-- (0.11.1): the table storage.save_experiments handed to sys.save for one
-- cached client-id assignment of the default config, transcribed from a run
-- of that code (the fake sys layer stores that table as the bytes). It has no
-- `fact_key_history` member.
function extra_tests.pre_history_record()
	return {
		entries = {
			["exp-checkout"] = {
				assignment_key = "asgn_" .. string.rep("a", 32),
				assignment_unit = "client_id",
				attributes = {
					[1] = {
						name = "age_band",
						value = "adult",
					},
				},
				fetched_at_ms = 1000400,
				subject_fact_key = "sfk1_" .. string.rep("b", 64),
				subject_key = "spcid_" .. string.rep("e", 32),
				variant_key = "treatment",
				variant_payload = {
					color = "blue",
					limit = 5,
				},
				version = 3,
				version_wire = "3",
				served_revision_wire = "7",
				served_kill_gate = false,
				served_at = "1970-01-01T00:16:40Z",
			},
		},
		scope = "workspace-test\31develop\31spcid_" .. string.rep("e", 32)
			.. "\31http://localhost:18081\31a7b5f8db",
	}
end

-- A fake store holding `record` as the default config's experiments file,
-- with the fixture's subject persisted and analytics consent granted.
function extra_tests.store_experiments_record(record)
	reset()
	local restore, stores = install_fake_sys_storage()
	storage.save(storage_scope, {
		consent_analytics = "granted",
		experiments_client_id = "spcid_" .. string.rep("e", 32),
	})
	assert_true(storage.save_experiments(storage_scope, { scope = "probe", entries = {} }))
	local path = nil
	for candidate in pairs(stores) do
		if fail_experiment_saves(candidate) then
			path = candidate
		end
	end
	stores[path] = record
	return restore, stores, path
end

function extra_tests.test_record_without_fact_key_history_loads()
	local restore, stores, path = extra_tests.store_experiments_record(extra_tests.pre_history_record())
	local client = assert(sdk.new(config()))
	assert_equal(client:experiment_variant("exp-checkout"), "treatment", "the old record serves as before")
	assert_equal(client:experiment_payload("exp-checkout").color, "blue", "with its payload")
	assert_equal(extra_tests.owed_count(client, "exp-checkout"), 0, "restoration does not apply the variant")
	local record = storage.load_experiments(client.config)
	local loaded = record and record.fact_key_history
	print(("fact-key history old-record scene: variant=%s history=%s"):format(
		tostring(client:experiment_variant("exp-checkout")),
		type(loaded) == "table" and (next(loaded) == nil and "empty" or "non-empty") or tostring(loaded)))
	assert_true(type(loaded) == "table" and next(loaded) == nil, "it loads with an empty history")
	assert_nil(next(client.experiments.fact_key_history), "memory's history is empty too")
	-- A rewrite that retires nothing keeps the old shape: no section an
	-- older release would have to drop.
	next_response_body = assignment_body()
	local result
	client:fetch_experiment_assignment_with_age_band("exp-checkout", "adult", nil,
		function(value) result = value end)
	assert_true(result and result.ok and result.assigned, "same-version revalidation control")
	assert_true(stores[path] ~= nil and stores[path].entries["exp-checkout"] ~= nil, "the record was rewritten")
	assert_nil(stores[path].fact_key_history, "an empty history writes no section")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_fact_key_history_parses_tolerantly()
	local key_c = "sfk1_" .. string.rep("c", 64)
	local record = extra_tests.pre_history_record()
	record.fact_key_history = {
		["exp-checkout"] = { key_c, "sfk1_short", 42, key_c, { key_c },
			"sfk1_" .. string.rep("C", 64) },
		[""] = { key_c },
		[7] = { key_c },
		["exp-string"] = key_c,
		["exp-garbled"] = { "not-a-fact-key" },
	}
	local restore = extra_tests.store_experiments_record(record)
	local loaded = storage.load_experiments(storage_scope)
	local names = {}
	for experiment_key, keys in pairs(loaded.fact_key_history) do
		names[#names + 1] = tostring(experiment_key) .. "=" .. table.concat(keys, ",")
	end
	assert_equal(table.concat(names, ";"), "exp-checkout=" .. key_c, "only well-formed keys survive, once")
	assert_true(loaded.entries["exp-checkout"] ~= nil, "the entries load beside it")
	local client = assert(sdk.new(config()))
	assert_equal(extra_tests.memory_history(client, "exp-checkout"), "",
		"a key no live fact carries is pruned at load")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment", "serving is unaffected")
	client:shutdown()
	restore()
	storage.reset()

	record = extra_tests.pre_history_record()
	record.fact_key_history = "garbled"
	restore = extra_tests.store_experiments_record(record)
	loaded = storage.load_experiments(storage_scope)
	assert_true(loaded ~= nil and next(loaded.fact_key_history) == nil, "a garbled section loads as empty")
	assert_true(loaded.entries["exp-checkout"] ~= nil, "without costing the entries")
	restore()
	storage.reset()
end

-- The kill switch drops the entry and captures its owed exposure into the
-- spool (a plain envelope: no subject, no scope); then the exposure leaves
-- the owed records — emitted into the queue once the retained outcome's
-- failed batch frees the room. From here on nothing but the fact-key
-- history remembers the subject's key.
function extra_tests.kill_and_emit_owed(client)
		extra_tests.admit(client)
	assert_true(client:flush({ include_summaries = false }))
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "an accepted outcome")
	assert_true(client:track_exposure("exposure-banner"))
	client.experiments:sweep_owed(true)
	extra_tests.refuse(client, "kill_switch")
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "the owed exposure survives the kill")
	assert_equal((extra_tests.disk_facts(client, "exposure-banner")), 1, "the kill captured it durably")
	responder = extra_tests.batch_answer(503)
	assert_true(not client:flush({ include_summaries = false }), "the outcome's batch is retained")
	responder = nil
	client:update(0.016)
	assert_nil(client.experiments.pending_exposure["exposure-banner"], "nothing is owed any more")
	local exposures = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_equal(exposures, 1, "the owed exposure is queued")
	local _, outcomes = extra_tests.count_facts(client.in_flight_batch, "exposure-banner")
	assert_equal(outcomes, 1, "the outcome is retained")
end

function extra_tests.test_age_refusal_after_kill_withdraws_captured_facts_in_process()
	local client, restore = extra_tests.age_client({ buffer_size = 1 })
	extra_tests.kill_and_emit_owed(client)
	extra_tests.refuse_with(client, 1, false)
	-- Read before anything settles: the withdrawal itself prunes.
	local memory = extra_tests.memory_history(client, "exposure-banner")
	local disk = extra_tests.disk_history(client, "exposure-banner")
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	local from = #requests
	responder = extra_tests.batch_answer(202)
	advance_seconds(60)
	client:flush({ include_summaries = false })
	client:update(0.016)
	client:flush({ include_summaries = false })
	responder = nil
	local delivered = extra_tests.delivered_count(from, "exposure-banner")
	print(("fact-key history kill-then-refusal scene, same process: delivered %d"):format(delivered))
	assert_equal(delivered, 0, "no captured, queued or retained fact is delivered")
	assert_equal(exposures + outcomes, 0, "the capture and the spooled outcome are withdrawn")
	assert_equal(memory, "", "the withdrawn key left the history")
	assert_equal(disk, "", "durably, although the drop had nothing left to write")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_after_kill_withdraws_captured_facts_after_relaunch()
	local key_a = extra_tests.age_fact_key()
	local client, restore = extra_tests.age_client({ buffer_size = 1 })
	extra_tests.kill_and_emit_owed(client)
	client:persist()
	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_nil(relaunch:experiment_variant("exposure-banner"), "the kill landed durably")
	local exposures, outcomes = extra_tests.chunk_facts(relaunch, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "the capture and the outcome replay from the spool")
	extra_tests.refuse_with(relaunch, 1, false)
	local from = extra_tests.deliver_all(relaunch)
	local delivered = extra_tests.delivered_count(from, "exposure-banner")
	print(("fact-key history kill-then-refusal scene, after relaunch: delivered %d"):format(delivered))
	assert_equal(delivered, 0, "no restored fact of the killed entry is delivered")
	assert_equal(extra_tests.disk_history(relaunch, "exposure-banner"), "", "the withdrawn key left the record")
	relaunch:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_fact_key_retired_when_its_entry_never_reached_disk()
	local key_a, key_b = extra_tests.age_fact_key(), extra_tests.republished_fact_key
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	-- Version 1's entry write fails: the disk never holds A.
	state.fail_save = fail_experiment_saves
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	client:persist()
	state.fail_save = nil
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "A's facts are spooled")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exposure-banner"] == nil, "the entry under A never reached disk")
	extra_tests.admit_republished(client)
	extra_tests.refuse_with(client, 2, key_b)
	local from = extra_tests.deliver_all(client)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	local b = extra_tests.delivered_count(from, "exposure-banner", key_b)
	print(("fact-key history scene, unwritten entry: delivered by key: A=%d B=%d"):format(a, b))
	assert_equal(a, 0, "the facts under the never-persisted key A are withdrawn")
	assert_equal(b, 0, "and those under B")
	client:shutdown()
	restore()
	storage.reset()
end

-- The entry under A never reached the disk; a kill switch then drops it, so
-- the drop finds nothing stored to delete. The key it retires must still
-- reach the record, or the relaunch has nothing to withdraw A's spooled
-- facts by.
function extra_tests.test_fact_key_retired_by_dropping_an_unwritten_entry_survives_relaunch()
	local key_a = extra_tests.age_fact_key()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	state.fail_save = fail_experiment_saves
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	client:persist()
	state.fail_save = nil
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "A's facts are spooled")
	local record = storage.load_experiments(client.config)
	assert_true(record == nil or record.entries["exposure-banner"] == nil, "the entry under A never reached disk")
	extra_tests.refuse(client, "kill_switch")
	local disk = extra_tests.disk_history(client, "exposure-banner")
	client:persist()
	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	exposures, outcomes = extra_tests.chunk_facts(relaunch, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "A's facts replay from the spool")
	extra_tests.refuse_with(relaunch, 1, false)
	local from = extra_tests.deliver_all(relaunch)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	print(("fact-key history scene, dropped unwritten entry, after relaunch: disk=[%s] delivered A=%d")
		:format(extra_tests.named_keys(disk), a))
	assert_equal(disk, key_a, "the drop that found nothing stored persists the key it retired")
	assert_equal(a, 0, "no restored fact under A is delivered")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- Version 1's entry is RESTORED from disk, and the republish's write then
-- finds no record to diff against (the read came back empty, as it does
-- after the size cap evicted the entry): only the key the restore seeded
-- can retire A.
function extra_tests.test_restored_key_retires_when_the_disk_no_longer_shows_it()
	local key_a, key_b = extra_tests.age_fact_key(), extra_tests.republished_fact_key
	local first, restore = extra_tests.age_client()
	assert_true(first:session_start())
	extra_tests.admit(first)
	assert_true(extra_tests.outcome(first, "exposure-banner", "score", 1))
	assert_true(first:persist())
	storage.reset() -- SIMULATED PROCESS DEATH: version 1's facts are spooled under A

	local second = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_equal(second:experiment_variant("exposure-banner"), "control", "version 1's entry restored")
	assert_true(second:session_start())
	-- The restored exposure drains into the pipeline; the batch fails, so
	-- A's facts stay live (retained or spooled) and nothing owed names A.
	responder = extra_tests.batch_answer(503)
	second:update(0.016)
	second:flush({ include_summaries = false })
	responder = nil
	assert_nil(second.experiments.pending_exposure["exposure-banner"], "the restored exposure left the owed records")
	local live = second:live_experiment_fact_keys("exposure-banner")
	assert_true(live[key_a] == true, "facts under A are live before the republish")
	local saved_load = sys.load
	sys.load = function(path)
		if path:sub(-#"-experiments") == "-experiments" then
			return nil
		end
		return saved_load(path)
	end
	extra_tests.admit_republished(second)
	sys.load = saved_load
	local disk = extra_tests.disk_history(second, "exposure-banner")
	extra_tests.refuse_with(second, 2, key_b)
	local from = extra_tests.deliver_all(second)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	print(("fact-key history scene, restored key the disk no longer shows: disk=[%s] delivered A=%d")
		:format(extra_tests.named_keys(disk), a))
	assert_equal(disk, key_a, "the republish retires the restored key A")
	assert_equal(a, 0, "no fact under the restored key A is delivered")
	second:shutdown()
	restore()
	storage.reset()
end

-- An oversized save evicts version 1's entry (oldest first), then the
-- oversized entry itself, and the process exits right after. The evicted
-- entry's key must reach the history that same save writes, or the
-- relaunch has nothing to withdraw A's spooled facts by.
function extra_tests.test_cap_evicted_entry_key_survives_relaunch()
	local key_a = extra_tests.age_fact_key()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	assert_true(client:persist())
	local blob = {}
	for i = 1, 26000 do
		blob[i] = i
	end
	next_response_body = assignment_body({
		app_key = "exposure-app",
		experiment_key = "exp-big",
		subject_fact_key = "sfk1_" .. string.rep("e", 64),
		variant_payload = { blob = blob },
	})
	local result
	client:fetch_experiment_assignment_with_age_band("exp-big", "adult", nil,
		function(value) result = value end)
	assert_true(result and result.ok and result.assigned, "the oversized assignment installs")
	local record = storage.load_experiments(client.config)
	assert_true(record ~= nil and record.entries["exposure-banner"] == nil, "the cap evicted the entry under A")
	local disk = extra_tests.disk_history(client, "exposure-banner")
	storage.reset() -- SIMULATED PROCESS DEATH right after the evicting save
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	local exposures, outcomes = extra_tests.chunk_facts(relaunch, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "A's facts replay from the spool")
	extra_tests.refuse_with(relaunch, 1, false)
	local from = extra_tests.deliver_all(relaunch)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	print(("fact-key history scene, cap-evicted entry, after relaunch: disk=[%s] delivered A=%d")
		:format(extra_tests.named_keys(disk), a))
	assert_equal(disk, key_a, "the evicting save retires A into the history")
	assert_equal(a, 0, "no restored fact under the evicted entry's key is delivered")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- ── a non-adult declaration the server has not confirmed (#125) ─────────────
--
-- The host declares an age other than adult for exposure-banner. While that
-- fetch is in flight the experiment is not served or recorded and the
-- revalidation leaves it alone; the server's answer, once applied, governs as
-- it always has. When the fetch ends without one (a 503, an auth latch, a
-- consent refusal), the declaration alone makes the subject ineligible: the
-- experiment stops serving and what the subject owes for it is withdrawn,
-- exactly as for an age_ineligible refusal, and fetches that left earlier
-- cannot bring it back. Plus the missing transport scenes: the forced-minor
-- floor with an adult declaration, and an adult answer or revalidation in
-- flight losing to a later refusal. Checks are collected so a run names every
-- broken part of a scene, not only the first.

extra_tests.unavailable_body = json.encode({ error = "unavailable" })

function extra_tests.checklist()
	local failures = {}
	local function check(ok, message)
		if not ok then
			failures[#failures + 1] = message
		end
	end
	local function verify(label)
		assert_equal(#failures, 0, label .. ": " .. table.concat(failures, "; "))
	end
	return check, verify
end

-- An adult assignment of exposure-banner applied and measured: its exposure
-- and an outcome accepted into the queue, both owed.
function extra_tests.applied_scene(overrides)
	local client, restore = extra_tests.age_client(overrides)
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "setup: an accepted outcome")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the exposure and the outcome are owed")
	return client, restore
end

-- The host declares under_threshold for exposure-banner and the fetch fails
-- with a 503.
function extra_tests.declare_unconfirmed(client)
	next_status = 503
	next_response_body = extra_tests.unavailable_body
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	return result
end

-- Every fact the subject still owes for the experiment: owed exposure
-- snapshots, and accepted facts in the queue, the retained batch, the loaded
-- spool chunks and the durable spool.
function extra_tests.owed_total(client, experiment_key)
	local total = extra_tests.owed_count(client, experiment_key)
	local lists = { client.queue.items, client.in_flight_batch or {}, storage.load_spool(client.config) or {} }
	for i = 1, #lists do
		local exposures, outcomes = extra_tests.count_facts(lists[i], experiment_key)
		total = total + exposures + outcomes
	end
	local exposures, outcomes = extra_tests.chunk_facts(client, experiment_key)
	return total + exposures + outcomes
end

function extra_tests.durable_entry(client, experiment_key)
	local record = storage.load_experiments(client.config)
	return record and record.entries[experiment_key] or nil
end

-- The exposure-banner assignment requests after the first `from` that
-- declared adult under either spelling.
function extra_tests.adult_declarations_after(from)
	local adult = {}
	local list = assignment_requests()
	for i = from + 1, #list do
		local sent = query_params(list[i].url)
		if sent.experiment_key == "exposure-banner"
			and (sent.age_band == "adult" or sent.custom_attribute_age_band == "adult") then
			adult[#adult + 1] = tostring(i)
		end
	end
	return adult
end

-- The rule's whole effect on exposure-banner: not served by either getter, no
-- exposure or outcome recorded, nothing owed, `withdrawn` accepted facts
-- counted dropped since `dropped` (each once; nil skips the count), no
-- durable assignment, and after the revalidation cadence and a flush no
-- assignment request after the first `from` declaring adult and no fact of
-- the experiment delivered.
function extra_tests.assert_declaration_withdrew(client, check, dropped, withdrawn, from)
	local key = "exposure-banner"
	check(client:experiment_variant(key) == nil,
		"stop serving: experiment_variant still serves " .. tostring(client:experiment_variant(key)))
	check(client:experiment_payload(key) == nil, "stop serving: experiment_payload still serves")
	if withdrawn then
		check(client.stats.dropped - dropped == withdrawn, "withdraw: " .. (client.stats.dropped - dropped)
			.. " withdrawn fact(s) counted dropped, want " .. withdrawn)
	end
	local queued = #client.queue.items
	local ok, err = client:track_exposure(key)
	check(not ok and err == "no_assignment",
		"stop serving: track_exposure answered " .. tostring(ok) .. "/" .. tostring(err) .. ", want no_assignment")
	ok, err = extra_tests.outcome(client, key, "score", 2)
	check(not ok and err == "no_assignment",
		"stop serving: a new outcome answered " .. tostring(ok) .. "/" .. tostring(err) .. ", want no_assignment")
	check(#client.queue.items == queued,
		"stop serving: " .. (#client.queue.items - queued) .. " fact(s) recorded after the declaration")
	local owed = extra_tests.owed_total(client, key)
	check(owed == 0, "withdraw: " .. owed .. " owed application(s) survive the non-adult declaration")
	check(extra_tests.durable_entry(client, key) == nil, "withdraw: the adult assignment is still in the durable record")
	local sent = #requests
	for _ = 1, 2 do
		advance_seconds(1000)
		client:update(0.016)
		client:flush({ include_summaries = false })
	end
	local adult = extra_tests.adult_declarations_after(from)
	check(#adult == 0, "no stale re-send: assignment request(s) " .. table.concat(adult, ",")
		.. " declared adult after the non-adult declaration")
	local exposures, outcomes = extra_tests.delivered_facts(sent, key)
	check(exposures + outcomes == 0, "withdraw: " .. (exposures + outcomes)
		.. " fact(s) of the experiment delivered after the declaration")
end

-- The scene itself: an adult assignment is applied and measured, then the
-- host declares a non-adult age and that fetch fails with a 503. The server
-- never confirms a refusal, yet nothing is served or owed, the revalidation
-- declares nothing adult, and nothing of the experiment is delivered. Every
-- spelling the request sends as non-adult is a declaration.
function extra_tests.test_age_unconfirmed_declaration_withdraws_experiment()
	local declarations = {
		{ "under_threshold", function(client, callback)
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, callback)
		end },
		{ "unknown", function(client, callback)
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "unknown", nil, callback)
		end },
		{ "a non-adult alias beside adult", function(client, callback)
			client:fetch_experiment_assignment("exposure-banner",
				{ age_band = "adult", custom_attribute_age_band = "under_threshold" }, callback)
		end },
		{ "an empty age_band", function(client, callback)
			client:fetch_experiment_assignment("exposure-banner", { age_band = "" }, callback)
		end },
	}
	local check_all, verify = extra_tests.checklist()
	for _, case in ipairs(declarations) do
		local function check(ok, message)
			check_all(ok, case[1] .. ": " .. message)
		end
		local client, restore = extra_tests.applied_scene()
		local dropped = client.stats.dropped
		next_status = 503
		next_response_body = extra_tests.unavailable_body
		local result
		case[2](client, function(value) result = value end)
		assert_equal(#assignment_requests(), 2, "setup: the admission and the failed declaration")
		check(result ~= nil and not result.ok and not result.assigned and not result.from_cache,
			"the declaration's fetch across a 503 must fail closed")
		extra_tests.assert_declaration_withdrew(client, check, dropped, 2, 2)
		client:shutdown()
		restore()
		storage.reset()
	end
	verify("unconfirmed declaration")
end

-- The same with the applications already sealed into a batch whose delivery
-- failed (retained and spooled), and after a relaunch loaded back as spool
-- chunks: they are withdrawn when the declaration's fetch fails, not
-- delivered when the ingest recovers.
function extra_tests.test_age_unconfirmed_declaration_withdraws_spooled_facts()
	local client, restore = extra_tests.applied_scene()
	responder = extra_tests.batch_answer(503)
	assert_true(not client:flush({ include_summaries = false }), "setup: the 503 retains the batch")
	responder = nil
	local exposures, outcomes = extra_tests.count_facts(client.in_flight_batch, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the retained batch holds the facts")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the failed batch spooled durably")
	local dropped = client.stats.dropped
	extra_tests.declare_unconfirmed(client)
	local check, verify = extra_tests.checklist()
	exposures, outcomes = extra_tests.count_facts(client.in_flight_batch, "exposure-banner")
	check(exposures + outcomes == 0, "withdraw: the retained batch keeps " .. (exposures + outcomes) .. " fact(s)")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	check(exposures + outcomes == 0, "withdraw: the durable spool keeps " .. (exposures + outcomes) .. " fact(s)")
	extra_tests.assert_declaration_withdrew(client, check, dropped, 2, #assignment_requests())
	client:shutdown()
	restore()
	storage.reset()

	local first
	first, restore = extra_tests.applied_scene()
	responder = extra_tests.batch_answer(503)
	assert_true(not first:flush({ include_summaries = false }), "setup: the 503 spools the batch")
	responder = nil
	storage.reset() -- SIMULATED PROCESS DEATH
	local second = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_equal(second:experiment_variant("exposure-banner"), "control", "setup: the adult assignment restored")
	exposures, outcomes = extra_tests.chunk_facts(second, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the loaded chunks carry the facts")
	dropped = second.stats.dropped
	extra_tests.declare_unconfirmed(second)
	local function after_relaunch(ok, message)
		check(ok, "after a relaunch: " .. message)
	end
	exposures, outcomes = extra_tests.chunk_facts(second, "exposure-banner")
	after_relaunch(exposures + outcomes == 0, "withdraw: the loaded chunks keep " .. (exposures + outcomes) .. " fact(s)")
	extra_tests.assert_declaration_withdrew(second, after_relaunch, dropped, 2, #assignment_requests())
	verify("spooled facts")
	second:shutdown()
	restore()
	storage.reset()
end

-- The declaration withdraws one experiment: another experiment the server
-- assigned under the adult declaration keeps serving and delivering.
function extra_tests.test_age_unconfirmed_declaration_spares_other_experiment()
	local client, restore = extra_tests.applied_scene()
	extra_tests.admit(client, "exposure-other")
	assert_true(extra_tests.outcome(client, "exposure-other", "score", 1), "setup: the other experiment's outcome")
	extra_tests.declare_unconfirmed(client)
	next_status = 200
	local check, verify = extra_tests.checklist()
	check(client:experiment_variant("exposure-banner") == nil, "the declared experiment still serves")
	check(client:experiment_variant("exposure-other") == "treatment", "the other experiment must keep serving, got "
		.. tostring(client:experiment_variant("exposure-other")))
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-other")
	check(exposures == 1 and outcomes == 1, "the other experiment's facts must stay owed")
	check(extra_tests.durable_entry(client, "exposure-other") ~= nil, "the other experiment must stay durable")
	local from = #requests
	client:update(0.016)
	client:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-other")
	check(exposures == 1 and outcomes == 1, "the other experiment delivered " .. (exposures + outcomes)
		.. " fact(s), want its exposure and outcome")
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	check(exposures + outcomes == 0, "the declared experiment delivered " .. (exposures + outcomes) .. " fact(s)")
	verify("other experiment")
	client:shutdown()
	restore()
	storage.reset()
end

-- Controls: an adult declaration, or a fetch declaring no age, is not a
-- withdrawal. Across a 503 the cached adult assignment keeps serving and what
-- is owed is delivered.
function extra_tests.test_age_adult_or_absent_declaration_across_failure_keeps_serving()
	local client, restore = extra_tests.applied_scene()
	local dropped = client.stats.dropped
	next_status = 503
	next_response_body = extra_tests.unavailable_body
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	local check, verify = extra_tests.checklist()
	check(result ~= nil and result.ok and result.assigned and result.from_cache and result.variant_key == "control",
		"an adult declaration across a 503 must serve the cached adult assignment")
	client:fetch_experiment_assignment("exposure-banner", nil, function() end)
	next_status = 200
	check(client:experiment_variant("exposure-banner") == "control", "the adult assignment must keep serving, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	check(exposures == 1 and outcomes == 1, "both owed facts must be kept")
	check(client.stats.dropped == dropped, "nothing must be counted dropped")
	check(extra_tests.durable_entry(client, "exposure-banner") ~= nil, "the adult assignment must stay durable")
	local from = #requests
	client:update(0.016)
	client:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	check(exposures == 1 and outcomes == 1, (exposures + outcomes) .. " fact(s) delivered, want the exposure and the outcome")
	verify("adult or absent declaration")
	client:shutdown()
	restore()
	storage.reset()
end

-- While the declaring fetch is in flight nothing is served or recorded, and
-- the owed applications (two accepted facts, and a renewal's exposure still
-- owed in memory) wait for the server: the background tick does not emit the
-- owed exposure. The answer governs. An age_ineligible answer withdraws
-- them, each accepted fact counted once; a kill_switch answer keeps them and
-- they are delivered, exactly as without the declaration.
function extra_tests.test_age_declaration_in_flight_stops_serving_until_answered()
	local check_all, verify = extra_tests.checklist()
	for _, reason in ipairs({ "age_ineligible", "kill_switch" }) do
		local function check(ok, message)
			check_all(ok, reason .. ": " .. message)
		end
		local client, restore = extra_tests.applied_scene()
		assert_true(client:session_start(), "setup: a new session")
		assert_equal(client:apply_experiment_variant("exposure-banner"), "control")
		assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "setup: the renewal's exposure is owed")
		local dropped = client.stats.dropped
		local held = {}
		responder = function(url, _, callback)
			if url:find("/runtime/experiments/assignment", 1, true) then
				held[#held + 1] = callback
				return true
			end
			return false
		end
		local answer
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
			function(value) answer = value end)
		responder = nil
		assert_equal(#held, 1, "setup: the declaration is in flight")
		check(client:experiment_variant("exposure-banner") == nil, "stop serving: "
			.. tostring(client:experiment_variant("exposure-banner")) .. " served while the declaration is in flight")
		check(client:experiment_payload("exposure-banner") == nil, "stop serving: a payload served while in flight")
		local queued = #client.queue.items
		local ok, err = client:track_exposure("exposure-banner")
		check(not ok and err == "no_assignment", "stop serving: track_exposure answered "
			.. tostring(ok) .. "/" .. tostring(err) .. " while in flight")
		ok, err = extra_tests.outcome(client, "exposure-banner", "score", 3)
		check(not ok and err == "no_assignment", "stop serving: an outcome answered "
			.. tostring(ok) .. "/" .. tostring(err) .. " while in flight")
		check(#client.queue.items == queued, "stop serving: " .. (#client.queue.items - queued)
			.. " fact(s) recorded while in flight")
		advance_seconds(1)
		client.experiments:tick(0.016)
		local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
		local owed = extra_tests.owed_count(client, "exposure-banner")
		check(exposures == 1 and outcomes == 1 and owed == 1, "the owed applications must wait for the answer, found "
			.. (exposures + outcomes) .. " accepted and " .. owed .. " owed")
		check(client.stats.dropped == dropped, "nothing may be withdrawn before the answer")
		held[1](nil, nil, { status = 200, response = extra_tests.refusal_body(reason) })
		check(answer ~= nil and answer.reason == reason, "the server's answer must settle")
		exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
		owed = extra_tests.owed_count(client, "exposure-banner")
		if reason == "age_ineligible" then
			check(exposures + outcomes + owed == 0 and client.stats.dropped - dropped == 2,
				"the age_ineligible answer must withdraw each application once: left "
				.. (exposures + outcomes + owed) .. ", counted " .. (client.stats.dropped - dropped))
		else
			check(exposures == 1 and outcomes == 1 and owed == 1 and client.stats.dropped == dropped,
				"the kill_switch answer governs: left " .. (exposures + outcomes + owed) .. ", counted "
				.. (client.stats.dropped - dropped) .. ", want all three kept and none counted")
			local from = #requests
			client:update(0.016)
			client:flush({ include_summaries = false })
			exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
			check(exposures == 2 and outcomes == 1, "after the kill_switch answer " .. exposures .. " exposure(s) and "
				.. outcomes .. " outcome(s) delivered, want both sessions' exposures and the outcome")
		end
		client:shutdown()
		restore()
		storage.reset()
	end
	verify("declaration in flight")
end

-- A shutdown abandons a declaring fetch still in flight: the declaration
-- ends unanswered before the final flush, so the shutdown completes, nothing
-- of the experiment is delivered or left on disk, the late answer is
-- discarded, and a relaunch does not serve the experiment.
function extra_tests.test_age_declaration_in_flight_at_shutdown_withdraws()
	local client, restore = extra_tests.applied_scene()
	assert_true(client:session_start(), "setup: a renewal owes the exposure again")
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	responder = nil
	assert_equal(#held, 1, "setup: the declaration is in flight")
	local check, verify = extra_tests.checklist()
	local from = #requests
	local ok, err = client:shutdown()
	check(ok == true, "the shutdown must complete, got " .. tostring(ok) .. "/" .. tostring(err))
	local exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	check(exposures + outcomes == 0, "the final flush delivered " .. (exposures + outcomes)
		.. " fact(s) of the declared experiment")
	exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	check(exposures + outcomes == 0, (exposures + outcomes) .. " fact(s) of the declared experiment left on disk")
	check(extra_tests.durable_entry(client, "exposure-banner") == nil,
		"the adult assignment is still in the durable record")
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	storage.reset() -- relaunch
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	check(relaunch:experiment_variant("exposure-banner") == nil, "the relaunch serves the declared experiment")
	from = #requests
	relaunch:update(0.016)
	relaunch:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	check(exposures + outcomes == 0, "the relaunch delivered " .. (exposures + outcomes)
		.. " fact(s) of the declared experiment")
	verify("shutdown in flight")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- While the declaring fetch is in flight the revalidation cadence does not
-- re-send the entry's remembered adult declaration.
function extra_tests.test_age_declaration_in_flight_is_not_revalidated()
	local client, restore = extra_tests.applied_scene()
	client:update(0) -- arms the cadence
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) and #held == 0 then
			held[1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	assert_equal(#held, 1, "setup: the declaration is in flight")
	local from = #assignment_requests()
	next_response_body = extra_tests.served_age_golden()
	advance_seconds(1000)
	client:update(0.016)
	responder = nil
	local sent = #assignment_requests() - from
	local adult = extra_tests.adult_declarations_after(from)
	held[1](nil, nil, { status = 200, response = extra_tests.age_golden("under_threshold") })
	local check, verify = extra_tests.checklist()
	check(sent == 0, "no stale re-send: the cadence sent " .. sent .. " request(s) while the declaration was in flight")
	check(#adult == 0, "no stale re-send: assignment request(s) " .. table.concat(adult, ",") .. " declared adult")
	verify("cadence while in flight")
	client:shutdown()
	restore()
	storage.reset()
end

-- An auth latch is not the server's answer to the declaration: the latch
-- retains the durable assignment for a later unlatch or relaunch, so the
-- declaration withdraws it, and neither a later unlatching fetch nor a
-- relaunch serves it again.
function extra_tests.test_age_declaration_answered_by_auth_latch_withdraws()
	local client, restore = extra_tests.applied_scene()
	local dropped = client.stats.dropped
	next_status = 401
	next_response_body = json.encode({ error = "unauthorized" })
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_equal(result and result.error, "unauthorized", "setup: the 401 answers the declaration")
	next_status = 200
	-- Another experiment's authorized answer unlatches the plane.
	extra_tests.admit(client, "exposure-other")
	assert_true(not client.experiments.auth_blocked, "setup: the plane unlatched")
	local check, verify = extra_tests.checklist()
	extra_tests.assert_declaration_withdrew(client, check, dropped, 2, 2)
	client:shutdown()
	storage.reset() -- relaunch
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	check(relaunch:experiment_variant("exposure-banner") == nil, "the relaunch serves the latched assignment again")
	check(relaunch:experiment_variant("exposure-other") == "treatment", "the relaunch keeps the other experiment")
	verify("auth latch")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- No stale re-send: a revalidation that left with the adult declaration
-- before the host declared under_threshold, and whose adult 200 arrives
-- after that declaration's fetch failed, installs nothing, persists nothing,
-- and leaves nothing for a later cycle to re-send as adult.
function extra_tests.test_age_adult_revalidation_in_flight_loses_to_unconfirmed_declaration()
	local client, restore = extra_tests.applied_scene()
	client.experiments:tick(0) -- arms the cadence
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) and #held == 0 then
			held[1] = callback
			return true
		end
		return false
	end
	advance_seconds(1000)
	client.experiments:tick(0.016)
	assert_equal(#held, 1, "setup: the adult revalidation is in flight")
	assert_equal(query_params(last_assignment_request().url).age_band, "adult", "setup: the revalidation declared adult")
	local dropped = client.stats.dropped
	extra_tests.declare_unconfirmed(client)
	responder = nil
	local from = #assignment_requests()
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	local check, verify = extra_tests.checklist()
	check(client:experiment_variant("exposure-banner") == nil, "no stale re-send: the in-flight adult revalidation reinstalled "
		.. tostring(client:experiment_variant("exposure-banner")))
	check(extra_tests.durable_entry(client, "exposure-banner") == nil,
		"no stale re-send: the in-flight adult revalidation persisted the assignment")
	extra_tests.assert_declaration_withdrew(client, check, dropped, 2, from)
	verify("revalidation in flight")
	client:shutdown()
	restore()
	storage.reset()
end

-- Two adult fetches left before the host declared under_threshold. One lands
-- while that declaration is still pending: its caller receives no variant.
-- The other lands after it, superseded by the first: its caller receives no
-- cache serve either. The declaration's fetch then fails with a 503, and the
-- experiment is withdrawn exactly as in the scene above.
function extra_tests.test_age_adult_answer_lands_while_declaration_pending()
	local client, restore = extra_tests.applied_scene()
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	local older, newer
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) older = value end)
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) newer = value end)
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	responder = nil
	assert_equal(#held, 3, "setup: two adult fetches and the declaration are in flight")
	local from = #assignment_requests()
	local dropped = client.stats.dropped
	local check, verify = extra_tests.checklist()
	held[2](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	check(newer ~= nil and not newer.ok and not newer.assigned, "the adult caller answered while the declaration "
		.. "is pending received " .. tostring(newer and newer.variant_key))
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	check(older ~= nil and not older.ok and not older.assigned, "the superseded adult caller received "
		.. tostring(older and older.variant_key))
	check(client:experiment_variant("exposure-banner") == nil, "stop serving: "
		.. tostring(client:experiment_variant("exposure-banner")) .. " served while the declaration is pending")
	held[3](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	extra_tests.assert_declaration_withdrew(client, check, dropped, 2, from)
	verify("adult answer while pending")
	client:shutdown()
	restore()
	storage.reset()
end

-- The declaring fetch's own cache serve: a client-id assignment installed
-- from an answer to an under_threshold request matches that request's
-- attributes, yet a later under_threshold fetch that fails hands its caller
-- no variant, and the experiment is withdrawn.
function extra_tests.test_age_declaration_own_cache_serve_is_withdrawn()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	next_response_body = extra_tests.served_age_golden()
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned and not result.from_cache,
		"setup: the stub assigned the under_threshold request")
	extra_tests.apply(client, "exposure-banner")
	client.experiments:tick(0.016)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "setup: an accepted outcome")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the exposure and the outcome are owed")
	local dropped = client.stats.dropped
	local answer = extra_tests.declare_unconfirmed(client)
	local check, verify = extra_tests.checklist()
	check(answer ~= nil and not answer.ok and not answer.assigned and not answer.from_cache,
		"the failed declaration handed its caller " .. tostring(answer and answer.variant_key)
		.. (answer and answer.from_cache and " from the cache" or ""))
	extra_tests.assert_declaration_withdrew(client, check, dropped, 2, #assignment_requests())
	verify("own cache serve")
	client:shutdown()
	restore()
	storage.reset()
end

-- A synthetic-subject assignment has no age gate: the server assigns it
-- whatever age is declared. A pending non-adult declaration does not hide
-- it or withhold another fetch's answer from its caller, and a declaration
-- whose fetch fails serves it from the cache and keeps it.
function extra_tests.test_age_declaration_leaves_synthetic_assignment()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	local synthetic = extra_tests.served_age_golden():gsub('"assignment_unit":"client_id"',
		'"assignment_unit":"synthetic_subject_key"', 1)
	assert_true(synthetic:find('"assignment_unit":"synthetic_subject_key"', 1, true) ~= nil,
		"setup: a synthetic-subject body")
	next_response_body = synthetic
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned, "setup: the synthetic assignment is assigned under under_threshold")
	client:update(0.016)
	local dropped = client.stats.dropped
	local queued = #client.queue.items
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) and #held == 0 then
			held[1] = callback
			return true
		end
		return false
	end
	local answer
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) answer = value end)
	assert_equal(#held, 1, "setup: the declaration is in flight")
	local check, verify = extra_tests.checklist()
	check(client:experiment_variant("exposure-banner") == "control",
		"the synthetic assignment must keep serving while the declaration is in flight, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	responder = nil
	held[1](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	check(answer ~= nil and answer.ok and answer.assigned and answer.from_cache and answer.variant_key == "control",
		"the failed declaration must serve the synthetic assignment from the cache, got "
		.. tostring(answer and answer.variant_key) .. "/" .. tostring(answer and answer.error))
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must keep serving, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	check(extra_tests.durable_entry(client, "exposure-banner") ~= nil, "the synthetic assignment left the durable record")
	check(client.stats.dropped == dropped and #client.queue.items >= queued,
		"nothing of the synthetic assignment may be withdrawn")
	-- Another fetch's answer landing while a declaration is pending: a
	-- fetch declaring no age still receives the synthetic assignment.
	held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) and #held == 0 then
			held[1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	local undeclared
	client:fetch_experiment_assignment("exposure-banner", nil, function(value) undeclared = value end)
	responder = nil
	check(undeclared ~= nil and undeclared.assigned and undeclared.variant_key == "control",
		"a fetch declaring no age must hand back the synthetic assignment, got "
		.. tostring(undeclared and undeclared.variant_key) .. "/" .. tostring(undeclared and undeclared.error))
	held[1](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must still serve, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	check(client.stats.dropped == dropped, "nothing of the synthetic assignment may be withdrawn")
	verify("synthetic assignment")
	client:shutdown()
	restore()
	storage.reset()
end

-- A grammar re-mint retry is a revalidation too: an adult revalidation in
-- flight when the host declares under_threshold is answered with the
-- subject-grammar 400, and its re-mint retry does not re-send the adult
-- declaration while the declaration is pending. When the declaration's
-- fetch fails, nothing serves the experiment and nothing brings it back.
function extra_tests.test_age_declaration_blocks_stale_grammar_retry()
	local client, restore = extra_tests.applied_scene()
	client:update(0) -- arms the cadence
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	advance_seconds(1000)
	client:update(0.016)
	assert_equal(#held, 1, "setup: the adult revalidation is in flight")
	assert_equal(query_params(last_assignment_request().url).age_band, "adult", "setup: the revalidation declared adult")
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	assert_equal(#held, 2, "setup: the declaration is in flight")
	local from = #assignment_requests()
	held[1](nil, nil, { status = 400, response = json.encode({
		error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
	}) })
	assert_true(client.experiments.reminted, "setup: the grammar reject re-minted the subject")
	local check, verify = extra_tests.checklist()
	local adult = extra_tests.adult_declarations_after(from)
	check(#adult == 0, "no stale re-send: the re-mint retry sent request(s) " .. table.concat(adult, ",")
		.. " declaring adult while the declaration was pending")
	held[2](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	for i = 3, #held do
		held[i](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	end
	responder = nil
	check(client:experiment_variant("exposure-banner") == nil, "stop serving: "
		.. tostring(client:experiment_variant("exposure-banner")) .. " served after the declaration failed")
	local ok, err = extra_tests.outcome(client, "exposure-banner", "score", 2)
	check(not ok and err == "no_assignment", "a new outcome answered " .. tostring(ok) .. "/" .. tostring(err))
	next_response_body = extra_tests.served_age_golden()
	for _ = 1, 2 do
		advance_seconds(1000)
		client:update(0.016)
	end
	adult = extra_tests.adult_declarations_after(from)
	check(#adult == 0, "no stale re-send: assignment request(s) " .. table.concat(adult, ",")
		.. " declared adult after the non-adult declaration")
	check(client:experiment_variant("exposure-banner") == nil, "the experiment is served again: "
		.. tostring(client:experiment_variant("exposure-banner")))
	-- The re-mint's tombstone of the retired subject's record lands on the
	-- ticks above.
	check(extra_tests.durable_entry(client, "exposure-banner") == nil, "the adult assignment is in the durable record")
	client:shutdown()
	storage.reset() -- relaunch
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	check(relaunch:experiment_variant("exposure-banner") == nil, "the relaunch serves the experiment")
	verify("grammar retry while pending")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- The golden adult body as a synthetic-subject assignment; `fact_key` false
-- drops its subject-fact key (the usual synthetic shape), `version` replaces
-- its experiment version.
function extra_tests.synthetic_body(fact_key, version)
	local body = json.decode(extra_tests.served_age_golden())
	body.boundary.assignment_unit = "synthetic_subject_key"
	if fact_key == false then body.subject_fact_key = nil end
	if version then body.version = version end
	return json.encode(body)
end

-- A synthetic-subject assignment kept by an unanswered declaration does not
-- lower the fence: an adult fetch dispatched before the declaration and
-- answered with a client-id assignment after it ended installs nothing.
function extra_tests.test_age_unanswered_declaration_keeping_synthetic_still_fences()
	local client, restore = extra_tests.age_client()
	next_response_body = extra_tests.synthetic_body()
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned, "setup: the synthetic assignment is assigned")
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	responder = nil
	assert_equal(#held, 2, "setup: the adult fetch and the declaration are in flight")
	held[2](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden()
		:gsub('"variant_key":"control"', '"variant_key":"client-id-variant"', 1) })
	local check, verify = extra_tests.checklist()
	check(client:experiment_variant("exposure-banner") ~= "client-id-variant",
		"the adult fetch dispatched before the unanswered declaration installed its client-id assignment")
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must keep serving, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	verify("synthetic fence")
	client:shutdown()
	restore()
	storage.reset()
end

-- An experiment now served as a synthetic-subject assignment still owes the
-- client-id applications made before it (an exposure still owed in memory,
-- an outcome accepted): the synthetic assignment records no outcome for
-- them while the declaration is pending, and an unanswered declaration
-- withdraws them while it keeps the synthetic assignment.
function extra_tests.test_age_unanswered_declaration_withdraws_client_id_beneath_synthetic()
	local client, restore = extra_tests.age_client({ buffer_size = 1 })
	assert_true(client:track("filler-host-event"))
	extra_tests.admit(client)
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "setup: the client-id exposure is owed")
	assert_true(client:flush({ include_summaries = false }))
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "setup: an accepted client-id outcome")
	-- A republished version, so its application is not the owed client-id one.
	next_response_body = extra_tests.synthetic_body(false, 2)
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned, "setup: the synthetic assignment installs")
	local client_id_owed = 0
	for _, snapshot in ipairs(client.experiments.pending_exposure["exposure-banner"] or {}) do
		if snapshot.entry.assignment_unit == "client_id" then
			client_id_owed = client_id_owed + 1
		end
	end
	assert_equal(client_id_owed, 1, "setup: the client-id exposure is still owed beneath the synthetic assignment")
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	responder = nil
	assert_equal(#held, 1, "setup: the declaration is in flight")
	local check, verify = extra_tests.checklist()
	local ok, err = extra_tests.outcome(client, "exposure-banner", "score", 3)
	check(not ok, "an outcome was recorded while the declaration was pending (" .. tostring(err) .. ")")
	held[1](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	local fact_key = extra_tests.age_fact_key()
	local owed = 0
	for _, snapshot in ipairs(client.experiments.pending_exposure["exposure-banner"] or {}) do
		if snapshot.entry.assignment_unit ~= "synthetic_subject_key" then
			owed = owed + 1
		end
	end
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
	owed = owed + exposures + outcomes
	check(owed == 0, "withdraw: " .. owed .. " owed client-id application(s) survive beneath the synthetic assignment")
	local own = 0
	for _, snapshot in ipairs(client.experiments.pending_exposure["exposure-banner"] or {}) do
		if snapshot.entry.assignment_unit == "synthetic_subject_key" then
			own = own + 1
		end
	end
	check(own == 0, "fetching the synthetic assignment must not record an application")
	local from = #requests
	for _ = 1, 2 do
		client:update(0.016)
		client:flush({ include_summaries = false })
	end
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	check(exposures + outcomes == 0, "withdraw: " .. (exposures + outcomes)
		.. " client-id fact(s) delivered after the unanswered declaration")
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must keep serving, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	check(extra_tests.durable_entry(client, "exposure-banner") ~= nil, "the synthetic assignment left the durable record")
	verify("client-id beneath synthetic")
	client:shutdown()
	restore()
	storage.reset()
end

-- An unanswered declaration that keeps a synthetic-subject assignment
-- withdraws the client-id facts already queued beneath it even when no owed
-- snapshot carries their key any more: the fact-key history does.
function extra_tests.test_age_unanswered_declaration_keeping_synthetic_withdraws_queued_client_id_facts()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "setup: an accepted client-id outcome")
	local fact_key = extra_tests.age_fact_key()
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
	assert_true(exposures == 1 and outcomes == 1, "setup: the client-id exposure and outcome are queued, got "
		.. exposures .. "/" .. outcomes)
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 0, "setup: no owed snapshot carries the client-id key")
	-- A republished version, so the synthetic assignment is not the client-id one.
	next_response_body = extra_tests.synthetic_body(false, 2)
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned, "setup: the synthetic assignment installs")
	extra_tests.declare_unconfirmed(client)
	local check, verify = extra_tests.checklist()
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must keep serving, got "
		.. tostring(client:experiment_variant("exposure-banner")))
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
	check(exposures + outcomes == 0, "withdraw: " .. (exposures + outcomes)
		.. " queued client-id fact(s) survive beneath the synthetic assignment")
	local from = #requests
	client:flush({ include_summaries = false })
	exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	check(exposures + outcomes == 0, "withdraw: " .. (exposures + outcomes)
		.. " client-id fact(s) delivered after the unanswered declaration")
	verify("queued client-id facts beneath synthetic")
	client:shutdown()
	restore()
	storage.reset()
end

-- An unanswered declaration that keeps a synthetic-subject assignment still
-- retires the withdrawn client-id application's exposure slot: a later adult
-- re-admission to the same client-id version is a new application, exposed
-- with a fresh id.
function extra_tests.test_age_unanswered_declaration_keeping_synthetic_reopens_client_id_exposure()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	local withdrawn = queued_events(client, "experiment_exposure")[1]
	assert_true(withdrawn ~= nil, "setup: the client-id application's exposure is queued")
	-- A republished version, so the synthetic assignment is not the client-id one.
	next_response_body = extra_tests.synthetic_body(false, 2)
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned, "setup: the synthetic assignment installs")
	extra_tests.declare_unconfirmed(client)
	assert_equal(client:experiment_variant("exposure-banner"), "control", "setup: the synthetic assignment is kept")
	next_status = 200
	next_response_body = extra_tests.served_age_golden()
	result = nil
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	extra_tests.apply(client, "exposure-banner")
	local check, verify = extra_tests.checklist()
	check(result ~= nil and result.assigned and not result.from_cache, "the adult re-admission must install")
	local fresh = 0
	for _, exposure in ipairs(queued_events(client, "experiment_exposure")) do
		if exposure.event_id ~= withdrawn.event_id then
			fresh = fresh + 1
		end
	end
	check(fresh == 1, "the re-admission beneath a kept synthetic assignment must be exposed once with a fresh id: "
		.. fresh .. " fresh exposure(s) queued (withdrawn " .. tostring(withdrawn.event_id) .. ")")
	verify("re-admission beneath a kept synthetic")
	client:shutdown()
	restore()
	storage.reset()
end

-- A synthetic-subject assignment can carry a server fact key. While a
-- non-adult declaration of the experiment is pending, it keeps serving but
-- records no outcome under that key; once the declaration's fetch fails it
-- is kept, and records again.
function extra_tests.test_age_declaration_pending_refuses_synthetic_keyed_outcome()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	next_response_body = extra_tests.synthetic_body()
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	assert_true(result ~= nil and result.assigned, "setup: the synthetic assignment is assigned")
	assert_equal(client.experiments.entries["exposure-banner"].subject_fact_key, extra_tests.age_fact_key(),
		"setup: the synthetic entry carries the server fact key")
	extra_tests.apply(client, "exposure-banner")
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	responder = nil
	assert_equal(#held, 1, "setup: the declaration is in flight")
	local check, verify = extra_tests.checklist()
	local queued = #client.queue.items
	local ok, err = extra_tests.outcome(client, "exposure-banner", "score", 3)
	check(not ok and err == "no_assignment", "an outcome was recorded under the synthetic fact key while the "
		.. "declaration was pending (" .. tostring(ok) .. "/" .. tostring(err) .. ")")
	check(#client.queue.items == queued, (#client.queue.items - queued) .. " fact(s) recorded while pending")
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must keep serving")
	held[1](nil, nil, { status = 503, response = extra_tests.unavailable_body })
	check(client:experiment_variant("exposure-banner") == "control", "the synthetic assignment must be kept")
	ok = extra_tests.outcome(client, "exposure-banner", "score", 4)
	check(ok == true, "the kept synthetic assignment must record outcomes again")
	verify("synthetic keyed outcome")
	client:shutdown()
	restore()
	storage.reset()
end

-- A declaring host fetch's grammar re-mint retry answers the pending
-- declaration: an assignment it installs is the server's answer and keeps
-- serving once the declaration ends.
function extra_tests.test_age_declaration_answered_by_its_grammar_retry()
	local client, restore = extra_tests.age_client()
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = json.encode({
				error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
			}) })
		else
			callback(nil, nil, { status = 200, response = extra_tests.served_age_golden() })
		end
		return true
	end
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	responder = nil
	assert_equal(answers, 2, "setup: the grammar reject re-minted and retried")
	local check, verify = extra_tests.checklist()
	check(result ~= nil and result.assigned and not result.from_cache, "the retry's answer must reach the caller, got "
		.. tostring(result and result.error))
	check(client:experiment_variant("exposure-banner") == "control", "the retry's answer was withdrawn as unanswered: "
		.. tostring(client:experiment_variant("exposure-banner")))
	verify("grammar retry answer")
	client:shutdown()
	restore()
	storage.reset()
end

-- A later adult declaration decides afresh: it is sent as a new fetch, and
-- the re-admission is a new application with a fresh exposure id, delivered.
function extra_tests.test_age_adult_declaration_after_unconfirmed_one_is_new_application()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	local withdrawn = queued_events(client, "experiment_exposure")[1]
	assert_true(withdrawn ~= nil, "setup: the first application's exposure is queued")
	extra_tests.declare_unconfirmed(client)
	next_status = 200
	next_response_body = extra_tests.served_age_golden()
	local before = #assignment_requests()
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	extra_tests.apply(client, "exposure-banner")
	local check, verify = extra_tests.checklist()
	check(result ~= nil and result.assigned and not result.from_cache,
		"the adult re-declaration must be decided by a new fetch")
	check(#assignment_requests() == before + 1, "the adult re-declaration must be sent")
	local exposures = queued_events(client, "experiment_exposure")
	check(#exposures == 1 and exposures[1].event_id ~= withdrawn.event_id,
		"the re-admission must be one new application with a fresh id: " .. #exposures
		.. " exposure(s) queued, first id " .. tostring(exposures[1] and exposures[1].event_id)
		.. " (withdrawn " .. tostring(withdrawn.event_id) .. ")")
	local from = #requests
	client:flush({ include_summaries = false })
	local _, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	local ids = {}
	for i = 1, #delivered do
		if delivered[i].event_name == "experiment_exposure" then
			ids[#ids + 1] = delivered[i].event_id
		end
	end
	check(#ids == 1 and ids[1] ~= withdrawn.event_id, "the re-admission's exposure alone must be delivered, got "
		.. table.concat(ids, ","))
	verify("re-admission")
	client:shutdown()
	restore()
	storage.reset()
end

-- A later adult declaration fences the experiment's older fetches. The host
-- declares under_threshold for exposure-banner and, while that fetch is in
-- flight, declares adult. The older fetch's age_ineligible refusal landing
-- first withdraws nothing; the adult fetch's answer decides. Controls: the
-- adult fetch's own age_ineligible refusal withdraws, and so does a non-adult
-- refusal with no later adult call.
function extra_tests.later_adult_scene(with_adult_call)
	local client, restore = extra_tests.applied_scene()
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback
			return true
		end
		return false
	end
	local answers = {}
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) answers.older = value end)
	if with_adult_call then
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
			function(value) answers.adult = value end)
	end
	responder = nil
	assert_equal(#held, with_adult_call and 2 or 1, "setup: the fetches are in flight")
	assert_equal(extra_tests.owed_total(client, "exposure-banner"), 2, "setup: the exposure and the outcome are owed")
	return client, restore, held, answers
end

function extra_tests.test_age_later_adult_declaration_fences_older_non_adult_answer()
	local client, restore, held, answers = extra_tests.later_adult_scene(true)
	local check, verify = extra_tests.checklist()
	held[1](nil, nil, { status = 200, response = extra_tests.age_golden("under_threshold") })
	local owed = extra_tests.owed_total(client, "exposure-banner")
	check(owed == 2, "the older non-adult answer withdrew " .. (2 - owed)
		.. " of the two owed facts after the adult call")
	check(extra_tests.durable_entry(client, "exposure-banner") ~= nil,
		"the older non-adult answer dropped the durable assignment after the adult call")
	held[2](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	check(answers.adult ~= nil and answers.adult.ok and answers.adult.assigned,
		"the adult answer must decide, got " .. tostring(answers.adult and answers.adult.error))
	check(client:experiment_variant("exposure-banner") ~= nil, "the adult answer must serve the assignment")
	owed = extra_tests.owed_total(client, "exposure-banner")
	check(owed == 2, "after the adult answer " .. owed .. " of the two owed facts remain")
	verify("a later adult declaration fences the older non-adult answer")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_adult_fetchs_own_refusal_still_withdraws()
	local client, restore, held = extra_tests.later_adult_scene(true)
	held[2](nil, nil, { status = 200, response = extra_tests.age_golden("under_threshold") })
	assert_equal(extra_tests.owed_total(client, "exposure-banner"), 0,
		"the adult fetch's own age_ineligible refusal withdraws what the subject owes")
	assert_nil(client:experiment_variant("exposure-banner"), "and nothing is served")
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	assert_nil(client:experiment_variant("exposure-banner"), "the older answer installs nothing afterwards")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_non_adult_refusal_without_later_adult_call_withdraws()
	local client, restore, held = extra_tests.later_adult_scene(false)
	held[1](nil, nil, { status = 200, response = extra_tests.age_golden("under_threshold") })
	assert_equal(extra_tests.owed_total(client, "exposure-banner"), 0,
		"a non-adult refusal with no later adult call withdraws what the subject owes")
	assert_nil(client:experiment_variant("exposure-banner"), "and nothing is served")
	client:shutdown()
	restore()
	storage.reset()
end

-- A declaration made while consent refuses is not held for a re-grant: its
-- fetch ends before the wire, unconfirmed, and the re-grant serves nothing.
function extra_tests.test_age_declaration_under_refused_consent_withdraws()
	local client, restore = extra_tests.applied_scene()
	assert_true(client:set_consent(false))
	local ok, err = client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function() end)
	assert_true(ok == false and err == "consent_denied", "setup: the declaration is refused before the wire")
	assert_true(client:set_consent(true))
	local check, verify = extra_tests.checklist()
	check(client.experiments.applications["exposure-banner"] == nil, "withdraw: the re-grant re-arms the exposure")
	extra_tests.assert_declaration_withdrew(client, check, nil, nil, 1)
	verify("refused consent")
	client:shutdown()
	restore()
	storage.reset()
end

-- The forced-minor floor stays closed for an adult declaration: cold (no
-- traffic, no subject minted) and with a cached, applied assignment (nothing
-- served, applied or recorded, no request).
function extra_tests.test_age_forced_minor_floor_closed_for_adult_declaration()
	local client, restore = extra_tests.age_client()
	assert_nil(client.experiments:current_subject_id(), "setup: no subject yet")
	assert_true(client:set_consent("denied_forced_minor"))
	local result
	local ok, err = client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) result = value end)
	assert_true(ok == false and err == "consent_denied" and result and result.error == "consent_denied",
		"cold: an adult declaration under the forced-minor floor must be refused")
	advance_seconds(1000)
	client:update(0.016)
	assert_equal(#assignment_requests(), 0, "cold: forced minor with an adult declaration sent requests")
	assert_nil(client.experiments:current_subject_id(), "cold: forced minor with an adult declaration minted a subject")
	client:shutdown()
	restore()
	storage.reset()

	client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(client:set_consent("denied_forced_minor"))
	ok, err = client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
	assert_true(ok == false and err == "consent_denied", "cached: the adult declaration must be refused")
	assert_nil(client:experiment_variant("exposure-banner"), "cached: the forced-minor floor served")
	ok, err = client:track_exposure("exposure-banner")
	assert_true(ok == false and err == "consent_denied", "cached: the forced-minor floor applied")
	ok, err = extra_tests.outcome(client, "exposure-banner", "score", 1)
	assert_true(ok == false and err == "consent_denied", "cached: the forced-minor floor recorded an outcome")
	local from = #requests
	advance_seconds(1000)
	client:update(0.016)
	client:flush({ include_summaries = false })
	assert_equal(#assignment_requests(), 1, "cached: forced-minor assignment traffic")
	local exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "cached: forced-minor facts delivered")
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "cached: forced-minor facts queued")
	client:shutdown()
	restore()
	storage.reset()
end

-- An adult 200 in flight when a later refusal settles installs nothing,
-- hands its caller no variant, and persists nothing: the per-key fence with a
-- refusal, not two assignments.
function extra_tests.test_age_adult_answer_in_flight_loses_to_later_refusal()
	local client, restore = extra_tests.age_client()
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) and #held == 0 then
			held[1] = callback
			return true
		end
		return false
	end
	local late
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
		function(value) late = value end)
	assert_equal(#held, 1, "setup: the adult fetch is in flight")
	next_response_body = extra_tests.age_golden("under_threshold")
	local refused
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) refused = value end)
	responder = nil
	assert_equal(refused and refused.reason, "age_ineligible", "setup: the refusal lands")
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	assert_true(late ~= nil and not late.assigned, "the superseded adult caller received a variant")
	assert_nil(client:experiment_variant("exposure-banner"), "the late adult response reinstalled the assignment")
	assert_nil(extra_tests.durable_entry(client, "exposure-banner"), "the late adult response persisted the assignment")
	client:shutdown()
	storage.reset() -- relaunch
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_nil(relaunch:experiment_variant("exposure-banner"), "the late adult response restored at relaunch")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- A revalidation in flight (declaring adult) when a later refusal settles
-- installs nothing and persists nothing.
function extra_tests.test_age_revalidation_in_flight_loses_to_later_refusal()
	local client, restore = extra_tests.age_client()
	extra_tests.admit(client)
	client:update(0) -- arms the cadence
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) and #held == 0 then
			held[1] = callback
			return true
		end
		return false
	end
	advance_seconds(1000)
	client:update(0.016)
	assert_equal(#held, 1, "setup: the revalidation is in flight")
	assert_equal(query_params(last_assignment_request().url).age_band, "adult", "setup: the revalidation declared adult")
	next_response_body = extra_tests.age_golden("under_threshold")
	local refused
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) refused = value end)
	responder = nil
	assert_equal(refused and refused.reason, "age_ineligible", "setup: the refusal lands")
	held[1](nil, nil, { status = 200, response = extra_tests.served_age_golden() })
	assert_nil(client:experiment_variant("exposure-banner"), "the in-flight revalidation reinstalled the assignment")
	assert_nil(extra_tests.durable_entry(client, "exposure-banner"), "the in-flight revalidation persisted the assignment")
	client:shutdown()
	storage.reset() -- relaunch
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_nil(relaunch:experiment_variant("exposure-banner"), "the in-flight revalidation restored at relaunch")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- ── the durable age-withdrawal debt (#127) ──
--
-- A storage fault followed by an exit: an age withdrawal whose spool rewrite
-- fails, a fact-key retirement whose history-only save fails, and an
-- unconfirmed declaration's end after an auth latch cleared an entry whose
-- own write had failed.

-- A predicate for state.fail_save that fails only the spool writes.
function extra_tests.fail_spool_saves(path)
	return path:sub(-#"-spool") == "-spool"
end

-- The durable withdrawal debts on the fake disk that still name an event.
function extra_tests.armed_debts(stores)
	local armed = 0
	for path, record in pairs(stores) do
		if path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn"
			and type(record) == "table" and type(record.events) == "table"
			and #record.events > 0 then
			armed = armed + 1
		end
	end
	return armed
end

-- The spooled scene on fake storage whose failures the scene controls: the
-- subject is admitted, an outcome is accepted, and a failed batch spools the
-- exposure and the outcome.
function extra_tests.spooled_debt_scene()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1), "setup: an accepted outcome")
	responder = extra_tests.batch_answer(503)
	assert_true(not client:flush({ include_summaries = false }), "setup: the 503 spools the batch")
	responder = nil
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the exposure and the outcome are spooled")
	return client, restore, stores, state
end

-- The refusal lands while the spool store fails, and the rewrite that would
-- remove the refused facts fails with it.
function extra_tests.refuse_through_failing_spool(client, state)
	state.fail_save = extra_tests.fail_spool_saves
	extra_tests.refuse(client, "age_ineligible")
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the failed rewrite left the facts on disk")
end

-- The app exits with the rewrite still owed, and relaunches with storage
-- healthy again.
function extra_tests.relaunch_after(state, overrides)
	storage.reset() -- SIMULATED PROCESS DEATH
	state.fail_save = nil
	local settings = { app_key = "exposure-app" }
	for key, value in pairs(overrides or {}) do
		settings[key] = value
	end
	return assert(sdk.new(config(settings)))
end

-- The refused facts reach neither the wire nor the disk after the relaunch,
-- with experiments enabled or disabled on it.
function extra_tests.assert_refusal_debt_honoured(overrides, label)
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	local armed = extra_tests.armed_debts(stores)
	local relaunch = extra_tests.relaunch_after(state, overrides)
	local from = extra_tests.deliver_all(relaunch)
	local delivered = extra_tests.delivered_count(from, "exposure-banner")
	local exposures, outcomes = extra_tests.disk_facts(relaunch, "exposure-banner")
	local observed = ("debt=%d delivered=%d on disk=%d debt after=%d"):format(
		armed, delivered, exposures + outcomes, extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, %s: %s"):format(label, observed))
	assert_equal(observed, "debt=1 delivered=0 on disk=0 debt after=0",
		"the refused facts replay after a failed rewrite and an exit (" .. label .. ")")
	relaunch:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_age_refusal_through_failed_spool_rewrite_and_exit()
	extra_tests.assert_refusal_debt_honoured(nil, "experiments enabled")
end

function extra_tests.test_age_refusal_debt_honoured_with_experiments_disabled()
	extra_tests.assert_refusal_debt_honoured({ experiments_enabled = false }, "experiments disabled")
end

-- The debt is spent when a later spool write lands in the same process: the
-- file it guarded no longer holds the refused facts.
function extra_tests.test_age_refusal_debt_spent_by_a_later_spool_write()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	local armed = extra_tests.armed_debts(stores)
	state.fail_save = nil
	-- The flush cadence retries the owed rewrite first.
	responder = extra_tests.batch_answer(202)
	client:flush({ include_summaries = false })
	responder = nil
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	local observed = ("debt=%d on disk=%d debt after the write=%d"):format(
		armed, exposures + outcomes, extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, a later write lands: %s"):format(observed))
	assert_equal(observed, "debt=1 on disk=0 debt after the write=0",
		"the debt outlives the rewrite that spent it")
	client:shutdown()
	restore()
	storage.reset()
end

-- The debt names each withdrawn copy by its event id AND its event_ts: an
-- envelope stored later under the same id with another event_ts (a capture
-- that re-derived the id and replaced the copy) is not the withdrawn copy,
-- and survives the relaunch.
function extra_tests.test_age_refusal_debt_spares_a_replaced_copy()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	-- The replacement: the stored exposure now carries a later event_ts.
	local replaced = 0
	for path, record in pairs(stores) do
		if path:sub(-#"-spool") == "-spool" and type(record) == "table" then
			for _, env in ipairs(record.events or {}) do
				if env.event_name == "experiment_exposure" then
					env.event_ts = "2099-01-01T00:00:00Z"
					replaced = replaced + 1
				end
			end
		end
	end
	assert_equal(replaced, 1, "setup: the spooled exposure was replaced")
	local relaunch = extra_tests.relaunch_after(state)
	local exposures, outcomes = extra_tests.chunk_facts(relaunch, "exposure-banner")
	local observed = ("restored exposures=%d outcomes=%d"):format(exposures, outcomes)
	print(("withdrawal debt scene, a replaced copy: %s"):format(observed))
	assert_equal(observed, "restored exposures=1 outcomes=0",
		"the debt drops a copy stored after it under the same id")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- The debt write fails with the rewrite: the rewrite's retry writes the debt
-- first, so an exit while the spool store still fails replays nothing.
function extra_tests.test_age_refusal_debt_write_retried_with_the_rewrite()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	state.fail_save = function(path)
		return extra_tests.fail_spool_saves(path)
			or path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn"
	end
	extra_tests.refuse(client, "age_ineligible")
	local after_refusal = extra_tests.armed_debts(stores)
	state.fail_save = extra_tests.fail_spool_saves
	client:flush({ include_summaries = false })
	local after_retry = extra_tests.armed_debts(stores)
	local relaunch = extra_tests.relaunch_after(state)
	local from = extra_tests.deliver_all(relaunch)
	local delivered = extra_tests.delivered_count(from, "exposure-banner")
	local observed = ("debt after the refusal=%d after the retry=%d delivered=%d"):format(
		after_refusal, after_retry, delivered)
	print(("withdrawal debt scene, a failed debt write: %s"):format(observed))
	assert_equal(observed, "debt after the refusal=0 after the retry=1 delivered=0",
		"the failed debt write is not retried")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- The rewrite lands but the debt's clear fails: the stale debt names nothing
-- the relaunch restores, and the relaunch spends it.
function extra_tests.test_age_refusal_stale_debt_spent_at_relaunch()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	state.fail_save = function(path)
		return path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn"
	end
	responder = extra_tests.batch_answer(202)
	client:flush({ include_summaries = false })
	responder = nil
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "setup: the rewrite landed")
	local stale = extra_tests.armed_debts(stores)
	local relaunch = extra_tests.relaunch_after(state)
	local observed = ("debt after the landed rewrite=%d after the relaunch=%d"):format(
		stale, extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, a stale debt: %s"):format(observed))
	assert_equal(observed, "debt after the landed rewrite=1 after the relaunch=0",
		"the stale debt outlives the relaunch")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- The debt file cannot be read at the relaunch: it may name any spooled
-- fact, so every restored experiment fact is dropped, the host's spooled
-- event still delivers, and the file is kept for a launch that can read it.
function extra_tests.test_age_refusal_unreadable_debt_fails_closed()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	assert_true(client:track("host-spooled"))
	assert_true(client:persist(), "setup: the host's event is spooled")
	extra_tests.refuse_through_failing_spool(client, state)
	local armed = extra_tests.armed_debts(stores)
	local load = sys.load
	sys.load = function(path)
		if path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn" then
			error("corrupt save file")
		end
		return load(path)
	end
	local relaunch = extra_tests.relaunch_after(state)
	local from = extra_tests.deliver_all(relaunch)
	sys.load = load
	local _, _, envelopes = extra_tests.delivered_facts(from, "exposure-banner")
	local host = 0
	for i = 1, #envelopes do
		if envelopes[i].event_name == "host-spooled" then
			host = host + 1
		end
	end
	local observed = ("debt=%d delivered=%d host delivered=%d debt after=%d"):format(
		armed, extra_tests.delivered_count(from, "exposure-banner"), host,
		extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, an unreadable debt: %s"):format(observed))
	assert_equal(observed, "debt=1 delivered=0 host delivered=1 debt after=1",
		"an unreadable debt restores the withdrawn facts as sendable")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- A consent denial purges the spool, and the debt goes with it: the event
-- ids and timestamps it names do not outlive the copies they named.
function extra_tests.test_age_refusal_debt_spent_by_a_consent_denial()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	local armed = extra_tests.armed_debts(stores)
	state.fail_save = nil
	assert_true(client:set_consent(false), "setup: the denial's purge lands")
	local observed = ("debt=%d after the denial=%d"):format(
		armed, extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, a consent denial: %s"):format(observed))
	assert_equal(observed, "debt=1 after the denial=0",
		"the debt outlives the denial's spool purge")
	client:shutdown()
	restore()
	storage.reset()
end

-- The denial's purge fails with the spool store, and its retry lands: the
-- debt goes with the retried purge.
function extra_tests.test_age_refusal_debt_spent_by_a_retried_purge()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	client:set_consent(false)
	assert_true(client.spool_purge_pending, "setup: the denial's purge is owed")
	local owed = extra_tests.armed_debts(stores)
	state.fail_save = nil
	client:persist()
	assert_true(not client.spool_purge_pending, "setup: the retried purge lands")
	local observed = ("debt while the purge is owed=%d after the retry=%d"):format(
		owed, extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, a retried purge: %s"):format(observed))
	assert_equal(observed, "debt while the purge is owed=1 after the retry=0",
		"the debt outlives the retried spool purge")
	client:shutdown()
	restore()
	storage.reset()
end

-- The app exits with the debt on disk, and relaunches with consent denied:
-- the launch's spool purge takes the debt with it.
function extra_tests.test_age_refusal_debt_spent_by_a_denied_launch()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	local armed = extra_tests.armed_debts(stores)
	storage.reset() -- SIMULATED PROCESS DEATH
	state.fail_save = nil
	local scope = { workspace_id = "workspace-test", app_id = "exposure-app" }
	local identity = storage.load(scope)
	identity.consent_analytics = "denied"
	assert_true(storage.save(scope, identity), "setup: the denial is persisted")
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	local exposures, outcomes = extra_tests.disk_facts(relaunch, "exposure-banner")
	assert_equal(exposures + outcomes, 0, "setup: the launch purged the spool")
	local observed = ("debt=%d after the denied launch=%d"):format(
		armed, extra_tests.armed_debts(stores))
	print(("withdrawal debt scene, a denied launch: %s"):format(observed))
	assert_equal(observed, "debt=1 after the denied launch=0",
		"the debt outlives the launch's spool purge")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- The control: with no debt, no purge creates a debt file (a consent
-- denial whose purge fails, its retry, and a denied launch).
function extra_tests.test_spool_purges_without_a_debt_create_no_debt_file()
	reset()
	local restore, stores, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(client:persist(), "setup: the exposure is spooled")
	state.fail_save = extra_tests.fail_spool_saves
	client:set_consent(false)
	assert_true(client.spool_purge_pending, "setup: the denial's purge is owed")
	state.fail_save = nil
	client:persist()
	assert_true(not client.spool_purge_pending, "setup: the retried purge lands")
	client:shutdown()
	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	local files = 0
	for path in pairs(stores) do
		if path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn" then
			files = files + 1
		end
	end
	local observed = ("debt files after three purges=%d"):format(files)
	print(("withdrawal debt scene, purges without a debt: %s"):format(observed))
	assert_equal(observed, "debt files after three purges=0",
		"a purge with no debt creates a debt file")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- #127, first follow-up: the entry under A never reached the disk, and a kill
-- switch drops it while the experiments store still fails, so the drop's
-- history-only save fails too. That save is owed: persist() reports it, the
-- retry lands it, and the relaunch's refusal withdraws A's spooled facts.
function extra_tests.test_failed_history_save_of_a_dropped_unwritten_entry_is_owed()
	local key_a = extra_tests.age_fact_key()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	state.fail_save = fail_experiment_saves
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	client:persist()
	local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner", key_a)
	assert_true(exposures == 1 and outcomes == 1, "setup: A's facts are spooled")
	extra_tests.refuse(client, "kill_switch")
	local _, while_failing = client:persist()
	state.fail_save = nil
	client:persist()
	local disk = extra_tests.named_keys(extra_tests.disk_history(client, "exposure-banner"))
	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunch = assert(sdk.new(config({ app_key = "exposure-app" })))
	extra_tests.refuse_with(relaunch, 1, false)
	local from = extra_tests.deliver_all(relaunch)
	local a = extra_tests.delivered_count(from, "exposure-banner", key_a)
	local observed = ("persist while failing=%s disk=[%s] delivered A=%d"):format(
		tostring(while_failing), disk, a)
	print(("withdrawal debt scene, failed history save: %s"):format(observed))
	assert_equal(observed, "persist while failing=experiments_pending disk=[A] delivered A=0",
		"the failed history save is not owed")
	relaunch:shutdown()
	restore()
	storage.reset()
end

-- #127, second follow-up: the current assignment's durable write failed, its
-- facts are queued, and the declaring fetch is answered with a 401. The
-- latch clears the entry and cancels the owed write, so at the declaration's
-- end neither the entry nor the record names the subject's fact key; the key
-- the entry carried when the declaration was made does.
function extra_tests.test_declaration_end_after_auth_latch_withdraws_by_captured_key()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	state.fail_save = fail_experiment_saves
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	state.fail_save = nil
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the facts are queued")
	assert_nil(extra_tests.durable_entry(client, "exposure-banner"), "setup: the entry never reached disk")
	next_status = 401
	next_response_body = json.encode({ error = "unauthorized" })
	local result
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function(value) result = value end)
	next_status = 200
	assert_equal(result and result.error, "unauthorized", "setup: the 401 answers the declaration")
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	local observed = ("queued after the declaration=%d"):format(exposures + outcomes)
	print(("withdrawal debt scene, declaration end after an auth latch: %s"):format(observed))
	assert_equal(observed, "queued after the declaration=0",
		"the declaration's end withdraws nothing by the key it cannot find")
	client:shutdown()
	restore()
	storage.reset()
end

-- The record still holds version 1's entry under A, and the republish to
-- version 2 under B failed its write: the end names both keys, and the
-- queued facts under B are withdrawn with A's.
function extra_tests.test_declaration_end_after_auth_latch_withdraws_under_an_older_stored_key()
	local key_a, key_b = extra_tests.age_fact_key(), extra_tests.republished_fact_key
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client({ app_key = "exposure-app" })
	client:set_consent(true)
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(client:flush({ include_summaries = false }), "setup: A's exposure delivers")
	state.fail_save = fail_experiment_saves
	extra_tests.admit_republished(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	state.fail_save = nil
	local stored = extra_tests.durable_entry(client, "exposure-banner")
	assert_true(stored and stored.subject_fact_key == key_a, "setup: the record holds A's entry")
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", key_b)
	assert_true(exposures == 1 and outcomes == 1, "setup: B's facts are queued")
	next_status = 401
	next_response_body = json.encode({ error = "unauthorized" })
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function() end)
	next_status = 200
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", key_b)
	local observed = ("queued under B after the declaration=%d"):format(exposures + outcomes)
	print(("withdrawal debt scene, declaration end over an older stored key: %s"):format(observed))
	assert_equal(observed, "queued under B after the declaration=0",
		"the declaration's end withdraws by the older stored key only")
	client:shutdown()
	restore()
	storage.reset()
end

-- The captured key is the declaring subject's. A subject-grammar 400 re-mints
-- the subject, and the retry is answered with a 401: the end runs for the
-- new subject, and the queued facts of the subject the re-mint retired stay,
-- as they do without a captured key.
function extra_tests.test_declaration_end_after_remint_keeps_the_retired_subjects_facts()
	local client, restore = extra_tests.age_client()
	assert_true(client:session_start())
	extra_tests.admit(client)
	assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
	local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	assert_true(exposures == 1 and outcomes == 1, "setup: the facts are queued")
	local answers = 0
	responder = function(url, _, callback)
		if not url:find("/runtime/experiments/assignment", 1, true) then
			return false
		end
		answers = answers + 1
		if answers == 1 then
			callback(nil, nil, { status = 400, response = json.encode({
				error = { code = "subject_id_invalid", message = "synthetic subject refusal" },
			}) })
		else
			callback(nil, nil, { status = 401, response = json.encode({ error = "unauthorized" }) })
		end
		return true
	end
	local subject = client.experiments:current_subject_id()
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
		function() end)
	responder = nil
	assert_equal(answers, 2, "setup: the grammar reject re-minted and retried")
	assert_true(client.experiments:current_subject_id() ~= subject, "setup: the subject was re-minted")
	exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner")
	local observed = ("queued after the declaration=%d"):format(exposures + outcomes)
	print(("withdrawal debt scene, declaration end after a re-mint: %s"):format(observed))
	assert_equal(observed, "queued after the declaration=2",
		"the declaration's end withdraws the retired subject's facts")
	client:shutdown()
	restore()
	storage.reset()
end

-- ── a withdrawal that empties the restored spool (#123) ─────────────────────
--
-- A prior launch spooled only the admitted subject's exposure and outcome,
-- with a server Retry-After ten minutes out. The relaunch restores both
-- chunks and deadline; a refusal or the sentinel then leaves no restored
-- work. The deadline belonged to that work: an unrelated event tracked
-- afterwards goes out on an explicit flush().

-- Writes that spool, then simulates the process death. With `with_host`, a
-- host event rides the spool too (restored work that outlives the refusal).
-- `spool_max_events` caps the relaunched client's spool.
function extra_tests.spool_with_deadline(with_host, spool_max_events, recovery)
	local first, restore = extra_tests.age_client()
	assert_true(first:session_start())
	extra_tests.admit(first)
	assert_true(extra_tests.outcome(first, "exposure-banner", "score", 1))
	assert_true(first:track("filler-host-event"))
	responder = extra_tests.batch_answer(503)
	assert_true(not first:flush({ include_summaries = false }))
	responder = nil
	local kept = {}
	for _, env in ipairs(storage.load_spool(first.config)) do
		if env.event_name == "experiment_exposure" or env.event_name == "experiment_outcome"
			or (with_host and env.event_name == "filler-host-event") then
			kept[#kept + 1] = env
		end
	end
	assert_equal(#kept, with_host and 3 or 2, "setup: the spooled envelopes")
	assert_true(storage.save_spool(first.config, kept, first.config.spool_max_events,
		first.config.spool_max_bytes, math.floor(socket.now * 1000) + 600000), "setup: the spool is rewritten")
	storage.reset() -- SIMULATED PROCESS DEATH
	local settings = { app_key = "exposure-app", spool_max_events = spool_max_events }
	if recovery then
		settings.source, settings.token_provider = "backend", function() end
	end
	local second = assert(sdk.new(config(settings)))
	assert_true(second:spool_pending(), "setup: the spooled envelopes await re-send")
	assert_true(second:publish_server_deferred(), "setup: the restored deadline defers the re-send")
	return second, restore
end

-- What an explicit flush() does for an unrelated event after the withdrawal.
function extra_tests.observe_after_withdrawal(client)
	local chunks = #client.spool_batches
	local _, stored = storage.load_spool(client.config)
	assert_true(client:track("host-event-after"), "an unrelated event")
	local from = #requests
	client:flush({ include_summaries = false })
	local _, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	return string.format("restored chunks=%d stored deadline=%s deferred=%s host event delivered=%s", chunks,
		stored ~= nil and "yes" or "none", tostring(client:publish_server_deferred()),
		tostring(extra_tests.has_event(delivered, "host-event-after")))
end

function extra_tests.test_age_refusal_emptying_restored_spool_clears_its_deadline()
	local client, restore = extra_tests.spool_with_deadline(false)
	extra_tests.refuse(client, "age_ineligible")
	local observed = extra_tests.observe_after_withdrawal(client)
	print("  restored-spool deadline scene, age refusal: " .. observed)
	assert_equal(observed, "restored chunks=0 stored deadline=none deferred=false host event delivered=true",
		"an age refusal that empties the restored spool")
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_sentinel_emptying_restored_spool_clears_its_deadline()
	local client, restore = extra_tests.spool_with_deadline(false)
	next_status = 403
	next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
	fetch(client, "exposure-banner")
	next_status = 200
	next_response_body = nil
	local observed = extra_tests.observe_after_withdrawal(client)
	print("  restored-spool deadline scene, sentinel: " .. observed)
	assert_equal(observed, "restored chunks=0 stored deadline=none deferred=false host event delivered=true",
		"the sentinel purge that empties the restored spool")
	client:shutdown()
	restore()
	storage.reset()
end

-- Control: restored work outlives the refusal, so the deadline still holds.
function extra_tests.test_age_refusal_keeps_the_deadline_while_restored_work_remains()
	local client, restore = extra_tests.spool_with_deadline(true)
	extra_tests.refuse(client, "age_ineligible")
	local observed = extra_tests.observe_after_withdrawal(client)
	print("  restored-spool deadline scene, host event remains: " .. observed)
	assert_equal(observed, "restored chunks=1 stored deadline=yes deferred=true host event delivered=false",
		"an age refusal that leaves restored work")
	client:shutdown()
	restore()
	storage.reset()
end

-- Control: a retained batch still holds its own server deadline. At the
-- relaunch the host event's chunk is dispatched and answered 429 with
-- Retry-After, and the refusal then empties the remaining restored chunks.
function extra_tests.test_age_refusal_keeps_a_retained_batchs_deadline()
	local first, restore = extra_tests.age_client()
	assert_true(first:session_start())
	assert_true(first:flush({ include_summaries = false }))
	assert_true(first:track("filler-host-event"))
	extra_tests.admit(first)
	assert_true(extra_tests.outcome(first, "exposure-banner", "score", 1))
	responder = extra_tests.batch_answer(503)
	assert_true(not first:flush({ include_summaries = false }))
	responder = nil
	local kept = {}
	for _, env in ipairs(storage.load_spool(first.config)) do
		if env.event_name == "experiment_exposure" or env.event_name == "experiment_outcome"
			or env.event_name == "filler-host-event" then
			kept[#kept + 1] = env
		end
	end
	assert_equal(#kept, 3, "setup: the spooled envelopes")
	assert_equal(kept[1].event_name, "filler-host-event", "setup: the host event is spooled first")
	assert_true(storage.save_spool(first.config, kept, first.config.spool_max_events,
		first.config.spool_max_bytes, nil), "setup: the spool is rewritten")
	storage.reset() -- SIMULATED PROCESS DEATH
	local client = assert(sdk.new(config({ app_key = "exposure-app", batch_size = 1 })))
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 429, response = "{}", headers = { ["Retry-After"] = "600" } })
			return true
		end
		return false
	end
	client:flush({ include_summaries = false })
	responder = nil
	assert_true(client.in_flight_batch ~= nil and client:publish_server_deferred(),
		"setup: the host event's chunk is retained under the server's deadline")
	extra_tests.refuse(client, "age_ineligible")
	local observed = string.format("retained batch=%s ", tostring(client.in_flight_batch ~= nil))
		.. extra_tests.observe_after_withdrawal(client)
	print("  restored-spool deadline scene, retained batch: " .. observed)
	assert_equal(observed, "retained batch=true restored chunks=0 stored deadline=yes deferred=true host event delivered=false",
		"an age refusal that empties the restored chunks beside a retained batch")
	client:shutdown()
	restore()
	storage.reset()
end

-- The restored facts no longer in the record: in a one-event spool, the
-- relaunch's persist() snapshots evicted them, the last one keeping only a
-- host event, and the record kept the deadline. The withdrawal empties the
-- restored chunk with no durable fact left to withdraw, and the process then
-- exits. The next launch must not restore the deadline and hold that event.
function extra_tests.deadline_of_a_record_without_restored_facts(label, withdraw, recovery)
	-- A sessionless producer isolates deadline recovery from lifecycle appends.
	local client, restore = extra_tests.spool_with_deadline(false, 1, recovery)
	-- The session's re-armed exposure is persisted first, so the host event
	-- is the newest entry and the one the cap keeps.
	if not recovery then assert_true(client:session_start()) end
	client:persist()
	assert_true(client:track("host-event-before-exit"))
	client:persist()
	local chunk_exposures, chunk_outcomes = extra_tests.chunk_facts(client, "exposure-banner")
	local disk_exposures, disk_outcomes = extra_tests.disk_facts(client, "exposure-banner")
	local stored_events, stored = storage.load_spool(client.config)
	assert_true(chunk_exposures + chunk_outcomes > 0 and disk_exposures + disk_outcomes == 0,
		"setup: the restored facts left the record, not the chunks")
	assert_true(#stored_events == 1 and stored_events[1].event_name == "host-event-before-exit"
		and stored ~= nil, "setup: the record keeps the host event and the deadline")
	local save, failures = sys.save, 0
	if recovery then
		sys.save = function(path, record)
			if path:sub(-#"-spool") == "-spool" then failures = failures + 1; return false end
			return save(path, record)
		end
	end
	withdraw(client)
	sys.save = save
	assert_equal(#client.spool_batches, 0, "setup: the withdrawal emptied the restored chunk")
	if recovery then
		local _, stale = storage.load_spool(client.config)
		assert_true(failures > 0 and stale ~= nil, "only the deadline rewrite failed")
		-- The host's asynchronous mint stays pending, so no publish-clock
		-- write or acknowledgement can incidentally repair the record.
		if recovery == "persist" then client:persist()
		elseif recovery == "shutdown" then client:shutdown()
		else client:flush({ include_summaries = false }) end
	end
	local _, at_exit = storage.load_spool(client.config)
	storage.reset() -- SIMULATED PROCESS DEATH
	local relaunched = assert(sdk.new(config({ app_key = "exposure-app", spool_max_events = 1 })))
	local from = #requests
	relaunched:flush({ include_summaries = false })
	local _, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	local observed = string.format("stored deadline at exit=%s delivered on the first flush=%d",
		at_exit ~= nil and "yes" or "none", #delivered)
	print("  restored-spool deadline scene, facts evicted from the record, " .. label .. ": " .. observed)
	local host_delivered = extra_tests.has_event(delivered, "host-event-before-exit")
	relaunched:shutdown()
	restore()
	storage.reset()
	assert_equal(observed, "stored deadline at exit=none delivered on the first flush=1",
		"the " .. label .. " that empties restored chunks the record no longer holds")
	assert_true(host_delivered, "the host event is the one delivered")
end

function extra_tests.test_deadline_only_rewrite_retries_after_storage_recovers()
	local check, verify = extra_tests.checklist()
	for _, withdrawal in ipairs({ "age", "sentinel" }) do
		for _, driver in ipairs({ "flush", "persist", "shutdown" }) do
			local ok, err = pcall(extra_tests.deadline_of_a_record_without_restored_facts,
				withdrawal .. " " .. driver, function(client)
					if withdrawal == "age" then extra_tests.refuse(client, "age_ineligible")
					else
						next_status = 403
						next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic refusal" } })
						fetch(client, "exposure-banner")
						next_status, next_response_body = 200, nil
					end
				end, driver)
			check(ok, tostring(err))
		end
	end
	verify("deadline-only rewrite recovery")
end

function extra_tests.test_age_refusal_clears_the_deadline_of_a_record_without_restored_facts()
	extra_tests.deadline_of_a_record_without_restored_facts("age refusal", function(client)
		extra_tests.refuse(client, "age_ineligible")
	end)
end

function extra_tests.test_sentinel_clears_the_deadline_of_a_record_without_restored_facts()
	extra_tests.deadline_of_a_record_without_restored_facts("sentinel", function(client)
		next_status = 403
		next_response_body = json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
		fetch(client, "exposure-banner")
		next_status = 200
		next_response_body = nil
	end)
end

-- Session changes release the last application and deduplication state.
function extra_tests.test_application_state_stays_bounded_across_renewals()
	local client, restore = extra_tests.age_client()
	for _ = 1, 5 do
		assert_true(client:session_start())
		extra_tests.admit(client)
		assert_true(next(client.experiments.applications) ~= nil)
		extra_tests.refuse(client, "age_ineligible")
		assert_nil(next(client.experiments.applications))
	end
	assert_true(client:session_start())
	assert_nil(next(client.experiments.exposed))
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_application_state_leaves_with_an_ended_session()
	local client, restore = extra_tests.age_client()
	for _ = 1, 3 do
		assert_true(client:session_start())
		extra_tests.admit(client)
		assert_true(next(client.experiments.applications) ~= nil)
		assert_true(client:session_end())
		assert_nil(next(client.experiments.applications))
		assert_nil(next(client.experiments.exposed))
	end
	client:shutdown()
	restore()
	storage.reset()
end

-- Control: a re-admission's exposure still owed across a renewal keeps the
-- fresh arm its marker's entry gives it, so its id is not the withdrawn one.
function extra_tests.test_owed_readmission_keeps_its_id_across_renewal()
	-- A replacement now needs room for both its end and start. Fill both
	-- slots so the exposure remains owed across the same renewal as before.
	local client, restore = extra_tests.age_client({ buffer_size = 2 })
	assert_true(client:session_start())
	assert_true(client:flush({ include_summaries = false }))
	extra_tests.admit(client)
	local withdrawn = queued_events(client, "experiment_exposure")[1]
	assert_true(withdrawn ~= nil, "setup: the exposure is queued")
	extra_tests.refuse(client, "age_ineligible")
	assert_true(client:track("filler-host-event"))
	assert_true(client:track("second-filler-host-event"), "setup: the queue fills")
	extra_tests.admit(client)
	assert_equal(extra_tests.owed_count(client, "exposure-banner"), 1, "setup: the re-admission's exposure is owed")
	assert_true(client:flush({ include_summaries = false }), "setup: the queue drains")
	assert_true(client:session_start(), "a renewal while the re-admission is owed")
	assert_true(client:flush({ include_summaries = false }))
	local from = #requests
	client:update(0.016)
	client:flush({ include_summaries = false })
	client:update(0.016)
	client:flush({ include_summaries = false })
	local _, _, delivered = extra_tests.delivered_facts(from, "exposure-banner")
	local ids = {}
	for i = 1, #delivered do
		if delivered[i].event_name == "experiment_exposure" then
			ids[#ids + 1] = delivered[i].event_id == withdrawn.event_id and "withdrawn" or "fresh"
		end
	end
	local observed = "delivered exposure ids=" .. table.concat(ids, ",")
	print("  retired-arms scene, owed re-admission across a renewal: " .. observed)
	assert_true(observed:find("withdrawn", 1, true) == nil and #ids >= 1,
		"the owed re-admission keeps its fresh arm: " .. observed)
	client:shutdown()
	restore()
	storage.reset()
end

function extra_tests.test_signed_exposure_wire_and_retry()
	reset()
	local client = granted_client()
	next_response_body = assignment_body()
	assert_true(extra_tests.fetch_apply(client, "exp-checkout").ok)
	assert_true(client:track_exposure("exp-checkout"))
	client.experiments:tick(0)
	local attempts = {}
	responder = function(url, method, callback)
		if url:find("/v1/events:batch", 1, true) then
			attempts[#attempts + 1] = requests[#requests].body
			callback(nil, nil, { status = #attempts == 1 and 503 or 202,
				response = #attempts == 1 and "{}" or '{"accepted":2}' })
			return true
		end
	end
	assert_true(not client:flush({ include_summaries = false }), "first publish must reach the failing responder")
	assert_true(client:flush({ include_summaries = false }), "retry must reach the accepting responder")
	assert_equal(#attempts, 2, "one failed publish and one retry")
	assert_equal(attempts[1], attempts[2], "exposure retry keeps the original bytes")
	local seen = {}
	local count = 0
	for _, event in ipairs(json.decode(attempts[2]).events) do
		if event.event_name == "experiment_exposure" then
			local value = event.event_id
			assert_equal(#value, 69, "signed fact ID length")
			assert_equal(value:lower(), value, "signed ID lowercase")
			assert_match(value, "^cpx1_[0-9a-f]+$", "signed fact namespace")
			assert_true(not seen[value], "separate applications have distinct IDs")
			seen[value] = true
			count = count + 1
		end
	end
	assert_equal(count, 2, "both applications reached the wire")
end

-- Signed JSON remains byte-preserved even when Lua numbers cannot represent
-- an integer exactly. Exercise the production envelope and transport, not a
-- reimplementation of the serializer in the scene.
function extra_tests.test_sealed_fact_v2_lossless_forwarding()
	reset()
	local restore = install_fake_sys_storage()
	local facts = require "shardpilot.experiment_facts"
	local file = assert(io.open("test/golden/experiment-fact-v2.json", "rb"))
	local raw = file:read("*a"):gsub("%s+$", "")
	file:close()
	local seal = "sps1.synthetic." .. string.rep("x", 86)
	for _, version in ipairs({ "3", "9007199254740993" }) do
		local exact = raw:gsub('"experiment_version":3', '"experiment_version":' .. version)
		local fact, err = facts.decode('{"fact":' .. exact .. ',"seal":' .. json.encode(seal) .. '}', {
			workspace_key = "golden-workspace", app_key = "golden-app", environment_key = "production",
			event_name = "experiment_exposure", experiment_key = "checkout-copy",
			version_wire = version, variant_key = "treatment",
		})
		assert_true(fact ~= nil, err)
		local env = require("shardpilot.envelope").build(config(), {}, {
			event_id = fact.event_id, event_name = fact.event_name, props = fact.props,
			sealed_fact = fact, user_id = "must-be-omitted", anonymous_id = "analytics-anon",
			session_id = "analytics-session", session_sequence = 1,
		})
		local client = granted_client()
		assert_true(storage.save_spool(client.config, { env }, 10, 100000) ~= false)
		storage.reset()
		local saved = storage.load_spool(client.config)
		assert_true(saved and saved[1] ~= nil, "signed spool control")
		local sent = false
		require("shardpilot.transport").publish(config(), "fixture", { events = saved }, function(ok)
			sent = ok
		end)
		assert_true(sent)
		local body = requests[#requests].body
		assert_true(body:find(exact:sub(1, -2), 1, true) ~= nil, "signed fact bytes changed")
		assert_true(body:find('"experiment_version":' .. version, 1, true) ~= nil, "integer rounded")
		local sent_event = json.decode(body).events[1]
		assert_equal(sent_event.schema_version, 2)
		assert_equal(sent_event.source, "client")
		assert_equal(sent_event.attestation_seal, seal)
		assert_equal(sent_event.anonymous_id, "analytics-anon")
		assert_equal(sent_event.workspace_key, "golden-workspace")
		assert_nil(sent_event.workspace_id)
		assert_nil(sent_event.app_id)
		assert_nil(sent_event.environment_id)
		assert_nil(sent_event.user_id)
		assert_nil(sent_event.sealed_fact)
	end
	restore()
	storage.reset()
end

function extra_tests.test_fetch_getter_and_restore_never_apply()
	reset()
	local client = granted_client()
	next_response_body = assignment_body({ served_revision = 7, served_kill_gate = true,
		served_at = "1970-01-01T00:16:40Z" })
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).ok)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
	assert_equal(client:experiment_payload("exp-checkout").color, "blue")
	client:update(0)
	assert_equal(#queued_events(client, "experiment_exposure"), 0, "fetch/getter emitted exposure")
	assert_true(not client.experiments:has_owed_exposures(), "fetch armed application")
	local restored = assert(sdk.restart(client, config()))
	assert_equal(restored:experiment_variant("exp-checkout"), "treatment")
	assert_true(not restored.experiments:has_owed_exposures(), "restore armed application")
	assert_equal(#requests, 1, "read-only operations added an HTTP hop")
end

function extra_tests.test_explicit_application_pins_served_state()
	reset()
	local client = granted_client()
	next_response_body = assignment_body({ served_revision = 7, served_kill_gate = false,
		served_at = "1970-01-01T00:16:40Z" })
	assert_true(fetch(client, "exp-checkout", { age_band = "adult", country = "US" }).ok)
	local variant, err = client:apply_experiment_variant("exp-checkout")
	assert_equal(variant, "treatment", err)
	assert_equal(#requests, 1, "apply must queue, not call the network in host code")
	local record = client.experiments.pending_exposure["exp-checkout"][1]
	assert_equal(record.entry.served_revision_wire, "7")
	assert_true(type(record.session_id) == "string" and record.session_id ~= "", "application pins its first session")
	assert_equal(record.entry.served_kill_gate, false)
	assert_equal(record.entry.served_at, "1970-01-01T00:16:40Z")
	assert_true(record.application_id ~= record.session_id)
	assert_true(record.application_id ~= record.entry.subject_key)
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_equal(#client.experiments.pending_exposure["exp-checkout"], 1, "same application counted twice")
	assert_true(client:track_outcome("exp-checkout", "purchase", 1))
	assert_equal(#client.experiments.pending_exposure["exp-checkout"], 2)
	assert_equal(client.experiments.pending_exposure["exp-checkout"][2].applied_at, record.applied_at)
end

-- A deterministic stand-in for the server's signed-response contract. The independently
-- pinned golden above checks bytes; these responses let queue scenes identify
-- which application reached each hop without involving production keys.
function extra_tests.sealed_answer(request_body)
	local request, fields = require("shardpilot.experiment_facts").object(request_body)
	local occurrence = request.exposure_id or request.outcome_id
	local props = {
		assignment_key = (extra_tests.fixture_fact_keys or {})[request.experiment_key .. ":" .. fields.experiment_version.raw .. ":" .. request.subject_key] or fixture_subject_fact_key, assignment_unit = "client_id",
		attestation = "client_attested", experiment_key = request.experiment_key,
		experiment_version = request.experiment_version, variant_key = request.variant_key,
		outcome_key = request.outcome_key, outcome_value = request.outcome_value,
	}
	local fact = {
		workspace_key = "workspace-test", app_key = request.app_key,
		environment_key = request.environment_key,
		event_id = "cpx1_" .. occurrence .. occurrence,
		event_name = request.outcome_id and "experiment_outcome" or "experiment_exposure",
		event_ts = request.occurred_at or request.applied_at, props = props,
	}
	local raw = json.encode(fact):gsub('"experiment_version":[^,}]+',
		'"experiment_version":' .. fields.experiment_version.raw)
	if fields.outcome_value then
		raw = raw:gsub('"outcome_value":[^,}]+', '"outcome_value":' .. fields.outcome_value.raw)
	end
	return '{"fact":' .. raw .. ',"seal":"sps1.' .. string.rep("a", 16) .. '.' .. string.rep("b", 86) .. '"}'
end

function extra_tests.application_client()
	reset()
	local client = granted_client()
	next_response_body = assignment_body({ served_revision = 7, served_kill_gate = false,
		served_at = "1970-01-01T00:16:40Z" })
	assert_true(fetch(client, "exp-checkout", { age_band = "adult", geo = "US" }).ok)
	return client
end

function extra_tests.test_signed_apply_two_hops_pinned_inputs()
	local client = extra_tests.application_client()
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	local original = client.experiments.pending_exposure["exp-checkout"][1]
	local applied_at, application_id = original.applied_at, original.application_id
	next_response_body = assignment_body({ version = 4, served_revision = 9, served_kill_gate = true,
		served_at = "1970-01-01T00:16:45Z", variant_key = "control" })
	assert_true(fetch(client, "exp-checkout", { age_band = "adult", geo = "GB" }).ok)
	assert_true(client:track_outcome("exp-checkout", "purchase", -9007199254740992))
	assert_equal(#requests, 2, "host calls did network work")
	local captured = {}
	responder = function(url, method, callback)
		if url:find("/experiments/exposures", 1, true) or url:find("/experiments/outcomes", 1, true) then
			local wire = requests[#requests]
			local request = json.decode(wire.body)
			request._method, request._url = method, url
			captured[#captured + 1] = request
			callback(nil, nil, { status = 200, response = extra_tests.sealed_answer(wire.body) })
			return true
		end
	end
	client.experiments:tick(0)
	assert_equal(#captured, 2)
	for _, request in ipairs(captured) do
		assert_equal(request._method, "POST")
		assert_true(request._url:find("/api/cp/v1/runtime/experiments/", 1, true) ~= nil)
		assert_equal(request.experiment_version, 3)
		assert_equal(request.served_revision, 7)
		assert_equal(request.served_kill_gate, false)
		assert_equal(request.variant_key, "treatment")
		assert_equal(request.attributes.geo, "US")
		assert_equal(request.applied_at, applied_at)
		assert_nil(request.anonymous_id)
		assert_nil(request.session_id)
		assert_nil(request.user_id)
	end
	assert_equal(captured[1].exposure_id, application_id)
	assert_nil(captured[2].exposure_id)
	assert_true(captured[2].outcome_id ~= application_id)
	assert_equal(captured[2].outcome_value, -9007199254740992)
	assert_nil(original.entry.subject_key, "sealed queue record retains the raw subject")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	assert_equal(#queued_events(client, "experiment_outcome"), 1)
	assert_true(client:flush({ include_summaries = false }))
	local batch = requests[#requests].body
	assert_true(not batch:find(client.experiments:current_subject_id(), 1, true), "subject reached analytics")
	local sent = json.decode(batch).events
	for _, event in ipairs(sent) do
		if event.event_name:find("experiment_", 1, true) == 1 then
			assert_equal(event.schema_version, 2)
			assert_equal(event.app_key, "app-test")
			assert_nil(event.app_id)
			assert_true(event.attestation_seal ~= nil)
		end
	end
end

function extra_tests.test_signed_apply_apply_dispositions()
	for _, status in ipairs({ 0, 200, 301, 302, 307, 308, 400, 401, 403, 404, 408, 409, 418, 429, 500, 503 }) do
		local client = extra_tests.application_client()
		client:apply_experiment_variant("exp-checkout")
		local record = client.experiments.pending_exposure["exp-checkout"][1]
		local before = #requests
		responder = function(url, _, callback)
			if url:find("/experiments/exposures", 1, true) then
				callback(nil, nil, { status = status, response = "{}", headers = { ["Retry-After"] = "30" } })
				return true
			end
		end
		client.experiments:tick(0)
		assert_equal(#requests, before + 1, "one apply attempt for " .. status)
		assert_equal(#queued_events(client, "experiment_exposure"), 0)
		local terminal = status >= 400 and status < 500 and status ~= 401 and status ~= 403 and status ~= 408 and status ~= 429
		assert_equal(client.experiments:has_owed_exposures(), not terminal, "disposition " .. status)
		if status == 401 or status == 403 then
			assert_true(client.experiments.auth_blocked)
			assert_nil(client:experiment_variant("exp-checkout"))
		elseif not terminal then
			assert_true(client.experiments.retry_after_ms ~= nil, "retry paced for " .. status)
		end
		client.experiments:tick(0)
		assert_equal(#requests, before + 1, "retry storm for " .. status)
		if not terminal then assert_equal(client.experiments.pending_exposure["exp-checkout"][1], record) end
	end
end

function extra_tests.test_signed_apply_apply_retry_keeps_occurrence()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	local bodies = {}
	responder = function(url, _, callback)
		if url:find("/experiments/exposures", 1, true) then
			bodies[#bodies + 1] = requests[#requests].body
			callback(nil, nil, { status = #bodies == 1 and 503 or 200,
				response = #bodies == 1 and "{}" or extra_tests.sealed_answer(bodies[#bodies]),
				headers = { ["Retry-After"] = "3" } })
			return true
		end
	end
	client.experiments:tick(0)
	socket.now = socket.now + 4
	client.experiments:tick(0)
	assert_equal(#bodies, 2)
	assert_equal(bodies[1], bodies[2], "retry rewrote the application")
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	assert_true(not client.experiments:has_owed_exposures())
end

function extra_tests.test_signed_apply_late_seal_cannot_restore_withdrawn_record()
	for _, reason in ipairs({ "consent", "age", "sentinel", "overflow", "teardown" }) do
		local client = extra_tests.application_client()
		client:apply_experiment_variant("exp-checkout")
		local callback, body
		responder = function(url, _, done)
			if url:find("/experiments/exposures", 1, true) then
				callback, body = done, requests[#requests].body
				return true
			end
		end
		client.experiments:tick(0)
		assert_true(callback ~= nil)
		if reason == "consent" then client:set_consent("analytics", "denied")
		elseif reason == "age" then
			client.experiments:apply_age_withdrawal(client.experiments:scope_for(client.experiments:current_subject_id()), "exp-checkout", 1000000, fixture_subject_fact_key)
		elseif reason == "sentinel" then
			client.experiments:apply_sentinel_withdrawal(client.experiments:scope_for(client.experiments:current_subject_id()), 1000000, 1000000)
		elseif reason == "overflow" then
			for _ = 1, 8 do assert_true(client:track_exposure("exp-checkout")) end
		else client.experiments:teardown() end
		callback(nil, nil, { status = 200, response = extra_tests.sealed_answer(body) })
		assert_equal(#queued_events(client, "experiment_exposure"), 0, "late seal after " .. reason)
	end
end

function extra_tests.test_signed_apply_corrupt_serving_pins()
	local client = extra_tests.application_client()
	local entry = client.experiments.entries["exp-checkout"]
	entry.served_revision_wire, entry.served_kill_gate, entry.served_at = nil, nil, nil
	local variant, err = client:apply_experiment_variant("exp-checkout")
	assert_equal(variant, "treatment")
	assert_equal(err, "serving_pins_missing")
	assert_true(not client.experiments:has_owed_exposures())
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).ok)
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_true(client.experiments:has_owed_exposures())
	for _, change in ipairs({
		{ "served_revision_wire", "-1" }, { "served_revision_wire", "1e2" },
		{ "version_wire", "4" }, { "served_kill_gate", "false" }, { "served_at", "" },
	}) do
		local record = storage.load_experiments(client.config)
		assert_true(record ~= nil)
		record.entries["exp-checkout"][change[1]] = change[2]
		assert_true(storage.save_experiments(client.config, record))
		assert_nil(storage.load_experiments(client.config).entries["exp-checkout"], "corrupt pins restored")
		assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).ok)
	end
end

function extra_tests.test_signed_apply_int64_pins_survive_both_hops()
	local client = extra_tests.application_client()
	next_response_body = assignment_body():gsub('"version":3', '"version":9007199254740993')
		:gsub('"served_revision":7', '"served_revision":9223372036854775807')
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).ok)
	client:apply_experiment_variant("exp-checkout")
	client.experiments:tick(0)
	local wire = requests[#requests].body
	assert_true(wire:find('"experiment_version":9007199254740993', 1, true) ~= nil)
	assert_true(wire:find('"served_revision":9223372036854775807', 1, true) ~= nil)
	assert_true(client:flush({ include_summaries = false }))
	assert_true(requests[#requests].body:find('"experiment_version":9007199254740993', 1, true) ~= nil)
end

function extra_tests.test_signed_apply_persist_never_starts_apply()
	local restore = install_fake_sys_storage()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	local count = #requests
	local ok = client:persist()
	assert_equal(ok, false, "an unsealed application is not captured as an analytics event")
	assert_equal(#requests, count, "persist started an apply request")
	client.experiments:tick(0)
	assert_true(client:persist(), "sealed fact is captured by the existing spool")
	restore()
	storage.reset()
end

function extra_tests.test_signed_apply_apply_auth_latch_resumes_on_new_fetch()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	local record = client.experiments.pending_exposure["exp-checkout"][1]
	responder = function(url, _, callback)
		if url:find("/experiments/exposures", 1, true) then
			callback(nil, nil, { status = 401, response = "{}" }); return true
		end
	end
	client.experiments:tick(0)
	assert_true(client.experiments.auth_blocked)
	local count = #requests
	client.experiments:tick(0)
	assert_equal(#requests, count)
	responder = nil
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).ok)
	client.experiments:tick(0)
	assert_true(not client.experiments.auth_blocked)
	assert_true(not client.experiments:has_owed_exposures())
	assert_equal(queued_events(client, "experiment_exposure")[1].event_id, "cpx1_" .. record.application_id .. record.application_id)
end

function extra_tests.test_signed_apply_browser_transport_lifecycle()
	reset()
	local previous_info, previous_html5 = sys.get_sys_info, html5
	sys.get_sys_info = function() return { system_name = "HTML5" } end
	local script, answer = nil, "started"
	html5 = { run = function(code) script = code; return answer end }
	local transport = require("shardpilot.experiment_http").new()
	assert_true(transport:available())
	local response
	transport:request("http://localhost:42008/apply", "POST", function(_, _, value) response = value end,
		{ Authorization = "Bearer synthetic" }, "{}", { timeout = 2 })
	assert_true(script:find('redirect: "error"', 1, true) ~= nil)
	assert_true(script:find('credentials: "omit"', 1, true) ~= nil)
	assert_true(script:find('"timeout":2000', 1, true) ~= nil)
	answer = ""
	transport:tick()
	assert_nil(response, "pending browser job completed")
	answer = '{"status":429,"response":"{}","headers":{"retry-after":"30"}}'
	transport:tick()
	assert_equal(response.status, 429)
	assert_equal(response.headers["retry-after"], "30")
	assert_true(next(transport.jobs) == nil)
	answer = "started"
	transport:request("http://localhost:42008/apply", "POST", function() error("after teardown") end, {}, "{}", { timeout = 2 })
	transport:teardown()
	assert_true(script:find("controller.abort()", 1, true) ~= nil)
	assert_true(next(transport.jobs) == nil)
	sys.get_sys_info, html5 = previous_info, previous_html5
end

function extra_tests.test_apply_returned_key_is_durable_before_forwarding()
	local restore, _, state = install_fake_sys_storage()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	local rotated = "sfk1_" .. string.rep("d", 64)
	local attempts = {}
	responder = function(url, _, callback)
		if url:find("/experiments/exposures", 1, true) then
			attempts[#attempts + 1] = requests[#requests].body
			local body = extra_tests.sealed_answer(requests[#requests].body):gsub(fixture_subject_fact_key, rotated)
			callback(nil, nil, { status = 200, response = body })
			return true
		end
	end
	state.fail_save = fail_experiment_saves
	client.experiments:tick(0)
	assert_equal(#queued_events(client, "experiment_exposure"), 0, "unsaved key reached analytics")
	assert_true(client.experiments:has_owed_exposures())
	state.fail_save = nil
	advance_seconds(60)
	client.experiments:tick(0)
	assert_equal(#attempts, 2)
	assert_equal(attempts[1], attempts[2])
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
	assert_true(client:persist())
	storage.reset()
	local second = assert(sdk.new(config()))
	next_status = 200
	next_response_body = extra_tests.served_body(json.encode({ assigned = false, version = 3, reason = "age_ineligible",
		subject_fact_key = fixture_subject_fact_key, boundary = { assignment_unit = "client_id" } }))
	assert_true(fetch(second, "exp-checkout", { age_band = "under_threshold" }).ok)
	local from = #requests
	advance_seconds(60)
	assert_true(second:flush({ include_summaries = false }))
	for j = from + 1, #requests do
		assert_true(not requests[j].body:find(rotated, 1, true), "rotated key replayed after refusal")
	end
	restore()
	storage.reset()
end

function extra_tests.test_seal_survives_queue_pressure_without_second_apply()
	reset()
	local client = granted_client({ buffer_size = 1 })
	next_response_body = assignment_body()
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).ok)
	assert_true(client:track("filler"))
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	client.experiments:tick(0)
	local record = client.experiments.pending_exposure["exp-checkout"][1]
	assert_true(record.sealed_fact ~= nil)
	assert_nil(record.entry.subject_key)
	local requests_after_seal = #requests
	client.experiments:tick(0)
	assert_equal(#requests, requests_after_seal, "full queue repeated sealing")
	assert_true(client:flush({ include_summaries = false }))
	client.experiments:tick(0)
	assert_equal(#requests, requests_after_seal + 1, "draining repeated sealing")
	assert_true(not client.experiments:has_owed_exposures())
	assert_equal(queued_events(client, "experiment_exposure")[1].event_id, record.sealed_fact.event_id)
end

function extra_tests.test_apply_timeout_ignores_old_callback()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	local held, bodies = {}, {}
	responder = function(url, _, callback)
		if url:find("/experiments/exposures", 1, true) then
			held[#held + 1], bodies[#bodies + 1] = callback, requests[#requests].body
			return true
		end
	end
	client.experiments:tick(0)
	advance_seconds(client.config.http_timeout_seconds + 1)
	client.experiments:tick(0)
	assert_true(client.experiments.retry_after_ms ~= nil)
	advance_seconds(60)
	client.experiments:tick(0)
	assert_equal(#held, 2)
	assert_equal(bodies[1], bodies[2])
	held[1](nil, nil, { status = 200, response = extra_tests.sealed_answer(bodies[1]) })
	assert_nil(client.experiments.pending_exposure["exp-checkout"][1].sealed_fact, "timed-out callback won")
	held[2](nil, nil, { status = 200, response = extra_tests.sealed_answer(bodies[2]) })
	client.experiments:tick(0)
	assert_equal(#queued_events(client, "experiment_exposure"), 1)
end

function extra_tests.test_sealed_response_rejects_ambiguous_or_mismatched_values()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	client.experiments:tick(0)
	local body = extra_tests.sealed_answer(requests[#requests].body)
	local expected = { workspace_key = "workspace-test", app_key = "app-test", environment_key = "develop",
		event_name = "experiment_exposure", experiment_key = "exp-checkout", version_wire = "3", variant_key = "treatment" }
	local facts = require "shardpilot.experiment_facts"
	assert_true(facts.decode(body, expected) ~= nil, "valid response control")
	for _, bad in ipairs({
		body:gsub('"app_key":"app%-test"', '"app_key":"other-app"'),
		body:gsub('"app_key":', '"app_key":"app-test","app_key":'),
		body:gsub('"app_key":', '"app_\\u006bey":"app-test","app_key":'),
		body:gsub('"experiment_version":3', '"experiment_version":3.0'),
		body:gsub('"experiment_version":3', '"experiment_version":4'),
		body:gsub('"experiment_key":', '"subject_key":"forbidden","experiment_key":'),
		body:gsub('"event_name":"experiment_exposure"', '"event_name":"experiment_outcome"'),
		body:gsub('"props":{', '"props":{"outcome_value":1,'),
		body .. "x",
	}) do
		assert_nil(facts.decode(bad, expected), "invalid sealed response accepted")
	end
end

-- The published fact may grow. A member this release does not know, in the
-- fact or its props, and an attestation it does not know travel inside the
-- signed bytes; only the members the SDK reads are decoded for routing.
function extra_tests.sealed_open_expected(request_body)
	return { workspace_key = "workspace-test", app_key = "app-test", environment_key = "develop",
		event_name = "experiment_exposure", experiment_key = "exp-checkout", version_wire = "3",
		variant_key = "treatment", subject_key = json.decode(request_body).subject_key }
end

function extra_tests.test_sealed_response_accepts_additive_members()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	client.experiments:tick(0)
	local body = extra_tests.sealed_answer(requests[#requests].body)
	local expected = extra_tests.sealed_open_expected(requests[#requests].body)
	local facts = require "shardpilot.experiment_facts"
	assert_true(facts.decode(body, expected) ~= nil, "valid response control")
	for _, case in ipairs({
		{ (body:gsub('"event_id":', '"region":"eu-west","event_id":')), '"region":"eu-west"' },
		{ (body:gsub('"props":{', '"props":{"assignment_reason":"traffic",')), '"assignment_reason":"traffic"' },
		{ (body:gsub('"props":{', '"props":{"detail":{"a":{"b":{"c":{"d":[1,2]}}}},')), '"d":[1,2]' },
		{ (body:gsub('"client_attested"', '"device_attested"')), '"attestation":"device_attested"' },
		-- Props are nested, so an envelope member's name is an ordinary prop there.
		{ (body:gsub('"props":{', '"props":{"source":"server",')), '"source":"server"' },
	}) do
		local fact, err = facts.decode(case[1], expected)
		assert_true(fact ~= nil, "additive response refused: " .. tostring(err))
		assert_true(fact.raw:find(case[2], 1, true) ~= nil, "additive member left the signed bytes")
		assert_nil(fact.props.assignment_reason, "an unread member was decoded")
		assert_nil(fact.props.detail, "an unread member was decoded")
		assert_equal(fact.props.assignment_key, fixture_subject_fact_key)
	end
	local fact = facts.decode((body:gsub('"client_attested"', '"device_attested"')), expected)
	assert_equal(fact.props.attestation, "device_attested")
end

-- Openness stops where forwarding would change meaning: the published
-- contract never forwards a server_attested fact, the SDK owns the envelope
-- members it appends or strips, and the subject never reaches analytics.
function extra_tests.test_sealed_response_open_keeps_its_refusals()
	local client = extra_tests.application_client()
	client:apply_experiment_variant("exp-checkout")
	client.experiments:tick(0)
	local body = extra_tests.sealed_answer(requests[#requests].body)
	local expected = extra_tests.sealed_open_expected(requests[#requests].body)
	local subject = expected.subject_key
	assert_true(type(subject) == "string" and subject ~= "", "apply carried the subject")
	local facts = require "shardpilot.experiment_facts"
	assert_true(facts.decode(body, expected) ~= nil, "valid response control")
	for name, bad in pairs({
		server_attested = (body:gsub('"client_attested"', '"server_attested"')),
		empty_attestation = (body:gsub('"client_attested"', '""')),
		numeric_attestation = (body:gsub('"client_attested"', '7')),
		appended_anonymous_id = (body:gsub('"event_id":', '"anonymous_id":"other","event_id":')),
		appended_seal = (body:gsub('"event_id":', '"attestation_seal":"sps1.x.y","event_id":')),
		appended_case = (body:gsub('"event_id":', '"Session_Id":"other","event_id":')),
		stripped_user_id = (body:gsub('"event_id":', '"user_id":"player","event_id":')),
		stripped_scope = (body:gsub('"event_id":', '"workspace_id":"other","event_id":')),
		known_case = (body:gsub('"event_id":', '"EVENT_ID":"other","event_id":')),
		fact_subject_name = (body:gsub('"event_id":', '"subject_key":"forbidden","event_id":')),
		escaped_subject_name = (body:gsub('"props":{', '"props":{"subject_\\u006bey":"forbidden",')),
		subject_in_props = (body:gsub('"props":{', '"props":{"note":' .. json.encode(subject) .. ',')),
		subject_nested = (body:gsub('"event_id":', '"trace":{"who":["x' .. subject .. 'y"]},"event_id":')),
		subject_as_name = (body:gsub('"props":{', '"props":{' .. json.encode(subject) .. ':1,')),
		outcome_on_exposure = (body:gsub('"props":{', '"props":{"outcome_key":"purchase",')),
	}) do
		assert_nil(facts.decode(bad, expected), "open decoder accepted " .. name)
	end
end

-- End to end: an apply answer carrying additive members seals the record and
-- forwards the members inside the signed bytes, instead of deferring the
-- occurrence on every retry.
function extra_tests.test_sealed_additive_members_reach_the_wire()
	local client = extra_tests.application_client()
	local diagnostics = {}
	client.experiments.diagnose = function(_, status, code)
		diagnostics[#diagnostics + 1] = tostring(status) .. ":" .. tostring(code)
	end
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	responder = function(url, _, callback)
		if url:find("/experiments/exposures", 1, true) then
			local answer = extra_tests.sealed_answer(requests[#requests].body)
				:gsub('"event_id":', '"region":"eu-west","event_id":')
				:gsub('"props":{', '"props":{"detail":{"a":{"b":{"c":{"d":[1,2]}}}},')
				:gsub('"client_attested"', '"device_attested"')
			callback(nil, nil, { status = 200, response = answer })
			return true
		end
	end
	client.experiments:tick(0)
	assert_equal(table.concat(diagnostics, ","), "", "additive answer was deferred")
	local queued = queued_events(client, "experiment_exposure")
	assert_equal(#queued, 1, "additive answer did not seal the record")
	assert_nil(client.experiments.pending_exposure["exp-checkout"])
	assert_true(client:flush({ include_summaries = false }))
	local batch = requests[#requests].body
	for _, member in ipairs({ '"region":"eu-west"', '"d":[1,2]', '"attestation":"device_attested"' }) do
		assert_true(batch:find(member, 1, true) ~= nil, member .. " left the forwarded fact")
	end
	assert_true(not batch:find(client.experiments:current_subject_id(), 1, true), "subject reached analytics")
	local sent = json.decode(batch).events
	assert_equal(#sent, 1)
	assert_equal(sent[1].event_name, "experiment_exposure")
	assert_equal(sent[1].anonymous_id, client.anonymous_id)
end

-- The apply hop knows the subject it sent, so an answer that carries it is
-- deferred like any refused answer and never reaches analytics.
function extra_tests.test_sealed_answer_naming_the_subject_is_not_forwarded()
	local client = extra_tests.application_client()
	local diagnostics = {}
	client.experiments.diagnose = function(_, status, code)
		diagnostics[#diagnostics + 1] = tostring(status) .. ":" .. tostring(code)
	end
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	local subject = client.experiments:current_subject_id()
	responder = function(url, _, callback)
		if url:find("/experiments/exposures", 1, true) then
			local answer = extra_tests.sealed_answer(requests[#requests].body)
				:gsub('"props":{', '"props":{"note":' .. json.encode(subject) .. ',')
			callback(nil, nil, { status = 200, response = answer })
			return true
		end
	end
	client.experiments:tick(0)
	assert_equal(table.concat(diagnostics, ","), "fact_deferred:malformed_sealed_fact")
	assert_equal(#queued_events(client, "experiment_exposure"), 0, "an answer naming the subject was queued")
	assert_equal(#client.experiments.pending_exposure["exp-checkout"], 1, "the occurrence stays owed")
end

function extra_tests.test_apply_refusals_withdraw_their_fact_population()
	for _, sentinel in ipairs({ false, true }) do
		local restore = install_fake_sys_storage()
		local client = extra_tests.application_client()
		extra_tests.apply(client, "exp-checkout")
		assert_true(extra_tests.outcome(client, "exp-checkout", "score", 1))
		next_response_body = assignment_body({ experiment_key = "other" })
		assert_true(extra_tests.fetch_apply(client, "other", { age_band = "adult" }).ok)
		assert_true(client:persist())
		assert_true(client:track_exposure("exp-checkout"))
		responder = function(url, _, callback)
			if url:find("/experiments/exposures", 1, true) then
				callback(nil, nil, { status = sentinel and 403 or 409,
					response = sentinel and json.encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
						or json.encode({ error = { code = "not_assigned", message = "synthetic refusal", details = { { field = "reason", code = "age_ineligible", message = "synthetic age refusal" } } } }) })
				return true
			end
		end
		client.experiments:tick(0)
		assert_nil(client:experiment_variant("exp-checkout"))
		assert_nil(client.experiments.pending_exposure["exp-checkout"])
		for _, event in ipairs(client.queue.items) do
			assert_true(event.props == nil or event.props.experiment_key ~= "exp-checkout")
		end
		if sentinel then
			assert_nil(client:experiment_variant("other"))
			assert_equal(#queued_events(client, "experiment_exposure"), 0)
		else
			assert_equal(client:experiment_variant("other"), "treatment")
			assert_equal(#queued_events(client, "experiment_exposure"), 1)
		end
		storage.reset()
		local second = assert(sdk.new(config()))
		assert_nil(second:experiment_variant("exp-checkout"))
		local before = #requests
		advance_seconds(60)
		second:flush({ include_summaries = false })
		for j = before + 1, #requests do
			assert_true(not requests[j].body:find('"experiment_key":"exp-checkout"', 1, true), "refused fact replayed")
		end
		restore()
		storage.reset()
	end
end

-- ── a terminal assignment answer closes the key ──────────────────────────────

function extra_tests.closed_client(status)
	local client = granted_client()
	assert_true(client:session_start())
	next_status = 200
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment")
	next_status = status or 409
	next_response_body = "{}"
	return client, fetch(client, "exp-checkout")
end

function extra_tests.requests_for(experiment_key)
	local count = 0
	for _, request in ipairs(assignment_requests()) do
		if query_params(request.url).experiment_key == experiment_key then
			count = count + 1
		end
	end
	return count
end

function extra_tests.test_terminal_assignment_answer_closes_the_key()
	for _, status in ipairs({ 302, 307, 409, 410, 418, 422 }) do
		reset()
		local client, result = extra_tests.closed_client(status)
		assert_equal(result.ok, false)
		assert_equal(result.error, "http_" .. status)
		assert_equal(result.from_cache, false)
		assert_nil(client:experiment_variant("exp-checkout"),
			"status " .. status .. " must serve the host default")
		assert_nil(client:experiment_payload("exp-checkout"))
		local variant, err = client:apply_experiment_variant("exp-checkout")
		assert_nil(variant, "a closed key records no application")
		assert_equal(err, "no_assignment")
		local exposed, exposure_err = client:track_exposure("exp-checkout")
		assert_equal(exposed, false, "a closed key records no exposure")
		assert_equal(exposure_err, "no_assignment")
	end
end

function extra_tests.test_closed_key_records_no_outcome()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:apply_experiment_variant("exp-checkout"), "treatment")
	assert_true(client:track_outcome("exp-checkout", "score", 1))
	next_status = 409
	next_response_body = "{}"
	fetch(client, "exp-checkout")
	local ok, err = client:track_outcome("exp-checkout", "score", 2)
	assert_equal(ok, false, "an outcome is not credited to a closed experiment")
	assert_equal(err, "no_assignment")
end

function extra_tests.test_closed_key_serves_no_stale_assignment()
	reset()
	local client = extra_tests.closed_client(409)
	for _, case in ipairs({ { 503, "transient_503" }, { 0, "http_0" }, { 408, "transient_408" },
		{ 200, "malformed_response" }, { 204, "http_204" } }) do
		next_status = case[1]
		next_response_body = case[1] == 200 and "not json" or nil
		local result = fetch(client, "exp-checkout")
		assert_equal(result.ok, false, case[2] .. " must not serve a closed key")
		assert_equal(result.from_cache, false)
		assert_equal(result.error, case[2])
		assert_nil(client:experiment_variant("exp-checkout"))
	end
	local saved_request = http.request
	http.request = nil
	local offline = fetch(client, "exp-checkout")
	http.request = saved_request
	assert_equal(offline.ok, false, "no transport must not serve a closed key")
	assert_equal(offline.error, "http_unavailable")
end

function extra_tests.test_closed_key_is_not_probed_by_the_cadence()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	next_response_body = assignment_body({ experiment_key = "exp-banner" })
	fetch(client, "exp-banner")
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	next_status = 409
	next_response_body = "{}"
	fetch(client, "exp-checkout")
	local closed_before = extra_tests.requests_for("exp-checkout")
	local open_before = extra_tests.requests_for("exp-banner")
	next_status = 200
	next_response_body = assignment_body({ experiment_key = "exp-banner" })
	advance_seconds(400)
	client:update(0.016)
	assert_true(extra_tests.requests_for("exp-banner") > open_before, "an open key keeps revalidating")
	assert_equal(extra_tests.requests_for("exp-checkout"), closed_before,
		"a closed key is not probed until an explicit fetch or the next session")
	assert_equal(client:experiment_variant("exp-banner"), "treatment", "closure is per key")
	assert_nil(client:experiment_variant("exp-checkout"))
end

function extra_tests.test_successful_refetch_reopens_the_key()
	reset()
	local client = extra_tests.closed_client(422)
	next_status = 200
	next_response_body = assignment_body()
	local result = fetch(client, "exp-checkout")
	assert_true(result.ok, result.error)
	assert_equal(client:experiment_variant("exp-checkout"), "treatment", "a 200 reopens the key")
	next_status = 503
	next_response_body = nil
	local stale = fetch(client, "exp-checkout")
	assert_true(stale.ok, "a reopened key serves its cache on a transient failure")
	assert_equal(stale.from_cache, true)
	local before = extra_tests.requests_for("exp-checkout")
	next_status = 200
	next_response_body = assignment_body()
	advance_seconds(400)
	client:update(0.016)
	assert_true(extra_tests.requests_for("exp-checkout") > before, "a reopened key revalidates again")

	reset()
	client = extra_tests.closed_client(409)
	next_status = 200
	next_response_body = not_assigned_body("targeting_unmatched")
	fetch(client, "exp-checkout")
	next_response_body = assignment_body()
	fetch(client, "exp-checkout")
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"a not-assigned answer settles the key, and a later assignment serves")
end

function extra_tests.test_closure_lasts_for_the_session()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	fetch(client, "exp-checkout", { age_band = "adult" })
	next_status = 409
	next_response_body = "{}"
	fetch(client, "exp-checkout", { age_band = "adult" })
	assert_nil(client:experiment_variant("exp-checkout"))
	local next_session = assert(sdk.restart(client, config()))
	restore()
	assert_equal(next_session:experiment_variant("exp-checkout"), "treatment",
		"the record is kept, so the next session serves it again")
end

function extra_tests.test_non_200_success_status_keeps_serving()
	for _, status in ipairs({ 201, 204 }) do
		reset()
		local client, result = extra_tests.closed_client(status)
		assert_equal(result.ok, false)
		assert_equal(result.error, "http_" .. status)
		assert_equal(client:experiment_variant("exp-checkout"), "treatment",
			"a 2xx is not a terminal answer and does not close the key")
	end
end

function extra_tests.test_stale_terminal_answer_cannot_close_the_key()
	reset()
	local client = granted_client()
	assert_true(client:session_start())
	local held = {}
	local saved_request = http.request
	http.request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers }
		held[#held + 1] = callback
	end
	client:fetch_experiment_assignment("exp-checkout")
	client:fetch_experiment_assignment("exp-checkout")
	http.request = saved_request
	held[2](nil, nil, { status = 200, response = assignment_body() })
	held[1](nil, nil, { status = 409, response = "{}" })
	assert_equal(client:experiment_variant("exp-checkout"), "treatment",
		"an answer older than a settled one does not close the key")
end

function extra_tests.test_unanswered_age_declaration_keeps_synthetic_fact_keys()
	local failures = {}
	for _, status in ipairs({ 401, 403 }) do
		for _, source in ipairs({ "stored", "unwritten" }) do
			reset()
			local restore, _, state = install_fake_sys_storage()
			local client
			local ok, err = pcall(function()
				client = granted_client({ app_key = "exposure-app" })
				client:set_consent(true)
				assert_true(client:session_start())
				next_response_body = extra_tests.synthetic_body(source == "stored", 1)
				client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
				if source == "unwritten" then
					state.fail_save = fail_experiment_saves
					next_response_body = extra_tests.synthetic_body(true, 2)
					client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
				end
				extra_tests.apply(client, "exposure-banner")
				assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
				state.fail_save = nil
				local stored = extra_tests.durable_entry(client, "exposure-banner")
				assert_true(stored and stored.assignment_unit == "synthetic_subject_key" and stored.version == 1,
					"the older synthetic assignment is stored")
				assert_true((stored.subject_fact_key ~= nil) == (source == "stored"),
					"only the stored-key control persists its fact key")
				local fact_key = extra_tests.age_fact_key()
				local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
				assert_true(exposures == 1 and outcomes == 1, "the synthetic application has two queued facts")
				next_status = status
				next_response_body = json.encode({ error = "unauthorized" })
				client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
				next_status = 200
				assert_true(client.experiments.auth_blocked, "the declaration ends through its auth latch")
				exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
				print(("synthetic-age-control status=%d source=%s setup=PASS queued-before=2 queued-after=%d")
					:format(status, source, exposures + outcomes))
				assert_equal(exposures + outcomes, 2, "the synthetic application's facts must remain")
			end)
			if client then client:shutdown() end
			restore()
			storage.reset()
			if not ok then failures[#failures + 1] = tostring(err) end
		end
	end
	assert_equal(#failures, 0, table.concat(failures, "\n"))
end

function extra_tests.test_unanswered_age_declaration_keeps_captured_key_over_stored_synthetic()
	local failures = {}
	for _, status in ipairs({ 401, 403 }) do
		reset()
		local restore, _, state = install_fake_sys_storage()
		local client
		local ok, err = pcall(function()
			client = granted_client({ app_key = "exposure-app" })
			client:set_consent(true)
			assert_true(client:session_start())
			next_response_body = extra_tests.synthetic_body(false, 1)
			local result
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil,
				function(value) result = value end)
			assert_true(result and result.assigned, "the synthetic assignment installs")
			local stored = extra_tests.durable_entry(client, "exposure-banner")
			assert_true(stored and stored.assignment_unit == "synthetic_subject_key"
				and stored.subject_fact_key == nil, "the stored synthetic entry has no fact key")
			extra_tests.admit(client, "exposure-other")
			assert_true(extra_tests.outcome(client, "exposure-other", "score", 1))
			state.fail_save = fail_experiment_saves
			extra_tests.admit_republished(client)
			assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
			state.fail_save = nil
			local fact_key = extra_tests.republished_fact_key
			local exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
			assert_true(exposures == 1 and outcomes == 1, "the unpersisted client-id assignment has two queued facts")
			stored = extra_tests.durable_entry(client, "exposure-banner")
			assert_true(stored and stored.assignment_unit == "synthetic_subject_key" and stored.version == 1,
				"the failed write leaves the older synthetic entry stored")
			assert_true(not extra_tests.disk_history(client, "exposure-banner")[fact_key],
				"the captured key is not in durable history")
			assert_equal(extra_tests.owed_count(client, "exposure-banner"), 0,
				"no owed exposure snapshot carries the captured key")
			next_status = status
			next_response_body = json.encode({ error = "unauthorized" })
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil,
				function(value) result = value end)
			next_status = 200
			assert_true(result and not result.ok and client.experiments.auth_blocked,
				"the declaring request closes through its auth latch")
			assert_nil(client.experiments.entries["exposure-banner"], "the live client-id entry is gone")
			stored = extra_tests.durable_entry(client, "exposure-banner")
			assert_true(stored and stored.assignment_unit == "synthetic_subject_key" and stored.version == 1,
				"the synthetic assignment remains stored")
			local other_exposures, other_outcomes = extra_tests.count_facts(client.queue.items, "exposure-other")
			assert_true(other_exposures == 1 and other_outcomes == 1, "another experiment's facts remain queued")
			exposures, outcomes = extra_tests.count_facts(client.queue.items, "exposure-banner", fact_key)
			print(("captured-age-key status=%d setup=PASS synthetic-kept=PASS other-facts=2 queued-before=2 queued-after=%d")
				:format(status, exposures + outcomes))
			assert_equal(exposures + outcomes, 0, "captured client-id facts survive the unanswered declaration")
		end)
		if client then client:shutdown() end
		restore()
		storage.reset()
		if not ok then failures[#failures + 1] = tostring(err) end
	end
	assert_equal(#failures, 0, table.concat(failures, "\n"))
end

function extra_tests.test_pending_age_declaration_survives_process_death()
	local passed, failed, errors = 0, 0, {}
	for _, case in ipairs({
		{ name = "adult crash control", age = "adult", keep = true },
		{ name = "synthetic crash control", age = "under_threshold", keep = true, synthetic = true },
		{ name = "foreign cache owner control", age = "under_threshold", foreign = true },
		{ name = "under-threshold graceful control", age = "under_threshold", graceful = true },
		{ name = "under-threshold process death", age = "under_threshold" },
		{ name = "unknown process death", age = "unknown" },
	}) do
		local restore
		local ok, err = pcall(function()
			local client
			if case.synthetic then
				client, restore = extra_tests.age_client({ spool_enabled = true })
				assert_true(client:session_start())
				next_response_body = extra_tests.served_age_golden():gsub('"assignment_unit":"client_id"', '"assignment_unit":"synthetic_subject_key"', 1)
				local admitted
				client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function(value) admitted = value end)
				assert_true(admitted and admitted.assigned, "setup: synthetic assignment admitted")
				extra_tests.apply(client, "exposure-banner")
				assert_true(extra_tests.outcome(client, "exposure-banner", "score", 1))
			else
				client, restore = extra_tests.applied_scene({ spool_enabled = true })
			end
			assert_true(client:persist(), "setup: accepted facts persist before declaration")
			local disk_exposures, disk_outcomes = extra_tests.disk_facts(client, "exposure-banner")
			assert_equal(disk_exposures + disk_outcomes, 2, "setup: two durable accepted facts")
			local cached = extra_tests.durable_entry(client, "exposure-banner")
			assert_true(cached ~= nil and cached.assignment_unit == (case.synthetic and "synthetic_subject_key" or "client_id"), "setup: durable assignment kind")
			assert_true(client:experiment_variant("exposure-banner") ~= nil, "setup: adult serves before declaration")
			local foreign_scope
			if case.foreign then
				local record = storage.load_experiments(client.config)
				foreign_scope = require("shardpilot.experiments").build_scope(client.config.workspace_id, "other-environment", client.experiments:current_subject_id(), client.config.app_url, client.config.publishable_key)
				record.scope = foreign_scope
				assert_true(storage.save_experiments(client.config, record), "setup: another context owns durable cache")
			end
			local callbacks, held = 0, {}
			responder = function(url, _, callback)
				if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
				return false
			end
			client:fetch_experiment_assignment_with_age_band("exposure-banner", case.age, nil, function() callbacks = callbacks + 1 end)
			assert_equal(#held, 1, "setup: real assignment fetch held")
			assert_equal(callbacks, 0, "setup: no assignment answer")
			if case.foreign then
				local record = storage.load_experiments(client.config)
				assert_equal(record and record.scope, foreign_scope, "arming a declaration must preserve foreign cache ownership")
			end
			if not case.keep then assert_nil(client:experiment_variant("exposure-banner"), "non-adult in-flight stops serving") end
			if case.graceful then assert_true(client:shutdown(), "control: graceful shutdown completes") end
			-- Discard the process without invoking any callback or shutdown in crash cases.
			client = nil; held = nil; responder = nil; storage.reset()
			local relaunch = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true })))
			local variant = relaunch:experiment_variant("exposure-banner")
			print("pending declaration scene: " .. case.name .. " restored=" .. tostring(variant))
			if case.keep then assert_true(variant ~= nil, "adult pending declaration must preserve adult cache")
			else assert_nil(variant, "unanswered non-adult declaration must survive process death") end
			disk_exposures, disk_outcomes = extra_tests.disk_facts(relaunch, "exposure-banner")
			assert_equal(disk_exposures + disk_outcomes, case.keep and 2 or 0, "restart durable facts follow the declaration")
		end)
		responder = nil
		if restore then restore() end
		storage.reset()
		if ok then passed = passed + 1 else failed = failed + 1; errors[#errors + 1] = case.name .. ": " .. tostring(err) end
	end
	print(string.format("pending declaration total: %d pass, %d fail", passed, failed))
	assert_equal(failed, 0, table.concat(errors, "\n"))
end

function extra_tests.test_pending_declaration_marker_read_fails_closed()
	local passed, failed, errors = 0, 0, {}
	for _, mode in ipairs({ "unreadable", "invalid", "empty", "disabled" }) do
		local restore
		local ok, err = pcall(function()
			local prior
			if mode == "disabled" then
				reset(); restore = install_fake_sys_storage(); seed_granted_consent()
			else
				prior, restore = extra_tests.applied_scene({ spool_enabled = true })
				assert_true(prior:persist(), "setup: accepted adult facts persist")
				if mode ~= "empty" then
					local held = {}
					responder = function(url, _, callback)
						if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
						return false
					end
					prior:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
					assert_equal(#held, 1, "setup: unanswered declaration witness")
					responder = nil
				end
			end
			local original_load, reads = sys.load, 0
			sys.load = function(path)
				if path:sub(-#"-experiments-clear") == "-experiments-clear" then
					reads = reads + 1
					if mode == "unreadable" or mode == "disabled" then error("synthetic marker read failure") end
					if mode == "invalid" then return { declarations = { version = "invalid" } } end
					return {}
				end
				return original_load(path)
			end
			prior = nil; storage.reset()
			local client = assert(sdk.new(config({ app_key = "exposure-app", experiments_enabled = mode ~= "disabled", spool_enabled = true })))
			if mode == "unreadable" or mode == "invalid" then
				assert_nil(client:experiment_variant("exposure-banner"), "ambiguous witness cannot restore an adult assignment")
				local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
				assert_equal(exposures + outcomes, 0, "ambiguous witness cannot replay accepted experiment facts")
				assert_true(reads > 0, "real marker read ran")
			elseif mode == "empty" then
				assert_true(client:experiment_variant("exposure-banner") ~= nil, "empty marker preserves a healthy adult cache")
				local exposures, outcomes = extra_tests.disk_facts(client, "exposure-banner")
				assert_equal(exposures + outcomes, 2, "empty marker preserves healthy accepted facts")
			else
				assert_nil(client.experiments, "disabled consumer remains dark")
				assert_equal(reads, 0, "a fresh disabled launch never reads experimental state")
			end
		end)
		responder = nil
		if restore then restore() end
		storage.reset()
		if ok then passed = passed + 1 else failed = failed + 1; errors[#errors + 1] = mode .. ": " .. tostring(err) end
	end
	print(string.format("declaration marker-read total: %d pass, %d fail", passed, failed))
	assert_equal(failed, 0, table.concat(errors, "\n"))
end

function extra_tests.test_pending_declaration_cache_drop_failure_keeps_witness()
	local client, restore = extra_tests.applied_scene({ spool_enabled = true })
	local ok, err = pcall(function()
		assert_true(client:persist(), "setup: accepted facts persist")
		local save = sys.save
		sys.save = function(path, record)
			if path:sub(-#"-experiments") == "-experiments" then return false end
			return save(path, record)
		end
		local answer = extra_tests.declare_unconfirmed(client)
		assert_true(answer ~= nil, "setup: unanswered declaration completes")
		assert_true(client.experiments:has_owed_durable_sync(), "cache drop is still owed")
		assert_true(extra_tests.durable_entry(client, "exposure-banner") ~= nil, "setup: failed drop leaves the old cached assignment")
		sys.save = save
		client = nil; storage.reset()
		local relaunch = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true })))
		assert_nil(relaunch:experiment_variant("exposure-banner"), "healed relaunch must not revive the old adult cache")
	end)
	restore(); storage.reset()
	assert_true(ok, tostring(err))
	print("declaration cache-drop-failure control: PASS")
end

function extra_tests.test_pending_declaration_disabled_relaunch_filters_facts()
	local client, restore = extra_tests.applied_scene({ spool_enabled = true })
	local ok, err = pcall(function()
		assert_true(client:track("declaration_host_control", { fixture = true }))
		assert_true(client:persist(), "setup: accepted facts and unrelated host event persist")
		local held = {}
		responder = function(url, _, callback)
			if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
			return false
		end
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
		assert_equal(#held, 1, "setup: declaration remains unanswered")
		client = nil; held = nil; responder = nil; storage.reset()
		local relaunch = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = false })))
		assert_nil(relaunch.experiments, "disabled launch must not construct the experiment consumer")
		local exposures, outcomes = extra_tests.disk_facts(relaunch, "exposure-banner")
		assert_equal(exposures + outcomes, 0, "disabled relaunch must not replay facts withdrawn by the pending declaration")
		local hosts = 0
		for _, event in ipairs(storage.load_spool(relaunch.config) or {}) do
			if event.event_name == "declaration_host_control" then hosts = hosts + 1 end
		end
		assert_equal(hosts, 1, "unrelated host event remains durable")
	end)
	responder = nil; restore(); storage.reset()
	assert_true(ok, tostring(err))
	print("declaration disabled-relaunch control: PASS")
end

function extra_tests.test_pending_declaration_marker_sections_are_independent()
	local passed, failed, errors = 0, 0, {}
	for _, mode in ipairs({ "save_global", "retire_global", "save_declaration" }) do
		local client, restore = extra_tests.applied_scene({ spool_enabled = true })
		local ok, err = pcall(function()
			assert_true(client:persist(), "setup: adult facts persist")
			local scope = client.experiments:scope_for(client.experiments:current_subject_id())
			local foreign_scope = require("shardpilot.experiments").build_scope(client.config.workspace_id,
				"other-environment", client.experiments:current_subject_id(), client.config.app_url, client.config.publishable_key)
			local stamp = require("shardpilot.clock").unix_ms() + 10000
			if mode == "save_declaration" then assert_true(storage.save_experiments_clear(client.config, stamp, scope)) end
			local held = {}
			responder = function(url, _, callback)
				if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
				return false
			end
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
			assert_equal(#held, 1, "setup: non-adult declaration remains pending")
			if mode == "save_declaration" then
				client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
				assert_equal(#held, 2, "setup: explicit adult declaration retires only its witness")
			else
				assert_true(storage.save_experiments_clear(client.config, stamp, foreign_scope))
				if mode == "retire_global" then assert_true(storage.clear_experiments_clear(client.config)) end
			end
			responder = nil; client = nil; held = nil; storage.reset()
			local relaunched = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true })))
			assert_nil(relaunched:experiment_variant("exposure-banner"), "the independent surviving witness must block the old cache")
			local exposures, outcomes = extra_tests.disk_facts(relaunched, "exposure-banner")
			assert_equal(exposures + outcomes, 0, "the independent surviving witness must block old accepted facts")
		end)
		responder = nil; restore(); storage.reset()
		if ok then passed = passed + 1 else failed = failed + 1; errors[#errors + 1] = mode .. ": " .. tostring(err) end
	end
	print(string.format("declaration record-section total: %d pass, %d fail", passed, failed))
	assert_equal(failed, 0, table.concat(errors, "\n"))
end

function extra_tests.test_pending_declaration_disabled_relaunch_keeps_retired_subject_facts()
	for _, fail_retirement in ipairs({ false, true }) do
	local client, restore = extra_tests.applied_scene({ spool_enabled = true })
	local ok, err = pcall(function()
		assert_true(client:persist())
		local original = client.experiments:current_subject_id()
		local original_scope = client.experiments:scope_for(original)
		local requests_seen, held = 0, {}
		responder = function(url, _, callback)
			if not url:find("/runtime/experiments/assignment", 1, true) then return false end
			requests_seen = requests_seen + 1
			if requests_seen == 1 then
				callback(nil, nil, { status = 400, response = json.encode({ error = { code = "subject_id_invalid", message = "synthetic subject refusal" } }) })
			else held[#held + 1] = callback end
			return true
		end
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
		assert_equal(requests_seen, 2, "setup: real grammar rejection re-mints and retries")
		assert_equal(#held, 1, "setup: retry has no answer")
		assert_true(client.experiments:current_subject_id() ~= original, "setup: current subject changed")
		assert_true(client:persist(), "setup: persist lands the remint's old-scope drops")
		responder = nil; client = nil; held = nil; storage.reset()
		local relaunched = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = false })))
		assert_true(relaunched.experiments_client_id ~= original, "setup: the new subject was durably adopted")
		local exposures, outcomes = extra_tests.disk_facts(relaunched, "exposure-banner")
		assert_equal(exposures + outcomes, 2, "the retired subject's legitimate facts must remain")
		local before = assert(storage.load_experiment_declarations(relaunched.config))
		assert_true(before[original_scope] ~= nil, "setup: old witness remains while its facts are live")
		local cached = storage.load_experiments(relaunched.config)
		assert_true(not cached or cached.scope ~= original_scope or cached.entries["exposure-banner"] == nil,
			"setup: the actual remint removed the retired cached assignment")
		local save = sys.save
		sys.save = function(path, record)
			if fail_retirement and path:sub(-#"-experiments-clear") == "-experiments-clear" then return false end
			return save(path, record)
		end
		local from = #requests
		assert_true(relaunched:flush({ include_summaries = false }))
		exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
		assert_equal(exposures + outcomes, 2, "the legitimate old facts really reach the scripted transport")
		if fail_retirement then
			local saved, reason = relaunched:persist()
			assert_true(not saved and reason == "experiments_pending", "a failed retirement remains owed")
			assert_true(storage.load_experiment_declarations(relaunched.config)[original_scope] ~= nil,
				"failed cleanup leaves the durable witness intact")
			sys.save = save
			assert_true(relaunched:persist(), "healed cleanup is retried by persist")
		end
		local after = assert(storage.load_experiment_declarations(relaunched.config))
		assert_nil(after[original_scope], "the retired witness must leave after its last fact and cached assignment are gone")
	end)
	responder = nil; restore(); storage.reset()
	assert_true(ok, tostring(err))
	end
	print("declaration retired-subject rollback controls: 2 PASS")
end

function extra_tests.test_pending_declaration_disabled_rewrite_creates_no_new_record()
	local client, restore = extra_tests.applied_scene({ spool_enabled = true })
	local ok, err = pcall(function()
		assert_true(client:persist())
		local held = {}
		responder = function(url, _, callback)
			if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
			return false
		end
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
		assert_equal(#held, 1, "setup: real pending declaration")
		local save, debt_writes = sys.save, 0
		sys.save = function(path, record)
			if path:sub(-#"-spool") == "-spool" then return false end
			if path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn" then debt_writes = debt_writes + 1 end
			return save(path, record)
		end
		responder = nil; client = nil; held = nil; storage.reset()
		local relaunched = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = false })))
		assert_nil(relaunched.experiments, "rollback remains dark")
		assert_true(relaunched.spool_rewrite_pending, "setup: durable rewrite really failed")
		local from = #requests
		relaunched:flush({ include_summaries = false })
		local exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
		assert_equal(exposures + outcomes, 0, "withdrawn facts cannot escape a failed rollback rewrite")
		assert_equal(debt_writes, 0, "a disabled launch must use its existing witness without creating a debt record")
		sys.save = save
		relaunched:flush({ include_summaries = false })
		assert_true(relaunched:persist(), "healed rollback rewrite converges on its flush cadence")
		exposures, outcomes = extra_tests.disk_facts(relaunched, "exposure-banner")
		assert_equal(exposures + outcomes, 0, "healed file contains no withdrawn facts")
	end)
	responder = nil; restore(); storage.reset()
	assert_true(ok, tostring(err))
	print("declaration rollback rewrite allocation control: PASS")
end

function extra_tests.test_pending_declaration_failed_marker_writes_stay_owed()
	local passed, failed, errors = 0, 0, {}
	for _, mode in ipairs({ "arm", "retire" }) do
		local client, restore = extra_tests.applied_scene({ spool_enabled = true })
		local ok, err = pcall(function()
			assert_true(client:persist())
			local save, fail_marker = sys.save, mode == "arm"
			sys.save = function(path, record)
				if fail_marker and path:sub(-#"-experiments-clear") == "-experiments-clear" then return false end
				return save(path, record)
			end
			local held = {}
			responder = function(url, _, callback)
				if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
				return false
			end
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
			assert_equal(#held, 1, "setup: real declaration in flight")
			if mode == "retire" then
				fail_marker = true
				held[1](nil, nil, { status = 503, response = extra_tests.unavailable_body })
			end
			local saved, reason = client:persist()
			assert_true(not saved and reason == "experiments_pending", "failed witness writes cannot report a safe persist")
			fail_marker = false
			assert_true(client:persist(), "healed witness write converges")
			responder = nil; client = nil; held = nil; storage.reset()
			local relaunched = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true })))
			assert_nil(relaunched:experiment_variant("exposure-banner"), "healed recovery must not revive the old adult cache")
		end)
		responder = nil; restore(); storage.reset()
		if ok then passed = passed + 1 else failed = failed + 1; errors[#errors + 1] = mode .. ": " .. tostring(err) end
	end
	print(string.format("declaration write-failure total: %d pass, %d fail", passed, failed))
	assert_equal(failed, 0, table.concat(errors, "\n"))
end

function extra_tests.test_pending_declaration_disabled_relaunch_keeps_foreign_scope_facts()
	for _, missing_url in ipairs({ false, true }) do
		for _, component in ipairs({ "workspace", "environment", "origin", "credential" }) do
			local client, restore = extra_tests.applied_scene({ spool_enabled = true })
			local ok, err = pcall(function()
				assert_true(client:persist())
				local c, subject = client.config, client.experiments:current_subject_id()
				local scope = experiments.build_scope(
					component == "workspace" and "other-workspace" or c.workspace_id,
					component == "environment" and "other-environment" or c.environment_id,
					subject, component == "origin" and "http://localhost:18082" or c.app_url,
					component == "credential" and "synthetic-other-credential" or c.publishable_key)
				assert_true(scope ~= client.experiments:scope_for(subject), "setup: actual foreign cache scope")
				local entry = assert(extra_tests.durable_entry(client, "exposure-banner"))
				assert_true(storage.save_experiment_declarations(c, {
					[scope] = { ["exposure-banner"] = { fact_keys = { entry.subject_fact_key } } }
				}))
				client = nil; storage.reset()
				local rollback = config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = false, remote_config_enabled = false })
				if missing_url then rollback.app_url = nil end
				local relaunched = assert(sdk.new(rollback))
				local expected = missing_url and component == "origin" and 0 or 2
				local exposures, outcomes = extra_tests.disk_facts(relaunched, "exposure-banner")
				assert_equal(exposures + outcomes, expected, expected == 2
					and "a foreign " .. component .. " witness cannot withdraw this scope's facts"
					or "an omitted assignment origin cannot disprove its witness")
				local from = #requests
				assert_true(relaunched:flush({ include_summaries = false }))
				exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
				assert_equal(exposures + outcomes, expected, "only facts outside the matching known scope reach the transport")
			end)
			responder = nil; restore(); storage.reset()
			assert_true(ok, tostring(err))
		end
	end
	print("declaration foreign-scope rollback controls: 8 PASS")
end

function extra_tests.test_pending_declaration_unreadable_spool_keeps_witness()
	for _, enabled in ipairs({ true, false }) do
		local client, restore = extra_tests.applied_scene({ spool_enabled = true })
		local ok, err = pcall(function()
			assert_true(client:persist())
			local scope = client.experiments:scope_for(client.experiments:current_subject_id())
			local held = {}
			responder = function(url, _, callback)
				if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
				return false
			end
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
			assert_equal(#held, 1, "setup: real pending fetch")
			local load, blocked_reads = sys.load, 0
			sys.load = function(path)
				if path:sub(-#"-spool") == "-spool" then blocked_reads = blocked_reads + 1; error("synthetic spool read failure") end
				return load(path)
			end
			responder = nil; client = nil; held = nil; storage.reset()
			local blind = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = enabled })))
			assert_true(blocked_reads > 0, "setup: the actual spool read failed")
			assert_true(storage.load_experiment_declarations(blind.config)[scope] ~= nil,
				"an unreadable spool cannot prove the witness settled")
			sys.load = load; blind = nil; storage.reset()
			local healed = assert(sdk.new(config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = enabled })))
			assert_nil(healed:experiment_variant("exposure-banner"))
			local exposures, outcomes = extra_tests.disk_facts(healed, "exposure-banner")
			assert_equal(exposures + outcomes, 0, "the retained witness withdraws facts once the spool is readable")
			local from = #requests
			healed:flush({ include_summaries = false })
			exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
			assert_equal(exposures + outcomes, 0, "nothing withdrawn escapes the healed launch")
		end)
		responder = nil; restore(); storage.reset()
		assert_true(ok, tostring(err))
	end
	print("declaration unreadable-spool recovery controls: 2 PASS")
end

function extra_tests.test_pending_declaration_disabled_without_assignment_configuration()
	local client, restore = extra_tests.applied_scene({ spool_enabled = true })
	local ok, err = pcall(function()
		assert_true(client:persist())
		local held = {}
		responder = function(url, _, callback)
			if url:find("/runtime/experiments/assignment", 1, true) then held[#held + 1] = callback; return true end
			return false
		end
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
		assert_equal(#held, 1, "setup: the declaration is really in flight")
		local rollback = config({ app_key = "exposure-app", spool_enabled = true, experiments_enabled = false, remote_config_enabled = false })
		rollback.app_url = nil
		responder = nil; client = nil; held = nil; storage.reset()
		local relaunched = assert(sdk.new(rollback))
		assert_nil(relaunched.experiments, "rollback has no experiment consumer")
		local exposures, outcomes = extra_tests.disk_facts(relaunched, "exposure-banner")
		assert_equal(exposures + outcomes, 0, "rollback without an assignment URL must still honor the durable witness")
		local from = #requests
		relaunched:flush({ include_summaries = false })
		exposures, outcomes = extra_tests.delivered_facts(from, "exposure-banner")
		assert_equal(exposures + outcomes, 0, "the withdrawn facts must not reach the transport")
	end)
	responder = nil; restore(); storage.reset()
	assert_true(ok, tostring(err))
	print("declaration unconfigured rollback control: PASS")
end

-- Controlled assignment replies exercise original host-call order.
function extra_tests.hold_assignments()
	local held = {}
	responder = function(url, _, callback)
		if url:find("/runtime/experiments/assignment", 1, true) then
			held[#held + 1] = callback; return true
		end
		return false
	end
	return held
end
function extra_tests.reply_assignment(held, index, status, body)
	assert_true(held[index] ~= nil, "the request reached transport")
	held[index](nil, nil, { status = status, response = body })
end

function extra_tests.test_host_grammar_retry_keeps_original_order()
	local check, verify = extra_tests.checklist()
	for _, late_refusal in ipairs({ false, true }) do
		local client, restore = extra_tests.age_client()
		extra_tests.admit(client)
		local held = extra_tests.hold_assignments()
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
		client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
		assert_equal(#held, 2)
		local latest_host = client.experiments.host_fetch["exposure-banner"]
		if late_refusal then extra_tests.reply_assignment(held, 2, 503, extra_tests.unavailable_body) end
		extra_tests.reply_assignment(held, 1, 400, json.encode({ error = { code = "subject_id_invalid" } }))
		if not late_refusal then
			assert_equal(#held, 3, "the grammar retry was dispatched")
			local kept_host = client.experiments.host_fetch["exposure-banner"] == latest_host
			extra_tests.reply_assignment(held, 2, 503, extra_tests.unavailable_body)
			assert_nil(client:experiment_variant("exposure-banner"), "the declaration withdrew")
			extra_tests.reply_assignment(held, 3, 200, extra_tests.served_age_golden())
			check(client:experiment_variant("exposure-banner") == nil, "an older adult retry revived the assignment")
			check(kept_host, "an older retry replaced the newer host request's ownership")
		else
			check(#held == 2 and not client.experiments.reminted, "a fenced grammar refusal retried")
		end
		responder = nil; client:finish_teardown(); restore(); storage.reset()
	end
	verify("host grammar retry order")
end

function extra_tests.test_pending_declaration_preserves_synthetic_against_older_adult()
	local check, verify = extra_tests.checklist()
	for _, latched in ipairs({ false, true }) do
		for _, kind in ipairs({ "adult", "age_ineligible", "kill_switch", "404", "terminal" }) do
			local client, restore = extra_tests.age_client()
			next_response_body = extra_tests.synthetic_body()
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
			assert_equal(client:experiment_variant("exposure-banner"), "control")
			local held = extra_tests.hold_assignments()
			local adult
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function(result) adult = result end)
			client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
			if latched then
				client:fetch_experiment_assignment("other", nil, function() end)
				extra_tests.reply_assignment(held, 3, 401, "{}")
				assert_true(client.experiments.auth_blocked, "plane-wide authority still latches")
			end
			local status = kind == "404" and 404 or kind == "terminal" and 409 or 200
			local body = kind == "adult" and extra_tests.served_age_golden()
				or (kind == "404" or kind == "terminal") and "{}" or extra_tests.refusal_body(kind)
			extra_tests.reply_assignment(held, 1, status, body)
			if kind == "adult" and not latched then assert_equal(adult.error, "superseded") end
			check(latched and client.experiments.auth_blocked
				or client:experiment_variant("exposure-banner") == "control",
				kind .. " removed the pending synthetic assignment")
			extra_tests.reply_assignment(held, 2, 503, extra_tests.unavailable_body)
			check(latched and client:experiment_variant("exposure-banner") == nil
				or not latched and client:experiment_variant("exposure-banner") == "control",
				kind .. " lost serving state after transient")
			local record = storage.load_experiments(client.config)
			check(record and record.entries["exposure-banner"]
				and record.entries["exposure-banner"].assignment_unit == "synthetic_subject_key",
				kind .. " removed the durable synthetic assignment")
			responder = nil; client:finish_teardown(); restore(); storage.reset()
		end
	end
	verify("synthetic assignment survives older per-key answers")
end

function extra_tests.test_plane_authority_outlives_key_fence()
	local check, verify = extra_tests.checklist()
	for _, kind in ipairs({ "401", "403", "sentinel", "stale_epoch" }) do
		reset()
		local restore = install_fake_sys_storage()
		local client = granted_client()
		for _, key in ipairs({ "plane-k", "plane-other" }) do
			next_response_body = assignment_body({ experiment_key = key })
			assert_true(fetch(client, key, { age_band = "adult" }).assigned)
		end
		local held = extra_tests.hold_assignments()
		client:fetch_experiment_assignment("plane-k", { age_band = "adult" }, function() end)
		if kind == "stale_epoch" then
			client:fetch_experiment_assignment("plane-other", nil, function() end)
			extra_tests.reply_assignment(held, 2, 401, "{}")
			assert_true(client.experiments.auth_blocked, "the intermediate response latches")
		end
		client:fetch_experiment_assignment("plane-k", { age_band = "adult" }, function() end)
		extra_tests.reply_assignment(held, #held, 200, assignment_body({ experiment_key = "plane-k", version = 4 }))
		assert_equal(client.experiments.entries["plane-k"].version, 4, "newer same-key success settled")
		assert_true(not client.experiments.auth_blocked, "the fresh answer authorizes again")
		local sentinel = kind == "sentinel" or kind == "stale_epoch"
		local status = kind == "401" and 401 or 403
		local body = sentinel and json.encode({ error = { code = "real_subjects_disabled" } }) or "{}"
		extra_tests.reply_assignment(held, 1, status, body)
		if kind == "stale_epoch" then
			local record = storage.load_experiments(client.config)
			check(not record or not record.entries["plane-other"], "stale-epoch sentinel left the covered durable entry")
			check(record and record.entries["plane-k"].version == 4, "sentinel clobbered the post-dispatch record")
		else
			check(client.experiments.auth_blocked, kind .. " did not latch the plane")
			check(client:experiment_variant("plane-other") == nil, kind .. " left another key serving")
		end
		responder = nil; client:finish_teardown(); restore(); storage.reset()
	end
	verify("plane authority after key settlement")
end

function extra_tests.test_adult_call_fences_an_older_refusal()
	local client, restore = extra_tests.age_client()
	extra_tests.admit(client)
	local held = extra_tests.hold_assignments()
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "under_threshold", nil, function() end)
	client:fetch_experiment_assignment_with_age_band("exposure-banner", "adult", nil, function() end)
	extra_tests.reply_assignment(held, 1, 200, extra_tests.refusal_body("age_ineligible"))
	assert_equal(client:experiment_variant("exposure-banner"), "control",
		"a refusal to a fetch older than the adult call is fenced")
	extra_tests.reply_assignment(held, 2, 200, extra_tests.served_age_golden())
	assert_equal(client:experiment_variant("exposure-banner"), "control", "the adult call's answer decides")
	responder = nil; client:finish_teardown(); restore(); storage.reset()
end

function extra_tests.test_declaration_diagnostic_reentry()
	local check, verify = extra_tests.checklist()
	for _, close in ipairs({ false, true }) do
		reset()
		local restore = install_fake_sys_storage()
		local client, entered, closed, after_close = nil, false, false, 0
		client = granted_client({ diagnostics = function(issue)
			if issue.code ~= "age_declaration_unconfirmed" or entered then return end
			entered = true
			if close then
				assert_true(client:bounded_shutdown(30, function(ok) closed = ok and not client.initialized end))
				assert_true(closed, "shutdown completed inside the diagnostic")
			else
				next_status, next_response_body = 200, assignment_body({ variant_key = "new-adult", version = 8 })
				assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
			end
		end })
		next_response_body = assignment_body()
		assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
		local save = sys.save
		sys.save = function(...)
			if closed then after_close = after_close + 1 end
			return save(...)
		end
		next_status, next_response_body = 503, "{}"
		fetch(client, "exp-checkout", { age_band = "under_threshold" })
		assert_true(entered, "the actual withdrawal reached the host diagnostic")
		if close then check(after_close == 0, "withdrawal persisted after completed teardown")
		else check(client:experiment_variant("exp-checkout") == "new-adult", "withdrawal removed the hook's newer assignment") end
		sys.save = save; client:finish_teardown(); restore(); storage.reset()
	end
	verify("declaration diagnostic reentry")
end

function extra_tests.test_close_keeps_housekeeping_without_revalidation()
	reset()
	local restore, _, state = install_fake_sys_storage()
	local client = granted_client()
	next_response_body = assignment_body()
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
	state.fail_save = fail_experiment_saves
	next_response_body = assignment_body({ version = 4, variant_key = "owed-refresh" })
	assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
	assert_true(next(client.experiments.durable_pending) ~= nil, "an actual failed cache write is owed")
	assert_true(client:track("held_at_close"))
	local held, answer = {}, nil
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then held[#held + 1] = callback; return true end
		return false
	end
	assert_true(client:bounded_shutdown(30, function(ok, code) answer = { ok, code } end))
	assert_true(client.closing and client.initialized and #held > 0 and not answer, "a real held batch keeps the close live")
	client.experiments.revalidate_at_ms = 0
	state.fail_save = nil
	next_response_body = assignment_body({ version = 5, variant_key = "during-close" })
	local before = #assignment_requests()
	client:update(0.01)
	local added = #assignment_requests() - before
	local record = storage.load_experiments(client.config)
	local durable = record and record.entries["exp-checkout"]
	local check, verify = extra_tests.checklist()
	check(added == 0, "closing update started assignment revalidation")
	check(durable and durable.variant_key == "owed-refresh", "closing update did not finish the owed cache write")
	check(client.initialized and answer == nil, "housekeeping must leave the held close live")
	responder = nil; client:finish_teardown(); restore(); storage.reset()
	verify("closing experiment work")
end

function extra_tests.test_revalidation_rechecks_close_between_keys()
	reset()
	local restore = install_fake_sys_storage()
	local client = granted_client()
	for _, key in ipairs({ "first", "second" }) do
		next_response_body = assignment_body({ experiment_key = key })
		assert_true(fetch(client, key).assigned)
	end
	assert_true(client:track("held_during_tick"))
	local dispatches, held = 0, {}
	responder = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then held[#held + 1] = callback; return true end
		if url:find("/runtime/experiments/assignment", 1, true) then
			dispatches = dispatches + 1
			if dispatches == 1 then assert_true(client:bounded_shutdown(30, function() end)) end
		end
		return false
	end
	next_response_body = assignment_body({ experiment_key = "first" })
	client.experiments.revalidate_at_ms = 0
	client:update(0)
	assert_true(client.closing and #held > 0 and client.initialized, "shutdown reentered during the first assignment dispatch")
	responder = nil; client:finish_teardown(); restore(); storage.reset()
	assert_equal(dispatches, 1, "the second key cannot start revalidation after the host closes")
end

function extra_tests.test_close_fences_internal_assignment_refetches()
	local check, verify = extra_tests.checklist()
	for _, kind in ipairs({ "version_mismatch", "variant_mismatch", "unit_not_recordable", "cadence_remint", "host_remint" }) do
		reset()
		local restore = install_fake_sys_storage()
		local client = granted_client()
		next_response_body = assignment_body()
		assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
		local remint = kind:find("remint", 1, true) ~= nil
		if not remint then assert_true(client:apply_experiment_variant("exp-checkout")) end
		assert_true(client:track("held_for_internal_correction"))
		local assignment, batches, applies = nil, 0, 0
		responder = function(url, _, callback)
			if is_assignment_request({ url = url }) then assignment = callback; return true end
			if url:find("/v1/events:batch", 1, true) then batches = batches + 1; return true end
			if url:find("/experiments/exposures", 1, true) then
				applies = applies + 1
				callback(nil, nil, { status = 409, response = json.encode({ error = { code = kind } }) }); return true
			end
			return false
		end
		if kind == "cadence_remint" then client.experiments.revalidate_at_ms = 0; client:update(0)
		elseif kind == "host_remint" then client:fetch_experiment_assignment("exp-checkout", nil, function() end) end
		if remint then assert_true(assignment ~= nil, "the original request really left before close") end
		local answer
		assert_true(client:bounded_shutdown(30, function(ok) answer = ok end))
		assert_true(client.closing and client.initialized and batches > 0 and answer == nil, "a real analytics batch keeps close live")
		local before, subject = #assignment_requests(), client.experiments_client_id
		if remint then assignment(nil, nil, { status = 400, response = json.encode({ error = { code = "subject_id_invalid" } }) })
		else client:update(0); assert_equal(applies, 1, "owed apply housekeeping still ran") end
		check(#assignment_requests() == before, kind .. " started a new assignment request while closing")
		check(client.experiments_client_id == subject, kind .. " reminted the subject while closing")
		responder = nil; client:finish_teardown(); restore(); storage.reset()
	end
	verify("internal assignment corrections during close")
end

function extra_tests.test_cap_retired_fact_key_prunes_without_another_write()
	for _, live in ipairs({ true, false }) do
		reset()
		local restore = install_fake_sys_storage()
		local client = granted_client()
		local fact = "sfk1_" .. string.rep("a", 64)
		next_response_body = assignment_body({ experiment_key = "cap-a", subject_fact_key = fact,
			variant_payload = { blob = string.rep("x", 230000) } })
		assert_true(fetch(client, "cap-a", { age_band = "adult" }).assigned)
		if live then
			assert_true(extra_tests.apply(client, "cap-a"))
			assert_true(client.experiments.deps.live_fact_keys("cap-a")[fact], "a real fact is held")
		end
		advance_seconds(2)
		next_response_body = assignment_body({ experiment_key = "cap-b",
			variant_payload = { blob = string.rep("y", 230000) } })
		assert_true(fetch(client, "cap-b", { age_band = "adult" }).assigned)
		local evicted = storage.load_experiments(client.config)
		assert_nil(evicted.entries["cap-a"], "the actual size cap evicted the older entry")
		assert_equal(evicted.fact_key_history["cap-a"][1], fact, "the same save retired its key")
		if live then
			assert_true(client:flush({ include_summaries = false }))
			assert_true(next(client.experiments.deps.live_fact_keys("cap-a")) == nil, "the last fact delivered")
		else
			client.experiments.revalidate_at_ms = socket.now * 1000 + 600000
			client:update(0)
		end
		local after = storage.load_experiments(client.config)
		local retained = after.fact_key_history["cap-a"]
		client:finish_teardown(); restore(); storage.reset()
		assert_nil(retained, "a cap-retired key leaves disk without an unrelated record write")
	end
end

function extra_tests.test_mismatch_refetch_compares_occurrence_pins()
	local check, verify = extra_tests.checklist()
	for _, code in ipairs({ "version_mismatch", "variant_mismatch", "unit_not_recordable" }) do
		for _, field in ipairs({ "version", "variant_key", "assignment_key", "same" }) do
			reset()
			local client = granted_client()
			next_response_body = assignment_body()
			assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
			assert_true(client:apply_experiment_variant("exp-checkout"))
			local changed = { version = 4, variant_key = "newer", assignment_key = "asgn_" .. string.rep("b", 32) }
			next_response_body = assignment_body(field ~= "same" and { [field] = changed[field] } or {})
			assert_true(fetch(client, "exp-checkout", { age_band = "adult" }).assigned)
			local before, applies = #assignment_requests(), 0
			responder = function(url, _, callback)
				if url:find("/experiments/exposures", 1, true) then
					applies = applies + 1
					callback(nil, nil, { status = 409, response = json.encode({ error = { code = code } }) }); return true
				end
				return false
			end
			client.experiments:sweep_owed(true)
			assert_equal(applies, 1, "the original occurrence reached apply after the newer install")
			check(#assignment_requests() - before == (field == "same" and 1 or 0), code .. " refetch used dispatch state instead of " .. field .. " occurrence pins")
			responder = nil; client:finish_teardown(); storage.reset()
		end
	end
	verify("mismatch occurrence pins")
end

function extra_tests.test_history_cap_preserves_memory_retirements()
	reset(); local client = granted_client(); next_response_body = assignment_body()
	assert_true(extra_tests.fetch_apply(client, "exp-checkout").assigned)
	assert_true(client.experiments.deps.live_fact_keys("exp-checkout")[fixture_subject_fact_key], "a real fact is live")
	local record = storage.load_experiments(client.config); record.fact_key_history = {}
	for i = 1, 4000 do record.fact_key_history["cap-history-" .. i] = { fixture_subject_fact_key } end
	local saved, evicted = client.experiments:save_experiments(record)
	local stored = storage.load_experiments(client.config)
	local remembered = (client.experiments.fact_key_history["exp-checkout"] or {})[fixture_subject_fact_key]
	client:finish_teardown(); storage.reset()
	assert_true(saved and evicted > 1 and next(stored.entries) == nil and next(stored.fact_key_history) == nil, "the actual cap removed entries and history")
	assert_true(remembered, "whole-history eviction lost the generated entry retirement in memory")
end

function extra_tests.test_live_history_cap_does_not_rewrite_every_update()
	reset(); local restore = install_fake_sys_storage()
	local client = granted_client({ buffer_size = 7000, batch_size = 100 })
	local gettime = socket.gettime; socket.gettime = function() return socket.now end
	next_response_body = assignment_body(); assert_true(extra_tests.fetch_apply(client, "exp-checkout").assigned)
	local record = storage.load_experiments(client.config); record.fact_key_history = { ["exp-checkout"] = {} }
	for i = 1, 6000 do
		local key = "sfk1_" .. string.format("%064x", i)
		record.fact_key_history["exp-checkout"][i] = key
		assert_true(client.experiments.deps.emit("experiment_exposure", { experiment_key = "exp-checkout", assignment_key = key }))
	end
	local saved, evicted = client.experiments:save_experiments(record)
	assert_true(saved and evicted > 1, "actual live history exceeds the record cap")
	local live = client.experiments.deps.live_fact_keys("exp-checkout"); local count = 0
	for _ in pairs(live) do count = count + 1 end
	assert_equal(count, 6001, "actual queued facts keep every key live")
	local save, writes, held, held_count, delivering = sys.save, 0, nil, nil, false
	sys.save = function(path, value) if fail_experiment_saves(path) then writes = writes + 1 end; return save(path, value) end
	responder = function(url, _, callback)
		if not url:find("/v1/events:batch", 1, true) then return false end
		local n = #json.decode(requests[#requests].body).events
		if delivering then callback(nil, nil, { status = 202, response = json.encode({ accepted = n }) })
		else held, held_count = callback, n end
		return true
	end
	client.experiments.revalidate_at_ms = socket.now * 1000 + 600000
	client:update(0); assert_true(held ~= nil, "a real in-flight batch keeps facts pending")
	local first = writes; assert_true(first > 0, "the first prune actually wrote"); for _ = 1, 3 do client:update(0) end
	local extra = writes - first
	delivering = true; held(nil, nil, { status = 202, response = json.encode({ accepted = held_count }) })
	assert_true(client:flush({ include_summaries = false }))
	assert_true(next(client.experiments.fact_key_history) == nil, "settlement still prunes memory")
	assert_true(next(storage.load_experiments(client.config).fact_key_history) == nil, "settlement still prunes disk")
	sys.save, socket.gettime, responder = save, gettime, nil; client:finish_teardown(); restore(); storage.reset()
	print("live history cap: 6001 held facts, repeated writes=" .. extra)
	assert_equal(extra, 0, "unchanged live history caused a cache write on every update")
end

function extra_tests.test_withdrawal_debt_clear_retries_after_spool_purge()
	local check, verify = extra_tests.checklist()
	for _, mode in ipairs({ "denied", "disabled" }) do
		for _, driver in ipairs({ "update", "persist", "shutdown" }) do
			local client, restore, stores, state = extra_tests.spooled_debt_scene()
			extra_tests.refuse_through_failing_spool(client, state)
			assert_equal(extra_tests.armed_debts(stores), 1, "actual refused spooled facts created the debt")
			local failed_clears = 0
			state.fail_save = function(path, record)
				if path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn" and next(record) == nil then
					failed_clears = failed_clears + 1; return true
				end
				return false
			end
			if mode == "denied" then assert_true(client:set_consent(false))
			else client = assert(sdk.restart(client, config({ app_key = "exposure-app", spool_enabled = false }))) end
			assert_true(not client.spool_purge_pending and #(storage.load_spool(client.config) or {}) == 0, "the spool purge really landed")
			assert_true(failed_clears > 0 and extra_tests.armed_debts(stores) == 1, "only the debt clear failed")
			state.fail_save = nil
			if driver == "update" then client:update(client.config.flush_interval_seconds)
			elseif driver == "persist" then client:persist()
			else client:bounded_shutdown(30, function() end) end
			check(storage.load_withdrawn_facts(client.config) == nil, mode .. " " .. driver .. " retained spent event ids and timestamps")
			client:finish_teardown(); restore(); storage.reset()
		end
	end
	verify("withdrawal-debt clear recovery")
end

function extra_tests.test_new_withdrawal_cancels_a_spent_clear_retry()
	local client, restore, stores, state = extra_tests.spooled_debt_scene()
	extra_tests.refuse_through_failing_spool(client, state)
	state.fail_save = function(path, record)
		return path:sub(-#"-experiments-withdrawn") == "-experiments-withdrawn" and next(record) == nil
	end
	assert_true(client:set_consent(false))
	assert_equal(extra_tests.armed_debts(stores), 1, "the old spent clear remains blocked")
	assert_true(client:set_consent(true)); extra_tests.admit(client)
	local newer = assert(queued_events(client, "experiment_exposure")[1]).event_id
	assert_true(client:persist(), "the new application's actual fact is spooled")
	state.fail_save = extra_tests.fail_spool_saves
	extra_tests.refuse(client, "age_ineligible")
	assert_true(storage.load_withdrawn_facts(client.config)[newer] ~= nil, "new withdrawal debt was written")
	client:flush({ include_summaries = false })
	local retained = storage.load_withdrawn_facts(client.config)
	local protected = retained and retained[newer] ~= nil
	state.fail_save = nil; client:flush({ include_summaries = false })
	local spent = storage.load_withdrawn_facts(client.config) == nil
	client:finish_teardown(); restore(); storage.reset()
	assert_true(protected, "an older clear retry erased debt for a newer failed spool rewrite")
	assert_true(spent, "the newer debt clears after its own rewrite lands")
end

-- Current assignment records keep their subject and complete serving stamp.
function extra_tests.test_current_record_requires_subject_and_pins()
	local client, restore = extra_tests.age_client()
	extra_tests.admit(client)
	local record = assert(storage.load_experiments(client.config))
	local entry = record.entries["exposure-banner"]
	assert_true(entry ~= nil and type(entry.subject_key) == "string")
	for _, field in ipairs({ "subject_key", "served_revision_wire", "served_kill_gate", "served_at" }) do
		local previous = entry[field]
		assert_true(previous ~= nil, "current writer supplies " .. field)
		entry[field] = nil
		assert_true(storage.save_experiments(client.config, record))
		assert_nil(storage.load_experiments(client.config).entries["exposure-banner"], "incomplete " .. field .. " is dropped")
		entry[field] = previous
		assert_true(storage.save_experiments(client.config, record))
		assert_true(storage.load_experiments(client.config).entries["exposure-banner"] ~= nil, "complete sibling remains readable")
	end
	local revision, gate, at = entry.served_revision_wire, entry.served_kill_gate, entry.served_at
	entry.served_revision_wire, entry.served_kill_gate, entry.served_at = nil, nil, nil
	assert_true(storage.save_experiments(client.config, record))
	assert_nil(storage.load_experiments(client.config).entries["exposure-banner"], "serving stamp is required")
	entry.served_revision_wire, entry.served_kill_gate, entry.served_at = revision, gate, at
	assert_true(storage.save_experiments(client.config, record))
	client:finish_teardown(); restore(); storage.reset()
end

function extra_tests.test_scope_less_clear_marker_is_unreadable()
	local client, restore = extra_tests.age_client()
	extra_tests.admit(client)
	assert_true(storage.load_experiments(client.config).entries["exposure-banner"] ~= nil)
	local scope = client.experiments:scope_for(client.experiments:current_subject_id())
	local stamp = require("shardpilot.clock").unix_ms()
	local path, real_get = nil, sys.get_save_file
	sys.get_save_file = function(ns, name)
		local value = real_get(ns, name)
		if name:match("%-experiments%-clear$") then path = value end
		return value
	end
	assert_true(storage.save_experiments_clear(client.config, stamp, scope))
	sys.get_save_file = real_get
	local current_stamp, current_scope, miss = storage.load_experiments_clear(client.config)
	assert_equal(current_stamp, stamp); assert_equal(current_scope, scope); assert_nil(miss)
	assert_true(path ~= nil)
	for _, form in ipairs({ "missing", "empty" }) do
		local record = { stamp = stamp, scope = scope }
		if form == "missing" then record.scope = nil else record.scope = "" end
		assert_true(sys.save(path, record)); storage.reset()
		local loaded_stamp, loaded_scope, err = storage.load_experiments_clear(client.config)
		assert_nil(loaded_stamp, "scope-less marker has no usable stamp")
		assert_nil(loaded_scope); assert_equal(err, "unreadable")
	end
	client:finish_teardown(); storage.reset()
	local restarted = assert(sdk.new(config({ app_key = "exposure-app" })))
	assert_nil(restarted.experiments.entries["exposure-banner"], "unknown condemnation refuses cached serving")
	assert_equal(restarted.experiments.durable_clear_pending, true)
	assert_true(restarted.experiments.clear_marker.unreadable)
	restarted:finish_teardown(); restore(); storage.reset()
end

function extra_tests.test_serving_pins_required_for_responses()
	for _, assigned in ipairs({ true, false }) do
		local data = json.decode(assignment_body({ assigned = assigned,
			served_revision = 0, served_kill_gate = false, served_at = "0001-01-01T00:00:00Z" }))
		local result, outcome = experiments.apply(nil, { status = 200, response = json.encode(data) },
			1000, "exp-checkout", "app-test", "develop")
		assert_true(result.ok); assert_equal(result.assigned, assigned)
		if assigned then
			assert_equal(outcome.new_entry.served_revision_wire, "0")
			assert_equal(outcome.new_entry.served_kill_gate, false)
			assert_equal(outcome.new_entry.served_at, data.served_at)
		end
		local revision, gate, at = data.served_revision, data.served_kill_gate, data.served_at
		data.served_revision, data.served_kill_gate, data.served_at = nil, nil, nil
		local absent = experiments.apply(nil, { status = 200, response = json.encode(data) },
			1000, "exp-checkout", "app-test", "develop")
		assert_equal(absent.ok, false, "serving stamp is required on every 200")
		assert_equal(absent.error, "malformed_response")
		data.served_revision, data.served_kill_gate, data.served_at = revision, gate, at
		for _, field in ipairs({ "served_revision", "served_kill_gate", "served_at" }) do
			local previous = data[field]; data[field] = nil
			result, outcome = experiments.apply(nil, { status = 200, response = json.encode(data) },
				1000, "exp-checkout", "app-test", "develop")
			assert_equal(result.ok, false, "missing " .. field .. " is malformed")
			assert_equal(result.error, "malformed_response")
			assert_true(not outcome.authoritative and not outcome.new_entry)
			data[field] = previous
		end
	end
end

local tests = {
	extra_tests.test_current_record_requires_subject_and_pins,
	extra_tests.test_scope_less_clear_marker_is_unreadable,
	extra_tests.test_serving_pins_required_for_responses,
	extra_tests.test_deadline_only_rewrite_retries_after_storage_recovers,
	extra_tests.test_new_withdrawal_cancels_a_spent_clear_retry,
	extra_tests.test_withdrawal_debt_clear_retries_after_spool_purge,
	extra_tests.test_live_history_cap_does_not_rewrite_every_update,
	extra_tests.test_history_cap_preserves_memory_retirements,
	extra_tests.test_cap_retired_fact_key_prunes_without_another_write,
	extra_tests.test_mismatch_refetch_compares_occurrence_pins,
	extra_tests.test_close_fences_internal_assignment_refetches,
	extra_tests.test_revalidation_rechecks_close_between_keys,
	extra_tests.test_declaration_diagnostic_reentry,
	extra_tests.test_close_keeps_housekeeping_without_revalidation,
	extra_tests.test_host_grammar_retry_keeps_original_order,
	extra_tests.test_pending_declaration_preserves_synthetic_against_older_adult,
	extra_tests.test_plane_authority_outlives_key_fence,
	extra_tests.test_adult_call_fences_an_older_refusal,
	extra_tests.test_pending_declaration_disabled_without_assignment_configuration,
	extra_tests.test_pending_declaration_unreadable_spool_keeps_witness,
	extra_tests.test_pending_declaration_disabled_relaunch_keeps_foreign_scope_facts,
	extra_tests.test_pending_declaration_marker_sections_are_independent,
	extra_tests.test_pending_declaration_disabled_relaunch_keeps_retired_subject_facts,
	extra_tests.test_pending_declaration_disabled_rewrite_creates_no_new_record,
	extra_tests.test_pending_declaration_failed_marker_writes_stay_owed,

	extra_tests.test_pending_age_declaration_survives_process_death,
	extra_tests.test_pending_declaration_marker_read_fails_closed,
	extra_tests.test_pending_declaration_cache_drop_failure_keeps_witness,
	extra_tests.test_pending_declaration_disabled_relaunch_filters_facts,

	extra_tests.test_unanswered_age_declaration_keeps_synthetic_fact_keys,
	extra_tests.test_unanswered_age_declaration_keeps_captured_key_over_stored_synthetic,
	extra_tests.test_terminal_assignment_answer_closes_the_key,
	extra_tests.test_closed_key_records_no_outcome,
	extra_tests.test_closed_key_serves_no_stale_assignment,
	extra_tests.test_closed_key_is_not_probed_by_the_cadence,
	extra_tests.test_successful_refetch_reopens_the_key,
	extra_tests.test_closure_lasts_for_the_session,
	extra_tests.test_non_200_success_status_keeps_serving,
	extra_tests.test_stale_terminal_answer_cannot_close_the_key,
	extra_tests.test_apply_refusals_withdraw_their_fact_population,
	extra_tests.test_apply_returned_key_is_durable_before_forwarding,
	extra_tests.test_seal_survives_queue_pressure_without_second_apply,
	extra_tests.test_apply_timeout_ignores_old_callback,
	extra_tests.test_sealed_response_rejects_ambiguous_or_mismatched_values,
	extra_tests.test_sealed_response_accepts_additive_members,
	extra_tests.test_sealed_response_open_keeps_its_refusals,
	extra_tests.test_sealed_additive_members_reach_the_wire,
	extra_tests.test_sealed_answer_naming_the_subject_is_not_forwarded,
	extra_tests.test_signed_apply_corrupt_serving_pins,
	extra_tests.test_signed_apply_int64_pins_survive_both_hops,
	extra_tests.test_signed_apply_persist_never_starts_apply,
	extra_tests.test_signed_apply_apply_auth_latch_resumes_on_new_fetch,
	extra_tests.test_signed_apply_browser_transport_lifecycle,
	extra_tests.test_signed_apply_two_hops_pinned_inputs,
	extra_tests.test_signed_apply_apply_dispositions,
	extra_tests.test_signed_apply_apply_retry_keeps_occurrence,
	extra_tests.test_signed_apply_late_seal_cannot_restore_withdrawn_record,
	extra_tests.test_fetch_getter_and_restore_never_apply,
	extra_tests.test_explicit_application_pins_served_state,
	extra_tests.test_sealed_fact_v2_lossless_forwarding,
	extra_tests.test_signed_exposure_wire_and_retry,

	extra_tests.test_age_remote_config_keeps_targeting_rules,
	extra_tests.test_age_api_lifecycle_precedes_arguments,
	extra_tests.test_age_capability_is_distinct,
	extra_tests.test_age_golden_hashes,
	extra_tests.test_age_golden_adult_control,
	extra_tests.test_age_golden_undeclared_refusal,
	extra_tests.test_age_golden_unknown_refusal,
	extra_tests.test_age_golden_under_threshold_refusal,
	extra_tests.test_age_future_reason_clears_assignment,
	extra_tests.test_age_api_contract,
	extra_tests.test_age_api_invalid_and_conflicting,
	extra_tests.test_age_attributes_keep_refusals,
	extra_tests.test_age_restart_keeps_declarations,
	extra_tests.test_age_restored_refusal_never_promoted,
	extra_tests.test_restored_undeclared_client_id_assignment_is_not_served,
	extra_tests.test_age_module_facade,
	extra_tests.test_age_refusal_withdraws_owed_applications,
	extra_tests.test_age_revalidation_refusal_withdraws_owed_applications,
	extra_tests.test_age_refusal_leaves_nothing_to_replay,
	extra_tests.test_kill_switch_keeps_owed_applications,
	extra_tests.test_age_refusal_spares_other_experiment,
	extra_tests.test_age_refusal_filters_retained_batch,
	extra_tests.test_age_refusal_filters_restored_spool_chunks,
	extra_tests.test_age_refusal_leaves_wire_batch_unrecalled,
	extra_tests.test_age_refusal_withdraws_across_consent_transition,
	extra_tests.test_age_refusal_withdraws_on_stale_epoch,
	extra_tests.test_age_withdrawn_exposure_reexposes_on_readmission,
	extra_tests.test_age_refusal_without_known_key_spares_other_subject,
	extra_tests.test_age_readmission_exposure_survives_withdrawn_batch_ack,
	extra_tests.test_age_readmission_kill_capture_keeps_fresh_id,
	extra_tests.test_age_refusal_withdraws_republished_facts_in_process,
	extra_tests.test_age_refusal_withdraws_republished_facts_after_relaunch,
	extra_tests.test_fact_key_history_prunes_after_the_last_fact,
	extra_tests.test_fact_key_history_keeps_a_spooled_key_across_relaunch,
	extra_tests.test_record_without_fact_key_history_loads,
	extra_tests.test_fact_key_history_parses_tolerantly,
	extra_tests.test_age_refusal_after_kill_withdraws_captured_facts_in_process,
	extra_tests.test_age_refusal_after_kill_withdraws_captured_facts_after_relaunch,
	extra_tests.test_fact_key_retired_when_its_entry_never_reached_disk,
	extra_tests.test_fact_key_retired_by_dropping_an_unwritten_entry_survives_relaunch,
	extra_tests.test_restored_key_retires_when_the_disk_no_longer_shows_it,
	extra_tests.test_cap_evicted_entry_key_survives_relaunch,

	test_config_validation,
	test_flag_off_zero_paths,
	test_fetch_happy_path_and_boundary_passthrough,
	test_optional_attributes_argument_shift,
	test_no_host_override_path_for_subject_id,
	test_subject_id_persists_and_reloads,
	test_no_mint_before_granted_consent,
	test_corrupt_subject_id_reminted_on_load,
	test_identity_rewrite_carries_subject_id_forward,
	test_grammar_400_reminted_once,
	test_three_not_assigned_shapes_drop_cache,
	test_kill_switch_drops_durably_and_never_exposes,
	test_unauthorized_fails_closed_and_halts_revalidation,
	test_dark_server_403_is_fail_closed,
	test_real_subjects_sentinel_drops_durable_cache,
	test_404_is_permanent_and_stops_revalidating,
	test_503_serves_stale_and_keeps_retrying,
	test_offline_and_timeout_serve_stale,
	test_retry_after_paces_revalidation,
	extra_tests.test_revalidation_keeps_its_times_on_a_clock_set_back,
	extra_tests.test_unanswered_exposure_is_repeated_on_a_clock_set_back,
	test_http_date_retry_after_paces_revalidation,
	test_retry_after_honored_on_5xx,
	test_attribute_passthrough_trim_and_bounds,
	test_attribute_count_cap_in_sorted_order,
	test_revalidation_cadence_jitter_and_attribute_resend,
	test_revalidation_kill_drops_mid_session,
	test_variant_change_applies_at_resolution,
	test_no_revalidation_without_consumer_state,
	test_explicit_application_once_with_signed_id,
	test_exposure_version_change_rearms,
	test_restart_restores_cache_serves_offline_and_exposes_once,
	test_corrupt_cache_record_is_a_miss,
	test_fetch_requires_granted_consent,
	test_consent_downgrade_stops_serving_and_regrant_resumes,
	test_forced_minor_zero_traffic_on_both_planes,
	test_track_outcome_stamps_cached_assignment,
	test_out_of_order_responses_do_not_roll_back,
	test_fail_closed_fences_older_inflight_success,
	test_shutdown_never_blocked_by_parked_revalidation,
	test_facade_and_capability,
	test_auth_latch_survives_prelatch_inflight_success,
	test_permanent_drop_reaches_disk_after_latch_wipe,
	test_remint_rearms_exposure_for_new_subject,
	test_explicit_fetch_without_attributes_sends_none,
	test_revalidation_remints_rejected_subject,
	test_queue_full_exposure_retried_by_tick,
	test_session_renewal_rearms_exposure,
	test_regenerated_assignment_key_does_not_reexpose,
	test_missing_fact_key_skips_facts_and_subject_never_egresses,
	test_sibling_success_does_not_clear_retry_after,
	test_transient_serve_reflects_current_fenced_entry,
	test_midflight_consent_revocation_fails_closed,
	test_prelatch_response_fails_closed_to_caller,
	test_failed_refresh_write_never_leaves_superseded_variant,
	test_failed_kill_drop_retried_until_durable,
	test_drop_preserves_owed_exposure,
	test_stale_sibling_write_does_not_clobber_fresher_record,
	test_no_callback_install_or_persist_after_shutdown,
	test_clock_rollback_cannot_revive_killed_variant,
	test_owed_clear_never_wipes_newer_state,
	test_consent_purge_rearms_unpublished_exposures,
	test_pre_remint_response_reports_stale_subject,
	test_owed_exposures_queue_across_replacements,
	test_ordinary_auth_failure_keeps_durable_cache_despite_owed_write,
	test_fenced_out_response_reports_settled_state,
	test_owed_drop_retry_yields_to_fresher_sibling_write,
	test_rearm_while_auto_exposure_owed_emits_both,
	test_shutdown_sweeps_owed_exposure_after_flush,
	test_shutdown_retries_owed_durable_drop,
	test_owed_clear_demoted_before_ordinary_latch,
	test_clock_rollback_does_not_fence_refresh_write,
	test_stale_grammar_reject_does_not_remint,
	test_owed_exposures_stay_session_scoped,
	test_ordinary_latch_preserves_owed_exposure,
	test_remint_preserves_owed_exposure_of_past_treatment,
	test_sentinel_discards_owed_exposures,
	test_cadence_remint_retry_carries_attributes,
	test_stale_scope_retry_after_does_not_park_revalidation,
	test_shutdown_completes_with_active_session_and_full_queue,
	test_restored_exposure_migrates_to_first_session,
	test_permanent_400_drops_cached_assignment,
	test_shutdown_captures_deferred_session_end_when_flush_cannot_send,
	test_stale_auth_refusal_latches_and_halts_revalidation,
	test_credential_swap_scopes_the_cache,
	test_mismatched_experiment_key_is_malformed,
	test_unknown_not_assigned_reason_clears_assignment,
	test_failed_sentinel_clear_never_resurrects_serving,
	test_non_string_reason_is_malformed,
	test_sibling_write_lands_owed_drops,
	test_grammar_400_after_spent_budget_drops_entry,
	test_mismatched_app_or_environment_is_malformed,
	test_non_string_scope_echo_is_malformed,
	test_owed_drop_lands_against_retired_scope,
	test_rotation_cancels_owed_writes,
	test_sibling_save_folds_owed_writes,
	test_shutdown_fails_when_housekeeping_events_cannot_persist,
	test_restored_attributes_renormalize_before_revalidation,
	test_consent_purge_discards_dead_owed_exposures,
	test_owed_exposure_keeps_original_session_identity,
	test_shutdown_buffer_one_drains_owed_exposure_after_session_end,
	test_sibling_client_adopts_persisted_subject,
	test_owed_exposure_keeps_original_anonymous_id_and_timestamp,
	test_persist_spools_owed_exposure_fact,
	test_persist_reports_uncaptured_experiment_state,
	test_owed_clear_retry_preserves_sibling_fresh_write,
	test_owed_clear_demotion_preserves_fresh_disk_entry,
	test_transient_serve_requires_matching_attributes,
	test_stale_inflight_sentinel_preserves_sibling_write,
	test_condemned_record_refused_after_restart,
	test_condemned_survivor_restores_and_converges,
	test_sibling_adopts_after_corrupt_subject_heals,
	test_migrated_snapshot_keeps_apply_identity_through_session_start,
	test_mode_b_rotation_blocked_while_exposure_owed,
	test_application_after_grant_pins_identity,
	test_transient_pacing_shortens_next_revalidation,
	test_denied_restore_arms_intent_and_exposes_at_grant_identity,
	test_retryable_sweep_attempts_do_not_count_as_drops,
	test_sentinel_clear_never_condemns_foreign_scope,
	test_marker_survives_demotion_until_drops_durable,
	test_shutdown_stays_retryable_while_cache_sync_owed,
	test_superseded_serve_requires_matching_attributes,
	test_rearm_during_regrant_window_keeps_auto_exposure,
	test_retry_after_arms_cadence_before_first_tick,
	test_fresh_install_outranks_pending_clear_marker,
	test_marker_survives_unreadable_record,
	test_oversized_record_write_settles_terminally,
	test_stale_sentinel_stamp_ignores_post_dispatch_install,
	test_regrant_window_blocks_rotation_until_materialized,
	test_sentinel_purges_queue_resident_exposure_facts,
	test_sentinel_purges_retained_backoff_batch,
	test_sentinel_purges_spooled_facts_from_prior_launch,
	test_presession_exposure_attributes_to_lazy_first_session,
	test_sentinel_purged_tuple_reexposes_on_refetch,
	test_condemned_relaunch_filters_spooled_facts,
	test_dropped_entry_owed_exposure_replays_after_kill,
	test_unproven_status_keeps_auth_latch,
	test_unexpected_status_classification_pin,
	test_shutdown_closes_session_opened_by_final_drain,
	test_stale_marker_does_not_condemn_new_scope_spool,
	test_numeric_payload_counts_toward_record_cap,
	test_stale_transient_does_not_pace_settled_key,
	test_new_application_capture_survives_settled_purge,
	test_reissued_fact_key_replaces_settled_spool_copy,
	test_condemned_marker_holds_without_subject,
	test_condemnation_survives_failed_spool_clear,
	test_evicted_replacement_reports_capture_failure,
	test_settled_marker_spares_fresh_facts,
	test_backend_owed_fact_capture_without_session,
	test_spool_only_debt_persists_marker,
	test_same_key_replacement_carries_post_sentinel_identity,
	test_same_second_fresh_fact_survives_partition,
	test_presettle_persist_excludes_wire_batch_facts,
	test_corrupt_stored_subject_never_rides_identity_writes,
	test_client_id_assignment_requires_fact_key,
	test_present_null_reason_is_malformed,
	test_backend_restored_exposure_drains_in_background,
	test_sync_latch_halts_remaining_cadence_dispatches,
	test_belt_denial_restore_records_no_application,
	extra_tests.test_subject_echo_never_installs_as_fact_key,
	extra_tests.test_sync_remint_stops_stale_cadence_keys,
	extra_tests.test_restored_client_id_entry_requires_fact_key,
	extra_tests.test_nested_null_never_reads_as_scope_echo,
	extra_tests.test_disabled_relaunch_filters_condemned_spool,
	extra_tests.test_unreadable_record_read_keeps_kill_drop_owed,
	extra_tests.test_restored_synthetic_fact_key_is_cleared,
	extra_tests.test_unreadable_spool_holds_marker_retirement,
	extra_tests.test_midflight_revocation_still_applies_kill,
	extra_tests.test_unreadable_marker_fails_closed,
	extra_tests.test_shadow_never_masks_unreadable_record,
	extra_tests.test_stale_epoch_kill_still_lands_durably,
	extra_tests.test_unreadable_demotion_keeps_clear_owed,
	extra_tests.test_invalid_wire_version_is_malformed,
	extra_tests.test_consent_epoch_fences_late_responses,
	extra_tests.test_spool_shadow_never_masks_unreadable,
	extra_tests.test_null_not_assigned_version_is_malformed,
	extra_tests.test_sentinel_preserves_owed_post_dispatch_write,
	extra_tests.test_invalid_cached_version_never_restores,
	extra_tests.test_unreadable_record_keeps_whole_clear_owed,
	extra_tests.test_remint_tombstones_old_scope_durably,
	extra_tests.test_latched_remint_tombstones_durable_entries,
	extra_tests.test_later_sentinel_cancels_covered_snapshot_write,
	extra_tests.test_escaped_null_presence_keys_are_malformed,
	extra_tests.test_spool_purge_clears_condemnation_debt,
	extra_tests.test_ended_session_background_tick_opens_no_session,
	extra_tests.test_assignment_after_end_is_exposed_once_in_the_new_session,
	extra_tests.test_assignment_after_end_under_a_full_queue_is_exposed_once,
	extra_tests.test_regrant_after_end_is_exposed_once_in_the_new_session,
	extra_tests.test_snapshot_that_lived_through_an_ended_session_is_exposed_in_it,
	extra_tests.test_ended_and_next_session_snapshots_stay_apart,
	extra_tests.test_backend_background_sweep_opens_no_session,
	extra_tests.test_extra_application_after_end_has_distinct_occurrence,
	extra_tests.test_backend_explicit_exposure_after_end_opens_no_session,
	extra_tests.test_age_unconfirmed_declaration_withdraws_experiment,
	extra_tests.test_age_unconfirmed_declaration_withdraws_spooled_facts,
	extra_tests.test_age_unconfirmed_declaration_spares_other_experiment,
	extra_tests.test_age_adult_or_absent_declaration_across_failure_keeps_serving,
	extra_tests.test_age_declaration_in_flight_stops_serving_until_answered,
	extra_tests.test_age_declaration_in_flight_is_not_revalidated,
	extra_tests.test_age_declaration_in_flight_at_shutdown_withdraws,
	extra_tests.test_age_declaration_answered_by_auth_latch_withdraws,
	extra_tests.test_age_adult_revalidation_in_flight_loses_to_unconfirmed_declaration,
	extra_tests.test_age_adult_answer_lands_while_declaration_pending,
	extra_tests.test_age_declaration_own_cache_serve_is_withdrawn,
	extra_tests.test_age_declaration_leaves_synthetic_assignment,
	extra_tests.test_age_declaration_blocks_stale_grammar_retry,
	extra_tests.test_age_unanswered_declaration_keeping_synthetic_still_fences,
	extra_tests.test_age_unanswered_declaration_withdraws_client_id_beneath_synthetic,
	extra_tests.test_age_unanswered_declaration_keeping_synthetic_reopens_client_id_exposure,
	extra_tests.test_age_unanswered_declaration_keeping_synthetic_withdraws_queued_client_id_facts,
	extra_tests.test_age_declaration_pending_refuses_synthetic_keyed_outcome,
	extra_tests.test_age_declaration_answered_by_its_grammar_retry,
	extra_tests.test_age_adult_declaration_after_unconfirmed_one_is_new_application,
	extra_tests.test_age_later_adult_declaration_fences_older_non_adult_answer,
	extra_tests.test_age_adult_fetchs_own_refusal_still_withdraws,
	extra_tests.test_age_non_adult_refusal_without_later_adult_call_withdraws,
	extra_tests.test_age_declaration_under_refused_consent_withdraws,
	extra_tests.test_age_forced_minor_floor_closed_for_adult_declaration,
	extra_tests.test_age_adult_answer_in_flight_loses_to_later_refusal,
	extra_tests.test_age_revalidation_in_flight_loses_to_later_refusal,
	extra_tests.test_age_refusal_through_failed_spool_rewrite_and_exit,
	extra_tests.test_age_refusal_debt_honoured_with_experiments_disabled,
	extra_tests.test_age_refusal_debt_spent_by_a_later_spool_write,
	extra_tests.test_age_refusal_debt_spares_a_replaced_copy,
	extra_tests.test_failed_history_save_of_a_dropped_unwritten_entry_is_owed,
	extra_tests.test_declaration_end_after_auth_latch_withdraws_by_captured_key,
	extra_tests.test_declaration_end_after_remint_keeps_the_retired_subjects_facts,
	extra_tests.test_declaration_end_after_auth_latch_withdraws_under_an_older_stored_key,
	extra_tests.test_age_refusal_debt_write_retried_with_the_rewrite,
	extra_tests.test_age_refusal_stale_debt_spent_at_relaunch,
	extra_tests.test_age_refusal_unreadable_debt_fails_closed,
	extra_tests.test_age_refusal_debt_spent_by_a_consent_denial,
	extra_tests.test_age_refusal_debt_spent_by_a_retried_purge,
	extra_tests.test_age_refusal_debt_spent_by_a_denied_launch,
	extra_tests.test_spool_purges_without_a_debt_create_no_debt_file,
	extra_tests.test_age_refusal_emptying_restored_spool_clears_its_deadline,
	extra_tests.test_sentinel_emptying_restored_spool_clears_its_deadline,
	extra_tests.test_age_refusal_keeps_the_deadline_while_restored_work_remains,
	extra_tests.test_age_refusal_keeps_a_retained_batchs_deadline,
	extra_tests.test_age_refusal_clears_the_deadline_of_a_record_without_restored_facts,
	extra_tests.test_sentinel_clears_the_deadline_of_a_record_without_restored_facts,
	extra_tests.test_application_state_stays_bounded_across_renewals,
	extra_tests.test_application_state_leaves_with_an_ended_session,
	extra_tests.test_owed_readmission_keeps_its_id_across_renewal,
}

for _, test in ipairs(tests) do
	test()
	require("test.inspect_client").finish_all()
end

print("shardpilot defold experiments tests passed")

-- Assignment response openness scenes use the real HTTP/cache path.
;(function()
 local passed,failed=0,0
 local function scene(name,fn)
  reset();local restore=install_fake_sys_storage()
  local ok,err=pcall(fn);restore()
  if ok then passed=passed+1 else failed=failed+1 end
  print("assignment-enum "..name..": "..(ok and "PASS" or "FAIL "..tostring(err)))
 end
 local function get(c,body,key)
  next_response_body=body
  return fetch(c,key or "exp-checkout",{age_band="adult"})
 end
 local function seed(c,key)
  local r=get(c,assignment_body({experiment_key=key or "exp-checkout"}),key)
  assert_true(r.ok and r.assigned,"real seed request accepted")
 end
 local function unknown_body(kind,value)
  if kind=="reason" then return not_assigned_body(value)end
  return assignment_body({boundary={assignment_unit=value,future_member={flag=true}}})
 end
 local function withdrawn(c,r,kind)
  assert_equal(r.ok,true);assert_equal(r.from_cache,false);assert_equal(r.assigned,false);assert_equal(r.reason,"unknown")
  if kind=="unit" then assert_equal(r.boundary.assignment_unit,"unknown");assert_true(r.boundary.future_member.flag)end
  assert_nil(c:experiment_variant("exp-checkout"));assert_nil(c:apply_experiment_variant("exp-checkout"))
  assert_nil(c.experiments.pending_exposure["exp-checkout"],"no new application/exposure")
  local stored=storage.load_experiments(c.config);assert_true(not stored or not stored.entries["exp-checkout"],"durable assignment removed")
  storage.reset();local relaunched=assert(sdk.new(config()));assert_nil(relaunched:experiment_variant("exp-checkout"),"no resurrection after relaunch")
 end
 for _,kind in ipairs({"reason","unit"})do
  for _,value in ipairs({"future_value","",kind=="reason" and "Kill_switch" or "Client_id"})do
   for _,warm in ipairs({false,true})do
    scene(kind.." value="..value.." warm="..tostring(warm),function()
     local c=granted_client();if warm then seed(c)end
     local r=get(c,unknown_body(kind,value));assert_equal(#assignment_requests(),warm and 2 or 1)
     withdrawn(c,r,kind)
    end)
   end
  end
  scene(kind.." revalidation",function()
   local c=granted_client();seed(c);seed(c,"other-experiment")
   responder=function(url,method,callback)
    if is_assignment_request({url=url})then
     local key=query_params(url).experiment_key
     callback(nil,nil,{status=200,response=key=="exp-checkout" and unknown_body(kind,"future_value") or assignment_body({experiment_key=key})});return true
    end
   end
   advance_seconds(400);c:update(0.016)
   assert_equal(#assignment_requests(),4,"both real cadence requests ran")
   assert_nil(c:experiment_variant("exp-checkout"));assert_equal(c:experiment_variant("other-experiment"),"treatment")
   local stored=storage.load_experiments(c.config);assert_nil(stored.entries["exp-checkout"]);assert_true(stored.entries["other-experiment"]~=nil)
  end)
  scene(kind.." preserves older owed treatment",function()
   local c=granted_client();seed(c);assert_equal(c:apply_experiment_variant("exp-checkout"),"treatment")
   local owed=c.experiments.pending_exposure["exp-checkout"][1]
   local r=get(c,unknown_body(kind,"future_value"));assert_equal(r.assigned,false);assert_nil(c:experiment_variant("exp-checkout"))
   assert_equal(c.experiments.pending_exposure["exp-checkout"][1],owed,"past application still owed")
   assert_nil(c:apply_experiment_variant("exp-checkout"));assert_equal(#c.experiments.pending_exposure["exp-checkout"],1)
  end)
  scene(kind.." older reply cannot remove newer treatment",function()
   local c=granted_client();seed(c);local held={}
   responder=function(url,method,callback)if is_assignment_request({url=url})then held[#held+1]=callback;return true end end
   assert_true(c:fetch_experiment_assignment("exp-checkout",{age_band="adult"},function()end));assert_true(c:fetch_experiment_assignment("exp-checkout",{age_band="adult"},function()end))
   assert_equal(#held,2)
   held[2](nil,nil,{status=200,response=assignment_body({variant_key="newer",version=4})})
   held[1](nil,nil,{status=200,response=unknown_body(kind,"future_value")})
   assert_equal(c:experiment_variant("exp-checkout"),"newer")
   assert_equal(storage.load_experiments(c.config).entries["exp-checkout"].variant_key,"newer")
  end)
  scene(kind.." newer refusal fences older treatment",function()
   local c=granted_client();seed(c);local held={}
   responder=function(url,method,callback)if is_assignment_request({url=url})then held[#held+1]=callback;return true end end
   assert_true(c:fetch_experiment_assignment("exp-checkout",{age_band="adult"},function()end));assert_true(c:fetch_experiment_assignment("exp-checkout",{age_band="adult"},function()end));assert_equal(#held,2)
   held[2](nil,nil,{status=200,response=unknown_body(kind,"future_value")})
   held[1](nil,nil,{status=200,response=assignment_body({variant_key="older",version=4})})
   assert_nil(c:experiment_variant("exp-checkout"))
   local stored=storage.load_experiments(c.config);assert_true(not stored or not stored.entries["exp-checkout"])
  end)
 end
 for _,reason in ipairs({"kill_switch","targeting_unmatched","age_ineligible","absent"})do
  scene("known reason "..reason,function()
   local c=granted_client();seed(c);local value=reason~="absent" and reason or nil
   local r=get(c,not_assigned_body(value));assert_true(r.ok and not r.assigned and not r.from_cache);assert_equal(r.reason,value)
   assert_nil(c:experiment_variant("exp-checkout"))
  end)
 end
 for _,unit in ipairs({"client_id","synthetic_subject_key"})do
  scene("known unit "..unit,function()
   local c=granted_client();local r=get(c,assignment_body({boundary={assignment_unit=unit,future_member={flag=true}},future_member={nested=true}}))
   assert_true(r.ok and r.assigned);assert_equal(r.boundary.assignment_unit,unit);assert_true(r.boundary.future_member.flag)
   storage.reset();local relaunched=assert(sdk.new(config()));assert_equal(relaunched:experiment_variant("exp-checkout"),"treatment")
  end)
 end
 for _,kind in ipairs({"reason","unit"})do
  for _,wire in ipairs({"null","12","false","[]","{}"})do
   scene("malformed "..kind.." "..wire,function()
    local c=granted_client();seed(c);local body=unknown_body(kind,"replace_me"):gsub('"replace_me"',wire)
    local r=get(c,body);assert_true(r.ok and r.from_cache);assert_equal(r.error,"malformed_response");assert_equal(c:experiment_variant("exp-checkout"),"treatment")
   end)
  end
  scene("scope before unknown "..kind,function()
   local c=granted_client();seed(c);local body=json.decode(unknown_body(kind,"future_value"));body.app_key="other-app"
   local r=get(c,json.encode(body));assert_true(r.ok and r.from_cache);assert_equal(r.error,"malformed_response");assert_equal(c:experiment_variant("exp-checkout"),"treatment")
  end)
 end
 for _,case in ipairs({"version","served_revision","assignment_key","variant_key"})do
  scene("malformed assigned field "..case.." before unknown unit",function()
   local c=granted_client();seed(c);local body=json.decode(unknown_body("unit","future_value"));body[case]=false
   local r=get(c,json.encode(body));assert_true(r.ok and r.from_cache);assert_equal(r.error,"malformed_response")
  end)
 end
 scene("unknown unit on not-assigned does not become age withdrawal",function()
  local c=granted_client();seed(c);c:apply_experiment_variant("exp-checkout")
  local owed=c.experiments.pending_exposure["exp-checkout"][1]
  local r=get(c,extra_tests.served_body(json.encode({assigned=false,reason="age_ineligible",version=3,boundary={assignment_unit="future_unit"}})))
  assert_equal(r.reason,"unknown");assert_equal(r.boundary.assignment_unit,"unknown");assert_nil(c:experiment_variant("exp-checkout"))
  assert_equal(c.experiments.pending_exposure["exp-checkout"][1],owed)
 end)
 scene("unsupported stored unit cannot restore treatment",function()
  local c=granted_client();seed(c);seed(c,"other-experiment")
  local record=storage.load_experiments(c.config);record.entries["exp-checkout"].assignment_unit="future_unit"
  assert_true(storage.save_experiments(c.config,record));storage.reset()
  local relaunched=assert(sdk.new(config()));assert_nil(relaunched:experiment_variant("exp-checkout"));assert_equal(relaunched:experiment_variant("other-experiment"),"treatment")
 end)
 print("assignment-enum total: "..passed.." pass, "..failed.." fail")
 assert_equal(failed,0,"assignment response openness")
end)()

-- Exact error-envelope actions through the real HTTP consumer.
;(function()

local pass,fail=0,0
local function scene(name,fn)
 local ok,err=pcall(fn)
 if ok then pass=pass+1;print("PASS "..name) else fail=fail+1;print("FAIL "..name.." :: "..tostring(err)) end
end
local function envelope(code,details,message)
 return json.encode({error={code=code,message=message or "synthetic human text",details=details}})
end
local grammar="experiment metadata must use synthetic local-safe identifiers only"
local disabled="experiment real-subject assignment is disabled"
for _,case in ipairs({
 {"typed subject_id_invalid remints",400,envelope("subject_id_invalid"),2},
 {"typed subject_pii_marker remints",400,envelope("subject_pii_marker"),2},
 {"old flat grammar is status-only",400,json.encode({error=grammar}),1},
 {"message cannot select remint",400,envelope("invalid_request",nil,grammar),1},
 {"case mismatch is status-only",400,envelope("SUBJECT_ID_INVALID"),1},
 {"subject_invalid_byte never remints",400,envelope("subject_invalid_byte"),1},
 {"subject_not_synthetic never remints",400,envelope("subject_not_synthetic"),1},
 {"wrong-type code is status-only",400,envelope(false),1},
 {"unknown code is status-only",400,envelope("future_code"),1},
 {"definition_invalid never remints",500,envelope("definition_invalid"),1},
}) do
 scene(case[1],function()
  reset();local c=granted_client();local n=0
  responder=function(url,_,cb)
   if not url:find('/runtime/experiments/assignment',1,true) then return false end
   n=n+1; cb(nil,nil,{status=n==1 and case[2] or 200,response=n==1 and case[3] or assignment_body()});return true
  end
  local result=fetch(c,"exp-checkout")
  assert_true(n>=1,"real HTTP assignment subject did not run")
  assert_equal(n,case[4],"actual HTTP assignment count")
  if n==2 then
   assert_true(result.ok and result.assigned,"retry did not accept control")
   local req=assignment_requests();assert_true(query_params(req[1].url).subject_key~=query_params(req[2].url).subject_key,"subject unchanged")
  end
 end)
end
for _,case in ipairs({
 {"typed assignment real-subject refusal withdraws owed",envelope("real_subjects_disabled"),true},
 {"old flat assignment text cannot withdraw",json.encode({error=disabled}),false},
 {"unknown assignment code retains owed",envelope("future_code",nil,disabled),false},
}) do
 scene(case[1],function()
  reset();local c=granted_client();next_response_body=assignment_body();assert_true(fetch(c,"exp-checkout").assigned)
  assert_equal(c:apply_experiment_variant("exp-checkout"),"treatment")
  assert_true(c.experiments:has_owed_exposures(),"seeded owed control missing")
  next_status=403;next_response_body=case[2];fetch(c,"exp-checkout")
  assert_equal(#assignment_requests(),2,"real assignment callback ran")
  assert_equal(c.experiments:has_owed_exposures(),not case[3],"owed population")
 end)
end
for _,code in ipairs({"runtime_disabled","experiments_disabled","experiment_assignment_disabled"}) do
 scene("feature-off "..code.." is not credential fault",function()
  reset();local c=granted_client();next_status=403;next_response_body=envelope(code)
  local result=fetch(c,"exp-checkout");assert_equal(#assignment_requests(),1,"real assignment callback ran")
  assert_true(result.error~="unauthorized","reported credential fault: "..tostring(result.error))
 end)
end
for _,case in ipairs({
 {"typed apply age reason withdraws population",409,envelope("not_assigned",{{field="reason",code="age_ineligible",message="synthetic"}}),0},
 {"old flat apply age cannot withdraw population",409,json.encode({error="not_assigned",reason="age_ineligible"}),1},
 {"unknown apply reason drops only refused item",409,envelope("not_assigned",{{field="reason",code="future_reason",message="age_ineligible"}}),1},
 {"wrong-field age code drops only refused item",409,envelope("not_assigned",{{field="other",code="age_ineligible",message="synthetic"}}),1},
 {"case mismatch age code drops only refused item",409,envelope("not_assigned",{{field="reason",code="AGE_INELIGIBLE",message="synthetic"}}),1},
 {"typed apply real-subject refusal withdraws population",403,envelope("real_subjects_disabled"),0},
 {"old flat apply text cannot withdraw",403,json.encode({error=disabled}),2},
 {"apply-disabled keeps unsent facts",403,envelope("experiment_apply_disabled"),2},
 {"seal-unavailable keeps unsent facts",503,envelope("seal_unavailable"),2},
}) do
 scene(case[1],function()
  reset();local c=granted_client();next_response_body=assignment_body();assert_true(fetch(c,"exp-checkout",{age_band="adult"}).assigned)
  assert_equal(c:apply_experiment_variant("exp-checkout"),"treatment")
  assert_true(c:track_outcome("exp-checkout","score",1))
  local list=c.experiments.pending_exposure["exp-checkout"];assert_equal(#list,2,"two owed controls")
  local n=0
  responder=function(url,_,cb)
   if not url:find('/experiments/exposures',1,true) then return false end
   n=n+1;cb(nil,nil,{status=case[2],response=case[3]});return true
  end
  c.experiments:seal_application("exp-checkout",list[1])
  assert_equal(n,1,"real apply HTTP callback ran")
  assert_equal(#(c.experiments.pending_exposure["exp-checkout"] or {}),case[4],"owed population")
 end)
end
scene("the apply request names this SDK",function()
 reset();local c=granted_client();next_response_body=assignment_body();assert_true(fetch(c,"exp-checkout",{age_band="adult"}).assigned)
 assert_equal(c:apply_experiment_variant("exp-checkout"),"treatment")
 local list=c.experiments.pending_exposure["exp-checkout"];assert_true(list and #list>0,"an owed exposure")
 local before=#requests
 c.experiments:seal_application("exp-checkout",list[1])
 local apply
 for i=before+1,#requests do if requests[i].url:find("/experiments/exposures",1,true) then apply=requests[i] end end
 assert_true(apply~=nil,"the apply was sent")
 assert_equal(apply.headers["X-ShardPilot-SDK"],"defold/" .. require("shardpilot.version").VERSION,"the apply names this SDK")
end)

for _,body in ipairs({
 '{"error":{"code":"subject_id_invalid","code":"future"}}',
 '{"error":{"code":"future","code":"subject_id_invalid"}}',
 '{"error":{"code":"future","c\\u006fde":"subject_id_invalid"}}',
 '{"error":[{"code":"subject_id_invalid"}]}',
 '{"error":{"code":["subject_id_invalid"]}}',
 '{"error":{"code":"subject_id_invalid"}} trailing',
 '<html>subject_id_invalid</html>',
 'null',
}) do
 scene("malformed envelope status-only "..body,function()
  reset();local c=granted_client();next_status=400;next_response_body=body
  fetch(c,"exp-checkout");assert_equal(#assignment_requests(),1,"malformed envelope cannot remint")
 end)
end
scene("remint budget is shared by both codes",function()
 reset();local c=granted_client();local n=0
 responder=function(url,_,cb)
  if not is_assignment_request({url=url}) then return false end
  n=n+1;cb(nil,nil,{status=400,response=envelope(n==1 and "subject_id_invalid" or "subject_pii_marker")});return true
 end
 local result=fetch(c,"exp-checkout");assert_equal(n,2);assert_equal(result.error,"bad_request")
 fetch(c,"exp-checkout");assert_equal(n,3,"second host fetch cannot remint again")
end)
scene("typed remint revalidation preserves targeting",function()
 reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{age_band="adult",geo="GB"})
 local subject=query_params(assignment_requests()[1].url).subject_key;local n=0
 responder=function(url,_,cb)
  if not is_assignment_request({url=url}) then return false end
  n=n+1;assert_equal(query_params(url).geo,"GB");cb(nil,nil,{status=n==1 and 400 or 200,response=n==1 and envelope("subject_pii_marker") or assignment_body()});return true
 end
 advance_seconds(400);c:update(0);assert_equal(n,2);assert_true(subject~=query_params(assignment_requests()[3].url).subject_key)
end)
for _,status in ipairs({403,404,500}) do
 scene("remint code on wrong status "..status,function()
  reset();local c=granted_client();next_status=status;next_response_body=envelope("subject_id_invalid")
  fetch(c,"exp-checkout");assert_equal(#assignment_requests(),1)
 end)
end
scene("disabled latch reports disabled to raced callback and resumes explicitly",function()
 reset();local diagnostics={};local c=granted_client({diagnostics=function(v)diagnostics[#diagnostics+1]=v end})
 next_response_body=assignment_body();fetch(c,"exp-checkout");local held,results={},{}
 responder=function(url,_,cb)if is_assignment_request({url=url})then held[#held+1]=cb;return true end end
 c:fetch_experiment_assignment("exp-checkout",function(v)results[1]=v end)
 c:fetch_experiment_assignment("other",function(v)results[2]=v end)
 assert_equal(#held,2)
 held[1](nil,nil,{status=403,response=envelope("experiments_disabled")})
 held[2](nil,nil,{status=200,response=assignment_body({experiment_key="other"})})
 assert_equal(results[1].error,"disabled");assert_equal(results[2].error,"disabled")
 assert_nil(c:experiment_variant("exp-checkout"));advance_seconds(400);c:update(0);assert_equal(#held,2,"disabled cadence dispatched")
 local found=false;for _,v in ipairs(diagnostics)do if v.status=="disabled" and v.code=="experiments_disabled" then found=true end end;assert_true(found,"missing disabled diagnostic")
 responder=nil;next_status=200;next_response_body=assignment_body();assert_true(fetch(c,"exp-checkout").assigned)
 assert_equal(c:experiment_variant("exp-checkout"),"treatment")
end)
for _,route in ipairs({"exposures","outcomes"}) do
 for _,code in ipairs({"version_mismatch","variant_mismatch","unit_not_recordable","future_code","VERSION_MISMATCH"})do
  scene(route.." refusal "..code,function()
   reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{age_band="adult",geo="GB"})
   c:apply_experiment_variant("exp-checkout");if route=="outcomes"then c:track_outcome("exp-checkout","score",1);table.remove(c.experiments.pending_exposure["exp-checkout"],1)end
   local record=c.experiments.pending_exposure["exp-checkout"][1];local n=0
   responder=function(url,_,cb)
    if url:find('/experiments/'..route,1,true)then n=n+1;cb(nil,nil,{status=409,response=envelope(code)});return true end
    if is_assignment_request({url=url})then assert_equal(query_params(url).geo,"GB");cb(nil,nil,{status=200,response=assignment_body({version=4,variant_key="fresh"})});return true end
   end
   c.experiments:seal_application("exp-checkout",record);assert_equal(n,1);assert_nil(c.experiments.pending_exposure["exp-checkout"])
   local known=code=="version_mismatch" or code=="variant_mismatch" or code=="unit_not_recordable"
   assert_equal(#assignment_requests(),known and 2 or 1,"assignment refetch count")
   assert_equal(c:experiment_variant("exp-checkout"),known and "fresh" or "treatment")
  end)
 end
end
for _,later in ipairs({"pending","installed"})do
 scene("apply mismatch cannot supersede "..later.." host request",function()
  reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{geo="GB"})
  c:apply_experiment_variant("exp-checkout");local held_apply,held_fetch
  responder=function(url,_,cb)
   if is_assignment_request({url=url})then held_fetch=cb;return true end
   if url:find('/experiments/exposures',1,true)then held_apply=cb;return true end
  end
  c.experiments:seal_application("exp-checkout",c.experiments.pending_exposure["exp-checkout"][1]);assert_true(held_apply~=nil)
  c:fetch_experiment_assignment("exp-checkout",{geo="FR"},function()end);assert_true(held_fetch~=nil)
  if later=="installed"then held_fetch(nil,nil,{status=200,response=assignment_body({version=4,variant_key="newer"})})end
  held_apply(nil,nil,{status=409,response=envelope("version_mismatch")})
  assert_equal(#assignment_requests(),2,"redundant refetch outranked host request")
  if later=="pending"then held_fetch(nil,nil,{status=200,response=assignment_body({version=4,variant_key="newer"})})end
  assert_equal(c:experiment_variant("exp-checkout"),"newer")
 end)
end
-- The cadence leaves its fetch right after the owed apply in the same tick.
-- A cadence attempt that fails or is still in flight has superseded
-- nothing, so the mismatch must still refetch with the applied targeting.
for _,cadence in ipairs({"failed","pending"})do
 scene("apply mismatch refetches past a "..cadence.." cadence fetch",function()
  reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{geo="GB"})
  c:apply_experiment_variant("exp-checkout");local held_apply,held_cadence,corrective
  responder=function(url,_,cb)
   if url:find('/experiments/exposures',1,true)then held_apply=cb;return true end
   if not is_assignment_request({url=url})then return false end
   assert_equal(query_params(url).geo,"GB")
   if not corrective then
    if cadence=="failed"then cb(nil,nil,{status=500,response=envelope("internal")})else held_cadence=cb end
    return true
   end
   cb(nil,nil,{status=200,response=assignment_body({version=4,variant_key="fresh"})});return true
  end
  advance_seconds(400);c:update(0)
  assert_true(held_apply~=nil,"tick did not send the owed apply");assert_equal(#assignment_requests(),2,"tick did not send the cadence fetch")
  corrective=true;held_apply(nil,nil,{status=409,response=envelope("version_mismatch")})
  assert_equal(#assignment_requests(),3,"a "..cadence.." cadence fetch suppressed the refetch")
  assert_equal(c:experiment_variant("exp-checkout"),"fresh")
  if held_cadence then
   held_cadence(nil,nil,{status=200,response=assignment_body()})
   assert_equal(c:experiment_variant("exp-checkout"),"fresh","the older cadence answer outranked the refetch")
  end
 end)
end
-- A pending host request defers the refetch: sent once if the host request
-- ends without installing, dropped if it installs a newer assignment.
for _,host in ipairs({"failed","installed"})do
 scene("apply mismatch refetch waits for a host request that "..host,function()
  reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{geo="GB"})
  c:apply_experiment_variant("exp-checkout");local held_apply,held_fetch
  responder=function(url,_,cb)
   if url:find('/experiments/exposures',1,true)then held_apply=cb;return true end
   if not is_assignment_request({url=url})then return false end
   if not held_fetch then held_fetch=cb;return true end
   assert_equal(query_params(url).geo,"GB");cb(nil,nil,{status=200,response=assignment_body({version=4,variant_key="fresh"})});return true
  end
  c.experiments:seal_application("exp-checkout",c.experiments.pending_exposure["exp-checkout"][1]);assert_true(held_apply~=nil)
  c:fetch_experiment_assignment("exp-checkout",{geo="FR"},function()end);assert_true(held_fetch~=nil)
  held_apply(nil,nil,{status=409,response=envelope("version_mismatch")})
  assert_equal(#assignment_requests(),2,"refetch outranked the pending host request")
  if host=="failed"then
   held_fetch(nil,nil,{status=500,response=envelope("internal")})
   assert_equal(#assignment_requests(),3,"refetch lost when the host request failed")
   assert_equal(c:experiment_variant("exp-checkout"),"fresh")
  else
   held_fetch(nil,nil,{status=200,response=assignment_body({version=4,variant_key="newer"})})
   assert_equal(#assignment_requests(),2,"refetch sent after a newer assignment installed")
   assert_equal(c:experiment_variant("exp-checkout"),"newer")
  end
 end)
end
scene("owed refetch waits for the latest host request",function()
 reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{geo="GB"})
 c:apply_experiment_variant("exp-checkout");local held_apply,held={},{}
 responder=function(url,_,cb)
  if url:find('/experiments/exposures',1,true)then held_apply[1]=cb;return true end
  if not is_assignment_request({url=url})then return false end
  held[#held+1]=cb;return true
 end
 c.experiments:seal_application("exp-checkout",c.experiments.pending_exposure["exp-checkout"][1])
 c:fetch_experiment_assignment("exp-checkout",{geo="FR"},function()end)
 c:fetch_experiment_assignment("exp-checkout",{geo="DE"},function()end);assert_equal(#held,2)
 held_apply[1](nil,nil,{status=409,response=envelope("version_mismatch")})
 held[1](nil,nil,{status=500,response=envelope("internal")})
 assert_equal(#held,2,"an older host request released the refetch while a newer one was pending")
 held[2](nil,nil,{status=200,response=assignment_body({version=4,variant_key="newer"})})
 assert_equal(#held,2,"refetch sent after a newer assignment installed");assert_equal(c:experiment_variant("exp-checkout"),"newer")
end)
scene("owed refetch is dropped when the subject changes before the host request ends",function()
 reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{geo="GB"})
 c:apply_experiment_variant("exp-checkout");local record=c.experiments.pending_exposure["exp-checkout"][1]
 next_response_body=not_assigned_body(nil);fetch(c,"exp-checkout");assert_nil(c:experiment_variant("exp-checkout"))
 assert_equal(c.experiments.pending_exposure["exp-checkout"][1],record,"the withdrawn assignment's occurrence stays owed")
 local held_apply,held_fetch
 responder=function(url,_,cb)
  if url:find('/experiments/exposures',1,true)then held_apply=cb;return true end
  if not is_assignment_request({url=url})then return false end
  if not held_fetch then held_fetch=cb;return true end
  cb(nil,nil,{status=500,response=envelope("internal")});return true
 end
 c.experiments:seal_application("exp-checkout",record);assert_true(held_apply~=nil)
 c:fetch_experiment_assignment("exp-checkout",{geo="FR"},function()end);assert_true(held_fetch~=nil)
 held_apply(nil,nil,{status=409,response=envelope("version_mismatch")});assert_equal(#assignment_requests(),3)
 local subject=c.experiments:current_subject_id()
 held_fetch(nil,nil,{status=400,response=envelope("subject_id_invalid")})
 assert_true(c.experiments:current_subject_id()~=subject,"the host request did not re-mint the subject")
 assert_equal(#assignment_requests(),4,"refetch sent for the re-minted subject")
end)
scene("apply-disabled diagnosis keeps occurrence and halts retry",function()
 reset();local diagnostics={};local c=granted_client({diagnostics=function(v)diagnostics[#diagnostics+1]=v end})
 next_response_body=assignment_body();fetch(c,"exp-checkout");c:apply_experiment_variant("exp-checkout")
 local record=c.experiments.pending_exposure["exp-checkout"][1];local n=0
 responder=function(url,_,cb)if url:find('/experiments/exposures',1,true)then n=n+1;cb(nil,nil,{status=403,response=envelope("experiment_apply_disabled")});return true end end
 c.experiments:tick(0);assert_equal(n,1);assert_equal(c.experiments.pending_exposure["exp-checkout"][1],record)
 advance_seconds(400);c.experiments:tick(0);assert_equal(n,1)
 local found=false;for _,v in ipairs(diagnostics)do if v.status=="disabled" and v.code=="experiment_apply_disabled"then found=true end end;assert_true(found,"missing disabled diagnostic")
end)

for _,case in ipairs({
 {"age detail on wrong status",400,envelope("not_assigned",{{field="reason",code="age_ineligible"}}),1},
 {"age detail on unknown code",409,envelope("future_code",{{field="reason",code="age_ineligible"}}),1},
 {"age detail object is not array",409,envelope("not_assigned",{field="reason",code="age_ineligible"}),1},
 {"duplicate age detail is ambiguous",409,'{"error":{"code":"not_assigned","details":[{"field":"reason","code":"future","code":"age_ineligible"}]}}',1},
 {"outcome age withdrawal",409,envelope("not_assigned",{{field="reason",code="age_ineligible"}}),0},
 {"outcome real-subject withdrawal",403,envelope("real_subjects_disabled"),0},
})do
 scene(case[1],function()
  reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout",{age_band="adult"})
  c:apply_experiment_variant("exp-checkout");c:track_outcome("exp-checkout","score",1);c:track_outcome("exp-checkout","score",2)
  local list=c.experiments.pending_exposure["exp-checkout"];table.remove(list,1);assert_equal(#list,2)
  local n=0;responder=function(url,_,cb)if url:find('/experiments/outcomes',1,true)then n=n+1;cb(nil,nil,{status=case[2],response=case[3]});return true end end
  c.experiments:seal_application("exp-checkout",list[1]);assert_equal(n,1)
  assert_equal(#(c.experiments.pending_exposure["exp-checkout"] or {}),case[4])
 end)
end
scene("old subject fact cannot refetch for new subject",function()
 reset();local c=granted_client();next_response_body=assignment_body();fetch(c,"exp-checkout")
 c:apply_experiment_variant("exp-checkout");local old=c.experiments.pending_exposure["exp-checkout"][1]
 local n=0;responder=function(url,_,cb)
  if is_assignment_request({url=url})then n=n+1;cb(nil,nil,{status=n==1 and 400 or 200,response=n==1 and envelope("subject_id_invalid") or assignment_body({experiment_key="other"})});return true end
 end
 fetch(c,"other");assert_equal(n,2);assert_true(old.entry.subject_key~=c.experiments:current_subject_id())
 responder=function(url,_,cb)
  if url:find('/experiments/exposures',1,true)then cb(nil,nil,{status=409,response=envelope("version_mismatch")});return true end
  if is_assignment_request({url=url})then n=n+1;cb(nil,nil,{status=200,response=assignment_body()});return true end
 end
 c.experiments:seal_application("exp-checkout",old);assert_equal(n,2,"retired subject triggered fresh assignment")
 assert_nil(c.experiments.pending_exposure["exp-checkout"]);assert_nil(c:experiment_variant("exp-checkout"))
end)

print(string.format("error-code total: %d pass, %d fail",pass,fail))
assert_equal(fail,0,"experiment error-code actions")
end)()
