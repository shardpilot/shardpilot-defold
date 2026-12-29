package.path = "./?.lua;./?/init.lua;" .. package.path

socket = {
	now = 1770000000,
	gettime = function()
		socket.now = socket.now + 0.05
		return socket.now
	end,
}

local saved_files = {}
local sys_info_calls = 0
local last_sys_info_opts = nil
local forbidden_field_read = nil
local current_sys_info = {
	system_name = "Android",
	system_version = "15",
	manufacturer = "samsung",
	device_model = "SM-A155F",
}

local function guarded_sys_info(raw)
	local copy = {}
	for k, v in pairs(raw) do copy[k] = v end
	return setmetatable(copy, {
		__index = function(_, key)
			if key == "device_ident" or key == "ad_ident" or key == "user_agent" then
				forbidden_field_read = key
			end
			return nil
		end,
	})
end

sys = {
	get_sys_info = function(opts)
		sys_info_calls = sys_info_calls + 1
		last_sys_info_opts = opts
		return guarded_sys_info(current_sys_info)
	end,
	get_save_file = function(app, name)
		return app .. "/" .. name
	end,
	load = function(path)
		local stored = saved_files[path]
		if not stored then return {} end
		local function deep_copy(v)
			if type(v) ~= "table" then return v end
			local out = {}
			for k, val in pairs(v) do out[k] = deep_copy(val) end
			return out
		end
		return deep_copy(stored)
	end,
	save = function(path, tbl)
		local function deep_copy(v)
			if type(v) ~= "table" then return v end
			local out = {}
			for k, val in pairs(v) do out[k] = deep_copy(val) end
			return out
		end
		saved_files[path] = deep_copy(tbl)
		return true
	end,
}

