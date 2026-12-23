package.path = "./?.lua;./?/init.lua;" .. package.path

socket = {
	now = 1000,
	gettime = function()
		return socket.now
	end,
}

sys = {
	get_sys_info = function()
		return { system_name = "Linux" }
	end,
}

window = {
	WINDOW_EVENT_ICONIFIED = 1,
	WINDOW_EVENT_DEICONIFIED = 2,
	WINDOW_EVENT_FOCUS_LOST = 3,
	WINDOW_EVENT_FOCUS_GAINED = 4,
}

local requests = {}

http = {
	request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = {
			url = url,
			method = method,
			headers = headers,
			body = body,
			options = options,
		}
		callback(nil, nil, { status = 202, response = '{"accepted":1}' })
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
	error("unsupported type: " .. value_type)
end

local function decode_json(text)
	local pos = 1
	local len = #text

	local function skip_ws()
		while pos <= len do
			local ch = text:sub(pos, pos)
			if ch == " " or ch == "\t" or ch == "\n" or ch == "\r" then
				pos = pos + 1
			else
				break
			end
		end
	end

	local parse_value

	local function parse_string()
		pos = pos + 1
		local out = {}
		while pos <= len do
			local ch = text:sub(pos, pos)
			if ch == '"' then
				pos = pos + 1
				return table.concat(out)
			elseif ch == "\\" then
				local nxt = text:sub(pos + 1, pos + 1)
				if nxt == "n" then
					out[#out + 1] = "\n"
				elseif nxt == "r" then
					out[#out + 1] = "\r"
				elseif nxt == "t" then
					out[#out + 1] = "\t"
				else
					out[#out + 1] = nxt
				end
				pos = pos + 2
			else
				out[#out + 1] = ch
				pos = pos + 1
			end
		end
		error("unterminated string")
	end

	local function parse_array()
		pos = pos + 1
		local arr = {}
		skip_ws()
		if text:sub(pos, pos) == "]" then
			pos = pos + 1
			return arr
		end
		while pos <= len do
			arr[#arr + 1] = parse_value()
			skip_ws()
			local ch = text:sub(pos, pos)
			if ch == "]" then
				pos = pos + 1
				return arr
			elseif ch == "," then
				pos = pos + 1
			else
				error("expected , or ] at " .. pos)
			end
		end
		error("unterminated array")
	end

	local function parse_object()
		pos = pos + 1
		local obj = {}
		skip_ws()
		if text:sub(pos, pos) == "}" then
			pos = pos + 1
			return obj
		end
		while pos <= len do
			skip_ws()
			local key = parse_string()
			skip_ws()
			assert(text:sub(pos, pos) == ":", "expected : at " .. pos)
			pos = pos + 1
			obj[key] = parse_value()
			skip_ws()
			local ch = text:sub(pos, pos)
			if ch == "}" then
				pos = pos + 1
				return obj
			elseif ch == "," then
				pos = pos + 1
			else
				error("expected , or } at " .. pos)
			end
		end
		error("unterminated object")
	end

	parse_value = function()
		skip_ws()
		local ch = text:sub(pos, pos)
		if ch == '"' then
			return parse_string()
		elseif ch == "[" then
			return parse_array()
		elseif ch == "{" then
			return parse_object()
		elseif text:sub(pos, pos + 3) == "true" then
			pos = pos + 4
			return true
		elseif text:sub(pos, pos + 4) == "false" then
			pos = pos + 5
			return false
		elseif text:sub(pos, pos + 3) == "null" then
			pos = pos + 4
			return nil
		else
			local num = text:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
			assert(num and num ~= "", "invalid token at " .. pos .. ": " .. text:sub(pos, pos + 20))
			pos = pos + #num
			return tonumber(num)
		end
	end

	return parse_value()
end

json = {
	encode = encode_value,
	decode = decode_json,
}

local sdk = require "shardpilot.sdk"
local gameplay = require "shardpilot.gameplay"

local function make_client(overrides, grant)
	local cfg = {
		ingest_url = "https://ingest.example.test",
		publishable_key = "sp_ingest_test_key",
		workspace_key = "ws_test",
		app_key = "app_test",
		environment_key = "prod",
		app_version = "1.0.0",
		spool_enabled = false,
		request_compression_enabled = false,
		platform = "android",
		session_timeout_seconds = 600,
	}
	if overrides then
		for k, v in pairs(overrides) do
			cfg[k] = v
		end
	end
	local client, err = sdk.new(cfg)
	assert(client, "sdk.new failed: " .. tostring(err))
	if grant ~= false then
		local ok, cerr = client:set_consent(true)
		assert(ok, "set_consent failed: " .. tostring(cerr))
	end
	requests = {}
	return client
end

local function drain_requests()
	local out = {}
	for _, req in ipairs(requests) do
		if req.url:find("/v1/events:batch", 1, true) then
			local payload = decode_json(req.body)
			for _, ev in ipairs(payload.events or {}) do
				if ev.event_name ~= "app.session_started"
					and ev.event_name ~= "app.session_ended"
					and ev.event_name ~= "app.backgrounded" then
					out[#out + 1] = ev
				end
			end
		end
	end
	requests = {}
	return out
end

local function flush_events(client)
	local ok, err = client:flush(10)
	assert(ok, "flush failed: " .. tostring(err))
	return drain_requests()
end

local function numbers_equal(a, b)
	if type(a) == "number" and type(b) == "number" then
		if a == b then
			return true
		end
		local scale = math.max(math.abs(a), math.abs(b), 1)
		return math.abs(a - b) <= scale * 1e-12
	end
	return a == b
end

-- Core exposes screen_view, feature_used, start_tutorial and names nothing of games.
assert(sdk.start_progression == nil and sdk.current_progression == nil and sdk.restore_progression == nil)
assert(sdk.earn == nil and sdk.spend == nil and sdk.screen == nil and sdk.feature == nil)
assert(type(sdk.screen_view) == "function" and type(sdk.feature_used) == "function" and type(sdk.start_tutorial) == "function")
assert(type(sdk.track_level_start) == "function" and type(sdk.track_ad_impression_revenue) == "function")

-- 1. Core tutorial late-start after consent, pre-consent end suppression, and denial emptying
do
	socket.now = 2000
	local client = make_client({ app_key = "app_tut_consent" }, false)
	local tut_open, err1 = client:start_tutorial("onboard_late", { props = { lane = "a" } })
	assert(tut_open ~= nil and not tut_open:is_refused() and err1 == "consent_denied")
	local tut_early, err2 = client:start_tutorial("onboard_early")
	assert(tut_early ~= nil and err2 == "consent_denied")
	local early_ok, early_err = tut_early:complete()
	assert(early_ok == false and early_err == "consent_denied" and tut_early:is_ended())

	socket.now = 2004
	assert(client:set_consent(true))
	local late_events = flush_events(client)
	assert(#late_events == 1, "expected 1 late tutorial_start, got " .. #late_events)
	assert(late_events[1].event_name == "tutorial_start" and late_events[1].props.tutorial_id == "onboard_late")
	assert(late_events[1].props.lane == "a")

	assert(tut_open:step("step_two", 2))
	assert(tut_open:complete())
	local done_events = flush_events(client)
	assert(#done_events == 2)
	assert(done_events[1].event_name == "tutorial_step_complete" and done_events[1].props.step_order == 2)
	assert(done_events[2].event_name == "tutorial_complete" and done_events[2].props.duration_ms == 4000)

	local open_tut = assert(client:start_tutorial("onboard_denied"))
	assert(client:set_consent(false))
	assert(open_tut:is_ended())
	local step_ok, step_err = open_tut:step("after_deny", 1)
	assert(step_ok == false and step_err == "consent_denied")
	client:shutdown()
end

-- 2. Singleton module, backward clock shift, 1-minute/background/shutdown resource flush, and own-props standalone
do
	socket.now = 10000
	local uninit_p, uerr = gameplay.start_progression("level")
	assert(uninit_p ~= nil and uninit_p:is_refused() and uerr == "client_not_initialized")
	local ufin_ok, ufin_err = uninit_p:finish("success")
	assert(ufin_ok == false and ufin_err == "client_not_initialized")
	local uninit_t, uterr = sdk.start_tutorial("intro")
	assert(uninit_t ~= nil and uninit_t:is_refused() and uterr == "not_initialized")

	assert(sdk.init({
		ingest_url = "https://ingest.example.test",
		publishable_key = "sp_ingest_test_key",
		workspace_key = "ws_test",
		app_key = "app_singleton",
		environment_key = "prod",
		app_version = "1.0.0",
		spool_enabled = false,
		request_compression_enabled = false,
		platform = "android",
	}))
	assert(sdk.set_consent(true))
	requests = {}

	-- Validation checks on singleton
	local ok, rerr = sdk.screen_view("home", { sp_internal = true })
	assert(ok == false and rerr == "reserved_prop_prefix")
	ok, rerr = sdk.feature_used("search", { sp_flag = 1 })
	assert(ok == false and rerr == "reserved_prop_prefix")
	ok, rerr = gameplay.earn("coins", 10, "reward", { props = { sp_extra = 2 } })
	assert(ok == false and rerr == "reserved_prop_prefix")
	ok, rerr = gameplay.earn("", 10, "reward")
	assert(ok == false and rerr == "invalid_resource")

	local live = assert(gameplay.start_progression("wave", "wave_five", { index = 5 }))
	assert(gameplay.current_progression("wave") == live)
	ok, rerr = live:reopen()
	assert(ok == false and rerr == "not_ended")
	ok, rerr = live:finish(nil)
	assert(ok == false and rerr == "invalid_result")

	-- Clock backward shift preserves foreground elapsed time
	socket.now = 10004
	sdk.update(0)
	socket.now = 9994
	sdk.update(0)
	socket.now = 9997
	assert(live:finish("success", { score = 700 }))
	assert(sdk.flush(10))
	local got = drain_requests()
	assert(#got == 2 and got[2].event_name == "progression_end" and got[2].props.duration_ms == 7000)

	-- 1-minute resource bucket flush + own-props standalone (count omitted when 1)
	assert(gameplay.spend("energy", 3, "craft", { balance_after = 47 }))
	assert(gameplay.spend("energy", 2, "craft", { balance_after = 45 }))
	assert(gameplay.spend("energy", 1, "craft", { balance_after = 44, props = { slot = 2 } }))
	assert(sdk.flush(10))
	local mid = drain_requests()
	assert(#mid == 1, "expected only standalone own-props spend immediately, got " .. #mid)
	assert(mid[1].event_name == "economy_tx" and mid[1].schema_version == 3)
	assert(mid[1].props.amount == 1 and mid[1].props.count == nil and mid[1].props.slot == 2)

	socket.now = 10057 -- +60s
	sdk.update(0)
	assert(sdk.flush(10))
	local after_min = drain_requests()
	assert(#after_min == 1 and after_min[1].props.amount == 5 and after_min[1].props.count == 2 and after_min[1].props.balance_after == 45)

	-- Before-background flush (count omitted when 1)
	assert(gameplay.earn("gems", 7, "quest", { balance_after = 7 }))
	sdk.on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
	local bg_events = drain_requests()
	assert(#bg_events == 1 and bg_events[1].props.amount == 7 and bg_events[1].props.count == nil)
	sdk.on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)

	-- Clean shutdown flush
	assert(gameplay.earn("gems", 15, "daily_login", { balance_after = 22 }))
	assert(gameplay.earn("gems", 10, "daily_login", { balance_after = 32 }))
	sdk.shutdown()
	local shut_events = drain_requests()
	assert(#shut_events == 1 and shut_events[1].props.amount == 25 and shut_events[1].props.count == 2 and shut_events[1].props.balance_after == 32)
end

-- 3. Canonical conformance runner against verbatim conformance/gameplay-v1.json
do
	local file = assert(io.open("conformance/gameplay-v1.json", "r"), "missing conformance/gameplay-v1.json")
	local raw = file:read("*a")
	file:close()
	local spec = decode_json(raw)
	assert(spec.spec_version == "gameplay-v1" and spec.contract_name == "gameplay-layer")
	assert(spec.modules.defold.module == "shardpilot.gameplay")

	local total_events_verified = 0

	local function verify_events(emitted, expected_list, handles, label)
		assert(#emitted == #expected_list, label .. " expected " .. #expected_list .. " events, got " .. #emitted)
		for idx, exp_ev in ipairs(expected_list) do
			local ev = emitted[idx]
			assert(ev.event_name == exp_ev.event_name, label .. " event[" .. idx .. "] name mismatch: got " .. tostring(ev.event_name) .. " expected " .. tostring(exp_ev.event_name))
			assert(ev.schema_version == exp_ev.schema_version, label .. " event[" .. idx .. "] schema_version mismatch: got " .. tostring(ev.schema_version))
			for key, val in pairs(exp_ev.props or {}) do
				assert(numbers_equal(ev.props[key], val),
					label .. " event[" .. idx .. "] prop " .. key .. " mismatch: got " .. tostring(ev.props[key]) .. " expected " .. tostring(val))
			end
			for _, key in ipairs(exp_ev.omitted_props or {}) do
				assert(ev.props[key] == nil, label .. " event[" .. idx .. "] prop " .. key .. " must be omitted, got " .. tostring(ev.props[key]))
			end
			for key, kind in pairs(exp_ev.generated_props or {}) do
				local val = ev.props[key]
				assert(type(val) == "string" and #val > 0, label .. " generated prop " .. key .. " missing")
				if kind == "non_empty_uuid" then
					assert(val:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil,
						label .. " generated prop " .. key .. " is not UUID: " .. tostring(val))
				end
			end
			for key, ref_handle in pairs(exp_ev.same_handle_prop or {}) do
				local ref_id = handles[ref_handle] and handles[ref_handle].id
				assert(ref_id ~= nil and ev.props[key] == ref_id,
					label .. " prop " .. key .. " must match handle " .. ref_handle .. " (" .. tostring(ref_id) .. "), got " .. tostring(ev.props[key]))
			end
			for key, ref_handle in pairs(exp_ev.distinct_handle_prop or {}) do
				local ref_id = handles[ref_handle] and handles[ref_handle].id
				assert(ref_id ~= nil and ev.props[key] ~= ref_id,
					label .. " prop " .. key .. " must differ from handle " .. ref_handle)
			end
			total_events_verified = total_events_verified + 1
		end
	end

	local function run_case(case_def, case_index)
		socket.now = 50000 + case_index * 10000
		local initial_grant = (case_def.initial_consent ~= "unknown")
		local client = make_client({ app_key = "conf_client_" .. case_index, source = "client" }, initial_grant)
		local server = make_client({ app_key = "conf_server_" .. case_index, source = "backend" }, true)
		local client_gp = gameplay.new(client)
		local server_gp = gameplay.new(server)
		local handles = {}

		local function actor_pair(actor)
			if actor == "server" then
				return server, server_gp
			end
			return client, client_gp
		end

		local function resolve_handle(ref)
			if type(ref) == "string" and handles[ref] ~= nil then
				return handles[ref]
			end
			return ref
		end

		for idx, step in ipairs(case_def.steps) do
			local label = case_def.id .. "[" .. idx .. "]"
			local c, gp = actor_pair(step.actor)

			if step.action == "advance_clock_ms" then
				socket.now = socket.now + (step.ms / 1000)
			elseif step.action == "background" then
				c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
				local emitted = drain_requests()
				if step.expect_events then
					verify_events(emitted, step.expect_events, handles, label)
				end
			elseif step.action == "foreground" then
				c:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
				requests = {}
			elseif step.action == "identify" then
				assert(c:identify(step.user_id))
				requests = {}
			elseif step.action == "set_consent" then
				assert(c:set_consent(step.granted))
				if step.expect_events then
					local emitted = step.granted and flush_events(c) or drain_requests()
					verify_events(emitted, step.expect_events, handles, label)
				else
					requests = {}
				end
			elseif step.action == "restart" then
				local emitted = flush_events(client)
				assert(#emitted == (step.expect_events or 0), label .. " restart emitted unexpected events: " .. #emitted)
				client:shutdown()
				requests = {}
				client = make_client({ app_key = "conf_client_relaunch_" .. case_index, source = "client" }, true)
				client_gp = gameplay.new(client)
			elseif step.action == "call" then
				local args = step.args or {}
				local exp = step.expect
				local repeat_n = step["repeat"] or 1
				local ok, err, obj

				for _ = 1, repeat_n do
					if step.call == "progression.start" then
						obj, err = gp:start_progression(args.kind, args.name, {
							index = args.index,
							attempt = args.attempt,
							mode = args.mode,
							uuid = args.uuid,
							parent = resolve_handle(args.parent),
							props = args.props,
						})
						ok = (obj ~= nil and not obj:is_refused() and err == nil)
						if step.handle then
							handles[step.handle] = obj
						end
					elseif step.call == "progression.current" then
						obj = gp:current_progression(args.kind, args.name)
						ok = true
						err = nil
						if step.handle then
							handles[step.handle] = obj
						end
					elseif step.call == "progression.restore" then
						obj, err = gp:restore_progression(args.id, args.kind, args.name, {
							index = args.index,
							attempt = args.attempt,
							mode = args.mode,
							parent = resolve_handle(args.parent),
							elapsed_ms = args.elapsed_ms,
							props = args.props,
						})
						ok = (obj ~= nil and not obj:is_refused() and err == nil)
						if step.handle then
							handles[step.handle] = obj
						end
					elseif step.call == "progression.finish" then
						local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
						ok, err = target:finish(args.result, {
							score = args.score,
							reason = args.reason,
							duration_ms = args.duration_ms,
							props = args.props,
						})
						obj = target
					elseif step.call == "progression.reopen" then
						local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
						ok, err = target:reopen()
						obj = target
					elseif step.call == "resources.earn" then
						ok, err = gp:earn(args.resource, args.amount, args.reason, {
							item_type = args.item_type,
							item_id = args.item_id,
							balance_after = args.balance_after,
							progression = resolve_handle(args.progression),
							props = args.props,
						})
					elseif step.call == "resources.spend" then
						ok, err = gp:spend(args.resource, args.amount, args.reason, {
							item_type = args.item_type,
							item_id = args.item_id,
							balance_after = args.balance_after,
							progression = resolve_handle(args.progression),
							props = args.props,
						})
					elseif step.call == "core.screen_view" then
						ok, err = c:screen_view(args.name, args.props)
					elseif step.call == "core.feature_used" then
						ok, err = c:feature_used(args.key, args.props)
					elseif step.call == "core.start_tutorial" then
						obj, err = c:start_tutorial(args.id, {
							resumed = args.resumed,
							props = args.props,
						})
						ok = (obj ~= nil and not obj:is_refused() and err == nil)
						if step.handle then
							handles[step.handle] = obj
						end
					elseif step.call == "tutorial.step" then
						local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
						ok, err = target:step(args.name, args.index, args.props)
						obj = target
					elseif step.call == "tutorial.complete" then
						local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
						ok, err = target:complete(args.props)
						obj = target
					elseif step.call == "tutorial.skip" then
						local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
						ok, err = target:skip(args.props)
						obj = target
					else
						error(label .. " unhandled call: " .. tostring(step.call))
					end
				end

				assert(ok == exp.accepted, label .. " accepted mismatch: got " .. tostring(ok) .. " err=" .. tostring(err))
				assert(err == exp.error, label .. " error mismatch: got " .. tostring(err) .. " expected " .. tostring(exp.error))
				if exp.handle_usable ~= nil then
					local usable = (obj ~= nil and not obj:is_refused())
					assert(usable == exp.handle_usable, label .. " handle_usable mismatch: got " .. tostring(usable))
				end
				if exp.matches_handle ~= nil then
					assert(obj == handles[exp.matches_handle], label .. " matches_handle mismatch for " .. tostring(exp.matches_handle))
				elseif exp.matches_handle == nil and step.call == "progression.current" then
					assert(obj == nil, label .. " expected nil current_progression")
				end

				local expected_events = {}
				if exp.events ~= nil then
					expected_events = exp.events
				elseif exp.event ~= nil then
					expected_events = { exp.event }
				end
				local emitted = flush_events(c)
				verify_events(emitted, expected_events, handles, label)
			else
				error(label .. " unknown action: " .. tostring(step.action))
			end
		end

		client:shutdown()
		server:shutdown()
	end

	local ran_scripts = 0
	for i, s in ipairs(spec.scripts) do
		ran_scripts = ran_scripts + 1
		run_case(s, i)
	end
	local ran_checks = 0
	for i, c in ipairs(spec.contract_checks or {}) do
		ran_checks = ran_checks + 1
		run_case(c, 100 + i)
	end
	assert(ran_scripts == 8, "expected 8 conformance scripts, ran " .. ran_scripts)
	assert(ran_checks == 3, "expected 3 contract checks, ran " .. ran_checks)
	assert(total_events_verified == 57, "expected 57 verified conformance events, got " .. total_events_verified)
end

print("shardpilot defold gameplay layer tests passed (57/57 conformance events)")
