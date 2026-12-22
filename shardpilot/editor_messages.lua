-- The engine reports a debug build explicitly. Plain Lua and release
-- players do not print onboarding messages.
local M = {}

local function scope(value)
	if type(value) ~= "string" or #value > 64 or not value:match("^[%w_.%-]+$")
		or value:match("^sp_") then
		return "(configured)"
	end
	return value
end

-- Never echo an arbitrary server code, message, URL or payload.
local reasons = {
	validation_failed = true, schema_not_found = true, invalid_event = true,
	unauthorized = true, forbidden = true, invalid_token = true,
	rate_limited = true, suppressed_no_consent = true, rejected = true,
}

function M.new()
	if type(sys) ~= "table" or type(sys.get_engine_info) ~= "function" then return nil end
	local ok, info = pcall(sys.get_engine_info)
	if not ok or type(info) ~= "table" or info.is_debug ~= true then return nil end

	-- One client module per running game, including subsequent SDK clients.
	local seen = {}
	return function(kind, config, status, reason)
		if seen[kind] then return end
		local line
		if kind == "choice" then
			line = "ShardPilot sends nothing yet: no analytics choice was made. "
				.. "Call shardpilot.set_consent(true) from your consent dialog. To test now, call it once yourself."
		elseif kind == "connected" then
			line = "ShardPilot is connected: the first events reached "
				.. scope(config.app_id) .. ", " .. scope(config.environment_id) .. "."
		else
			if type(status) ~= "number" or status < 100 or status > 599 or status % 1 ~= 0 then return end
			local code = reasons[reason] and reason or "request_refused"
			line = "ShardPilot was refused (" .. status .. ", " .. code
				.. "): check the SDK key and the environment " .. scope(config.environment_id) .. "."
		end
		seen[kind] = true
		pcall(print, line)
	end
end

return M
