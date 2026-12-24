-- Optional gameplay telemetry module for ShardPilot Defold SDK.
-- Provides progression tracking and resource accounting over the core analytics
-- client without coupling the core SDK to game concepts.

local clock = require "shardpilot.clock"
local id = require "shardpilot.id"
local lifecycle = require "shardpilot.internal.lifecycle"
local utf8 = require "shardpilot.utf8"

local M = {}

local MAX_KIND_BYTES = 40
local MAX_TEXT_CHARS = 128
local MAX_UNSIGNED_32 = 4294967295
local RESOURCE_FLUSH_INTERVAL_MS = 60000
local MAX_RESOURCE_BUCKETS = 64
-- As many signs as JSON needs for any number.
local LONGEST_NUMBER = 1.2345678901234567e-300

local VALID_RESULTS = {
	success = true,
	failure = true,
	draw = true,
	abandoned = true,
	ended = true,
}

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

-- The texts of these calls share one limit: a sum with a longer one would be
-- accepted, and then be too large for the event that carries it.
local function short_text(value)
	local text = trim_non_empty(value)
	if text and code_point_length(text) <= MAX_TEXT_CHARS then
		return text
	end
	return nil
end

local function valid_kind(value)
	if type(value) ~= "string" then
		return false
	end
	if #value < 1 or #value > MAX_KIND_BYTES then
		return false
	end
	return value:match("^[a-z_]+$") ~= nil
end

local NIL_UUID = "00000000-0000-0000-0000-000000000000"

local function valid_uuid(value)
	if type(value) ~= "string" then
		return false
	end
	if value == NIL_UUID then
		return false
	end
	return value:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local function copy_props(props)
	if props == nil then
		return {}, false
	end
	if type(props) ~= "table" then
		return nil, "invalid_props"
	end
	local out = {}
	local has_any = false
	for k, v in pairs(props) do
		if type(k) == "string" and k:sub(1, 3) == "sp_" then
			return nil, "reserved_prop_prefix"
		end
		out[k] = v
		has_any = true
	end
	return out, has_any
end

local function resolve_progression_id(value, err_code)
	if value == nil then
		return nil
	end
	if type(value) == "table" then
		if value._refused then
			return nil, err_code
		end
		if value._client and lifecycle.was_denied(value._client, value) then
			-- An object that a denial emptied is dead by name as well.
			return nil, "consent_denied"
		end
		local pid = trim_non_empty(value.id)
		if pid and valid_uuid(pid) then
			return pid
		end
		return nil, err_code
	end
	local pid = trim_non_empty(value)
	if pid and valid_uuid(pid) then
		return pid
	end
	return nil, err_code
end

local function client_for(bound_target)
	return lifecycle.resolve(bound_target)
end

-- An event that names a progression follows its start. True while that waits.
local function start_waits(client, named)
	return type(named) == "table" and named._client == client and lifecycle.start_waits(client, named)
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

local function track_event(client, event_name, props, schema_version)
	if not client or not client.initialized or client.closing then
		return false, "shutdown"
	end
	local opts = nil
	if schema_version and schema_version ~= 1 then
		opts = { schema_version = schema_version }
	end
	return lifecycle.track(client, event_name, props, opts)
end

local function progression_schema_version(client)
	if lifecycle.source(client) == "backend" then
		return 2
	end
	return 1
end

local function economy_schema_version(client)
	if lifecycle.source(client) == "backend" then
		return 2
	end
	return 3
end

local function record_client_refusal(client, code)
	if client and client._record_refusal then
		return client:_record_refusal(code)
	end
	return false, code
end

-- Per-client gameplay state (stored directly on the client so Lua 5.1 weak-key
-- tables never retain unreachable clients through value->key reference cycles).
local next_start_seq = 0

local ClientState = {}
ClientState.__index = ClientState

local function get_state(client)
	if not client then
		return nil
	end
	local state = client._gameplay_state
	if not state then
		state = setmetatable({
			client = client,
			open_list = {},
			open_by_id = {},
			active_by_key = {},
			bucket_queue = {},
		}, ClientState)
		client._gameplay_state = state
		lifecycle.observe(client, state)
	end
	return state
end

