-- The build stamp is separate from the opt-in identity fields.
local event = require "shardpilot.crash.event"
local sanitize = require "shardpilot.crash.sanitize"
local storage = require "shardpilot.storage"
local random = require "shardpilot.random"
local M = {}
local owner = setmetatable({}, { __mode = "v" })
local build_owner = setmetatable({}, { __mode = "kv" })
local max_links = 4

function M.marker(app, scope)
	for _, value in ipairs({app or false, scope or false}) do
		if type(value) ~= "string" or #value == 0 or #value > 96
			or not value:match("^[A-Za-z0-9._:-]+$") then return nil end
	end
	return "spn1:" .. #app .. ":" .. app .. ":" .. scope
end

-- Breakpad's Windows MODULE identifier is a PDB GUID followed by its hex age.
function M.engine_debug_id(value)
	if type(value) == "string" and #value >= 33 and #value <= 40 and value:match("^%x+$") then
		return value:upper()
	end
end

local function clear(engine, has_engine_id)
	-- Invalidate first and commit last: a dump between writes has no snapshot.
	for index = 27, 31 do engine.set_user_field(index, "") end
	if has_engine_id then engine.set_user_field(26, "") end
end

local function bounded(value)
	return #value <= 255 and value or ""
end

local abi_names = { arm64 = "arm64-v8a", arm = "armeabi-v7a", x86 = "x86", x64 = "x86_64" }

function M.project_version()
	if type(sys) ~= "table" or type(sys.get_config_string) ~= "function" then return end
	local ok, value = pcall(sys.get_config_string, "project.version", "")
	if ok and type(value) == "string" and value ~= "" then return value end
end

local function build_prefix(config)
	local marker = M.marker(config.app_id, config.native_snapshot_scope or "default")
	if marker then return marker:gsub("^spn1:", "spb1:") .. "|" end
end

local function build_part(value)
	local clean = sanitize.sanitize_version(value)
	if clean:match("^[%w._+%-]+$") and #clean <= 128 then return clean end
	return ""
end

