-- Internal weak-reference bridge between client instances and SDK modules.
-- Keeps pause, resume, clock-shift, consent and periodic tick hooks
-- event-driven with zero per-frame allocations when idle.

local M = {}

local clients_by_facade = setmetatable({}, { __mode = "kv" })
local observers_by_client = setmetatable({}, { __mode = "k" })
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
	local set = observers_by_client[client]
	if not set then
		set = setmetatable({}, { __mode = "k" })
		observers_by_client[client] = set
	end
	if not set[observer] then
		next_observer_seq = next_observer_seq + 1
		set[observer] = next_observer_seq
	end
end

function M.unobserve(client, observer)
	local set = client and observers_by_client[client]
	if set and observer then
		set[observer] = nil
	end
end

local function ordered_observers(client)
	local set = client and observers_by_client[client]
	if not set then
		return nil
	end
	local ordered = {}
	for observer, seq in pairs(set) do
		ordered[#ordered + 1] = { observer = observer, seq = seq }
	end
	table.sort(ordered, function(a, b)
		return a.seq < b.seq
	end)
	return ordered
end

function M.pause(client, now_ms)
	local ordered = ordered_observers(client)
	if not ordered then
		return
	end
	for i = 1, #ordered do
		local observer = ordered[i].observer
		if observer.on_pause then
			observer:on_pause(now_ms)
		end
	end
end

function M.resume(client, now_ms)
	local set = client and observers_by_client[client]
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
	local set = client and observers_by_client[client]
	if not set then
		return
	end
	for observer in pairs(set) do
		if observer.on_shift_times then
			observer:on_shift_times(back_ms)
		end
	end
end

function M.admitted(client)
	local ordered = ordered_observers(client)
	if not ordered then
		return
	end
	for i = 1, #ordered do
		local observer = ordered[i].observer
		if observer.on_admitted then
			observer:on_admitted()
		end
	end
end

function M.denied(client)
	local ordered = ordered_observers(client)
	if not ordered then
		return
	end
	for i = 1, #ordered do
		local observer = ordered[i].observer
		if observer.on_denied then
			observer:on_denied()
		end
	end
end

function M.tick(client, now_ms)
	local set = client and observers_by_client[client]
	if not set then
		return
	end
	for observer in pairs(set) do
		if observer.on_tick then
			observer:on_tick(now_ms)
		end
	end
end

function M.before_shutdown(client, now_ms)
	local ordered = ordered_observers(client)
	if not ordered then
		return
	end
	for i = 1, #ordered do
		local observer = ordered[i].observer
		if observer.on_before_shutdown then
			observer:on_before_shutdown(now_ms)
		end
	end
end

function M.flush_resources(client)
	local ordered = ordered_observers(client)
	if not ordered then
		return
	end
	for i = 1, #ordered do
		local observer = ordered[i].observer
		if observer.on_flush_resources then
			observer:on_flush_resources()
		end
	end
end

function M.clear_resources(client)
	local ordered = ordered_observers(client)
	if not ordered then
		return
	end
	for i = 1, #ordered do
		local observer = ordered[i].observer
		if observer.on_clear_resources then
			observer:on_clear_resources()
		end
	end
end

function M.has_owed_work(client)
	local set = client and observers_by_client[client]
	if not set then
		return false
	end
	for observer in pairs(set) do
		if observer.has_owed_work and observer:has_owed_work() then
			return true
		end
	end
	return false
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

function M.is_queue_full(client)
	local q = client and client.queue
	return q ~= nil and #q.items >= q.limit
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

return M
