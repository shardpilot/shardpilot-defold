package.path = "./?.lua;./?/init.lua;" .. package.path

local now, requests, tasks, saved = 1800000000, {}, {}, {}
socket = { gettime = function() return now end }
sys = {
	get_sys_info = function() return { system_name = "Linux" } end,
	get_save_file = function(dir, name) return dir .. "/" .. name end,
	load = function(path) return saved[path] or {} end,
	save = function(path, value) saved[path] = value; return true end,
}
timer = { delay = function(_, _, run) tasks[#tasks + 1] = run end }
http = { request = function(url, method, callback, headers, body)
	requests[#requests + 1] = { url = url, method = method, headers = headers, body = body,
		reply = function(code) callback(nil, nil, { status = code }) end }
end }
json = { encode = function() return "{}" end }

local crash = require "shardpilot.crash"
local storage = require "shardpilot.storage"
local app = "example-game"
local scope = { workspace_id = "studio", app_id = app }
assert(storage.save(scope, { consent_analytics = "granted" }))
local client = assert(require("shardpilot.client").new({
	ingest_url = "https://example.invalid", workspace_key = scope.workspace_id,
	app_key = app, environment_key = "test", app_version = "1",
	token_provider = function() error("unexpected analytics delivery") end,
}))
local config = {
	app_key = app, crash_key = "example-only", app_version = "1",
	crash_url = "https://reports.example.invalid", previous_crash_capture_enabled = false,
}
local function session(expected)
	local props = { crash_reporting = "caller", menu = true }
	assert(client:session_start(props))
	local event = client.queue.items[#client.queue.items]
	assert(event.event_name == "app.session_started")
	assert(event.props.crash_reporting == expected, "expected " .. tostring(expected))
	assert(event.props.menu and props.crash_reporting == "caller")
	return event
end
local function step()
	local queue = tasks
	tasks = {}
	for _, run in ipairs(queue) do run() end
end
local function start()
	requests = {}
	assert(crash.init(config))
	assert(#requests == 0)
	step()
	return requests[1]
end
local function restart()
	assert(crash.shutdown())
	return start()
end

session("off")
local r = assert(start())
assert(r.url == config.crash_url .. "/api/v1/crashes/ready?app_key=" .. app)
assert(r.method == "GET" and not r.body)
assert(r.headers.Authorization == "Bearer " .. config.crash_key)
assert(r.headers["X-ShardPilot-SDK"] == require("shardpilot.sdk_header").VALUE)
local first = session(nil)
r.reply(204)
assert(first.props.crash_reporting == nil)
session("on")
now = now + 7 * 86400 - 1
assert(not restart())
session("on")
now = now + 1
r = assert(restart())
session(nil)
r.reply(401)
session("failed")
assert(not restart())
session("failed")
config.crash_key = "replacement-example"
assert(restart()).reply(404)
session("failed")
config.crash_url = "https://other.example.invalid"
for _, code in ipairs({0, 408, 429, 503}) do
	assert(restart()).reply(code)
	session(nil)
end
assert(restart()).reply(204)
session("on")
config.app_version = "2"
r = assert(restart())
assert(crash.set_enabled(false))
r.reply(204)
session("off")
assert(not restart())
session("off")
assert(crash.set_enabled(true))
step()
assert(#requests == 1)
requests[1].reply(403)
session("failed")
local function upload(code)
	assert(crash.emit_fatal({
		exception = { type = "lua_error", reason = "sample" },
		threads = { { id = "main", crashed = true, frames = { { ["function"] = "update" } } } },
	}))
	local post = requests[#requests]
	assert(post.method == "POST")
	post.reply(code)
end
upload(202)
session("on")
config.app_version = "3"
local late = assert(restart())
upload(401)
late.reply(204)
session("failed")
assert(not restart())
session("failed")
for path, record in pairs(saved) do
	assert(not path:find(config.crash_key, 1, true))
	for _, value in pairs(record) do
		assert(not tostring(value):find(config.crash_key, 1, true))
	end
end
assert(crash.shutdown())
print("Crash reporting session checks passed")
