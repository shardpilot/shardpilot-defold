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

-- Core has no gameplay methods; optional gameplay module is separate.
assert(sdk.start == nil and sdk.earn == nil and sdk.spend == nil and sdk.tutorial == nil)
assert(type(sdk.screen) == "function" and type(sdk.feature) == "function")
assert(type(sdk.track_level_start) == "function" and type(sdk.track_ad_impression_revenue) == "function")

-- Script 1: Puzzle (level failed on attempt 1, then passed on attempt 2; pause excluded; typed keys win)
do
	socket.now = 1000
	local client = make_client()
	local gp = gameplay.new(client)

	local p1, err = gp:start("level", "world_1_level_3", {
		attempt = 1,
		mode = "campaign",
		props = { board = "hex", kind = "spoofed", progression_id = "spoofed" },
	})
	assert(p1 and err == nil)
	socket.now = 1004
	client:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
	socket.now = 1014 -- 10s backgrounded
	client:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
	socket.now = 1016 -- 2s more -> 6000ms active
	local ok, ferr = p1:fail("out_of_moves", 820, { moves_left = 0, result = "spoofed" })
	assert(ok == true and ferr == nil)
	-- Second end answers false
	local ok2, err2 = p1:complete(999)
	assert(ok2 == false and err2 == "already_ended")

	local p2, err3 = gp:start("level", "world_1_level_3", { attempt = 2, mode = "campaign" })
	assert(p2 and err3 == nil)
	socket.now = 1021
	assert(p2:complete(1450, { stars = 3 }))

	local events = flush_events(client)
	assert(#events == 4, "expected 4 puzzle events, got " .. #events)
	assert(events[1].event_name == "progression_start" and events[1].schema_version == 1)
	assert(events[1].props.kind == "level" and events[1].props.name == "world_1_level_3")
	assert(events[1].props.attempt == 1 and events[1].props.mode == "campaign")
	assert(events[1].props.board == "hex" and events[1].props.progression_id == p1.id)

	assert(events[2].event_name == "progression_end" and events[2].schema_version == 1)
	assert(events[2].props.progression_id == p1.id and events[2].props.result == "failed")
	assert(events[2].props.duration_ms == 6000 and events[2].props.score == 820)
	assert(events[2].props.reason == "out_of_moves" and events[2].props.moves_left == 0)

	assert(events[3].event_name == "progression_start" and events[3].props.attempt == 2)
	assert(events[4].event_name == "progression_end" and events[4].props.result == "completed")
	assert(events[4].props.duration_ms == 5000 and events[4].props.score == 1450 and events[4].props.stars == 3)
	client:shutdown()
end

-- Script 2: Autobattler (match reported by game v1 and server v2 with the same progression_id)
do
	socket.now = 2000
	local shared_id = "match_0195c000-0000-7000-8000-000000000001"
	local game_client = make_client({ source = "client" })
	local server_client = make_client({ source = "backend", app_key = "app_test_server" })
	local game_gp = gameplay.new(game_client)
	local server_gp = gameplay.new(server_client)

	local gm = assert(game_gp:start("match", "arena_north", { id = shared_id, mode = "ranked" }))
	local sm = assert(server_gp:start("match", "arena_north", { id = shared_id, mode = "ranked" }))
	socket.now = 2030
	assert(gm:complete(3200, { placement = 1 }))
	assert(sm:complete(3200, { placement = 1 }))

	local g_events = flush_events(game_client)
	local s_events = flush_events(server_client)
	assert(g_events[1].schema_version == 1 and g_events[2].schema_version == 1)
	assert(s_events[1].schema_version == 2 and s_events[2].schema_version == 2)
	assert(g_events[1].props.progression_id == shared_id and s_events[1].props.progression_id == shared_id)
	assert(g_events[2].props.progression_id == shared_id and s_events[2].props.progression_id == shared_id)
	game_client:shutdown()
	server_client:shutdown()
end

-- Script 3: Endless run (finish / ["end"] -> result = "ended", explicit duration)
do
	socket.now = 3000
	local client = make_client()
	local gp = gameplay.new(client)

	local run = assert(gp:start("run", "endless_desert", { mode = "daily" }))
	socket.now = 3015
	assert(run:set_duration_ms(12500))
	assert(run:finish(5000, { wave_reached = 18 }))
	local ok2, err2 = run["end"](run, 5000)
	assert(ok2 == false and err2 == "already_ended")

	local events = flush_events(client)
	assert(#events == 2)
	assert(events[1].props.kind == "run" and events[1].props.name == "endless_desert")
	assert(events[2].props.result == "ended" and events[2].props.duration_ms == 12500)
	assert(events[2].props.score == 5000 and events[2].props.wave_reached == 18)
	client:shutdown()
end

-- Script 4: Shooter (match with three rounds inside using parent, including a draw)
do
	socket.now = 4000
	local client = make_client()
	local gp = gameplay.new(client)

	local match = assert(gp:start("match", "dust_arena", { mode = "5v5" }))
	local r1 = assert(gp:start("round", "round_1", { parent = match }))
	socket.now = 4010
	assert(r1:complete(1))
	local r2 = assert(gp:start("round", "round_2", { parent = match }))
	socket.now = 4020
	assert(r2:fail("eliminated", 0))
	local r3 = assert(gp:start("round", "round_3", { parent = match }))
	socket.now = 4030
	assert(r3:draw(0.5))
	assert(match:draw(1.5))

	local events = flush_events(client)
	assert(#events == 8, "expected 8 shooter events, got " .. #events)
	assert(events[2].props.parent_id == match.id and events[3].props.parent_id == match.id)
	assert(events[4].props.parent_id == match.id and events[5].props.result == "failed")
	assert(events[6].props.parent_id == match.id and events[7].props.result == "draw" and events[7].props.score == 0.5)
	assert(events[8].props.progression_id == match.id and events[8].props.result == "draw" and events[8].props.duration_ms == 30000)
	client:shutdown()
end

-- Script 5: RPG (three quests open during a battle; one resumed after restart; killed game sends no end)
do
	socket.now = 5000
	local client = make_client()
	local gp = gameplay.new(client)

	local q1 = assert(gp:resume("quest-saved-1", "quest", "find_relic", 45000, { mode = "story" }))
	local q2 = assert(gp:start("quest", "slay_goblins"))
	local q3 = assert(gp:start("quest", "gather_herbs"))
	local battle = assert(gp:start("battle", "goblin_camp", { parent = q2 }))
	socket.now = 5010
	assert(battle:complete(300))
	assert(q2:complete(500))
	socket.now = 5015
	assert(q1:complete(1000))
	-- q3 stays open (simulating killed process): no end event emitted for q3!

	local events = flush_events(client)
	-- Starts: q2, q3, battle (3; q1 resumed so NO start); Ends: battle, q2, q1 (3; q3 unended) => 6 events
	assert(#events == 6, "expected 6 RPG events, got " .. #events)
	assert(events[1].props.name == "slay_goblins")
	assert(events[2].props.name == "gather_herbs")
	assert(events[3].props.name == "goblin_camp" and events[3].props.parent_id == q2.id)
	assert(events[4].props.progression_id == battle.id and events[4].props.duration_ms == 10000)
	assert(events[5].props.progression_id == q2.id and events[5].props.duration_ms == 10000)
	assert(events[6].props.progression_id == "quest-saved-1" and events[6].props.duration_ms == 60000)
	client:shutdown()
end

-- Script 6: Race (abandoned in lap 2)
do
	socket.now = 6000
	local client = make_client()
	local gp = gameplay.new(client)

	local race = assert(gp:start("race", "monaco_circuit", { mode = "time_trial" }))
	socket.now = 6042
	assert(race:abandon("quit_menu", { lap = 2 }))

	local events = flush_events(client)
	assert(#events == 2)
	assert(events[2].props.result == "abandoned" and events[2].props.reason == "quit_menu")
	assert(events[2].props.lap == 2 and events[2].props.duration_ms == 42000)
	client:shutdown()
end

-- Script 7: Idle (prestige run, 1.5e33 spent -> economy_tx v3 from game, v2 from server)
do
	socket.now = 7000
	local client = make_client({ source = "client" })
	local gp = gameplay.new(client)

	local prestige = assert(gp:start("run", "prestige_12"))
	assert(gp:earn("coins", 4.0e33, "offline_income", {
		balance_after = 4.0e33,
		progression = prestige,
		props = { multiplier = 12 },
	}))
	assert(gp:spend("coins", 1.5e33, "upgrade_factory", {
		item_type = "building",
		item_id = "quantum_mill",
		balance_after = 2.5e33,
		progression = prestige,
		props = { level = 200, direction = "spoofed" },
	}))
	socket.now = 7005
	assert(prestige:finish(2.5e33))

	local events = flush_events(client)
	assert(#events == 4)
	assert(events[2].event_name == "economy_tx" and events[2].schema_version == 3)
	assert(events[2].props.direction == "source" and events[2].props.currency_type == "coins")
	assert(events[2].props.amount == 4.0e33 and events[2].props.progression_id == prestige.id)

	assert(events[3].event_name == "economy_tx" and events[3].schema_version == 3)
	assert(events[3].props.direction == "sink" and events[3].props.amount == 1.5e33)
	assert(events[3].props.item_type == "building" and events[3].props.item_id == "quantum_mill")
	assert(events[3].props.balance_after == 2.5e33 and events[3].props.progression_id == prestige.id)
	assert(events[3].props.level == 200)
	client:shutdown()

	-- Server keeps economy_tx v2
	local srv = make_client({ source = "backend" })
	local srv_gp = gameplay.new(srv)
	assert(srv_gp:earn("gems", 500, "store_grant", { balance_after = 500 }))
	local s_events = flush_events(srv)
	assert(#s_events == 1 and s_events[1].event_name == "economy_tx" and s_events[1].schema_version == 2)
	srv:shutdown()
end

-- Script 8: Non-game app (core screen + feature + onboarding tutorial skipped)
do
	socket.now = 8000
	local client = make_client()
	local gp = gameplay.new(client)

	assert(client:screen("welcome", { source_tab = "launch", screen_name = "spoofed" }))
	local tut = assert(gp:tutorial("app_onboarding", { props = { variant = "short" } }))
	socket.now = 8003
	assert(tut:step("create_profile", { fields = 2 }))
	socket.now = 8005
	client:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
	socket.now = 8025 -- 20s background excluded
	client:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
	socket.now = 8027
	assert(tut:skip({ button = "skip_top_right" }))
	local ok2, err2 = tut:complete()
	assert(ok2 == false and err2 == "already_ended")

	assert(client:screen("home", { tab = "feed" }))
	assert(client:feature("dark_mode", { enabled = true, feature_key = "spoofed" }))

	local events = flush_events(client)
	assert(#events == 6, "expected 6 app events, got " .. #events)
	assert(events[1].event_name == "app.screen_view" and events[1].schema_version == 1)
	assert(events[1].props.screen_name == "welcome" and events[1].props.previous_screen_name == nil and events[1].props.source_tab == "launch")
	assert(events[2].event_name == "tutorial_start" and events[2].schema_version == 1 and events[2].props.tutorial_id == "app_onboarding" and events[2].props.variant == "short")
	assert(events[3].event_name == "tutorial_step_complete" and events[3].props.step_id == "create_profile" and events[3].props.step_order == 1 and events[3].props.duration_ms == 3000)
	assert(events[4].event_name == "tutorial_skip" and events[4].schema_version == 1 and events[4].props.tutorial_id == "app_onboarding" and events[4].props.step_id == "create_profile" and events[4].props.duration_ms == 7000 and events[4].props.button == "skip_top_right")
	assert(events[5].event_name == "app.screen_view" and events[5].props.screen_name == "home" and events[5].props.previous_screen_name == "welcome")
	assert(events[6].event_name == "app.feature_used" and events[6].schema_version == 1 and events[6].props.feature_key == "dark_mode" and events[6].props.enabled == true)
	client:shutdown()
end

-- 9. Without consent: objects still work, send nothing, and refused calls say why
do
	socket.now = 9000
	local client = make_client({ app_key = "app_no_consent" }, false) -- consent is unknown
	local gp = gameplay.new(client)

	local prog, start_err = gp:start("level", "l1")
	assert(prog ~= nil, "progression object must still be returned without consent")
	assert(start_err == "consent_unknown", "expected consent_unknown, got " .. tostring(start_err))
	socket.now = 9003
	assert(prog:elapsed_ms() == 3000)
	local end_ok, end_err = prog:complete(100)
	assert(end_ok == false and end_err == "consent_unknown")
	assert(prog:is_ended() == true)
	local second_ok, second_err = prog:complete(100)
	assert(second_ok == false and second_err == "already_ended")

	local tut, tut_err = gp:tutorial("intro")
	assert(tut ~= nil and tut_err == "consent_unknown")
	local step_ok, step_err = tut:step("s1")
	assert(step_ok == false and step_err == "consent_unknown")
	local comp_ok, comp_err = tut:complete()
	assert(comp_ok == false and comp_err == "consent_unknown")
	assert(tut:is_ended() == true)
	assert(#requests == 0, "no wire requests without consent")
	client:shutdown()
end

-- 10. Validation, clock backward shift, tutorial resume + complete, and module singleton
do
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

	-- Invalid inputs never throw and return clear error codes
	local p, err = gameplay.start("BAD KIND!")
	assert(p == nil and err == "invalid_kind")
	p, err = gameplay.start("level", string.rep("a", 129))
	assert(p == nil and err == "invalid_name")
	local ok, rerr = gameplay.earn("coins", 0, "bad")
	assert(ok == false and rerr == "invalid_amount")
	ok, rerr = gameplay.spend("coins", 0 / 0, "nan")
	assert(ok == false and rerr == "invalid_amount")
	ok, rerr = sdk.screen("  ")
	assert(ok == false and rerr == "invalid_screen_name")
	ok, rerr = sdk.feature("")
	assert(ok == false and rerr == "invalid_feature_key")

	-- Clock backward shift on singleton progression
	requests = {}
	local prog = assert(gameplay.start("wave", "wave_5"))
	socket.now = 10004
	sdk.update(0)
	socket.now = 9994 -- back 10s
	sdk.update(0)
	socket.now = 9997 -- +3s = 7s total
	assert(prog:complete(700))

	-- Resumed tutorial sends no start, continues step order and total duration
	local rt = assert(gameplay.tutorial("onboard_2", { resume = true, step_order = 2, last_step = "s2", elapsed_ms = 4000 }))
	socket.now = 9999
	assert(rt:step("s3"))
	socket.now = 10000
	assert(rt:complete())

	assert(sdk.flush(10))
	local got = {}
	for _, req in ipairs(requests) do
		if req.url:find("/v1/events:batch", 1, true) then
			local payload = decode_json(req.body)
			for _, ev in ipairs(payload.events or {}) do
				if ev.event_name ~= "app.session_started" then
					got[#got + 1] = ev
				end
			end
		end
	end
	assert(#got == 4, "expected 4 singleton events, got " .. #got)
	assert(got[2].event_name == "progression_end" and got[2].props.duration_ms == 7000)
	assert(got[3].event_name == "tutorial_step_complete" and got[3].props.step_order == 3 and got[3].props.duration_ms == 2000)
	assert(got[4].event_name == "tutorial_complete" and got[4].props.duration_ms == 7000)
	sdk.shutdown()
end

-- 11. Conformance runner against conformance/gameplay-v1.json (all 8 scripts + all 3 contract checks)
do
	local file = assert(io.open("conformance/gameplay-v1.json", "r"), "missing conformance/gameplay-v1.json")
	local raw = file:read("*a")
	file:close()
	local spec = decode_json(raw)
	assert(spec.spec_version == "gameplay-v1" and spec.contract_name == "gameplay-layer")
	assert(spec.modules.defold.module == "shardpilot.gameplay")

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

	local function run_case(case_def, case_index)
		socket.now = 50000 + case_index * 10000
		local client = make_client({ app_key = "conf_client_" .. case_index, source = "client" })
		local server = make_client({ app_key = "conf_server_" .. case_index, source = "backend" })
		local client_gp = gameplay.new(client)
		local server_gp = gameplay.new(server)
		local handles = {}
		local handle_props = {}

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
			if step.action == "advance_clock_ms" then
				socket.now = socket.now + (step.ms / 1000)
			elseif step.action == "background" then
				local c = actor_pair(step.actor)
				c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
			elseif step.action == "foreground" then
				local c = actor_pair(step.actor)
				c:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
			elseif step.action == "set_consent" then
				local c = actor_pair(step.actor)
				assert(c:set_consent(step.granted))
				requests = {}
			elseif step.action == "restart" then
				-- Simulates process kill + relaunch: flush any previously pending events
				-- and verify zero implicit end events are emitted on restart.
				local emitted = flush_events(client)
				assert(#emitted == (step.expect_events or 0), label .. " restart emitted unexpected events: " .. #emitted)
				client:shutdown()
				requests = {}
				client = make_client({ app_key = "conf_client_relaunch_" .. case_index, source = "client" })
				client_gp = gameplay.new(client)
			elseif step.action == "call" then
				local c, gp = actor_pair(step.actor)
				local args = step.args or {}
				local exp = step.expect
				local ok, err, obj

				if step.call == "progression.start" then
					local opts = {
						attempt = args.attempt,
						mode = args.mode,
						id = args.id,
						parent = resolve_handle(args.parent),
						props = args.props,
					}
					obj, err = gp:start(args.kind, args.name, opts)
					ok = (obj ~= nil and err == nil)
					if step.handle and obj ~= nil then
						handles[step.handle] = obj
					end
				elseif step.call == "progression.resume" then
					local opts = {
						attempt = args.attempt,
						mode = args.mode,
						parent = resolve_handle(args.parent),
						props = args.props,
					}
					obj, err = gp:resume(args.id, args.kind, args.name, args.elapsed_ms, opts)
					ok = (obj ~= nil and err == nil)
					if step.handle and obj ~= nil then
						handles[step.handle] = obj
					end
				elseif step.call == "progression.complete" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:complete(args.score, args.props, opts)
					obj = target
				elseif step.call == "progression.fail" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:fail(args.reason, args.score, args.props, opts)
					obj = target
				elseif step.call == "progression.draw" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:draw(args.score, args.props, opts)
					obj = target
				elseif step.call == "progression.abandon" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:abandon(args.reason, args.props, opts)
					obj = target
				elseif step.call == "progression.end" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:finish(args.score, args.props, opts)
					obj = target
				elseif step.call == "tutorial.start" then
					local opts = {
						resume = args.resume,
						step_order = args.step_order,
						last_step_id = args.last_step_id,
						elapsed_ms = args.elapsed_ms,
						props = args.props,
					}
					obj, err = gp:tutorial(args.id, opts)
					ok = (obj ~= nil and err == nil)
					if step.handle and obj ~= nil then
						handles[step.handle] = obj
					end
				elseif step.call == "tutorial.step" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:step(args.step, args.props, opts)
					obj = target
				elseif step.call == "tutorial.complete" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:complete(args.props, opts)
					obj = target
				elseif step.call == "tutorial.skip" then
					local target = assert(handles[step.target], label .. " missing target " .. tostring(step.target))
					local opts = args.duration_ms ~= nil and { duration_ms = args.duration_ms } or nil
					ok, err = target:skip(args.props, opts)
					obj = target
				elseif step.call == "resources.earn" then
					ok, err = gp:earn(args.currency, args.amount, args.reason, {
						item_type = args.item_type,
						item_id = args.item_id,
						balance_after = args.balance_after,
						progression = resolve_handle(args.progression),
						props = args.props,
					})
				elseif step.call == "resources.spend" then
					ok, err = gp:spend(args.currency, args.amount, args.reason, {
						item_type = args.item_type,
						item_id = args.item_id,
						balance_after = args.balance_after,
						progression = resolve_handle(args.progression),
						props = args.props,
					})
				elseif step.call == "core.screen" then
					ok, err = c:screen(args.name, args.props)
				elseif step.call == "core.feature" then
					ok, err = c:feature(args.key, args.props)
				else
					error(label .. " unhandled call: " .. tostring(step.call))
				end

				assert(ok == exp.accepted, label .. " accepted mismatch: got " .. tostring(ok) .. " err=" .. tostring(err))
				assert(err == exp.error, label .. " error mismatch: got " .. tostring(err) .. " expected " .. tostring(exp.error))
				if exp.handle_usable ~= nil then
					assert((obj ~= nil) == exp.handle_usable, label .. " handle_usable mismatch")
				end
				if exp.ended ~= nil then
					assert(obj ~= nil and obj:is_ended() == exp.ended, label .. " ended state mismatch")
				end

				local emitted = flush_events(c)
				if exp.event == nil then
					assert(#emitted == 0, label .. " expected 0 events, got " .. #emitted)
				else
					assert(#emitted == 1, label .. " expected 1 event, got " .. #emitted)
					local ev = emitted[1]
					assert(ev.event_name == exp.event.event_name, label .. " event_name mismatch: got " .. tostring(ev.event_name))
					assert(ev.schema_version == exp.event.schema_version, label .. " schema_version mismatch: got " .. tostring(ev.schema_version))
					for key, val in pairs(exp.event.props or {}) do
						assert(numbers_equal(ev.props[key], val),
							label .. " prop " .. key .. " mismatch: got " .. tostring(ev.props[key]) .. " expected " .. tostring(val))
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
					for key, ref_handle in pairs(exp.event.same_handle_prop or {}) do
						local ref_id = handles[ref_handle] and handles[ref_handle].id or handle_props[ref_handle]
						assert(ref_id ~= nil and ev.props[key] == ref_id,
							label .. " prop " .. key .. " must match handle " .. ref_handle .. " (" .. tostring(ref_id) .. "), got " .. tostring(ev.props[key]))
					end
					for key, ref_handle in pairs(exp.event.distinct_handle_prop or {}) do
						local ref_id = handles[ref_handle] and handles[ref_handle].id or handle_props[ref_handle]
						assert(ref_id ~= nil and ev.props[key] ~= ref_id,
							label .. " prop " .. key .. " must differ from handle " .. ref_handle)
					end
					if step.handle and ev.props.progression_id then
						handle_props[step.handle] = ev.props.progression_id
					end
				end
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
end

print("shardpilot defold gameplay layer tests passed")
