-- A player who did not object: the host's declaration, its recording by the
-- service and the ordinary analytics it admits, separate from consent. Events
-- are taken from the declaration on. They wait, saved on the device, until the
-- service has recorded it, and a refusal deletes them.
local clock = require "shardpilot.clock"
local lifecycle = require "shardpilot.internal.lifecycle"
local id = require "shardpilot.id"
local sha256 = require "shardpilot.sha256"
local snapshot = require "shardpilot.non_objection"
local storage = require "shardpilot.storage"
local transport = require "shardpilot.transport"
local M = {}

local function actor(client)
	if client.config.token_provider and client.user_id then return client.user_id, "user_verified" end
	return client.anonymous_id, "anon"
end

local function eligible(client, operation, draining)
	local who, kind = actor(client)
	for _, receipt in ipairs(client.consent_outbox) do
		if receipt.actor_identifier == who and receipt.kind == kind
			and receipt.categories and receipt.categories.analytics == false then return false end
	end
	return client.initialized and (draining or (not client.closing and not client.non_objection_closing))
		and operation.generation == client.non_objection_generation
		and operation.user_id == client.user_id
		and client.consent_state == "unknown" and not client:outbox_write_held()
		and not client.consent_marker_unreadable
		and client.anonymous_id == operation.anonymous_id and who == operation.actor_identifier
		and kind == operation.kind and client.config.workspace_id == operation.workspace_id
		and client.config.app_id == operation.app_id and client.config.environment_id == operation.environment_id
end

-- The first half of a mark names the player in this environment, the second the
-- declaration. A "~" stands between them when nobody had asked the player's age.
local function player(client)
	local who, kind = actor(client)
	return sha256(table.concat({ client.config.environment_id, kind, who, client.anonymous_id, client.user_id or "" }, "\n")):sub(1, 16)
end

local function mark_of(client, declared)
	return player(client) .. (snapshot.age_not_asked(declared) and "~" or "") .. sha256(snapshot.key(declared)):sub(1, 16)
end

function M.mark(client)
	return client.non_objection_admission and client.non_objection_admission.mark
end

-- Whether this launch may send an event an earlier one saved under `mark`: with
-- the same declaration of the same player, with that player's grant, or with that
-- player's declaration as an adult when nobody had asked the age before.
function M.releases(client, mark)
	if client.consent_state == "granted" then return mark:sub(1, 16) == player(client) end
	local admission = client.non_objection_admission
	return mark == M.mark(client) or (admission ~= nil and not snapshot.age_not_asked(admission.snapshot)
		and mark:sub(1, 17) == admission.mark:sub(1, 16) .. "~")
end

-- When an event of this player happened, as the service is told. It takes an
-- event only when its time is later than the declaration, and both travel in
-- whole seconds. So the events of the declaration's own second, and those of a
-- clock that was set back behind it, carry the second after it.
function M.event_ms(client, ms)
	local admission = client.non_objection_admission
	return admission and math.max(ms, admission.from_ms) or ms
end

function M.waiting(client)
	local admission = client.non_objection_admission
	return admission ~= nil and not admission.acknowledged and client.consent_state ~= "granted"
end

local function answer(operation, ok, code, acknowledgement)
	local callback = operation.callback
	operation.callback = nil
	if callback then pcall(callback, ok, code, acknowledgement) end
end

local function finish(client, operation, ok, code, acknowledgement)
	if client.non_objection ~= operation then return end
	client.non_objection = nil
	operation.code = code
	local attempt = client.non_objection_attempt
	if attempt and attempt.operation == operation then
		client.non_objection_attempt = nil
		client.consent_send_in_flight, client.consent_in_flight_key = false, nil
	end
	if operation.idempotency_key and client.consent_deferral_armed_key == operation.idempotency_key then
		client.consent_retry_after_ms, client.consent_deferral_armed_key = nil, nil
		client.consent_backoff_attempt = 0
	end
	answer(operation, ok, code, acknowledgement)
end

-- keep_saved: the client stops, and what it saved waits for the next launch.
function M.revoke(client, keep_saved)
	if not client.non_objection_admission then return end
	client.non_objection_admission = nil
	if not keep_saved then lifecycle.origin_changed(client) end
	if client.consent_state ~= "granted" then client:discard_non_objection_events(keep_saved) end
end

-- The service refused the declaration, or the player is not eligible: its record
-- is forgotten and what waited goes, events an earlier launch saved included.
local function refused(client)
	storage.save_non_objection(client.config, nil)
	M.revoke(client)
	if client.non_objection_backlog and client.consent_state ~= "granted" then client:discard_non_objection_events() end
end

function M.admitted(client)
	local admission = client.non_objection_admission
	return admission ~= nil and eligible(client, admission, true)
end

local function retained(client, idempotency_key)
	for _, receipt in ipairs(client.consent_outbox) do
		if receipt.idempotency_key == idempotency_key then return true end
	end
	return false
end

