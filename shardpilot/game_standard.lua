local clock = require "shardpilot.clock"
local id = require "shardpilot.id"

local M = {}

local MAX_UNSIGNED_16 = 65535
local MAX_UNSIGNED_32 = 4294967295

local ROUND_KINDS = {
	level = true,
	run = true,
	match = true,
}

local MATCH_REASONS = {
	won = "victory",
	lost = "defeat",
	left = "voluntary_quit",
}

local function is_integer(value)
	return type(value) == "number"
		and value == math.floor(value)
		and value == value
		and value > -math.huge
		and value < math.huge
end

local function valid_unsigned_32(value)
	return is_integer(value) and value >= 0 and value <= MAX_UNSIGNED_32
end

local function trim_non_empty(value)
	if type(value) ~= "string" then
		return nil
	end
	local trimmed = value:match("^[ \t\n\v\f\r]*(.-)[ \t\n\v\f\r]*$")
	if trimmed == "" then
		return nil
	end
	return trimmed
end

local function ensure_state(c)
	local state = c.game_standard_state
	if not state then
		state = {
			round = nil,
			tutorials = {},
			last_screen_name = nil,
		}
		c.game_standard_state = state
	end
	return state
end

local function new_timer(c, now)
	return {
		active_ms = 0,
		active_since_ms = now,
		active_since_frames = c.frame_seconds or 0,
		paused = c.backgrounded == true,
	}
end

local function active_delta_ms(timer, c, now)
	local wall = now - timer.active_since_ms
	local frames = math.floor(((c.frame_seconds or 0) - timer.active_since_frames) * 1000)
	local delta = wall
	if frames > delta then
		delta = frames
	end
	if delta < 0 then
		return 0
	end
	return math.floor(delta)
end

local function pause_timer(timer, c, now)
	if not timer or timer.paused then
		return
	end
	timer.active_ms = timer.active_ms + active_delta_ms(timer, c, now)
	timer.paused = true
end

local function resume_timer(timer, c, now)
	if not timer or not timer.paused then
		return
	end
	timer.active_since_ms = now
	timer.active_since_frames = c.frame_seconds or 0
	timer.paused = false
end

local function shift_timer(timer, back)
	if not timer or timer.paused then
		return
	end
	timer.active_since_ms = timer.active_since_ms - back
end

local function elapsed_ms(timer, c, now)
	if not timer then
		return nil
	end
	local total = timer.active_ms
	if not timer.paused then
		total = total + active_delta_ms(timer, c, now)
	end
	if total < 0 then
		return 0
	end
	if total > MAX_UNSIGNED_32 then
		return MAX_UNSIGNED_32
	end
	return math.floor(total)
end

local function check_lifecycle(c)
	if not c.initialized or c.closing then
		return c:_record_refusal("shutdown")
	end
	return true
end

function M.pause(c, now)
	local state = c.game_standard_state
	if not state then
		return
	end
	now = now or clock.unix_ms()
	if state.round then
		pause_timer(state.round.timer, c, now)
	end
	for _, entry in pairs(state.tutorials) do
		pause_timer(entry.started, c, now)
		pause_timer(entry.last_step, c, now)
	end
end

function M.resume(c, now)
	local state = c.game_standard_state
	if not state then
		return
	end
	now = now or clock.unix_ms()
	if state.round then
		resume_timer(state.round.timer, c, now)
	end
	for _, entry in pairs(state.tutorials) do
		resume_timer(entry.started, c, now)
		resume_timer(entry.last_step, c, now)
	end
end

function M.shift_times(c, back)
	local state = c.game_standard_state
	if not state then
		return
	end
	if state.round then
		shift_timer(state.round.timer, back)
	end
	for _, entry in pairs(state.tutorials) do
		shift_timer(entry.started, back)
		shift_timer(entry.last_step, back)
	end
end

function M.clear(c)
	c.game_standard_state = nil
end

