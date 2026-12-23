-- Optional gameplay telemetry module for ShardPilot Defold SDK.
-- Provides progression objects, tutorial objects, and resource helpers over the
-- core analytics client without coupling the core SDK to game concepts.

local clock = require "shardpilot.clock"
local id = require "shardpilot.id"
local lifecycle = require "shardpilot.internal.lifecycle"
local utf8 = require "shardpilot.utf8"

local M = {}

local MAX_KIND_BYTES = 40
local MAX_NAME_CHARS = 128
local MAX_ID_CHARS = 128
local MAX_UNSIGNED_16 = 65535
local MAX_UNSIGNED_32 = 4294967295

local function is_finite_number(value)
	return type(value) == "number"
		and value == value
		and value > -math.huge
		and value < math.huge
end

local function is_integer(value)
	return is_finite_number(value) and value == math.floor(value)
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

local function code_point_length(value)
	local _, count = utf8.repair(value)
	return count
end

local function valid_kind(value)
	if type(value) ~= "string" then
		return false
	end
	if #value < 1 or #value > MAX_KIND_BYTES then
		return false
	end
	return value:match("^[a-z0-9_]+$") ~= nil
end

local function copy_props(props)
	if props == nil then
		return {}
	end
	if type(props) ~= "table" then
		return nil, "invalid_props"
	end
	local out = {}
	for k, v in pairs(props) do
		out[k] = v
	end
	return out
end

local function resolve_progression_id(value)
	if value == nil then
		return nil
	end
	if type(value) == "table" then
		local pid = trim_non_empty(value.id)
		if pid then
			return pid
		end
		return nil, "invalid_parent"
	end
	local pid = trim_non_empty(value)
	if not pid then
		return nil, "invalid_parent"
	end
	return pid
end

local function client_for(bound_target)
	return lifecycle.resolve(bound_target)
end

local function new_timer(client, now_ms, initial_ms)
	return {
		active_ms = initial_ms or 0,
		active_since_ms = now_ms,
		active_since_frames = client and client.frame_seconds or 0,
		paused = client and client.backgrounded == true or false,
	}
end

local function active_delta_ms(timer, client, now_ms)
	local wall = now_ms - timer.active_since_ms
	local frames = 0
	if client and client.frame_seconds then
		frames = math.floor((client.frame_seconds - timer.active_since_frames) * 1000)
	end
	local delta = wall
	if frames > delta then
		delta = frames
	end
	if delta < 0 then
		return 0
	end
	return math.floor(delta)
end

local function pause_timer(timer, client, now_ms)
	if not timer or timer.paused then
		return
	end
	timer.active_ms = timer.active_ms + active_delta_ms(timer, client, now_ms)
	timer.paused = true
end

local function resume_timer(timer, client, now_ms)
	if not timer or not timer.paused then
		return
	end
	timer.active_since_ms = now_ms
	timer.active_since_frames = client and client.frame_seconds or 0
	timer.paused = false
end

local function shift_timer(timer, back_ms)
	if not timer or timer.paused then
		return
	end
	timer.active_since_ms = timer.active_since_ms - back_ms
end

local function read_timer_ms(timer, client, now_ms)
	local total = timer.active_ms
	if not timer.paused then
		total = total + active_delta_ms(timer, client, now_ms)
	end
	if total < 0 then
		return 0
	end
	if total > MAX_UNSIGNED_32 then
		return MAX_UNSIGNED_32
	end
	return math.floor(total)
end

local function track_event(bound_target, event_name, props, schema_version)
	local client = client_for(bound_target)
	if not client then
		return false, "client_not_initialized"
	end
	local opts = nil
	if schema_version and schema_version ~= 1 then
		opts = { schema_version = schema_version }
	end
	return client:track(event_name, props, nil, opts)
end

local function progression_schema_version(bound_target)
	local client = client_for(bound_target)
	if lifecycle.source(client) == "backend" then
		return 2
	end
	return 1
end

local function economy_schema_version(bound_target)
	local client = client_for(bound_target)
	if lifecycle.source(client) == "backend" then
		return 2
	end
	return 3
end

