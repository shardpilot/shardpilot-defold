-- One result per app. A real report takes precedence over a pending check.
local clock = require "shardpilot.clock"
local hash = require "shardpilot.sha256"
local sdk = require "shardpilot.sdk_header"
local storage = require "shardpilot.storage"
local M = {}
local current
local week = 7 * 86400000

local function fresh(record, key)
	if record and record.key == key and type(record.at) == "number"
		and (record.verdict == "on" or record.verdict == "failed") then
		local age = clock.unix_ms() - record.at
		if age >= 0 and age < week then return record.verdict end
	end
end

function M.status(app)
	if not current or not current.enabled or current.config.app_id ~= app then return "off" end
	local state = current.readiness
	if state then return fresh(state.record, state.key) end
end

function M.observe(client, state, code, probe)
	if not state or client.readiness ~= state or not client.enabled or not client.initialized then return end
	if probe and state.record then return end
	local verdict
	if code == 204 or (not probe and code >= 200 and code < 300) then
		verdict = "on"
	elseif code == 401 or code == 403 or code == 404 or (probe and code == 400) then
		verdict = "failed"
	else
		return
	end
	state.record = { key = state.key, at = clock.unix_ms(), verdict = verdict }
	storage.save_readiness(client:pending_scope(), state.record)
end

function M.start(client)
	if current then current.readiness = nil end
	current = client
	if not client then return end
	if not client.enabled then return end
	local cfg = client.config
	local key = hash(cfg.crash_url .. "\n" .. hash(cfg.crash_key):sub(1, 8) .. "\n" .. tostring(cfg.app_version or ""))
	local state = { key = key }
	client.readiness = state
	local record = storage.load_readiness(client:pending_scope())
	if fresh(record, key) then state.record = record; return end
	-- Defer the request to the engine's next tick. Never wait for the network.
	if not timer or not timer.delay then return end
	pcall(timer.delay, 0, false, function()
		if client.readiness ~= state or state.record or not client.initialized or not client.enabled then return end
		if not http or not http.request then return end
		local app = cfg.app_id:gsub("([^%w_.~-])", function(c) return string.format("%%%02X", c:byte()) end)
		pcall(http.request, cfg.crash_url .. "/api/v1/crashes/ready?app_key=" .. app, "GET",
			function(_, _, response) M.observe(client, state, response and response.status or 0, true) end,
			{ Authorization = "Bearer " .. cfg.crash_key, [sdk.NAME] = sdk.VALUE },
			nil, { timeout = cfg.crash_http_timeout_seconds })
	end)
end

return M