function M.round_started(c, kind, stage, attempt, mode, options)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if options == nil and type(mode) == "table" then
		options = mode
		mode = nil
	elseif mode == nil and options == nil and type(attempt) == "table" then
		options = attempt
		attempt = nil
	elseif attempt == nil and mode == nil and options == nil and type(stage) == "table" then
		options = stage
		stage = nil
	end
	if options ~= nil and type(options) ~= "table" then
		return c:_record_refusal("invalid_options")
	end
	if type(kind) ~= "string" or not ROUND_KINDS[kind] then
		return c:_record_refusal("invalid_round_kind")
	end
	if stage == nil and options and options.stage ~= nil then
		stage = options.stage
	end
	if attempt == nil and options and options.attempt ~= nil then
		attempt = options.attempt
	end
	if mode == nil and options and options.mode ~= nil then
		mode = options.mode
	end

	local clean_mode = nil
	if mode ~= nil then
		if type(mode) ~= "string" then
			return c:_record_refusal("invalid_mode")
		end
		clean_mode = trim_non_empty(mode)
	end

	local state = ensure_state(c)
	local had_open = state.round ~= nil
	local event_name, props, new_round

	if kind == "match" then
		local clean_stage = nil
		if stage ~= nil then
			if type(stage) ~= "string" then
				return c:_record_refusal("invalid_stage")
			end
			clean_stage = trim_non_empty(stage)
		end
		local match_id = nil
		if options and options.match_id ~= nil then
			match_id = trim_non_empty(options.match_id)
			if not match_id then
				return c:_record_refusal("invalid_match_id")
			end
		else
			match_id = id.uuid()
		end
		event_name = "match_start"
		props = {
			match_id = match_id,
			game_type = clean_mode,
			stage = clean_stage,
		}
		new_round = {
			kind = kind,
			stage = clean_stage,
			mode = clean_mode,
			match_id = match_id,
		}
	else
		if not c:_require_client_source() then
			return c:_record_refusal("source_not_client")
		end
		local clean_stage = nil
		if stage ~= nil then
			if type(stage) ~= "string" then
				return c:_record_refusal("invalid_stage")
			end
			clean_stage = trim_non_empty(stage)
		end
		if kind == "run" and clean_stage == nil then
			clean_stage = "run"
		end
		if clean_stage == nil then
			return c:_record_refusal("invalid_stage")
		end
		if attempt == nil then
			attempt = 1
		end
		if not is_integer(attempt) or attempt < 1 or attempt > MAX_UNSIGNED_16 then
			return c:_record_refusal("invalid_attempt")
		end
		event_name = "level_start"
		props = {
			level_id = clean_stage,
			attempt = attempt,
			mode = clean_mode,
			round_kind = kind,
		}
		new_round = {
			kind = kind,
			stage = clean_stage,
			attempt = attempt,
			mode = clean_mode,
		}
	end

	local now = clock.unix_ms()
	local ok, err = c:track(event_name, props)
	if not ok then
		return false, err
	end
	new_round.timer = new_timer(c, now)
	state.round = new_round
	if had_open then
		return true, nil, "previous_round_open"
	end
	return true
end

function M.round_ended(c, result, score, reason, options)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if options == nil and type(reason) == "table" then
		options = reason
		reason = nil
	elseif reason == nil and options == nil and type(score) == "table" then
		options = score
		score = nil
	end
	if options ~= nil and type(options) ~= "table" then
		return c:_record_refusal("invalid_options")
	end

	local state = c.game_standard_state
	local round = state and state.round or nil
	if not round then
		return c:_record_refusal("round_not_started")
	end
	if type(result) ~= "string" or not MATCH_REASONS[result] then
		return c:_record_refusal("invalid_round_result")
	end
	if round.kind == "run" and result == "won" then
		return c:_record_refusal("invalid_round_result")
	end

	if score == nil and options and options.score ~= nil then
		score = options.score
	end
	if reason == nil and options and options.reason ~= nil then
		reason = options.reason
	end

	if score ~= nil and not valid_unsigned_32(score) then
		return c:_record_refusal("invalid_score")
	end
	local clean_reason = nil
	if reason ~= nil then
		if type(reason) ~= "string" then
			return c:_record_refusal("invalid_reason")
		end
		clean_reason = trim_non_empty(reason)
	end

	local length = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return c:_record_refusal("invalid_duration")
		end
		length = options.duration_ms
	else
		length = elapsed_ms(round.timer, c, clock.unix_ms())
	end

	local placement = nil
	if options and options.placement ~= nil then
		if not is_integer(options.placement) or options.placement < 1 or options.placement > MAX_UNSIGNED_16 then
			return c:_record_refusal("invalid_placement")
		end
		placement = options.placement
	end

	local event_name, props, track_opts
	if round.kind == "match" then
		event_name = "match_end"
		track_opts = { schema_version = 2 }
		props = {
			match_id = round.match_id,
			elimination_reason = MATCH_REASONS[result],
			quit_flag = result == "left",
			survival_time_ms = length,
			score = score,
			placement = placement,
		}
	else
		if not c:_require_client_source() then
			return c:_record_refusal("source_not_client")
		end
		props = {
			level_id = round.stage,
			attempt = round.attempt,
			duration_ms = length,
			score = score,
			mode = round.mode,
			round_kind = round.kind,
		}
		if result == "won" then
			event_name = "level_complete"
		elseif result == "lost" then
			event_name = "level_fail"
			props.fail_reason = clean_reason or (round.kind == "run" and "run_over" or "lost")
		else
			event_name = "level_fail"
			props.fail_reason = "quit"
			props.reason_detail = clean_reason
		end
	end

	local ok, err = c:track(event_name, props, nil, track_opts)
	if not ok then
		return false, err
	end
	state.round = nil
	return true
end

