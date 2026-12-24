-- Internal bridge between a client and the SDK modules that watch it. Pause,
-- resume, clock-shift, consent and periodic tick hooks are event-driven with
-- zero per-frame allocations when idle.
--
-- The client owns its observers and the starts that wait for room, so what it
-- owes does not depend on the game keeping an object. Nothing global holds the
-- client: an abandoned one is collected together with them.

local clock = require "shardpilot.clock"
local envelope = require "shardpilot.envelope"

local M = {}

-- As many starts wait as the queue holds events, and at least this many.
local MIN_WAITING_STARTS = 1000
-- How long what was begun before the consent answer waits for a session after it.
local LATE_START_WAIT_SECONDS = 60
local LONGEST_ID = "00000000-0000-0000-0000-000000000000"

local clients_by_facade = setmetatable({}, { __mode = "kv" })
local default_client = nil
local next_observer_seq = 0

function M.bind(public_facade, client)
	if public_facade and client then
		clients_by_facade[public_facade] = client
	end
end

function M.set_default(client)
	default_client = client
end

function M.resolve(target)
	if target == nil then
		return default_client
	end
	return clients_by_facade[target] or target
end

function M.observe(client, observer)
	if not client or not observer then
		return
	end
	local set = client._observers
	if not set then
		set = {}
		client._observers = set
	end
	if not set[observer] then
		next_observer_seq = next_observer_seq + 1
		set[observer] = next_observer_seq
	end
end

function M.unobserve(client, observer)
	local set = client and client._observers
	if set and observer then
		set[observer] = nil
	end
end