local function record_client_refusal(bound_target, code)
	local client = client_for(bound_target)
	if client and client._record_refusal then
		return client:_record_refusal(code)
	end
	return false, code
end

-- Progression object methods
local Progression = {}
Progression.__index = Progression

function Progression:on_pause(now_ms)
	pause_timer(self._timer, client_for(self._bound_target), now_ms or clock.unix_ms())
end

function Progression:on_resume(now_ms)
	resume_timer(self._timer, client_for(self._bound_target), now_ms or clock.unix_ms())
end

function Progression:on_shift_times(back_ms)
	shift_timer(self._timer, back_ms)
end

function Progression:get_id()
	return self.id
end

function Progression:is_ended()
	return self._ended == true
end

function Progression:elapsed_ms()
	if self._explicit_duration_ms ~= nil then
		return self._explicit_duration_ms
	end
	if self._final_duration_ms ~= nil then
		return self._final_duration_ms
	end
	return read_timer_ms(self._timer, client_for(self._bound_target), clock.unix_ms())
end

function Progression:set_duration_ms(ms)
	if not valid_unsigned_32(ms) then
		return false, "invalid_duration_ms"
	end
	self._explicit_duration_ms = ms
	return true
end

local function settle_progression(self, result, score, reason, props, options)
	if self._ended then
		return false, "already_ended"
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(self._bound_target, "invalid_options")
	end
	if score ~= nil and not is_finite_number(score) then
		return record_client_refusal(self._bound_target, "invalid_score")
	end
	local clean_reason = nil
	if reason ~= nil then
		if type(reason) ~= "string" then
			return record_client_refusal(self._bound_target, "invalid_reason")
		end
		clean_reason = trim_non_empty(reason)
	end
	local out, props_err = copy_props(props)
	if not out then
		return record_client_refusal(self._bound_target, props_err)
	end

	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return record_client_refusal(self._bound_target, "invalid_duration_ms")
		end
		duration_ms = options.duration_ms
	elseif self._explicit_duration_ms ~= nil then
		duration_ms = self._explicit_duration_ms
	else
		duration_ms = read_timer_ms(self._timer, client_for(self._bound_target), clock.unix_ms())
	end

	out.progression_id = self.id
	out.kind = self.kind
	out.result = result
	out.duration_ms = duration_ms
	out.name = self.name
	out.attempt = self.attempt
	out.mode = self.mode
	out.parent_id = self.parent_id
	out.score = score
	out.reason = clean_reason

	self._ended = true
	self._final_duration_ms = duration_ms
	lifecycle.unobserve(self._observed_client, self)

	local version = progression_schema_version(self._bound_target)
	return track_event(self._bound_target, "progression_end", out, version)
end

function Progression:complete(score, props, options)
	if props == nil and options == nil and type(score) == "table" then
		props = score
		score = nil
	end
	return settle_progression(self, "completed", score, nil, props, options)
end

function Progression:fail(reason, score, props, options)
	if score == nil and props == nil and options == nil and type(reason) == "table" then
		props = reason
		reason = nil
	elseif props == nil and options == nil and type(score) == "table" then
		props = score
		score = nil
	end
	return settle_progression(self, "failed", score, reason, props, options)
end

function Progression:draw(score, props, options)
	if props == nil and options == nil and type(score) == "table" then
		props = score
		score = nil
	end
	return settle_progression(self, "draw", score, nil, props, options)
end

function Progression:abandon(reason, props, options)
	if props == nil and options == nil and type(reason) == "table" then
		props = reason
		reason = nil
	end
	return settle_progression(self, "abandoned", nil, reason, props, options)
end

function Progression:finish(score, props, options)
	if props == nil and options == nil and type(score) == "table" then
		props = score
		score = nil
	end
	return settle_progression(self, "ended", score, nil, props, options)
end

-- Dynamic alias for callers dispatching the canonical "end" verb by string key
-- (`end` is a reserved keyword in Lua syntax; Lua callers use `prog:finish()`).
Progression["end"] = Progression.finish