function ClientState:register_open(prog)
	self.open_by_id[prog.id] = prog
	self.open_list[#self.open_list + 1] = prog
end

function ClientState:unregister_open(prog)
	if self.open_by_id[prog.id] == prog then
		self.open_by_id[prog.id] = nil
	end
	local list = self.open_list
	for i = #list, 1, -1 do
		if list[i] == prog then
			table.remove(list, i)
			break
		end
	end
end

local ECONOMY_V3_OPTIONS = { schema_version = 3 }

-- What was taken under a declaration goes out under the same one, or once the
-- player granted.
local function may_send(client, bucket)
	return client.consent_state == "granted" or lifecycle.is_current(client, bucket.fact.origin)
end

local function bucket_props(bucket)
	return {
		direction = bucket.direction,
		currency_type = bucket.currency_type,
		amount = bucket.amount,
		count = bucket.count > 1 and bucket.count or nil,
		reason = bucket.reason,
		balance_after = bucket.balance_after,
		item_type = bucket.item_type,
		item_id = bucket.item_id,
		progression_id = bucket.progression_id,
	}
end

-- Whether the event of a sum fits whatever the sum grows to.
local function sum_fits(client, bucket)
	local longest = bucket_props(bucket)
	longest.amount, longest.count, longest.balance_after = LONGEST_NUMBER, MAX_UNSIGNED_32, LONGEST_NUMBER
	return not lifecycle.too_large(client, "economy_tx", longest, ECONOMY_V3_OPTIONS)
end

-- Sends a sum as it was taken: for the player of its calls, whoever plays now.
function ClientState:emit_bucket(bucket, spare)
	local client = self.client
	if not may_send(client, bucket) then
		return false, "consent_changed"
	end
	if not client.initialized then
		return false, "shutdown"
	end
	if lifecycle.is_queue_full(client, bucket.fact, spare) then
		return false, "queue_full"
	end
	local named = bucket.progression_id and self.open_by_id[bucket.progression_id]
	if named and lifecycle.start_waits(client, named) then
		return false, "queue_full"
	end
	return client:enqueue_event("economy_tx", bucket_props(bucket), nil, bucket.fact, false, ECONOMY_V3_OPTIONS)
end

-- A closed sum takes no more calls and goes out as soon as there is room.
function ClientState:close_bucket(bucket)
	bucket.due = true
	if self.active_by_key[bucket.key] == bucket then
		self.active_by_key[bucket.key] = nil
	end
end

function ClientState:remove_bucket_at(index)
	local bucket = self.bucket_queue[index]
	if bucket and self.active_by_key[bucket.key] == bucket then
		self.active_by_key[bucket.key] = nil
	end
	table.remove(self.bucket_queue, index)
end

function ClientState:remove_bucket(target)
	local q = self.bucket_queue
	for i = 1, #q do
		if q[i] == target then
			self:remove_bucket_at(i)
			break
		end
	end
end

function ClientState:flush_due_buckets(now_ms, spare)
	local q = self.bucket_queue
	if #q == 0 then
		return
	end
	local i = 1
	while i <= #q do
		local bucket = q[i]
		if bucket and (bucket.due or (now_ms - bucket.opened_at_ms) >= RESOURCE_FLUSH_INTERVAL_MS) then
			local ok, err = self:emit_bucket(bucket, spare)
			if not ok and err == "queue_full" then
				bucket.due = true
				return
			end
			-- That can have ended an old session, which sends sums of its own.
			self:remove_bucket(bucket)
			i = 1
		else
			i = i + 1
		end
	end
end

-- Sends the sums of one progression or of one session, or all of them, oldest
-- first. Once the queue is full the rest of them stay and are due.
function ClientState:flush_buckets(prog_id, session, spare)
	local q = self.bucket_queue
	local full = false
	local i = 1
	while i <= #q do
		local bucket = q[i]
		if (prog_id == nil or bucket.progression_id == prog_id)
			and (session == nil or bucket.fact.session_table == session) then
			if not full then
				local ok, err = self:emit_bucket(bucket, spare)
				full = not ok and err == "queue_full"
			end
			if full then
				bucket.due = true
				i = i + 1
			else
				self:remove_bucket(bucket)
				i = 1
			end
		else
			i = i + 1
		end
	end
end

function ClientState:clear_buckets()
	local q = self.bucket_queue
	for i = #q, 1, -1 do
		local bucket = q[i]
		if bucket then
			self.active_by_key[bucket.key] = nil
		end
		q[i] = nil
	end
end

function ClientState:on_pause(now_ms)
	now_ms = now_ms or clock.unix_ms()
	self:flush_buckets()
	local list = self.open_list
	for i = 1, #list do
		pause_timer(list[i]._timer, self.client, now_ms)
	end
end

function ClientState:on_resume(now_ms)
	now_ms = now_ms or clock.unix_ms()
	local list = self.open_list
	for i = 1, #list do
		resume_timer(list[i]._timer, self.client, now_ms)
	end
end

function ClientState:on_shift_times(back_ms)
	local list = self.open_list
	for i = 1, #list do
		shift_timer(list[i]._timer, back_ms)
	end
	local q = self.bucket_queue
	for i = 1, #q do
		local bucket = q[i]
		if bucket then
			bucket.opened_at_ms = bucket.opened_at_ms - back_ms
		end
	end
end

function ClientState:on_admitted()
	local list = self.open_list
	for i = 1, #list do
		list[i]:_emit_late_start()
	end
end

function ClientState:on_denied()
	self:clear_buckets()
	local list = self.open_list
	for i = #list, 1, -1 do
		local prog = list[i]
		prog._pending_late_start = false
		prog._ended = true
		prog._denied = true
		self.open_by_id[prog.id] = nil
		list[i] = nil
	end
end

-- Another player or another admission: the sums that wait go out as they were
-- taken, or not at all, and the next calls open sums of their own.
function ClientState:on_origin_changed()
	local q = self.bucket_queue
	for i = #q, 1, -1 do
		local bucket = q[i]
		if not may_send(self.client, bucket) then
			self:remove_bucket_at(i)
		elseif not lifecycle.is_current(self.client, bucket.fact.origin) then
			self:close_bucket(bucket)
		end
	end
end

function ClientState:on_flush_resources()
	self:flush_buckets()
end

-- Sums on their way to the disk are closed: what is sent later is what stands there.
function ClientState:on_store(envelopes)
	for i = 1, #self.bucket_queue do
		local bucket = self.bucket_queue[i]
		self:close_bucket(bucket)
		envelopes[#envelopes + 1] = self.client:waiting_envelope("economy_tx", bucket_props(bucket), bucket.fact, ECONOMY_V3_OPTIONS)
	end
end

function ClientState:on_session_opened(session)
	for i = 1, #self.bucket_queue do
		lifecycle.belong_to(self.bucket_queue[i].fact, session)
	end
end

function ClientState:on_session_ending(session, spare)
	self:flush_buckets(nil, session, spare)
end

function ClientState:has_owed_work()
	return #self.bucket_queue > 0
end

function ClientState:on_tick(now_ms)
	if #self.bucket_queue == 0 then
		return
	end
	self:flush_due_buckets(now_ms or clock.unix_ms(), lifecycle.shared_places(self.client))
end

function ClientState:on_before_shutdown()
	self.open_list, self.open_by_id = {}, {}
end

-- Progression object methods
local Progression = {}
Progression.__index = Progression

local function make_refused_progression(reason)
	return setmetatable({
		id = nil,
		kind = nil,
		name = nil,
		index = nil,
		attempt = nil,
		mode = nil,
		parent_id = nil,
		_refused = true,
		_refusal_reason = reason,
		_ended = true,
		_denied = false,
		_continues = 0,
		_pending_late_start = false,
		_late = false,
	}, Progression)
end

function Progression:is_refused()
	return self._refused == true
end

function Progression:error()
	return self._refusal_reason
end

function Progression:get_id()
	return self.id
end

function Progression:is_ended()
	return self._ended == true
end

function Progression:continues()
	return self._continues or 0
end

function Progression:elapsed_ms()
	if self._refused or not self._timer then
		return 0
	end
	if self._ended and self._final_duration_ms ~= nil then
		return self._final_duration_ms
	end
	return read_timer_ms(self._timer, self._client, clock.unix_ms())
end

function Progression:set_duration_ms(ms)
	if self._refused then
		return false, self._refusal_reason
	end
	if lifecycle.was_denied(self._client, self) then
		return false, "consent_denied"
	end
	if not valid_unsigned_32(ms) then
		return record_client_refusal(self._client, "invalid_duration_ms")
	end
	self._explicit_duration_ms = ms
	return true
end

-- The typed fields that a start and its end share. They win over own props.
function Progression:_typed(out)
	out.progression_id = self.id
	out.kind = self.kind
	out.name = self.name
	out.index = self.index
	out.attempt = self.attempt
	out.mode = self.mode
	out.parent_id = self.parent_id
	out.late = self._late or nil
	return out
end

function Progression:_start_event()
	local version = progression_schema_version(self._client)
	return "progression_start", self:_typed(copy_props(self._start_props)),
		version ~= 1 and { schema_version = version } or nil
end

function Progression:_emit_late_start()
	if not self._pending_late_start or self._ended then
		return
	end
	self._pending_late_start = false
	lifecycle.wait_for_room(self._client, self, self:_start_event())
end

function Progression:reopen()
	if self._refused then
		return false, self._refusal_reason
	end
	local client = self._client
	if not client or not client.initialized or client.closing then
		return record_client_refusal(client, "shutdown")
	end
	if lifecycle.was_denied(client, self) then
		return record_client_refusal(client, "consent_denied")
	end
	if not self._ended then
		return record_client_refusal(client, "not_ended")
	end
	local prev_ms = self._final_duration_ms or 0
	self._continues = (self._continues or 0) + 1
	self._ended = false
	self._final_duration_ms = nil
	self._explicit_duration_ms = nil
	self._timer = new_timer(client, clock.unix_ms(), prev_ms)
	if self._state then
		self._state:register_open(self)
	end
	return true
end

function Progression:finish(result, options)
	if self._refused then
		return false, self._refusal_reason
	end
	if lifecycle.was_denied(self._client, self) then
		return false, "consent_denied"
	end
	if self._ended then
		return record_client_refusal(self._client, "already_ended")
	end
	if type(result) ~= "string" or not VALID_RESULTS[result] then
		return record_client_refusal(self._client, "invalid_result")
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(self._client, "invalid_options")
	end

	local score = options and options.score or nil
	if score ~= nil and not is_finite_number(score) then
		return record_client_refusal(self._client, "invalid_score")
	end
	local clean_reason = nil
	if options and options.reason ~= nil then
		clean_reason = short_text(options.reason)
		if not clean_reason then
			return record_client_refusal(self._client, "invalid_reason")
		end
	end
	local out, props_err = copy_props(options and options.props or nil)
	if not out then
		return record_client_refusal(self._client, props_err)
	end

	local duration_ms = nil
	if options and options.duration_ms ~= nil then
		if not valid_unsigned_32(options.duration_ms) then
			return record_client_refusal(self._client, "invalid_duration_ms")
		end
		duration_ms = options.duration_ms
	elseif self._explicit_duration_ms ~= nil then
		duration_ms = self._explicit_duration_ms
	else
		duration_ms = read_timer_ms(self._timer, self._client, clock.unix_ms())
	end

	local blocked = lifecycle.blocked_by(self._client, self)
	if blocked then
		return record_client_refusal(self._client, blocked)
	end
	self._state:flush_buckets(self.id)

	self:_typed(out)
	out.result = result
	out.duration_ms = duration_ms
	out.score = score
	out.reason = clean_reason
	out.continues = self._continues > 0 and self._continues or nil

	local version = progression_schema_version(self._client)
	local ok, err = track_event(self._client, "progression_end", out, version)
	if not ok and err ~= "consent_unknown" then
		-- A refusal changes nothing: the progression stays open, its clock runs on.
		return false, err
	end

	self._state:unregister_open(self)
	self._ended = true
	self._final_duration_ms = duration_ms
	if not ok then
		return false, "consent_pending"
	end
	return true
end

local function build_progression(bound_target, kind, name, options, restored, prog_id_override)
	local client = client_for(bound_target)
	if not client or not client.initialized or client.closing then
		local code = client and "shutdown" or "client_not_initialized"
		record_client_refusal(client, code)
		return make_refused_progression(code), code
	end

	if options == nil and type(name) == "table" then
		options = name
		name = nil
	end
	if options ~= nil and type(options) ~= "table" then
		record_client_refusal(client, "invalid_options")
		return make_refused_progression("invalid_options"), "invalid_options"
	end

	if not valid_kind(kind) then
		record_client_refusal(client, "invalid_kind")
		return make_refused_progression("invalid_kind"), "invalid_kind"
	end

	local state = get_state(client)
	local prog_id = nil
	if restored then
		prog_id = trim_non_empty(prog_id_override)
		if not prog_id or not valid_uuid(prog_id) then
			record_client_refusal(client, "invalid_uuid")
			return make_refused_progression("invalid_uuid"), "invalid_uuid"
		end
		local existing = state.open_by_id[prog_id]
		if existing then
			return existing, nil
		end
	elseif options and options.uuid ~= nil then
		prog_id = trim_non_empty(options.uuid)
		if not prog_id or not valid_uuid(prog_id) then
			record_client_refusal(client, "invalid_uuid")
			return make_refused_progression("invalid_uuid"), "invalid_uuid"
		end
	else
		prog_id = id.uuid()
	end

	local clean_name = nil
	if name ~= nil then
		clean_name = short_text(name)
		if not clean_name then
			record_client_refusal(client, "invalid_name")
			return make_refused_progression("invalid_name"), "invalid_name"
		end
	end

	local index_val = nil
	if options and options.index ~= nil then
		if not valid_unsigned_32(options.index) then
			record_client_refusal(client, "invalid_index")
			return make_refused_progression("invalid_index"), "invalid_index"
		end
		index_val = options.index
	end

	local attempt = nil
	if options and options.attempt ~= nil then
		if not is_integer(options.attempt) or options.attempt < 1 or options.attempt > MAX_UNSIGNED_32 then
			record_client_refusal(client, "invalid_attempt")
			return make_refused_progression("invalid_attempt"), "invalid_attempt"
		end
		attempt = options.attempt
	end

	local clean_mode = nil
	if options and options.mode ~= nil then
		clean_mode = short_text(options.mode)
		if not clean_mode then
			record_client_refusal(client, "invalid_mode")
			return make_refused_progression("invalid_mode"), "invalid_mode"
		end
	end

	local parent_id, parent_err = resolve_progression_id(options and options.parent or nil, "invalid_parent_id")
	if parent_err then
		record_client_refusal(client, parent_err)
		return make_refused_progression(parent_err), parent_err
	end

	local initial_elapsed_ms = 0
	if restored and options then
		local raw_elapsed = options.elapsed_ms
		if raw_elapsed == nil then
			raw_elapsed = options.elapsed
		end
		if raw_elapsed ~= nil then
			if not valid_unsigned_32(raw_elapsed) then
				record_client_refusal(client, "invalid_elapsed_ms")
				return make_refused_progression("invalid_elapsed_ms"), "invalid_elapsed_ms"
			end
			initial_elapsed_ms = raw_elapsed
		end
	end

	local start_props, props_err = copy_props(options and options.props or nil)
	if start_props then
		start_props, props_err = client:_snapshot_props(start_props)
	end
	if not start_props then
		record_client_refusal(client, props_err)
		return make_refused_progression(props_err), props_err
	end

	local now_ms = clock.unix_ms()
	next_start_seq = next_start_seq + 1
	local start_seq = next_start_seq
	local obj = setmetatable({
		id = prog_id,
		kind = kind,
		name = clean_name,
		index = index_val,
		attempt = attempt,
		mode = clean_mode,
		parent_id = parent_id,
		_client = client,
		_state = state,
		_denials = lifecycle.denials(client),
		_start_seq = start_seq,
		_timer = new_timer(client, now_ms, initial_elapsed_ms),
		_start_props = start_props,
		_pending_late_start = false,
		_late = false,
		_continues = 0,
		_refused = false,
		_refusal_reason = nil,
		_denied = false,
		_ended = false,
		_explicit_duration_ms = nil,
		_final_duration_ms = nil,
	}, Progression)

	if lifecycle.is_denied(client) then
		record_client_refusal(client, "consent_denied")
		obj._denied = true
		obj._ended = true
		return obj, "consent_denied"
	end

	state:register_open(obj)

	if restored then
		if not lifecycle.is_admitted(client) then
			record_client_refusal(client, "consent_pending")
			return obj, "consent_pending"
		end
		return obj, nil
	end

	start_waits(client, options and options.parent)
	local ok, err = lifecycle.send_start(client, obj, obj:_start_event())
	if ok or obj._start_waits then
		return obj, err
	end
	if err == "consent_unknown" then
		obj._late, obj._pending_late_start = true, true
		err = lifecycle.too_large(client, obj:_start_event())
		if not err then
			return obj, "consent_pending"
		end
	end
	state:unregister_open(obj)
	return make_refused_progression(err), err
end

local function current_progression_impl(bound_target, kind, name)
	local client = client_for(bound_target)
	if not client or not client.initialized or client.closing then
		return nil
	end
	if not valid_kind(kind) then
		return nil
	end
	local clean_name = nil
	if name ~= nil then
		clean_name = trim_non_empty(name)
		if not clean_name then
			return nil
		end
	end
	local state = client._gameplay_state
	if not state then
		return nil
	end
	local list = state.open_list
	local newest = nil
	for i = 1, #list do
		local prog = list[i]
		if not prog._ended and prog.kind == kind then
			if clean_name == nil or prog.name == clean_name then
				if newest == nil or prog._start_seq > newest._start_seq then
					newest = prog
				end
			end
		end
	end
	return newest
end

-- One more call in a sum that is open. It renews the session, as an event would.
local function add_call(client, bucket, amount, balance_after)
	client:mark_activity()
	bucket.fact.taken_ms = lifecycle.call_time(client)
	bucket.amount = amount
	bucket.count = bucket.count + 1
	if balance_after ~= nil then
		bucket.balance_after = balance_after
	end
	lifecycle.settle(client)
	return true
end

local function track_resource(bound_target, direction, resource, amount, reason, options)
	local client = client_for(bound_target)
	if not client or not client.initialized or client.closing then
		local code = client and "shutdown" or "client_not_initialized"
		return record_client_refusal(client, code)
	end
	local clean_resource = short_text(resource)
	if not clean_resource then
		return record_client_refusal(client, "invalid_resource")
	end
	if not is_finite_number(amount) or amount <= 0 then
		return record_client_refusal(client, "invalid_amount")
	end
	local clean_reason = short_text(reason)
	if not clean_reason then
		return record_client_refusal(client, "invalid_reason")
	end
	if options ~= nil and type(options) ~= "table" then
		return record_client_refusal(client, "invalid_options")
	end

	local item_type = nil
	if options and options.item_type ~= nil then
		item_type = short_text(options.item_type)
		if not item_type then
			return record_client_refusal(client, "invalid_item_type")
		end
	end
	local item_id = nil
	if options and options.item_id ~= nil then
		item_id = short_text(options.item_id)
		if not item_id then
			return record_client_refusal(client, "invalid_item_id")
		end
	end
	local balance_after = nil
	if options and options.balance_after ~= nil then
		if not is_finite_number(options.balance_after) or options.balance_after < 0 then
			return record_client_refusal(client, "invalid_balance_after")
		end
		balance_after = options.balance_after
	end
	local prog_id, prog_err = resolve_progression_id(options and options.progression or nil, "invalid_progression")
	if prog_err then
		return record_client_refusal(client, prog_err)
	end

	local out, has_own_props_or_err = copy_props(options and options.props or nil)
	if not out then
		return record_client_refusal(client, has_own_props_or_err)
	end
	local has_own_props = has_own_props_or_err

	local version = economy_schema_version(client)

	-- Server resources (economy_tx v2): integer amount >= 1, never aggregated,
	-- match_id required for match_reward/tower_upgrade and forbidden on shop_purchase.
	if version == 2 then
		if not is_integer(amount) or amount < 1 then
			return record_client_refusal(client, "invalid_amount")
		end
		if clean_reason == "match_reward" or clean_reason == "tower_upgrade" then
			if not prog_id then
				return record_client_refusal(client, "invalid_progression")
			end
		end
	end

	-- Game client aggregates calls without own props; calls with own props go alone.
	-- Server clients emit economy_tx v2 directly.
	if version == 3 and not has_own_props then
		if not lifecycle.is_admitted(client) then
			local consent_err = lifecycle.is_denied(client) and "consent_denied" or "consent_pending"
			return record_client_refusal(client, consent_err)
		end
		local state = get_state(client)
		local now_ms = clock.unix_ms()
		local key = direction
			.. "\0" .. clean_resource
			.. "\0" .. clean_reason
			.. "\0" .. (item_type or "")
			.. "\0" .. (item_id or "")
			.. "\0" .. (prog_id or "")
		local bucket = state.active_by_key[key]
		if bucket and bucket.fact.session_table ~= lifecycle.current_session(client) then
			-- Its session is over: this call opens a sum of the next one.
			state:close_bucket(bucket)
			bucket = nil
		end
		if bucket then
			local expired = bucket.due or (now_ms - bucket.opened_at_ms) >= RESOURCE_FLUSH_INTERVAL_MS
			local next_sum = bucket.amount + amount
			local overflow = not is_finite_number(next_sum)
			if overflow then
				local ok, err = state:emit_bucket(bucket)
				if not ok and err == "queue_full" then
					-- Two sums of one key that together pass 1e308 stay two separate buckets,
					-- subject to the 64-bucket cap.
					if #state.bucket_queue >= MAX_RESOURCE_BUCKETS then
						return record_client_refusal(client, "queue_full")
					end
					state:close_bucket(bucket)
				else
					state:remove_bucket(bucket)
				end
				bucket = nil
			elseif expired then
				local ok, err = state:emit_bucket(bucket)
				if not ok and err == "queue_full" then
					bucket.due = true
					return add_call(client, bucket, next_sum, balance_after)
				end
				state:remove_bucket(bucket)
				bucket = nil
			else
				return add_call(client, bucket, next_sum, balance_after)
			end
		end
		if #state.bucket_queue >= MAX_RESOURCE_BUCKETS then
			state:flush_due_buckets(now_ms)
			if #state.bucket_queue >= MAX_RESOURCE_BUCKETS then
				return record_client_refusal(client, "queue_full")
			end
		end
		local new_bucket = {
			key = key,
			direction = direction,
			currency_type = clean_resource,
			amount = amount,
			count = 1,
			reason = clean_reason,
			balance_after = balance_after,
			item_type = item_type,
			item_id = item_id,
			progression_id = prog_id,
			opened_at_ms = now_ms,
		}
		if sum_fits(client, new_bucket) then
			lifecycle.open_session(client)
			new_bucket.fact = lifecycle.pin(client, lifecycle.delayed_fact(client))
			state.active_by_key[key] = new_bucket
			state.bucket_queue[#state.bucket_queue + 1] = new_bucket
			lifecycle.settle(client)
			return true
		end
		-- Its event could grow too large, so the call gets an event and an answer of its own.
	end

	out.direction = direction
	out.currency_type = clean_resource
	out.amount = amount
	out.count = nil
	out.reason = clean_reason
	out.balance_after = balance_after
	out.item_type = item_type
	out.item_id = item_id
	out.progression_id = prog_id
	if version == 2 then
		if clean_reason == "match_reward" or clean_reason == "tower_upgrade" then
			out.match_id = prog_id
		else
			out.match_id = nil
		end
	end

	if start_waits(client, options and options.progression) then
		return record_client_refusal(client, "queue_full")
	end
	local ok, err = track_event(client, "economy_tx", out, version)
	if not ok and err == "consent_unknown" then
		return false, "consent_pending"
	end
	return ok, err
end

-- Module-level singleton functions (operate on the default sdk.init client)
function M.start_progression(kind, name, options)
	return build_progression(nil, kind, name, options, false, nil)
end

function M.current_progression(kind, name)
	return current_progression_impl(nil, kind, name)
end

function M.restore_progression(prog_id, kind, name, options)
	return build_progression(nil, kind, name, options, true, prog_id)
end

function M.earn(resource, amount, reason, options)
	return track_resource(nil, "source", resource, amount, reason, options)
end

function M.spend(resource, amount, reason, options)
	return track_resource(nil, "sink", resource, amount, reason, options)
end

-- Client-bound gameplay facade for explicit multi-instance usage
local Gameplay = {}
Gameplay.__index = Gameplay

function Gameplay:start_progression(kind, name, options)
	return build_progression(self._client, kind, name, options, false, nil)
end

function Gameplay:current_progression(kind, name)
	return current_progression_impl(self._client, kind, name)
end

function Gameplay:restore_progression(prog_id, kind, name, options)
	return build_progression(self._client, kind, name, options, true, prog_id)
end

function Gameplay:earn(resource, amount, reason, options)
	return track_resource(self._client, "source", resource, amount, reason, options)
end

function Gameplay:spend(resource, amount, reason, options)
	return track_resource(self._client, "sink", resource, amount, reason, options)
end

function M.new(client)
	if type(client) ~= "table" then
		return nil, "invalid_client"
	end
	return setmetatable({ _client = client }, Gameplay)
end

return M