-- Calls the hook on every observer that has it, in the order they came.
local function notify(client, hook, argument, second)
	local set = client and client._observers
	if not set then
		return
	end
	local ordered = {}
	for observer, seq in pairs(set) do
		if observer[hook] then
			ordered[#ordered + 1] = { observer = observer, seq = seq }
		end
	end
	table.sort(ordered, function(a, b)
		return a.seq < b.seq
	end)
	for i = 1, #ordered do
		local observer = ordered[i].observer
		observer[hook](observer, argument, second)
	end
end

function M.source(client)
	if client and client.config and client.config.source then
		return client.config.source
	end
	return "client"
end

function M.is_admitted(client)
	if not client or not client.analytics_admitted then
		return false
	end
	return client:analytics_admitted() == true
end

function M.is_denied(client)
	if not client then
		return false
	end
	return client.consent_state == "denied" or client.consent_state == "denied_forced_minor"
end

function M.denials(client)
	return client._denials or 0
end

-- Whether an object was made under a denial or lived through one: it answers
-- consent_denied for good, also after a later yes.
function M.was_denied(client, owner)
	return owner._denied == true or owner._denials ~= M.denials(client) or M.is_denied(client)
end

function M.admission_mark(client)
	if not client then
		return nil
	end
	if client.consent_state == "granted" then
		return "granted"
	end
	if client.non_objection_admission and client.non_objection_admission.mark then
		return client.non_objection_admission.mark
	end
	return nil
end

-- Whether the queue has no room for the event with this fact, when `spare`
-- places are to stay free. The first event after a session ended opens the next
-- one, whose own start needs a place as well, unless it belongs to the old one.
function M.is_queue_full(client, fact, spare)
	local q = client and client.queue
	if q == nil then
		return false
	end
	local opens = client.session == nil and client.ended_session ~= nil
		and M.source(client) ~= "backend" and not (fact and fact.session_table)
	return #q.items + (opens and 2 or 1) + (spare or 0) > q.limit
end

-- In a frame, what waits leaves a tenth of the queue to new calls: taking every
-- place that frees up, it would keep the end of another round out.
function M.shared_places(client)
	return math.floor(client.queue.limit / 10)
end

-- The fact of an event that may go out later than it was taken: a full queue
-- only delays it, and it keeps the admission and the player of its own moment.
local ONLY_DELAYED_BY = { queue_full = true }

-- The session that a call belongs to, or nil when that is the next one. In the
-- background it is the one that the pause found open, however long that lasts.
function M.current_session(client)
	local over = client:session_deadline()
	if over and not (client.backgrounded and over > client._paused_ms) then
		return nil
	end
	return client.session
end

-- When a call was made. A pause that lasts too long has ended its session at the
-- deadline, so what still comes in for that session carries no later time.
function M.call_time(client)
	local now, over = clock.unix_ms(), client:session_deadline()
	return over and M.current_session(client) and math.min(now, over) or now
end

-- Activity whose event goes out later opens or renews the session like an event.
function M.open_session(client)
	if client.backgrounded and M.current_session(client) then
		client:mark_activity()
	else
		client:open_session_for_activity({ retryable = true, retained_errors = ONLY_DELAYED_BY })
	end
end

-- Gives a delayed event the time and the session of this moment. It goes out in
-- that session: without renewing it, and without opening another one when it is
-- over by then. An event that found none belongs to the next one that opens, and
-- opens it itself if nothing else does.
function M.pin(client, fact)
	fact.taken_ms = M.call_time(client)
	M.belong_to(fact, M.current_session(client))
	return fact
end

function M.belong_to(fact, session)
	if fact.session_table == nil then
		fact.session_table, fact.activity = session, session == nil
	end
end

function M.delayed_fact(client)
	return {
		activity = true,
		retryable = true,
		retained_errors = ONLY_DELAYED_BY,
		origin = {
			mark = M.admission_mark(client),
			-- The service takes nothing earlier under a declaration.
			from_ms = client.non_objection_admission and client.non_objection_admission.from_ms,
			decision = client.consent_decision_seq,
			user_id = client.user_id,
			anonymous_id = client.anonymous_id,
		},
	}
end

-- Why an event of these modules can never be sent, if it cannot. It is measured at
-- its longest, so that the call gets this answer and not its delivery.
function M.too_large(client, name, props, options)
	return envelope.admission_error(client.config, client, {
		event_id = LONGEST_ID,
		event_name = name,
		event_ts = clock.iso_utc(0),
		schema_version = options and options.schema_version,
		user_id = client.user_id,
		anonymous_id = client.anonymous_id,
		session_id = "session-" .. LONGEST_ID,
		session_sequence = 4294967295,
		props = props,
	})
end

-- The end of every call that was taken. In the background the game may be killed
-- without a word, so what it took leaves and is saved at once.
function M.settle(client)
	if client.backgrounded and not client.closing then
		M.flush_resources(client)
		client:persist()
	end
end

-- Sends an event of a call that made it.
function M.track(client, name, props, options)
	local fact = nil
	if client.backgrounded then
		fact = M.pin(client, M.delayed_fact(client))
	end
	local ok, err = client:enqueue_event(name, props, nil, fact, true, options)
	if ok then
		M.settle(client)
	end
	return ok, err
end

function M.is_current(client, origin)
	return origin.mark == M.admission_mark(client)
		and origin.user_id == client.user_id
		and origin.anonymous_id == client.anonymous_id
end

-- STARTS THAT MET A FULL QUEUE wait on the client, oldest first, and go out as
-- they were called when there is room. The call was answered with a refusal, so
-- none is ever sent as something else: after a change of the player, of the
-- admission or of the consent decision it is dropped, also when the earlier
-- player comes back.
local function drop_stale_starts(client)
	local starts, stored = client._waiting_starts, nil
	for i = starts and #starts or 0, 1, -1 do
		local start = starts[i]
		local origin = start.fact.origin
		if origin.decision ~= client.consent_decision_seq or not M.is_current(client, origin) then
			table.remove(starts, i)
			start.owner._start_waits = false
			client.stats.dropped = client.stats.dropped + 1
			if start.fact.built then
				stored = stored or {}
				stored[#stored + 1] = start.fact.built.event
			end
		end
	end
	if stored then
		client:clear_spooled_batch({ payload = { events = stored } }) -- off the disk too
	end
end

-- Sends one start that waited. False when the queue does not take it yet. It can
-- end an old session on the way, which sends starts of that one from this list.
local function send_waiting_start(client, index)
	local starts = client._waiting_starts
	local start = table.remove(starts, index)
	local ok, err = client:enqueue_event(start.name, start.props, nil, start.fact, false, start.options)
	if not ok and err == "queue_full" then
		table.insert(starts, math.min(index, #starts + 1), start)
		return false
	end
	start.owner._start_waits = false
	return true
end

-- WHAT WAS BEGUN BEFORE THE ANSWER starts in the session that the game opens after
-- it. After a minute without one it opens one. Then it is a start that waits.
local function release_late_starts(client, now)
	local from = client._late_from
	if from == nil or not M.is_admitted(client) then
		return
	end
	if now or M.current_session(client) or client.frame_seconds - from >= LATE_START_WAIT_SECONDS then
		client._late_from = nil
		notify(client, "on_admitted")
	end
end

function M.flush_starts(client, spare)
	local starts = client._waiting_starts
	if not starts or not starts[1] or M.is_queue_full(client, starts[1].fact, spare) then
		return
	end
	drop_stale_starts(client)
	while starts[1] and not M.is_queue_full(client, starts[1].fact, spare) and send_waiting_start(client, 1) do
	end
end

-- A session has opened: what found none at its call belongs to it.
function M.session_opened(client, session)
	release_late_starts(client)
	local starts = client._waiting_starts or {}
	for i = 1, #starts do
		M.belong_to(starts[i].fact, session)
	end
	notify(client, "on_session_opened", session)
end

-- A session is about to end: what was taken in it goes out ahead of the end, as
-- far as `spare` places stay free for that. The rest goes out later, still in it.
function M.flush_session(client, session, spare)
	if #client.queue.items + 1 + spare > client.queue.limit then
		return
	end
	drop_stale_starts(client)
	local starts, i = client._waiting_starts or {}, 1
	while starts[i] and not M.is_queue_full(client, starts[i].fact, spare) do
		if starts[i].fact.session_table ~= session or not send_waiting_start(client, i) then
			i = i + 1
		end
	end
	notify(client, "on_session_ending", session, spare)
end

-- Whether the start of an object still waits. Its own events follow it, so it
-- goes ahead of the older ones when one of them is to be sent.
function M.start_waits(client, owner)
	if owner._pending_late_start and M.is_admitted(client) then
		owner:_emit_late_start()
	end
	if owner._start_waits then
		drop_stale_starts(client)
		local starts = client._waiting_starts
		for i = 1, #starts do
			if starts[i].owner == owner then
				if not M.is_queue_full(client, starts[i].fact) then
					send_waiting_start(client, i)
				end
				break
			end
		end
	end
	return owner._start_waits == true
end

-- Lets the start of an object wait behind the others (`owner._start_waits`).
function M.wait_for_room(client, owner, name, props, options)
	local starts = client._waiting_starts or {}
	client._waiting_starts = starts
	if #starts < math.max(client.queue.limit, MIN_WAITING_STARTS) then
		starts[#starts + 1] = { owner = owner, name = name, props = props, options = options, fact = M.pin(client, M.delayed_fact(client)) }
		owner._start_waits = true
	else
		client.stats.dropped = client.stats.dropped + 1
	end
end

-- Sends the start of an object, after the ones that already wait, or lets it wait.
function M.send_start(client, owner, name, props, options)
	M.flush_starts(client, M.shared_places(client))
	local fact = M.delayed_fact(client)
	if client.backgrounded then
		M.pin(client, fact)
	end
	local ok, err = client:enqueue_event(name, props, nil, fact, true, options)
	if not ok and err == "queue_full" then
		M.wait_for_room(client, owner, name, props, options)
	end
	if ok or owner._start_waits then
		M.settle(client)
	end
	return ok, err
end

-- What waits goes to the disk with the rest of the queue, in one write.
function M.add_waiting(client, envelopes)
	for _, start in ipairs(client._waiting_starts or {}) do
		envelopes[#envelopes + 1] = client:waiting_envelope(start.name, start.props, start.fact, start.options)
	end
	notify(client, "on_store", envelopes)
end

-- Why a step or an end of an object cannot be sent now, if it cannot.
function M.blocked_by(client, owner)
	if not client.initialized or client.closing then
		return "shutdown"
	end
	return M.start_waits(client, owner) and "queue_full" or nil
end

-- The player, the admission or the consent decision changed.
function M.origin_changed(client)
	drop_stale_starts(client)
	notify(client, "on_origin_changed")
end

function M.admitted(client)
	M.origin_changed(client)
	client._late_from = client.frame_seconds
	release_late_starts(client)
	M.flush_starts(client, M.shared_places(client))
end

function M.denied(client)
	client._denials = M.denials(client) + 1
	drop_stale_starts(client)
	notify(client, "on_denied")
end

function M.pause(client, now_ms)
	client._paused_ms = now_ms
	release_late_starts(client, true)
	M.flush_starts(client)
	notify(client, "on_pause", now_ms)
end

function M.resume(client, now_ms)
	local set = client and client._observers
	if not set then
		return
	end
	for observer in pairs(set) do
		if observer.on_resume then
			observer:on_resume(now_ms)
		end
	end
end

function M.shift_times(client, back_ms)
	local set = client and client._observers
	if not set then
		return
	end
	for observer in pairs(set) do
		if observer.on_shift_times then
			observer:on_shift_times(back_ms)
		end
	end
end

function M.tick(client, now_ms)
	release_late_starts(client)
	M.flush_starts(client, M.shared_places(client))
	local set = client._observers
	if not set then
		return
	end
	for observer in pairs(set) do
		if observer.on_tick then
			observer:on_tick(now_ms)
		end
	end
end

-- The game asks for a delivery: every start goes out.
function M.flush_requested(client)
	release_late_starts(client, true)
	M.flush_starts(client)
end

-- Sends what waits, starts before sums, as far as the queue has room. A new answer
-- keeps what was begun before the first one for the session after it.
function M.flush_resources(client, keep_late)
	if not keep_late then
		release_late_starts(client, true)
	end
	M.flush_starts(client)
	notify(client, "on_flush_resources")
end

function M.before_shutdown(client)
	M.flush_resources(client)
	notify(client, "on_before_shutdown")
end

function M.has_owed_work(client)
	local starts = client._waiting_starts
	if starts and starts[1] then
		return true
	end
	for observer in pairs(client._observers or {}) do
		if observer.has_owed_work and observer:has_owed_work() then
			return true
		end
	end
	return false
end

return M
