local clock = require "shardpilot.clock"
local id = require "shardpilot.id"

local M = {}
local choices = {
	theme_label = {
		performance = true, reliability = true, usability = true,
		accessibility = true, content = true, other = true,
		billing = true,
	},
	sentiment_label = { positive = true, neutral = true, negative = true, mixed = true, unknown = true },
	severity_label = { low = true, medium = true, high = true, critical = true, unknown = true },
}

local function observation(labels)
	if type(labels) ~= "table" or getmetatable(labels) ~= nil or not labels.theme_label then
		return nil
	end
	for key, value in next, labels do
		if not choices[key] or type(value) ~= "string" or not choices[key][value] then
			return nil
		end
	end
	return {
		theme_label = labels.theme_label,
		sentiment_label = labels.sentiment_label,
		severity_label = labels.severity_label,
		operation_id = id.uuid_v7(),
	}
end

local function refusal(c)
	if not c.initialized or c.closing or c.non_objection_closing then return "not_initialized" end
	if not c.config.feedback_sender or c.config.source ~= "client" then return "disabled" end
	if c.consent_state ~= "granted" then return "consent_required" end
end

function M.submit(c, labels)
	local reason = refusal(c)
	if reason then return false, reason end
	local queue = c.feedback_queue or {}
	c.feedback_queue = queue
	local item = observation(labels)
	if not item then return false, "invalid_feedback" end
	-- Minting the operation ID can call the host clock.
	if c.feedback_queue ~= queue then return false, "context_changed" end
	if #queue >= 8 then return false, "queue_full" end
	queue[#queue + 1] = { item = item, delay = 1 }
	return true, item.operation_id
end

function M.clear(c)
	local queue = c.feedback_queue
	c.feedback_queue = nil
	if queue then
		for i = #queue, 1, -1 do
			queue[i].item, queue[i].finish, queue[i] = nil, nil, nil
		end
	end
end

-- The device clock was set back (clock.follow, through the client).
function M.shift_times(c, back)
	for _, entry in ipairs(c.feedback_queue or {}) do
		for _, wait in ipairs({ "deadline", "retry_at" }) do
			if entry[wait] then entry[wait] = entry[wait] - back end
		end
	end
end

-- Only the current attempt on the head may settle it. Neither the host's
-- copy nor a late callback can change what a later request sends.
function M.tick(c)
	local queue = c.feedback_queue
	if not queue or not queue[1] or refusal(c) then return end
	local head = queue[1]
	local now = clock.unix_ms()
	if c.feedback_queue ~= queue or queue[1] ~= head then return end
	if head.deadline then
		if now >= head.deadline then head.finish(false) end
		return
	end
	if head.retry_at and now < head.retry_at then return end
	local function finish(result)
		if c.feedback_queue ~= queue or queue[1] ~= head or head.finish ~= finish then return end
		head.finish, head.deadline = nil, nil
		if result == true or result == "discard" then
			table.remove(queue, 1)
		else
			-- Block a reentrant update while sampling the host clock. A slow
			-- sender must still wait the full delay after a failure or timeout.
			head.retry_at = math.huge
			head.retry_at = clock.unix_ms() + head.delay * 1000
			head.delay = math.min(60, head.delay * 2)
		end
	end
	head.finish = finish
	head.deadline = now + c.config.http_timeout_seconds * 1000
	local copy = {}
	for key, value in pairs(head.item) do copy[key] = value end
	local ok = pcall(c.config.feedback_sender, copy, finish)
	if not ok then finish(false) end
end

return M
