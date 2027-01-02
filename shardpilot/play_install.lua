-- Each host choice owns one live job. A stored choice alone never starts
-- network or Play work, even on Android. update() drives all transitions.
local clock = require "shardpilot.clock"
local facts = require "shardpilot.experiment_facts"
local header = require "shardpilot.sdk_header"
local identity = require "shardpilot.header_identity"
local id = require "shardpilot.id"
local platform = require "shardpilot.platform"
local random = require "shardpilot.random"
local retry_after = require "shardpilot.retry_after"
local sha256 = require "shardpilot.sha256"
local storage = require "shardpilot.storage"
local utf8 = require "shardpilot.utf8"
local wire = require "shardpilot.play_wire"

local M = {}
local window_ms = 72 * 3600000

local function scope(cfg, actor)
	local parts = { cfg.ingest_url, cfg.workspace_id, cfg.app_id, cfg.environment_id, actor }
	for i, v in ipairs(parts) do parts[i] = #v .. ":" .. v end
	return sha256(table.concat(parts))
end

local function disconnect(job)
	local handle = job.handle
	job.handle = nil
	if handle then pcall(job.bridge.close, handle) end
end

local function disconnect_job(client)
	local job = client.play_job
	client.play_job = nil
	if job then disconnect(job) end
end

function M.stop(client)
	client.play_link_actor = nil
	disconnect_job(client)
end

function M.revoke(client)
	client.play_link_actor = nil
	if client.play_job and client.play_job.granted then M.stop(client) end
end

local function live(job)
	local c = job.client
	return c.play_job == job and c.initialized and not c.closing and not c.non_objection_closing
		and c.anonymous_id == job.actor and (not job.granted or
			(c.consent_state ~= "denied_forced_minor" and not c.spool_purge_pending and not c.consent_unreadable_imposed))
end

local function stop(job)
	if job.client.play_job == job then disconnect_job(job.client) end
end

local function save(job)
	local body = json.encode(job.record)
	local record = { body = body, checksum = sha256(job.key .. body) }
	if #body <= 32768 and live(job) and storage.save_play(job.client.config, job.key, record) then return live(job) end
	stop(job)
	return false
end

local function restore(key, stored)
	if not stored then return nil end
	if not next(stored) then
		return { first = "", at = 0, captured = false, play = "", witness = "", due = 0, failures = 0 }
	end
	local body = stored.body
	if type(body) ~= "string" or #body > 32768 or stored.checksum ~= sha256(key .. body) then return nil end
	local r = facts.object(body)
	if not r or not wire.reference(r.choice) or type(r.granted) ~= "boolean"
		or type(r.submitted) ~= "boolean" or type(r.captured) ~= "boolean"
		or type(r.at) ~= "number" or r.at < 0 or type(r.due) ~= "number" or r.due < 0
		or (r.due_set ~= nil and type(r.due_set) ~= "number")
		or type(r.failures) ~= "number" or r.failures < 0 or r.failures > 10
		or (r.first ~= "" and not wire.uuid(r.first)) or type(r.witness) ~= "string"
		or type(r.play) ~= "string" or type(r.decision) ~= "string"
		or (r.phase ~= "choice" and r.phase ~= "install" and r.phase ~= "done") then return nil end
	if r.first ~= "" and (wire.label(r.version) ~= r.version or wire.label(r.build) ~= r.build) then return nil end
	if r.phase == "install" and (not r.granted or not r.submitted or r.witness == "" or r.first == "") then return nil end
	return r
end

local function prepare(job, choice, policy, evidence)
	local cfg, granted = job.client.config, job.granted
	local stored = storage.load_play(cfg, job.key)
	local r = restore(job.key, stored)
	if not r then
		if granted then return false end
		-- Corrupt local state must neither block a withdrawal nor authorize
		-- another read of an install we may already have captured.
		r = { first = "", at = 0, captured = true, witness = "" }
	end
	job.record = r
	if r.choice == choice then
		return live(job) and r.granted == granted and (not granted or (policy == r.policy and evidence == r.evidence))
	end
	if granted and r.granted == false and r.phase ~= "done" then return false end
	if granted and r.first == "" then
		r.first, r.at = id.uuid(), clock.unix_ms()
		r.version, r.build = wire.label(cfg.app_version), wire.label(cfg.app_build)
	end
	if not granted or r.play == "" then r.play, r.due = "", 0 end
	r.choice, r.granted, r.phase, r.submitted, r.failures = choice, granted, "choice", false, 0
	r.policy, r.evidence = granted and policy or nil, granted and evidence or nil
	r.decision = wire.decision(job.actor, granted, choice, policy, evidence, r.witness)
	return save(job)
end

