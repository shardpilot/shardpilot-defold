local M = {}

local function read_ms()
	if socket and socket.gettime then
		return math.floor(socket.gettime() * 1000)
	end
	return os.time() * 1000
end

-- The device clock can be set back while the game runs. A client keeps its waits
-- and the ages of its events as clock times, so it is told by how much before
-- anybody reads the new time: a wait of two seconds must not become a day, and
-- no event may look taken tomorrow. What is stamped later is already right.
local followers = setmetatable({}, { __mode = "k" })
local seen_ms = nil
function M.follow(client)
	followers[client] = true
end

-- The server's clock, learned from the Date of its replies. A time a server
-- sends (a token's end, a promotion's window) is judged by this clock: the
-- device may be minutes, days or years off.
local offset_ms = nil

function M.unix_ms()
	local now = read_ms()
	local back = (seen_ms or now) - now
	seen_ms = now
	if back > 0 then
		if offset_ms then offset_ms = offset_ms + back end
		for client in pairs(followers) do client:shift_times(back) end
	end
	return now
end

function M.learn(server_seconds)
	if server_seconds then offset_ms = server_seconds * 1000 - M.unix_ms() end
end

-- A device time (now by default) on the server's clock.
function M.server_ms(ms)
	ms = ms or M.unix_ms()
	return ms + (offset_ms or 0)
end

function M.iso_utc(ms)
	local seconds = math.floor((ms or M.unix_ms()) / 1000)
	return os.date("!%Y-%m-%dT%H:%M:%SZ", seconds)
end

-- The time a stamp of iso_utc names, or nil.
function M.from_iso(value)
	local y, m, d, h, min, s = tostring(value):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
	if not y then return nil end
	y, m = tonumber(y), tonumber(m)
	if m < 3 then y, m = y - 1, m + 12 end
	local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
		+ math.floor((153 * (m - 3) + 2) / 5) + d - 719469
	return (days * 86400 + h * 3600 + min * 60 + s) * 1000
end

return M