-- One field commits the build and ABI together. No actor or session identifiers.
function M.stamp(client, enabled)
	local engine = client.build_engine
	if not engine or build_owner[engine] ~= client then return true end
	local config, value = client.config, ""
	local prefix = build_prefix(config)
	if enabled and prefix then
		local arch = config.platform == "android" and type(jit) == "table" and abi_names[jit.arch]
		local mode = config.native_snapshot_enabled and "snapshot" or "build"
		local base = prefix .. mode .. "|" .. (arch or "") .. "|" .. build_part(client.native_version) .. "|"
		local full = base .. build_part(config.app_build)
		value = bounded(#full <= 255 and full or base)
	end
	local ok = pcall(engine.set_user_field, 25, value)
	return ok, not ok and "native_build_write_failed" or nil
end

function M.bind_build(client)
	local engine = _G.crash
	if type(engine) ~= "table" or type(engine.set_user_field) ~= "function"
		or type(engine.get_user_field) ~= "function" or build_owner[engine] then return end
	build_owner[engine], client.build_engine = client, engine
	if not M.stamp(client, client.enabled) then
		-- A runtime without this slot must still support normal shutdown.
		build_owner[engine], client.build_engine = nil, nil
	end
end

local function read_build(engine, handle, config)
	local prefix = build_prefix(config)
	if not prefix then return end
	local ok, raw = pcall(engine.get_user_field, handle, 25)
	if not ok or type(raw) ~= "string" or #raw > 255 or raw:sub(1, #prefix) ~= prefix then return end
	local mode, abi, version, build = raw:sub(#prefix + 1):match("^([^|]*)|([^|]*)|([^|]*)|([^|]*)$")
	if mode ~= "build" and mode ~= "snapshot" then return end
	if build_part(version) ~= version or build_part(build) ~= build then return end
	if abi ~= "" and abi ~= "arm64-v8a" and abi ~= "armeabi-v7a" and abi ~= "x86" and abi ~= "x86_64" then return end
	return { app_version = version, app_build = build, abi = abi ~= "" and abi or nil, build_only = mode == "build" }
end

-- Rewrite the durable link list without `drop` and with `add` (newest last).
local function relink(client, drop, add)
	local scope, kept = client:pending_scope(), {}
	for _, token in ipairs(storage.load_native_links(scope) or {}) do
		if type(token) == "string" and token ~= drop then kept[#kept + 1] = token end
	end
	kept[#kept + 1] = add
	while #kept > max_links do table.remove(kept, 1) end
	return storage.save_native_links(scope, kept)
end

-- Unlink before the engine clear, so a failed clear leaves no attachable IDs.
local function unlink(client)
	if client.native_link and relink(client, client.native_link) then client.native_link = nil end
end

function M.clear(client)
	local stamped, stamp_err = M.stamp(client, false)
	if owner[1] ~= client then return stamped, stamp_err end
	unlink(client)
	local ok = pcall(clear, client.native_engine, client.config.native_engine_debug_id)
	if not ok then return false, "native_snapshot_write_failed" end
	return stamped, stamp_err
end

function M.write(client, context)
	if owner[1] ~= client then return false, "native_snapshot_unavailable" end
	local token, err
	local consent = type(context) == "table" and rawget(context, "consent")
	local withheld = consent == "unknown" or consent == "denied" or consent == "denied_forced_minor"
	if not (client.enabled and consent == "granted") then
		unlink(client)
	elseif client.native_link then token = client.native_link
	else
		-- Record the link before any identifier reaches the engine; else none do.
		token = random.hex(16)
		if relink(client, nil, token) then client.native_link = token
		else token, err = nil, "native_snapshot_persist_failed" end
	end
	local ok = pcall(function()
		local engine = client.native_engine
		local debug_id = client.config.native_engine_debug_id
		clear(engine, debug_id)
		if not client.enabled then return end
		engine.set_user_field(28, bounded(sanitize.sanitize_version(client.native_version or client.config.app_version)))
		engine.set_user_field(29, bounded(sanitize.sanitize_version(client.config.app_build)))
		if token then
			engine.set_user_field(30, bounded(event.normalize_actor_identifier(rawget(context, "anonymous_id"))))
			engine.set_user_field(31, bounded(event.normalize_actor_identifier(rawget(context, "session_id"))))
		end
		local marker = M.marker(client.config.app_id, client.config.native_snapshot_scope)
		if debug_id then
			engine.set_user_field(26, debug_id)
			marker = marker:gsub("^spn1:", "spn2:")
		end
		engine.set_user_field(27, marker .. (token and ":g:" .. token or withheld and ":w" or ":n"))
	end)
	if not ok then return false, "native_snapshot_write_failed" end
	return err == nil, err
end

function M.bind(client)
	if owner[1] then return false, "native_snapshot_in_use" end
	local engine = _G.crash
	if type(engine) ~= "table" or type(engine.set_user_field) ~= "function"
		or type(engine.get_user_field) ~= "function" then return false, "native_snapshot_unavailable" end
	owner[1], client.native_engine = client, engine
	return M.write(client, nil)
end

function M.release(client)
	if client.build_engine and build_owner[client.build_engine] == client then build_owner[client.build_engine] = nil end
	if owner[1] == client then owner[1] = nil end
end

-- IDs attach only when the dump's link is in the list read now; fail closed.
function M.read(engine, handle, config, scope)
	if not config then return nil end
	local stamp = read_build(engine, handle, config)
	if not config.native_snapshot_enabled or (stamp and stamp.build_only) then return stamp end
	local ok, snapshot = pcall(function()
		local marker = M.marker(config.app_id, config.native_snapshot_scope)
		local stored = engine.get_user_field(handle, 27)
		local has_engine_id = type(stored) == "string" and stored:sub(1, 5) == "spn2:"
		if has_engine_id then marker = marker:gsub("^spn1:", "spn2:") end
		local token = type(stored) == "string" and stored:sub(1, #marker + 3) == marker .. ":g:"
			and stored:sub(#marker + 4):match("^%x+$")
		-- A cleared or older :n snapshot carries no evidence about consent.
		local withheld = stored == marker .. ":w"
		if stored ~= marker .. ":n" and not token and not withheld then return nil end
		local values, linked = {}, false
		for index = 28, 31 do
			local value = engine.get_user_field(handle, index)
			if type(value) ~= "string" or #value > 255 then return nil end
			values[index] = value
		end
		for _, listed in ipairs(token and storage.load_native_links(scope, true) or {}) do linked = linked or listed == token end
		if withheld and (values[30] ~= "" or values[31] ~= "") then return nil end
		return { app_version=values[28], app_build=values[29], withheld=withheld, abi=stamp and stamp.abi,
			engine_debug_id=has_engine_id and M.engine_debug_id(engine.get_user_field(handle, 26)) or nil,
			anonymous_id=linked and values[30] or "", session_id=linked and values[31] or "" }
	end)
	return ok and snapshot or nil
end

return M
