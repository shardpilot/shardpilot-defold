package.path = "./?.lua;./?/init.lua;" .. package.path

local now, disk, requests, response_status = 1700000000000, {}, {}, 202
local save_hook, encode_hook, request_hook, pending_response, issues
local response_body, response_documents, response_headers
local sent_headers
local function copy(value)
	if type(value) ~= "table" then return value end
	local out = {}
	for k, v in pairs(value) do out[k] = copy(v) end
	return out
end
local function encode(value)
	if encode_hook then local hook = encode_hook; encode_hook = nil; hook() end
	if type(value) == "string" then
		return '"' .. value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\t", "\\t") .. '"'
	end
	if type(value) ~= "table" then return tostring(value) end
	local keys, out = {}, {}
	for k in pairs(value) do keys[#keys + 1] = k end
	table.sort(keys)
	local array = type(keys[1]) == "number"
	for _, k in ipairs(keys) do out[#out + 1] = (array and "" or encode(k) .. ":") .. encode(value[k]) end
	return (array and "[" or "{") .. table.concat(out, ",") .. (array and "]" or "}")
end
socket = { gettime = function() return now / 1000 end }
sys = {
	get_sys_info = function() return { system_name = "Linux" } end,
	get_save_file = function(ns, name) return ns .. "/" .. name end,
	save = function(path, record)
		if save_hook and save_hook(path, record) == false then return false end
		disk[path] = copy(record); return true
	end,
	load = function(path) return copy(disk[path] or {}) end,
}
json = {
	encode = encode,
	decode = function(text)
		-- The envelope reader decodes object member names as JSON strings.
		if text:match('^"[a-z_]+"$') then return text:sub(2, -2) end
		if response_documents and response_documents[text] then return copy(response_documents[text]) end
		if text == '{"accepted":1}' then return { accepted = 1 } end
		return {}
	end,
}
http = { request = function(url, method, callback, headers, body)
	if url:find("/v1/events:batch", 1, true) then
		requests[#requests + 1] = body
		sent_headers[#sent_headers + 1] = headers
		if request_hook then request_hook(body) end
		local complete = function() callback(nil, nil, { status = response_status, response = response_body or '{"accepted":1}', headers = response_headers }) end
		if pending_response then pending_response = complete else complete() end
	elseif url:find("/runtime/experiments/assignment", 1, true) then
		local body = encode({ error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } })
		response_documents[body] = { error = { code = "real_subjects_disabled", message = "synthetic feature refusal" } }
		callback(nil, nil, { status = 403, response = body })
	else callback(nil, nil, { status = 202, response = "{}" }) end
end }
local clients = require("test.inspect_client").wrap(require "shardpilot.client")
local storage = require("test.inspect_client").storage()
local function eq(actual, expected, message)
	assert(actual == expected, message .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
end
local config = {
	publishable_key = "sp_test_retry_age", ingest_url = "https://ingest.example.invalid",
	workspace_key = "workspace-test", app_key = "app-test", environment_key = "test",
	source = "backend", batch_size = 25, flush_interval_seconds = 3600,
	diagnostics = function(issue) issues[#issues + 1] = issue end,
}
local function fresh(overrides)
	now, disk, requests, response_status = 1700000000000, {}, {}, 202
	save_hook, encode_hook, request_hook, pending_response, issues = nil, nil, nil, nil, {}
	storage.reset()
	response_body, response_documents, response_headers = nil, {}, nil
	sent_headers = {}
	local options = copy(config)
	for k, v in pairs(overrides or {}) do options[k] = v end
	local client = assert(clients.new(options))
	assert(client:set_consent(true))
	return client
end
local function restart()
	storage.reset()
	return assert(clients.new(config))
end
-- The recorded call time, including milliseconds, survives batching and a restart.
do
	local client = fresh()
	now = 1700000000123
	assert(client:track("first_step"))
	now = now + 40
	assert(client:track("second_step"))
	assert(client:persist())
	now = now + 5000
	local loaded = restart()
	loaded:flush()
	local wire = table.concat(requests, "\n")
	local first = assert(wire:find('"event_name":"first_step"', 1, true))
	local second = assert(wire:find('"event_name":"second_step"', 1, true))
	assert(first < second)
	local function stamp(start)
		return wire:match('"event_ts":"([^"]+)"', start)
	end
	eq(stamp(first), "2023-11-14T22:13:20.123Z", "first call on the wire")
	eq(stamp(second), "2023-11-14T22:13:20.163Z", "second call on the wire")
	eq(client.consent_decided_at, "2023-11-14T22:13:20.000Z", "decision at a whole second")
end

do
	local clock = require "shardpilot.clock"
	for _, ms in ipairs({0, 1, 99, 999, 1000, 1709251199999, 1709251200000}) do
		eq(clock.from_iso(clock.iso_utc(ms)), ms, "timestamp round trip")
	end
	local legacy = "2024-02-29T23:59:59Z"
	eq(clock.from_iso(legacy), 1709251199000, "whole-second record")
	eq(clock.order_key(legacy), clock.iso_utc(1709251199000), "equal instants")
	assert(clock.order_key(legacy) < clock.iso_utc(1709251199001))
	for _, tail in ipairs({".Z", ".1Z", ".12Z", ".1234Z", ".abcZ"}) do
		eq(clock.from_iso(legacy:sub(1, -2) .. tail), nil, "unsupported timestamp")
	end
end

local function restart_case(minutes, attempt, eligible)
	local client = fresh()
	assert(client:track("retry_subject", { nested = { text = "tab\tline\n" }, number = 9007199254740991 }))
	local event = client.queue.items[1]
	assert(event and event.event_id, "the accepted event has its original ID")
	local original_id = event.event_id
	-- A host timestamp is not the intake clock.
	event.event_ts = "2099-01-01T00:00:00Z"
	if attempt then
		response_status = 0
		client:flush()
		eq(#requests, 1, "the try reached transport")
	end
	assert(client:persist())
	local saved = storage.load_spool(client.config)
	eq(#saved, 1, "the subject is durable before the simulated restart")
	local original = encode(saved[1])
	now = now + minutes * 60000
	requests, response_status = {}, 202
	local loaded = restart()
	assert(loaded:track("fresh_control"))
	loaded:flush()
	local wire = table.concat(requests, "\n")
	assert(wire:find("fresh_control", 1, true), "the fresh batchmate is delivered")
	eq(wire:find(original_id, 1, true) ~= nil, eligible, "replay follows local delivery age")
	if eligible then assert(wire:find(original, 1, true), "eligible replay keeps exact envelope bytes") end
	if not eligible then
		eq(loaded.stats.spool_expired, 1, "expiry counts the original member once")
		local found = 0
		for _, issue in ipairs(issues) do
			if issue.code == "spool_expired" and issue.event_id == original_id then found = found + 1 end
		end
		eq(found, 1, "expiry diagnostic retains the original event ID")
	end
end
local function spool_record()
	for name, record in pairs(disk) do if name:sub(-6) == "-spool" then return record end end
	error("missing spool record")
end
local function durable_subject()
	local client = fresh()
	assert(client:track("retry_subject")); assert(client:persist())
	return client, client.queue.items[1].event_id
end
local function survives_restart(id, minutes, expected)
	now = now + minutes * 60000
	requests, response_status = {}, 202
	local client = restart()
	assert(client:track("fresh_control")); client:flush()
	local wire = table.concat(requests, "\n")
	assert(wire:find("fresh_control", 1, true), "fresh control reached HTTP")
	eq(wire:find(id, 1, true) ~= nil, expected, "subject replay after restart")
	return client
end
local function malformed_clock(field, value)
	local _, id = durable_subject()
	spool_record().delivery_age[id][field] = value
	survives_restart(id, 0, false)
end
local function settle_after_consent(regrant, accepted, purge)
	local client = fresh(purge and {
		experiments_enabled = true, app_url = "https://config.example.invalid",
	} or nil)
	local ids = {}
	for i = 1, 5 do
		assert(client:track("held_response_" .. i)); ids[i] = client.queue.items[i].event_id
	end
	pending_response = true; client:flush()
	eq(#requests, 1, "the request was handed to HTTP before consent changed")
	local complete = pending_response; eq(type(complete), "function", "HTTP response remains held")
	if purge then
		local answered = false
		client:fetch_experiment_assignment("held-response", { age_band = "adult" }, function() answered = true end)
		assert(answered, "the assignment refusal was received through its public API")
		eq(client.experiment_purge_awaited, true, "the on-wire request owes deferred purge settlement")
	end
	assert(client:set_consent(false)); if regrant then assert(client:set_consent(true)) end
	local dropped_before = client:snapshot().dropped
	local result = { accepted = 1, rejected = 1, duplicates = 1, events = {
		{ event_id = ids[4], status = "observed" },
		{ event_id = ids[5], status = "suppressed_no_consent" },
	} }
	response_body = encode(result); response_documents[response_body] = result
	response_status = accepted and 202 or 503; pending_response = nil; complete()
	local stats = client:snapshot()
	if accepted then
		eq(stats.published, 5, "an accepted on-wire batch remains published after consent changes")
		for _, key in ipairs({ "accepted", "rejected", "duplicates", "observed", "suppressed" }) do
			eq(stats[key], 1, "the actual response settles " .. key)
		end
		eq(stats.dropped, dropped_before, "already published members are not local drops")
	else
		eq(stats.failed_batches, 1, "the failed on-wire response is accounted")
		eq(stats.dropped, dropped_before + 5, "the stale failed batch is dropped")
	end
	eq(client.in_flight_batch, nil, "the completed old batch is settled")
	eq(client.experiment_purge_awaited, false, "deferred purge state is consumed")
	eq(client.experiment_withdrawals_awaited, nil, "deferred withdrawals are consumed")
	if regrant then
		requests, response_status, response_body = {}, 202, nil
		assert(client:track("fresh_after_response")); client:flush()
		eq(#requests, 1, "fresh work can publish under the new grant")
		assert(not requests[1]:find("held_response_", 1, true), "an old failed batch cannot retry after regrant")
	end
end
local function preflight_expiry_drain(shutdown)
	local client, id = durable_subject()
	now = now + 7 * 86400000 - 60000
	requests, response_status = {}, 202
	local reached = false
	local function delay() reached = true; now = now + 2 * 60000 end
	encode_hook = delay
	local ok, err
	if shutdown then ok, err = client:shutdown() else ok, err = client:flush() end
	assert(reached, "the subject reached the delayed preflight step")
	eq(#requests, 0, "the expired final member never reaches HTTP")
	eq(client.in_flight_batch, nil, "local expiry settles the held batch")
	eq(#client.queue.items, 0, "no queued work remains")
	eq(#storage.load_spool(client.config), 0, "local expiry settles the durable member")
	eq(client:snapshot().spool_expired, 1, "the original member expires once")
	eq(ok, true, "a completed local drain succeeds without HTTP dispatch")
	eq(err, nil, "a completed local drain has no error")
	if shutdown then eq(client.initialized, false, "shutdown completes after the local drain") end
end
local function startup_expiry_rewrite(survivor)
	local client, id = durable_subject()
	now = now + 7 * 86400000 - 60000
	local survivor_bytes
	if survivor then
		assert(client:track("eligible_survivor")); assert(client:persist())
		survivor_bytes = encode(spool_record().events[2])
	end
	-- A real Retry-After prevents delivery from masking the cleanup retry.
	response_status, response_headers = 429, { ["Retry-After"] = "300" }; client:flush()
	now = now + 2 * 60000; requests, response_headers = {}, nil
	local writes = 0
	save_hook = function(name)
		if name:sub(-6) == "-spool" then writes = writes + 1; return false end
	end
	local loaded = restart(); local startup_writes = writes
	assert(startup_writes > 0, "startup reached the failed cleanup write")
	assert(encode(spool_record().events):find(id, 1, true), "the failed cleanup leaves the expired bytes on disk")
	loaded:update(loaded.config.flush_interval_seconds); local retry_writes = writes
	save_hook = nil; loaded:update(loaded.config.flush_interval_seconds)
	local persisted = spool_record().events
	eq(#persisted, survivor and 1 or 0, "storage recovery removes expired members without another event")
	assert(not encode(persisted):find(id, 1, true), "the original expired ID is durably removed")
	if survivor then eq(encode(persisted[1]), survivor_bytes, "cleanup preserves the eligible envelope exactly") end
	assert(retry_writes > startup_writes, "cleanup remained owed across another failed cadence")
	eq(#requests, 0, "no HTTP response or new capture masked the cleanup retry")
	eq(loaded.spool_rewrite_pending, false, "successful cleanup clears the pending rewrite")
	eq(loaded:snapshot().spool_expired, 1, "retried cleanup does not recount expiry")
end
local cases = {
	{ "startup_intake_expiry_rewrite_empty", function() startup_expiry_rewrite(false) end },
	{ "startup_intake_expiry_rewrite_survivor", function() startup_expiry_rewrite(true) end },
	{ "live_expiry_rewrite_already_retries", function()
		local client = durable_subject(); now = now + 8 * 86400000
		save_hook = function(name) if name:sub(-6) == "-spool" then return false end end
		client:flush(); eq(#spool_record().events, 1, "failed live cleanup leaves durable bytes")
		save_hook = nil; client:update(client.config.flush_interval_seconds)
		eq(#spool_record().events, 0, "live expiry cleanup already retries after recovery")
		eq(#requests, 0, "live cleanup does not send an expired member")
	end },
	{ "serialization_intake_expiry_flush", function() preflight_expiry_drain(false) end },
	{ "serialization_intake_expiry_shutdown", function() preflight_expiry_drain(true) end },
	{ "terminal_failure_is_not_a_local_drain", function()
		for _, shutdown in ipairs({ false, true }) do
			local client = fresh(); assert(client:track("terminal_rejection")); response_status = 400
			local ok
			if shutdown then ok = client:shutdown() else ok = client:flush() end
			eq(#requests, 1, "the terminal rejection came from HTTP")
			eq(client.in_flight_batch, nil, "the terminal rejection leaves no retained batch")
			eq(ok, false, "a failed completion remains failure even without a remnant")
		end
	end },
	{ "stale_401_keeps_new_identity_credential", function()
		local minted = 0
		local client = fresh({ app_url = "https://config.example.invalid",
			token_provider = function(callback)
				minted = minted + 1; callback("synthetic-credential-" .. minted, nil, nil)
			end,
		})
		assert(client:track("old_credential_request")); pending_response = true; client:flush()
		local complete = pending_response; eq(type(complete), "function", "old authenticated request is on wire")
		local old = client.token
		assert(client:set_consent(false)); assert(client:identify("replacement-user")); assert(client:set_consent(true))
		local replacement = client.token
		assert(replacement and replacement ~= old, "the new identity receipt minted a different credential")
		pending_response = nil; response_status = 401; complete()
		eq(client.token, replacement, "a stale response cannot invalidate the new identity credential")
		eq(client:snapshot().failed_batches, 1, "the old unauthorized response is still accounted")
		eq(client.in_flight_batch, nil, "the old unauthorized batch is settled")
	end },
	{ "successful_response_after_denial", function() settle_after_consent(false, true, false) end },
	{ "successful_response_after_regrant", function() settle_after_consent(true, true, false) end },
	{ "failed_response_after_regrant", function() settle_after_consent(true, false, false) end },
	{ "successful_response_settles_deferred_purge", function() settle_after_consent(true, true, true) end },
	{ "a_try_without_an_answer_sixteen_minutes_ago", function() restart_case(16, true, true) end },
	{ "a_try_without_an_answer_six_days_ago", function() restart_case(6 * 24 * 60, true, true) end },
	{ "a_try_without_an_answer_eight_days_ago", function() restart_case(8 * 24 * 60, true, false) end },
	{ "offline_two_hours", function() restart_case(120, false, true) end },
	{ "intake_eight_days", function() restart_case(8 * 24 * 60, false, false) end },
	{ "intake_seven_days_boundary", function() restart_case(7 * 24 * 60, false, false) end },
	{ "legacy_metadata_absent", function()
		local _, id = durable_subject(); spool_record().delivery_age = nil; survives_restart(id, 0, false)
	end },
	{ "clock_set_back_keeps_an_event", function()
		local _, id = durable_subject(); spool_record().delivery_age[id].intake_ms = now + 86400000; survives_restart(id, 0, true)
	end },
	{ "clock_set_back_keeps_an_event_already_tried", function()
		local client, id = durable_subject(); response_status = 0; client:flush(); eq(#requests, 1, "the try reached HTTP")
		now = now - 86400000; survives_restart(id, 0, true)
	end },
	{ "malformed_intake", function() malformed_clock("intake_ms", "yesterday") end },
	{ "live_queue_age_and_fresh_sibling", function()
		local client = fresh(); assert(client:track("old_member"))
		now = now + 8 * 86400000; assert(client:track("fresh_member")); client:flush()
		eq(#requests, 1, "one filtered batch sent")
		assert(not requests[1]:find("old_member", 1, true)); assert(requests[1]:find("fresh_member", 1, true))
		eq(client.stats.spool_expired, 1, "one expired member")
	end },
	-- A phone without free storage refuses every write.
	{ "a_storage_that_cannot_be_written_does_not_hold_the_events", function()
		local client, id = durable_subject()
		save_hook = function(name) if name:sub(-6) == "-spool" then return false end end
		response_status = 0; client:flush(); response_status = 202; client:flush()
		eq(#requests, 2, "both tries reach HTTP")
		assert(requests[1]:find(id, 1, true)); eq(requests[2], requests[1], "the same event under the same ID")
		assert(client:track("taken_without_storage")); client:flush()
		assert(requests[3]:find("taken_without_storage", 1, true), "new events leave too")
	end },
	{ "serialization_consent_change_refuses_http", function()
		local client = fresh(); assert(client:track("revoked_member"))
		encode_hook = function() assert(client:set_consent(false)); assert(client:set_consent(true)) end
		client:flush(); eq(#requests, 0, "revoked batch never reaches HTTP")
		assert(client:track("fresh_member")); client:flush()
		eq(#requests, 1, "new consent epoch can send fresh work")
		assert(not requests[1]:find("revoked_member", 1, true))
	end },

	{ "fractional_intake", function() malformed_clock("intake_ms", 1700000000000.5) end },
	{ "serialization_expiry_reencodes_survivor", function()
		local client = fresh(); assert(client:track("expired_serialized_member"))
		now = now + 6 * 86400000 + 23 * 3600000
		assert(client:track("surviving_serialized_member", { text = "exact\tbytes" }))
		encode_hook = function() now = now + 2 * 3600000 end
		client:flush(); eq(#requests, 1, "one rebuilt request reaches HTTP")
		assert(not requests[1]:find("expired_serialized_member", 1, true), "old encoded body was replaced")
		assert(requests[1]:find("surviving_serialized_member", 1, true), "eligible member survives rebuild")
		eq(client.stats.spool_expired, 1, "filtered member counted once")
	end },
	{ "http_unavailable_keeps_offline_budget", function()
		local client, id = durable_subject(); local saved = http; http = nil
		local ok = client:flush(); http = saved
		eq(ok, false, "missing transport remains failure")
		eq(#requests, 0, "unavailable HTTP never hands off")
		survives_restart(id, 120, true)
	end },
	{ "server_failure_keeps_the_event", function()
		local client, id = durable_subject(); response_status = 503; client:flush()
		eq(#requests, 1, "503 came from actual HTTP"); survives_restart(id, 16, true)
	end },
	{ "untyped_origin_errors_keep_and_retry_the_batch", function()
		for _, status in ipairs({ 404, 421 }) do
			local client, id = durable_subject()
			response_status, response_body = status, "origin unavailable"
			client:flush()
			eq(client.stats.last_error, "transient_" .. status, "origin errors use transport backoff")
			eq(#storage.load_spool(client.config), 1, "the first refusal keeps the durable event")
			assert(client:publish_deferred(), "automatic retries are paced")
			response_status, response_body = 202, nil
			client:flush()
			eq(requests[2], requests[1], "the retry preserves the original event IDs and bytes")
			eq(sent_headers[1].Connection, nil, "an ordinary native send pools connections")
			eq(sent_headers[2].Connection, "close", "a native retry asks the peer to retire its socket")
			eq(#storage.load_spool(client.config), 0, "success settles the durable event")
		end
	end },
	{ "application_404_is_terminal", function()
		local client = durable_subject()
		local refusal = { error = { code = "app_not_found", message = "synthetic refusal" } }
		response_status, response_body = 404, encode(refusal)
		response_documents[response_body] = refusal
		client:flush()
		eq(client.stats.last_error, "http_404:app_not_found", "a typed 404 is an application refusal")
		eq(#storage.load_spool(client.config), 0, "terminal response settles the spool")
		client:flush()
		eq(#requests, 1, "the refused batch is never retried")
	end },
}
local ran = 0
for _, case in ipairs(cases) do
	if not arg[1] or arg[1] == case[1] then case[2](); ran = ran + 1; print("PASS " .. case[1]) end
end
assert(ran > 0, "no retry-age case selected")
print("PASS " .. ran .. " analytics retry-age cases")
