-- Internal tutorial / onboarding tracker for the core ShardPilot SDK.
-- Owned by the core client because every app (game or non-game) has onboarding.

local clock = require "shardpilot.clock"
local lifecycle = require "shardpilot.internal.lifecycle"

local M = {}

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

local function copy_props(props)
	if props == nil then
		return {}
	end
	if type(props) ~= "table" then
		return nil, "invalid_props"
	end
	local out = {}
	for k, v in pairs(props) do
		if type(k) == "string" and k:sub(1, 3) == "sp_" then
			return nil, "reserved_prop_prefix"
		end
		out[k] = v
	end
	return out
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

local function record_client_refusal(client, code)
	if client and client._record_refusal then
		return client:_record_refusal(code)
	end
	return false, code
end

local Tutorial = {}
Tutorial.__index = Tutorial

local QUEUE_START_FACT = { activity = true, retryable = true, retained_errors = { queue_full = true } }

local function make_refused(reason)
	return setmetatable({
		id = nil,
		_refused = true,
		_refusal_reason = reason,
		_ended = true,
		_denied = false,
		_pending_late_start = false,
		_pending_queue_start = false,
	}, Tutorial)
end

M.refused = make_refused

function Tutorial:is_refused()
	return self._refused == true
end

function Tutorial:error()
	return self._refusal_reason
end

function Tutorial:get_id()
	return self.id
end

function Tutorial:is_ended()
	return self._ended == true
end

function Tutorial:elapsed_ms()
	if self._refused or not self._started_timer then
		return 0
	end
	if self._ended and self._final_duration_ms ~= nil then
		return self._final_duration_ms
	end
	return read_timer_ms(self._started_timer, self._client, clock.unix_ms())
end

function Tutorial:on_pause(now_ms)
	if self._ended then
		return
	end
	now_ms = now_ms or clock.unix_ms()
	pause_timer(self._started_timer, self._client, now_ms)
	pause_timer(self._step_timer, self._client, now_ms)
end

function Tutorial:on_resume(now_ms)
	if self._ended then
		return
	end
	now_ms = now_ms or clock.unix_ms()
	resume_timer(self._started_timer, self._client, now_ms)
	resume_timer(self._step_timer, self._client, now_ms)
end

function Tutorial:on_shift_times(back_ms)
	if self._ended then
		return
	end
	shift_timer(self._started_timer, back_ms)
	shift_timer(self._step_timer, back_ms)
end

function Tutorial:on_admitted()
	if not self._pending_late_start or self._ended then
		return
	end
	self._pending_late_start = false
	local out = copy_props(self._start_props) or {}
	out.tutorial_id = self.id
	out.late = true
	self._client:track("tutorial_start", out)
end

function Tutorial:_flush_pending_queue_start(allow_closing)
	if not self._pending_queue_start or self._ended then
		return true
	end
	local client = self._client
	if not client or not client.initialized or (not allow_closing and client.closing) then
		return false, "shutdown"
	end
	if lifecycle.is_queue_full(client) then
		return false, "queue_full"
	end
	local out = copy_props(self._start_props) or {}
	out.tutorial_id = self.id
	out.late = nil
	local ok, err
	if allow_closing then
		ok, err = client:enqueue_event("tutorial_start", out, nil, QUEUE_START_FACT, false)
	else
		ok, err = client:track("tutorial_start", out)
	end
	if ok then
		self._pending_queue_start = false
		return true
	end
	if err ~= "queue_full" then
		self._pending_queue_start = false
	end
	return false, err
end

function Tutorial:on_tick()
	if not self._pending_queue_start or self._ended then
		return
	end
	self:_flush_pending_queue_start(false)
end

function Tutorial:on_flush_resources()
	if not self._pending_queue_start or self._ended then
		return
	end
	self:_flush_pending_queue_start(true)
end

function Tutorial:on_before_shutdown()
	if not self._pending_queue_start or self._ended then
		return
	end
	self:_flush_pending_queue_start(true)
end

function Tutorial:has_owed_work()
	return self._pending_queue_start == true and not self._ended
end

function Tutorial:on_denied()
	self._pending_late_start = false
	self._pending_queue_start = false
	self._ended = true
	self._denied = true
	lifecycle.unobserve(self._client, self)
end

function Tutorial:step(step_name, index, props, options)
	if self._refused then
		return false, self._refusal_reason
	end
	if self._denied then
		return false, "consent_denied"
	end
	if self._ended then
		return false, "already_ended"
	end
	local clean_step = trim_non_empty(step_name)
	if not clean_step then
		return record_client_refusal(self._client, "invalid_step_id")
	end
	if not is_integer(index) or index < 1 or index > MAX_UNSIGNED_16 then
		return record_client_refusal(self._client, "invalid_step_index")
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(self._client, "invalid_options")
	end
	local out, props_err = copy_props(props)
	if not out then
		return record_client_refusal(self._client, props_err)
	end

	if self._pending_queue_start then
		local qok, qerr = self:_flush_pending_queue_start(false)
		if not qok and qerr == "queue_full" then
			return false, "queue_full"
		end
	end

	local now_ms = clock.unix_ms()
	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return record_client_refusal(self._client, "invalid_duration_ms")
		end
		duration_ms = options.duration_ms
	else
		duration_ms = read_timer_ms(self._step_timer, self._client, now_ms)
	end

	out.tutorial_id = self.id
	out.step_id = clean_step
	out.step_order = index
	out.duration_ms = duration_ms

	local ok, err = self._client:track("tutorial_step_complete", out)
	if not ok and err == "queue_full" then
		return false, "queue_full"
	end

	self._last_step_id = clean_step
	self._step_timer = new_timer(self._client, now_ms, 0)

	if not ok and err == "consent_unknown" then
		return false, "consent_pending"
	end
	return ok, err
