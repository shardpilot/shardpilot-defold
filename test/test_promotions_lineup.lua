package.path = "./?.lua;./?/init.lua;" .. package.path
socket = { now = 1700000000, gettime = function() return socket.now end }
sys = { get_sys_info = function() return { system_name = "Linux" } end }
local requests, next_response, hold_callbacks, held_callbacks = {}, { status = 200, response = "" }, false, {}
http = {
	request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		local resp = next_response
		if hold_callbacks then held_callbacks[#held_callbacks + 1] = function(o) callback(nil, nil, o or resp) end; return end
		callback(nil, nil, resp)
	end,
}
local function json_decode(text)
	local pos, len, parse_value = 1, #text, nil
	local function ws() local _, s = text:find("^[ \t\r\n]*", pos); pos = s + 1 end
	local function str()
		pos = pos + 1; local out = {}
		while pos <= len do
			local c = text:sub(pos, pos)
			if c == '"' then pos = pos + 1; return table.concat(out)
			elseif c == "\\" then
				local e = text:sub(pos + 1, pos + 1)
				local m = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" }
				if e == "u" then local cp = tonumber(text:sub(pos + 2, pos + 5), 16); assert(cp); out[#out + 1] = string.char(cp < 128 and cp or 63); pos = pos + 6
				else out[#out + 1] = m[e] or e; pos = pos + 2 end
			else out[#out + 1] = c; pos = pos + 1 end
		end
		error("unterminated")
	end
	parse_value = function()
		ws(); local c = text:sub(pos, pos)
		if c == "{" or c == "[" then
			local obj, close, out = c == "{", c == "{" and "}" or "]", {}
			pos = pos + 1; ws(); if text:sub(pos, pos) == close then pos = pos + 1; return out end
			while true do
				ws()
				if obj then local k = str(); ws(); assert(text:sub(pos, pos) == ":"); pos = pos + 1; out[k] = parse_value() else out[#out + 1] = parse_value() end
				ws(); local sep = text:sub(pos, pos); pos = pos + 1
				if sep == close then return out end; assert(sep == ",")
			end
		elseif c == '"' then return str()
		elseif text:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
		elseif text:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
		elseif text:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
		else local raw = text:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos); assert(raw and raw ~= ""); pos = pos + #raw; return tonumber(raw) end
	end
	local v = parse_value(); ws(); assert(pos > len); return v
end
json = { decode = json_decode }
local lineup, client_mod = require "shardpilot.promotions_lineup", require "shardpilot.client"
local fh = assert(io.open("test/golden/promotions-lineup-v1.json", "rb"))
local golden = json.decode(fh:read("*a"))
fh:close()
local demo_url = "https://play.example.org/23456789abcdefgh"
local function with_demo(body)
	return (body:gsub('"promotion_key":', '"demo":{"url":"' .. demo_url .. '","future":1},"promotion_key":'))
end
local passed = 0
local function run(fn) requests, held_callbacks, hold_callbacks, socket.now = {}, {}, false, 1700000000; fn(); passed = passed + 1 end
local function cfg(over)
	local out = { promotions_enabled = true, app_url = "https://app.example.com/", workspace_key = "studio", app_key = "host",
		environment_key = "live", publishable_key = "sp_pub_test_key", store = "google_play", app_version = "3.2", placements = { "more_games" } }
	for k, v in pairs(over or {}) do out[k] = v end
	return out
end
run(function()
	local f = golden.fetch.decoded
	local url, err = lineup.build_url("https://app.example.com/", f.workspace_key, f.app_key, f.environment_key, f.store, f.app_version, f.placements)
	assert(err == nil and url == "https://app.example.com" .. golden.fetch.target)
	assert(lineup.build_url("https://app.example.com", "ws/1", "app 2", "env%3", "app_store", "1.0+rc", { "a/b", "c" })
		== "https://app.example.com/promotions/v1/ws%2F1/app%202/env%253/lineup?store=app_store&app_version=1.0%2Brc&placement=a%2Fb&placement=c")
	assert(lineup.build_url("https://app.example.com", "ws", "app", "env", "steam", "1.0", {}) == nil)
	assert(lineup.build_url("https://app.example.com", "ws", "app", "env", "google_play", "1.0", { "a", "a" }) == nil)
	assert(lineup.build_url("https://app.example.com", "ws\n", "app", "env", "google_play", "1.0", {}) == nil)
end)
run(function()
	for _, name in ipairs({ "ready", "off", "holdout", "local_window", "eligible_empty" }) do
		local g = golden[name]
		local doc = assert(lineup.parse_lineup(g.body), "golden " .. name)
		assert(doc.schema_version == 1 and doc.store == "google_play" and lineup.valid_etag(g.headers.ETag))
	end
	assert(golden.conditional_fetch.headers["If-None-Match"] == golden.ready.headers.ETag)
end)
run(function()
	for _, name in ipairs({ "invalid_request", "invalid_credential", "scope_not_found", "rate_limited", "lineup_unavailable" }) do
		assert(lineup.parse_error(golden[name].body) == name)
	end
	local c, got = lineup.new(cfg()), nil
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(c:fetch(function(r) got = r end) and got.ok and not got.from_cache and got.lineup.lineup_version == 8)
	assert(#requests == 1 and requests[1].headers["Authorization"] == "Bearer sp_pub_test_key" and requests[1].headers["If-None-Match"] == nil
		and requests[1].headers["X-ShardPilot-Anonymous-Id"] == nil and requests[1].headers["Cookie"] == nil)
	assert(requests[1].options.ignore_cache == true, "lineup request omitted native cache bypass")
	next_response = { status = 304, response = golden.unchanged.body, headers = golden.unchanged.headers }
	assert(c:fetch(function(r) got = r end) and got.ok and got.from_cache and got.status == 304 and got.lineup.lineup_version == 8)
	assert(requests[2].headers["If-None-Match"] == golden.conditional_fetch.headers["If-None-Match"])
end)
run(function()
	local c, got = lineup.new(cfg({ promotions_enabled = false })), nil
	local ok, err = c:fetch(function(r) got = r end)
	assert(not ok and err == "promotions_disabled" and not got.ok and #requests == 0)
	local _, e1 = client_mod.new({ ingest_url = "https://ingest.example.com", workspace_key = "ws", app_key = "app", environment_key = "prod", publishable_key = "sp_pub_1", promotions_enabled = "yes" })
	local _, e2 = client_mod.new({ ingest_url = "https://ingest.example.com", workspace_key = "ws", app_key = "app", environment_key = "prod", publishable_key = "sp_pub_1", promotions_enabled = true })
	assert(e1 == "invalid_promotions_enabled" and e2 == "promotions_requires_app_url")
end)
run(function()
	local ready = golden.ready.body
	assert(lineup.parse_lineup(ready .. string.rep(" ", 65537 - #ready)) == nil and lineup.parse_lineup(ready:gsub('"schema_version":1', '"schema_version":1,"schema_version":1', 1)) == nil)
	assert(lineup.parse_lineup(with_demo(ready)).placements[1].entries[1].demo.url == demo_url)
	for _, invalid in ipairs({'null', '{}', '{"url":false}', '{"url":"http://play.example.org/23456789abcdefgh"}',
		'{"url":"https://play.example.org/23456789abcdefg0"}', '{"url":"https://play.example.org/23456789abcdefgh?x"}'}) do
		assert(not lineup.parse_lineup(ready:gsub('"promotion_key":', '"demo":' .. invalid .. ',"promotion_key":')))
	end
	local extended = ready:gsub("{", '{"future":{"values":[1,true,null]},')
	local before = assert(lineup.parse_lineup(ready)).placements[1].entries[1]
	local after = assert(lineup.parse_lineup(extended), "unknown members at every level").placements[1].entries[1]
	assert(before.promotion_key == after.promotion_key and before.texts[1].title == after.texts[1].title)
	assert(before.variants[1].creative_version_id == after.variants[1].creative_version_id)
	assert(lineup.parse_lineup(ready:gsub('"lineup_version":8', '"lineup_version":0', 1)) == nil)
	assert(lineup.parse_lineup(golden.holdout.body:gsub('"2027%-01%-15T00:00:00Z"', 'null', 1)) == nil and lineup.parse_lineup(golden.off.body:gsub('"placements":%[%]', '"placements":[{}]', 1)) == nil)
	assert(lineup.parse_lineup(ready:gsub('2026%-11%-20T12:00:00Z', '2026-02-30T12:00:00Z', 1)) == nil and lineup.parse_lineup(golden.local_window.body:gsub('2026%-12%-10T22:00:00', '2026-12-01T08:00:00', 1)) == nil)
	assert(lineup.parse_lineup(ready:gsub('https://media.example.com/', 'http://media.example.com/', 1)) == nil and lineup.parse_lineup(ready:gsub('smver_019a0000%-0000%-7000%-8000%-000000000001', 'bad_id', 1)) == nil)
	assert(lineup.parse_lineup(ready:gsub('"tier":"campaign","share_percent":70', '"tier":"filler","share_percent":10', 1)) == nil and lineup.parse_lineup(ready:gsub(string.rep("a", 64), "bbbb", 1)) == nil)
	assert(lineup.parse_lineup(ready:gsub('"countries":"%*"', '"countries":["US","US"]', 1)) == nil and lineup.parse_lineup(ready:gsub('"offline_limit_seconds":86400', '"offline_limit_seconds":5000', 1)) == nil)
	local snap = { lineup = lineup.parse_lineup(ready), body = ready, etag = golden.ready.headers.ETag, fetched_at_ms = 0 }
	assert(not lineup.apply(snap, { status = 304, response = "x", headers = golden.unchanged.headers }, 1000, false).ok and not lineup.apply(snap, { status = 304, response = "", headers = { ETag = 'W/"weak"' } }, 1000, false).ok)
	assert(not lineup.apply(snap, { status = 304, response = "", headers = {} }, 1000, false).ok and not lineup.apply(snap, { status = 304, response = "", headers = golden.off.headers }, 1000, false).ok)
	assert(not lineup.apply(snap, { status = 304, response = "", headers = golden.unchanged.headers }, 1000, true).ok and not lineup.apply(nil, { status = 200, response = ready, headers = golden.ready.headers }, 1000, false, "app_store").ok)
end)
run(function()
	local c, got = lineup.new(cfg()), nil
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(c:fetch(function(r) got = r end) and c:current() ~= nil)
	next_response = { status = 429, response = golden.rate_limited.body, headers = golden.rate_limited.headers }
	assert(c:fetch(function(r) got = r end) and got.ok and got.from_cache and got.error == "rate_limited")
	local ok_p, err_p = c:fetch(function(r) got = r end)
	assert(not ok_p and err_p == "rate_limited" and got.ok and got.from_cache and #requests == 2)
	socket.now = socket.now - 86400
	assert(not c:fetch(function(r) got = r end) and #requests == 2, "the pause still holds on a clock set back")
	socket.now = socket.now + 61
	next_response = { status = 200, response = golden.holdout.body, headers = golden.holdout.headers }
	assert(c:fetch(function(r) got = r end) and got.ok and got.lineup.delivery == "holdout")
	next_response = { status = 503, response = golden.lineup_unavailable.body, headers = golden.lineup_unavailable.headers }
	assert(c:fetch(function(r) got = r end) and got.ok and got.from_cache and got.lineup.delivery == "holdout" and #got.lineup.placements == 0)
	socket.now = socket.now + 86401; assert(c:current() == nil)
	next_response = { status = 503, response = golden.lineup_unavailable.body, headers = {} }
	assert(c:fetch(function(r) got = r end) and not got.ok and got.error == "lineup_unavailable")
	for _, st in ipairs({ { 401, "invalid_credential" }, { 404, "scope_not_found" } }) do
		next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
		assert(c:fetch(function(r) got = r end) and c:current() ~= nil)
		next_response = { status = st[1], response = golden[st[2]].body, headers = {} }
		assert(c:fetch(function(r) got = r end) and not got.ok and got.error == st[2] and c:current() == nil)
	end
end)
run(function()
	local conf = cfg()
	local c, got1, got2 = lineup.new(conf), nil, nil
	hold_callbacks = true
	assert(c:fetch(function(r) got1 = r end) and c:fetch(function(r) got2 = r end))
	held_callbacks[2]({ status = 200, response = golden.off.body, headers = golden.off.headers })
	held_callbacks[1]({ status = 200, response = golden.ready.body, headers = golden.ready.headers })
	assert(got2 and got2.ok and got2.lineup.delivery == "off" and got1 == nil and c:current().delivery == "off")
	hold_callbacks = false; conf.publishable_key = "sp_pub_rotated_key"
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	local got3; assert(c:fetch(function(r) got3 = r end) and got3.ok and requests[3].headers["If-None-Match"] == nil)
	hold_callbacks = true; local late
	assert(c:fetch(function(r) late = r end)); c:close()
	held_callbacks[#held_callbacks]({ status = 200, response = golden.ready.body, headers = golden.ready.headers })
	assert(not c:fetch() and #requests == 4, "closed client dispatched a request")
	assert(late == nil and c:current() == nil, "closed client retained its lineup")
end)
run(function()
	local c, r = lineup.new(cfg()), nil
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(c:fetch(function(x) r = x end) and r.ok)
	hold_callbacks = true
	assert(c:fetch(function(x) r = x end) and c:fetch(function(x) r = x end))
	held_callbacks[1]({ status = 401, response = golden.invalid_credential.body, headers = {} })
	held_callbacks[2]({ status = 304, response = "", headers = golden.unchanged.headers })
	assert(c:current() == nil and not r.ok)
	hold_callbacks = false; c = lineup.new(cfg())
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(c:fetch(function() end)); hold_callbacks = true
	assert(c:fetch(function() end) and c:fetch(function(x) r = x end) and c:fetch(function(x) r = x end))
	held_callbacks[#held_callbacks - 2]({ status = 200, response = golden.holdout.body, headers = golden.holdout.headers })
	held_callbacks[#held_callbacks - 1]({ status = 304, response = "", headers = golden.unchanged.headers })
	assert(c:current().delivery == "holdout" and not r.ok)
	held_callbacks[#held_callbacks]({ status = 503, response = golden.lineup_unavailable.body, headers = {} })
	assert(r.ok and r.from_cache and r.lineup.delivery == "holdout" and #r.lineup.placements == 0)
	local a = lineup.new(cfg({ store = "app_store" }))
	hold_callbacks = false; next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(a:fetch(function(x) r = x end) and not r.ok and r.error == "malformed_response" and a:current() == nil)
end)
run(function()
	local sha256 = require "shardpilot.sha256"
	assert(sha256("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
	assert(sha256(string.rep("a", 55)) == "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318")
	assert(sha256(string.rep("a", 56)) == "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")
	local bytes = {}
	for i = 0, 63 do bytes[#bytes + 1] = string.char(i) end
	assert(sha256(table.concat(bytes)) == "fdeab9acf3710362bd2658cdc9a29e8f9c757fcf9811603a8c447cd1d9151108")
end)
run(function()
	local host = assert(client_mod.new({ ingest_url = "https://ingest.example.com", app_url = "http://localhost:8080",
		workspace_key = "studio", app_key = "host", environment_key = "live", app_version = "3.2",
		publishable_key = "sp_pub_test_key", promotions_enabled = true }))
	local c = lineup.new(host.config)
	local ok, err = c:fetch({ store = "google_play" })
	assert(not ok and err == "invalid_base_url" and #requests == 0, "cleartext lineup origin dispatched a request")
end)
run(function()
	local c, got = lineup.new(cfg()), nil
	local function fetch(status, body, headers)
		next_response = { status = status, response = body, headers = headers }
		assert(c:fetch(function(result) got = result end))
		return got
	end
	local holdout = golden.holdout
	assert(fetch(200, holdout.body, holdout.headers).lineup.delivery == "holdout")
	local ready = golden.ready
	local bad_responses = { {ready.body, holdout.headers}, {ready.body, {}},
		{ready.body, { ETag = "W/" .. ready.headers.ETag }}, {ready.body .. " ", ready.headers} }
	for i, response in ipairs(bad_responses) do
		local rejected = fetch(200, response[1], response[2])
		assert(rejected.from_cache and rejected.error == "malformed_response" and rejected.lineup.delivery == "holdout",
			"invalid ready response replaced holdout (validator case " .. i .. ")")
	end
	local renewed = fetch(304, "", holdout.headers)
	assert(renewed.ok and renewed.lineup.delivery == "holdout" and requests[#requests].headers["If-None-Match"] == holdout.headers.ETag)
end)
run(function()
	for _, segment in ipairs({ ".", ".." }) do
		assert(lineup.build_url("https://app.example.com", segment, "app", "env", "google_play", "1.0") == nil, "dot workspace admitted")
		assert(lineup.build_url("https://app.example.com", "ws", segment, "env", "google_play", "1.0") == nil, "dot app admitted")
		assert(lineup.build_url("https://app.example.com", "ws", "app", segment, "google_play", "1.0") == nil, "dot environment admitted")
		assert(lineup.build_url("https://app.example.com", "ws", "app", "env", "google_play", "1.0", { segment }))
	end
end)
run(function()
	local c = lineup.new(cfg())
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(c:fetch(function(result) result.lineup.placements[1].entries[1].texts[1].title = "Changed" end))
	assert(c:current().placements[1].entries[1].texts[1].title == "Puzzle Peak", "callback modified retained lineup")
	c:current().placements[1].entries[1].texts[1].title = "Changed"
	assert(c:current().placements[1].entries[1].texts[1].title == "Puzzle Peak", "current modified retained lineup")
end)
run(function()
	local conf = cfg()
	local c = lineup.new(conf)
	next_response = { status = 200, response = golden.ready.body, headers = golden.ready.headers }
	assert(c:fetch() and c:current())
	hold_callbacks = true
	local called = false
	assert(c:fetch(function() called = true end))
	conf.publishable_key = "sp_pub_rotated_key"
	assert(c:current() == nil, "prior credential still exposes cached lineup")
	held_callbacks[1]()
	assert(not called and c:current() == nil, "late response revived prior credential")
end)

local disk = {}
local remove = os.remove
local function copy(value)
	if type(value) ~= "table" then return value end
	local out = {}
	for key, item in pairs(value) do out[key] = copy(item) end
	return out
end
sys.get_save_file = function(namespace, filename) return namespace .. "/" .. filename end
sys.load = function(path) return copy(disk[path] or {}) end
sys.save = function(path, value) disk[path] = copy(value); return true end
os.remove = function(path) disk[path] = nil; return true end

run(function()
	local sha256, selector = require "shardpilot.sha256", require "shardpilot.promotions_selection"
	local actions = require "shardpilot.promotions_actions"
	for _, store in ipairs({"app_store", "google_play"}) do
		disk = {}
		local id = store == "app_store" and "12345678" or "com.example.peak"
		local source = golden.ready.body:gsub("google_play", store):gsub("com%.example%.peak", id)
		local reader = lineup.new(cfg({store = store}))
		local function accept(body)
			local tag = '"g8-' .. sha256(body) .. '"'
			next_response = { status = 200, response = body, headers = {etag = tag} }
			assert(reader:fetch())
			return tag
		end
		accept(source)
		reader.cached_media = function() return "icon" end
		local selection = selector.new(reader)
		local context = { age = 18, presentation_allowed = true, offline = true }
		local function card()
			local cards = selection:promotion_lineup(store, "more_games", context)
			assert(#cards == 1)
			return cards[1]
		end
		local first = card()
		accept((source:gsub("{", '{"future":{"array":[1,false]},')))
		local second = card()
		for _, key in ipairs({"title", "line", "promotion_key", "creative_version_id", "store_id"}) do
			assert(first[key] == second[key], key)
		end
		local events, opened = {}, {}
		local actor = actions.new(selection, function() return true end, function(event) events[#events + 1] = event end,
			function(url) opened[#opened + 1] = url; return true end)
		assert(not actor:has_promotion_demo(actor:bind(second), context))
		local tag = accept(with_demo(source))
		local handle = actor:bind(card())
		assert(actor:report_promotion_shown(handle, context))
		socket.now = socket.now + 299
		assert(actor:open_promotion_demo(handle, context))
		assert(opened[1] == demo_url .. "#" .. store .. ":" .. id)
		socket.now = socket.now + 1
		assert(card().title == first.title)
		assert(not actor:has_promotion_demo(handle, context) and not actor:open_promotion_demo(handle, context))
		next_response = {status = 304, response = "", headers = {etag = tag}}
		assert(reader:fetch() and actor:open_promotion_demo(handle, context))
		assert(#opened == 2 and #events == 1 and events[1] == "promotion_shown")
		accept(source)
		assert(not actor:open_promotion_demo(handle, context))
		assert(actor:report_promotion_closed(handle))
	end
end)

run(function()
	local c = lineup.new(cfg())
	local function reply(status, fixture)
		next_response = fixture and {status = status, response = fixture.body, headers = fixture.headers} or {status = status}
		assert(c:fetch())
	end
	reply(200, golden.ready)
	local _, record = next(disk)
	assert(#record.scope == 64 and not record.body:find("sp_pub_test_key", 1, true))
	socket.now = socket.now + 299
	assert(not c:needs_refresh())
	socket.now = socket.now + 1
	assert(c:needs_refresh() and c:current().delivery == "ready")
	c:close(); c = lineup.new(cfg()); reply(0)
	assert(c:current().delivery == "ready" and requests[#requests].headers["If-None-Match"] == golden.ready.headers.ETag)
	assert(c:fetch({app_version = "4", placements = {"secondary"}}) and requests[#requests].url:find("app_version=4", 1, true))
	assert(c:current().delivery == "ready" and requests[#requests].headers["If-None-Match"] == golden.ready.headers.ETag)
	reply(304, golden.unchanged)
	assert(not c:needs_refresh())
	socket.now = socket.now + 86401
	assert(c:current() == nil)
	socket.now = 1799971199 -- One second before the holdout ends.
	reply(200, golden.holdout)
	c:close(); c = lineup.new(cfg()); reply(0)
	assert(c:current().delivery == "holdout" and not c:needs_refresh())
	assert(not c:shelf_identity("google_play", nil, true))
	socket.now = socket.now + 1
	assert(c:needs_refresh() and c:current().delivery == "holdout")
	reply(401, golden.invalid_credential)
	c:close(); c = lineup.new(cfg()); reply(0)
	assert(c:current() == nil and requests[#requests].headers["If-None-Match"] == nil and next(disk) == nil)
end)

run(function()
	local c = lineup.new(cfg())
	next_response = {status = 200, response = golden.ready.body, headers = golden.ready.headers}
	assert(c:fetch())
	local _, record = next(disk); record.body = golden.holdout.body
	c = lineup.new(cfg()); next_response = {status = 0}
	assert(c:fetch() and c:current() == nil and next(disk) == nil, "corrupt durable body was accepted")
	next_response = {status = 200, response = golden.ready.body, headers = golden.ready.headers}
	assert(c:fetch())
	c = lineup.new(cfg({publishable_key = "sp_pub_rotated_key"})); next_response = {status = 0}
	assert(c:fetch() and c:current() == nil and next(disk) == nil, "durable lineup crossed credential scopes")
end)

run(function()
	local sha256 = require "shardpilot.sha256"
	local bytes = string.char(0, 255) .. "OK"
	local file = {sha256 = sha256(bytes), bytes = #bytes}
	local body = golden.ready.body:gsub('"bytes":632', '"bytes":4'):gsub(string.rep("a", 64), file.sha256)
	body = body:gsub('"https://media.example.com/"', '"https://first.example.com/","https://second.example.com/"')
	next_response = {status = 200, response = body, headers = {etag = '"g3-' .. sha256(body) .. '"'}}
	local c = lineup.new(cfg())
	assert(c:fetch())
	assert(not c:prefetch({sha256 = string.rep("0", 64), bytes = 4}, function() end) and #requests == 1)
	html5 = {}
	assert(not c:prefetch(file, function() end) and #requests == 1)
	html5 = nil
	local original_request = http.request
	http.request = function(url, method, callback, headers, _, options)
		assert(method == "GET" and next(headers) == nil and options.timeout == 2)
		requests[#requests + 1] = {url = url, options = options}
		callback(nil, nil, {status = 200, response = #requests == 2 and "bad!" or bytes})
	end
	local result
	assert(c:prefetch(file, function(value) result = value end) and result == bytes)
	assert(requests[2].url == "https://first.example.com/" .. file.sha256 and requests[3].url == "https://second.example.com/" .. file.sha256)
	assert(requests[2].options.ignore_cache == true and requests[3].options.ignore_cache == true, "creative request omitted native cache bypass")
	assert(c:cached_media(file) == bytes)
	local damaged = false
	for _, record in pairs(disk) do
		if record.body == bytes then record.body, damaged = "bad!", true end
	end
	assert(damaged, "missing creative to corrupt")
	assert(c:cached_media(file) == nil)
	result = nil
	assert(c:prefetch(file, function(value) result = value end) and result == bytes and c:cached_media(file) == bytes)
	http.request = original_request
end)

run(function()
	disk = {}
	local media, sha256 = require "shardpilot.promotions_media", require "shardpilot.sha256"
	local function download(body)
		local file = {sha256 = sha256(body), bytes = #body}
		next_response = {status = 200, response = body}
		local received
		assert(media.fetch({"https://media.example.com/"}, file, 2, function() return true end, function(data) received = data end))
		assert(received == body)
		return file
	end
	local first = download("old creative")
	assert(media.get(first) == "old creative")
	assert(require("shardpilot.storage").write_promotion_record(nil, "media-index", { files = "broken" }))
	local fresh = download("new creative")
	package.loaded["shardpilot.promotions_media"] = nil
	local restarted = require "shardpilot.promotions_media"
	assert(restarted.get(fresh) == "new creative", "verified bytes lost after index recovery")
	assert(not restarted.get(first))
	for _, record in pairs(disk) do assert(record.body ~= "old creative", "abandoned creative bytes") end
end)

run(function()
	disk = {}
	local media, sha256 = require "shardpilot.promotions_media", require "shardpilot.sha256"
	local function prefetch(body)
		local file = {sha256 = sha256(body), bytes = #body}
		next_response = {status = 200, response = body}
		assert(media.fetch({"https://media.example.com/"}, file, 2, function() return true end, function() end))
		return file
	end
	local a, b = prefetch("aaa"), prefetch("bbb")
	local files
	for _, entry in pairs(disk) do if entry.files then files = entry.files end end
	-- Fill the remaining slots in the saved fixture without hashing a full
	-- cache on every interpreter. Only a, b and the new downloads are read.
	local slot_bytes = math.floor((30000000 - 65536) / 256)
	local payload = string.rep("z", slot_bytes)
	for slot = 3, 256 do
		files[#files + 1] = {sha256 = string.format("%064x", slot), bytes = slot_bytes, slots = {slot}}
		assert(require("shardpilot.storage").write_promotion_record(nil, "media-slot-" .. slot, {body = payload}))
	end
	local function cache_bytes()
		local total = 0
		for _, record in pairs(disk) do total = total + #(record.body or "") end
		return total
	end
	local full = cache_bytes()
	assert(full > 29000000 and full + 65536 <= 30000000)
	assert(media.get(a) == "aaa")
	local c = prefetch("ccc")
	assert(media.get(b) == nil and media.get(a) == "aaa" and media.get(c) == "ccc", "incorrect LRU eviction")
	package.loaded["shardpilot.promotions_media"] = nil
	media = require "shardpilot.promotions_media"
	assert(cache_bytes() == full and media.get(c) == "ccc", "cache grew or lost the replacement across restart")
	assert(require("shardpilot.storage").write_promotion_record(nil, "media-index", {files = {{slots = {1, 1}}}}))
	local recovered = prefetch("recovered")
	assert(media.get(recovered) == "recovered" and cache_bytes() == #"recovered", "damaged index left orphan chunks")
	local save = sys.save
	local chunks = 0
	sys.save = function(path, record)
		if record.body then chunks = chunks + 1; if chunks == 2 then return false end end
		return save(path, record)
	end
	local partial = payload .. "!"
	local d = prefetch(partial)
	assert(chunks == 2)
	package.loaded["shardpilot.promotions_media"] = nil
	media = require "shardpilot.promotions_media"
	assert(media.get(d) == nil, "incomplete creative write was readable")
	sys.save = save
	prefetch(partial)
	assert(media.get(d) == partial, "unfinished reservation prevented a retry")
end)

run(function()
	disk = {}
	local sha256 = require "shardpilot.sha256"
	local prefix, entry = golden.ready.body:match('^(.-"entries":%[)(.*)%]%}%]%}$')
	local other, renamed = entry:gsub('"promotion_key":"winter"', '"promotion_key":"winter_two"')
	assert(renamed == 1)
	local function body_with(other_entry) return prefix .. entry .. "," .. other_entry .. "]}]}" end
	assert(lineup.parse_lineup(body_with(other)), "common campaign share was rejected")
	local c = lineup.new(cfg())
	next_response = {status = 200, response = golden.ready.body, headers = golden.ready.headers}
	assert(c:fetch())
	local document, tag, scope = c:selection_snapshot("google_play", socket.now * 1000, false)
	assert(document.delivery == "ready" and tag == golden.ready.headers.ETag and #scope == 64)
	local shelf_tag, shelf_scope = c:shelf_identity("google_play")
	assert(shelf_tag == tag and shelf_scope == scope)
	for _, share in ipairs({"0", "null"}) do
		local mixed, changed = other:gsub('"share_percent":70', '"share_percent":' .. share)
		assert(changed == 1)
		local body = body_with(mixed)
		assert(not lineup.parse_lineup(body))
		next_response = {status = 200, response = body, headers = {etag = '"g9-' .. sha256(body) .. '"'}}
		local got
		assert(c:fetch(function(result) got = result end))
		assert(got.error == "malformed_response" and got.from_cache)
		assert(c:current().placements[1].entries[1].share_percent == 70)
	end
	socket.now = socket.now + 300
	assert(not c:selection_snapshot("google_play", socket.now * 1000, false))
	assert(c:selection_snapshot("google_play", socket.now * 1000, true))
	assert(not c:selection_snapshot("app_store", socket.now * 1000, true))
	assert(not c:shelf_identity("google_play", nil, false))
	assert(c:shelf_identity("google_play", nil, true) == tag)
	assert(not c:shelf_identity("app_store", nil, true))
	c:close()
	assert(not c:shelf_identity("google_play", nil, true))
end)
run(function()
	disk = {}
	local sdk, sha256 = require "shardpilot.sdk", require "shardpilot.sha256"
	assert(type(sdk.show_more_games_shelf) == "function", "the packaged GUI has no SDK shelf entry point")
	local config = {ingest_url = "https://ingest.example.com", app_url = "https://app.example.com",
		workspace_key = "studio", app_key = "host", environment_key = "live", app_version = "3.2",
		platform = "android", publishable_key = "sp_pub_test_key", promotions_enabled = true, promotions_placements = {"more_games"}}
	local icon = "\137PNG\13\10\26\10\0\0\0\13IHDR\0\0\0\128\0\0\0\128" .. string.rep("\0", 9)
	local body = golden.ready.body:gsub('"bytes":632', '"bytes":' .. #icon):gsub(string.rep("a", 64), sha256(icon))
	next_response = {status = 200, response = body, headers = {etag = '"g9-' .. sha256(body) .. '"'}}
	hold_callbacks = true
	assert(sdk.init(config))
	sdk.update(0)
	assert(#requests == 1 and requests[1].url:find("placement=more_games", 1, true))
	held_callbacks[1]()
	next_response = {status = 200, response = icon}
	sdk.update(0)
	assert(#requests == 2 and not requests[2].headers.Authorization)
	held_callbacks[2]()
	local visible = false
	local view = {max_cards = 1, decode = function() return {width = 128, height = 128, buffer = "pixels"} end,
		add = function(_, _, title) assert(title == "Puzzle Peak"); return true end,
		set_open = function(_, on) visible = on end, remove = function() end}
	local context = {presentation_allowed = true, age = 18}
	local controller = assert(sdk.show_more_games_shelf("google_play", "more_games", context, view))
	assert(visible and not controller.actions)
	assert(not controller:play(1, context), "plain cards have no demo")
	assert(sdk.shutdown())
	assert(not controller:update(context) and not visible)
end)
run(function()
	local sdk = require "shardpilot.sdk"
	assert(sdk.supports("promotions_shelf"), "Promotions capability is missing before initialization")
	local storage = require "shardpilot.storage"
	local sha256 = require "shardpilot.sha256"
	local cfg = {ingest_url = "https://ingest.example.com", app_url = "https://app.example.com",
		workspace_key = "studio", app_key = "host", environment_key = "live", app_version = "3.2",
		platform = "android", publishable_key = "sp_pub_test_key", promotions_placements = {"more_games", "ad"}}
	local store, context = "google_play", {presentation_allowed = true, age = 18, orientation = "portrait"}
	local scope = {workspace_id = "studio", app_id = "host"}
	local result
	local function respond(value) result = value end
	disk = {}
	assert(not sdk.refresh_promotions(respond) and result.error == "not_initialized")
	assert(sdk.init(cfg))
	sdk.update(0)
	assert(#requests == 0 and not sdk.is_promotion_ready(store, "more_games", context))
	assert(not sdk.refresh_promotions(respond) and result.error == "promotions_unavailable")
	assert(#sdk.promotion_lineup(store, "more_games", context) == 0)
	assert(sdk.shutdown())

	local paused, restores, gain = false, 0, 0.35
	cfg.pause_for_promotion_demo = function()
		paused = true
		return function() paused, restores = false, restores + 1 end
	end
	cfg.promotions_enabled = true
	local file = "\137PNG\13\10\26\10\0\0\0\13IHDR\0\0\0\128\0\0\0\128" .. string.rep("\0", 9)
	local hash = sha256(file)
	local body = golden.ready.body:gsub('"bytes":632', '"bytes":' .. #file):gsub(string.rep("a", 64), hash)
	local prefix, placement = body:match('^(.-"placements":%[)(.*)%]%}$')
	local ad = placement:gsub('"more_games"', '"ad"'):gsub('"shelf"', '"interstitial"')
		:gsub('"kind":"icon"', '"kind":"image"'):gsub('"orientation":"any"', '"orientation":"portrait"')
		:gsub('"share_percent":70', '"share_percent":100')
	body = with_demo(prefix .. placement .. "," .. ad .. "]}")
	local tag = '"g9-' .. sha256(body) .. '"'
	next_response = {status = 200, response = body, headers = {etag = tag}}
	hold_callbacks = true
	assert(sdk.init(cfg))
	local other, err = sdk.new(cfg)
	assert(not other and err == "storage_scope_in_use")
	sdk.update(0)
	assert(#requests == 1 and requests[1].method == "GET")
	assert(requests[1].url:find("store=google_play&app_version=3.2&placement=more_games&placement=ad", 1, true))
	assert(requests[1].headers.Authorization == "Bearer sp_pub_test_key" and not requests[1].headers.Cookie)
	assert(requests[1].options.ignore_cache and not requests[1].body)
	held_callbacks[1]()
	assert(not sdk.is_promotion_ready(store, "more_games", context))
	next_response = {status = 200, response = file}
	sdk.update(0)
	assert(#requests == 2 and requests[2].url:find(hash, 1, true))
	assert(not requests[2].headers.Authorization and not requests[2].headers.Cookie)
	held_callbacks[2]()
	assert(sdk.refresh_promotions(respond) and result.delivery == "ready" and result.from_cache and not result.lineup)
	assert(sdk.is_promotion_ready(store, "more_games", context))
	local card = assert(sdk.promotion_lineup(store, "ad", context)[1])
	assert(card.image_bytes == file and not card.rendition and not card.scope)
	assert(sdk.has_promotion_demo(card, context))
	assert(not sdk.open_promotion_demo(card, context))
	assert(not sdk.report_promotion_shown({title = card.title}, context))
	assert(sdk.report_promotion_shown(card, context) and not sdk.is_promotion_ready(store, "ad", context))
	assert(next(storage.load_promotion_record(scope, "counters")) == nil)

	window = { WINDOW_EVENT_FOCUS_LOST = 1, WINDOW_EVENT_FOCUS_GAINED = 2 }
	assert(sdk.on_window_event(1))
	socket.now = socket.now + 30
	assert(sdk.on_window_event(2) and sdk.is_promotion_ready(store, "ad", context))
	assert(sdk.set_promotions_counters_consent(true))
	assert(sdk.report_promotion_shown(assert(sdk.promotion_lineup(store, "ad", context)[1]), context))
	assert(next(storage.load_promotion_record(scope, "counters")) ~= nil)

	local visible, opened, play = false, nil, false
	sys.open_url = function(url) opened = url; return true end
	local renderer = {max_cards = 1, decode = function() return {width = 128, height = 128, buffer = "pixels"} end,
		add = function(_, _, title) assert(title == "Puzzle Peak"); return true end,
		set_open = function(_, value) visible = value end, remove = function() end}
	renderer.set_demo = function(_, _, ready) play = ready end
	local controller = assert(sdk.show_more_games_shelf(store, "more_games", context, renderer))
	local expected = demo_url .. "#google_play:com.example.peak"
	assert(play and controller:play(1, context) and opened == expected)
	local native_url
	shardpilot_demo = { open = function(url) native_url = url; return true end }
	opened = nil
	assert(controller:play(1, context) and native_url == expected and not opened, "missing native handoff")
	assert(controller:click(1, context) and opened == "https://play.google.com/store/apps/details?id=com.example.peak")
	local was_sound, panel = sound, false
	sound = {get_group_gain = function() return gain end, set_group_gain = function(_, value) gain = value end}
	shardpilot_demo.is_open = function() return panel end
	shardpilot_demo.open = function(url) panel = url == expected; return panel end
	assert(controller:play(1, context) and paused and gain == 0, "pause and mute the game before showing the demo")
	assert(not controller:play(1, context))
	panel = false
	sdk.update(0)
	sdk.update(0)
	assert(not paused and gain == 0.35 and restores == 1, "restore the earlier gain once")
	shardpilot_demo.open = function() return false end
	assert(not controller:play(1, context) and gain == 0.35 and not paused and restores == 2)
	gain = 0
	shardpilot_demo.open = function() panel = true; return true end
	assert(controller:play(1, context) and paused and gain == 0)
	panel = false
	sdk.update(0)
	assert(not paused and gain == 0 and restores == 3, "keep a muted host muted")
	shardpilot_demo, sound = nil, was_sound
	assert(visible and controller:update(context))
	assert(not sdk.has_promotion_demo(card, {presentation_allowed = true, child = true, age = 18}))
	assert(not sdk.has_promotion_demo(card, {presentation_allowed = true, age = 12}))
	assert(not sdk.has_promotion_demo(card, {presentation_allowed = false, age = 18}))
	opened = nil
	assert(sdk.open_promotion_demo(card, context) and opened == expected)
	assert(visible and not controller.actions and controller:click(1, context))
	assert(opened == "https://play.google.com/store/apps/details?id=com.example.peak")
	context.offline = true
	socket.now = socket.now + 270
	opened = nil
	assert(controller:update(context) and visible and not play)
	assert(not controller:play(1, context) and not opened, "the stale shelf must not launch a demo")
	assert(not controller:update({child = true, presentation_allowed = false}))
	assert(next(storage.load_promotion_record(scope, "counters")) == nil, "child context retained owned counters")
	assert(sdk.set_promotions_counters_consent(true))
	assert(sdk.report_promotion_shown(assert(sdk.promotion_lineup(store, "ad", context)[1]), context))

	socket.now = socket.now + 300
	assert(sdk.on_window_event(1) and sdk.on_window_event(2))
	assert(#requests == 3 and requests[3].headers["If-None-Match"] == tag)
	assert(sdk.shutdown())
	local newer = body:gsub('"lineup_version":8', '"lineup_version":9')
	local new_tag = '"g10-' .. sha256(newer) .. '"'
	hold_callbacks = false
	next_response = {status = 200, response = newer, headers = {etag = new_tag}}
	local handle = assert(sdk.new(cfg))
	handle:update(0)
	assert(#requests == 4 and storage.load_promotion_record(scope, "lineup").etag == new_tag)
	held_callbacks[3]({status = 200, response = body, headers = {etag = tag}})
	assert(storage.load_promotion_record(scope, "lineup").etag == new_tag, "late response overwrote the new owner's cache")
	assert(not controller:update(context) and not visible and not sdk.report_promotion_shown(card, context))
	assert(handle:shutdown())

	cfg.promotions_enabled = false
	handle = assert(sdk.new(cfg))
	assert(handle:set_promotions_counters_consent(false), "disabled owner rejected counter withdrawal")
	assert(next(storage.load_promotion_record(scope, "counters")) == nil)
	assert(handle:shutdown())

	cfg.promotions_enabled = true
	handle = assert(sdk.new(cfg))
	handle:update(0)
	assert(#requests == 4 and handle:is_promotion_ready(store, "more_games", context), "fresh stored tag caused a network request")
	assert(handle:shutdown())
end)

run(function()
	disk = {}
	local store, key = "google_play", "abcdefghijklmnopqrstuQ"
	local function linked(code)
		return (with_demo(golden.ready.body):gsub('"promotion_key":', '"link":{"code":"' .. code .. '"},"promotion_key":'))
	end
	local body = linked(key)
	local reader = lineup.new(cfg())
	next_response = {status = 200, response = body, headers = {etag = '"g9-' .. require("shardpilot.sha256")(body) .. '"'}}
	assert(reader:fetch())
	reader.cached_media = function() return "icon" end
	local selector = require("shardpilot.promotions_selection").new(reader)
	local granted, opened = false, {}
	local actions = require("shardpilot.promotions_actions").new(selector, function() return true end,
		function() end,
		function(url) opened[#opened + 1] = url; return true end, nil, function() return granted end)
	local context = {age = 18, presentation_allowed = true}
	local card = assert(selector:promotion_lineup(store, "more_games", context)[1])
	local handle = actions:bind(card)
	assert(actions:report_promotion_shown(handle, context))
	local function tap(fragment, target)
		assert(actions:open_promotion_demo(handle, context))
		assert(opened[#opened] == demo_url .. "#" .. fragment, "unexpected demo fragment")
		assert(actions:open_promotion_store(handle, context))
		assert(opened[#opened] == target, "unexpected store destination")
	end
	local play = "https://play.google.com/store/apps/details?id=com.example.peak"
	tap("google_play:com.example.peak", play)
	granted = true
	tap("link:" .. key, "https://shpl.app/l/" .. key)
	granted = false
	tap("google_play:com.example.peak", play)
	assert(not lineup.parse_lineup(linked("short")))
	assert(not lineup.parse_lineup(linked("abcdefghijklmnopqrstuZ")))
	assert(not lineup.parse_lineup((body:gsub("google_play", "app_store"))))
end)

local function open_shelf_refresh(replacement)
	local sha256 = require "shardpilot.sha256"
	local file = "\137PNG\13\10\26\10\0\0\0\13IHDR\0\0\0\128\0\0\0\128" .. string.rep("\0", 9)
	local body = with_demo(golden.ready.body:gsub('"bytes":632', '"bytes":' .. #file):gsub(string.rep("a", 64), sha256(file)))
	local tag = '"g9-' .. sha256(body) .. '"'
	disk = {}
	local reader = lineup.new(cfg())
	next_response = {status = 200, response = body, headers = {etag = tag}}
	assert(reader:fetch())
	reader.cached_media = function() return file end
	local selector = require("shardpilot.promotions_selection").new(reader)
	local events = {}
	local actions = require("shardpilot.promotions_actions").new(selector, function() return true end,
		function(name) events[#events + 1] = name end)
	local visible, play
	local view = require("shardpilot.promotions_shelf").new(selector, actions, {
		max_cards = 1, decode = function() return {width = 128, height = 128, buffer = "pixels"} end,
		add = function() return true end, remove = function() end,
		set_open = function(_, active) visible = active end, set_demo = function(_, _, active) play = active end,
	})
	local context = {age = 18, presentation_allowed = true}
	assert(view:show("google_play", "more_games", context) and visible and play)
	hold_callbacks = true
	socket.now = socket.now + 300
	assert(reader:fetch({if_stale = true}) and requests[2].headers["If-None-Match"] == tag)
	assert(view:update(context) and visible, "the open shelf closed before the refresh answered")
	assert(not play and not selector:is_promotion_ready("google_play", "more_games", context))
	socket.now = socket.now + 59
	assert(view:update(context) and visible)
	held_callbacks[1]({status = 304, response = "", headers = {etag = tag}})
	assert(view:update(context) and visible and play and #events == 1)
	socket.now = socket.now + 300
	assert(reader:fetch({if_stale = true}))
	if replacement then
		held_callbacks[2]({status = 200, response = replacement.body, headers = replacement.headers})
		assert(not view:update(context) and not visible and events[2] == "promotion_closed")
		return
	end
	held_callbacks[2]({status = 0})
	socket.now = socket.now + 59
	assert(view:update(context) and visible and not play)
	socket.now = socket.now + 1
	assert(not view:update(context) and not visible and #events == 2 and events[2] == "promotion_closed")
end
run(open_shelf_refresh)
run(function() open_shelf_refresh(golden.off) end)
run(function() open_shelf_refresh(golden.eligible_empty) end)

os.remove = remove
print(string.format("test_promotions_lineup: %d passed", passed))
