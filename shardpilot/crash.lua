-- Public crash-reporting facade for the ShardPilot Defold SDK. Like
-- shardpilot/sdk.lua, it offers a singleton API plus an instance (`crash.new`)
-- for hosts that want to hold the client themselves.
--
-- Crash reports go to a DEDICATED crash ingest endpoint
-- (POST {crash_url}/api/v1/crashes/ingest) with a `crash:write` API key
-- and the crash report JSON body — they are NEVER wrapped as a `mobile_crash`
-- analytics event. A fatal report is ALWAYS sent (never sampled).
local facade = require "shardpilot.internal.facade"
local client_mod = require "shardpilot.crash.client"
local readiness = require "shardpilot.crash.readiness"

local M = {}
local default_client = nil

local instance_methods = {
	record_breadcrumb = 1,
	set_enabled = 1,
	set_native_context = 1,
	is_enabled = 0,
	emit = 1,
	emit_fatal = 1,
	capture_previous = 1,
	resend_pending = 0,
	snapshot = 0,
	shutdown = 0,
}

function M.new(config)
	local client, err = client_mod.new(config)
	if not client then return nil, err end
	return facade.new(client, instance_methods)
end


function M.init(config)
	local client, err = client_mod.new(config)
	if not client then
		return false, err
	end
	default_client = client
	readiness.start(client)
	-- boot auto-capture (ON by default; disable with
	-- `previous_crash_capture_enabled = false`): forward the previous session's
	-- native crash dump — and run the serial resend pass over any pending
	-- backlog — as part of init, so integrators no longer wire the manual
	-- capture_previous() call. Best-effort and never a reason for init to
	-- fail; the persisted opt-out still gates it inside capture_previous
	-- (disabled ⇒ the one-shot dump stays UNREAD for a later re-enable).
	-- Hosts constructing via crash.new manage their own boot and keep the
	-- manual call.
	if client.config.previous_crash_capture_enabled then
		pcall(client.capture_previous, client)
	end
	return true
end

local function default()
	return default_client
end

local function with_default(method, ...)
	local client = default()
	if not client then
		return false, "not_initialized"
	end
	return client[method](client, ...)
end

-- Record a breadcrumb on the singleton client (attached to the next report).
function M.record_breadcrumb(name)
	return with_default("record_breadcrumb", name)
end

-- Enable or disable crash reporting (a persisted per-app opt-out; crash
-- reporting is ON by default). While disabled, nothing is collected: emit /
-- emit_fatal / capture_previous / resend_pending return
-- (false, "crash_disabled") and no pending sidecar entry is written. See
-- docs/crash.md.
function M.set_enabled(enabled)
	local client = default()
	local was = client and client.enabled
	local ok, err = with_default("set_enabled", enabled)
	if client and was ~= client.enabled then readiness.start(client) end
	return ok, err
end

function M.set_native_context(context)
	return with_default("set_native_context", context)
end

-- True while crash reporting is enabled on the singleton client. False after
-- an explicit opt-out, when the persisted opt-out state could not be read
-- (fail closed), and while the module is not initialized alike; the second
-- return carries the reason ("opt_out" | "settings_read_failed" |
-- "not_initialized"), nil while enabled.
function M.is_enabled()
	local client = default()
	if not client then
		return false, "not_initialized"
	end
	return client:is_enabled()
end

-- Emit a non-fatal crash report (subject to sampling).
function M.emit(event)
	return with_default("emit", event)
end

-- Emit a FATAL crash report (never sampled away).
function M.emit_fatal(event)
	return with_default("emit_fatal", event)
end

-- Forward a previous-session native crash dump, if any, as a fatal report.
-- Call this ONCE early in init() so a crash from the prior session is reported
-- on next launch (the Defold auto-capture model — see docs/crash.md).
function M.capture_previous(crash_module)
	return with_default("capture_previous", crash_module)
end

-- Manually run one serial resend pass over the pending crash reports
-- (capture_previous already runs one; use this to retry later in the same
-- session, e.g. after connectivity returns). One report at a time, oldest
-- first; a retryable failure stops the pass and a stored Retry-After window
-- defers it. See docs/crash.md.
function M.resend_pending()
	return with_default("resend_pending")
end

function M.snapshot()
	return with_default("snapshot")
end

function M.shutdown()
	local client = default()
	if not client then
		return false, "not_initialized"
	end
	local ok, err = client:shutdown()
	if ok then
		default_client = nil
		readiness.start(nil)
	end
	return ok, err
end

return M
