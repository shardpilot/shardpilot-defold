-- Best-effort auto-capture of a PREVIOUS-SESSION native crash.
--
-- A native engine crash (SIGSEGV/SIGABRT) in Defold is NOT recoverable in Lua:
-- the process is already dead, so there is no in-process hook to run. Defold
-- instead writes a
-- native crash dump to disk via its built-in `crash` module, which the NEXT
-- launch reads with crash.load_previous(). So the Defold auto-capture model is
-- LOAD-ON-NEXT-LAUNCH, documented in docs/crash.md.
--
-- This module reads that one-shot dump (load_previous removes it from disk on a
-- successful load) and converts it into a NATIVE crash event: address-only
-- frames (instruction_addr) resolved against the loaded module map, plus os /
-- exception metadata. There is no source-side symbolication; the server
-- resolves addresses against the module map. LIMITS (see docs/crash.md): no
-- per-frame module attribution from
-- the engine (the dump exposes a flat backtrace + a module list), no
-- breadcrumbs from the dead session, and capture depends on the platform's
-- native dump writer being available.
local M = {}
local native_context = require "shardpilot.crash.native_context"

-- Map a POSIX-ish signal number to a stable, human-readable exception type. An
-- unknown signal falls back to "signal_<n>". These are not PII.
local signal_names = {
	[4] = "SIGILL",
	[6] = "SIGABRT",
	[7] = "SIGBUS",
	[8] = "SIGFPE",
	[11] = "SIGSEGV",
}

local function signal_to_type(signum, windows)
	-- The Windows writer uses the same placeholder for exceptions and explicit dumps.
	if windows and signum == 0xDEAD then return "native_crash" end
	if type(signum) ~= "number" then
		return "native_crash"
	end
	return signal_names[signum] or ("signal_" .. tostring(math.floor(signum)))
end

-- Normalize an address to the 0x-prefixed lowercase hex the wire schema requires
-- (^0x[0-9a-fA-F]+$). Accepts a number or an already-formatted string; returns
-- nil for anything unusable.
local function to_hex_address(value)
	if type(value) == "number" then
		if value < 0 then
			return nil
		end
		return string.format("0x%x", math.floor(value))
	end
	if type(value) ~= "string" then
		return nil
	end
	value = value:gsub("^%s+", ""):gsub("%s+$", "")
	if value == "" then
		return nil
	end
	if value:match("^0[xX]%x+$") then
		return "0x" .. value:sub(3):lower()
	end
	if value:match("^%x+$") then
		return "0x" .. value:lower()
	end
	return nil
end

-- Read a sys-field from the dump without ever raising (the crash module field
-- may be absent on a given platform).
local function read_sys_field(crash_module, handle, field)
	if field == nil then
		return nil
	end
	local ok, value = pcall(crash_module.get_sys_field, handle, field)
	if ok and type(value) == "string" and value ~= "" then
		return value
	end
	return nil
end

-- The Defold engine module's canonical name. Its symbol identity is
-- special-cased below.
local ENGINE_MODULE_NAME = "dmengine"

-- The host can supply a full image path, including a Windows path on a
-- machine running another OS during tests. Only its last component is a name.
local function module_basename(path)
	if type(path) ~= "string" then return nil end
	local base = path:match("([^/\\]+)$")
	if not base then return nil end
	base = base:gsub("^%a:", "")
	if base == "" or base == "." or base == ".." then return nil end
	return base
end

local function is_engine_module_name(name)
	local base = name:lower():gsub("^lib", "")
	return base == ENGINE_MODULE_NAME or base == "dmengine.exe"
		or base == "dmengine.so" or base == "dmengine.dylib"
end

-- Read the engine build sha1 from sys.get_engine_info() (the stable Defold
-- API: returns `version` + `version_sha1`). Nil when the API is unavailable
-- (tests without the stub, exotic hosts) or the field is missing. Never
-- raises. This is the FALLBACK identity source only — see engine_dump_sha1.
local function engine_version_sha1()
	if type(sys) ~= "table" or type(sys.get_engine_info) ~= "function" then
		return nil
	end
	local ok, info = pcall(sys.get_engine_info)
	if not ok or type(info) ~= "table" then
		return nil
	end
	local sha1 = info.version_sha1
	if type(sha1) ~= "string" or sha1 == "" then
		return nil
	end
	return sha1
end

-- The engine identity of the CRASHED process: the dump
-- belongs to the PREVIOUS session, and an app/engine update between the
-- crash and this launch makes the current runtime's sha1 the WRONG identity
-- (uploaded symbols for the crashed binary would never match). Defold stores
-- the crashed engine's hash ON the dump (crash.SYSFIELD_ENGINE_HASH), so
-- that is the authoritative source; the current engine info is only the
-- fallback for dumps/hosts that do not expose the sysfield — where the two
-- could differ, a same-version launch is also the overwhelmingly common
-- case. Never raises.
local function engine_dump_sha1(crash_module, handle)
	if crash_module.SYSFIELD_ENGINE_HASH ~= nil then
		local hash = read_sys_field(crash_module, handle, crash_module.SYSFIELD_ENGINE_HASH)
		if hash then
			return hash
		end
	end
	return engine_version_sha1()
end