function M.poll(client, reason, teardown)
	if client.non_objection_admission and (teardown or not M.admitted(client)) then M.revoke(client, teardown) end
	local operation = client.non_objection
	if not operation then return end
	reason = reason or operation.cancel_reason
	if operation.preparing then
		operation.cancel_reason = reason
		return
	end
	if not reason and not eligible(client, operation) then reason = "non_objection_superseded" end
	if not reason and not operation.answered and clock.unix_ms() >= operation.deadline_ms then
		-- The host has its answer; the recording goes on without it.
		operation.answered = true
		answer(operation, false, "non_objection_timeout")
		if client.non_objection ~= operation then return end
	end
	if not retained(client, operation.idempotency_key) and not operation.preparing then reason = reason or "non_objection_superseded" end
	if reason then finish(client, operation, false, reason) end
end

function M.active(client, receipt)
	return client.non_objection ~= nil and eligible(client, client.non_objection)
		and not client.non_objection.preparing
		and client.non_objection.idempotency_key == receipt.idempotency_key
end

function M.discard_undurable(client)
	if storage.consent_outbox_is_durable(client.config) then return end
	local keys = {}
	for _, receipt in ipairs(client.consent_outbox) do
		if receipt.admission_basis == "advisory_non_objection" then keys[#keys + 1] = receipt.idempotency_key end
	end
	if #keys == 0 then return end
	local ok, reason = storage.drop_consent_receipts(client.config, keys)
	client:record_outbox_op(ok, reason)
	client:diagnose({ scope = "non_objection", status = "dropped", code = "shutdown_undurable", count = #keys })
end

-- Takes up the next receipt of a call.
local function next_receipt(operation)
	local receipt = table.remove(operation.receipts, 1)
	if receipt then
		operation.idempotency_key, operation.decided_at = receipt.idempotency_key, receipt.decided_at
	end
	return receipt ~= nil
end

-- The admission of a call begins with its first receipt, or anew when the
-- service refused the receipt before.
local function admit(client, operation)
	if not client.non_objection_admission then
		local admission = {}
		for _, key in ipairs({ "actor_identifier", "kind", "anonymous_id", "user_id", "workspace_id", "app_id", "environment_id", "snapshot", "generation" }) do
			admission[key] = operation[key]
		end
		admission.mark = mark_of(client, operation.snapshot)
		-- The service keeps a recorded declaration, so an earlier launch's answer counts. This launch's receipt still goes out.
		admission.acknowledged = storage.load_non_objection(client.config) == admission.mark
		admission.from_ms = (clock.from_iso(operation.decided_at) or 0) + 1000
		client.non_objection_admission = admission
	end
	client:release_saved_events()
	if client:analytics_admitted() then
		lifecycle.admitted(client)
	end
end

function M.record(client, record, callback)
	local function refuse(code)
		if type(callback) == "function" then pcall(callback, false, code) end
		return false, code
	end
	if callback ~= nil and type(callback) ~= "function" then return false, "invalid_callback" end
	if not client.initialized or client.closing or client.non_objection_closing then return refuse("shutdown") end
	client.non_objection_generation = (client.non_objection_generation or 0) + 1
	local generation = client.non_objection_generation
	if client.non_objection and client.non_objection.preparing then
		M.revoke(client)
		return refuse("non_objection_pending")
	end
	local captured, err = snapshot.snapshot(record)
	-- The same declaration made again goes on with the same events. So does that of
	-- an adult whom nobody had asked before: the service keeps both records. Any
	-- other ends them.
	local admission = client.non_objection_admission
	if captured and admission and generation == client.non_objection_generation
		and (snapshot.equal(admission.snapshot, captured)
			or (snapshot.age_not_asked(admission.snapshot) and not snapshot.age_not_asked(captured))) then
		admission.generation, admission.snapshot = generation, captured
	else
		M.revoke(client)
	end
	if not captured then
		if client.non_objection then finish(client, client.non_objection, false, "non_objection_superseded") end
		return refuse(err)
	end
	M.poll(client)
	if generation ~= client.non_objection_generation then return refuse("non_objection_superseded") end
	if client.non_objection then return refuse("non_objection_pending") end
	local who, kind = actor(client)
	local operation = { actor_identifier = who, kind = kind, anonymous_id = client.anonymous_id, user_id = client.user_id,
		workspace_id = client.config.workspace_id, app_id = client.config.app_id,
		environment_id = client.config.environment_id, callback = callback, snapshot = captured, preparing = true,
		generation = generation,
		deadline_ms = clock.unix_ms() + client.config.http_timeout_seconds * 1000 }
	-- A declaration without the age is one of an installation, and a signed-in
	-- player is always asked.
	if not eligible(client, operation) or (kind ~= "anon" and snapshot.age_not_asked(captured)) then
		refused(client)
		return refuse("non_objection_ineligible")
	end
	client.non_objection = operation
	-- Recovery never reopens eligibility: only this fresh matching host call
	-- reattaches a retained record, preserving its decision time and retry key.
	client:retry_consent_outbox_persist()
	local own, earlier
	for _, receipt in ipairs(client.consent_outbox) do
		if receipt.actor_identifier == who and receipt.kind == kind
			and receipt.anonymous_id == client.anonymous_id
			and receipt.workspace_id == operation.workspace_id and receipt.app_id == operation.app_id
			and receipt.environment_id == operation.environment_id then
			local declared = snapshot.from_receipt(receipt)
			if snapshot.equal(declared, captured) then own = own or receipt
			elseif snapshot.age_not_asked(declared) and not snapshot.age_not_asked(captured) then earlier = receipt end
		end
	end
	if not own then
		local receipt = assert(snapshot.snapshot(captured))
		for _, key in ipairs({ "actor_identifier", "kind", "anonymous_id", "workspace_id", "app_id", "environment_id" }) do
			receipt[key] = operation[key]
		end
		receipt.admission_basis, receipt.purpose = "advisory_non_objection", "analytics"
		receipt.decided_at, receipt.idempotency_key = clock.iso_utc(), id.uuid_v7()
		local ok, reason, evicted = storage.append_consent_receipt(client.config, receipt)
		if not client:record_outbox_op(ok, reason, evicted) then
			finish(client, operation, false, reason); return false, reason
		end
		own = receipt
	end
	if client.consent_outbox_dirty then
		finish(client, operation, false, "consent_outbox_write_failed"); return false, "consent_outbox_write_failed"
	end
	-- The service counts an event on a declaration that was made before it. So what
	-- was taken before the age was known needs the record that nobody had asked it,
	-- and that one goes first if it still waits. When a full outbox has given it up,
	-- only the same record of an earlier launch covers that; else it ends here.
	operation.receipts = { own }
	if earlier and retained(client, earlier.idempotency_key) then
		table.insert(operation.receipts, 1, earlier)
	elseif earlier and storage.load_non_objection(client.config) ~= mark_of(client, snapshot.from_receipt(earlier)) then
		refused(client)
	end
	next_receipt(operation)
	operation.preparing = nil
	M.poll(client)
	if client.non_objection ~= operation then return false, operation.code or "non_objection_superseded" end
	admit(client, operation)
	client:try_send_consent_outbox()
	return true
end

function M.send(client, receipt)
	local operation = client.non_objection
	if not M.active(client, receipt) then return false end
	local credential_available = client:can_publish()
	M.poll(client) -- A synchronous mint can cross the deadline or change identity.
	if not credential_available or client.non_objection ~= operation or not M.active(client, receipt) then return false end
	local wire = assert(snapshot.from_receipt(receipt))
	for _, key in ipairs({ "actor_identifier", "kind", "decided_at", "idempotency_key", "admission_basis", "purpose" }) do
		wire[key] = receipt[key]
	end
	wire.workspace_key, wire.app_key, wire.environment_key = receipt.workspace_id, receipt.app_id, receipt.environment_id
	local attempt = { operation = operation }
	client.non_objection_attempt = attempt
	client.consent_send_in_flight, client.consent_in_flight_key = true, receipt.idempotency_key
	transport.send_consent(client.config, client.token, wire, function(ok, err, unauthorized, retryable, response, retry_after)
		if attempt.answered then return end
		attempt.answered = true
		M.poll(client)
		if client.non_objection_attempt ~= attempt then return end
		client.non_objection_attempt = nil
		client.consent_send_in_flight, client.consent_in_flight_key = false, nil
		local acknowledgement
		if ok then
			local decoded_ok, decoded = pcall(function() return json.decode(response.response) end)
			acknowledgement = decoded_ok and snapshot.response(decoded) or nil
			if not acknowledgement then ok, err, retryable = false, "non_objection_response_invalid", false end
		end
		M.poll(client)
		if client.non_objection ~= operation then return end
		if unauthorized and not client.config.token_provider then retryable = false end
		-- The service sees the player in another place now, or cannot tell the place.
		if err == "http_403" and transport.is_forbidden_for(response.response, "age_evidence_class", "age_question_required") then
			err = "age_question_required"
		end
		if ok or not retryable then
			local admission = client.non_objection_admission
			if ok and admission then
				if not admission.acknowledged then
					admission.acknowledged = true
					client:wake_pending_publish_work()
				end
				storage.save_non_objection(client.config, mark_of(client, wire))
			elseif not ok then
				refused(client)
			end
			-- The call is about its last receipt. When the service refused the one before
			-- it, the events of the adult begin anew.
			local more = next_receipt(operation)
			client:remove_consent_receipt(receipt.idempotency_key)
			if not more then finish(client, operation, ok, err, acknowledgement)
			elseif not ok then admit(client, operation) end
			if not ok then client:diagnose({ scope = "non_objection", status = "dropped", code = err }) end
			client:try_send_consent_outbox()
			return
		end
		if unauthorized then client.token, client.token_expires_at_ms = nil, nil end
		if retry_after and retry_after > 0 then client:defer_consent(retry_after)
		else client:defer_consent_backoff() end
		client.consent_deferral_armed_key = receipt.idempotency_key
	end, function()
		M.poll(client) -- Encoding can call a synchronous host bridge too.
		if client.non_objection_attempt == attempt and M.active(client, receipt) then return wire end
	end)
	return true
end

return M
