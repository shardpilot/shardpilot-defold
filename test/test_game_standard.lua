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

local function make_client(overrides)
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
	}
	if overrides then
		for k, v in pairs(overrides) do
			cfg[k] = v
		end
	end
	local client, err = sdk.new(cfg)
	assert(client, "sdk.new failed: " .. tostring(err))
	local ok, cerr = client:set_consent(true)
	assert(ok, "set_consent failed: " .. tostring(cerr))
	requests = {}
	return client
end

local function flush_events(client)
	local ok, err = client:flush(10)
	assert(ok, "flush failed: " .. tostring(err))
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

-- 1. Capability and absence of client purchase call
assert(sdk.supports("game_standard_v1") == true, "expected game_standard_v1 capability")
assert(sdk.purchase == nil, "client SDK must not expose purchase()")

-- 2. Level round: won, lost (default & custom reason), left (with & without reason_detail), explicit duration
do
	socket.now = 1000
	local client = make_client()
	local ok, err, warn = client:round_started("level", "w1-1")
	assert(ok == true and err == nil and warn == nil)
	socket.now = 1004.5
	ok, err = client:round_ended("won", 1200)
	assert(ok == true and err == nil)

	local events = flush_events(client)
	assert(#events == 2, "expected 2 level events, got " .. #events)
	assert(events[1].event_name == "level_start" and events[1].schema_version == 1)
	assert(events[1].props.level_id == "w1-1")
	assert(events[1].props.attempt == 1)
	assert(events[1].props.round_kind == "level")
	assert(events[1].props.mode == nil)

	assert(events[2].event_name == "level_complete" and events[2].schema_version == 1)
	assert(events[2].props.level_id == "w1-1")
	assert(events[2].props.attempt == 1)
	assert(events[2].props.duration_ms == 4500, "got " .. tostring(events[2].props.duration_ms))
	assert(events[2].props.score == 1200)
	assert(events[2].props.round_kind == "level")

	-- Lost with default fail_reason ("lost")
	assert(client:round_started("level", "w1-2", 2, "hard"))
	socket.now = 1006.5
	assert(client:round_ended("lost"))
	events = flush_events(client)
	assert(events[1].props.attempt == 2 and events[1].props.mode == "hard")
	assert(events[2].event_name == "level_fail" and events[2].schema_version == 1)
	assert(events[2].props.fail_reason == "lost")
	assert(events[2].props.mode == "hard")
	assert(events[2].props.round_kind == "level")
	assert(events[2].props.duration_ms == 2000)

	-- Lost with score, custom reason, and explicit duration_ms
	assert(client:round_started("level", "w1-2", 3))
	assert(client:round_ended("lost", 350, "out_of_moves", { duration_ms = 9876 }))
	events = flush_events(client)
	assert(events[2].event_name == "level_fail")
	assert(events[2].props.score == 350)
	assert(events[2].props.fail_reason == "out_of_moves")
	assert(events[2].props.duration_ms == 9876)

	-- Left without and with reason_detail
	assert(client:round_started("level", "w1-3"))
	assert(client:round_ended("left"))
	assert(client:round_started("level", "w1-4"))
	assert(client:round_ended("left", nil, "pause_menu"))
	events = flush_events(client)
	assert(events[2].event_name == "level_fail" and events[2].props.fail_reason == "quit" and events[2].props.reason_detail == nil)
	assert(events[4].event_name == "level_fail" and events[4].props.fail_reason == "quit" and events[4].props.reason_detail == "pause_menu")
	client:shutdown()
end

-- 3. Run round: default stage "run", no win, default fail_reason "run_over", left with quit
do
	socket.now = 2000
	local client = make_client()
	assert(client:round_started("run"))
	local ok, err = client:round_ended("won")
	assert(ok == false and err == "invalid_round_result", "run cannot end as won")
	socket.now = 2005
	assert(client:round_ended("lost"))
	local events = flush_events(client)
	assert(#events == 2, "refused won must emit nothing")
	assert(events[1].event_name == "level_start" and events[1].props.level_id == "run" and events[1].props.round_kind == "run")
	assert(events[2].event_name == "level_fail" and events[2].props.level_id == "run" and events[2].props.fail_reason == "run_over")
	assert(events[2].props.duration_ms == 5000)

	assert(client:round_started("run", "endless", 2, "daily"))
	assert(client:round_ended("left", 4200, "rage_quit", { duration_ms = 12345 }))
	events = flush_events(client)
	assert(events[1].props.level_id == "endless" and events[1].props.attempt == 2 and events[1].props.mode == "daily")
	assert(events[2].props.fail_reason == "quit" and events[2].props.reason_detail == "rage_quit" and events[2].props.score == 4200)
	client:shutdown()
end

-- 4. Match round: auto UUID & explicit match_id, match_start v1, match_end v2 (victory/defeat/voluntary_quit)
do
	socket.now = 3000
	local client = make_client()
	assert(client:round_started("match", "arena_1", nil, "ranked"))
	socket.now = 3012
	assert(client:round_ended("won", 900, nil, { placement = 1 }))
	local events = flush_events(client)
	assert(#events == 2)
	assert(events[1].event_name == "match_start" and events[1].schema_version == 1)
	assert(type(events[1].props.match_id) == "string" and #events[1].props.match_id == 36)
	assert(events[1].props.game_type == "ranked" and events[1].props.stage == "arena_1")

	assert(events[2].event_name == "match_end" and events[2].schema_version == 2)
	assert(events[2].props.match_id == events[1].props.match_id)
	assert(events[2].props.elimination_reason == "victory")
	assert(events[2].props.quit_flag == false)
	assert(events[2].props.survival_time_ms == 12000)
	assert(events[2].props.score == 900 and events[2].props.placement == 1)

	-- Explicit match_id, lost & left
	assert(client:round_started("match", { match_id = "match-abc", mode = "duo", stage = "forest" }))
	assert(client:round_ended("lost", nil, nil, { duration_ms = 8000, placement = 4 }))
	assert(client:round_started("match", { match_id = "match-def" }))
	assert(client:round_ended("left", nil, nil, { duration_ms = 1500 }))
	events = flush_events(client)
	assert(events[2].props.match_id == "match-abc" and events[2].props.elimination_reason == "defeat" and events[2].props.quit_flag == false and events[2].props.placement == 4)
	assert(events[4].props.match_id == "match-def" and events[4].props.elimination_reason == "voluntary_quit" and events[4].props.quit_flag == true and events[4].props.survival_time_ms == 1500)
	client:shutdown()
end

-- 5. Round lifecycle: ended without started, started while open, background pause exclusion, clock set-back
do
	socket.now = 4000
	local client = make_client()
	local ok, err = client:round_ended("won")
	assert(ok == false and err == "round_not_started")
	assert(#flush_events(client) == 0)

	-- Started while open: replaces round without ending previous, returns warning
	local warn
	ok, err, warn = client:round_started("level", "l1")
	assert(ok == true and err == nil and warn == nil)
	socket.now = 4003
	ok, err, warn = client:round_started("level", "l2")
	assert(ok == true and err == nil and warn == "previous_round_open", "expected previous_round_open warning")
	-- Background pause exclusion on mobile (FOCUS_LOST / FOCUS_GAINED):
	-- 3s foreground + 60s background + 2s foreground = 5000ms
	socket.now = 4006
	client:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
	socket.now = 4066
	client:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
	socket.now = 4068
	assert(client:round_ended("won"))
	-- Second end refused
	ok, err = client:round_ended("won")
	assert(ok == false and err == "round_not_started")

	local events = flush_events(client)
	assert(#events == 3, "expected l1 start, l2 start, l2 complete (no l1 end); got " .. #events)
	assert(events[1].event_name == "level_start" and events[1].props.level_id == "l1")
	assert(events[2].event_name == "level_start" and events[2].props.level_id == "l2")
	assert(events[3].event_name == "level_complete" and events[3].props.level_id == "l2")
	assert(events[3].props.duration_ms == 5000, "background time must be excluded, got " .. tostring(events[3].props.duration_ms))

	-- Backward clock jump preserves elapsed duration
	socket.now = 5000
	assert(client:round_started("level", "l3"))
	socket.now = 5004
	client:update(0) -- observes 5004
	socket.now = 4994 -- clock moved back 10s
	client:update(0) -- shifts timers back by 10s
	socket.now = 4997 -- 3 more seconds pass
	assert(client:round_ended("won"))
	events = flush_events(client)
	assert(events[2].props.duration_ms == 7000, "expected 7000ms across clock shift, got " .. tostring(events[2].props.duration_ms))
	client:shutdown()
end

-- 6. Tutorials: started, step duration since previous step, finished total duration excluding background
do
	socket.now = 6000
	local client = make_client()
	assert(client:tutorial_started("onboarding"))
	socket.now = 6002
	assert(client:tutorial_step("onboarding", "welcome", 1))
	socket.now = 6005
	client:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
	socket.now = 6035 -- 30s in background
	client:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
	socket.now = 6037 -- 2 more seconds (step 2 = 3+2 = 5s)
	assert(client:tutorial_step("onboarding", "first_move", 2))
	socket.now = 6038 -- 1 more second (total = 2+5+1 = 8s)
	assert(client:tutorial_finished("onboarding"))

	-- Step & finish without tutorial_started omit duration_ms
	assert(client:tutorial_step("other", "s1", 1))
	assert(client:tutorial_finished("other"))

	local events = flush_events(client)
	assert(#events == 6, "expected 6 tutorial events, got " .. #events)
	assert(events[1].event_name == "tutorial_start" and events[1].schema_version == 1 and events[1].props.tutorial_id == "onboarding")
	assert(events[2].event_name == "tutorial_step_complete" and events[2].props.step_id == "welcome" and events[2].props.step_order == 1 and events[2].props.duration_ms == 2000)
	assert(events[3].event_name == "tutorial_step_complete" and events[3].props.step_id == "first_move" and events[3].props.step_order == 2 and events[3].props.duration_ms == 5000)
	assert(events[4].event_name == "tutorial_complete" and events[4].props.tutorial_id == "onboarding" and events[4].props.duration_ms == 8000)
	assert(events[5].event_name == "tutorial_step_complete" and events[5].props.duration_ms == nil)
	assert(events[6].event_name == "tutorial_complete" and events[6].props.duration_ms == nil)
	client:shutdown()
end

-- 7. Screen: app.screen_view v1 with previous_screen_name; refused calls do not overwrite previous_screen_name
do
	socket.now = 7000
	local client = make_client()
	assert(client:screen("home"))
	local ok, err = client:screen("   ")
	assert(ok == false and err == "invalid_screen_name")
	assert(client:screen("shop"))
	assert(client:screen("battle"))
	local events = flush_events(client)
	assert(#events == 3)
	assert(events[1].event_name == "app.screen_view" and events[1].schema_version == 1)
	assert(events[1].props.screen_name == "home" and events[1].props.previous_screen_name == nil)
	assert(events[2].props.screen_name == "shop" and events[2].props.previous_screen_name == "home")
	assert(events[3].props.screen_name == "battle" and events[3].props.previous_screen_name == "shop")
	for _, ev in ipairs(events) do
		assert(ev.event_name ~= "mobile_screen_view")
	end
	client:shutdown()
end

-- 8. Currency: economy_tx v2 source/sink, balance_after, match_id attached only while a match is open
do
	socket.now = 8000
	local client = make_client()
	assert(client:currency_earned("gold", 100, "quest_reward", 550))
	assert(client:currency_spent("gems", 25, "skin_unlock"))
	assert(client:round_started("match", { match_id = "m-99" }))
	assert(client:currency_earned("gold", 50, "match_reward", 600))
	assert(client:round_ended("won"))
	assert(client:currency_spent("gold", 10, "upgrade", 590))
	-- Validation errors
	local ok, err = client:currency_earned("gold", 0, "bad")
	assert(ok == false and err == "invalid_amount")
	ok, err = client:currency_spent("gold", 10, "bad", -1)
	assert(ok == false and err == "invalid_balance_after")

	local events = flush_events(client)
	assert(#events == 6, "expected 6 events (4 economy_tx + match_start + match_end), got " .. #events)
	assert(events[1].event_name == "economy_tx" and events[1].schema_version == 2)
	assert(events[1].props.direction == "source" and events[1].props.currency_type == "gold" and events[1].props.amount == 100 and events[1].props.reason == "quest_reward" and events[1].props.balance_after == 550 and events[1].props.match_id == nil)
	assert(events[2].event_name == "economy_tx" and events[2].schema_version == 2)
	assert(events[2].props.direction == "sink" and events[2].props.currency_type == "gems" and events[2].props.amount == 25 and events[2].props.reason == "skin_unlock" and events[2].props.balance_after == nil and events[2].props.match_id == nil)
	assert(events[4].event_name == "economy_tx" and events[4].props.match_id == "m-99")
	assert(events[6].event_name == "economy_tx" and events[6].props.match_id == nil)
	client:shutdown()
end

-- 9. Feature: app.feature_used v1
do
	socket.now = 9000
	local client = make_client()
	assert(client:feature("daily_bonus"))
	local ok, err = client:feature("")
	assert(ok == false and err == "invalid_feature_key")
	local events = flush_events(client)
	assert(#events == 1)
	assert(events[1].event_name == "app.feature_used" and events[1].schema_version == 1 and events[1].props.feature_key == "daily_bonus")
	client:shutdown()
end

-- 10. Consent denial clears round/screen state, and module singleton wrappers work
do
	local ok, err = sdk.round_started("level", "l1")
	assert(ok == false and err == "not_initialized")
	ok, err = sdk.round_ended("won")
	assert(ok == false and err == "not_initialized")
	ok, err = sdk.screen("home")
	assert(ok == false and err == "not_initialized")
	ok, err = sdk.feature("f1")
	assert(ok == false and err == "not_initialized")

	socket.now = 10000
	assert(sdk.init({
		ingest_url = "https://ingest.example.test",
		publishable_key = "sp_ingest_test_key",
		workspace_key = "ws_test",
		app_key = "app_test",
		environment_key = "prod",
		app_version = "1.0.0",
		spool_enabled = false,
		request_compression_enabled = false,
	}))
	assert(sdk.set_consent(true))
	assert(sdk.screen("title"))
	assert(sdk.round_started("level", "l1"))
	-- Denial clears open round and previous screen
	assert(sdk.set_consent(false))
	assert(sdk.set_consent(true))
	ok, err = sdk.round_ended("won")
	assert(ok == false and err == "round_not_started", "denial must clear open round")
	assert(sdk.screen("menu"))
	requests = {}
	assert(sdk.flush(10))
	local menu_ev = nil
	for _, req in ipairs(requests) do
		if req.url:find("/v1/events:batch", 1, true) then
			local payload = decode_json(req.body)
			for _, ev in ipairs(payload.events or {}) do
				if ev.event_name == "app.screen_view" then
					menu_ev = ev
				end
			end
		end
	end
	assert(menu_ev and menu_ev.props.screen_name == "menu" and menu_ev.props.previous_screen_name == nil, "denial must clear previous_screen_name")
	sdk.shutdown()
end

-- 11. Conformance runner against conformance/game-standard-v1.json
do
	local file = assert(io.open("conformance/game-standard-v1.json", "r"), "missing conformance/game-standard-v1.json")
	local raw = file:read("*a")
	file:close()
	local spec = decode_json(raw)
	assert(spec.schema_version == 1 and spec.standard == "game-standard-v1")

	-- Verify snake_case naming surface on both module singleton and client instance
	local calls = spec.naming.snake_case.calls
	local probe_client = make_client()
	local checked_calls = 0
	for _, expected_name in pairs(calls) do
		checked_calls = checked_calls + 1
		assert(type(sdk[expected_name]) == "function", "missing module call " .. expected_name)
		assert(type(probe_client[expected_name]) == "function", "missing client call " .. expected_name)
	end
	assert(checked_calls == 10, "expected 10 snake_case client calls, checked " .. checked_calls)
	assert(calls.purchase == nil, "snake_case client spec must omit purchase")
	assert(sdk.purchase == nil and probe_client.purchase == nil, "client SDK must not expose purchase")
	probe_client:shutdown()

	local function invoke_standard(client, call_name, args)
		args = args or {}
		if call_name == "round_started" then
			local opts = nil
			if args.match_id ~= nil then
				opts = { match_id = args.match_id }
			end
			return client:round_started(args.kind, args.stage, args.attempt, args.mode, opts)
		elseif call_name == "round_ended" then
			local opts = nil
			if args.duration_ms ~= nil or args.placement ~= nil then
				opts = { duration_ms = args.duration_ms, placement = args.placement }
			end
			return client:round_ended(args.result, args.score, args.reason, opts)
		elseif call_name == "tutorial_started" then
			return client:tutorial_started(args.id)
		elseif call_name == "tutorial_step" then
			local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
			return client:tutorial_step(args.id, args.step, args.order, opts)
		elseif call_name == "tutorial_finished" then
			local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
			return client:tutorial_finished(args.id, opts)
		elseif call_name == "screen" then
			return client:screen(args.name)
		elseif call_name == "currency_earned" then
			return client:currency_earned(args.currency, args.amount, args.reason, args.balance_after)
		elseif call_name == "currency_spent" then
			return client:currency_spent(args.currency, args.amount, args.reason, args.balance_after)
		elseif call_name == "feature" then
			return client:feature(args.key)
		elseif call_name == "ad_impression_revenue" then
			return client:track_ad_impression_revenue(
				args.impression_id,
				args.network,
				args.revenue_micros,
				args.currency,
				args.revenue_precision,
				args.ad_unit,
				args.ad_format,
				args.placement
			)
		end
		error("unhandled conformance call: " .. tostring(call_name))
	end

	local executed_sequences = 0
	local skipped_server_only = 0
	for _, seq in ipairs(spec.sequences) do
		if seq.surface == "server" then
			skipped_server_only = skipped_server_only + 1
		else
			assert(seq.surface == "all" or seq.surface == "client", "unexpected surface: " .. tostring(seq.surface))
			executed_sequences = executed_sequences + 1
			socket.now = 20000 + executed_sequences * 1000
			local client = make_client({ session_timeout_seconds = 600 })
			local last_emitted = nil
			for idx, step in ipairs(seq.steps) do
				local label = seq.id .. "[" .. idx .. "]"
				if step.action == "advance_clock_ms" then
					socket.now = socket.now + (step.ms / 1000)
				elseif step.action == "background" then
					client:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
				elseif step.action == "foreground" then
					client:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
				elseif step.action == "call" then
					local ok, err, warn = invoke_standard(client, step.call, step.args)
					local exp = step.expect
					assert(ok == exp.accepted, label .. " accepted mismatch: got " .. tostring(ok) .. " err=" .. tostring(err))
					assert(err == exp.error, label .. " error mismatch: got " .. tostring(err) .. " expected " .. tostring(exp.error))
					assert(warn == exp.warning, label .. " warning mismatch: got " .. tostring(warn) .. " expected " .. tostring(exp.warning))
					local emitted = flush_events(client)
					if exp.event == nil then
						assert(#emitted == 0, label .. " expected no event, got " .. #emitted)
					else
						assert(#emitted == 1, label .. " expected 1 event, got " .. #emitted)
						local ev = emitted[1]
						assert(ev.event_name == exp.event.event_name, label .. " event_name mismatch: got " .. tostring(ev.event_name))
						assert(ev.schema_version == exp.event.schema_version, label .. " schema_version mismatch: got " .. tostring(ev.schema_version))
						for key, val in pairs(exp.event.props or {}) do
							assert(ev.props[key] == val, label .. " prop " .. key .. " mismatch: got " .. tostring(ev.props[key]) .. " expected " .. tostring(val))
						end
						for _, key in ipairs(exp.event.omitted_props or {}) do
							assert(ev.props[key] == nil, label .. " prop " .. key .. " must be omitted, got " .. tostring(ev.props[key]))
						end
						for key, kind in pairs(exp.event.generated_props or {}) do
							local val = ev.props[key]
							assert(type(val) == "string" and #val > 0, label .. " generated prop " .. key .. " missing")
							if kind == "non_empty_uuid" then
								assert(val:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil,
									label .. " generated prop " .. key .. " is not UUID: " .. tostring(val))
							end
						end
						for _, key in ipairs(exp.event.same_as_previous_step_props or {}) do
							assert(last_emitted ~= nil, label .. " missing previous emitted event")
							assert(ev.props[key] == last_emitted.props[key], label .. " prop " .. key .. " did not match previous step")
						end
						last_emitted = ev
					end
				else
					error("unknown conformance action: " .. tostring(step.action))
				end
			end
			client:shutdown()
		end
	end
	assert(executed_sequences >= 12, "expected at least 12 applicable conformance sequences, ran " .. executed_sequences)
	assert(skipped_server_only == 1, "expected exactly 1 server-only conformance sequence, skipped " .. skipped_server_only)
end

print("shardpilot defold game standard v1 tests passed")
