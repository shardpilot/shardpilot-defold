-- An explicit checkout fetch owns its callers and deadline independently
-- of event delivery. Consent receipts keep their own retry policy.
local clock = require "shardpilot.clock"
local facts = require "shardpilot.experiment_facts"
local header = require "shardpilot.sdk_header"
local identity = require "shardpilot.header_identity"
local transport = require "shardpilot.experiment_http"
local M = {}
local hex = "[0-9a-f]"
local uuid = "^" .. hex:rep(8) .. ("%-" .. hex:rep(4)):rep(3) .. "%-" .. hex:rep(12) .. "$"

local function refusal(c, op)
	if not c or not c.initialized or c.closing or c.non_objection_closing then return "not_initialized" end
	if not c.config.purchase_reference_enabled then return "disabled" end
	if not c.config.publishable_key or c.config.source ~= "client" then return "unavailable" end
	if c.consent_state ~= "granted" or (c.config.token_provider and c.user_id)
		or (op and op.generation ~= c.purchase_generation) then return "consent_required" end
	for _, receipt in ipairs(c.consent_outbox) do
		if receipt.grant_retry_at_ms and not receipt.superseded and receipt.actor_identifier == c.anonymous_id then
			return "consent_required"
		end
	end
	if not identity.valid(c.anonymous_id) or #c.anonymous_id > 512 then return "unavailable" end
end

function M.get(c)
	if not refusal(c) then return c.purchase_reference end
end

function M.invalidate(c)
	c.purchase_reference = nil
	c.purchase_generation = (c.purchase_generation or 0) + 1
end

local function classify(response)
	if response ~= nil and type(response) ~= "table" then return nil, "unavailable" end
	local status = response and response.status
	if status == 0 and response.received_status then return nil, "unavailable" end
	if not response or status == 0 then return nil, "offline" end
	local obj = facts.object(response.response)
	if obj and not response.truncated then
		local ref = obj.purchase_reference
		if status == 200 and type(ref) == "string" and ref:match(uuid)
			and ref ~= "00000000-0000-0000-0000-000000000000" then return ref end
		if status == 403 and obj.error == "consent_required" then return nil, "consent_required" end
		if status == 503 and obj.error == "purchase_reference_disabled" then return nil, "disabled" end
	end
	return nil, "unavailable"
end

local function notify(cb, ref, err)
	if cb then pcall(cb, { ok = err == nil, reference = ref, error = err }) end
end

local function finish(c, op, response, err)
	if c.purchase_pending ~= op then return end
	c.purchase_pending = nil
	if op.http then op.http:teardown() end
	err = refusal(c, op) or err
	if not err and clock.unix_ms() >= op.deadline then err = "offline" end
	local ref
	if not err then ref, err = classify(response) end
	if err ~= "offline" and op.generation == c.purchase_generation then c.purchase_reference = ref end
	for _, cb in ipairs(op.callbacks) do
		local reason = refusal(c, op) or err
		notify(cb, not reason and ref or nil, reason)
	end
end

-- The device clock was set back (clock.follow, through the client).
function M.shift_times(c, back)
	local op = c.purchase_pending
	if op then op.deadline = op.deadline - back end
end

function M.poll(c)
	local op = c.purchase_pending
	if not op then return end
	local err = refusal(c, op)
	if err or clock.unix_ms() >= op.deadline then
		finish(c, op, nil, err or "offline")
	elseif op.http then
		op.http:tick()
	end
end

local function send(c, op)
	local cfg = c.config
	local encoded, body = pcall(json and json.encode, {
		workspace_key = cfg.workspace_id, app_key = cfg.app_id, environment_key = cfg.environment_id,
		actor_identifier = c.anonymous_id,
	})
	op.http = transport.new()
	if not encoded or type(body) ~= "string" or #body > 4096 or not op.http:available() then
		return finish(c, op, nil, "unavailable")
	end
	local headers = {
		["Content-Type"] = "application/json", Authorization = "Bearer " .. cfg.publishable_key,
		[header.NAME] = header.VALUE,
	}
	local err = refusal(c, op)
	if c.purchase_pending ~= op then return end
	if err or clock.unix_ms() >= op.deadline then return finish(c, op, nil, err or "offline") end
	op.http:request(cfg.ingest_url .. "/v1/purchase-references", "POST", function(_, _, response)
		finish(c, op, response)
	end, headers, body, { timeout = cfg.http_timeout_seconds, ignore_cache = true })
end

function M.fetch(c, callback)
	if callback ~= nil and type(callback) ~= "function" then return false, "invalid_callback" end
	local pending = c and c.purchase_pending
	if pending and (pending.generation ~= c.purchase_generation or clock.unix_ms() >= pending.deadline) then
		finish(c, pending, nil, "offline")
	end
	local err = refusal(c)
	if err then
		if c then c.purchase_reference = nil end
		notify(callback, nil, err)
		return false, err
	end
	local op = c.purchase_pending
	if op then
		if callback then op.callbacks[#op.callbacks + 1] = callback end
		return true
	end
	op = { callbacks = { callback }, generation = c.purchase_generation,
		deadline = clock.unix_ms() + c.config.http_timeout_seconds * 1000 }
	c.purchase_pending = op
	if not pcall(send, c, op) then finish(c, op, nil, "offline") end
	return true
end

return M