local function build_progression(bound_target, kind, name, options, resumed, elapsed_ms_initial)
	if not valid_kind(kind) then
		return nil, "invalid_kind"
	end
	if options ~= nil and type(options) ~= "table" then
		return nil, "invalid_options"
	end

	local clean_name = nil
	if name ~= nil then
		if type(name) ~= "string" then
			return nil, "invalid_name"
		end
		clean_name = trim_non_empty(name)
		if not clean_name or code_point_length(clean_name) > MAX_NAME_CHARS then
			return nil, "invalid_name"
		end
	end

	local attempt = options and options.attempt or nil
	if attempt ~= nil and (not is_integer(attempt) or attempt < 1 or attempt > MAX_UNSIGNED_16) then
		return nil, "invalid_attempt"
	end

	local clean_mode = nil
	if options and options.mode ~= nil then
		if type(options.mode) ~= "string" then
			return nil, "invalid_mode"
		end
		clean_mode = trim_non_empty(options.mode)
		if not clean_mode then
			return nil, "invalid_mode"
		end
	end

	local parent_id, parent_err = resolve_progression_id(options and options.parent or nil)
	if parent_err then
		return nil, parent_err
	end

	local prog_id = nil
	if options and options.id ~= nil then
		prog_id = trim_non_empty(options.id)
		if not prog_id or code_point_length(prog_id) > MAX_ID_CHARS then
			return nil, "invalid_id"
		end
	elseif resumed then
		return nil, "invalid_id"
	else
		prog_id = id.uuid()
	end

	if resumed then
		if elapsed_ms_initial == nil then
			elapsed_ms_initial = 0
		elseif not valid_unsigned_32(elapsed_ms_initial) then
			return nil, "invalid_elapsed_ms"
		end
	end

	local out, props_err = copy_props(options and options.props or nil)
	if not out then
		return nil, props_err
	end

	local client = client_for(bound_target)
	local now_ms = clock.unix_ms()
	local obj = setmetatable({
		id = prog_id,
		kind = kind,
		name = clean_name,
		attempt = attempt,
		mode = clean_mode,
		parent_id = parent_id,
		_bound_target = bound_target,
		_observed_client = client,
		_timer = new_timer(client, now_ms, resumed and elapsed_ms_initial or 0),
		_ended = false,
		_explicit_duration_ms = nil,
		_final_duration_ms = nil,
	}, Progression)
	if client then
		lifecycle.observe(client, obj)
	end

	if resumed then
		return obj, nil
	end

	out.progression_id = obj.id
	out.kind = obj.kind
	out.name = obj.name
	out.attempt = obj.attempt
	out.mode = obj.mode
	out.parent_id = obj.parent_id

	local version = progression_schema_version(bound_target)
	local ok, err = track_event(bound_target, "progression_start", out, version)
	if ok then
		return obj, nil
	end
	return obj, err
end

-- Tutorial object methods
local Tutorial = {}
Tutorial.__index = Tutorial

function Tutorial:on_pause(now_ms)
	local client = client_for(self._bound_target)
	now_ms = now_ms or clock.unix_ms()
	pause_timer(self._started_timer, client, now_ms)
	pause_timer(self._step_timer, client, now_ms)
end

function Tutorial:on_resume(now_ms)
	local client = client_for(self._bound_target)
	now_ms = now_ms or clock.unix_ms()
	resume_timer(self._started_timer, client, now_ms)
	resume_timer(self._step_timer, client, now_ms)
end

function Tutorial:on_shift_times(back_ms)
	shift_timer(self._started_timer, back_ms)
	shift_timer(self._step_timer, back_ms)
end

function Tutorial:is_ended()
	return self._ended == true
end

function Tutorial:step(step_id, props, options)
	if self._ended then
		return false, "already_ended"
	end
	local clean_step = trim_non_empty(step_id)
	if not clean_step then
		return record_client_refusal(self._bound_target, "invalid_step_id")
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(self._bound_target, "invalid_options")
	end
	local out, props_err = copy_props(props)
	if not out then
		return record_client_refusal(self._bound_target, props_err)
	end

	local client = client_for(self._bound_target)
	local now_ms = clock.unix_ms()
	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return record_client_refusal(self._bound_target, "invalid_duration_ms")
		end
		duration_ms = options.duration_ms
	else
		duration_ms = read_timer_ms(self._step_timer, client, now_ms)
	end

	local next_order = self._step_order + 1
	self._step_order = next_order
	self._last_step_id = clean_step
	self._step_timer = new_timer(client, now_ms, 0)

	out.tutorial_id = self.id
	out.step_id = clean_step
	out.step_order = next_order
	out.duration_ms = duration_ms

	return track_event(self._bound_target, "tutorial_step_complete", out, 1)
