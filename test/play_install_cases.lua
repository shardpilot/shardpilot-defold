-- Run through the public facade and the SDK test host's JSON codec.
return function(config)
	local sdk = require "shardpilot.sdk"
	local wire = require "shardpilot.play_wire"
	local clock = require "shardpilot.clock"
	local old_sys, old_http, old_play, old_now = sys, http, shardpilot_play_referrer, clock.unix_ms
	local files, requests, starts, closes, polls, writable = {}, {}, 0, 0, 0, true
	local now, os_name, result = 1796112000123, "Android", "ok"
	clock.unix_ms = function() return now end
	sys = {
		get_sys_info = function() return { system_name = os_name } end,
		get_save_file = function(ns, key) return ns .. "/" .. key end,
		load = function(path) return files[path] or {} end,
		save = function(path, v)
			if not writable and path:find("play-", 1, true) then return false end
			files[path] = v
			return true
		end,
	}
	http = { request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, callback = callback, headers = headers,
			body = body, options = options }
	end }
	shardpilot_play_referrer = {
		start = function() starts = starts + 1 return {} end,
		poll = function(h)
			assert(not h.closed)
			polls = polls + 1
			return result, "sp_token=ok%2Etoken&gclid=private-click&private_name=private-note", 12, 34
		end,
		close = function(h) assert(not h.closed) h.closed = true closes = closes + 1 end,
	}
	local function classify(s, expected, click, install)
		local v = json.decode(wire.capture("ok", s, click, install))
		assert(v.referrer_state == expected, tostring(s) .. " produced " .. v.referrer_state)
		if expected ~= "token" then assert(v.sp_token == nil) end
		return v
	end
	classify("", "empty")
	classify(nil, "read_failed")
	classify("referrer&gclid=+", "label")
	classify('utm_content={"source":{"data":"a","nonce":"b"}}', "partner_data")
	classify('utm_content={"data":"a","nonce":"b"}&gclid=id', "google_click")
	classify('utm_content={"data":"a","data":"d","nonce":"b"}', "label")
	assert(classify("gclid=x&sp%5ftoken=x%7E._-", "token").sp_token == "x~._-")
	for _, query in ipairs({ "sp_token=x&sp_token=y", "sp_token=a+", "x=%", "%fc=no", "x=%zz",
		"sp_token=%252F", "sp_token=x&x=%E2%82", "sp_token=", "sp_token=" .. string.rep("a", 2049),
		string.rep("x", 8193) }) do classify(query, "malformed") end
	assert(not classify("sp_token=x", "malformed", 21, 20).referrer_click_timestamp_server_seconds)
	assert(wire.capture("unsupported"):find("not_supported", 1, true))

	-- Which known keys the text had: always in one order, and nil where nothing is named.
	local function names(query, state, expected, click, install)
		local keys = classify(query, state, click, install).referrer_keys
		keys = keys and table.concat(keys, ",")
		assert(keys == expected, query .. " named " .. tostring(keys))
	end
	local every = "gclid,gbraid,wbraid,gad_source,gad_campaignid,utm_source,utm_medium,utm_campaign,"
		.. "utm_content,utm_term,other"
	local reversed = "sp_token=x"
	for key in every:gmatch("[^,]+") do reversed = key .. "=1&" .. reversed end
	names(reversed, "token", every)
	names(reversed:gsub("&sp_token=x", ""), "google_click", every)
	names('utm_source=a&utm_content={"data":"a","nonce":"b"}', "partner_data", "utm_source,utm_content")
	names("utm_medium=organic&utm_source=google-play", "label", "utm_source,utm_medium")
	names("sp_token=x", "token", nil)
	names("&sp%5Ftoken=x&", "token", nil)
	names("a=1&b=2&other=3&a=4", "label", "other")
	names("GCLID=1&Utm_source=a&gclid2=b&SP_TOKEN=c", "label", "other")
	names("utm_term=a&utm_term=b", "label", "utm_term")
	names("gclid=&utm_term", "label", "gclid,utm_term")
	names("utm%5fterm=a=b&%67clid=+&utm+source=c", "label", "gclid,utm_term,other")
	names("utm_content=a%26gclid%3Db&utm_source=gbraid", "label", "utm_source,utm_content")
	names("&utm_source=a&&utm_term=b&", "label", "utm_source,utm_term")
	names("&", "label", nil)
	names("=a", "label", "other")
	names("", "empty", nil)
	names("utm_source=a&x=%", "malformed", nil)
	names("utm_source=a&sp_token=x&sp_token=y", "malformed", nil)
	names("utm_source=a&sp_token=x", "malformed", nil, 21, 20)
	for _, status in ipairs({ "unsupported", "malformed", "failed", "unavailable" }) do
		assert(not wire.capture(status, "utm_source=a"):find("referrer_keys", 1, true), status)
	end
	assert(wire.capture("ok", "utm_term=a&gclid=b&sp_token=x", 12, 34) == '{"referrer_state":"token","sp_token":"x",'
		.. '"referrer_keys":["gclid","utm_term"],"referrer_click_timestamp_server_seconds":12,'
		.. '"install_begin_timestamp_server_seconds":34}')

	-- A value stays out of the signal, however private it looks, and so does the name of an unlisted key.
	do
		local text = "private-0"
		for key in every:gmatch("[^,]+") do text = text .. "&" .. key .. "=private-%31&private_" .. key .. "=private+2" end
		local body = wire.signal("example-anon", { version = "", build = "", at = now, first = "f", witness = "{}",
			play = wire.capture("ok", text) })
		assert(table.concat(json.decode(body).play.referrer_keys, ",") == every)
		assert(not body:find("private", 1, true), body)
	end
	assert(wire.label(" padded") == "" and wire.label("x\0y") == "")
	local origin = "https://ingest.example.org"
	local function options(actor)
		return config({ anonymous_id = actor or "example-anon", ingest_url = origin,
			play_install_referrer_enabled = true, platform = "android" })
	end
	local function grant(c, choice)
		return c:set_play_attribution_consent(true, choice or "yes-1", "v1", "ref-1")
	end
	do
		-- A shelf may remain open after the one-shot referrer job finishes.
		local session = assert(sdk.new(options("shelf-host")))
		local host = require("test.inspect_client").state(session)
		local actions = host:_new_promotions_actions({})
		assert(not actions.attribution())
		assert(grant(session))
		assert(actions.attribution())
		assert(session:set_play_attribution_consent(false, "withdraw"))
		assert(not actions.attribution())
		session:shutdown()
	end
	local function take(path)
		local req = table.remove(requests, 1)
		assert(req and req.url == origin .. "/v1/" .. path, req and req.url or "missing " .. path)
		assert(req.method == "POST" and req.headers.Authorization == "Bearer " .. options().publishable_key)
		assert(req.options.ignore_cache and req.options.timeout == 2)
		assert(req.headers["Content-Type"] == (path == "consent" and "application/vnd.shardpilot.purpose-decision+json"
			or "application/json"), path .. " sent as " .. tostring(req.headers["Content-Type"]))
		return req
	end
	local function answer(req, status, body, headers)
		req.callback(nil, nil, { status = status, response = body, headers = headers })
	end
	local consent, signal = "consent", "attribution/install-signals"
	local receipt = '{"authorization_id":"01234567-89ab-cdef-8123-456789abcdef","decision_seq":9007199254740993,'
		.. '"graph_version":0,"decision":"granted","replayed":false}'
	local replay = receipt:gsub("false", "true")
	local denial = receipt:gsub('"granted"', '"denied","purge_status":"completed"')
	for _, bad in ipairs({ receipt:gsub("9007199254740993", "1.5"), receipt:gsub("9007199254740993", "0"),
		receipt:gsub("false", '"false"'), receipt:gsub('"replayed"', '"replayed":false,"replayed"'),
		(receipt:gsub("false", 'false,"extra":0')) }) do assert(not wire.receipt(bad, true)) end
	assert(not wire.receipt(denial:gsub("completed", "pending"), false))
	assert(sdk.supports("play_install_referrer"))
	local cfg = options()
	cfg.play_install_referrer_enabled = 1
	assert(not sdk.new(cfg))
	cfg.play_install_referrer_enabled = nil
	local c = assert(sdk.new(cfg))
	assert(not grant(c))
	c:update(0)
	assert(starts == 0 and #requests == 0)
	c:shutdown()
	cfg = options()
	cfg.publishable_key = nil
	cfg.token_provider = function() error("unexpected mint") end
	c = assert(sdk.new(cfg))
	assert(not grant(c))
	c:shutdown()
	c = assert(sdk.new(options()))
	os_name = "Linux"
	assert(not grant(c))
	os_name = "Android"
	assert(not grant(c, "bad choice"))
	writable = false
	assert(not grant(c))
	writable = true
	assert(grant(c))
	c:update(0)
	local first = take(consent)
	assert(starts == 0 and json.decode(first.body).purpose == "cross_source_attribution")
	assert(json.decode(first.body).expected.decision_seq == 0)
	answer(first, 403, '{"error":"attribution_not_enabled"}', { ["Retry-After"] = "9" })
	now = now + 8000
	c:update(0)
	assert(#requests == 0 and starts == 0)
	now = now + 2000
	c:update(0)
	local retry = take(consent)
	assert(retry.body == first.body)
	answer(retry, 200, replay)
	c:update(0)
	assert(starts == 1 and closes == 1 and polls == 1)
	c:update(0)
	local req = take(signal)
	local v = json.decode(req.body)
	assert(req.body:find("9007199254740993", 1, true) and v.first_open_at:match("%.123Z$"))
	assert(v.actor_identifier == cfg.anonymous_id and v.play.sp_token == "ok.token")
	assert(v.play.referrer_click_timestamp_server_seconds == 12 and v.play.install_begin_timestamp_server_seconds == 34)
	assert(table.concat(v.play.referrer_keys, ",") == "gclid,other")
	assert(not req.body:find("private", 1, true))
	for _, file in pairs(files) do assert(not json.encode(file):find("private", 1, true)) end
	answer(req, 429, "", { ["retry-after"] = "20" })
	c:shutdown()
	cfg = options()
	cfg.app_build = "101"
	c = assert(sdk.new(cfg))
	c:update(0)
	assert(#requests == 0 and not c:set_play_attribution_consent(true, "yes-1", "v2", "ref-1"))
	assert(grant(c))
	c:update(0)
	assert(#requests == 0)
	now = now + 22000
	c:update(0)
	local resent = take(signal)
	assert(resent.body == req.body and starts == 1)
	answer(resent, 202, '{"accepted":true,"first_open_id":"' .. v.first_open_id .. '"}')
	assert(grant(c, "yes-2"))
	c:update(0)
	local renewal = take(consent)
	assert(renewal.body:find("9007199254740993", 1, true))
	answer(renewal, 200, receipt)
	c:update(0)
	assert(#requests == 0 and starts == 1)
	c:shutdown()

	c = assert(sdk.new(options("other")))
	assert(grant(c))
	c:update(0)
	local late = take(consent)
	assert(c:set_play_attribution_consent(false, "no-1"))
	answer(late, 200, receipt)
	c:update(0)
	local withdraw = take(consent)
	assert(not json.decode(withdraw.body).expected)
	answer(withdraw, 200, denial:gsub("completed", "pending"))
	assert(not grant(c, "yes-2"))
	assert(c:set_play_attribution_consent(false, "no-1"))
	c:update(0)
	answer(take(consent), 200, denial)
	assert(grant(c, "yes-2"))
	c:update(0)
	answer(take(consent), 200, receipt)
	result = "pending"
	c:update(0)
	assert(starts == 2 and polls == 2 and closes == 1)
	assert(c:set_play_attribution_consent(false, "no-2"))
	assert(closes == 2)
	result = "ok"
	c:update(0)
	answer(take(consent), 200, denial)
	assert(polls == 2)
	c:shutdown()

	assert(sdk.init(options("replay")))
	assert(sdk.set_play_attribution_consent(true, "yes", "v1", "ref"))
	sdk.update(0)
	answer(take(consent), 200, replay)
	sdk.update(0)
	assert(starts == 2 and #requests == 0)
	sdk.shutdown()
	c = assert(sdk.new(options("timeout")))
	assert(grant(c))
	c:update(0)
	local stale = take(consent)
	now = now + 3000
	c:update(0)
	answer(stale, 200, receipt)
	now = now + 4000
	c:update(0)
	local retry_choice = take(consent)
	assert(stale.body == retry_choice.body)
	now = now + 72 * 3600000
	answer(retry_choice, 200, receipt)
	c:update(0)
	assert(starts == 2 and #requests == 0)
	c:shutdown()
	-- A reply and update can race at the deadline, including inside request.
	for _, sync in ipairs({ false, true }) do
		local saved, before = http.request, starts
		local actor = sync and "sync-expired" or "async-expired"
		c = assert(sdk.new(options(actor)))
		assert(grant(c))
		local function late_grant(callback)
			now = now + 2000
			callback(nil, nil, { status = 200, response = receipt })
		end
		if sync then
			http.request = function(_, _, callback) late_grant(callback) end
		end
		c:update(0)
		http.request = saved
		if not sync then late_grant(take(consent).callback) end
		c:update(0)
		assert(starts == before and #requests == 0, actor .. " allowed a late Play read")
		now = now + 4000
		c:update(0)
		assert(json.decode(take(consent).body).idempotency_key == "yes-1")
		c:shutdown()
	end

	-- Preserve an install across a new choice, including its original deadline.
	c = assert(sdk.new(options("renewal")))
	assert(grant(c))
	c:update(0)
	answer(take(consent), 200, receipt)
	c:update(0)
	c:update(0)
	local old = take(signal)
	answer(old, 503, "", { ["Retry-After"] = "120" })
	assert(grant(c, "yes-2"))
	c:update(0)
	local renewed = receipt:gsub("9007199254740993", "9007199254740994")
	answer(take(consent), 200, renewed)
	c:update(0)
	assert(#requests == 0)
	now = now + 121000
	c:update(0)
	local replacement = take(signal)
	assert(replacement.body == old.body:gsub("9007199254740993", "9007199254740994") and starts == 3)
	assert(c:set_play_attribution_consent(false, "withdraw"))
	answer(replacement, 503)
	c:update(0)
	-- A withdrawal that has to wait does not wait longer on a clock that was set back.
	for _, back in ipairs({ 30000, 86400000 }) do
		answer(take(consent), 429, "", { ["retry-after"] = "600" })
		now = now - back
		c:update(0)
		if back == 30000 then
			assert(#requests == 0, "the pause holds on a clock that is only adjusted")
			now = now + 632000
			c:update(0)
		end
	end
	answer(take(consent), 200, denial)
	assert(grant(c, "yes-3"))
	c:update(0)
	answer(take(consent), 200, renewed)
	c:update(0)
	assert(#requests == 0 and starts == 3)
	c:shutdown()

	-- Hours after the first open the server asks for a pause; then the clock is set
	-- back by some of them. The pause is over, and its old end does not reach the next one.
	do
		local client = assert(sdk.new(options("set-back-actor")))
		assert(grant(client))
		client:update(0)
		answer(take(consent), 200, receipt)
		client:update(0)
		client:update(0)
		local open = take(signal)
		now = now + 10 * 3600000
		answer(open, 429, "", { ["retry-after"] = "600" })
		now = now - 5 * 3600000
		client:update(0)
		answer(take(signal), 503)
		now = now + 6000
		client:update(0)
		assert(take(signal).body == open.body)
		client:shutdown()
	end

	local function pending(actor)
		local client = assert(sdk.new(options(actor)))
		assert(grant(client))
		client:update(0)
		answer(take(consent), 200, receipt)
		result = "pending"
		client:update(0)
		assert(starts == closes + 1)
		return client
	end
	c = pending("shutdown")
	c:shutdown()
	assert(starts == closes)
	c = pending("rotation")
	assert(c:set_anonymous_id("rotated"))
	c:update(0)
	assert(starts == closes and #requests == 0)
	c:shutdown()

	c = pending("service-timeout")
	for _ = 1, 3 do
		now = now + 11000
		c:update(0)
		now = now + 11000
		c:update(0)
	end
	local failed = take(signal)
	assert(json.decode(failed.body).play.referrer_state == "read_failed" and starts == closes)
	c:shutdown()
	answer(failed, 500)
	assert(#requests == 0)

	c = assert(sdk.new(options("corrupt")))
	assert(grant(c))
	c:shutdown()
	for key, file in pairs(files) do
		if key:find("play-", 1, true) and file.body:find("corrupt", 1, true) then file.checksum = "" end
	end
	c = assert(sdk.new(options("corrupt")))
	assert(not grant(c))
	assert(c:set_play_attribution_consent(false, "no"))
	c:update(0)
	answer(take(consent), 200, denial)
	local count = starts
	assert(grant(c, "fresh"))
	c:update(0)
	answer(take(consent), 200, receipt)
	c:update(0)
	assert(starts == count and #requests == 0)
	c:shutdown()
	c = assert(sdk.new(options("minor")))
	assert(c:set_consent("denied_forced_minor"))
	assert(not grant(c))
	c:shutdown()
	sys, http, shardpilot_play_referrer, clock.unix_ms = old_sys, old_http, old_play, old_now
	print("Play install attribution passed")
end