function M.tutorial_started(c, tutorial_id)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if not c:_require_client_source() then
		return c:_record_refusal("source_not_client")
	end
	local clean_id = trim_non_empty(tutorial_id)
	if not clean_id then
		return c:_record_refusal("invalid_tutorial_id")
	end
	local now = clock.unix_ms()
	local ok, err = c:track("tutorial_start", { tutorial_id = clean_id })
	if not ok then
		return false, err
	end
	local state = ensure_state(c)
	state.tutorials[clean_id] = {
		started = new_timer(c, now),
		last_step = new_timer(c, now),
	}
	return true
end

function M.tutorial_step(c, tutorial_id, step_id, step_order, options)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if not c:_require_client_source() then
		return c:_record_refusal("source_not_client")
	end
	local clean_id = trim_non_empty(tutorial_id)
	if not clean_id then
		return c:_record_refusal("invalid_tutorial_id")
	end
	local clean_step = trim_non_empty(step_id)
	if not clean_step then
		return c:_record_refusal("invalid_step_id")
	end
	if not is_integer(step_order) or step_order < 1 or step_order > MAX_UNSIGNED_16 then
		return c:_record_refusal("invalid_step_order")
	end
	if options ~= nil and type(options) ~= "table" then
		return c:_record_refusal("invalid_options")
	end

	local state = ensure_state(c)
	local entry = state.tutorials[clean_id]
	local now = clock.unix_ms()
	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return c:_record_refusal("invalid_duration")
		end
		duration_ms = options.duration_ms
	elseif entry and entry.last_step then
		duration_ms = elapsed_ms(entry.last_step, c, now)
	end

	local ok, err = c:track("tutorial_step_complete", {
		tutorial_id = clean_id,
		step_id = clean_step,
		step_order = step_order,
		duration_ms = duration_ms,
	})
	if not ok then
		return false, err
	end
	if entry then
		entry.last_step = new_timer(c, now)
	else
		state.tutorials[clean_id] = {
			started = nil,
			last_step = new_timer(c, now),
		}
	end
	return true
end

function M.tutorial_finished(c, tutorial_id, options)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if not c:_require_client_source() then
		return c:_record_refusal("source_not_client")
	end
	local clean_id = trim_non_empty(tutorial_id)
	if not clean_id then
		return c:_record_refusal("invalid_tutorial_id")
	end
	if options ~= nil and type(options) ~= "table" then
		return c:_record_refusal("invalid_options")
	end

	local state = c.game_standard_state
	local entry = state and state.tutorials[clean_id] or nil
	local now = clock.unix_ms()
	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return c:_record_refusal("invalid_duration")
		end
		duration_ms = options.duration_ms
	elseif entry and entry.started then
		duration_ms = elapsed_ms(entry.started, c, now)
	end

	local ok, err = c:track("tutorial_complete", {
		tutorial_id = clean_id,
		duration_ms = duration_ms,
	})
	if not ok then
		return false, err
	end
	if state then
		state.tutorials[clean_id] = nil
	end
	return true
end

function M.screen(c, name)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if not c:_require_client_source() then
		return c:_record_refusal("source_not_client")
	end
	local clean_name = trim_non_empty(name)
	if not clean_name then
		return c:_record_refusal("invalid_screen_name")
	end
	local state = ensure_state(c)
	local ok, err = c:track("app.screen_view", {
		screen_name = clean_name,
		previous_screen_name = state.last_screen_name,
	})
	if not ok then
		return false, err
	end
	state.last_screen_name = clean_name
	return true
end

local function track_currency(c, direction, currency, amount, reason, balance_after)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	local clean_currency = trim_non_empty(currency)
	if not clean_currency then
		return c:_record_refusal("invalid_currency")
	end
	if not is_integer(amount) or amount < 1 then
		return c:_record_refusal("invalid_amount")
	end
	local clean_reason = trim_non_empty(reason)
	if not clean_reason then
		return c:_record_refusal("invalid_reason")
	end
	if balance_after ~= nil and (not is_integer(balance_after) or balance_after < 0) then
		return c:_record_refusal("invalid_balance_after")
	end
	local state = c.game_standard_state
	local match_id = nil
	if state and state.round and state.round.kind == "match" then
		match_id = state.round.match_id
	end
	return c:track("economy_tx", {
		direction = direction,
		currency_type = clean_currency,
		amount = amount,
		reason = clean_reason,
		balance_after = balance_after,
		match_id = match_id,
	}, nil, { schema_version = 2 })
end

function M.currency_earned(c, currency, amount, reason, balance_after)
	return track_currency(c, "source", currency, amount, reason, balance_after)
end

function M.currency_spent(c, currency, amount, reason, balance_after)
	return track_currency(c, "sink", currency, amount, reason, balance_after)
end

function M.feature(c, key)
	local alive, alive_err = check_lifecycle(c)
	if not alive then
		return false, alive_err
	end
	if not c:_require_client_source() then
		return c:_record_refusal("source_not_client")
	end
	local clean_key = trim_non_empty(key)
	if not clean_key then
		return c:_record_refusal("invalid_feature_key")
	end
	return c:track("app.feature_used", { feature_key = clean_key })
end

return M
