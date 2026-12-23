-- Internal weak-reference bridge between client instances and optional SDK
-- modules. Keeps pause, resume and clock-shift notifications event-driven with
-- no per-frame work and no strong references to abandoned caller objects.

local M = {}

local clients_by_facade = setmetatable({}, { __mode = "kv" })
local observers_by_client = setmetatable({}, { __mode = "k" })
local default_client = nil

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
	set[observer] = true
end

function M.unobserve(client, observer)
	local set = client and observers_by_client[client]
	if set and observer then
		set[observer] = nil
	end
end

function M.pause(client, now_ms)
	local set = client and observers_by_client[client]
	if not set then
		return
	end
	for observer in pairs(set) do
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

function M.source(client)
	if client and client.config and client.config.source then
		return client.config.source
	end
	return "client"
end

return M