end

local function settle_tutorial(self, event_name, include_last_step, props, options)
	if self._refused then
		return false, self._refusal_reason
	end
	if self._denied then
		return false, "consent_denied"
	end
	if self._ended then
		return false, "already_ended"
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(self._client, "invalid_options")
	end
	local out, props_err = copy_props(props)
	if not out then
		return record_client_refusal(self._client, props_err)
	end

	if self._pending_queue_start then
		local qok, qerr = self:_flush_pending_queue_start(false)
		if not qok and qerr == "queue_full" then
			return false, "queue_full"
		end
	end

	local now_ms = clock.unix_ms()
	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return record_client_refusal(self._client, "invalid_duration_ms")
		end
		duration_ms = options.duration_ms
	elseif not self._resumed then
		duration_ms = read_timer_ms(self._started_timer, self._client, now_ms)
	end

	out.tutorial_id = self.id
	out.duration_ms = duration_ms
	if include_last_step then
		out.step_id = self._last_step_id
	else
		out.step_id = nil
	end

	local ok, err = self._client:track(event_name, out)
	if not ok and err == "queue_full" then
		return false, "queue_full"
	end

	self._pending_late_start = false
	self._pending_queue_start = false
	self._ended = true
	self._final_duration_ms = duration_ms
	lifecycle.unobserve(self._client, self)

	if not ok and err == "consent_unknown" then
		return false, "consent_pending"
	end
	return ok, err
end

function Tutorial:complete(props, options)
	return settle_tutorial(self, "tutorial_complete", false, props, options)
end

function Tutorial:skip(props, options)
	return settle_tutorial(self, "tutorial_skip", true, props, options)
end

function M.start(client, tutorial_id, options)
	if not client or not client.initialized or client.closing then
		if client and client._record_refusal then
			client:_record_refusal("shutdown")
		end
		return make_refused("shutdown"), "shutdown"
	end
	if not client:_require_client_source() then
		client:_record_refusal("source_not_client")
		return make_refused("source_not_client"), "source_not_client"
	end
	local clean_id = trim_non_empty(tutorial_id)
	if not clean_id then
		client:_record_refusal("invalid_tutorial_id")
		return make_refused("invalid_tutorial_id"), "invalid_tutorial_id"
	end
	if options ~= nil and type(options) ~= "table" then
		client:_record_refusal("invalid_options")
		return make_refused("invalid_options"), "invalid_options"
	end

	local resumed = (options and options.resumed == true) or false
	local last_step = nil
	local initial_elapsed = 0
	if options then
		local raw_last = options.last_step_id
		if raw_last == nil then
			raw_last = options.last_step
		end
		if raw_last ~= nil then
			last_step = trim_non_empty(raw_last)
			if not last_step then
				client:_record_refusal("invalid_step_id")
				return make_refused("invalid_step_id"), "invalid_step_id"
			end
		end
		local raw_elapsed = options.elapsed_ms
		if raw_elapsed == nil then
			raw_elapsed = options.elapsed
		end
		if raw_elapsed ~= nil then
			if not valid_unsigned_32(raw_elapsed) then
				client:_record_refusal("invalid_elapsed_ms")
				return make_refused("invalid_elapsed_ms"), "invalid_elapsed_ms"
			end
			initial_elapsed = raw_elapsed
		end
	end

	local start_props, props_err = copy_props(options and options.props or nil)
	if not start_props then
		client:_record_refusal(props_err)
		return make_refused(props_err), props_err
	end
	local out = copy_props(start_props)

	local now_ms = clock.unix_ms()
	if not lifecycle.is_admitted(client) then
		local is_denied = lifecycle.is_denied(client)
		local consent_err = is_denied and "consent_denied" or "consent_pending"
		client:_record_refusal(consent_err)
		local obj = setmetatable({
			id = clean_id,
			_client = client,
			_started_timer = new_timer(client, now_ms, initial_elapsed),
			_step_timer = new_timer(client, now_ms, 0),
			_start_props = start_props,
			_pending_late_start = (not is_denied) and (not resumed),
			_resumed = resumed,
			_last_step_id = last_step,
			_refused = false,
			_refusal_reason = nil,
			_denied = is_denied,
			_ended = is_denied,
			_final_duration_ms = nil,
		}, Tutorial)
		if not is_denied then
			lifecycle.observe(client, obj)
		end
		return obj, consent_err
	end

	local obj = setmetatable({
		id = clean_id,
		_client = client,
		_started_timer = new_timer(client, now_ms, initial_elapsed),
		_step_timer = new_timer(client, now_ms, 0),
		_start_props = start_props,
		_pending_late_start = false,
		_pending_queue_start = false,
		_resumed = resumed,
		_last_step_id = last_step,
		_refused = false,
		_refusal_reason = nil,
		_denied = false,
		_ended = false,
		_final_duration_ms = nil,
	}, Tutorial)
	lifecycle.observe(client, obj)

	if resumed then
		return obj, nil
	end

	out.tutorial_id = clean_id
	out.late = nil
	local ok, err = client:track("tutorial_start", out)
	if ok then
		return obj, nil
	end
	if err == "queue_full" then
		obj._pending_queue_start = true
		return obj, "queue_full"
	end
	if err == "consent_unknown" then
		return obj, "consent_pending"
	end
	return obj, err
end

return M
