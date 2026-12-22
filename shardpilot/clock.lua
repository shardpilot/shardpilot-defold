local M = {}

function M.unix_ms()
	if socket and socket.gettime then
		return math.floor(socket.gettime() * 1000)
	end
	return os.time() * 1000
end

-- The server's clock, learned from the Date of its replies. A time a server
-- sends (a token's end, a promotion's window) is judged by this clock: the
-- device may be minutes, days or years off.
local offset_ms = 0

function M.learn(server_seconds)
	if server_seconds then offset_ms = server_seconds * 1000 - M.unix_ms() end
end

-- A device time (now by default) on the server's clock.
function M.server_ms(ms)
	return (ms or M.unix_ms()) + offset_ms
end

function M.iso_utc(ms)
	local seconds = math.floor((ms or M.unix_ms()) / 1000)
	return os.date("!%Y-%m-%dT%H:%M:%SZ", seconds)
end

return M