local function encode_string(value)
	return '"' .. tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function encode_value(value)
	local t = type(value)
	if t == "table" then
		local is_array, max = true, 0
		for key in pairs(value) do
			if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then
				is_array = false
				break
			end
			if key > max then max = key end
		end
		local parts = {}
		if is_array and max > 0 then
			for i = 1, max do parts[#parts + 1] = encode_value(value[i]) end
			return "[" .. table.concat(parts, ",") .. "]"
		end
		local keys = {}
		for key in pairs(value) do keys[#keys + 1] = key end
		table.sort(keys)
		for _, key in ipairs(keys) do
			if value[key] ~= nil then
				parts[#parts + 1] = encode_string(key) .. ":" .. encode_value(value[key])
			end
		end
		return "{" .. table.concat(parts, ",") .. "}"
	elseif t == "string" then
		return encode_string(value)
	elseif t == "number" or t == "boolean" then
		return tostring(value)
	end
	return "null"
end

local function json_decode(text)
	local pos = 1
	local parse_value
	local function skip_ws()
		local _, stop = string.find(text, "^[ \t\r\n]*", pos)
		pos = stop + 1
	end
	local function parse_string()
		pos = pos + 1
		local parts = {}
		while pos <= #text do
			local c = text:sub(pos, pos)
			if c == '"' then pos = pos + 1 return table.concat(parts) end
			if c == "\\" then
				pos = pos + 1
				local e = text:sub(pos, pos)
				if e == "n" then parts[#parts + 1] = "\n"
				elseif e == "r" then parts[#parts + 1] = "\r"
				elseif e == "t" then parts[#parts + 1] = "\t"
				else parts[#parts + 1] = e end
				pos = pos + 1
			else
				parts[#parts + 1] = c
				pos = pos + 1
			end
		end
		error("unterminated string")
	end
	parse_value = function()
		skip_ws()
		local c = text:sub(pos, pos)
		if c == '"' then return parse_string()
		elseif c == "{" then
			pos = pos + 1
			local obj = {}
			skip_ws()
			if text:sub(pos, pos) == "}" then pos = pos + 1 return obj end
			while true do
				skip_ws()
				local k = parse_string()
				skip_ws()
				assert(text:sub(pos, pos) == ":")
				pos = pos + 1
				obj[k] = parse_value()
				skip_ws()
				local sep = text:sub(pos, pos)
				if sep == "}" then pos = pos + 1 return obj end
				assert(sep == ",")
				pos = pos + 1
			end
		elseif c == "[" then
			pos = pos + 1
			local arr = {}
			skip_ws()
			if text:sub(pos, pos) == "]" then pos = pos + 1 return arr end
			while true do
				arr[#arr + 1] = parse_value()
				skip_ws()
				local sep = text:sub(pos, pos)
				if sep == "]" then pos = pos + 1 return arr end
				assert(sep == ",")
				pos = pos + 1
			end
		elseif text:sub(pos, pos + 3) == "true" then pos = pos + 4 return true
		elseif text:sub(pos, pos + 4) == "false" then pos = pos + 5 return false
		elseif text:sub(pos, pos + 3) == "null" then pos = pos + 4 return nil
		else
			local num = text:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
			assert(num and #num > 0, "unexpected json at " .. pos)
			pos = pos + #num
			return tonumber(num)
		end
	end
	return parse_value()
end

json = {
	encode = encode_value,
	decode = json_decode,
}

local requests = {}
local http_handler = nil

http = {
	request = function(url, method, callback, headers, body, options)
		requests[#requests + 1] = { url = url, method = method, headers = headers, body = body, options = options }
		if http_handler then
			http_handler(url, method, callback, headers, body, options)
			return
		end
		callback(nil, nil, { status = 202, response = '{"accepted":1}' })
	end,
}

local platform = require "shardpilot.platform"
local client_mod = require "shardpilot.client"
local crash_mod = require "shardpilot.crash"

local failures = 0
local function check(cond, msg)
	if not cond then
		failures = failures + 1
		print("FAIL: " .. msg)
	end
end

local app_seq = 0
local function make_config(overrides)
	app_seq = app_seq + 1
	local cfg = {
		ingest_url = "https://ingest.example.test",
		workspace_key = "ws-dev",
		app_key = "app-dev-" .. tostring(app_seq),
		environment_key = "production",
		app_version = "1.0.0",
		app_build = "10",
		source = "client",
		platform = "android",
		publishable_key = "sp_ingest_test_key",
		request_compression_enabled = false,
	}
	if overrides then
		for k, v in pairs(overrides) do cfg[k] = v end
	end
	return cfg
end

local function all_batch_events()
	local events = {}
	for _, req in ipairs(requests) do
		if req.url:find("/v1/events:batch", 1, true) and type(req.body) == "string" then
			local decoded = json.decode(req.body)
			for _, ev in ipairs(decoded.events or {}) do
				events[#events + 1] = ev
			end
		end
	end
	return events
end

-- 1. Normalization table across platforms and edge cases.
do
	check(platform.normalize_os_name("Android") == "android", "android os_name")
	check(platform.normalize_os_name("iPhone OS") == "ios", "ios os_name")
	check(platform.normalize_os_name("Darwin") == "macos", "macos os_name")
	check(platform.normalize_os_name("Windows") == "windows", "windows os_name")
	check(platform.normalize_os_name("Linux") == "linux", "linux os_name")
	check(platform.normalize_os_name("HTML5") == "web", "web os_name")
	check(platform.normalize_os_name("FreeBSD") == nil, "unknown os_name nil")

	check(platform.normalize_os_version("android", "15") == "15", "android 15")
	check(platform.normalize_os_version("android", "Android OS 14 / API-34 (UP1A.231005.007)") == "14", "android strips api/build")
	check(platform.normalize_os_version("android", "API 35") == nil, "android rejects api-only")
	check(platform.normalize_os_version("ios", "18.2") == "18.2", "ios 18.2")
	check(platform.normalize_os_version("macos", "Version 15.2 (Build 24C101)") == "15.2", "macos strips build")
	check(platform.normalize_os_version("windows", "11") == "11", "windows 11")
	check(platform.normalize_os_version("windows", "10.0.22631") == "10.0", "windows strips 3rd build part")
	check(platform.normalize_os_version("windows", "10.0.22631.4317") == "10.0", "windows strips 4th ubr part")
	check(platform.normalize_os_version("linux", "6.8.0-45-generic") == nil, "linux omits os_version")
	check(platform.normalize_os_version("web", "1.0") == nil, "web omits os_version")

	check(platform.normalize_device_model("android", "samsung", "SM-A155F") == "samsung SM-A155F", "android maker + model")
	check(platform.normalize_device_model("android", "Google", "Google Pixel 8") == "Google Pixel 8", "android dedup maker")
	check(platform.normalize_device_model("ios", "Apple", "iPhone15,2") == "iPhone15,2", "ios hardware code only")
	check(platform.normalize_device_model("windows", "Lenovo", "ThinkPad X1") == nil, "windows omits device_model")
	check(platform.normalize_device_model("macos", "Apple", "Mac14,2") == nil, "macos omits device_model")
	check(platform.normalize_device_model("linux", "Generic", "Workstation") == nil, "linux omits device_model")
	check(platform.normalize_device_model("web", "Vendor", "Browser") == nil, "web omits device_model")
	check(platform.normalize_device_model("android", "samsung", "SM\7A155F") == nil, "control char rejected")
	check(platform.normalize_device_model("android", "samsung", "unknown") == nil, "unknown model rejected")

	local long_model = string.rep("A", 80)
	local truncated = platform.normalize_device_model("ios", "Apple", long_model)
	check(truncated == string.rep("A", 64), "64-char cap enforced")

	-- UTF-8 multi-byte boundary safety at 64 bytes (63 ASCII + 2-byte char = 65 bytes).
	local utf8_model = string.rep("X", 63) .. "\195\169"
	local utf8_trunc = platform.normalize_device_model("ios", "Apple", utf8_model)
	check(utf8_trunc == string.rep("X", 63), "utf8 truncation stays valid")

	-- platform.device_details() passes ignore_secure = true and never touches device_ident/ad_ident.
	forbidden_field_read = nil
	last_sys_info_opts = nil
	local det = platform.device_details()
	check(det and det.os_name == "android" and det.os_version == "15" and det.device_model == "samsung SM-A155F",
		"device_details android")
	check(last_sys_info_opts and last_sys_info_opts.ignore_secure == true, "ignore_secure = true passed")
	check(forbidden_field_read == nil, "forbidden secure fields never read")
end

-- 2. Config validation for device_details_enabled.
do
	local bad, err = client_mod.new(make_config({ device_details_enabled = "yes" }))
	check(bad == nil and err == "invalid_device_details_enabled", "rejects non-boolean device_details_enabled")
end

-- 3. Zero reads when undecided, denied, denied_forced_minor, or switch off.
do
	sys_info_calls = 0
	requests = {}
	local c_unknown = assert(client_mod.new(make_config()))
	local ok, err = c_unknown:session_start()
	check(not ok and err == "consent_unknown", "unknown blocks session_start")
	check(sys_info_calls == 0, "unknown never reads sys_info")
	c_unknown:shutdown()

	sys_info_calls = 0
	requests = {}
	local c_denied = assert(client_mod.new(make_config()))
	c_denied:set_consent(false)
	ok, err = c_denied:session_start()
	check(not ok and err == "consent_denied", "denied blocks session_start")
	check(sys_info_calls == 0, "denied never reads sys_info")
	for _, req in ipairs(requests) do
		check(not (req.body or ""):find("device_model", 1, true), "consent receipt has no device_model")
		check(not (req.body or ""):find("os_version", 1, true), "consent receipt has no os_version")
	end
	c_denied:shutdown()

	sys_info_calls = 0
	requests = {}
	local c_minor = assert(client_mod.new(make_config()))
	c_minor:set_consent("denied_forced_minor")
	ok, err = c_minor:session_start()
	check(not ok and err == "consent_denied", "forced_minor blocks session_start")
	check(sys_info_calls == 0, "forced_minor never reads sys_info")
	c_minor:shutdown()

	sys_info_calls = 0
	requests = {}
	local c_off = assert(client_mod.new(make_config({ device_details_enabled = false })))
	c_off:set_consent(true)
	check(c_off:session_start() == true, "switch-off session_start succeeds")
	c_off:flush()
	check(sys_info_calls == 0, "switch-off never reads sys_info")
	local events = all_batch_events()
	check(#events == 1 and events[1].event_name == "app.session_started", "switch-off sends session_started")
	check(events[1].os_name == nil and events[1].os_version == nil and events[1].device_model == nil,
		"switch-off omits all 3 fields")
	c_off:shutdown()
end

-- 4. Granted: stamped ONLY on app.session_started, absent on other events, batch growth < 100 bytes.
do
	sys_info_calls = 0
	requests = {}
	current_sys_info = {
		system_name = "Android",
		system_version = "15",
		manufacturer = "samsung",
		device_model = "SM-A155F",
	}
	local c = assert(client_mod.new(make_config()))
	c:set_consent(true)
	check(c:session_start() == true, "granted session_start succeeds")
	check(c:track("level_start", { level = 1 }) == true, "track succeeds")
	check(c:screen_view("home") == true, "screen_view succeeds")
	check(c:session_end("exit") == true, "session_end succeeds")
	c:flush()
	check(sys_info_calls == 1, "sys_info read lazily once across full session")

	local events = all_batch_events()
	check(#events == 4, "all 4 events sent")
	check(events[1].event_name == "app.session_started", "first is session_started")
	check(events[1].os_name == "android", "session_started os_name")
	check(events[1].os_version == "15", "session_started os_version")
	check(events[1].device_model == "samsung SM-A155F", "session_started device_model")
	for i = 2, #events do
		check(events[i].os_name == nil and events[i].os_version == nil and events[i].device_model == nil,
			"non-session event " .. tostring(events[i].event_name) .. " omits device details")
	end
	local with_bytes = #json.encode(events[1])
	events[1].os_name, events[1].os_version, events[1].device_model = nil, nil, nil
	local without_bytes = #json.encode(events[1])
	check(with_bytes - without_bytes < 100, "device details overhead < 100 bytes")
	c:shutdown()
end

-- 5. Non-objection admitted (using real golden server fixture): stamps app.session_started, omits on track.
do
	sys_info_calls = 0
	requests = {}
	current_sys_info = {
		system_name = "iPhone OS",
		system_version = "18.2",
		manufacturer = "Apple",
		device_model = "iPhone15,2",
	}
	local f = assert(io.open("test/golden/advisory-non-objection.not-asked.v1.json", "rb"))
	local golden = json.decode(f:read("*a"))
	f:close()
	local golden_req = json.decode(golden.golden.request)
	local record = {}
	for _, key in ipairs({ "advisory", "age_evidence_class", "attestation", "notice_version", "notice_locale", "policy_version" }) do
		record[key] = golden_req[key]
	end
	http_handler = function(url, _, callback)
		if url:find("/consent", 1, true) then
			callback(nil, nil, { status = 200, response = golden.golden.response })
		else
			callback(nil, nil, { status = 202, response = '{"accepted":1}' })
		end
	end
	local c = assert(client_mod.new(make_config({ platform = "ios" })))
	local ok = c:record_non_objection(record)
	check(ok == true, "non_objection accepted")
	check(c:session_start() == true, "non_objection session_start succeeds")
	check(c:track("quest_done") == true, "non_objection track succeeds")
	c:flush()
	http_handler = nil
	local events = all_batch_events()
	check(#events == 2, "non_objection sent 2 events")
	if #events >= 2 then
		check(events[1].os_name == "ios" and events[1].os_version == "18.2" and events[1].device_model == "iPhone15,2",
			"non_objection session_started carries ios device details")
		check(events[2].os_name == nil and events[2].os_version == nil and events[2].device_model == nil,
			"non_objection track omits device details")
	end
	c:shutdown()
end

-- 6. 2,048-byte guard: drop all 3 fields so session_started still ships.
do
	sys_info_calls = 0
	requests = {}
	current_sys_info = {
		system_name = "Android",
		system_version = "15",
		manufacturer = "samsung",
		device_model = "SM-A155F",
	}
	local c_base = assert(client_mod.new(make_config({ device_details_enabled = false })))
	c_base:set_consent(true)
	assert(c_base:session_start({ pad = "" }))
	c_base:flush()
	local base_len = #json.encode(all_batch_events()[1])
	c_base:shutdown()

	-- Fill pad so envelope without device details is 2020 bytes (<= 2048),
	-- while adding ~72 bytes of device details would exceed 2048.
	local pad_len = 2020 - base_len
	requests = {}
	local c_fit = assert(client_mod.new(make_config()))
	c_fit:set_consent(true)
	local ok, err = c_fit:session_start({ pad = string.rep("p", pad_len) })
	check(ok == true and err == nil, "oversized-with-details session_start falls back and succeeds")
	c_fit:flush()
	local events = all_batch_events()
	check(#events == 1 and events[1].event_name == "app.session_started", "fallback session_started sent")
	check(#json.encode(events[1]) <= 2048, "fallback envelope <= 2048 bytes")
	check(events[1].os_name == nil and events[1].os_version == nil and events[1].device_model == nil,
		"fallback omits all 3 device detail fields")

	-- Still refuses when props alone push beyond 2048 bytes.
	local ok_big, err_big = c_fit:session_start({ pad = string.rep("q", 2100) })
	check(not ok_big and err_big == "event_too_large", "still refuses truly oversized session_start")
	c_fit:shutdown()
end

-- 7. Spool persistence & replay: original values survive without re-reading sys_info.
do
	requests = {}
	sys_info_calls = 0
	current_sys_info = {
		system_name = "Android",
		system_version = "15",
		manufacturer = "samsung",
		device_model = "SM-A155F",
	}
	local cfg = make_config({ spool_enabled = true })
	http_handler = function(url, _, callback)
		if url:find("/v1/events:batch", 1, true) then
			callback(nil, nil, { status = 503, response = '{"error":"unavailable"}' })
		else
			callback(nil, nil, { status = 202, response = '{"accepted":1}' })
		end
	end
	local c1 = assert(client_mod.new(cfg))
	c1:set_consent(true)
	assert(c1:session_start())
	assert(c1:persist())
	local storage = require "shardpilot.storage"
	storage.release_scope(c1.storage_claim)

	-- Swap runtime device info and reset counter before replay launch.
	current_sys_info = {
		system_name = "iPhone OS",
		system_version = "18.2",
		manufacturer = "Apple",
		device_model = "iPhone15,2",
	}
	sys_info_calls = 0
	requests = {}
	http_handler = nil
	local c2 = assert(client_mod.new(cfg))
	c2:flush()
	local replayed = all_batch_events()
	check(#replayed == 1 and replayed[1].event_name == "app.session_started", "spooled session_started replayed")
	if #replayed >= 1 then
		check(replayed[1].os_name == "android" and replayed[1].os_version == "15"
			and replayed[1].device_model == "samsung SM-A155F", "spooled values preserved verbatim")
	end
	check(sys_info_calls == 0, "spool replay never re-reads sys_info")
	c2:shutdown()
end

-- 8. Crash reports and remote config never receive device_model.
do
	requests = {}
	local cc = assert(crash_mod.new({
		crash_url = "https://crash.example.test",
		crash_key = "sp_crash_test_key",
		app_key = "app-crash-dd",
		app_version = "1.0.0",
		platform = "android",
	}))
	cc:emit({
		exception = { type = "lua_error", reason = "boom" },
		threads = {
			{ id = "main", crashed = true, frames = { { ["function"] = "game.update", file = "game.lua", line = 10 } } },
		},
	})
	cc:shutdown()
	check(#requests >= 1, "crash report dispatched")
	for _, req in ipairs(requests) do
		check(not (req.body or ""):find("device_model", 1, true), "crash report never carries device_model")
	end

	requests = {}
	http_handler = function(url, _, callback)
		if url:find("/config/v1/", 1, true) then
			callback(nil, nil, { status = 200, response = '{"flags":{}}' })
		else
			callback(nil, nil, { status = 202, response = '{"accepted":1}' })
		end
	end
	local c_rc = assert(client_mod.new(make_config({
		app_url = "https://config.example.test",
		remote_config_enabled = true,
	})))
	c_rc:set_consent(true)
	c_rc:fetch_remote_config()
	http_handler = nil
	for _, req in ipairs(requests) do
		if req.url:find("/config/v1/", 1, true) then
			check(not (req.body or ""):find("device_model", 1, true), "remote config has no device_model")
			check(not (req.body or ""):find("os_version", 1, true), "remote config has no os_version")
		end
	end
	c_rc:shutdown()
end

if failures > 0 then
	print(string.format("FAILED (%d failure(s))", failures))
	os.exit(1)
end
print("test_device_details: PASS")