function M.begin(client, granted, choice, policy, evidence)
	local cfg, actor = client.config, client.anonymous_id
	if not cfg.play_install_referrer_enabled then return false, "play_disabled" end
	-- Supersede even when a replacement choice cannot be persisted.
	M.stop(client)
	if type(granted) ~= "boolean" or not wire.reference(choice)
		or (granted and (not wire.reference(policy) or not wire.reference(evidence))) then
		return false, "attribution_choice_invalid"
	end
	if cfg.token_provider or not cfg.publishable_key or cfg.source ~= "client"
		or not cfg.ingest_url:match("^https://") or not identity.valid(actor)
		or #actor > 512 or utf8.repair(actor) ~= actor then return false, "play_scope_invalid" end
	local bridge = rawget(_G, "shardpilot_play_referrer")
	if platform.detect() ~= "android" or (granted and (type(bridge) ~= "table"
		or type(bridge.start) ~= "function" or type(bridge.poll) ~= "function" or type(bridge.close) ~= "function")) then
		return false, "play_unavailable"
	end
	local job = { client = client, actor = actor, granted = granted, bridge = bridge, key = scope(cfg, actor), busy = true }
	client.play_job = job
	if not live(job) then stop(job) return false, "play_unavailable" end
	local ok, ready = pcall(prepare, job, choice, policy, evidence)
	if not ok or not ready then stop(job) return false, "play_storage_unavailable" end
	job.busy = nil
	-- A recorded choice lives for this launch and actor, even after the referrer job finishes.
	client.play_link_actor = granted and actor or nil
	if job.record.phase == "done" then stop(job) end
	return true
end

local function finish(job)
	job.record.phase, job.record.play = "done", ""
	save(job)
	stop(job)
end

local function expired(job, now)
	local r = job.record
	return job.granted and (r.submitted or r.failures > 0) and (now < r.at or now - r.at >= window_ms)
end

local function retry(job, now, after)
	job.flight = nil
	disconnect(job)
	local r = job.record
	r.failures = math.min(10, r.failures + 1)
	local delay = math.min(900, 2^r.failures)
	local due = now + math.max(after or 0, delay) * 1000 + math.floor(random.unit() * delay * 500)
	r.due = r.play ~= "" and math.max(clock.saved_wait(r.due, r.due_set) or 0, due) or due
	r.due_set = now
	save(job)
end

local function answer(job, flight, response)
	if job.flight ~= flight or not live(job) then return end
	job.flight = nil
	local now, r = clock.unix_ms(), job.record
	if expired(job, now) then return finish(job) end
	if now >= flight.deadline then return retry(job, now) end
	response = type(response) == "table" and response or {}
	local status, body = tonumber(response.status) or 0, response.response
	local consent = r.phase == "choice"
	if status <= 0 or status >= 500 or status == 429 or status == 408
		or (consent and status >= 400 and status < 500 and wire.disabled(body)) then
		return retry(job, now, retry_after.seconds(response))
	end
	if status >= 400 and status < 500 then
		if job.granted then return finish(job) end
		return stop(job)
	end
	if not consent then
		if status == 202 and wire.accepted(body, r.first) then return finish(job) end
		return stop(job)
	end
	if status ~= 200 then return stop(job) end
	local witness, replayed = wire.receipt(body, job.granted)
	if not witness then return stop(job) end
	r.witness = witness
	if not job.granted or (replayed and not flight.retrying) or (r.captured and r.play == "") then
		return finish(job)
	end
	r.phase, r.failures = "install", 0
	save(job)
end

local function post(job, now)
	local cfg, r = job.client.config, job.record
	if not http or type(http.request) ~= "function" then return retry(job, now) end
	local consent = r.phase == "choice"
	local path = consent and "/v1/consent" or "/v1/attribution/install-signals"
	local body = consent and r.decision or wire.signal(job.actor, r)
	-- The service reads a choice about attribution on the consent path only under this type.
	local headers = { ["Content-Type"] = consent and "application/vnd.shardpilot.purpose-decision+json"
		or "application/json", [header.NAME] = header.VALUE,
		Authorization = "Bearer " .. cfg.publishable_key }
	local flight = { retrying = r.submitted, deadline = now + cfg.http_timeout_seconds * 1000 }
	if not r.submitted then
		r.submitted = true
		if not save(job) then return end
	end
	if not live(job) then return end
	job.flight = flight
	local ok = pcall(http.request, cfg.ingest_url .. path, "POST", function(_, _, response)
		if not pcall(answer, job, flight, response) then stop(job) end
	end, headers, body, { timeout = cfg.http_timeout_seconds, ignore_cache = true })
	if not ok and job.flight == flight and live(job) then retry(job, now) end
end

local function capture(job, now)
	local r, bridge = job.record, job.bridge
	if not job.handle then
		local ok, handle = pcall(bridge.start)
		job.handle, job.deadline = ok and handle or nil, now + 10000
		if not live(job) then return disconnect(job) end
	end
	local status, query, click, install = "unavailable"
	if job.handle and now < job.deadline then
		local ok
		ok, status, query, click, install = pcall(bridge.poll, job.handle)
		if not ok then status = "failed" end
		if status == "pending" then return end
	end
	disconnect(job)
	if not live(job) then return end
	if status == "unavailable" and r.failures < 2 then return retry(job, now) end
	r.play, r.captured, r.failures = wire.capture(status, query, click, install), true, 0
	save(job)
end

local function tick(job)
	if not live(job) then return stop(job) end
	local r, now = job.record, clock.unix_ms()
	if expired(job, now) then return finish(job) end
	if job.flight then
		if now >= job.flight.deadline then retry(job, now) end
	elseif now >= (clock.saved_wait(r.due, r.due_set) or 0) or (r.phase == "choice" and not r.submitted and r.failures == 0) then
		if r.phase == "install" and not r.captured then
			capture(job, now)
		else
			post(job, now)
		end
	end
end

function M.tick(client)
	local job = client.play_job
	if job and job.record and not job.busy then
		job.busy = true
		if not pcall(tick, job) then stop(job) end
		job.busy = nil
	end
end

return M