-- The Windows bundler renames the engine to the project executable. Prefer an
-- explicit engine name; infer a bundled executable only if it is unique.
local function build_modules(crash_module, handle, windows, captured_id)
	local ok, raw = pcall(crash_module.get_modules, handle)
	if not ok or type(raw) ~= "table" then return {} end
	local modules, executable_count, named_count = {}, 0, 0
	local executable, named_engine
	for _, entry in ipairs(raw) do
		if type(entry) == "table" then
			local address = to_hex_address(entry.address)
			local name = module_basename(entry.name)
			if name and address then
				local module = { name = name, debug_id = name, load_address = address }
				modules[#modules + 1] = module
				if is_engine_module_name(name) then
					named_count = named_count + 1
					named_engine = module
				end
				if windows and name:lower():match("%.exe$") then
					executable_count = executable_count + 1
					executable = module
				end
			end
		end
	end
	local main_executable
	if windows and named_count == 1 and named_engine.name:lower():match("%.exe$") then
		main_executable = named_engine
	elseif named_count == 0 and executable_count == 1 then
		main_executable = executable
	end
	if named_count == 0 and not main_executable then return modules end
	local hash = engine_dump_sha1(crash_module, handle)
	local engine_id = hash and hash:match("^[A-Za-z0-9]+$") and (ENGINE_MODULE_NAME .. "-" .. hash)
	for _, module in ipairs(modules) do
		if is_engine_module_name(module.name) or module == main_executable then
			module.debug_id = (module == main_executable and captured_id) or engine_id or module.name
		end
	end
	return modules
end

-- Build the crashed thread's frames from the flat backtrace (a list of
-- instruction addresses). The engine does not attribute a frame to a specific
-- module, so frames carry no module_id; the server resolves the address
-- against the module map and records module_missing when ambiguous.
local function build_frames(crash_module, handle)
	local ok, raw = pcall(crash_module.get_backtrace, handle)
	if not ok or type(raw) ~= "table" then
		return {}
	end
	local frames = {}
	for _, entry in ipairs(raw) do
		local address
		if type(entry) == "table" then
			address = to_hex_address(entry.address or entry.pc or entry[1])
		else
			address = to_hex_address(entry)
		end
		if address then
			frames[#frames + 1] = {
				index = #frames,
				instruction_addr = address,
			}
		end
	end
	return frames
end

-- Convert a loaded dump handle into a crash event table (the same shape
-- crash/event.lua prepares). Returns nil when the dump has no usable backtrace
-- (an event with zero frames and no raw_text would fail validation, so there is
-- nothing to forward).
function M.event_from_handle(crash_module, handle, captured)
	local os_name = read_sys_field(crash_module, handle, crash_module.SYSFIELD_SYSTEM_NAME)
	local system = os_name and os_name:lower()
	local windows = system == "windows" or system == "win32"
	local modules = build_modules(crash_module, handle, windows, captured and captured.engine_debug_id)
	local frames = build_frames(crash_module, handle)
	-- A native address frame requires at least one module to resolve against; if
	-- the dump carried a backtrace but no modules, there is nothing the server
	-- can symbolicate, so drop it rather than ship an unresolvable crash.
	if #frames == 0 or #modules == 0 then
		return nil
	end

	local signum
	local ok_sig, sig = pcall(crash_module.get_signum, handle)
	if ok_sig then
		signum = sig
	end

	local os_version = read_sys_field(crash_module, handle, crash_module.SYSFIELD_SYSTEM_VERSION)

	return {
		exception = {
			type = signal_to_type(signum, windows),
			crashed_thread_id = "main",
		},
		os = {
			name = os_name,
			version = os_version,
		},
		modules = modules,
		threads = {
			{
				id = "main",
				crashed = true,
				frames = frames,
			},
		},
	}
end

-- Before the first snapshot the dump may identify only the engine. A
-- reinstall on the same engine can change the executable, so keep this
-- lookup hint separate from the captured identity and release fields.
local function previous_build_hint(engine, handle, config, event)
	if not config or not config.native_snapshot_enabled or not config.native_engine_debug_id then return end
	local os_name = (event.os.name or ""):lower()
	if os_name ~= "windows" and os_name ~= "win32" then return end
	-- A partial snapshot or a marker for a different scope is not an empty one.
	for i = 26, 31 do
		local value = engine.get_user_field(handle, i)
		if value ~= nil and value ~= "" then return end
	end
	local hash = read_sys_field(engine, handle, engine.SYSFIELD_ENGINE_HASH)
	if not hash or #hash ~= 40 or not hash:match("^%x+$") or hash ~= engine_version_sha1() then return end
	local exe
	for _, module in ipairs(event.modules) do
		if module.name:lower():match("%.exe$") then
			if exe then return end
			exe = module
		end
	end
	if not exe or exe.debug_id ~= ENGINE_MODULE_NAME .. "-" .. hash then return end
	local version = require("shardpilot.crash.sanitize").sanitize_version(config.app_version)
	if version == "" or #version > 128 then version = nil end
	return { debug_id = config.native_engine_debug_id, version = version }
end

-- Load a previous-session dump (if any) and convert it to a crash event,
-- releasing the handle afterward. Returns the event table, or nil when there is
-- no dump (or the runtime has no `crash` module / no usable dump). Never raises.
-- `crash_module` is injectable for testing; defaults to the global `crash`.
-- `scope` names the durable link list that native context IDs must appear in.
function M.load_previous_event(crash_module, config, scope)
	crash_module = crash_module or _G.crash
	if type(crash_module) ~= "table" or type(crash_module.load_previous) ~= "function" then
		return nil
	end
	local ok, handle = pcall(crash_module.load_previous)
	if not ok or handle == nil then
		return nil
	end
	local captured = native_context.read(crash_module, handle, config, scope)
	local built_ok, event = pcall(M.event_from_handle, crash_module, handle, captured)
	local hint
	if built_ok and event and not captured then
		local ok_hint, value = pcall(previous_build_hint, crash_module, handle, config, event)
		if ok_hint then hint = value end
	end
	if type(crash_module.release) == "function" then
		pcall(crash_module.release, handle)
	end
	if not built_ok then
		return nil
	end
	return event, captured, hint
end

return M