end

local function settle_tutorial(self, event_name, include_last_step, props, options)
	if self._ended then
		return false, "already_ended"
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(self._bound_target, "invalid_options")
	end
	local out, props_err = copy_props(props)
	if not out then
		return record_client_refusal(self._bound_target, props_err)
	end

	local client = client_for(self._bound_target)
	local now_ms = clock.unix_ms()
	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return record_client_refusal(self._bound_target, "invalid_duration_ms")
		end
		duration_ms = options.duration_ms
	else
		duration_ms = read_timer_ms(self._started_timer, client, now_ms)
	end

	out.tutorial_id = self.id
	out.duration_ms = duration_ms
	if include_last_step then
		out.step_id = self._last_step_id
	end

	self._ended = true
	lifecycle.unobserve(self._observed_client, self)

	return track_event(self._bound_target, event_name, out, 1)
end

function Tutorial:complete(props, options)
	return settle_tutorial(self, "tutorial_complete", false, props, options)
end

function Tutorial:skip(props, options)
	return settle_tutorial(self, "tutorial_skip", true, props, options)
end

local function build_tutorial(bound_target, tutorial_id, options)
	local clean_id = trim_non_empty(tutorial_id)
	if not clean_id then
		return nil, "invalid_tutorial_id"
	end
	if options ~= nil and type(options) ~= "table" then
		return nil, "invalid_options"
	end

	local resumed = options and options.resume == true or false
	local initial_order = 0
	local last_step = nil
	local initial_elapsed = 0

	if resumed then
		if options.step_order ~= nil then
			if not is_integer(options.step_order) or options.step_order < 0 or options.step_order > MAX_UNSIGNED_16 then
				return nil, "invalid_step_order"
			end
			initial_order = options.step_order
		end
		local raw_last_step = options.last_step_id
		if raw_last_step == nil then
			raw_last_step = options.last_step
		end
		if raw_last_step ~= nil then
			last_step = trim_non_empty(raw_last_step)
			if not last_step then
				return nil, "invalid_step_id"
			end
		end
		if options.elapsed_ms ~= nil then
			if not valid_unsigned_32(options.elapsed_ms) then
				return nil, "invalid_elapsed_ms"
			end
			initial_elapsed = options.elapsed_ms
		end
	end

	local out, props_err = copy_props(options and options.props or nil)
	if not out then
		return nil, props_err
	end

	local client = client_for(bound_target)
	local now_ms = clock.unix_ms()
	local obj = setmetatable({
		id = clean_id,
		_bound_target = bound_target,
		_observed_client = client,
		_started_timer = new_timer(client, now_ms, initial_elapsed),
		_step_timer = new_timer(client, now_ms, 0),
		_step_order = initial_order,
		_last_step_id = last_step,
		_ended = false,
	}, Tutorial)
	if client then
		lifecycle.observe(client, obj)
	end

	if resumed then
		return obj, nil
	end

	out.tutorial_id = clean_id
	local ok, err = track_event(bound_target, "tutorial_start", out, 1)
	if ok then
		return obj, nil
	end
	return obj, err
end

