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
	if cfg.token_provider then
		cfg.publishable_key = nil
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
		-- Whole numbers are compared exactly; fractional sums agree within relative 1e-9.
		if math.floor(a) == a and math.floor(b) == b and math.abs(a) < 9007199254740992 and math.abs(b) < 9007199254740992 then
			return a == b
		end
		local scale = math.max(math.abs(a), math.abs(b), 1)
		return math.abs(a - b) <= scale * 1e-9
	end
	return a == b
end

-- Core exposes screen_view, feature_used, start_tutorial and names nothing of games.
assert(sdk.start_progression == nil and sdk.current_progression == nil and sdk.restore_progression == nil)
assert(sdk.earn == nil and sdk.spend == nil and sdk.screen == nil and sdk.feature == nil)
assert(type(sdk.screen_view) == "function" and type(sdk.feature_used) == "function" and type(sdk.start_tutorial) == "function")
assert(type(sdk.track_level_start) == "function" and type(sdk.track_ad_impression_revenue) == "function")

-- 1. Three-state consent, newest-by-start-time after reopen, server v2 rules, resumed tutorial duration omission
do
	-- 1a. Consent pending vs denied: pre-consent tutorial & resources refused with consent_pending and NOT kept;
	--     pre-consent progression finished before answer emits 0 events on grant; held progression across denial
	--     answers consent_denied for good even after later grant.
	socket.now = 2000
	local client = make_client({ app_key = "app_three_state_consent" }, false)
	local gp = gameplay.new(client)

	local s_ok, s_err = client:screen_view("splash")
	assert(s_ok == false and s_err == "consent_pending")
	local f_ok, f_err = client:feature_used("tips")
	assert(f_ok == false and f_err == "consent_pending")
	local e_ok, e_err = gp:earn("coins", 10, "bonus")
	assert(e_ok == false and e_err == "consent_pending")

	-- A tutorial begun before the answer works locally; if still open on grant -> late tutorial_start;
	-- pre-consent step/end never sent, but step timer and start timer carry across consent!
	local tut_pending, terr = client:start_tutorial("onboard_pending", { props = { lane = "a" } })
	assert(tut_pending ~= nil and not tut_pending:is_refused() and terr == "consent_pending")
	socket.now = 2002
	local st_ok, st_err = tut_pending:step("s1", 1)
	assert(st_ok == false and st_err == "consent_pending")

	local tut_early, teerr = client:start_tutorial("onboard_early")
	assert(tut_early ~= nil and teerr == "consent_pending")
	local tec_ok, tec_err = tut_early:complete()
	assert(tec_ok == false and tec_err == "consent_pending" and tut_early:is_ended())

	-- Progression started and finished BEFORE consent -> 0 events when consent is later granted
	local p_early, perr = gp:start_progression("level", "early_level")
	assert(p_early ~= nil and not p_early:is_refused() and perr == "consent_pending")
	socket.now = 2003
	local pe_ok, pe_err = p_early:finish("success", { score = 100 })
	assert(pe_ok == false and pe_err == "consent_pending" and p_early:is_ended())

	-- Progression started BEFORE consent and kept open -> late start when consent is granted
	local p_late, plerr = gp:start_progression("level", "late_level", { props = { start_only = "yes" } })
	assert(p_late ~= nil and not p_late:is_refused() and plerr == "consent_pending")
	socket.now = 2006
	assert(client:set_consent(true))
	local after_grant = flush_events(client)
	assert(#after_grant == 2, "expected 2 late starts (tutorial + progression), got " .. #after_grant)
	assert(after_grant[1].event_name == "tutorial_start" and after_grant[1].props.tutorial_id == "onboard_pending")
	assert(after_grant[1].props.late == true and after_grant[1].props.lane == "a")
	assert(after_grant[2].event_name == "progression_start" and after_grant[2].props.name == "late_level")
	assert(after_grant[2].props.late == true and after_grant[2].props.start_only == "yes")

	-- Step 2 duration counts from pre-consent step 1 (2002 -> 2007 = 5000ms); complete counts from start (2000 -> 2007 = 7000ms)
	socket.now = 2007
	assert(tut_pending:step("s2", 2))
	assert(tut_pending:complete())
	local tut_evs = flush_events(client)
	assert(#tut_evs == 2)
	assert(tut_evs[1].event_name == "tutorial_step_complete" and tut_evs[1].props.step_id == "s2" and tut_evs[1].props.step_order == 2 and tut_evs[1].props.duration_ms == 5000)
	assert(tut_evs[2].event_name == "tutorial_complete" and tut_evs[2].props.duration_ms == 7000)

	-- Finish repeats typed fields but NOT start's own props
	assert(p_late:finish("success"))
	local end_evs = flush_events(client)
	assert(#end_evs == 1 and end_evs[1].event_name == "progression_end")
	assert(end_evs[1].props.late == true and end_evs[1].props.start_only == nil)

	-- Held progression across denial answers consent_denied for good even after re-grant
	local held = assert(gp:start_progression("level", "held_through_deny"))
	assert(client:set_consent(false))
	assert(gp:current_progression("level") == nil)
	-- Started while denied: returns non-nil object, error consent_denied, not kept
	local while_denied, wd_err = gp:start_progression("level", "during_deny")
	assert(while_denied ~= nil and wd_err == "consent_denied")
	assert(gp:current_progression("level") == nil)
	assert(client:set_consent(true))
	local h_ok, h_err = held:finish("success")
	assert(h_ok == false and h_err == "consent_denied")
	local wd_ok, wd_ferr = while_denied:finish("success")
	assert(wd_ok == false and wd_ferr == "consent_denied")
	assert(#flush_events(client) == 0)

	-- 1b. "Newest" in current_progression is by start time, also after reopen
	local first = assert(gp:start_progression("quest", "q_first"))
	local second = assert(gp:start_progression("quest", "q_second"))
	assert(gp:current_progression("quest") == second)
	assert(first:finish("failure"))
	assert(first:reopen())
	assert(gp:current_progression("quest") == second, "newest must remain by start time even after older reopen")
	assert(second:finish("success"))
	assert(gp:current_progression("quest") == first)
	assert(first:finish("success"))
	assert(gp:current_progression("quest") == nil)
	flush_events(client)

	-- 1c. Resumed tutorial omits duration_ms on complete and skip; step duration is active time since prev step
	socket.now = 3000
	local rt = assert(client:start_tutorial("ftue_resumed", { resumed = true }))
	socket.now = 3004
	assert(rt:step("combat", 2))
	socket.now = 3009
	assert(rt:complete())
	local rt_evs = flush_events(client)
	assert(#rt_evs == 2)
	assert(rt_evs[1].event_name == "tutorial_step_complete" and rt_evs[1].props.duration_ms == 4000 and rt_evs[1].props.step_order == 2)
	assert(rt_evs[2].event_name == "tutorial_complete" and rt_evs[2].props.duration_ms == nil)

	local rt2 = assert(client:start_tutorial("ftue_resumed_skip", { resumed = true }))
	assert(rt2:step("craft", 3))
	assert(rt2:skip())
	local rt2_evs = flush_events(client)
	assert(#rt2_evs == 2 and rt2_evs[2].event_name == "tutorial_skip" and rt2_evs[2].props.step_id == "craft" and rt2_evs[2].props.duration_ms == nil)
	client:shutdown()

	-- 1d. Server resources (economy_tx v2): integer >= 1, match_id rules, shop_purchase forbids match_id
	local srv = make_client({ app_key = "app_part_c_server", source = "backend" })
	local srv_gp = gameplay.new(srv)
	local m = assert(srv_gp:start_progression("match", "arena", { uuid = "8c1f6b1e-0a7e-4d53-9d0e-3b1f2a6c7d99" }))
	local ok, err = srv_gp:earn("gold", 1.5, "match_reward", { progression = m })
	assert(ok == false and err == "invalid_amount")
	ok, err = srv_gp:earn("gold", 10, "match_reward")
	assert(ok == false and err == "invalid_progression")
	ok, err = srv_gp:spend("gold", 10, "tower_upgrade")
	assert(ok == false and err == "invalid_progression")
	assert(srv_gp:earn("gold", 10, "match_reward", { progression = m }))
	assert(srv_gp:spend("gold", 5, "shop_purchase", { progression = m, props = { match_id = "must_be_stripped" } }))
	assert(srv_gp:earn("gems", 3, "daily_bonus", { progression = m }))
	local s_evs = flush_events(srv)
	assert(#s_evs == 4) -- progression_start + 3 economy_tx v2
	assert(s_evs[2].event_name == "economy_tx" and s_evs[2].schema_version == 2 and s_evs[2].props.match_id == m.id and s_evs[2].props.count == nil)
	assert(s_evs[3].event_name == "economy_tx" and s_evs[3].schema_version == 2 and s_evs[3].props.match_id == nil and s_evs[3].props.progression_id == m.id)
	assert(s_evs[4].event_name == "economy_tx" and s_evs[4].schema_version == 2 and s_evs[4].props.match_id == nil and s_evs[4].props.progression_id == m.id)
	srv:shutdown()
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

-- 2b. Regression tests: denied_forced_minor, reopen after denial/shutdown, omitted typed-key spoofing,
--     non-objection admission basis preservation, and client GC reclamation.
do
	-- (a) denied_forced_minor treated as consent_denied everywhere; never leaks late tutorial_start
	socket.now = 12000
	local c_minor = make_client({ app_key = "app_forced_minor" }, false)
	assert(c_minor:set_consent("denied_forced_minor"))
	local gp_minor = gameplay.new(c_minor)

	local t_minor, tm_err = c_minor:start_tutorial("minor_tut")
	assert(t_minor ~= nil and tm_err == "consent_denied", "expected consent_denied for start_tutorial under denied_forced_minor, got " .. tostring(tm_err))
	local r_minor, rm_err = gp_minor:restore_progression("0195c000-0000-7000-8000-000000000501", "quest", "minor_q")
	assert(r_minor ~= nil and rm_err == "consent_denied", "expected consent_denied for restore_progression under denied_forced_minor, got " .. tostring(rm_err))
	assert(gp_minor:current_progression("quest") == nil, "restored progression under denied_forced_minor must not be open")
	local e_ok, e_err = gp_minor:earn("coins", 10, "bonus")
	assert(e_ok == false and e_err == "consent_denied", "expected consent_denied for earn under denied_forced_minor, got " .. tostring(e_err))
	assert(c_minor:set_anonymous_id("rotated-adult-actor"))
	assert(c_minor:set_consent(true))
	assert(#flush_events(c_minor) == 0, "denied_forced_minor tutorial must never emit late start after actor rotation + grant")
	c_minor:shutdown()

	-- (b) reopen refused on already-finished handle after denial (even after re-grant) and after shutdown
	socket.now = 13000
	local c_reopen = make_client({ app_key = "app_reopen_guards" }, true)
	local gp_reopen = gameplay.new(c_reopen)
	local p_pre = assert(gp_reopen:start_progression("level", "pre_deny"))
	assert(p_pre:finish("failure"))
	assert(c_reopen:set_consent(false))
	local ro_ok, ro_err = p_pre:reopen()
	assert(ro_ok == false and ro_err == "consent_denied", "reopen during denial must refuse with consent_denied, got " .. tostring(ro_err))
	assert(c_reopen:set_consent(true))
	local ro2_ok, ro2_err = p_pre:reopen()
	assert(ro2_ok == false and ro2_err == "consent_denied", "reopen on pre-denial handle after re-grant must refuse with consent_denied, got " .. tostring(ro2_err))
	assert(gp_reopen:current_progression("level") == nil)

	local p_shut = assert(gp_reopen:start_progression("level", "pre_shut"))
	assert(p_shut:finish("failure"))
	c_reopen:shutdown()
	local rs_ok, rs_err = p_shut:reopen()
	assert(rs_ok == false and rs_err == "shutdown", "reopen after shutdown must refuse with shutdown, got " .. tostring(rs_err))

	-- (c) custom props cannot spoof omitted typed keys (count, match_id, continues, late, step_id)
	socket.now = 14000
	local c_spoof = make_client({ app_key = "app_spoof_guard" }, true)
	local gp_spoof = gameplay.new(c_spoof)
	local p_sp = assert(gp_spoof:start_progression("level", "clean_lvl", { props = { late = true, extra = 1 } }))
	assert(p_sp:finish("success", { props = { continues = 7, done = true } }))
	assert(gp_spoof:spend("coins", 5, "buy", { props = { count = 99, tag = "x" } }))
	local t_sp = assert(c_spoof:start_tutorial("clean_tut", { props = { late = true, a = 1 } }))
	assert(t_sp:step("s1", 1))
	assert(t_sp:complete({ step_id = "spoof_step", b = 2 }))
	local sp_evs = flush_events(c_spoof)
	assert(#sp_evs == 6, "expected 6 events, got " .. #sp_evs)
	assert(sp_evs[1].event_name == "progression_start" and sp_evs[1].props.late == nil and sp_evs[1].props.extra == 1)
	assert(sp_evs[2].event_name == "progression_end" and sp_evs[2].props.continues == nil and sp_evs[2].props.done == true)
	assert(sp_evs[3].event_name == "economy_tx" and sp_evs[3].props.count == nil and sp_evs[3].props.tag == "x")
	assert(sp_evs[4].event_name == "tutorial_start" and sp_evs[4].props.late == nil and sp_evs[4].props.a == 1)
	assert(sp_evs[6].event_name == "tutorial_complete" and sp_evs[6].props.step_id == nil and sp_evs[6].props.b == 2)
	c_spoof:shutdown()

	local srv_sp = make_client({ app_key = "app_spoof_server", source = "backend" }, true)
	local srv_sp_gp = gameplay.new(srv_sp)
	local sm = assert(srv_sp_gp:start_progression("match", "m1", { uuid = "8c1f6b1e-0a7e-4d53-9d0e-3b1f2a6c7d88" }))
	assert(srv_sp_gp:earn("gems", 5, "daily_bonus", { progression = sm, props = { count = 99, match_id = "spoof_m" } }))
	local srv_evs = flush_events(srv_sp)
	assert(#srv_evs == 2 and srv_evs[2].event_name == "economy_tx" and srv_evs[2].schema_version == 2)
	assert(srv_evs[2].props.count == nil, "server economy_tx v2 must strip spoofed count")
	assert(srv_evs[2].props.match_id == nil, "server economy_tx v2 non-match reason must strip spoofed match_id")
	srv_sp:shutdown()

	-- (d) buffered resource calls under non-objection preserve their admission basis across later grant or revocation
	socket.now = 15000
	local gfile = assert(io.open("test/golden/advisory-non-objection.publishable.v1.json", "rb"))
	local gbundle = decode_json(gfile:read("*a"))
	gfile:close()
	local greq = decode_json(gbundle.golden.request)
	local no_rec = {}
	for _, k in ipairs({ "advisory", "age_evidence_class", "attestation", "notice_version", "notice_locale", "policy_version" }) do
		no_rec[k] = greq[k]
	end
	local saved_http = http.request
	local held_cbs = {}
	http.request = function(url, method, callback, headers, body, options)
		held_cbs[#held_cbs + 1] = { url = url, body = body, cb = callback }
	end
	local c_no = make_client({
		app_key = "app_non_obj_res",
		flush_interval_seconds = 9999,
	}, false)
	local gp_no = gameplay.new(c_no)
	local no_ok, no_err = c_no:record_non_objection(no_rec, function() end)
	assert(no_ok, "record_non_objection failed: " .. tostring(no_err))
	assert(gp_no:earn("coins", 40, "level_drop", { balance_after = 40 }))
	-- Grant consent while the non-objection receipt is still unacknowledged: the buffered earn must flush
	-- BEFORE consent flips to granted so it stays marked under non_objection rather than joining granted events.
	local internal_client = require("shardpilot.internal.lifecycle").resolve(c_no)
	local analytics_retry = require("shardpilot.analytics_retry")
	assert(c_no:set_consent(true))
	local found_marked = false
	for _, item in ipairs(internal_client.queue.items) do
		if item.event_name == "economy_tx" and item.props and item.props.amount == 40 then
			assert(analytics_retry.mark(item) ~= nil, "pre-grant non-objection resource bucket must keep its non-objection admission mark")
			found_marked = true
		end
	end
	assert(found_marked, "pre-grant non-objection resource bucket must flush under its non-objection admission before grant")
	http.request = saved_http
	c_no:shutdown()

	-- Revocation of non-objection drops buffered resource buckets so a later grant never emits them
	socket.now = 16000
	local c_no2 = make_client({
		app_key = "app_non_obj_revoke",
		flush_interval_seconds = 9999,
	}, false)
	local gp_no2 = gameplay.new(c_no2)
	local held2 = {}
	http.request = function(url, method, callback, headers, body, options)
		held2[#held2 + 1] = callback
	end
	assert(c_no2:record_non_objection(no_rec, function() end))
	assert(gp_no2:earn("coins", 99, "revoked_drop"))
	-- Server refuses declaration with 403 -> revokes admission and drops buffered bucket
	assert(#held2 >= 1)
	held2[1](nil, nil, { status = 403, response = '{"error":{"code":"forbidden"}}' })
	http.request = saved_http
	assert(c_no2:set_consent(true))
	socket.now = 16070
	c_no2:update(0)
	local rev_evs = flush_events(c_no2)
	assert(#rev_evs == 0, "revoked non-objection resource bucket must be dropped, got " .. #rev_evs)
	c_no2:shutdown()

	-- (e) Dropping an un-shutdown client after gameplay calls allows GC reclamation (no Lua 5.1 weak-key cycle)
	socket.now = 17000
	do
		local temp = make_client({ app_key = "app_gc_reclaim" }, true)
		local temp_gp = gameplay.new(temp)
		assert(temp_gp:start_progression("level", "gc_lvl"))
		assert(temp_gp:earn("coins", 10, "gc_earn"))
	end
	collectgarbage("collect")
	collectgarbage("collect")
	local reclaimed = make_client({ app_key = "app_gc_reclaim" }, true)
	reclaimed:shutdown()

	-- (f) Resource bucket refused by queue_full is retained and retried once room returns
	socket.now = 18000
	local c_qf = make_client({
		app_key = "app_queue_full_bucket",
		buffer_size = 2,
		batch_size = 10,
		flush_interval_seconds = 9999,
	}, true)
	local gp_qf = gameplay.new(c_qf)
	-- Fill the queue (2 events: app.session_started + 1 custom track, or 2 tracks after draining session start)
	assert(c_qf:track("fill_1"))
	assert(c_qf:flush(10))
	requests = {}
	-- Now queue is empty and session is already open; fill queue to capacity (2/2)
	assert(c_qf:track("fill_a"))
	assert(c_qf:track("fill_b"))
	local over_ok, over_err = c_qf:track("fill_overflow")
	assert(over_ok == false and over_err == "queue_full")

	-- Accumulate 3 spends while queue is full, advance 60s so bucket falls due while queue is still full
	assert(gp_qf:spend("coins", 10, "upgrade", { balance_after = 90 }))
	assert(gp_qf:spend("coins", 15, "upgrade", { balance_after = 75 }))
	assert(gp_qf:spend("coins", 20, "upgrade", { balance_after = 55 }))
	socket.now = 18065
	c_qf:update(0) -- bucket falls due, queue is full -> must be retained, not dropped!
	-- Another spend on the same key while still full folds into the retained bucket
	assert(gp_qf:spend("coins", 5, "upgrade", { balance_after = 50 }))
	-- Drain the 2 filler events to free room, then flush again to deliver the retained bucket
	local batch1 = flush_events(c_qf)
	assert(#batch1 == 2 and batch1[1].event_name == "fill_a" and batch1[2].event_name == "fill_b")
	local batch2 = flush_events(c_qf)
	assert(#batch2 == 1, "expected 1 retained economy_tx after room returned, got " .. #batch2)
	assert(batch2[1].event_name == "economy_tx" and batch2[1].schema_version == 3)
	assert(batch2[1].props.amount == 50 and batch2[1].props.count == 4 and batch2[1].props.balance_after == 50)

	-- Same retention on progression finish when queue is full
	local pq = assert(gp_qf:start_progression("level", "qf_lvl"))
	assert(c_qf:flush(10))
	requests = {}
	assert(gp_qf:earn("gold", 30, "loot", { progression = pq, balance_after = 30 }))
	assert(gp_qf:earn("gold", 70, "loot", { progression = pq, balance_after = 100 }))
	assert(c_qf:track("fill_c"))
	assert(c_qf:track("fill_d"))
	local f_ok, f_err = pq:finish("success")
	assert(f_ok == false and f_err == "queue_full")
	assert(#flush_events(c_qf) == 2) -- drain fillers
	local prog_bucket_evs = flush_events(c_qf)
	assert(#prog_bucket_evs == 1 and prog_bucket_evs[1].event_name == "economy_tx")
	assert(prog_bucket_evs[1].props.amount == 100 and prog_bucket_evs[1].props.count == 2 and prog_bucket_evs[1].props.progression_id == pq.id)

	-- Same retention on background pause when queue is full (hold HTTP so background auto-flush doesn't drain first)
	local saved_http_qf = http.request
	local held_qf = {}
	http.request = function(url, method, callback, headers, body, options)
		held_qf[#held_qf + 1] = callback
	end
	assert(c_qf:track("fill_e"))
	assert(c_qf:track("fill_f"))
	assert(gp_qf:earn("gems", 12, "bg_loot", { balance_after = 12 }))
	assert(gp_qf:earn("gems", 8, "bg_loot", { balance_after = 20 }))
	c_qf:on_window_event(window.WINDOW_EVENT_FOCUS_LOST) -- queue is full -> bucket must stay retained
	c_qf:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
	-- Complete the held publish to free queue room
	for i = 1, #held_qf do
		held_qf[i](nil, nil, { status = 202, response = '{"accepted":2}' })
	end
	http.request = saved_http_qf
	requests = {}
	local bg_retry_evs = flush_events(c_qf)
	assert(#bg_retry_evs == 1 and bg_retry_evs[1].event_name == "economy_tx")
	assert(bg_retry_evs[1].props.amount == 20 and bg_retry_evs[1].props.count == 2 and bg_retry_evs[1].props.balance_after == 20)

	-- Same retention on shutdown when queue is full: shutdown drains fillers and then flushes the retained bucket
	assert(c_qf:track("fill_g"))
	assert(c_qf:track("fill_h"))
	assert(gp_qf:earn("shards", 30, "exit_reward", { balance_after = 30 }))
	assert(gp_qf:earn("shards", 45, "exit_reward", { balance_after = 75 }))
	requests = {}
	assert(c_qf:shutdown())
	local shut_retry_evs = drain_requests()
	local found_shut_bucket = false
	for _, ev in ipairs(shut_retry_evs) do
		if ev.event_name == "economy_tx" and ev.props.currency_type == "shards" then
			assert(ev.props.amount == 75 and ev.props.count == 2 and ev.props.balance_after == 75)
			found_shut_bucket = true
		end
	end
	assert(found_shut_bucket, "shutdown on full queue must retain and deliver pending resource bucket once room frees")

	-- (g) At most 64 distinct resource sums wait at once; 65th returns queue_full and keeps nothing;
	--     while the queue is full, tick tries only the oldest due bucket and allocates nothing.
	socket.now = 19000
	local c_cap = make_client({
		app_key = "app_bucket_cap_64",
		buffer_size = 2,
		batch_size = 100,
		flush_interval_seconds = 9999,
	}, true)
	local gp_cap = gameplay.new(c_cap)
	assert(c_cap:track("warmup"))
	assert(c_cap:flush(10))
	requests = {}
	-- Fill queue (2/2)
	assert(c_cap:track("cap_fill_1"))
	assert(c_cap:track("cap_fill_2"))
	-- Open 64 distinct resource buckets
	for idx = 1, 64 do
		local ok, err = gp_cap:earn("res_" .. idx, idx, "r_cap")
		assert(ok == true and err == nil, "bucket " .. idx .. " should succeed, got " .. tostring(err))
	end
	-- Existing key #1 still folds into its open bucket
	assert(gp_cap:earn("res_1", 10, "r_cap"))
	-- 65th distinct bucket is refused with queue_full and keeps nothing
	local ok65, err65 = gp_cap:earn("res_65", 65, "r_cap")
	assert(ok65 == false and err65 == "queue_full", "65th distinct bucket must return queue_full, got " .. tostring(ok65) .. "/" .. tostring(err65))

	-- Advance past 60s so all 64 buckets are due while queue is still full:
	-- tick must try only the oldest due bucket (never calling enqueue_event for all 64) and allocate nothing.
	socket.now = 19065
	local internal_cap = require("shardpilot.internal.lifecycle").resolve(c_cap)
	local orig_emit = internal_cap._gameplay_state.emit_bucket
	local emit_calls = 0
	internal_cap._gameplay_state.emit_bucket = function(self, b)
		emit_calls = emit_calls + 1
		return orig_emit(self, b)
	end
	c_cap:update(0)
	assert(emit_calls == 1, "full-queue tick must try only the oldest due bucket, got " .. emit_calls .. " calls")
	internal_cap._gameplay_state.emit_bucket = orig_emit

	-- Zero allocations per tick inside lifecycle.tick / gameplay on_tick across 1000 full-queue ticks,
	-- also while a start waits
	local lifecycle = require("shardpilot.internal.lifecycle")
	local _, waiting_err = gp_cap:start_progression("level", "waits")
	assert(waiting_err == "queue_full")
	local tick_now_ms = socket.now * 1000
	local function run_ticks(n)
		for _ = 1, n do
			lifecycle.tick(internal_cap, tick_now_ms)
		end
	end
	-- LuaJIT's compiler allocates traces of its own now and then: only the ticks count here.
	if jit then
		jit.off()
	end
	run_ticks(1)
	collectgarbage("collect")
	collectgarbage("stop")
	local mem_0 = collectgarbage("count")
	run_ticks(1)
	local mem_1 = collectgarbage("count")
	run_ticks(1000)
	local mem_1001 = collectgarbage("count")
	collectgarbage("restart")
	if jit then
		jit.on()
	end
	assert((mem_1001 - mem_1) <= (mem_1 - mem_0),
		"full-queue tick must allocate nothing per tick (1-tick=" .. tostring(mem_1 - mem_0) .. ", 1000-tick=" .. tostring(mem_1001 - mem_1) .. ")")

	-- Drain fillers and flush all 64 retained buckets in batches; res_65 must never appear, res_1 must be 11 (count 2)
	local delivered = {}
	for _ = 1, 40 do
		local evs = flush_events(c_cap)
		for _, ev in ipairs(evs) do
			if ev.event_name == "economy_tx" then
				delivered[ev.props.currency_type] = ev.props
			end
		end
	end
	local delivered_count = 0
	for _ in pairs(delivered) do
		delivered_count = delivered_count + 1
	end
	assert(delivered_count == 64, "expected exactly 64 delivered buckets, got " .. delivered_count)
	assert(delivered["res_65"] == nil, "refused 65th bucket must never be emitted")
	assert(delivered["res_1"] and delivered["res_1"].amount == 11 and delivered["res_1"].count == 2)
	c_cap:shutdown()

	-- (h) A full queue:
	--     1. finish() on full queue returns queue_full and leaves progression OPEN with clock running; retry succeeds.
	--     2. tutorial step(), complete(), skip() on full queue return queue_full and leave tutorial unchanged; retry succeeds.
	--     3. start_progression() and start_tutorial() on full queue return working objects whose start emits once room frees (without late).
	--     4. Two sums of one key that together pass 1e308 stay two separate buckets while queue is full.
	--     5. shutdown() drains all accepted buckets across as many passes as needed (buffer_size=2, 10 buckets -> all 10 sent).
	socket.now = 20000
	local c_p10 = make_client({
		app_key = "app_full_queue",
		buffer_size = 2,
		batch_size = 2,
		flush_interval_seconds = 9999,
	}, true)
	local gp_p10 = gameplay.new(c_p10)
	assert(c_p10:track("p10_warmup"))
	assert(c_p10:flush(10))
	requests = {}

	-- 10.1: finish() on full queue leaves progression open with clock running
	local p_retry = assert(gp_p10:start_progression("level", "retry_lvl"))
	assert(c_p10:flush(10))
	requests = {}
	socket.now = 20005
	assert(c_p10:track("p10_f1"))
	assert(c_p10:track("p10_f2"))
	local fin1_ok, fin1_err = p_retry:finish("success", { score = 500 })
	assert(fin1_ok == false and fin1_err == "queue_full", "expected queue_full on finish, got " .. tostring(fin1_err))
	assert(not p_retry:is_ended(), "progression refused by queue_full must stay OPEN")
	assert(gp_p10:current_progression("level") == p_retry, "progression refused by queue_full must stay in current_progression")
	assert(#flush_events(c_p10) == 2) -- free room
	socket.now = 20008 -- clock kept running (8000ms total)
	assert(p_retry:finish("success", { score = 500 }))
	assert(p_retry:is_ended())
	local retry_fin_evs = flush_events(c_p10)
	assert(#retry_fin_evs == 1 and retry_fin_evs[1].event_name == "progression_end" and retry_fin_evs[1].props.duration_ms == 8000)

	-- 10.2: tutorial step(), complete(), skip() on full queue leave tutorial unchanged
	socket.now = 21000
	local tut_r = assert(c_p10:start_tutorial("tut_retry"))
	assert(c_p10:flush(10))
	requests = {}
	socket.now = 21003
	assert(c_p10:track("p10_t1"))
	assert(c_p10:track("p10_t2"))
	local ts_ok, ts_err = tut_r:step("step_one", 1)
	assert(ts_ok == false and ts_err == "queue_full")
	assert(#flush_events(c_p10) == 2)
	socket.now = 21005 -- step timer never reset (5000ms)
	assert(tut_r:step("step_one", 1))
	local step_evs = flush_events(c_p10)
	assert(#step_evs == 1 and step_evs[1].event_name == "tutorial_step_complete" and step_evs[1].props.duration_ms == 5000)

	assert(c_p10:track("p10_t3"))
	assert(c_p10:track("p10_t4"))
	socket.now = 21007
	local tc_ok, tc_err = tut_r:complete()
	assert(tc_ok == false and tc_err == "queue_full")
	assert(not tut_r:is_ended(), "tutorial complete refused by queue_full must stay OPEN")
	assert(#flush_events(c_p10) == 2)
	socket.now = 21009 -- total 9000ms
	assert(tut_r:complete())
	assert(tut_r:is_ended())
	local comp_evs = flush_events(c_p10)
	assert(#comp_evs == 1 and comp_evs[1].event_name == "tutorial_complete" and comp_evs[1].props.duration_ms == 9000)

	-- skip() on full queue leaves tutorial open
	local tut_sk = assert(c_p10:start_tutorial("tut_skip_retry"))
	assert(c_p10:flush(10))
	requests = {}
	assert(c_p10:track("p10_s1"))
	assert(c_p10:track("p10_s2"))
	local sk_ok, sk_err = tut_sk:skip()
	assert(sk_ok == false and sk_err == "queue_full")
	assert(not tut_sk:is_ended())
	assert(#flush_events(c_p10) == 2)
	assert(tut_sk:skip())
	assert(tut_sk:is_ended())
	local sk_evs = flush_events(c_p10)
	assert(#sk_evs == 1 and sk_evs[1].event_name == "tutorial_skip")

	-- 10.3: start_progression() and start_tutorial() on full queue return working objects whose start emits once room frees (no late)
	socket.now = 22000
	assert(c_p10:track("p10_st1"))
	assert(c_p10:track("p10_st2"))
	local p_qstart, pqs_err = gp_p10:start_progression("quest", "queued_q")
	assert(p_qstart ~= nil and not p_qstart:is_refused() and pqs_err == "queue_full")
	assert(gp_p10:current_progression("quest") == p_qstart)
	local t_qstart, tqs_err = c_p10:start_tutorial("queued_tut")
	assert(t_qstart ~= nil and not t_qstart:is_refused() and tqs_err == "queue_full")
	assert(#flush_events(c_p10) == 2) -- free room
	c_p10:update(0) -- flushes pending queue-full starts
	local qs_evs = flush_events(c_p10)
	assert(#qs_evs == 2, "expected 2 queued starts once room freed, got " .. #qs_evs)
	local qs_by_name = {}
	for _, ev in ipairs(qs_evs) do
		qs_by_name[ev.event_name] = ev
	end
	assert(qs_by_name["progression_start"] and qs_by_name["progression_start"].props.name == "queued_q" and qs_by_name["progression_start"].props.late == nil)
	assert(qs_by_name["tutorial_start"] and qs_by_name["tutorial_start"].props.tutorial_id == "queued_tut" and qs_by_name["tutorial_start"].props.late == nil)
	assert(p_qstart:finish("success"))
	assert(t_qstart:complete())
	assert(#flush_events(c_p10) == 2)

	-- 10.4: two sums of one key that together pass 1e308 stay two separate buckets while queue is full
	socket.now = 23000
	assert(c_p10:track("p10_ov1"))
	assert(c_p10:track("p10_ov2"))
	assert(gp_p10:earn("stardust", 1e308, "prestige_ov", { balance_after = 1e308 }))
	assert(gp_p10:earn("stardust", 1e308, "prestige_ov", { balance_after = 1e308 }))
	assert(#flush_events(c_p10) == 2) -- drain fillers
	socket.now = 23065
	c_p10:update(0)
	local ov_evs = flush_events(c_p10)
	assert(#ov_evs == 2, "expected 2 separate economy_tx events when sum exceeds 1e308, got " .. #ov_evs)
	assert(ov_evs[1].event_name == "economy_tx" and ov_evs[1].props.amount == 1e308)
	assert(ov_evs[2].event_name == "economy_tx" and ov_evs[2].props.amount == 1e308)

	-- 10.5: shutdown() drains all accepted buckets across as many passes as needed (buffer_size=2, 10 buckets -> all 10 sent)
	socket.now = 24000
	assert(c_p10:track("p10_sh1"))
	assert(c_p10:track("p10_sh2"))
	for i = 1, 10 do
		assert(gp_p10:earn("exit_res_" .. i, i * 10, "exit_multi"))
	end
	requests = {}
	assert(c_p10:shutdown())
	local multi_shut = drain_requests()
	local multi_seen = 0
	for _, ev in ipairs(multi_shut) do
		if ev.event_name == "economy_tx" and ev.props.reason == "exit_multi" then
			multi_seen = multi_seen + 1
		end
	end
	assert(multi_seen == 10, "shutdown must deliver all 10 accepted buckets across multiple passes, got " .. multi_seen)
end

-- 2c. What waits behind a full queue: whose it is, when it goes out and when it is dropped.
do
	local lifecycle = require("shardpilot.internal.lifecycle")
	local iso = require("shardpilot.clock").iso_utc
	local big = { text = string.rep("x", 3000) }
	socket.now = 26000

	-- A client with room for two events, unless the scene needs more.
	local function new_client(app_key, overrides, grant)
		socket.now = socket.now + 1000
		local cfg = { app_key = app_key, buffer_size = 2, batch_size = 2, flush_interval_seconds = 9999 }
		for k, v in pairs(overrides or {}) do
			cfg[k] = v
		end
		local client = make_client(cfg, grant)
		return client, gameplay.new(client), lifecycle.resolve(client)
	end

	-- Takes every free place of the queue.
	local function fill(client)
		local q = lifecycle.resolve(client).queue
		while #q.items < q.limit do
			assert(client:track("filler"))
		end
	end

	-- What the next frames send, without the fillers.
	local function deliver(client)
		local out = {}
		for _ = 1, 8 do
			client:update(0)
			for _, ev in ipairs(flush_events(client)) do
				if ev.event_name ~= "filler" then
					out[#out + 1] = ev
				end
			end
		end
		return out
	end

	-- Runs a scene with a save-file store. The scene and the caller get a call that returns
	-- the events in it.
	local function with_disk(scene)
		local files = {}
		local function saved_events()
			local out = {}
			for _, record in pairs(files) do
				for _, ev in ipairs(type(record.events) == "table" and record.events or {}) do
					out[#out + 1] = ev
				end
			end
			return out
		end
		local function copy(value)
			if type(value) ~= "table" then
				return value
			end
			local out = {}
			for k, v in pairs(value) do
				out[k] = copy(v)
			end
			return out
		end
		sys.get_save_file = function(app, name)
			return app .. "/" .. name
		end
		sys.save = function(path, record)
			files[path] = copy(record)
			return true
		end
		sys.load = function(path)
			return copy(files[path]) or {}
		end
		scene(saved_events)
		sys.get_save_file, sys.save, sys.load = nil, nil, nil
		return saved_events()
	end

	-- Everything that was sent since the last look, the session events included.
	local function sent_events()
		local out = {}
		for _, request in ipairs(requests) do
			for _, ev in ipairs(decode_json(request.body).events or {}) do
				if ev.event_name ~= "filler" then
					out[#out + 1] = ev
				end
			end
		end
		requests = {}
		return out
	end

	local function names(events)
		local out = {}
		for i, ev in ipairs(events) do
			out[i] = ev.event_name:gsub("^app%.", "")
		end
		return table.concat(out, " ")
	end

	local function new_declaration()
		local file = assert(io.open("test/golden/advisory-non-objection.publishable.v1.json", "rb"))
		local golden = decode_json(decode_json(file:read("*a")).golden.request)
		file:close()
		local declaration = {}
		for _, k in ipairs({ "advisory", "age_evidence_class", "attestation", "notice_version", "notice_locale", "policy_version" }) do
			declaration[k] = golden[k]
		end
		return declaration
	end

	local function refuses(expected, ok, err)
		assert(ok == false and err == expected, "expected " .. expected .. ", got " .. tostring(ok) .. "/" .. tostring(err))
	end

	-- A start belongs to the player, the admission and the answer it was made under.
	-- Any change drops it for good, counted once. The object itself goes on.
	for label, change in pairs({
		another_user = function(c) return c:identify("user-b") end,
		another_user_and_back = function(c) return c:identify("user-b") and c:identify("user-a") end,
		another_device_id = function(c) return c:set_anonymous_id("device-b") end,
		a_new_consent = function(c) return c:set_consent(true) end,
	}) do
		local c, gp, internal = new_client("app_start_" .. label)
		assert(c:identify("user-a"))
		fill(c)
		local dropped = c:snapshot().dropped
		local p, p_err = gp:start_progression("level", "waits")
		local t, t_err = c:start_tutorial("waits")
		assert(p_err == "queue_full" and t_err == "queue_full" and not p:is_refused() and not t:is_refused())
		assert(c:snapshot().dropped == dropped, label .. ": a start that waits is no drop")
		assert(change(c))
		assert(c:snapshot().dropped == dropped + 2, label .. ": a lost start counts once")
		assert(not lifecycle.has_owed_work(internal), label .. ": a dropped start is not owed")
		assert(#deliver(c) == 0, label .. ": a start that waited must never go out under the new one")
		assert(p:finish("success") and t:complete())
		local ends = deliver(c)
		assert(#ends == 2 and ends[1].event_name == "progression_end" and ends[2].event_name == "tutorial_complete")
		c:shutdown()
	end

	-- The same under a declaration instead of a grant: another user or another declaration
	-- ends it with all it admitted. A grant is a new answer, so the starts go, but an
	-- accepted sum outlives it, still marked as what it was.
	for _, ending in ipairs({ "another_user", "another_declaration", "grant" }) do
		local declaration = new_declaration()
		local c, gp, internal = new_client("app_declared_" .. ending, nil, false)
		local saved_http = http.request
		http.request = function() end -- the service has not answered yet
		assert(c:record_non_objection(declaration, function() end))
		fill(c)
		local _, p_err = gp:start_progression("level", "declared")
		local _, t_err = c:start_tutorial("declared")
		assert(p_err == "queue_full" and t_err == "queue_full")
		assert(gp:earn("coins", 40, "loot"))
		if ending == "another_user" then
			assert(c:identify("user-b"))
		elseif ending == "another_declaration" then
			declaration.notice_version = declaration.notice_version .. "b"
			assert(c:record_non_objection(declaration, function() end))
		end
		assert(lifecycle.has_owed_work(internal) == (ending == "grant"), "an ended declaration owes nothing")
		http.request = saved_http
		assert(c:set_consent(true))
		assert(c:flush(10)) -- the fillers leave
		c:update(0)
		local waiting = internal.queue.items
		if ending ~= "grant" then
			assert(#waiting == 0, "nothing of an ended declaration may go out under a later grant")
		else
			assert(#waiting == 1 and waiting[1].event_name == "economy_tx" and waiting[1].props.amount == 40,
				"a grant drops the starts that waited and keeps the accepted sum")
			assert(require("shardpilot.analytics_retry").mark(waiting[1]) ~= nil, "the sum keeps its admission")
		end
		c:shutdown()
	end

	-- Room, but no frame yet: the start goes out before a change, for the player it was taken
	-- from, and before the end of its own object.
	for label, call in pairs({
		another_user = function(c) return c:identify("user-b") end,
		a_new_consent = function(c) return c:set_consent(true) end,
		its_own_end = function(_, p) return p:finish("success") end,
	}) do
		local c, gp = new_client("app_room_before_" .. label)
		assert(c:identify("user-a"))
		fill(c)
		local p, p_err = gp:start_progression("level", "fits")
		assert(p_err == "queue_full" and #flush_events(c) == 2)
		assert(call(c, p))
		local evs = deliver(c)
		assert(#evs == (label == "its_own_end" and 2 or 1), label .. ": got " .. #evs)
		assert(evs[1].event_name == "progression_start" and evs[1].user_id == "user-a")
		c:shutdown()
	end

	-- A start that waited goes out as it was called, with those props and that time. A late
	-- one has the props of its call and the time of the session that it starts in.
	for _, answered in ipairs({ true, false }) do
		local c, gp = new_client("app_as_it_was_called_" .. tostring(answered), nil, answered)
		if answered then
			fill(c)
		end
		local team, called = { name = "red" }, socket.now
		gp:start_progression("match", "arena", { props = { team = team } })
		c:start_tutorial("arena", { props = { team = team } })
		team.name = "blue"
		socket.now = socket.now + 30
		if not answered then
			assert(c:set_consent(true) and c:session_start())
			c:update(0)
			called = socket.now
		end
		socket.now = socket.now + 30
		local evs = deliver(c)
		assert(#evs == 2)
		for _, ev in ipairs(evs) do
			assert(ev.props.team.name == "red", ev.event_name .. ": the props of the call, not " .. ev.props.team.name)
			assert(ev.event_ts == iso(called * 1000), ev.event_name .. ": called " .. iso(called * 1000) .. ", sent with " .. ev.event_ts)
		end
		c:shutdown()
	end

	-- That time is never before an event that went ahead, never later than now, and never in
	-- the second of the declaration that admits it.
	for _, case in ipairs({ "an_event_went_ahead", "clock_set_back", "declaration" }) do
		local c, gp = new_client("app_time_after_" .. case, nil, case ~= "declaration")
		local saved_http, sent, back = http.request, {}, 0
		http.request = function(url, method, callback, headers, body)
			local events = decode_json(body).events
			for _, ev in ipairs(events or {}) do
				sent[ev.event_name] = ev
			end
			callback(nil, nil, { status = 200, response = events and '{"accepted":1}'
				or '{"recorded":true,"admission_basis":"advisory_non_objection","replayed":false}' })
		end
		if case == "declaration" then
			assert(c:record_non_objection(new_declaration(), function() end))
		end
		fill(c)
		local _, p_err = gp:start_progression("match", "arena")
		assert(p_err == "queue_full")
		local expected = socket.now + (case == "declaration" and 0.001 or 0)
		if case == "an_event_went_ahead" then
			socket.now = socket.now + 10
			assert(c:flush(10) and c:track("ahead"))
			expected = socket.now
		elseif case == "clock_set_back" then
			back = 3600
			socket.now = socket.now - back
			expected = socket.now
		end
		if case ~= "clock_set_back" then
			socket.now = socket.now + 10
		end
		assert(c:flush(10))
		c:update(0)
		assert(c:flush(10))
		http.request = saved_http
		local ts = sent.progression_start and sent.progression_start.event_ts
		assert(ts == iso(expected * 1000), case .. ": expected " .. iso(expected * 1000) .. ", got " .. tostring(ts))
		socket.now = socket.now + back
		c:shutdown()
	end

	-- As many starts wait as the queue holds events, and at least 1000. One past that is
	-- refused, counted, and leaves nothing open.
	do
		local c, gp, internal = new_client("app_waiting_is_bounded")
		fill(c)
		for i = 1, 1000 do
			local _, p_err = gp:start_progression("wave", "wave_" .. i)
			assert(p_err == "queue_full")
		end
		local dropped = c:snapshot().dropped
		local p, p_err = gp:start_progression("wave", "one_too_many")
		local t, t_err = c:start_tutorial("one_too_many")
		assert(p_err == "queue_full" and p:is_refused() and gp:current_progression("wave", "one_too_many") == nil)
		assert(t_err == "queue_full" and t:is_refused())
		assert(#internal._waiting_starts == 1000 and c:snapshot().dropped == dropped + 2)
		assert(c:set_consent(false) and c:shutdown())
	end

	-- Sums that wait at a sign-in go out for the earlier player: before the sign-in counts if
	-- there is room, and otherwise later, but still as theirs.
	for _, room in ipairs({ true, false }) do
		local c, gp = new_client("app_sums_of_two_players_" .. tostring(room), room and { buffer_size = 50, batch_size = 50 } or nil)
		assert(c:identify("user-a"))
		if not room then
			fill(c)
		end
		assert(gp:earn("coins", 10, "loot"))
		assert(c:identify("user-b"))
		if room then
			assert(c:track("first_of_b"))
		end
		assert(gp:earn("coins", 5, "loot"))
		socket.now = socket.now + 61
		local evs = deliver(c)
		if room then
			assert(evs[2].event_name == "first_of_b", "the sum of the earlier player leaves before the sign-in counts")
			table.remove(evs, 2)
		end
		assert(#evs == 2, "two players make two sums, got " .. #evs)
		assert(evs[1].user_id == "user-a" and evs[1].props.amount == 10)
		assert(evs[2].user_id == "user-b" and evs[2].props.amount == 5)
		c:shutdown()
	end

	-- A sum belongs to the session it was made in and leaves ahead of its end, with the time
	-- of its last call. No session opens to carry it.
	for ending, call in pairs({
		idle = function()
			socket.now = socket.now + 20
		end,
		ended = function(c)
			return assert(c:session_end())
		end,
		replaced = function(c)
			return assert(c:session_start())
		end,
	}) do
		local c, gp = new_client("app_sum_then_" .. ending, { buffer_size = 50, batch_size = 50, foreground_idle_timeout_seconds = 30 })
		assert(c:session_start() and gp:earn("coins", 1, "loot"))
		socket.now = socket.now + 10
		assert(gp:earn("coins", 2, "loot"))
		local called = socket.now
		socket.now = socket.now + 10
		call(c)
		for _ = 1, 3 do
			socket.now = socket.now + 20
			c:update(0)
		end
		assert(c:flush(10))
		local evs = sent_events()
		local expected = "session_started economy_tx session_ended" .. (ending == "replaced" and " session_started session_ended" or "")
		assert(names(evs) == expected, ending .. ": " .. names(evs))
		assert(evs[2].props.amount == 3 and evs[2].session_id == evs[1].session_id and evs[3].session_id == evs[1].session_id)
		assert(evs[2].event_ts == iso(called * 1000), ending .. ": the time of the last call")
		c:shutdown()
	end

	-- When the queue has a place for the end only, the end goes in and the sum or the start
	-- goes out after it, still in the old session and with a time inside it. The next call
	-- opens a sum of the next session.
	for _, what in ipairs({ "sum", "start" }) do
		local c, gp, internal = new_client("app_late_" .. what, { batch_size = 1 })
		assert(c:session_start() and c:flush(10))
		local old = sent_events()[1].session_id
		local saved_http, held = http.request, {}
		http.request = function(url, method, callback, headers, body)
			requests[#requests + 1] = { url = url, body = body }
			held[#held + 1] = callback
		end
		fill(c)
		if what == "sum" then
			assert(gp:earn("coins", 10, "loot"))
		else
			assert(select(2, gp:start_progression("level", "late")) == "queue_full")
		end
		c:flush(10) -- one of two events is on its way, one place is free
		local last = socket.now
		assert(c:session_end(), "what waits must not push the end of the session out")
		assert(internal.queue.items[2].event_name == "app.session_ended")
		http.request = saved_http
		for i = 1, #held do
			held[i](nil, nil, { status = 202, response = '{"accepted":1}' })
		end
		if what == "sum" then
			assert(c:flush(10) and gp:earn("coins", 5, "loot"))
		end
		socket.now = socket.now + 61
		for _ = 1, 4 do
			c:update(0)
			assert(c:flush(10))
		end
		local evs = sent_events()
		assert(names(evs) == (what == "sum" and "session_ended session_started economy_tx economy_tx" or "session_ended progression_start"),
			what .. ": " .. names(evs))
		local late, next_sum
		for _, ev in ipairs(evs) do
			if ev.event_name == "progression_start" or ev.props and ev.props.amount == 10 then
				late = ev
			elseif ev.props and ev.props.amount == 5 then
				next_sum = ev
			end
		end
		assert(late.session_id == old and late.event_ts == iso(last * 1000), what .. " belongs to the old session")
		assert(what == "start" or next_sum.session_id ~= old, "the next call belongs to the next session")
		c:shutdown()
	end

	-- A start that found no open session belongs to the next one, however short that is.
	do
		local c, gp = new_client("app_start_of_a_short_session", { batch_size = 1 })
		assert(c:session_start() and c:flush(10) and c:track("filler") and c:session_end())
		requests = {}
		assert(select(2, gp:start_progression("level", "between")) == "queue_full")
		local saved_http, held = http.request, {}
		http.request = function(url, method, callback, headers, body)
			requests[#requests + 1] = { url = url, body = body }
			held[#held + 1] = callback
		end
		-- Each delivery frees one place, and the session itself takes it.
		for _, call in ipairs({ "session_start", "session_end" }) do
			assert(c:flush(10) and c[call](c), call)
			table.remove(held)(nil, nil, { status = 202, response = '{"accepted":1}' })
		end
		http.request = saved_http
		for _ = 1, 4 do
			c:update(0)
			assert(c:flush(10))
		end
		local evs = sent_events()
		assert(names(evs) == "session_ended session_started session_ended progression_start", names(evs))
		assert(evs[4].session_id == evs[2].session_id)
		c:shutdown()
	end

	-- It needs one place then, not one more for a session, so a queue of one is enough. And a
	-- replacement gets the two places of its own.
	do
		local c, gp = new_client("app_late_sum_in_one_place", { buffer_size = 1, batch_size = 1 })
		assert(c:session_start() and c:flush(10))
		assert(gp:earn("coins", 10, "loot") and c:session_end())
		socket.now = socket.now + 61
		for _ = 1, 3 do
			assert(c:flush(10))
			c:update(0)
		end
		local evs = sent_events()
		assert(names(evs) == "session_started session_ended economy_tx", names(evs))
		assert(evs[3].session_id == evs[1].session_id)
		c:shutdown()

		c, gp = new_client("app_replaced_in_three_places", { buffer_size = 3, batch_size = 3 })
		assert(c:session_start() and c:flush(10) and c:track("filler") and gp:earn("coins", 10, "loot"))
		assert(c:session_start(), "what waits must not push a replacement out")
		c:shutdown()
	end

	-- A resource call is activity, the later delivery of its sum is not: the session ends one
	-- idle timeout after the last call. A game that does nothing else stays in its session.
	do
		local c, gp = new_client("app_resource_calls_are_activity", { buffer_size = 50, batch_size = 50, foreground_idle_timeout_seconds = 90 })
		assert(c:session_start())
		for _ = 1, 30 do
			assert(gp:earn("coins", 1, "loot"))
			socket.now = socket.now + 20
			c:update(0)
		end
		local last_call = socket.now - 20
		for _ = 1, 30 do
			socket.now = socket.now + 10
			c:update(0)
		end
		assert(c:flush(10))
		local evs = sent_events()
		local last = evs[#evs]
		assert(names(evs):find("session_started", 2, true) == nil and last.event_name == "app.session_ended", names(evs))
		assert(last.event_ts == iso((last_call + 90) * 1000), "ended at " .. last.event_ts .. ", not at " .. iso((last_call + 90) * 1000))

		-- After that end the next call opens the next session, at its own time.
		assert(gp:earn("coins", 7, "loot"))
		local called = socket.now
		socket.now = socket.now + 61
		c:update(0)
		assert(c:flush(10))
		evs = sent_events()
		assert(names(evs) == "session_started economy_tx" and evs[1].event_ts == iso(called * 1000), names(evs) .. " " .. evs[1].event_ts)
		assert(evs[2].session_id == evs[1].session_id and evs[1].session_id ~= last.session_id)
		c:shutdown()
	end

	-- With a full queue neither that end nor the next start finds a place. What is called
	-- then belongs to the next session, although the old one is still open.
	for _, paused in ipairs({ false, true }) do
		local c, gp = new_client("app_called_after_an_expired_session_" .. tostring(paused), { foreground_idle_timeout_seconds = 30 })
		assert(c:session_start() and c:flush(10))
		local old = sent_events()[1].session_id
		local saved_http, held = http.request, {}
		if paused then
			http.request = function(url, method, callback)
				held[#held + 1] = callback
			end
			fill(c)
			c:flush(10) -- on its way, so the pause cannot make room
		end
		fill(c)
		socket.now = socket.now + 40
		if paused then
			c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST) -- this pause did not find it open
		end
		local dropped = c:snapshot().dropped
		assert(gp:earn("coins", 7, "loot") and select(2, gp:start_progression("level", "next")) == "queue_full")
		http.request = saved_http
		for n = 1, #held do
			held[n](nil, nil, { status = 202, response = '{"accepted":1}' })
		end
		assert(c:snapshot().dropped == dropped, "an accepted call and a start that waits are no drops")
		for _ = 1, 8 do
			socket.now = socket.now + 10
			c:update(0)
			assert(c:flush(10))
		end
		local evs = sent_events()
		assert(names(evs):find("^session_ended session_started "), names(evs))
		local seen = {}
		for _, ev in ipairs(evs) do
			seen[ev.event_name] = ev
		end
		assert(evs[1].session_id == old and seen.economy_tx.session_id == evs[2].session_id
			and seen.progression_start.session_id == evs[2].session_id and evs[2].session_id ~= old)
		c:shutdown()
	end

	-- With a token per player the change waits until the earlier player's work is out.
	do
		local c, gp = new_client("app_sums_and_tokens", {
			token_provider = function(callback)
				callback("token-placeholder", nil, nil)
			end,
		})
		fill(c) -- anonymous events do not hold a sign-in
		assert(c:identify("user-a"))
		local _, p_err = gp:start_progression("level", "waits")
		assert(p_err == "queue_full")
		refuses("events_pending", c:identify("user-b"))
		assert(#flush_events(c) == 2)
		refuses("events_pending", c:identify("user-b")) -- the start is in the queue now
		local evs = flush_events(c)
		assert(#evs == 1 and evs[1].props.name == "waits" and evs[1].user_id == "user-a")
		assert(gp:earn("coins", 10, "loot"))
		refuses("events_pending", c:identify("user-b"))
		evs = flush_events(c)
		assert(#evs == 1 and evs[1].props.amount == 10 and evs[1].user_id == "user-a")
		assert(c:identify("user-b"))
		c:shutdown()
	end

	-- A late start that meets a full queue waits too, and it stays late, as does its end.
	do
		local c, gp = new_client("app_late_and_full", nil, false)
		local last
		for i = 1, 3 do
			local p, p_err = gp:start_progression("level", "late_" .. i)
			assert(p_err == "consent_pending")
			last = p
		end
		local t, t_err = c:start_tutorial("late")
		assert(t_err == "consent_pending")
		assert(c:set_consent(true))
		local evs = deliver(c)
		assert(#evs == 4, "every late start goes out, got " .. #evs)
		for _, ev in ipairs(evs) do
			assert(ev.props.late == true)
		end
		assert(last:finish("success") and t:complete())
		evs = deliver(c)
		assert(#evs == 2 and evs[1].event_name == "progression_end" and evs[1].props.late == true)
		c:shutdown()
	end

	-- The client holds what it owes: a start goes out although the game let go of the object.
	for _, answered in ipairs({ true, false }) do
		local c = new_client("app_let_go_" .. tostring(answered), nil, answered)
		do
			if answered then
				fill(c)
			end
			local _, t_err = c:start_tutorial("let_go")
			assert(t_err == (answered and "queue_full" or "consent_pending"))
		end
		collectgarbage("collect")
		collectgarbage("collect")
		assert(c:set_consent(true) and (answered or #flush_events(c) == 1))
		if answered then
			assert(#deliver(c) == 0) -- a new consent drops it, see above
			fill(c)
			c:start_tutorial("let_go")
			collectgarbage("collect")
			collectgarbage("collect")
			local evs = deliver(c)
			assert(#evs == 1 and evs[1].props.tutorial_id == "let_go")
		end
		c:shutdown()
	end

	-- A refusal changes nothing, whatever the reason: the object stays open, its clock runs
	-- on, and a refused step moves neither the name nor the time of the last one.
	do
		local c, gp = new_client("app_refusal_changes_nothing", { buffer_size = 50, batch_size = 50 })
		local p = assert(gp:start_progression("level", "goes_on"))
		local t = assert(c:start_tutorial("goes_on"))
		assert(t:step("first", 1))
		socket.now = socket.now + 4
		refuses("event_too_large", p:finish("success", { props = big }))
		refuses("event_too_large", t:step("refused", 2, big))
		refuses("event_too_large", t:skip(big))
		assert(not p:is_ended() and not t:is_ended() and gp:current_progression("level") == p)
		socket.now = socket.now + 2
		assert(p:finish("success") and t:step("second", 2))
		refuses("event_too_large", t:step("refused", 3, big))
		assert(t:skip())
		local evs = deliver(c)
		assert(#evs == 6)
		assert(evs[4].event_name == "progression_end" and evs[4].props.duration_ms == 6000)
		assert(evs[5].props.step_id == "second" and evs[5].props.duration_ms == 6000)
		assert(evs[6].event_name == "tutorial_skip" and evs[6].props.step_id == "second")

		-- A start that can never be sent gives an object that refuses and says why.
		local bad, bad_err = gp:start_progression("level", "too_large", { props = big })
		local bad_tut, bad_tut_err = c:start_tutorial("too_large", { props = big })
		assert(bad_err == "event_too_large" and bad:is_refused() and gp:current_progression("level") == nil)
		assert(bad_tut_err == "event_too_large" and bad_tut:is_refused())
		refuses("event_too_large", bad:finish("success"))
		refuses("event_too_large", bad_tut:complete())
		assert(#deliver(c) == 0)
		c:shutdown()
	end

	-- An accepted sum fits into its event: its texts have at most 128 signs, as a name has.
	do
		local c, gp = new_client("app_texts_have_a_limit", { buffer_size = 50, batch_size = 50 })
		local fits, too_long = string.rep("\195\169", 128), string.rep("e", 129)
		assert(gp:earn(fits, 1, fits, { item_type = fits, item_id = fits }))
		refuses("invalid_resource", gp:earn(too_long, 1, "loot"))
		refuses("invalid_reason", gp:spend("coins", 1, too_long))
		refuses("invalid_item_type", gp:earn("coins", 1, "loot", { item_type = too_long }))
		refuses("invalid_item_id", gp:earn("coins", 1, "loot", { item_id = too_long }))
		local p = assert(gp:start_progression("level", fits))
		refuses("invalid_reason", p:finish("failure", { reason = too_long }))
		assert(select(2, gp:start_progression("level", too_long)) == "invalid_name")
		assert(select(2, gp:start_progression("level", "one", { mode = too_long })) == "invalid_mode")
		socket.now = socket.now + 61
		local evs = deliver(c)
		assert(#evs == 2 and evs[2].event_name == "economy_tx" and evs[2].props.item_id == fits, "got " .. #evs)
		c:shutdown()
	end

	-- A step before the answer is never sent, but it was made: its name counts. A step that
	-- a full queue refused does not count.
	do
		local c = new_client("app_step_before_the_answer", nil, false)
		local t = c:start_tutorial("early")
		refuses("consent_pending", t:step("made", 1))
		assert(c:set_consent(true))
		fill(c)
		refuses("queue_full", t:step("refused", 2))
		assert(#deliver(c) == 1) -- the late start
		assert(t:skip())
		local evs = deliver(c)
		assert(#evs == 1 and evs[1].props.step_id == "made", "got " .. tostring(evs[1] and evs[1].props.step_id))
		c:shutdown()
	end

	-- Sending the first event of the next session ends the old one, and that sends what the old
	-- one still holds. Each sum and each start goes out once all the same.
	for _, what in ipairs({ "sum", "due_sum", "start" }) do
		local c, gp = new_client("app_ends_the_old_one_with_a_" .. what,
			{ buffer_size = what == "start" and 3 or 6, batch_size = 3, foreground_idle_timeout_seconds = 30 })
		local round = assert(gp:start_progression("round", "one"))
		assert(c:flush(10))
		requests = {}
		fill(c)
		local waits
		if what == "start" then
			gp:start_progression("level", "of_the_old_session")
		else
			assert(gp:earn("coins", 1, "loot"))
		end
		socket.now = socket.now + 40
		if what == "start" then
			waits = gp:start_progression("level", "of_the_next_session")
		else
			assert(gp:earn("gems", 2, "loot", { progression = round }))
		end
		if what == "due_sum" then
			refuses("queue_full", round:finish("success"))
		end
		assert(c:flush(10)) -- room, but no frame that could end the session
		if what == "due_sum" then
			assert(c:flush(10))
		end
		if what == "start" then
			refuses("queue_full", waits:finish("success"))
		else
			assert(round:finish("success"))
		end
		for _ = 1, 4 do
			socket.now = socket.now + 20
			c:update(0)
			assert(c:flush(10))
		end
		local evs = sent_events()
		assert(names(evs) == (what == "start"
			and "progression_start session_ended session_started progression_start session_ended"
			or "economy_tx session_ended session_started economy_tx progression_end session_ended"), what .. ": " .. names(evs))
		c:shutdown()
	end

	-- A round that was finished before a sign-in and denied after it is over for good.
	for label, change in pairs({
		user = function(c) return c:identify("user-b") end,
		device = function(c) return c:set_anonymous_id("device-b") end,
	}) do
		local c, gp = new_client("app_finished_then_another_" .. label, { buffer_size = 50 })
		assert(c:identify("user-a"))
		local round = assert(gp:start_progression("round", "one"))
		assert(round:finish("failure") and change(c) and c:set_consent(false))
		refuses("consent_denied", round:reopen())
		assert(c:set_consent(true))
		refuses("consent_denied", round:reopen())
		refuses("consent_denied", gp:earn("coins", 1, "loot", { progression = round }))
		assert(gp:current_progression("round") == nil)
		c:shutdown()
	end

	-- Held through a denial, or started, restored or resumed under one: consent_denied for
	-- good, also after a later yes, and dead by name as well: in earn, in spend and as a
	-- parent. Restoring again after that yes gives an object that works.
	do
		local c, gp = new_client("app_dead_after_a_denial", { buffer_size = 50 })
		local saved = "0195c000-0000-7000-8000-000000000777"
		local dead = { open = gp:start_progression("level", "open"), ended = gp:start_progression("level", "ended") }
		assert(dead.ended:finish("success"))
		assert(c:set_consent(false))
		local s_err, r_err
		dead.started, s_err = gp:start_progression("level", "started")
		dead.restored, r_err = gp:restore_progression(saved, "quest", "saved")
		local t, t_err = c:start_tutorial("saved", { resumed = true })
		assert(s_err == "consent_denied" and r_err == "consent_denied" and t_err == "consent_denied")
		assert(not dead.started:is_refused() and not dead.restored:is_refused() and not t:is_refused())
		for _ = 1, 2 do
			for _, object in pairs(dead) do
				refuses("consent_denied", object:finish("success"))
				refuses("consent_denied", object:reopen())
				refuses("consent_denied", object:set_duration_ms(5))
				refuses("consent_denied", gp:earn("coins", 1, "loot", { progression = object }))
				refuses("consent_denied", gp:spend("coins", 1, "shop", { progression = object, props = { slot = 2 } }))
				local child, child_err = gp:start_progression("round", "child", { parent = object })
				assert(child_err == "consent_denied" and child:error() == "consent_denied")
				child, child_err = gp:restore_progression(saved, "round", "child", { parent = object })
				assert(child_err == "consent_denied" and child:error() == "consent_denied")
			end
			refuses("consent_denied", t:step("one", 1))
			refuses("consent_denied", t:complete())
			assert(c:set_consent(true))
		end
		assert(gp:current_progression("quest") == nil and gp:current_progression("round") == nil)
		requests = {}
		local again, again_err = gp:restore_progression(saved, "quest", "saved")
		assert(again ~= dead.restored and again_err == nil and again:finish("success"))
		local evs = deliver(c)
		assert(#evs == 1 and evs[1].event_name == "progression_end" and evs[1].props.progression_id == saved)
		c:shutdown()
	end

	-- What waits leaves a tenth of the queue to new calls, so the end of another round gets
	-- through. The events of a waiting object and its children follow its own start, which
	-- then goes ahead of the older ones.
	for _, waiting in ipairs({ "starts", "sums" }) do
		local c, gp, internal = new_client("app_room_is_shared_with_" .. waiting, { buffer_size = 20, batch_size = 20 })
		local running = assert(gp:start_progression("round", "running"))
		assert(#flush_events(c) == 1)
		fill(c)
		local waits = {}
		for i = 1, waiting == "starts" and 100 or 0 do
			local p_err
			waits[i], p_err = gp:start_progression("round", "waits_" .. i)
			assert(p_err == "queue_full")
		end
		for i = 1, waiting == "sums" and 40 or 0 do
			assert(gp:earn("res_" .. i, i, "loot"))
		end
		assert(gp:earn("gems", 2, "loot", { progression = waits[97] }))
		socket.now = socket.now + 61
		-- A round of delivery and three frames, one or two calls of the game, and what they added.
		local function next_calls(calls)
			assert(#flush_events(c) >= 18)
			for _ = 1, 3 do
				c:update(0)
			end
			assert(#internal.queue.items == 18, waiting .. ": two of twenty places stay open, not " .. 20 - #internal.queue.items)
			calls()
			return internal.queue.items[19], internal.queue.items[20]
		end
		local ended = next_calls(function()
			assert(running:finish("success"))
		end)
		assert(ended.event_name == "progression_end" and ended.props.name == "running")
		if waiting == "starts" then
			local first, second = next_calls(function()
				assert(waits[100]:finish("success"))
			end)
			assert(first.props.name == "waits_100" and second.event_name == "progression_end" and second.props.name == "waits_100")
			first, second = next_calls(function()
				local _, child_err = gp:start_progression("round", "child", { parent = waits[99] })
				assert(child_err == nil)
			end)
			assert(first.props.name == "waits_99" and second.props.name == "child")
			first, second = next_calls(function()
				assert(gp:earn("coins", 1, "loot", { progression = waits[98], props = { slot = 1 } }))
			end)
			assert(first.props.name == "waits_98" and second.event_name == "economy_tx")
			first, second = next_calls(function()
				assert(gp:earn("gems", 1, "loot", { progression = waits[97] })) -- the minute of the first sum is over
			end)
			assert(first.props.name == "waits_97" and second.props.currency_type == "gems" and second.props.amount == 2)
		end
		c:shutdown()
	end

	-- One free place is not enough while a session has to open first: the frames until there
	-- are two neither build an event nor count a drop.
	do
		local c, gp, internal = new_client("app_one_place_left")
		assert(c:session_start() and c:flush(10) and c:session_end())
		requests = {}
		local _, p_err = gp:start_progression("level", "needs_two")
		assert(p_err == "queue_full")
		local dropped, built, enqueue_event = c:snapshot().dropped, 0, internal.enqueue_event
		internal.enqueue_event = function(...)
			built = built + 1
			return enqueue_event(...)
		end
		for _ = 1, 50 do
			c:update(0)
		end
		internal.enqueue_event = nil
		assert(built == 0 and c:snapshot().dropped == dropped, "built " .. built .. " events in 50 frames")
		local evs = deliver(c)
		assert(#evs == 1 and evs[1].event_name == "progression_start")
		c:shutdown()
	end

	-- During a close every call is refused and changes nothing. The close itself sends the
	-- starts and the sums that waited, in the session they were taken in, and ends it last.
	-- It takes the rounds it needs, also where it could leave the rest to the disk.
	for _, case in ipairs({ { answers = "at_once" }, { answers = "later" }, { answers = "later", disk = true } }) do
		local function scene(saved_events)
			local c, gp, internal = new_client("app_close_" .. case.answers .. (case.disk and "_disk" or ""),
				{ spool_enabled = case.disk == true })
			assert(c:session_start() and c:flush(10))
			fill(c)
			local p, p_err = gp:start_progression("level", "closing")
			local t, t_err = c:start_tutorial("closing")
			assert(p_err == "queue_full" and t_err == "queue_full")
			for i = 1, 10 do
				assert(gp:earn("res_" .. i, i, "exit"))
			end
			local saved_http, held = http.request, {}
			local seen, last = {}, nil
			http.request = function(url, method, callback, headers, body)
				for _, ev in ipairs(decode_json(body).events or {}) do
					last = ev.event_name
					seen[last] = (seen[last] or 0) + 1
				end
				held[#held + 1] = callback
				if case.answers == "at_once" then
					callback(nil, nil, { status = 202, response = '{"accepted":1}' })
				end
			end
			local closed, ok, err
			local saved_write = sys.save
			if case.disk then
				sys.save = function() -- not when the close begins
					return false
				end
			end
			assert(c:shutdown(5, function(done, code)
				closed, ok, err = true, done, code
			end))
			sys.save = saved_write
			assert((closed == true) == (case.answers == "at_once"), "a close waits for its answers")
			local queued = #internal.queue.items
			refuses("shutdown", p:finish("success"))
			refuses("shutdown", t:step("one", 1))
			refuses("shutdown", t:complete())
			assert(not p:is_ended() and not t:is_ended() and #internal.queue.items == queued)
			for round = 1, 40 do
				local answering = held
				held = {}
				for i = 1, case.answers == "later" and #answering or 0 do
					answering[i](nil, nil, { status = 202, response = '{"accepted":1}' })
				end
				c:update(0.1)
				if case.disk and round == 1 then
					local saved = saved_events()
					assert(#saved == 12 and saved[1].event_name == "progression_start", "the round on its way is on the disk, and so is all that waits")
				end
			end
			http.request = saved_http
			assert(closed and ok == true and err == nil, "close answered " .. tostring(ok) .. "/" .. tostring(err))
			assert(seen.progression_start == 1 and seen.tutorial_start == 1 and seen.economy_tx == 10)
			assert(seen["app.session_started"] == nil, "a close must not open sessions")
			assert(seen["app.session_ended"] == 1 and last == "app.session_ended")
		end
		if case.disk then
			assert(#with_disk(scene) == 0, "nothing is left for the next launch")
		else
			scene()
		end
	end

	-- One failed delivery does not end a close. What the server refuses for good is gone and
	-- its code is the answer, what fails for a passing reason is repeated, and all that still
	-- waits goes out.
	for _, case in ipairs({ { 400 }, { 400, disk = true }, { 503 }, { 503, disk = true } }) do
		local status, seen, closed, ok, err = case[1], {}, nil, nil, nil
		local function scene()
			local c, gp = new_client("app_close_met_" .. status .. (case.disk and "_disk" or ""), { spool_enabled = case.disk == true })
			assert(c:session_start() and c:flush(10))
			fill(c)
			for i = 1, 5 do
				local _, p_err = gp:start_progression("level", "closing_" .. i)
				assert(p_err == "queue_full")
			end
			local saved_http, held, failed = http.request, {}, false
			http.request = function(url, method, callback, headers, body)
				held[#held + 1] = { answer = callback, events = decode_json(body).events }
			end
			assert(c:shutdown(30, function(done, code)
				closed, ok, err = true, done, code
			end))
			for _ = 1, 40 do
				local answering = held
				held = {}
				for _, request in ipairs(answering) do
					for _, ev in ipairs(failed and request.events or {}) do
						seen[ev.event_name] = (seen[ev.event_name] or 0) + 1
					end
					request.answer(nil, nil, { status = failed and 202 or status, response = '{"accepted":1}' })
					failed = true
				end
				socket.now = socket.now + 0.5
				c:update(0.1)
			end
			http.request = saved_http
		end
		local left = {}
		if case.disk then
			left = with_disk(scene)
		else
			scene()
		end
		assert(#left == 0 and seen.progression_start == 5 and seen["app.session_ended"] == 1,
			status .. ": sent " .. tostring(seen.progression_start) .. " of 5 starts, left " .. #left)
		assert(closed and ok == (status == 503) and err == (status == 400 and "http_400" or nil),
			status .. ": close answered " .. tostring(ok) .. "/" .. tostring(err))
	end

	-- A server has no session whose end would keep its close going, with and without a network.
	for _, network in ipairs({ true, false }) do
		local sent = {}
		local left = with_disk(function()
			local c, gp = new_client("app_close_of_a_server_" .. tostring(network), { source = "backend", spool_enabled = true })
			fill(c)
			for i = 1, 5 do
				local _, p_err = gp:start_progression("match", "match_" .. i)
				assert(p_err == "queue_full")
			end
			requests = {}
			local saved_http = http.request
			if not network then
				http.request = function() end
			end
			assert(c:shutdown(5))
			socket.now = socket.now + 6
			c:update(0.1)
			http.request = saved_http
			sent = drain_requests()
		end)
		local starts = 0
		for _, ev in ipairs(network and sent or left) do
			starts = starts + (ev.event_name == "progression_start" and 1 or 0)
		end
		assert(starts == 5, "a close keeps every start that waited, got " .. starts)
	end

	-- A close sends in as many rounds as its deadline allows, and not one round longer.
	do
		local c, gp = new_client("app_close_on_a_slow_connection")
		fill(c)
		for i = 1, 40 do
			assert(gp:earn("res_" .. i, i, "exit"))
		end
		local saved_http, sent = http.request, 0
		http.request = function(url, method, callback, headers, body)
			socket.now = socket.now + 1
			sent = sent + #decode_json(body).events
			callback(nil, nil, { status = 202, response = '{"accepted":1}' })
		end
		local from = socket.now
		local ok
		assert(c:shutdown(5, function(done)
			ok = done
		end))
		c:update(0.1)
		http.request = saved_http
		assert(ok == false and sent >= 8 and socket.now - from <= 7,
			"sent " .. sent .. " in " .. (socket.now - from) .. " s, answered " .. tostring(ok))
	end

	-- Past its deadline a close sends nothing more, but the durable spool takes every
	-- accepted sum for the next launch, however many rounds that needs, and the end last.
	do
		local closed, ok, err
		local left = with_disk(function()
			local c, gp = new_client("app_close_without_network", { buffer_size = 4, spool_enabled = true })
			assert(c:session_start() and c:flush(10))
			fill(c)
			for i = 1, 30 do
				assert(gp:earn("res_" .. i, i, "exit"))
			end
			local saved_http, saved_write = http.request, sys.save
			http.request = function() end
			sys.save = function() -- not when the close begins
				return false
			end
			assert(c:shutdown(5, function(done, code)
				closed, ok, err = true, done, code
			end))
			sys.save = saved_write
			socket.now = socket.now + 6
			c:update(0.1)
			http.request = saved_http
		end)
		local kept = {}
		for _, ev in ipairs(left) do
			kept[ev.event_name] = (kept[ev.event_name] or 0) + 1
		end
		assert(kept.economy_tx == 30, "kept " .. tostring(kept.economy_tx) .. " of 30 accepted sums")
		assert(kept["app.session_started"] == nil and kept["app.session_ended"] == 1
			and left[#left].event_name == "app.session_ended")
		assert(closed and ok == false and err == "pending", "close answered " .. tostring(ok) .. "/" .. tostring(err))
	end

	-- THE PROCESS ENDS without another call of the SDK. Returns what the next launch sends,
	-- by its ID, and in its order.
	local function next_launch(c, app_key)
		local storage = require("shardpilot.storage")
		storage.release_scope(lifecycle.resolve(c).storage_claim)
		storage.reset()
		requests = {}
		local again = new_client(app_key, { buffer_size = 100, batch_size = 100, spool_enabled = true }, false)
		assert(again:get_consent_state() == "granted" and again:flush(10))
		local evs = sent_events()
		again:shutdown()
		return evs
	end

	local function find(events, name, field, value)
		local found, count = nil, 0
		for _, ev in ipairs(events) do
			if ev.event_name == name and (field == nil or ev.props and ev.props[field] == value) then
				found, count = found or ev, count + 1
			end
		end
		return found, count
	end

	-- In the background the phone may end the game at any moment, so a call leaves and is saved
	-- at once. It belongs to the paused session, and its time is never after the end of that.
	for last, case in ipairs({ { pause = 0 }, { pause = 20 }, { pause = 600, frames = true } }) do
		local app = "app_killed_in_the_background_after_" .. case.pause
		with_disk(function()
			local c, gp = new_client(app, { buffer_size = 50, batch_size = 50, spool_enabled = true, session_timeout_seconds = 30 })
			assert(c:session_start() and gp:earn("coins", 1, "loot"))
			local round, t = assert(gp:start_progression("round", "one")), assert(c:start_tutorial("one"))
			local session, paused = c:get_session_id(), socket.now
			assert(c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST))
			for _ = 1, case.frames and 20 or 1 do
				socket.now = socket.now + case.pause / (case.frames and 20 or 1)
				if case.frames then
					c:update(0)
				end
			end
			requests = {}
			local called = math.min(socket.now, paused + 30)
			-- each kind of call is the last one once: it saves itself
			local kinds = {
				function() return gp:earn("coins", 7, "rewarded_ad", { props = { slot = 2 } }) and t:step("one", 1) and t:complete() and round:finish("success") end,
				function() return c:start_tutorial("two") and gp:start_progression("round", "two") end,
				function() return gp:earn("coins", 100, "rewarded_ad") and gp:earn("coins", 50, "rewarded_ad") end,
			}
			for i = last + 1, last + 3 do
				assert(kinds[(i - 1) % 3 + 1]())
			end
			assert(#requests == 0 and c:get_session_id() == session)
			local evs = next_launch(c, app)
			assert(#evs == 8, app .. ": " .. names(evs))
			assert(find(evs, "economy_tx", "amount", 100) and find(evs, "economy_tx", "amount", 50) and find(evs, "economy_tx", "slot", 2))
			assert(find(evs, "tutorial_step_complete") and find(evs, "tutorial_complete") and find(evs, "tutorial_start", "tutorial_id", "two"))
			assert(find(evs, "progression_end", "name", "one") and find(evs, "progression_start", "name", "two"))
			for _, ev in ipairs(evs) do
				assert(ev.session_id == session and ev.event_ts == iso(called * 1000),
					app .. ": " .. ev.event_name .. " at " .. ev.event_ts .. ", not at " .. iso(called * 1000))
			end
		end)
	end

	-- A game that runs on without the focus stays in that one session. It ends at the deadline
	-- of the pause, not before what came in, and the next call opens a new one. Without a disk
	-- the end may find a place first.
	for _, room in ipairs({ 50, 1 }) do
		local c, gp = new_client("app_runs_on_without_the_focus_" .. room, { buffer_size = room, batch_size = room, session_timeout_seconds = 30 })
		assert(c:session_start() and c:flush(10))
		local paused = socket.now
		c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST)
		fill(c)
		for _ = 1, 3 do
			assert(room == 1 or c:flush(10))
			socket.now = socket.now + 40
			assert(gp:earn("coins", 1, "idle"))
			local items = lifecycle.resolve(c).queue.items
			assert(room == 1 or items[#items].event_name == "economy_tx", "a call in the background leaves at once")
			c:update(0)
		end
		c:on_window_event(window.WINDOW_EVENT_FOCUS_GAINED)
		for _ = 1, 4 do
			assert(c:flush(10))
			c:update(0)
		end
		assert(gp:earn("coins", 5, "idle"))
		for _ = 1, 4 do
			assert(c:flush(10))
			socket.now = socket.now + 20
			c:update(0)
		end
		assert(c:flush(10) and c:session_end() and c:flush(10))
		local evs, amount, first = sent_events(), 0, nil
		for _, ev in ipairs(evs) do
			first = first or ev.session_id
			if ev.event_name == "economy_tx" and ev.session_id == first then
				amount = amount + ev.props.amount
			end
			if ev.session_id == first and (ev.event_name == "economy_tx" or ev.event_name == "app.session_ended") then
				assert(ev.event_ts == iso((paused + 30) * 1000), ev.event_name .. " at " .. ev.event_ts .. ", not at " .. iso((paused + 30) * 1000))
			end
		end
		assert(amount == 3 and select(2, find(evs, "app.session_started")) == 2 and select(2, find(evs, "app.session_ended")) == 2, names(evs))
		c:shutdown()
	end

	-- A disk that fails refuses nothing there: the call waits in the queue and goes out if the
	-- game lives on.
	with_disk(function()
		local c, gp = new_client("app_background_with_a_failing_disk", { buffer_size = 50, batch_size = 50, spool_enabled = true })
		assert(c:session_start() and c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST))
		requests = {}
		sys.save = function()
			return false
		end
		assert(gp:earn("coins", 100, "rewarded_ad") and gp:start_progression("round", "one"):finish("success") and c:flush(10))
		assert(names(sent_events()) == "economy_tx progression_start progression_end")
	end)

	-- persist() answers true for everything that was accepted, and it closes the sums.
	with_disk(function(saved_events)
		local app = "app_killed_after_persist"
		local c, gp = new_client(app, { buffer_size = 50, batch_size = 50, spool_enabled = true })
		assert(c:session_start() and c:flush(10))
		assert(gp:earn("coins", 100, "loot") and gp:spend("gems", 3, "shop") and c:track("of_the_game"))
		local saved_write = sys.save
		sys.save = function()
			return false
		end
		refuses("spool_persist_failed", c:persist())
		sys.save = saved_write
		assert(c:persist())
		assert(gp:earn("coins", 1, "loot")) -- nobody has stored this one
		local evs = next_launch(c, app)
		assert(#evs == 3 and find(evs, "of_the_game"), names(evs))
		assert(find(evs, "economy_tx", "amount", 100) and find(evs, "economy_tx", "amount", 3))

		app = "app_late_start_killed_after_persist"
		c, gp = new_client(app, { buffer_size = 50, batch_size = 50, spool_enabled = true }, false)
		gp:start_progression("level", "late")
		assert(c:set_consent(true) and c:persist())
		assert(find(next_launch(c, app), "progression_start", "late", true))
	end)

	-- Without a network and with a full queue a pause, a persist() and a quit store the sums
	-- and the starts that wait as well. Without the disk they say so.
	for ending, call in pairs({
		pause = function(c) return c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST) end,
		persist = function(c) return c:persist() end,
		quit = function(c) return c:shutdown() end,
	}) do
		local app = "app_killed_with_a_full_queue_by_a_" .. ending
		with_disk(function(saved_events)
			local c, gp = new_client(app, { buffer_size = 20, batch_size = 20, spool_enabled = true })
			assert(c:session_start())
			local saved_http = http.request
			http.request = function() end
			fill(c)
			for i = 1, 10 do
				assert(gp:earn("res_" .. i, i, "loot"))
			end
			socket.now = socket.now + 3
			for i = 1, 5 do
				assert(select(2, gp:start_progression("level", "waits_" .. i)) == "queue_full")
			end
			assert(select(2, c:start_tutorial("waits")) == "queue_full")
			if ending ~= "quit" then
				local saved_write = sys.save
				sys.save = function()
					return false
				end
				refuses("spool_persist_failed", call(c))
				sys.save = saved_write
			end
			assert(call(c))
			local stored, numbers = saved_events(), {}
			assert(#stored == 36, ending .. ": stored " .. #stored .. " of 36")
			for _, ev in ipairs(stored) do
				assert(not numbers[ev.session_sequence], ending .. ": two events with the number " .. ev.session_sequence)
				numbers[ev.session_sequence] = ev.event_ts
			end
			for i = 2, #stored do
				assert(numbers[i - 1] <= numbers[i], ending .. ": number " .. i .. " is earlier than the one before it")
			end
			http.request = saved_http
			local evs = next_launch(c, app)
			assert(select(2, find(evs, "economy_tx")) == 10 and select(2, find(evs, "progression_start")) == 5 and find(evs, "tutorial_start"),
				ending .. ": " .. names(evs))
			for _, ev in ipairs(evs) do
				assert(ev.session_id == evs[1].session_id)
			end
		end)
	end

	-- What was stored goes out as it was stored: the service counts no event that reaches it
	-- in two versions. That holds for the ID of a session that had not opened yet, too.
	for _, found in ipairs({ "an_open_session", "an_expired_session", "an_ended_session" }) do
		with_disk(function(saved_events)
			local c, gp = new_client("app_stored_once_found_" .. found, { buffer_size = 4, batch_size = 1, spool_enabled = true, foreground_idle_timeout_seconds = 300 })
			assert(c:session_start() and c:flush(10))
			local old = sent_events()[1].session_id
			local saved_http, held = http.request, {}
			http.request = function(url, method, callback, headers, body)
				held[#held + 1] = callback
			end
			if found == "an_ended_session" then
				assert(c:track("last") and c:session_end())
			end
			fill(c)
			if found == "an_expired_session" then
				socket.now = socket.now + 400
			end
			assert(gp:earn("coins", 10, "loot") and gp:earn("gems", 1, "loot"))
			assert(select(2, gp:start_progression("level", "waits")) == "queue_full")
			assert(c:persist())
			assert(gp:earn("coins", 5, "loot"))
			socket.now = socket.now + 10
			assert(c:persist())
			local stored = {}
			for _, ev in ipairs(saved_events()) do
				stored[ev.event_id] = json.encode(ev)
			end
			http.request = saved_http
			for i = 1, #held do
				held[i](nil, nil, { status = 503, response = "" })
			end
			for _ = 1, 30 do
				socket.now = socket.now + 5
				c:update(5)
			end
			assert(c:flush(10))
			local compared, sums, next_session = 0, 0, nil
			for _, ev in ipairs(sent_events()) do
				if stored[ev.event_id] then
					assert(stored[ev.event_id] == json.encode(ev), found .. ": " .. ev.event_name .. " went out in another version\n"
						.. stored[ev.event_id] .. "\n" .. json.encode(ev))
					compared = compared + 1
				end
				if ev.event_name == "app.session_started" then
					next_session = ev.session_id
				elseif ev.event_name == "economy_tx" or ev.event_name == "progression_start" then
					sums = sums + 1
					assert((ev.session_id == old) == (found == "an_open_session"), found .. ": " .. ev.event_name)
				end
			end
			assert(sums == 4 and compared >= 4, found .. ": " .. sums .. " sent, " .. compared .. " compared")
			assert(next_session == nil or next_session ~= old)
			assert(c:session_start() and c:get_session_id() ~= next_session and c:flush(10), "an ID opens one session")
			assert(#saved_events() == 0, "a delivered event leaves the disk")
			c:shutdown()
		end)
	end

	-- A close sends what was stored for a session that had not opened yet, and opens it for that.
	with_disk(function(saved_events)
		local c, gp = new_client("app_closed_before_the_next_session", { spool_enabled = true, foreground_idle_timeout_seconds = 30 })
		assert(c:session_start() and c:flush(10))
		fill(c)
		socket.now = socket.now + 60
		assert(gp:earn("coins", 10, "loot") and select(2, gp:start_progression("level", "waits")) == "queue_full")
		assert(c:persist())
		requests = {}
		local ok
		assert(c:shutdown(5, function(done)
			ok = done
		end))
		for _ = 1, 5 do
			c:update(0)
		end
		local evs = sent_events()
		assert(ok and names(evs) == "session_ended session_started progression_start economy_tx session_ended", tostring(ok) .. " " .. names(evs))
		assert(evs[1].session_id ~= evs[2].session_id and evs[4].session_id == evs[2].session_id and #saved_events() == 0)
	end)

	-- A start that a sign-in drops leaves the disk as well. A sum stays, for its own player.
	with_disk(function(saved_events)
		local app = "app_stored_then_another_player"
		local c, gp = new_client(app, { spool_enabled = true })
		assert(c:identify("user-a") and c:session_start())
		local saved_http = http.request
		http.request = function() end
		fill(c)
		assert(gp:earn("coins", 10, "loot") and select(2, gp:start_progression("level", "waits")) == "queue_full")
		assert(c:persist() and find(saved_events(), "progression_start"))
		assert(c:identify("user-b"))
		http.request = saved_http
		assert(not find(saved_events(), "progression_start"), "a dropped start stays on the disk")
		local sum = find(next_launch(c, app), "economy_tx")
		assert(sum and sum.user_id == "user-a")
	end)

	-- ONE VISIT. What was begun before the answer starts in the session that the game opens
	-- after it, with its session_start() or with its next event.
	for _, answer in ipairs({ "grant", "declaration", "declaration_then_grant" }) do
		for _, first in ipairs({ "session_start", "track", "earn" }) do
			local c, gp = new_client("app_one_visit_" .. answer .. "_" .. first, { buffer_size = 50, batch_size = 50 }, false)
			local saved_http = http.request
			http.request = function(url, method, callback, headers, body)
				local events = decode_json(body).events
				requests[#requests + 1] = events and { url = url, body = body } or nil
				callback(nil, nil, { status = events and 202 or 200, response = events and '{"accepted":1}'
					or '{"recorded":true,"admission_basis":"advisory_non_objection","replayed":false}' })
			end
			local t, p = c:start_tutorial("intro"), gp:start_progression("level", "one")
			socket.now = socket.now + 5
			if answer ~= "grant" then
				assert(c:record_non_objection(new_declaration(), function() end))
				c:update(0)
			end
			if answer ~= "declaration" then
				assert(c:set_consent(true))
			end
			c:update(0)
			assert(c:get_session_id() == nil and #sent_events() == 0, "the answer opens no session")
			assert(first == "session_start" and c:session_start() or first == "track" and c:track("menu") or first == "earn" and gp:earn("coins", 1, "gift"))
			c:update(0)
			socket.now = socket.now + 50
			assert(t:complete() and p:finish("success") and c:session_end() and c:flush(10))
			local evs = sent_events()
			assert(#evs == 6 and select(2, find(evs, "tutorial_start", "late", true)) == 1 and select(2, find(evs, "progression_start", "late", true)) == 1,
				answer .. ": " .. names(evs))
			for _, ev in ipairs(evs) do
				assert(ev.session_id == evs[1].session_id, answer .. ": one visit, not two")
			end
			http.request = saved_http
			c:shutdown()
		end
	end

	-- A declaration that the service refuses before a session has opened is no answer: the start
	-- waits for the next one.
	do
		local c, gp = new_client("app_late_start_and_a_refused_declaration", { buffer_size = 50, batch_size = 50 }, false)
		local saved_http = http.request
		http.request = function(url, method, callback)
			callback(nil, nil, { status = 400, response = "{}" })
		end
		gp:start_progression("level", "one")
		c:record_non_objection(new_declaration(), function() end)
		c:update(61)
		http.request = saved_http
		assert(c:set_consent(true) and c:session_start())
		requests = {}
		assert(c:flush(10) and names(sent_events()) == "session_started progression_start")
		c:shutdown()
	end

	-- A sign-in ends a declaration and deletes what it admitted, but not what was begun before
	-- it: that waits for the next answer, and starts for the player who has come, as the later
	-- events of its object do.
	for change, call in pairs({
		user = function(c) return c:identify("player-1") end,
		device = function(c) return c:set_anonymous_id("device-b") end,
	}) do
		for _, answer in ipairs({ "declaration", "grant" }) do
			for _, before in ipairs({ "nobody", "player-0" }) do
				local c, gp = new_client(("app_late_start_and_a_new_%s_%s_%s"):format(change, answer, before), { buffer_size = 50, batch_size = 50 }, false)
				local saved_http, declaration = http.request, new_declaration()
				http.request = function(url, method, callback, headers, body)
					local events = decode_json(body).events
					requests[#requests + 1] = events and { url = url, body = body } or nil
					callback(nil, nil, { status = events and 202 or 200, response = events and '{"accepted":1}'
						or '{"recorded":true,"admission_basis":"advisory_non_objection","replayed":false}' })
				end
				assert(before == "nobody" or c:identify(before))
				local t, p = c:start_tutorial("intro"), gp:start_progression("level", "one")
				assert(c:record_non_objection(declaration, function() end))
				c:update(0)
				socket.now = socket.now + 3
				assert(call(c))
				if answer == "grant" then
					assert(c:set_consent(true))
				else
					assert(c:record_non_objection(declaration, function() end))
				end
				assert(c:session_start())
				c:update(0)
				assert(t:step("one", 1) and t:complete() and p:finish("success") and c:flush(10))
				http.request = saved_http
				local evs = sent_events()
				assert(names(evs) == "session_started tutorial_start progression_start tutorial_step_complete tutorial_complete progression_end",
					change .. " and " .. answer .. ": " .. names(evs))
				for _, ev in ipairs(evs) do
					assert(ev.session_id == evs[1].session_id and ev.user_id == evs[1].user_id and ev.anonymous_id == evs[1].anonymous_id,
						change .. " and " .. answer .. ": " .. ev.event_name .. " is not of the player who has come")
				end
				c:shutdown()
			end
		end
	end

	-- It waits a minute for that session, and not at all when the game goes to the background,
	-- asks for a delivery, signs a player in or goes on with the object itself.
	for reason, call in pairs({
		minute = function(c) c:update(59) assert(c:get_session_id() == nil) c:update(2) assert(c:get_session_id() ~= nil) end,
		pause = function(c) c:on_window_event(window.WINDOW_EVENT_FOCUS_LOST) end,
		delivery = function(c) return c:flush(10) end,
		sign_in = function(c) return c:identify("user-a") end,
		own_end = function(_, p) return p:finish("success") end,
		close = function(c) return c:shutdown() end,
	}) do
		local c, gp = new_client("app_late_start_and_the_" .. reason, { buffer_size = 50, batch_size = 1 }, false)
		local p = gp:start_progression("level", "one")
		assert(c:set_consent(true))
		requests = {}
		call(c, p)
		c:update(0)
		local start = find(sent_events(), "progression_start")
		assert(start and start.props.late == true and start.user_id == nil, reason .. ": the late start did not go out")
		c:shutdown()
	end

	-- A session that ends in the frame that opened it, or without any, holds it too. The end
	-- finds its place, and there is one.
	do
		local c, gp = new_client("app_late_start_in_a_session_without_a_frame", { buffer_size = 50, batch_size = 50, foreground_idle_timeout_seconds = 30 }, false)
		local p = gp:start_progression("level", "one")
		assert(c:set_consent(true) and c:session_start() and gp:earn("coins", 1, "loot", { progression = p }))
		socket.now = socket.now + 60
		assert(p:finish("success") and c:session_end() and c:flush(10))
		local evs = sent_events()
		assert(names(evs) == "session_started progression_start economy_tx session_ended session_started progression_end session_ended", names(evs))
		assert(evs[2].session_id == evs[1].session_id)
		c:shutdown()
	end
	do
		local c, gp = new_client("app_late_start_in_a_short_session", { buffer_size = 2, batch_size = 2 }, false)
		gp:start_progression("level", "one")
		assert(c:set_consent(true))
		requests = {}
		assert(c:session_start() and c:session_end())
		for _ = 1, 3 do
			assert(c:flush(10))
			c:update(0)
		end
		local evs = sent_events()
		assert(names(evs) == "session_started session_ended progression_start" and evs[3].session_id == evs[1].session_id, names(evs))
		c:shutdown()
	end

	-- Nothing carries the second of the declaration itself, which the service refuses: not a
	-- sum of that second, nor one that a grant overtakes on the way.
	for _, case in ipairs({ "alone", "called_twice", "then_a_grant" }) do
		local c, gp = new_client("app_earned_with_the_declaration_" .. case, nil, false)
		local saved_http, sent = http.request, {}
		http.request = function(url, method, callback, headers, body)
			local events = decode_json(body).events
			for _, ev in ipairs(events or {}) do
				sent[#sent + 1] = ev
			end
			callback(nil, nil, { status = 200, response = events and '{"accepted":1}'
				or '{"recorded":true,"admission_basis":"advisory_non_objection","replayed":false}' })
		end
		local declared = socket.now
		assert(c:record_non_objection(new_declaration(), function() end))
		if case == "then_a_grant" then
			fill(c)
		end
		assert(gp:earn("coins", 50, "daily_login"))
		if case == "called_twice" then
			assert(gp:earn("coins", 50, "daily_login"))
		end
		if case == "then_a_grant" then
			assert(c:set_consent(true) and c:flush(10) and c:persist() == false)
			assert(c:session_end() and c:flush(10))
		else
			socket.now = socket.now + 61
			c:update(0)
			assert(c:flush(10))
		end
		http.request = saved_http
		local sum = find(sent, "economy_tx")
		assert(sum and sum.event_ts == iso(declared * 1000 + 1), case .. ": " .. tostring(sum and sum.event_ts) .. ", declared at " .. iso(declared * 1000))
		c:shutdown()
	end

	-- An accepted sum fits into its event whatever it grows to: letters may take several bytes.
	-- What could grow too large gets an event for each call, and what never fits is refused at
	-- the call, before the answer about consent as well.
	do
		local c, gp = new_client("app_letters_of_three_bytes", { buffer_size = 50, batch_size = 50 })
		assert(c:identify("user-a"))
		local long = string.rep("\230\151\165", 120)
		local never = string.rep("\240\159\152\128", 128)
		refuses("event_too_large", gp:earn(never, 1, never, { item_type = never, item_id = never }))
		assert(c:get_session_id() == nil, "a refused call opens no session")
		local sums, events = 0, 0
		for length = 1, 128 do
			local item = { item_type = long, item_id = string.rep("\230\151\165", length) }
			if gp:earn(long, 0.1, long, item) then
				local calls = 1
				item.balance_after = 1.2345678901234e-300
				for _ = 1, 11 do
					calls = calls + (gp:earn(long, 1.2345678901234e+300, long, item) and 1 or 0)
				end
				socket.now = socket.now + 61
				local evs, counted = deliver(c), 0
				for _, ev in ipairs(evs) do
					counted = counted + (ev.props.count or 1)
				end
				assert(counted == calls, "accepted " .. calls .. " calls with " .. length .. " letters, sent " .. counted)
				sums, events = sums + (#evs == 1 and 1 or 0), events + (#evs == 1 and 0 or 1)
			end
		end
		assert(sums > 0 and events > 0, sums .. " sums, " .. events .. " with events of their own")
		c:shutdown()

		c, gp = new_client("app_too_large_before_the_answer", { buffer_size = 50, batch_size = 50 }, false)
		local p, p_err = gp:start_progression("level", "one", { props = big })
		local t, t_err = c:start_tutorial("one", { props = big })
		assert(p_err == "event_too_large" and p:is_refused() and t_err == "event_too_large" and t:is_refused())
		assert(c:set_consent(true) and #deliver(c) == 0)
		c:shutdown()
	end

	-- A round that was finished before the answer and reopened is open again: its late start
	-- goes ahead of its end.
	for _, reopened in ipairs({ "before_the_answer", "after_the_answer" }) do
		local c, gp = new_client("app_reopened_" .. reopened, { buffer_size = 50, batch_size = 50 }, false)
		local p = gp:start_progression("level", "one")
		refuses("consent_pending", p:finish("failure"))
		if reopened == "before_the_answer" then
			assert(p:reopen())
		end
		assert(c:set_consent(true))
		assert(reopened == "before_the_answer" or #deliver(c) == 0, "ended before the answer: never sent")
		if reopened == "after_the_answer" then
			assert(p:reopen())
		end
		assert(p:finish("success"))
		local evs = deliver(c)
		assert(#evs == 2 and evs[1].event_name == "progression_start" and evs[2].event_name == "progression_end", reopened .. ": " .. names(evs))
		assert(evs[1].props.late == true and evs[2].props.late == true and evs[2].props.continues == 1)
		c:shutdown()
	end

	-- One sum that waits has a round of its own in a close, although the disk has it already.
	with_disk(function(saved_events)
		local c, gp = new_client("app_close_with_one_sum", { spool_enabled = true })
		assert(c:session_start() and c:flush(10))
		fill(c)
		assert(gp:earn("coins", 10, "loot"))
		local saved_http, held, closed = http.request, {}, nil
		http.request = function(url, method, callback)
			held[#held + 1] = callback
		end
		assert(c:shutdown(5, function(ok)
			closed = ok
		end))
		for _ = 1, 10 do
			local answering = held
			held = {}
			for i = 1, #answering do
				answering[i](nil, nil, { status = 202, response = '{"accepted":1}' })
			end
			c:update(0.1)
		end
		http.request = saved_http
		assert(closed == true and #saved_events() == 0, "a close with time left leaves nothing to the next launch")
	end)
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
				if step.expect_events then
					c:update(0)
					local emitted = flush_events(c)
					verify_events(emitted, step.expect_events, handles, label)
				end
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
	assert(ran_checks == #(spec.contract_checks or {}) and ran_checks >= 3, "expected all contract checks to run")
	assert(total_events_verified >= 57, "expected >= 57 verified conformance events, got " .. total_events_verified)
end

print("shardpilot defold gameplay layer tests passed")
