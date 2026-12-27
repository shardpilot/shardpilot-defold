local M = {}

local function read_ms()
	if socket and socket.gettime then
		return math.floor(socket.gettime() * 1000)
	end
	return os.time() * 1000
end

-- The device clock can be set back while the game runs. Whoever keeps waits or
-- ages as clock times follows the clock and is told by how much, through
-- shift_times, before anybody reads the new time: a wait of two seconds must not
-- become a day, and no event may look taken tomorrow. What is stamped later is
-- already right.
local followers = setmetatable({}, { __mode = "k" })
local seen_ms = nil
function M.follow(follower)
	followers[follower] = true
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
		for follower in pairs(followers) do follower:shift_times(back) end
	end
	return now
end

-- The end of a wait read back from the disk, or nil when it no longer holds. The
-- clock may have been set back between two launches: a time before the moment the
-- wait was saved says so, and its end would then come hours or months too late. A
-- minute is left to a clock that is only adjusted. A wait without that moment was
-- saved by an older version and is judged by its end alone.
local ADJUSTMENT_MS = 60 * 1000
function M.saved_wait(end_ms, saved_ms)
	if type(saved_ms) == "number" and M.unix_ms() < saved_ms - ADJUSTMENT_MS then return nil end
	return end_ms
end

function M.learn(server_seconds)
	if server_seconds then offset_ms = server_seconds * 1000 - M.unix_ms() end
end

-- A device time (now by default) on the server's clock.
function M.server_ms(ms)
	ms = ms or M.unix_ms()
	return ms + (offset_ms or 0)
end

-- Promotion windows use a fixed, whole-second UTC format.
function M.utc_second(ms)
	return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(ms / 1000))
end

-- Events often share a second. Cache just its UTC prefix, never the clock.
local last_second, prefix
function M.iso_utc(ms)
	ms = math.floor(ms or M.unix_ms())
	local seconds = math.floor(ms / 1000)
	if seconds ~= last_second then
		prefix = os.date("!%Y-%m-%dT%H:%M:%S", seconds)
		last_second = seconds
	end
	return string.format("%s.%03dZ", prefix, ms % 1000)
end

-- Compare old whole-second decisions with new stamps without rewriting a receipt.
function M.order_key(stamp)
	if #stamp == 20 and stamp:sub(-1) == "Z" then
		return stamp:sub(1, -2) .. ".000Z"
	end
	return stamp
end

-- The time a stamp of iso_utc names, or nil.
function M.from_iso(value)
	local stamp = M.order_key(tostring(value))
	local y, m, d, h, min, s, ms = stamp:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)%.(%d%d%d)Z$")
	if not y then return nil end
	y, m = tonumber(y), tonumber(m)
	if m < 3 then y, m = y - 1, m + 12 end
	local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
		+ math.floor((153 * (m - 3) + 2) / 5) + d - 719469
	return (days * 86400 + h * 3600 + min * 60 + s) * 1000 + tonumber(ms)
end

return M