local function track_resource(bound_target, direction, currency, amount, reason, options)
	local clean_currency = trim_non_empty(currency)
	if not clean_currency then
		return record_client_refusal(bound_target, "invalid_currency")
	end
	if not is_finite_number(amount) or amount <= 0 then
		return record_client_refusal(bound_target, "invalid_amount")
	end
	local clean_reason = trim_non_empty(reason)
	if not clean_reason then
		return record_client_refusal(bound_target, "invalid_reason")
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(bound_target, "invalid_options")
	end

	local item_type = nil
	if options and options.item_type ~= nil then
		if type(options.item_type) ~= "string" then
			return record_client_refusal(bound_target, "invalid_item_type")
		end
		item_type = trim_non_empty(options.item_type)
		if not item_type then
			return record_client_refusal(bound_target, "invalid_item_type")
		end
	end

	local item_id = nil
	if options and options.item_id ~= nil then
		if type(options.item_id) ~= "string" then
			return record_client_refusal(bound_target, "invalid_item_id")
		end
		item_id = trim_non_empty(options.item_id)
		if not item_id then
			return record_client_refusal(bound_target, "invalid_item_id")
		end
	end

	local balance_after = options and options.balance_after or nil
	if balance_after ~= nil and (not is_finite_number(balance_after) or balance_after < 0) then
		return record_client_refusal(bound_target, "invalid_balance_after")
	end

	local progression_id = nil
	if options and options.progression ~= nil then
		local pid, perr = resolve_progression_id(options.progression)
		if perr then
			return record_client_refusal(bound_target, "invalid_progression")
		end
		progression_id = pid
	end

	local out, props_err = copy_props(options and options.props or nil)
	if not out then
		return record_client_refusal(bound_target, props_err)
	end

	out.direction = direction
	out.currency_type = clean_currency
	out.amount = amount
	out.reason = clean_reason
	out.balance_after = balance_after
	out.item_type = item_type
	out.item_id = item_id
	out.progression_id = progression_id

	local version = economy_schema_version(bound_target)
	if version == 2 and progression_id ~= nil
		and (clean_reason == "match_reward" or clean_reason == "tower_upgrade") then
		out.match_id = progression_id
	end
	return track_event(bound_target, "economy_tx", out, version)
end

local function start_impl(bound_target, kind, name, options)
	if options == nil and type(name) == "table" then
		options = name
		name = nil
	end
	return build_progression(bound_target, kind, name, options, false, 0)
end

local function resume_impl(bound_target, prog_id, kind, name, elapsed_ms, options)
	if options == nil and type(elapsed_ms) == "table" then
		options = elapsed_ms
		elapsed_ms = 0
	elseif elapsed_ms == nil and options == nil and type(name) == "table" then
		options = name
		name = nil
		elapsed_ms = 0
	end
	local merged = {}
	if type(options) == "table" then
		for k, v in pairs(options) do
			merged[k] = v
		end
	elseif options ~= nil then
		return nil, "invalid_options"
	end
	merged.id = prog_id
	return build_progression(bound_target, kind, name, merged, true, elapsed_ms)
end

-- Bound gameplay instance for callers using shardpilot.new(config)
local Gameplay = {}
Gameplay.__index = Gameplay

function Gameplay:start(kind, name, options)
	return start_impl(self._bound_target, kind, name, options)
end

function Gameplay:resume(prog_id, kind, name, elapsed_ms, options)
	return resume_impl(self._bound_target, prog_id, kind, name, elapsed_ms, options)
end

function Gameplay:tutorial(tutorial_id, options)
	return build_tutorial(self._bound_target, tutorial_id, options)
end

function Gameplay:earn(currency, amount, reason, options)
	return track_resource(self._bound_target, "source", currency, amount, reason, options)
end

function Gameplay:spend(currency, amount, reason, options)
	return track_resource(self._bound_target, "sink", currency, amount, reason, options)
end

function M.new(client)
	return setmetatable({ _bound_target = client }, Gameplay)
end

-- Module-level singleton calls bound to shardpilot.sdk's default client
function M.start(kind, name, options)
	return start_impl(nil, kind, name, options)
end

function M.resume(prog_id, kind, name, elapsed_ms, options)
	return resume_impl(nil, prog_id, kind, name, elapsed_ms, options)
end

function M.tutorial(tutorial_id, options)
	return build_tutorial(nil, tutorial_id, options)
end

function M.earn(currency, amount, reason, options)
	return track_resource(nil, "source", currency, amount, reason, options)
end

function M.spend(currency, amount, reason, options)
	return track_resource(nil, "sink", currency, amount, reason, options)
end

return M
