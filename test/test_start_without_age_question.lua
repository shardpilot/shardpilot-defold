package.path = "./?.lua;./?/init.lua;" .. package.path

-- A START WITHOUT THE AGE QUESTION. In some places a game may start at once. It declares
-- that nobody asked the player's age, and an adult age that the player tells later costs
-- nothing that was taken before. The scenes drive the public calls of the SDK through its
-- real transport and storage; the service and the disk are played here.

socket = { now = 1000, gettime = function() return socket.now end }
sys = { get_sys_info = function() return { system_name = "Linux" } end }
window = { WINDOW_EVENT_ICONIFIED = 1, WINDOW_EVENT_DEICONIFIED = 2, WINDOW_EVENT_FOCUS_LOST = 3, WINDOW_EVENT_FOCUS_GAINED = 4 }

-- JSON, enough for the bodies of these scenes. A null is dropped, as the engine does.
local function encode(value)
	if type(value) ~= "table" then
		if type(value) == "string" then
			return '"' .. value:gsub('[\\"]', "\\%0"):gsub("\n", "\\n") .. '"'
		end
		return tostring(value)
	end
	local parts, keys = {}, {}
	for key in pairs(value) do keys[#keys + 1] = key end
	if #keys == #value then
		for i = 1, #value do parts[i] = encode(value[i]) end
		return "[" .. table.concat(parts, ",") .. "]"
	end
	table.sort(keys)
	for i, key in ipairs(keys) do parts[i] = encode(key) .. ":" .. encode(value[key]) end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function decode(text)
	local at = 1
	local function skip() at = text:find("[^ \t\r\n]", at) or #text + 1 end
	local value
	local function quoted()
		local out = {}
		at = at + 1
		while text:sub(at, at) ~= '"' do
			local char = text:sub(at, at)
			assert(char ~= "", "unterminated string")
			if char == "\\" then
				at = at + 1
				char = text:sub(at, at)
				char = char == "n" and "\n" or char == "t" and "\t" or char == "r" and "\r" or char
			end
			out[#out + 1] = char
			at = at + 1
		end
		at = at + 1
		return table.concat(out)
	end
	local function members(close, one)
		local out = {}
		at = at + 1
		skip()
		while text:sub(at, at) ~= close do
			one(out)
			skip()
			if text:sub(at, at) == "," then at = at + 1 end
			skip()
		end
		at = at + 1
		return out
	end
	function value()
		skip()
		local char = text:sub(at, at)
		if char == "{" then
			return members("}", function(out)
				local key = quoted()
				skip()
				assert(text:sub(at, at) == ":", "a colon")
				at = at + 1
				out[key] = value()
			end)
		elseif char == "[" then
			return members("]", function(out) out[#out + 1] = value() end)
		elseif char == '"' then
			return quoted()
		end
		local word = assert(text:match("^[%w%.%+%-]+", at), "a value at " .. at)
		at = at + #word
		if word == "null" then return nil end
		if word == "true" or word == "false" then return word == "true" end
		return assert(tonumber(word), word)
	end
	return value()
end
json = { encode = encode, decode = decode }

local clock, ids = require "shardpilot.clock", require "shardpilot.id"
local consent_policy = require "shardpilot.consent_policy"
local gameplay = require "shardpilot.gameplay"
local inspect = require "test.inspect_client"
local lifecycle = require "shardpilot.internal.lifecycle"
local platform = require "shardpilot.platform"
local sdk = require "shardpilot.sdk"
local storage = require "shardpilot.storage"

local function read(path)
	local file = assert(io.open(path, "rb"))
	local text = file:read("*a")
	file:close()
	return text
end

local function copy(value)
	if type(value) ~= "table" then return value end
	local out = {}
	for key, item in pairs(value) do out[key] = copy(item) end
	return out
end

local function same(got, expected, label)
	if type(got) == "table" then got = encode(got) end
	if type(expected) == "table" then expected = encode(expected) end
	if got ~= expected then
		error((label or "values") .. ": expected " .. tostring(expected) .. ", got " .. tostring(got), 2)
	end
end

local CONTRACT = decode(read("test/golden/advisory-non-objection.not-asked.v1.json"))
local RULES = decode(read("test/golden/age-ads-rules-v3.json"))
local RECORDED = CONTRACT.golden.response

local function not_asked(change)
	local request, record = decode(CONTRACT.golden.request), {}
	for _, key in ipairs({ "advisory", "age_evidence_class", "attestation", "notice_version", "notice_locale", "policy_version" }) do
		record[key] = request[key]
	end
	for key, value in pairs(change or {}) do record[key] = value end
	return record
end

-- The same player in the same place, who has told an adult age.
local function adult(change)
	local record = not_asked(change)
	record.age_evidence_class, record.attestation.eligible = "eligible_adult", true
	return record
end

local function refusal(field, code)
	return encode({ error = { code = "forbidden", message = "refused", details = { { field = field, code = code } } } })
end
local ASK_THE_AGE = refusal("age_evidence_class", "age_question_required")

-- ONE DEVICE. `launch` starts the game on it, `kill` ends the game without a word. Batches of
-- events are answered at once and a declaration waits for `answer`.
local last
local function new_device(options)
	local device = { files = {}, requests = {}, delivered = {}, waiting = {}, disk = true, network = true, issues = {} }
	if last and last.client then storage.release_scope(last.client.storage_claim) end
	last = device
	storage.reset()
	sys.get_save_file = function(app, name) return app .. "/" .. name end
	sys.save = function(path, record)
		if not device.disk or (device.broken and path:find(device.broken, 1, true)) then return false end
		device.files[path] = copy(record)
		return true
	end
	sys.load = function(path) return copy(device.files[path]) or {} end
	http = { request = function(url, _, callback, headers, body)
		local request = { url = url, headers = headers, body = body, wire = body and decode(body), callback = callback }
		device.requests[#device.requests + 1] = request
		if not url:find("/v1/events:batch", 1, true) then
			device.waiting[#device.waiting + 1] = request
		elseif not device.network then
			callback(nil, nil, { status = 0, response = "" })
		else
			for _, event in ipairs(request.wire.events) do device.delivered[#device.delivered + 1] = event end
			callback(nil, nil, { status = 202, response = encode({ accepted = #request.wire.events }) })
		end
	end }
	local config = { ingest_url = "https://ingest.example", publishable_key = "sp_ingest_publishable_key", workspace_key = "ws_1",
		app_key = "app_1", environment_key = "env_1", app_version = "1.0.0", platform = "android", anonymous_id = "player-1",
		spool_enabled = true, request_compression_enabled = false, flush_interval_seconds = 9999, batch_size = 100, buffer_size = 100,
		http_timeout_seconds = 30, diagnostics = function(issue) device.issues[#device.issues + 1] = issue end }
	local function set(changes)
		for key, value in pairs(changes or {}) do
			if value == "none" then config[key] = nil else config[key] = value end
		end
	end
	set(options)

	function device.launch(changes)
		set(changes)
		local game = assert(sdk.new(config))
		device.game, device.client = game, lifecycle.resolve(game)
		return game
	end
	function device.kill()
		device.waiting = {}
		storage.release_scope(device.client.storage_claim)
		storage.reset()
		socket.now = socket.now + 60
	end
	-- Declares, and returns the answers that the game gets.
	function device.declare(record)
		local answers = {}
		answers.accepted, answers.refusal = device.game:record_non_objection(record, function(ok, code)
			answers[#answers + 1] = { ok, code }
		end)
		return answers
	end
	-- The declaration that waits for the service, and its answer.
	function device.asked()
		return device.waiting[#device.waiting]
	end
	function device.answer(status, body)
		local request = assert(table.remove(device.waiting), "no declaration waits")
		request.callback(nil, nil, { status = status or 200, response = body or RECORDED })
	end
	-- What reached the service since the last look, in order.
	function device.names()
		local out = {}
		for _, event in ipairs(device.delivered) do
			if event.event_name ~= "perf_summary" then out[#out + 1] = event.event_name:gsub("^app%.", "") end
		end
		device.delivered = {}
		return table.concat(out, " ")
	end
	function device.flush()
		device.game:flush(10)
		device.game:update(0)
		return device.names()
	end
	function device.on_disk(text)
		return encode(device.files):find(text, 1, true) ~= nil
	end
	function device.saved(name)
		for _, record in pairs(device.files) do
			for _, event in ipairs(type(record.events) == "table" and record.events or {}) do
				if event.event_name == name then return event end
			end
		end
	end
	function device.dropped(code)
		for _, issue in ipairs(device.issues) do
			if issue.scope == "non_objection" and issue.code == code then return true end
		end
		return false
	end
	return device
end

local function settled(answers, ok, code)
	assert(#answers == 1, "one answer, got " .. #answers)
	same(tostring(answers[1][1]) .. " " .. tostring(answers[1][2]), tostring(ok) .. " " .. tostring(code), "the answer to the game")
end

local passed, failures = 0, {}
local ONLY = os.getenv("SCENE")
local function scene(name, run)
	if ONLY and not name:find(ONLY, 1, true) then return end
	socket.now = 1789905600
	local iso, uuid = clock.iso_utc, ids.uuid_v7
	local ok, err = pcall(run)
	clock.iso_utc, ids.uuid_v7 = iso, uuid
	print((ok and "PASS " or "FAIL ") .. name .. (ok and "" or ": " .. tostring(err)))
	if ok then passed = passed + 1 else failures[#failures + 1] = name end
end

-- THE DECLARATION ------------------------------------------------------------------------

scene("a game can ask the SDK for this start", function()
	same(sdk.supports("start_without_age_question"), true)
	same(sdk.supports("start_without_the_age"), false)
end)

local function token(callback) callback("client-token", (socket.now + 3600) * 1000) end
for mode, options in pairs({
	["with a publishable key"] = {},
	["with a publishable key and a user"] = { user = "host-user" },
	["with a token provider and nobody signed in"] = { publishable_key = "none", token_provider = token },
	["with both and nobody signed in"] = { token_provider = token, app_url = "https://config.example" },
}) do
	scene("the service gets the contract's declaration for the installation " .. mode, function()
		local golden = decode(CONTRACT.golden.request)
		local user = options.user
		options.user = nil
		local device = new_device(options)
		local game = device.launch({ workspace_key = golden.workspace_key, app_key = golden.app_key,
			environment_key = golden.environment_key, anonymous_id = golden.actor_identifier })
		if user then assert(game:identify(user)) end
		clock.iso_utc = function() return golden.decided_at end
		ids.uuid_v7 = function() return golden.idempotency_key end
		local answers = device.declare(not_asked())
		same(answers.accepted, true, tostring(answers.refusal))
		assert(device.asked().url == "https://ingest.example" .. CONTRACT.path, device.asked().url)
		same(device.asked().wire, golden, "the request")
		device.answer()
		settled(answers, true)
		assert(game:track("without_the_question"))
		same(game:get_consent_state(), "unknown")
	end)
end

-- Two closed forms, each taken whole or refused. The second one claims nothing about the age.
for label, change in pairs({
	["eligible true"] = function(record) record.attestation.eligible = true end,
	["eligible false"] = function(record) record.attestation.eligible = false end,
	["no notice"] = function(record) record.attestation.notice_provided = false end,
	["no objection offered"] = function(record) record.attestation.free_simple_objection_provided = nil end,
	["an objection"] = function(record) record.attestation.did_not_object = false end,
	["an adult without eligible"] = function(record) record.age_evidence_class = "eligible_adult" end,
	["an unknown class"] = function(record) record.age_evidence_class = "unknown" end,
	["no class"] = function(record) record.age_evidence_class = nil end,
	["an age"] = function(record) record.age = 17 end,
	["a kind"] = function(record) record.kind = "anon" end,
}) do
	scene("a declaration that nobody asked the age is refused with " .. label, function()
		local device, record = new_device(), not_asked()
		local game = device.launch()
		change(record)
		local answers = device.declare(record)
		same(answers.accepted, false)
		settled(answers, false, "non_objection_invalid")
		same(#device.requests, 0)
		same(game:track("refused"), false)
	end)
end

scene("a signed-in player is always asked", function()
	local device = new_device({ publishable_key = "none", token_provider = token })
	local game = device.launch()
	local before = device.declare(not_asked())
	assert(game:track("before_the_sign_in") and game:identify("player@host"))
	settled(before, false, "non_objection_superseded")
	device.waiting = {}
	local sent = #device.requests
	settled(device.declare(not_asked()), false, "non_objection_ineligible")
	same(#device.requests, sent, "nothing is asked of the service")
	same(game:track("refused"), false)
	local answers = device.declare(adult())
	same(device.asked().wire.kind .. " " .. device.asked().wire.age_evidence_class, "user_verified eligible_adult")
	device.answer()
	settled(answers, true)
	assert(game:track("adult"))
	same(device.flush(), "session_started adult")
end)

-- The service sees the player in another place now, or cannot tell the place.
for label, case in pairs({
	["the service asks for the age"] = { ASK_THE_AGE, "age_question_required" },
	["another reason for the age"] = { refusal("age_evidence_class", "invalid"), "http_403" },
	["the code of another field"] = { refusal("admission_basis", "age_question_required"), "http_403" },
	["two reasons"] = { (ASK_THE_AGE:gsub("%}%]", '},{"code":"x","field":"y"}]')), "http_403" },
	["a second reason that is null"] = { (ASK_THE_AGE:gsub("%}%]", "},null]")), "http_403" },
	["a body that is no JSON"] = { "forbidden", "http_403" },
	["another status with the same body"] = { ASK_THE_AGE, "http_400", 400 },
}) do
	scene("a refusal ends what waited: " .. label, function()
		local device = new_device()
		local game = device.launch()
		local answers = device.declare(not_asked())
		assert(game:track("taken") and game:persist() and device.on_disk("taken"))
		device.answer(case[3] or 403, case[1])
		settled(answers, false, case[2])
		assert(device.dropped(case[2]), "the diagnostics name the reason")
		same(game:track("without_a_record"), false)
		assert(not device.on_disk("taken"), "it is deleted from the disk too")
		-- The game asks, and the player is an adult.
		answers = device.declare(adult())
		same(device.asked().wire.age_evidence_class, "eligible_adult")
		device.answer()
		settled(answers, true)
		assert(game:track("adult"))
		same(device.flush(), "session_started adult")
		same(#device.waiting, 0)
	end)
end

-- AN ADULT AGE THAT THE PLAYER TELLS LATER ----------------------------------------------

-- The service counts an event on a declaration that was made before it, so what was taken
-- before the age was known needs the first record.
for _, first in ipairs({ "recorded", "waits", "refused", "adult_refused" }) do
	scene("an adult age told later keeps what was taken: the first record " .. first, function()
		local device = new_device()
		local game = device.launch()
		local waits = first == "waits" or first == "refused"
		local earlier = device.declare(not_asked())
		local key = device.asked().wire.idempotency_key
		if not waits then
			device.answer()
			settled(earlier, true)
		end
		assert(game:session_start())
		local session = game:get_session_id()
		assert(game:track("before") and game:track_ad_impression_revenue("impression", "network", 4200, "USD"))
		socket.now = socket.now + 5

		local answers = device.declare(adult())
		same(answers.accepted, true)
		assert(game:track("between"))
		if waits then
			settled(earlier, false, "non_objection_superseded")
			same(device.asked().wire.idempotency_key, key, "the first record is still on its way, so it goes first")
			same(device.flush(), "")
			device.answer(first == "refused" and 403 or 200, first == "refused" and ASK_THE_AGE or nil)
		end
		same(device.asked().wire.age_evidence_class, "eligible_adult")
		assert(device.asked().wire.idempotency_key ~= key)
		same(#answers, 0, "the call is about the record of the adult")
		same(game:get_session_id() == session, first ~= "refused", "the open session goes on")
		local taken = "session_started before ad_impression_revenue between"
		same(device.flush(), first == "refused" and "" or taken, "the first record covers them")

		device.answer(first == "adult_refused" and 403 or 200, first == "adult_refused" and refusal("admission_basis", "x") or nil)
		settled(answers, first ~= "adult_refused", first == "adult_refused" and "http_403" or nil)
		same(game:track("after"), first ~= "adult_refused")
		same(device.flush(), ({ refused = "session_started after", adult_refused = "" })[first] or "after")
		-- The request that the second call replaced is answered last, and says nothing new.
		same(#device.waiting, waits and 1 or 0)
		if waits then device.answer(403, ASK_THE_AGE) end
		same(game:track("goes_on"), first ~= "adult_refused")
		same(#device.client.consent_outbox, 0)
	end)
end

-- Two notices were shown and neither record had an answer. What waits was taken under the
-- second one, so that one goes first, and the other stays on the device.
scene("the last unanswered record goes first", function()
	local device = new_device()
	local game = device.launch()
	device.declare(not_asked())
	assert(game:track("under_the_first_notice"))
	device.declare(not_asked({ notice_version = "notice-2" }))
	same(device.asked().wire.notice_version, "notice-2", "a new notice needs no record of the old one")
	assert(game:track("under_the_second"))
	device.kill()
	device.launch()
	device.declare(adult({ notice_version = "notice-3" }))
	local asked = {}
	while #device.waiting > 0 do
		asked[#asked + 1] = device.asked().wire.notice_version .. " " .. device.asked().wire.age_evidence_class
		device.answer()
	end
	same(table.concat(asked, ", "), "notice-2 not_asked, notice-3 eligible_adult")
end)

-- The events carry the time of their own call: none is held back to the time of the adult's
-- record, and after a refusal of the first one none is earlier than the adult's.
for _, refused in ipairs({ false, true }) do
	scene("events keep their time when the adult is declared, first record refused " .. tostring(refused), function()
		local device = new_device()
		local game = device.launch()
		device.declare(not_asked())
		local declared = device.asked().wire.decided_at
		socket.now = socket.now + 10
		device.declare(adult())
		assert(game:track("same_second"))
		device.answer(refused and 403 or 200, refused and ASK_THE_AGE or nil)
		local as_adult = device.asked().wire.decided_at
		same(clock.from_iso(as_adult) - clock.from_iso(declared), 10000)
		assert(game:track("after_the_answer"))
		device.answer()
		game:flush(10)
		for _, event in ipairs(device.delivered) do
			same(clock.from_iso(event.event_ts) - clock.from_iso(declared), refused and 11000 or 10000, event.event_name)
		end
		same(#device.delivered, 2, refused and "the new session and its event" or "both events")
	end)
end

-- Only the step from "nobody asked" to "adult" goes on.
for label, steps in pairs({
	["another notice for the adult"] = { not_asked, adult, function() return adult({ notice_version = "notice-2" }) end },
	["another notice without the age"] = { not_asked, not_asked, function() return not_asked({ notice_version = "notice-2" }) end },
	["back from the adult"] = { not_asked, adult, not_asked },
}) do
	scene("any other change ends what waited: " .. label, function()
		local device = new_device()
		local game = device.launch()
		for i, declaration in ipairs(steps) do
			local answers = device.declare(declaration())
			device.answer()
			settled(answers, true)
			assert(game:track("declared_" .. i))
			if i == 1 then same(device.flush(), "declared_1") end
		end
		same(device.flush(), "session_started declared_3")
	end)
end

-- The adult's receipt cannot be saved. The game hears it and calls again later, and what was
-- taken before is still there.
scene("an adult's receipt that cannot be saved costs nothing", function()
	local device = new_device()
	local game = device.launch()
	device.declare(not_asked())
	device.answer()
	assert(game:track("before"))
	device.broken = "consent-outbox"
	local answers = device.declare(adult())
	same(answers.accepted, false)
	settled(answers, false, "consent_outbox_write_failed")
	same(#device.waiting, 0)
	device.broken = nil
	answers = device.declare(adult())
	same(device.asked().wire.age_evidence_class, "eligible_adult")
	device.answer()
	settled(answers, true)
	assert(game:track("after"))
	same(device.flush(), "before after")
end)

-- The decisions of players must not be lost, so an outbox full of them has room for one
-- declaration: that of the adult. Nothing covers then what was taken under the first one,
-- as after a refusal, unless an earlier launch recorded the same.
for _, case in ipairs({ "in this launch", "in an earlier launch", "but the service has the same from an earlier launch" }) do
	scene("a full outbox gives up the first record, made " .. case, function()
		local device = new_device()
		local game = device.launch()
		local covered = case:find("the same", 1, true) ~= nil
		local function full()
			for i = 1, storage.max_consent_outbox_entries - 1 do
				assert(storage.append_consent_receipt(device.client.config, { workspace_id = "ws_1", app_id = "app_1", environment_id = "env_1",
					actor_identifier = "another", kind = "user_verified", anonymous_id = "another", decided_at = "2026-10-22T12:00:00Z",
					idempotency_key = "denial-" .. i, categories = { analytics = false } }))
			end
		end
		device.declare(not_asked())
		if covered then
			device.answer()
			device.kill()
			game = device.launch()
			device.declare(not_asked())
		end
		local first = device.asked().wire.idempotency_key
		assert(game:session_start() and game:track("before") and game:persist())
		full()
		if case == "in an earlier launch" then
			device.kill()
			game = device.launch()
		end
		device.waiting = {}
		local answers = device.declare(adult())
		same(answers.accepted, true)
		for _, receipt in ipairs(device.client.consent_outbox) do assert(receipt.idempotency_key ~= first) end
		same(device.on_disk("before"), covered)
		assert(game:track("after"))
		same(device.flush(), covered and "session_started before after" or "")
		same(device.asked().wire.age_evidence_class, "eligible_adult")
		local declared = clock.from_iso(device.asked().wire.decided_at)
		device.answer()
		settled(answers, true)
		if not covered then
			game:flush(10)
			for _, event in ipairs(device.delivered) do assert(clock.from_iso(event.event_ts) > declared, event.event_name) end
			same(device.names():gsub("^session_started ", ""), "after")
		end
	end)
end

-- The service is slow: the game gets its answer in time, and the SDK goes on with both.
scene("both records go out after the game got its answer", function()
	local device = new_device()
	local game = device.launch()
	device.declare(not_asked())
	local answers = device.declare(adult())
	assert(game:track("waits"))
	device.answer(503, "")
	socket.now = socket.now + 31
	game:update(1)
	settled(answers, false, "non_objection_timeout")
	same(device.asked().wire.age_evidence_class, "not_asked")
	device.answer(503, "")
	for _ = 1, 5 do socket.now = socket.now + 1 game:update(1) end
	device.answer()
	same(device.asked().wire.age_evidence_class, "eligible_adult", "the wait of the first one is over with it")
	device.answer()
	settled(answers, false, "non_objection_timeout")
	same(device.flush(), "waits")
	same(#device.client.consent_outbox, 0)
end)

-- THE GAME WAS CLOSED IN BETWEEN ----------------------------------------------------------

for case, expected in pairs({
	["the first record had no answer"] = { unanswered = true, second = adult, kept = true },
	["the first record had its answer"] = { second = adult, kept = true },
	["the adult was told with another notice"] = { second = function() return adult({ notice_version = "notice-2" }) end, kept = true },
	["nobody asks again"] = { second = not_asked, kept = true },
	["another notice"] = { second = function() return not_asked({ notice_version = "notice-2" }) end },
	["another player"] = { second = adult, anonymous_id = "player-2" },
	["back from the adult"] = { first = adult, second = not_asked },
}) do
	scene("what an earlier launch saved: " .. case, function()
		local device = new_device()
		local game = device.launch()
		device.declare((expected.first or not_asked)())
		local receipt = device.asked().body
		if not expected.unanswered then device.answer() end
		device.network = false
		assert(game:track("launch_one"))
		if not expected.unanswered then device.flush() end
		assert(game:persist())
		local saved = device.saved("launch_one")
		local id, time = saved.event_id, saved.event_ts
		device.kill()

		device.network = true
		game = device.launch({ anonymous_id = expected.anonymous_id })
		assert(device.on_disk("launch_one"), "it waits for this launch's declaration")
		local answers = device.declare(expected.second())
		assert(game:track("launch_two"))
		if expected.unanswered then
			same(device.asked().body, receipt, "the first record goes first when the service does not have it yet")
			same(device.flush(), "")
			device.answer()
		end
		same(device.asked().wire.age_evidence_class, expected.second().age_evidence_class)
		device.answer()
		settled(answers, true)
		game:flush(10)
		game:update(1)
		local kept = 0
		for _, event in ipairs(device.delivered) do
			if event.event_name == "launch_one" then
				kept = kept + 1
				same(event.event_id .. " " .. event.event_ts, id .. " " .. time)
			end
		end
		same(kept, expected.kept and 1 or 0, "events of the earlier launch")
		same(select(2, encode(device.delivered):gsub("launch_two", "")), 1)
		assert(not device.on_disk("launch_one"))
	end)
end

scene("a grant of the player covers what was taken without the question", function()
	local device = new_device()
	local game = device.launch()
	device.declare(not_asked())
	assert(game:track("launch_one") and game:persist())
	device.kill()
	game = device.launch()
	assert(game:set_consent(true))
	device.answer(200, '{"recorded":true}')
	same(device.flush(), "launch_one")
end)

-- The first record goes first in the next launch too, and its refusal ends what it covered.
scene("a refused first record of an earlier launch", function()
	local device = new_device()
	local game = device.launch()
	device.declare(not_asked())
	assert(game:track("launch_one") and game:persist())
	device.kill()
	game = device.launch()
	local answers = device.declare(adult())
	assert(game:track("before_the_answer") and game:persist())
	device.answer(403, ASK_THE_AGE)
	assert(not device.on_disk("launch_one") and not device.on_disk("before_the_answer"))
	assert(game:track("adult"))
	same(device.flush(), "")
	device.answer()
	settled(answers, true)
	same(device.flush(), "session_started adult")
end)

-- What the adult's launch took and could not send belongs to the same player: the next
-- launch sends it, declared as an adult.
scene("the launch after the one that told the age", function()
	local device = new_device()
	local game = device.launch()
	device.declare(not_asked())
	device.answer()
	device.declare(adult())
	device.answer()
	device.network = false
	assert(game:track("as_an_adult") and game:persist())
	device.kill()
	device.network = true
	game = device.launch()
	device.declare(adult())
	assert(game:track("next_launch"))
	same(device.flush(), "as_an_adult next_launch", "the service has the record of the adult")
end)

-- A later launch goes on with the record that the service has, and with that one only.
for known, expected in pairs({
	["nobody was asked"] = { second = not_asked, sends = true },
	["the adult"] = { second = adult, told = true, answered = true, sends = true },
	["the adult without an answer"] = { second = adult, told = true },
	["the adult, declared as not asked"] = { second = not_asked, told = true, answered = true },
}) do
	scene("a later launch knows the record of the service: " .. known, function()
		local device = new_device()
		device.launch()
		device.declare(not_asked())
		device.answer()
		if expected.told then
			device.declare(adult())
			if expected.answered then device.answer() end
		end
		device.kill()
		local game = device.launch()
		device.declare(expected.second())
		assert(game:track("launch_two"))
		same(device.flush(), expected.sends and "launch_two" or "", "only a declaration that the service has sends at once")
	end)
end

-- ROUNDS, TUTORIALS AND RESOURCES ----------------------------------------------------------

for _, first in ipairs({ "recorded", "waits" }) do
	scene("rounds, tutorials and sums go on when the age is told, the first record " .. first, function()
		local device = new_device()
		local game = device.launch()
		local play = gameplay.new(game)
		device.declare(not_asked())
		if first == "recorded" then device.answer() end
		assert(game:session_start())
		local round, tutorial = play:start_progression("level", "one"), game:start_tutorial("intro")
		assert(tutorial:step("move", 1) and play:earn("coins", 5, "loot"))
		socket.now = socket.now + 5
		device.declare(adult())
		assert(play:earn("coins", 7, "loot") and tutorial:complete() and round:finish("success"))
		if first == "waits" then device.answer() end
		device.answer()
		socket.now = socket.now + 61
		game:update(0)
		game:flush(10)
		local session = device.delivered[1].session_id
		for _, event in ipairs(device.delivered) do
			same(event.session_id, session, event.event_name)
			if event.event_name == "economy_tx" then same(event.props.amount .. " in " .. event.props.count, "12 in 2") end
		end
		same(device.names(), "session_started progression_start tutorial_start tutorial_step_complete tutorial_complete progression_end economy_tx")
	end)
end

-- A start that waits for room in a full queue is sent as it was called.
scene("a start that waits for room goes on when the age is told", function()
	local device = new_device({ buffer_size = 2, batch_size = 2 })
	local game = device.launch()
	local play = gameplay.new(game)
	device.declare(not_asked())
	assert(game:session_start() and game:track("fills_the_queue"))
	local round, reason = play:start_progression("level", "one")
	same(reason, "queue_full")
	device.declare(adult())
	device.answer()
	device.answer()
	for _ = 1, 3 do game:flush(10) game:update(0) end
	assert(round:finish("success"))
	for _ = 1, 3 do game:flush(10) game:update(0) end
	same(device.names(), "session_started fills_the_queue progression_start progression_end")
end)

-- What was begun before the first declaration starts once, in the session that the game opens.
for _, told in ipairs({ "before the session", "after it", "after a refusal" }) do
	scene("a late start and an adult age told " .. told, function()
		local device = new_device()
		local game = device.launch()
		local play = gameplay.new(game)
		local round, reason = play:start_progression("level", "one")
		same(reason, "consent_pending")
		device.declare(not_asked())
		if told == "after it" then assert(game:session_start()) end
		device.declare(adult())
		device.answer(told == "after a refusal" and 403 or 200, told == "after a refusal" and ASK_THE_AGE or nil)
		device.answer()
		if told ~= "after it" then assert(game:session_start()) end
		game:update(0)
		assert(round:finish("success"))
		game:flush(10)
		local late = 0
		for _, event in ipairs(device.delivered) do
			if event.event_name == "progression_start" and event.props.late == true then late = late + 1 end
		end
		same(late, 1)
		same(device.names(), "session_started progression_start progression_end")
	end)
end

-- It waits a minute for that session from the declaration on. The answers of the service do
-- not make it wait longer.
scene("the answer to the first record does not prolong a late start's wait", function()
	local device = new_device()
	local game = device.launch({ http_timeout_seconds = 30 })
	local round = gameplay.new(game):start_progression("level", "one")
	device.declare(not_asked())
	device.declare(adult())
	game:update(40)
	device.answer()
	game:update(19)
	same(game:get_session_id(), nil)
	game:update(2)
	assert(game:get_session_id() ~= nil and round:finish("success"))
	device.answer()
	game:flush(10)
	assert((" " .. device.names() .. " "):find(" progression_start progression_end ", 1, true))
end)

scene("a round and a tutorial go on in the next launch", function()
	local device = new_device()
	local game = device.launch()
	local play = gameplay.new(game)
	device.declare(not_asked())
	assert(game:session_start() and play:earn("coins", 5, "loot"))
	local round, tutorial = play:start_progression("level", "one"), game:start_tutorial("intro")
	local id = round:get_id()
	assert(tutorial:step("move", 1) and game:on_window_event(window.WINDOW_EVENT_FOCUS_LOST))
	device.kill()

	game = device.launch()
	play = gameplay.new(game)
	device.declare(adult())
	round = play:restore_progression(id, "level", "one")
	tutorial = game:start_tutorial("intro", { resumed = true, last_step_id = "move", elapsed_ms = 4000 })
	assert(tutorial:complete() and round:finish("success"))
	device.answer()
	device.answer()
	game:update(0)
	game:flush(10)
	local ended
	for _, event in ipairs(device.delivered) do
		if event.event_name == "progression_end" then ended = event end
	end
	same(ended.props.progression_id, id)
	local names = device.names()
	for _, name in ipairs({ "progression_start", "tutorial_start", "tutorial_step_complete", "economy_tx", "tutorial_complete", "progression_end" }) do
		same(select(2, (" " .. names .. " "):gsub(" " .. name .. " ", "")), 1, name .. " in " .. names)
	end
end)

-- THE SWITCH, AND AN AGE THAT IS TOO LOW ---------------------------------------------------

for _, decision in ipairs({ false, "denied_forced_minor" }) do
	for _, recorded in ipairs({ true, false }) do
		scene("the start ends with " .. tostring(decision) .. ", recorded " .. tostring(recorded), function()
			local device = new_device()
			local game = device.launch()
			local play = gameplay.new(game)
			local answers = device.declare(not_asked())
			if recorded then device.answer() end
			assert(game:session_start())
			if recorded then same(device.flush(), "session_started") end
			local round, tutorial = play:start_progression("level", "one"), game:start_tutorial("intro")
			assert(game:track("waiting") and play:earn("coins", 5, "loot") and game:persist() and device.on_disk("waiting"))
			assert(game:set_consent(decision))
			if not recorded then settled(answers, false, "non_objection_superseded") end
			same(game:track("afterwards"), false)
			same(select(2, round:finish("success")), "consent_denied")
			same(select(2, tutorial:complete()), "consent_denied")
			assert(not device.on_disk("waiting") and not device.on_disk("economy_tx"))
			for _, again in ipairs({ not_asked, adult }) do
				settled(device.declare(again()), false, "non_objection_ineligible")
			end
			same(game:track("declared_again"), false)
			while #device.waiting > 0 do device.answer(200, '{"recorded":true}') end
			same(device.flush(), "")
			device.kill()
			game = device.launch()
			settled(device.declare(adult()), false, "non_objection_ineligible")
			same(game:track("next_launch"), false)
			same(device.flush(), "")
		end)
	end
end

-- An unknown age opens nothing that needs a known one.
scene("purchase references and experiments stay closed", function()
	local device = new_device()
	local game = device.launch({ purchase_reference_enabled = true, experiments_enabled = true, app_url = "https://config.example" })
	device.declare(not_asked())
	device.answer()
	local sent = #device.requests
	local reference, assignment
	game:fetch_purchase_reference(function(result) reference = result end)
	same(reference.error, "consent_required")
	game:fetch_experiment_assignment("exp", nil, function(result) assignment = result end)
	assert(assignment and assignment.ok ~= true, "no assignment without a grant")
	same(#device.requests, sent)
end)

-- THE POLICY AND THE DOCUMENT --------------------------------------------------------------

local function policy_answer(rules_body, change)
	local plan = read("test/golden/consent-policy-resolved-advisory.json")
	if rules_body then plan = plan:sub(1, 1) .. '"age_ads_rules":' .. rules_body .. "," .. plan:sub(2) end
	return change and change(plan) or plan
end

-- The chapter's own code. The rules and the reference arrive in one answer.
local function run_the_chapter(device, state)
	local text = read("docs/sdk-reference.md")
	local marker = "<!-- doc-region: none -- a start without the age question, run as it stands by its own test -->\n```lua\n"
	local from = assert(select(2, text:find(marker, 1, true)), "the chapter has its code")
	local code = text:sub(from + 1, assert(text:find("\n```", from, true)))
	local env = setmetatable({
		config = state.config,
		ask_the_age = function() state.asked = (state.asked or 0) + 1 end,
		show_the_line_and_the_switch = function() state.shown = (state.shown or 0) + 1 end,
	}, { __index = _G })
	local chunk
	if setfenv then
		chunk = setfenv(assert(loadstring(code .. "\nreturn declare")), env)
	else
		chunk = assert(load(code .. "\nreturn declare", "chapter", "t", env))
	end
	state.declare = chunk()
	return device
end

for label, case in pairs({
	["a place on the list"] = { rules = "philippines", starts = true },
	["a place that is not on it"] = { rules = "malaysia" },
	["a place that asks for a yes first"] = { rules = "philippines", change = function(plan)
		return (plan:gsub('"SOFT_OPT_OUT"', '"STRICT_OPT_IN"'))
	end },
	["no rules"] = {},
	["no answer"] = { rules = "philippines", status = 0 },
	["rules in another version"] = { rules = "philippines", change = function(plan)
		return (plan:gsub('"schema_version":3', '"schema_version":2'))
	end },
}) do
	scene("the code of the chapter: " .. label, function()
		local device = new_device()
		local state = { config = { ingest_url = "https://ingest.example", app_url = "https://app.example", publishable_key = "sp_ingest_publishable_key",
			workspace_key = "ws_1", app_key = "app_1", environment_key = "env_1", app_version = "1.2.3", platform = "android",
			request_compression_enabled = false, flush_interval_seconds = 9999 } }
		consent_policy.invalidate()
		run_the_chapter(device, state)
		local asked = device.asked()
		assert(asked.url == "https://app.example/api/cp/v1/consent/policy", asked.url)
		same(asked.wire.age_ads_rules_schema, 3)
		same(asked.wire.advisory, true)
		same(state.asked, nil)
		device.answer(case.status or 200, policy_answer(case.rules and RULES.scenes[case.rules].rules_body, case.change))
		same(state.asked, not case.starts and 1 or nil, "the age is asked")
		same(state.shown, case.starts and 1 or nil, "the line is shown")
		if case.starts then
			device.game = setmetatable({}, { __index = function(_, name)
				return function(_, ...) return sdk[name](...) end
			end })
			local wire = device.asked().wire
			same(wire.age_evidence_class, "not_asked")
			same(wire.attestation, not_asked().attestation)
			device.answer()
			same(device.flush(), "session_started")
			-- The player tells an adult age later, and the service then asks for the age of another.
			local place = consent_policy and decode(policy_answer(RULES.scenes.philippines.rules_body)).advisory
			state.declare(place, true)
			same(device.asked().wire.age_evidence_class, "eligible_adult")
			same(device.asked().wire.attestation, adult().attestation)
			device.answer()
			assert(sdk.track("as_an_adult"))
			same(device.flush(), "as_an_adult")
			state.declare(place, false)
			device.answer(403, ASK_THE_AGE)
			same(state.asked, 1, "age_question_required means: ask the age now")
		end
		sdk.shutdown()
		inspect.finish_all()
	end)
end

print(("a start without the age question: %d passed, %d failed"):format(passed, #failures))
assert(#failures == 0, table.concat(failures, "; "))
assert(ONLY or passed == 71, "every scene ran, got " .. passed)
print("shardpilot defold start-without-the-age-question tests passed")
