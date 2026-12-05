package.path = "./?.lua;./?/init.lua;" .. package.path

local dump = require "shardpilot.crash.dump"
local native = require "shardpilot.crash.native_context"

local old_id = "112233445566778899AABBCCDDEEFF001"
local next_id = "112233445566778899AABBCCDDEEFF002"
local rows = {
	{ name = "C:\\Runtime\\Example.dll", address = 0x2000 },
	{ name = "C:\\Games\\Example.EXE", address = 0x4000 },
}
local os_name = "Windows"
local fields, saved = {}, {}
local engine = {
	SYSFIELD_SYSTEM_NAME = 1,
	SYSFIELD_ENGINE_HASH = 2,
	get_sys_field = function(_, key)
		if key == 1 then return os_name end
		if key == 2 then return "aabbcc" end
	end,
	get_modules = function() return rows end,
	get_backtrace = function() return {0x4010} end,
	get_signum = function() return 57005 end,
	set_user_field = function(i, value) fields[i] = value end,
	get_user_field = function(_, i) return saved[i] or "" end,
	load_previous = function() return 1 end,
	release = function() end,
}

local function capture()
	saved = {}
	for k,v in pairs(fields) do saved[k] = v end
end

local function event(config)
	return assert(dump.load_previous_event(engine, config))
end

local basic = event()
assert(basic.modules[2].debug_id == "dmengine-aabbcc", "renamed Windows engine lost its dump identity")
assert(basic.modules[2].name == "Example.EXE" and basic.modules[1].name == "Example.dll")
assert(basic.modules[1].debug_id == "Example.dll", "a DLL path became its symbol key")
assert(basic.exception.type == "native_crash", "the Windows placeholder is not a specific signal")

rows[3] = {name = "Tool.exe", address = 0x3000}
assert(event().modules[2].debug_id == "Example.EXE", "multiple EXEs are ambiguous")
rows[3] = {name = "dmengine.exe", address = 0x3000}
local explicit = event()
assert(explicit.modules[2].debug_id == "Example.EXE" and explicit.modules[3].debug_id == "dmengine-aabbcc")
rows[3] = nil
os_name = "Linux"
assert(event().modules[2].debug_id == "Example.EXE" and event().exception.type == "signal_57005")
os_name = "Windows"

_G.crash = engine
local function client(id)
	return {enabled = true, config = {
		app_id = "example", app_build = "1", app_version = "1.0",
		native_snapshot_enabled = true, native_snapshot_scope = "release", native_engine_debug_id = id,
	}}
end
local first = client(old_id)
assert(native.bind(first))
capture()
native.release(first)
local restarted = client(next_id)
assert(native.bind(restarted))
assert(event(restarted.config).modules[2].debug_id == old_id, "only the crashed build owns the symbol ID")
local other = client(next_id)
other.config.native_snapshot_scope = "other"
assert(event(other.config).modules[2].debug_id == "dmengine-aabbcc", "foreign dump scope must not supply the ID")
assert(native.clear(restarted))
capture()
assert(event(restarted.config).modules[2].debug_id == "dmengine-aabbcc", "cleared dump retained the release ID")
native.release(restarted)
local legacy = client(nil)
fields[26] = "host-owned"
assert(native.bind(legacy))
capture()
assert(fields[26] == "host-owned" and event(legacy.config).modules[2].debug_id == "dmengine-aabbcc")
native.release(legacy)
print("native dump symbol identity tests passed")
