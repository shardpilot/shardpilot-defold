local envelope = require "shardpilot.envelope"
local analytics_retry = require "shardpilot.analytics_retry"
local envelope_platform = require "shardpilot.envelope_platform"
local clock = require "shardpilot.clock"
local compression = require "shardpilot.compression"
local consent_notice = require "shardpilot.consent_notice"
local experiment_facts = require "shardpilot.experiment_facts"
local non_objection_recording = require "shardpilot.non_objection_recording"
local retry_after = require "shardpilot.retry_after"
local experiments_mod = require "shardpilot.experiments"
local header_identity = require "shardpilot.header_identity"
local id = require "shardpilot.id"
local random = require "shardpilot.random"
local platform = require "shardpilot.platform"
local editor_message = require("shardpilot.editor_messages").new()
local play = require "shardpilot.play_install"
local promotions_actions = require "shardpilot.promotions_actions"
local promotions_runtime = require "shardpilot.promotions_runtime"
local queue = require "shardpilot.queue"
local remote_config_mod = require "shardpilot.remote_config"
local purchase = require "shardpilot.purchase_reference"
local feedback = require "shardpilot.feedback"
local lifecycle = require "shardpilot.internal.lifecycle"
local tutorial = require "shardpilot.internal.tutorial"
local sampling = require "shardpilot.sampling"
local storage = require "shardpilot.storage"
local transport = require "shardpilot.transport"
local utf8 = require "shardpilot.utf8"

local M = {}

local function is_anonymous_grant_refusal(body)
	local decoded, fields = experiment_facts.object(body)
	local err_node = fields and fields.error
	local err = decoded and decoded.error
	if not (err_node and err_node.fields and type(err) == "table" and err.code == "forbidden") then
		return false
	end
	local details_node = err_node.fields.details
	if type(details_node) ~= "table" or details_node.fields ~= nil
		or details_node.count ~= 1
		or type(details_node.raw) ~= "string" or details_node.raw:sub(1, 1) ~= "[" then
		return false
	end
	local details = err.details
	if type(details) ~= "table" or #details ~= 1 or next(details, 1) ~= nil then
		return false
	end
	local item = details[1]
	return type(item) == "table" and item.field == "categories"
		and item.code == "consent_grant_requires_verified_credential"
end

local function trim_slash(value)
	return (value:gsub("/+$", ""))
end

local function local_http_host(host)
	return host == "localhost" or host == "127.0.0.1" or host == "::1"
end

local function parse_authority(authority)
	if authority == "" or authority:find("@", 1, true) then
		return nil
	end
	local host = nil
	if authority:sub(1, 1) == "[" then
		local rest = nil
		host, rest = authority:match("^%[([^%]]+)%](.*)$")
		if not host then
			return nil
		end
		if rest ~= "" and not rest:match("^:%d+$") then
			return nil
		end
	else
		local colon = authority:find(":", 1, true)
		if colon then
			host = authority:sub(1, colon - 1)
			local port = authority:sub(colon + 1)
			if port == "" or not port:match("^%d+$") then
				return nil
			end
		else
			host = authority
		end
		if host:find(":", 1, true) then
			return nil
		end
	end
	if not host or host == "" or host:match("%s") then
		return nil
	end
	return host
end

local function valid_ingest_url(value)
	if type(value) ~= "string" or value == "" then
		return false
	end
	if value:find("?", 1, true) or value:find("#", 1, true) then
		return false
	end
	local scheme, rest = value:match("^(https?)://(.+)$")
	if not scheme then
		return false
	end
	local authority = rest
	local path = nil
	local slash = rest:find("/", 1, true)
	if slash then
		authority = rest:sub(1, slash - 1)
		path = rest:sub(slash)
	end
	if path and path ~= "/" then
		return false
	end
	local host = parse_authority(authority or "")
	if not host then
		return false
	end
	if scheme == "https" then
		return true
	end
	return local_http_host(host)
end

local max_snapshot_depth = 4

local function copy_value(value, depth, seen)
	if type(value) ~= "table" then
		return utf8.repair(value), nil
	end
	if depth >= max_snapshot_depth or seen[value] then
		return nil, "invalid_table"
	end
	seen[value] = true
	local out = {}
	for k, v in pairs(value) do
		if type(k) == "table" then
			seen[value] = nil
			return nil, "invalid_table"
		end
		local copied, err = copy_value(v, depth + 1, seen)
		if err then
			seen[value] = nil
			return nil, err
		end
		out[utf8.repair(k)] = copied
	end
	seen[value] = nil
	return out, nil
end

local function copy_table(value, error_code)
	if value == nil or type(value) ~= "table" then
		return nil, nil
	end
	local copied, err = copy_value(value, 0, {})
	if err then
		return nil, error_code
	end
	return copied, nil
end

-- Host-supplied identifiers (user_id / anonymous_id — and therefore every
-- consent receipt's actor_identifier and anonymous_id snapshot, which copy
-- them) are accepted only up to this many bytes. The bound is a persistence
-- budget, not a format rule: identifiers land VERBATIM in durable records
-- written through Defold's save-file API — the identity record, and up to
-- 32 retained consent receipts whose outbox deliberately has no byte budget
-- or failed-write eviction of its own — and the engine caps a saved record
-- at 512 KB, so before this clamp a few oversized identifiers could
-- persistently fail those writes and wedge shutdown() in consent_pending.
-- At 512 bytes the worst-case outbox (32 receipts x two clamped identifiers
-- plus the fixed receipt fields) stays around ~46 KB, far under the cap and
-- in line with the storage layer's other working budgets
-- (max_spool_file_bytes, max_pending_total_bytes = 384 KB), while staying
-- generous for real identifiers: UUIDs are 36 bytes, emails at most 254,
-- opaque backend tokens a few hundred. Oversized input is REJECTED (same
-- surface as empty/non-string identity), never truncated — truncation could
-- collide distinct identities and mis-attribute events or consent decisions.
-- Storage defines the shared bound for this acceptance gate and receipt writes.
local max_identifier_bytes = storage.max_identifier_bytes

-- Lexicographic ordering over a decision's (stamp, seq) pair. clock.iso_utc
-- is SECOND-precision, so two decisions in one second share a stamp; the
-- monotonic per-install decision seq breaks the tie — a same-second
-- grant→denial whose record AND marker writes both failed still imposes
-- fail-closed from its retained receipt, while a legit same-second re-grant
-- (higher seq on the record) stays in charge. Legacy sides carry seq 0 (the
-- sanitizer backfill), preserving the pre-seq strict-stamp behavior for
-- legacy data. A nil base stamp (legacy record) cannot prove it postdates
-- anything and fails closed to the challenger.
local function decision_pair_newer(stamp, seq, base_stamp, base_seq)
	if base_stamp == nil then
		return true
	end
	if stamp ~= base_stamp then
		return stamp > base_stamp
	end
	return (seq or 0) > (base_seq or 0)
end

-- ONE HOME for the supersession pair's read rules, because they were stated in
-- FOUR places -- the record read, the marker restore, the persist write and the
-- sibling merge -- and a rule with four homes is the defect this whole change
-- exists to record. A third witness value would have been added to three of the
-- four; the seq normalisation was already copied verbatim four times.
--
-- The witness set is CLOSED and enumerated. An open read admits whatever a
-- damaged or hand-edited file happens to carry and then re-persists it, turning
-- one bad file into a permanent claim about provenance -- and an exclusion list
-- would fail open the moment somebody invents a fourth witness.

local function valid_identity(value)
	return type(value) == "string" and value ~= "" and #value <= max_identifier_bytes
end

-- Both explicit denial flavors close the analytics pipeline identically. The
-- forced-minor state exists so an age-gate-forced denial is distinguishable
-- ON ITS RECEIPT (reason = "denied_forced_minor") from a denial the player
-- chose; every analytics gate treats the two as the same denied state.
local function consent_denied_state(state)
	return state == "denied" or state == "denied_forced_minor"
end

-- PROVENANCE ORDERS BY SEQ FIRST, and consent orders by STAMP first. They are
-- different questions and I had used one helper for both.
--
-- `decision_pair_newer` compares stamps first and lets the seq break only a TIE.
-- That is right for consent, which is compared across installs and actors where
-- a foreign seq means nothing. It is wrong here: a device clock moving BACKWARD
-- gives the newer act a higher seq and an EARLIER stamp, so the timestamp-first
-- test answers `false` and an older provenance overwrites a fresh one -- the
-- exact case I claimed the seq had fixed when I added it. Verified by probe:
-- `decision_pair_newer("09:00", 2, "10:00", 1)` returns false.
--
-- Within ONE install the seq is monotone whatever the clock does, so it is the
-- authority and the stamp only breaks ITS ties. Across two clients of one scope
-- the seq collides (both restore the same floor), which the shared-hold gate is
-- what prevents from mattering -- see `unreadable_trail_stands`.
local function supersession_newer(at, seq, base_at, base_seq)
	if base_at == nil then
		return true
	end
	local a, b = seq or 0, base_seq or 0
	if a ~= b then
		return a > b
	end
	return at > base_at
end

local function supersession_pair(at, by, seq)
	if type(at) ~= "string" or at == ""
		or not (by == "decision" or by == "receipt") then
		return nil
	end
	return at, by, (type(seq) == "number" and seq >= 0) and math.floor(seq) or 0
end

-- ONE PREDICATE over the whole set of "a durable consent artefact could not be
-- read", because the set has THREE members and the stamp gate had been written
-- against one, then two. They are: the fail-closed imposition (armed only on a
-- restored GRANT), an unreadable consent-outbox trail, and an unreadable denial
-- MARKER -- the last of which had no flag at all under a non-granted restore.
--
-- A LIMITATION THAT THIS GATE IS WHAT PREVENTS, stated because it is invisible
-- otherwise. The (stamp, seq) pair that orders provenance cannot order two
-- clients of ONE scope: both restore the same seq floor at boot and therefore
-- mint the SAME pair, so `decision_pair_newer` sees a tie and the merge keeps
-- whichever copy it already had. That does not bite only because two GENUINE
-- supersessions on one scope are impossible -- the first decision clears the
-- shared hold, so the second client has nothing left to supersede. If this gate
-- is ever relaxed, the ordering degrades to last-writer-wins and the seq must
-- become per-SCOPE, not per-client. Measured, not assumed: with one client at
-- seq 1, a sibling's next decision also mints 1.
--
-- The outbox arm consults the SHARED resolution, not only this client's flag.
-- Two live clients for one scope both observe an unreadable trail; the first
-- client's explicit decision clears the shared hold, and the second one's local
-- flag stays set. Reading the local flag alone, that second client stamps a NEW
-- supersession on an ordinary later decision -- replacing accurate provenance
-- with a false, later event. The hold is the shared fact; the flag is a cache of
-- it, and a cache is not the fact.
-- Supersession provenance is durable in two places: the identity record,
-- and the write-ahead denial marker that covers an identity write which failed.
-- It is NOT reconstructed from anywhere else, and two paths are known to lose it:
--
--   * a superseding GRANT whose identity write fails has no marker (markers are
--     denial-only), so a process exit there
--     loses the fact;
--   * the whole-record merge reads the RECORD, not the marker, so provenance
--     that exists only in a marker is not merged forward by a sibling.
--
-- These are known durability limitations. Preserving provenance across both
-- paths would require a durable grant witness and a merge that reads markers.
--
-- ONE BUILDER for every denial-marker payload. There are FOUR writers -- the
-- belt's convergence fallback, set_consent, the delivery callback and the
-- shutdown retry -- and the provenance was added to exactly one of them, so the
-- other three serialised the OLD schema. A marker written by any of them, then
-- imposed at the next boot, consolidated a denial with no trace that it had
-- superseded anything: the very failure the marker exists to survive.
--
-- It also MERGES the durable pair before serialising, for the same reason
-- persist_identity does. The record merge happens inside persist_identity,
-- AFTER the marker is written, so a sibling holding older provenance could put
-- its stale pair into the marker and -- if the identity save then failed -- the
-- next boot would impose that marker and replace a newer supersession with an
-- older one. Merging here closes the window instead of narrowing it.
local function denial_marker_payload(self, state)
	local at, by, seq = self.consent_superseded_unreadable_at,
		self.consent_superseded_unreadable_by,
		self.consent_superseded_unreadable_seq
	local durable = storage.load(self.config)
	if type(durable) == "table" and durable.anonymous_id == self.anonymous_id then
		local dat, dby, dseq = supersession_pair(
			durable.consent_superseded_unreadable_at,
			durable.consent_superseded_unreadable_by,
			durable.consent_superseded_unreadable_seq)
		if dat ~= nil and supersession_newer(dat, dseq, at, seq) then
			at, by, seq = dat, dby, dseq
		end
	end
	at, by, seq = supersession_pair(at, by, seq)
	return {
		consent_analytics = state,
		anonymous_id = self.anonymous_id,
		decided_at = self.consent_decided_at,
		decision_seq = self.consent_decision_seq,
		superseded_unreadable_at = at,
		superseded_unreadable_by = by,
		superseded_unreadable_seq = seq,
	}
end

-- ONE marker-validity test, shared with the boot path. The re-read carried its
-- own copy and it was WEAKER: boot requires a denied state AND a valid actor,
-- while the copy checked only the state -- so a marker naming no actor, which
-- boot rejects as malformed, read as HEALED here. A second copy of a validity
-- rule is the defect this change exists to record, and I wrote one inside the
-- fix for a second copy of a staleness rule.
local function marker_trail_unreadable(scope)
	local marker, marker_err = storage.load_consent_denial_marker(scope)
	if marker_err ~= nil then
		return true
	end
	if type(marker) ~= "table" or next(marker) == nil then
		return false            -- absent is not unreadable
	end
	return not (consent_denied_state(marker.consent_analytics)
		and valid_identity(marker.anonymous_id))
end


local function unreadable_trail_stands(self)
	-- THE MARKER ARM DOES NOT STAND ALONE, and an earlier version of this
	-- comment said it did. The marker is a per-actor FILE, but a successful
	-- decision CLEARS it -- so when two live clients both booted on an
	-- unreadable marker and the first one decides, the second's cached flag
	-- describes a file that no longer exists. Same staleness as the outbox
	-- arms, one artefact over, and asserting "there is no shared state here"
	-- was the reasoning that let it through.
	--
	-- The durable state is re-read: the flag says what THIS client saw at boot,
	-- and only a marker that is still unreadable NOW is still standing.
	-- FALLS THROUGH when the marker has healed, instead of returning. Both reads
	-- can fail at boot; if the marker recovers and the outbox has not, returning
	-- the marker's answer here would say no trail stands while an unreadable
	-- outbox is sitting right below. An arm that ANSWERS for the whole predicate
	-- is only safe when it is the last one.
	if self.consent_marker_unreadable and marker_trail_unreadable(self.config) then
		return true
	end
	-- BOTH OUTBOX-BACKED ARMS consult the shared cause, not just one of them.
	-- `consent_unreadable_imposed` is armed by the same unreadable OUTBOX as
	-- `consent_outbox_unreadable`; it differs only in that the restore was a
	-- GRANT. Consulting the shared cause on the second arm while the first
	-- returned unconditionally left the identical staleness open on the granted
	-- path -- a set of two where I closed one.
	if not (self.consent_unreadable_imposed or self.consent_outbox_unreadable) then
		return false
	end
	return storage.consent_outbox_unaccounted_cause(self.config) ~= nil
end

-- Canonical-actor selection for consent receipts, mirroring how the event plane binds identity in
-- Mode B: a host-supplied user_id is an identity the SDK can stand behind
-- only when a Mode B token_provider backs the session — the per-tenant JWT
-- the host mints is the credential that vouches for it. So the receipt keys
-- to the verified user identity (kind "user_verified") only under a
-- configured token_provider with an identified user; in every other case —
-- Mode A, or a Mode B decision made before identify() — it keys to the
-- SDK-managed anonymous_id with kind "anon". A Mode A self-asserted user_id
-- is NEVER the receipt actor (that class is spoofable by any caller, and
-- the server binds a publishable-key write to the caller's own anon
-- scope regardless — a user-keyed receipt could misrecord the decision
-- under an actor the server never consults). Returns actor_identifier, kind — the
-- only kinds the SDK ever produces are "anon" and "user_verified", never
-- "user_unverified".
local function receipt_actor(client)
	if client.config.token_provider and valid_identity(client.user_id) then
		return client.user_id, "user_verified"
	end
	return client.anonymous_id, "anon"
end

-- Decode a server JSON body when a decoder is available (the real Defold
-- runtime exposes json.decode; the test stub may not). Returns the decoded
-- table or nil; never throws.
local function decode_body(body)
	if type(body) ~= "string" or body == "" then
		return nil
	end
	if not json or type(json.decode) ~= "function" then
		return nil
	end
	local ok, decoded = pcall(json.decode, body)
	if not ok or type(decoded) ~= "table" then
		return nil
	end
	return decoded
end

local function to_count(value)
	if type(value) == "number" and value >= 0 then
		return math.floor(value)
	end
	return 0
end

-- Defer the next publish attempt by at least the given whole seconds. Clamped
-- to a sane upper bound so a hostile/garbage header cannot park the client for
-- a month; a missing value leaves the deadline untouched.
-- How long a PARTIAL batch waits before it publishes. It was 1 second.
--
-- NOT a heartbeat: update(dt) publishes nothing when the queue is empty, so a
-- game that tracks nothing makes no requests at either value. The cost of 1s
-- was the opposite shape — a title emitting an event every few seconds never
-- reached batch_size, so the tick fired on a batch of one and every event
-- became its own request. Batching was configured and not happening.
--
-- 15s is the low end of the cross-SDK 15-30s band. A full batch_size still
-- publishes immediately, flush() publishes on demand, and retry pacing runs
-- on its own clock (see backoff_delay_seconds and Client:retry_due), so
-- lengthening this cannot slow a recovery.
local default_flush_interval_seconds = 15

local max_publish_defer_seconds = 86400

-- from_server marks a deadline the SERVER asked for (a Retry-After header, or
-- one persisted from a previous run) as opposed to our own client-side
-- backoff. The two are gated differently for an explicit flush: see
-- start_publish_batch.
local function defer_publish(client, seconds, from_server)
	if type(seconds) ~= "number" or seconds <= 0 then
		return
	end
	if seconds > max_publish_defer_seconds then
		seconds = max_publish_defer_seconds
	end
	local deadline = clock.unix_ms() + math.floor(seconds * 1000)
	-- The SERVER-owned deadline is tracked SEPARATELY from the effective one,
	-- because the two can disagree in either direction and one deadline plus
	-- an ownership flag cannot say "the server asked for one second while our
	-- own backoff wants two". Recording ownership only when the server's
	-- deadline was the LONGER one left a Retry-After: 1 arriving inside a 2s
	-- client window marked client-owned, so the very next explicit flush()
	-- bypassed a server instruction outright.
	if from_server == true then
		if not client.publish_server_retry_after_ms
			or deadline > client.publish_server_retry_after_ms then
			client.publish_server_retry_after_ms = deadline
		end
	end
	if not client.publish_retry_after_ms or deadline > client.publish_retry_after_ms then
		client.publish_retry_after_ms = deadline
	end
end

local function normalize_integer(value, default_value, min_value, max_value, error_code)
	if value == nil then
		return default_value
	end
	if type(value) ~= "number" or value ~= math.floor(value) or value < min_value then
		return nil, error_code
	end
	if max_value and value > max_value then
		return nil, error_code
	end
	return value
end

local function normalize_positive_number(value, default_value, error_code)
	if value == nil then
		return default_value
	end
	if type(value) ~= "number" or value <= 0 then
		return nil, error_code
	end
	return value
end

local function normalize_non_negative_number(value, default_value, error_code)
	if value == nil then
		return default_value
	end
	if type(value) ~= "number" or value < 0 then
		return nil, error_code
	end
	return value
end

-- Coerce a value for a diagnostics field. SCALARS ONLY, deliberately: a table
-- or userdata becomes "" rather than being handed to `tostring`, whose
-- `__tostring` metamethod is integrator code and may raise. Defined here rather
-- than beside `Client:diagnose` because the config-time reporter below runs long
-- before a client exists, and one coercion rule shared beats two that drift.
local function diag_field(value)
	local t = type(value)
	if t == "string" then
		return value
	elseif t == "number" or t == "boolean" then
		return tostring(value)
	end
	return ""
end

-- Resolve configured or detected analytics platforms. Configured unknowns retain
-- their diagnostic; missing detection silently uses the explicit fallback.
-- A blank configured string still means the host asked for detection.
local function resolve_envelope_platform(config, diagnostics)
	local configured = config.platform
	if configured == nil or configured == "" then
		return envelope_platform.normalize(platform.detect()) or "other"
	end

	local folded = envelope_platform.normalize(configured)
	if folded then
		return folded
	end

	-- Integrator code, on the same terms the publish path gives it: optional,
	-- and never allowed to break construction.
	local hook = diagnostics
	if type(hook) == "function" then
		pcall(hook, {
			scope = "config",
			status = "ignored",
			code = "platform_unmapped",
			platform = diag_field(configured),
		})
	end
	return "other"
end

local config_keys = {
	anonymous_id = true,
	publishable_key = true,
	app_build = true,
	app_key = true,
	app_version = true,
	batch_size = true,
	buffer_size = true,
	consent_kind_emission_enabled = true,
	diagnostics = true,
	environment_key = true,
	experiments_enabled = true,
	flush_interval_seconds = true,
	ingest_url = true,
	platform = true,
	play_install_referrer_enabled = true,
	http_timeout_seconds = true,
	rejection_capacity = true,
	remote_config_attributes_enabled = true,
	promotions_enabled = true,
	purchase_reference_enabled = true,
	feedback_sender = true,
	promotions_placements = true,
	promotions_store = true,
	app_url = true,
	remote_config_enabled = true,
	request_compression_enabled = true,
	session_timeout_seconds = true,
	foreground_idle_timeout_seconds = true,
	source = true,
	spool_enabled = true,
	spool_max_bytes = true,
	spool_max_events = true,
	token_provider = true,
	token_refresh_lead_seconds = true,
	transport = true,
	user_id = true,
	workspace_key = true,
}

local function snapshot_config(config)
	if type(config) ~= "table" then
		return nil, "config_required"
	end
	-- Capture raw entries once, before hooks or validation. Metamethods cannot
	-- supply a different value later or conceal an unsupported option.
	local snapshot = {}
	for key, value in next, config do
		if not config_keys[key] then return nil, "unknown_config_key" end
		snapshot[key] = value
	end
	return snapshot
end

local function validate_config(config, diagnostics)
	if config.transport ~= nil and type(config.transport) ~= "string" then
		return nil, "invalid_transport"
	end
	local required = { "ingest_url", "workspace_key", "app_key", "environment_key" }
	for _, key in ipairs(required) do
		if config[key] == nil or config[key] == "" then
			return nil, key .. "_required"
		end
		if type(config[key]) ~= "string" then
			return nil, "invalid_" .. key
		end
	end
	if type(config.anonymous_id) == "string" and config.anonymous_id ~= ""
		and not header_identity.valid(config.anonymous_id) then
		return nil, "invalid_anonymous_id"
	end
	if not valid_ingest_url(config.ingest_url) then
		return nil, "invalid_ingest_url"
	end
	-- Optional remote config: `app_url` is the base URL of the
	-- remote-config endpoint (a separate service from the ingest endpoint),
	-- validated with the same URL shape rules. A configured address must be
	-- valid; remote_config_enabled controls construction of that consumer.
	if config.app_url ~= nil and not valid_ingest_url(config.app_url) then
		return nil, "invalid_app_url"
	end
	local has_app_url = config.app_url ~= nil
	if config.remote_config_enabled ~= nil and type(config.remote_config_enabled) ~= "boolean" then
		return nil, "invalid_remote_config_enabled"
	end
	local remote_config_enabled = config.remote_config_enabled == true
	if remote_config_enabled and not has_app_url then
		return nil, "remote_config_requires_app_url"
	end
	-- Experiments (dark by default): `experiments_enabled = true` opts into
	-- the assignment consumer. The assignment endpoint lives on the same
	-- host as the remote-config fetch and authenticates with
	-- the same publishable_key, so the flag requires `app_url`
	-- (which in turn requires the publishable_key). Default false — and while false,
	-- zero experiment code paths execute.
	if config.experiments_enabled ~= nil and type(config.experiments_enabled) ~= "boolean" then
		return nil, "invalid_experiments_enabled"
	end
	local experiments_enabled = config.experiments_enabled == true
	if experiments_enabled and not has_app_url then
		return nil, "experiments_requires_app_url"
	end
	-- Remote-config targeting attributes (dark by default):
	-- `remote_config_attributes_enabled = true` opts fetches into carrying
	-- the set stored via set_remote_config_attributes as query parameters —
	-- and even then only while consent is granted (the privacy gate lives in
	-- shardpilot/remote_config.lua). Without the base URL there is no fetch
	-- for attributes to ride, so the opt-in is a configuration error.
	if config.remote_config_attributes_enabled ~= nil
		and type(config.remote_config_attributes_enabled) ~= "boolean" then
		return nil, "invalid_remote_config_attributes_enabled"
	end
	local remote_config_attributes_enabled = config.remote_config_attributes_enabled == true
	if remote_config_attributes_enabled and not has_app_url then
		return nil, "remote_config_attributes_requires_app_url"
	end
	if config.promotions_enabled ~= nil and type(config.promotions_enabled) ~= "boolean" then
		return nil, "invalid_promotions_enabled"
	end
	if config.purchase_reference_enabled ~= nil and type(config.purchase_reference_enabled) ~= "boolean" then
		return nil, "invalid_purchase_reference_enabled"
	end
	local promotions_enabled = config.promotions_enabled == true
	if promotions_enabled and not has_app_url then
		return nil, "promotions_requires_app_url"
	end
	-- Dual-mode auth. EITHER a Mode B async `token_provider` (a
	-- per-tenant ingest JWT minted by the host) OR a Mode A `publishable_key` (the
	-- non-secret publishable `sp_ingest_...` key, safe to embed client-side)
	-- satisfies the config. Mode is selected by presence: a configured
	-- `token_provider` yields the ingest Bearer (Mode B); otherwise the
	-- `publishable_key` is the ingest Bearer (Mode A).
	--
	-- A configured app URL or explicit client checkout can use a separate publishable key.
	if config.token_provider ~= nil and type(config.token_provider) ~= "function" then
		return nil, "invalid_token_provider"
	end
	if config.publishable_key ~= nil and type(config.publishable_key) ~= "string" then
		return nil, "invalid_publishable_key"
	end
	local has_token_provider = type(config.token_provider) == "function"
	local has_publishable_key = type(config.publishable_key) == "string" and config.publishable_key ~= ""
	local checkout = config.purchase_reference_enabled and (config.source or "client") == "client"
	if has_token_provider and has_publishable_key and not has_app_url and not checkout then
		return nil, "auth_mode_conflict"
	end
	if not has_token_provider and not has_publishable_key then
		return nil, "auth_required"
	end
	if has_app_url and not has_publishable_key then
		return nil, "remote_config_publishable_key_required"
	end
	local source = config.source or "client"
	if source ~= "client" and source ~= "server" and source ~= "backend" then
		return nil, "invalid_source"
	end
	local batch_size, batch_size_err = normalize_integer(config.batch_size, 25, 1, 100, "invalid_batch_size")
	if not batch_size then
		return nil, batch_size_err
	end
	-- 1000 is the cross-SDK canonical default: the Go, Unity, and
	-- Unreal SDKs and the platform docs all use a 1000-event in-memory queue.
	local buffer_size, buffer_size_err = normalize_integer(config.buffer_size, 1000, 1, nil, "invalid_buffer_size")
	if not buffer_size then
		return nil, buffer_size_err
	end
	local flush_interval_seconds, flush_interval_err =
		normalize_positive_number(config.flush_interval_seconds, default_flush_interval_seconds,
			"invalid_flush_interval_seconds")
	if not flush_interval_seconds then
		return nil, flush_interval_err
	end
	-- A background stay this long ends the session at the resume (the
	-- automatic session boundary, on_window_event).
	local session_timeout_seconds, session_timeout_err =
		normalize_positive_number(config.session_timeout_seconds, 30, "invalid_session_timeout_seconds")
	if not session_timeout_seconds then
		return nil, session_timeout_err
	end
	-- FINITE as well as positive. NaN and math.huge pass the positivity test,
	-- and every elapsed comparison against them is false, so the boundary would
	-- silently never fire; the setting is a timeout, not a switch.
	if session_timeout_seconds ~= session_timeout_seconds or session_timeout_seconds == math.huge then
		return nil, "invalid_session_timeout_seconds"
	end
	local foreground_idle_timeout_seconds = normalize_positive_number(config.foreground_idle_timeout_seconds, 1800)
	if not foreground_idle_timeout_seconds or foreground_idle_timeout_seconds ~= foreground_idle_timeout_seconds
		or foreground_idle_timeout_seconds == math.huge then
		return nil, "invalid_foreground_idle_timeout_seconds"
	end
	local http_timeout_seconds, publish_timeout_err =
		normalize_positive_number(config.http_timeout_seconds, 15, "invalid_http_timeout_seconds")
	if not http_timeout_seconds then
		return nil, publish_timeout_err
	end
	local token_refresh_lead_seconds, token_refresh_lead_err =
		normalize_non_negative_number(config.token_refresh_lead_seconds, 60, "invalid_token_refresh_lead_seconds")
	if token_refresh_lead_seconds == nil then
		return nil, token_refresh_lead_err
	end
	local rejection_capacity =
		normalize_integer(config.rejection_capacity, 64, 1, nil, "invalid_rejection_capacity")
	if not rejection_capacity or rejection_capacity == math.huge then
		return nil, "invalid_rejection_capacity"
	end
	if config.diagnostics ~= nil and type(config.diagnostics) ~= "function" then
		return nil, "invalid_diagnostics"
	end
	if config.feedback_sender ~= nil and type(config.feedback_sender) ~= "function" then
		return nil, "invalid_feedback_sender"
	end
	if config.spool_enabled ~= nil and type(config.spool_enabled) ~= "boolean" then
		return nil, "invalid_spool_enabled"
	end
	local spool_max_events, spool_max_events_err =
		normalize_integer(config.spool_max_events, 500, 1, nil, "invalid_spool_max_events")
	if not spool_max_events then
		return nil, spool_max_events_err
	end
	-- The spool is persisted through the runtime save-file API, which caps a
	-- saved table at 512 KB; the byte budget is capped at 384 KB so the
	-- approximate size estimate plus serialization overhead stays clear of it.
	local spool_max_bytes, spool_max_bytes_err =
		normalize_integer(config.spool_max_bytes, 262144, 1024, 393216, "invalid_spool_max_bytes")
	if not spool_max_bytes then
		return nil, spool_max_bytes_err
	end
	-- Consent-receipt `kind` emission.
	-- Default (nil/true): every `POST /v1/consent` body carries the
	-- receipt's stored actor class next to `actor_identifier`. `false` is
	-- the escape hatch for a deployment whose server still runs the older
	-- strict consent decoder, which
	-- 400-rejects a kind-bearing body as an unknown field — a terminal
	-- outcome that would drop the receipt, denials included. Suppression is
	-- wire-build-time only: the kind is always chosen, persisted with the
	-- receipt, and used for dispatch-credential selection.
	if config.consent_kind_emission_enabled ~= nil
		and type(config.consent_kind_emission_enabled) ~= "boolean" then
		return nil, "invalid_consent_kind_emission_enabled"
	end
	if config.play_install_referrer_enabled ~= nil and type(config.play_install_referrer_enabled) ~= "boolean" then
		return nil, "invalid_play_install_referrer_enabled"
	end
	if config.play_install_referrer_enabled and config.anonymous_id ~= nil and not valid_identity(config.anonymous_id) then
		return nil, "invalid_anonymous_id"
	end
	if config.request_compression_enabled ~= nil
		and type(config.request_compression_enabled) ~= "boolean" then
		return nil, "invalid_request_compression_enabled"
	end
	local out = {
		ingest_url = trim_slash(config.ingest_url),
		app_url = has_app_url and trim_slash(config.app_url) or nil,
		remote_config_enabled = remote_config_enabled,
		workspace_id = config.workspace_key,
		app_id = config.app_key,
		environment_id = config.environment_key,
		app_version = config.app_version,
		app_build = config.app_build,
		source = source,
		consent_kind_emission_enabled = config.consent_kind_emission_enabled ~= false,
		request_compression_enabled = config.request_compression_enabled ~= false,
		platform = resolve_envelope_platform(config, diagnostics),
		play_install_referrer_enabled = config.play_install_referrer_enabled == true,
		transport = config.transport,
		token_provider = config.token_provider,
		publishable_key = has_publishable_key and config.publishable_key or nil,
		experiments_enabled = experiments_enabled,
		remote_config_attributes_enabled = remote_config_attributes_enabled,
		promotions_enabled = promotions_enabled,
		purchase_reference_enabled = config.purchase_reference_enabled == true,
		feedback_sender = config.feedback_sender,
		diagnostics = diagnostics,
		rejection_capacity = rejection_capacity,
		batch_size = batch_size,
		buffer_size = buffer_size,
		flush_interval_seconds = flush_interval_seconds,
		session_timeout_seconds = session_timeout_seconds,
		foreground_idle_timeout_seconds = foreground_idle_timeout_seconds,
		http_timeout_seconds = http_timeout_seconds,
		token_refresh_lead_seconds = token_refresh_lead_seconds,
		spool_enabled = config.spool_enabled ~= false,
		spool_max_events = spool_max_events,
		spool_max_bytes = spool_max_bytes,
	}
	local promotions_err = promotions_runtime.configure(out, config)
	if promotions_err then return nil, promotions_err end
	return out
end

local Client = {}
Client.__index = Client

-- Summary builders consume their samples on every attempt, but keep a
-- stamped snapshot when the queue alone refuses it.
local queue_only_refusals = { queue_full = true }
local MAX_OWED_SUMMARIES = 8

-- ⚠ THE SESSION IS ONE VALUE: its id, its sequence and its perf and network
-- samplers. A renewal makes a new value and swaps it in whole; nothing of a
-- session is mutated into the next one.
local function new_session(session_id)
	return {
		id = session_id,
		sequence = 0,
		perf = sampling.new_perf(),
		network = sampling.new_network(),
	}
end

local function construct(config, normalized)
	local stored = storage.load(normalized) or {}
	local anonymous_id
	-- A configured anonymous_id override that REPLACES a different valid
	-- persisted actor boots a FRESH IDENTITY: the persisted consent decision
	-- belongs to the actor that made it and is never applied to the new one.
	-- Restoring it would launder consent across actors — the new actor would
	-- boot "granted" without ever deciding, load the old actor's spool, and
	-- the identity rewrite below would durably re-record the old actor's
	-- decision under the new id. A MATCHING override restores unchanged.
	local override_replaced_actor = false
	-- Whether THIS boot minted the anon because neither the override nor the
	-- stored id was usable. Ordinarily harmless — the fresh id inherits this
	-- install's record, as the comment above says. It stops being harmless the
	-- moment an unreadable-evidence imposition is also in force: see
	-- persist_identity.
	local anonymous_id_regenerated = false
	if valid_identity(config.anonymous_id) then
		anonymous_id = config.anonymous_id
		override_replaced_actor = valid_identity(stored.anonymous_id)
			and stored.anonymous_id ~= config.anonymous_id
	elseif valid_identity(stored.anonymous_id) then
		anonymous_id = stored.anonymous_id
	else
		anonymous_id = id.uuid_v7()
		anonymous_id_regenerated = true
	end
	local consent_state = "unknown"
	if not override_replaced_actor
		and (stored.consent_analytics == "granted" or consent_denied_state(stored.consent_analytics)) then
		-- The persisted decision is restored only for the actor that made it
		-- (no override, a matching override, or a freshly minted/self-healed
		-- anon inheriting this install's record). On an override mismatch the
		-- new actor starts "unknown": the untouched-on-disk decision is
		-- ignored, the identity rewrite below persists the override WITHOUT a
		-- consent key (persist_identity writes one only for explicit states),
		-- and the "unknown" state routes init through the non-granted spool
		-- purge — the old actor's envelopes never load for the new actor, and
		-- a failed purge fails closed exactly like every other non-granted
		-- init (spool_purge_pending). Retained consent RECEIPTS are not
		-- consent state and keep their own load rules below: they document
		-- the OLD actor's decisions and still deliver (or drop/park) under
		-- the per-receipt credential rules.
		consent_state = stored.consent_analytics
	end
	-- The (stamp, seq) pair of the decision the restored state came from
	-- (persisted by persist_identity since the denial-marker fix; legacy
	-- records carry neither — seq reads 0). The belt below compares retained
	-- denial receipts against the PAIR: clock.iso_utc is second-precision,
	-- so the monotonic per-install decision seq is what breaks a
	-- same-second stamp tie (Godot parity).
	local consent_decided_at = nil
	local consent_decision_seq = 0
	if consent_state ~= "unknown" and type(stored.consent_decided_at) == "string"
		and stored.consent_decided_at ~= "" then
		consent_decided_at = stored.consent_decided_at
		if type(stored.consent_decision_seq) == "number"
			and stored.consent_decision_seq >= 0 then
			consent_decision_seq = math.floor(stored.consent_decision_seq)
		end
	end
	-- THE SUPERSESSION SURVIVES THE RESTART IT DESCRIBES. Read back so a
	-- later identity rewrite re-emits it rather than silently dropping the one
	-- fact that says this record replaced evidence nobody could read.
	--
	-- The witness is validated against a CLOSED SET of two, not against
	-- "non-empty string". An open read admits whatever a corrupted or
	-- hand-edited record happens to hold and then re-persists it, which turns
	-- one damaged file into a permanent claim about provenance -- and the
	-- accepted set is the thing that must be enumerated, because an
	-- exclusion list fails open the moment a third witness is invented.
	-- GATED ON `override_replaced_actor` FOR THE SAME REASON THE STATE ABOVE IS.
	-- A supersession is provenance for a DECISION, so it belongs to the subject
	-- who made it. When a configured `anonymous_id` replaces a different valid
	-- persisted actor this boot deliberately ignores that actor's consent -- and
	-- adopting its provenance anyway would have carried the OLD subject's witness
	-- and timestamp under the NEW anon on the very next identity self-heal, and
	-- kept them under every later decision the new actor made. Attributing one
	-- subject's consent history to another is worse than losing it: the record
	-- would say this actor superseded evidence it never had.
	local consent_superseded_unreadable_at = nil
	local consent_superseded_unreadable_by = nil
	local consent_superseded_unreadable_seq = 0
	if not override_replaced_actor then
		local at, by, seq = supersession_pair(
			stored.consent_superseded_unreadable_at,
			stored.consent_superseded_unreadable_by,
			stored.consent_superseded_unreadable_seq)
		if at ~= nil then
			consent_superseded_unreadable_at = at
			consent_superseded_unreadable_by = by
			consent_superseded_unreadable_seq = seq
		end
	end
	-- WRITE-AHEAD DENIAL MARKER: a denied-state set_consent writes this small
	-- witness BEFORE the identity write and retires it only once the record
	-- durably holds the decision — so a denial whose identity persist failed
	-- (surfaced then as consent_persist_failed) followed by a process exit
	-- cannot leave the stale pre-denial record as the only thing this launch
	-- reads. A present marker is IMPOSED over whatever the record restored
	-- for ITS OWN actor — the actor match is the scope rule: the marker
	-- witnesses a decision that actor really made, so a granted (or absent)
	-- restore yields to it, while a fresh or overriding actor never inherits
	-- it (a marker must not MANUFACTURE a decision — the #40 laundering rule
	-- extends to markers; a mismatched-actor marker stays inert AND stays on
	-- disk, because its own actor's record is still unresolved). An
	-- unreadable or malformed marker may witness a denial but cannot name
	-- its actor: it fails closed over a granted restore only — the one
	-- restore it could be contradicting — and is never retired on this
	-- launch's evidence.
	local marker_unreadable = false
	local marker, marker_err = storage.load_consent_denial_marker(normalized)
	local marker_present = type(marker) == "table" and next(marker) ~= nil
	local marker_valid = marker_present
		and consent_denied_state(marker.consent_analytics)
		and valid_identity(marker.anonymous_id)
	local imposed_denial_marker = false
	local imposed_marker_code = nil
	-- What the RECORD said before an unreadable-evidence arm overrode it.
	-- Captured, not recomputed: once consent_state is overwritten the real
	-- decision is gone, and persist_identity needs it to avoid writing a
	-- manufactured denial over a genuine grant.
	local restored_state = nil
	local restored_decided_at = nil
	local restored_decision_seq = 0
	if marker_valid and marker.anonymous_id == anonymous_id then
		-- STALE-MARKER GUARD: a marker whose decision
		-- pair the RECORD strictly supersedes is RETIRED, never imposed —
		-- the record proves a newer decision (a later grant included)
		-- landed durably while this marker's best-effort retirement failed
		-- (grant-side clears are deliberately not fail-closed; this
		-- comparison is what keeps them honest, so a stale denial marker
		-- can never override a freshly persisted grant at the next boot).
		-- An EQUAL pair keeps imposing — idempotent for the marker's own
		-- persisted denial, fail-closed for ties — and a stamp-less marker
		-- or record keeps the unconditional fail-closed imposition (neither
		-- side can prove order). Retirement is best-effort: a failed clear
		-- leaves a marker the next boot again declines to impose.
		local marker_stamp = (type(marker.decided_at) == "string"
			and marker.decided_at ~= "") and marker.decided_at or nil
		local marker_seq = (type(marker.decision_seq) == "number"
			and marker.decision_seq >= 0)
			and math.floor(marker.decision_seq) or 0
		local record_supersedes_marker = marker_stamp ~= nil
			and consent_decided_at ~= nil
			and decision_pair_newer(consent_decided_at, consent_decision_seq,
				marker_stamp, marker_seq)
		if record_supersedes_marker then
			storage.clear_consent_denial_marker(normalized)
		else
			if consent_state ~= marker.consent_analytics then
				imposed_marker_code = "denial_marker_imposed"
			end
			consent_state = marker.consent_analytics
			if marker_stamp ~= nil then
				consent_decided_at = marker_stamp
				consent_decision_seq = marker_seq
			end
			-- And the provenance the record never got to hold. Same closed set
			-- of witnesses as the record read, for the same reason: a marker is
			-- a file too, and an open read would re-persist whatever a damaged
			-- one happened to carry.
			local mat, mby, mseq = supersession_pair(
				marker.superseded_unreadable_at,
				marker.superseded_unreadable_by,
				marker.superseded_unreadable_seq)
			if mat ~= nil then
				consent_superseded_unreadable_at = mat
				consent_superseded_unreadable_by = mby
				consent_superseded_unreadable_seq = mseq
			end
			imposed_denial_marker = true
		end
	elseif (marker_err ~= nil or (marker_present and not marker_valid))
		and consent_state == "granted" then
		-- Fail closed on the granted restore alone: a non-granted boot is
		-- already safe, and the record stays UNTOUCHED (no consolidation
		-- write) — a transient read failure must not durably flip a real
		-- grant; the next launch re-evaluates against a healed marker.
		restored_state = consent_state
		restored_decided_at = consent_decided_at
		restored_decision_seq = consent_decision_seq
		consent_state = "denied"
		consent_decided_at = nil
		consent_decision_seq = 0
		imposed_marker_code = "denial_marker_unreadable"
		marker_unreadable = true
	elseif marker_err ~= nil or (marker_present and not marker_valid) then
		-- THE SAME UNREADABILITY UNDER A NON-GRANTED RESTORE. The arm above
		-- fails closed only for a restored GRANT -- correctly, since a
		-- non-granted boot is already safe and must not durably flip. But the
		-- MARKER is just as unreadable here, and an explicit decision that
		-- follows replaces or clears it. Represented by its own flag rather
		-- than through `consent_unreadable_imposed`, which is armed only for
		-- the granted arm: one flag carrying two conditions is the defect this
		-- whole change exists to record.
		marker_unreadable = true
	end
	local client = setmetatable({
		config = normalized,
		rejection_records = {},
		rejection_warning_codes = {},
		rejection_warning_code_count = 0,
		rejection_warnings = 0,
		queue = queue.new(normalized.buffer_size),
		stats = {
			enqueued = 0,
			dropped = 0,
			published = 0,
			failed_batches = 0,
			accepted = 0,
			rejected = 0,
			duplicates = 0,
			observed = 0,
			suppressed = 0,
			consent_recorded = 0,
			-- Declared here so a healthy client reports 0 rather than nothing:
			-- an ALARM whose absence and whose zero look identical cannot be
			-- alerted on, and this one means "there are undeleted personal data
			-- behind an unaccounted denial".
			consent_denial_possibly_undelivered = 0,
			consent_failed = 0,
			consent_persist_failed = 0,
			consent_outbox_evicted = 0,
			consent_outbox_persist_failed = 0,
			spooled = 0,
			spool_resent = 0,
			spool_evicted = 0,
			spool_expired = 0,
			spool_persist_failed = 0,
			last_consent_error = nil,
			last_error = nil,
			last_event_issue = nil,
		},
		token = nil,
		token_expires_at_ms = nil,
		token_request_in_flight = false,
		-- Identity epoch for Mode B mints: bumped when identify() changes the
		-- user, so a mint still in flight for the PREVIOUS session discards
		-- its result instead of installing a token that cannot vouch for the
		-- current one (refresh_token fences its callback on this).
		token_epoch = 0,
		delivery_epoch = 0,
		delivery_clocks = setmetatable({}, { __mode = "v" }),
		in_flight_batch = nil,
		-- Set when a sentinel fact purge finds a publish mid-flight: the
		-- batch on the wire is past recall, but if it fails and is
		-- retained, the settle path filters the withdrawn facts before any
		-- retry or spool capture.
		experiment_purge_awaited = false,
		-- The per-experiment twin for age refusals: the fact matchers of
		-- withdrawals that found a publish mid-flight (nil when none). The
		-- settle path filters a RETAINED batch with them, and a pre-settle
		-- persist/shutdown snapshot leaves their facts out.
		experiment_withdrawals_awaited = nil,
		-- Set while CONDEMNED experiment facts remain on the durable spool
		-- because their removal write failed (the sentinel purge's rewrite,
		-- or the relaunch condemnation filter): durable work still owed.
		-- The condemnation marker's retire check consults this — the
		-- marker must outlive the stale file, or the launch after next
		-- replays the withdrawn keys. Cleared by any successful spool
		-- write (the whole file is rewritten from the filtered state).
		condemned_spool_pending = false,
		publish_in_flight = false,
		publish_retry_after_ms = nil,
		-- Whether the live publish deadline came from a server Retry-After
		-- (binds an explicit flush) or from our own backoff (does not).
		publish_server_retry_after_ms = nil,
		publish_backoff_attempt = 0,
		-- An explicit flush() that was stopped by an asynchronous token mint
		-- before it could exercise its right to bypass our own backoff. The
		-- continuation is an AUTOMATIC flush (the settlement wake drives it),
		-- so without carrying the caller's intent across the mint it would be
		-- refused by the very deadline the caller outranked. Consumed by the
		-- next dispatch attempt; a SERVER deadline is never bypassable and is
		-- deliberately not recorded here.
		publish_bypass_owed = false,
		user_id = valid_identity(config.user_id) and config.user_id or nil,
		anonymous_id = anonymous_id,
		consent_state = consent_state,
		-- The ISO stamp of the decision consent_state came from (an explicit
		-- set_consent, the restored record, an imposed marker, or the belt
		-- receipt below) — persisted with the identity record so a later
		-- granted restore can be cross-checked against strictly-newer
		-- retained denial receipts. nil for "unknown" and legacy records.
		consent_decided_at = consent_decided_at,
		consent_decision_seq = consent_decision_seq,
		-- Set while a fail-closed state was imposed from evidence that could
		-- not name what it lost (an unreadable marker, an unreadable receipt
		-- trail). persist_identity consults this so a memory-only refusal
		-- can never be written down; the arms that supersede it -- the
		-- belt's concrete denial, an explicit fresh decision -- clear it.
		consent_unreadable_imposed = restored_state ~= nil,
		consent_superseded_unreadable_at = consent_superseded_unreadable_at,
		consent_superseded_unreadable_by = consent_superseded_unreadable_by,
		consent_superseded_unreadable_seq = consent_superseded_unreadable_seq,
		consent_marker_unreadable = marker_unreadable,
		anonymous_id_regenerated = anonymous_id_regenerated,
		consent_restored_state = restored_state,
		consent_restored_decided_at = restored_decided_at,
		consent_restored_decision_seq = restored_decision_seq,
		-- Set while the LATEST decision is a denial whose respective durable
		-- write is still owed (identity record / write-ahead marker).
		-- shutdown() retries both and refuses to finalize (consent_pending)
		-- while NO durable witness of the denial exists anywhere — a stale
		-- granted record silently surviving an explicit revocation is the
		-- one loss teardown can always prevent.
		consent_denial_record_pending = false,
		consent_denial_marker_pending = false,
		-- Durable consent-receipt outbox (mirror of the persisted record,
		-- oldest receipt first). Receipts are delivered serially, strictly in
		-- decision order; consent_outbox_dirty marks a durable write that is
		-- still owed (retried at every consent dispatch point), and the
		-- consent deferral fields pace retries independently of the events
		-- plane's publish deferral. While a dispatch is in flight,
		-- consent_in_flight_key holds that receipt's idempotency_key (parked
		-- receipts are skipped, so the in-flight receipt is not always the
		-- head — the grant-dispatch gate releases by key identity).
		consent_outbox = {},
		consent_outbox_dirty = false,
		consent_held_grants = {},
		consent_send_in_flight = false,
		consent_in_flight_key = nil,
		consent_retry_after_ms = nil,
		consent_backoff_attempt = 0,
		-- The idempotency_key of the receipt whose retryable failure armed
		-- the CURRENT consent deferral window. The window is plane-wide by
		-- design (same-actor retries must keep pacing), but when identify()
		-- switches the vouched actor and thereby PARKS the arming receipt,
		-- the window would outlive its owner and hold the next dispatchable
		-- head — possibly a fresh decision — for up to the 24h clamp; the
		-- identity change resets it (see identify).
		consent_deferral_armed_key = nil,
		-- The receipt that has already spent its one free re-mint on a 401.
		-- A second 401 for the same key paces on the backoff instead.
		consent_auth_retried_key = nil,
		-- The receipt that has already spent its one free immediate retry on a
		-- server Retry-After: 0. A second zero for the same key paces on the
		-- backoff, or the server buys a POST per frame by repeating itself.
		consent_zero_retried_key = nil,
		spool_record = {},
		-- The append path's derived view of spool_record (per-entry size
		-- estimates and their running total), or nil when it must be
		-- rebuilt. Never a source of truth: spool_record is.
		spool_state = nil,
		spool_index = {},
		spool_batches = {},
		-- Deferred durable-spool work (retried at later dispatch points):
		-- entries acknowledged/terminally-rejected whose removal rewrite is
		-- still owed, and a denied/disabled purge that has not landed yet.
		spool_settled = {},
		spool_rewrite_pending = false,
		spool_purge_pending = false,
		-- The durable age-withdrawal debt (event_id -> event_ts): spooled
		-- facts an age withdrawal settled while their removal rewrite could
		-- not land, also in the storage debt file so a relaunch drops them.
		-- Spent by any spool write or purge that lands.
		-- `withdrawn_debt_save_owed` marks a debt the file does not hold yet.
		withdrawn_fact_debt = nil,
		withdrawn_debt_save_owed = false,
		-- A spent debt whose separate file clear still needs to land.
		withdrawn_debt_clear_owed = false,
		-- Server-requested backpressure deadline (epoch ms) stored with the
		-- record; spool_disk_deadline_ms mirrors what the record carries.
		spool_retry_after_ms = nil,
		spool_disk_deadline_ms = nil,
		-- `session` is the OPEN session value, `ended_session` the last one
		-- ENDED (until the next opens), and `sessionless` the samplers and
		-- sequence of a client with no session open -- a backend source's
		-- normal state. session_id, session_sequence, session_active, perf and
		-- network are READ-ONLY mirrors of these, written by mirror_session()
		-- alone.
		session = nil,
		ended_session = nil,
		sessionless = { sequence = 0, perf = sampling.new_perf(), network = sampling.new_network() },
		session_id = nil,
		session_sequence = 0,
		session_active = false,
		perf = nil,
		network = nil,
		-- Summary events a FULL queue refused at their build moment. Building
		-- a summary CONSUMES the sampler state, so a failed enqueue would
		-- silently lose the whole sampled window — the built snapshot is
		-- retained here instead and re-enqueued at the next summary point
		-- (bounded by MAX_OWED_SUMMARIES: an ordinary summary point builds
		-- nothing fresh while one is still owed, but a CLOSING session always
		-- takes its samples with it, so each closed session can add one of
		-- each kind; beyond the bound the oldest is dropped and counted). Each entry
		-- keeps the BUILT event: identity, session, and timestamps stay as
		-- stamped at the refusal moment and replay verbatim once the queue
		-- frees (enqueue_owed_summary — never re-tracked under a later
		-- actor), and the Mode B pending-work guards (identify()'s
		-- events_pending refusal, the anon-rotation guard) count these
		-- entries like queued events. Shutdown's housekeeping passes drain
		-- these so exit-time summaries ride the final flush (or the durable
		-- spool) instead of vanishing; persist() captures a still-owed entry
		-- into the durable spool the same way; a denial clears them with the
		-- rest of the un-egressed analytics data.
		owed_summaries = {},
		-- Bounded flush calls still waiting for their events (see
		-- bounded_flush): each holds the event ids queued at its call, its
		-- deadline, its callback, and the first terminal refusal among them.
		flush_drains = {},
		flush_elapsed_seconds = 0,
		-- Summed update(dt): the frame time the session boundary compares
		-- against wall time (on_window_event).
		frame_seconds = 0,
		initialized = true,
	}, Client)
	clock.follow(client)
	client.promotions = promotions_runtime.new(client)
	client:mirror_session()
	-- The experiments subject id is loaded BEFORE any identity rewrite below:
	-- persist_identity carries it forward, so a rewrite triggered by a
	-- changed anonymous id can never drop a previously minted id (dropping
	-- would silently re-bucket the subject on a later re-enable). Loaded
	-- regardless of the experiments flag — but VALIDATED, never verbatim: a
	-- grammar-invalid or oversized stored value would otherwise ride every
	-- later identity write (consent saves included, even with experiments
	-- off), and an oversized one could permanently fail those unrelated
	-- writes. Invalid reads as absent — the consumer mints a fresh subject
	-- at first need, exactly like any other corrupt identity field.
	client.experiments_client_id = experiments_mod.valid_subject_id(
			stored.experiments_client_id)
		and stored.experiments_client_id or nil
	-- LOADED BEFORE THE IDENTITY CONSOLIDATION BELOW, not after. The self-heal
	-- rewrite in that block persists the identity, and persist_identity refuses
	-- only when it can SEE an imposition -- which did not exist yet while this
	-- load sat after it. On the one path where the stored anon is unusable and
	-- only the outbox is unreadable, the record therefore reached disk as
	-- (generated id, restored grant) before anything could stop it, and a
	-- healed trail's denial for the previous actor then read as foreign.
	-- Nothing between here and there touches the outbox file, so moving the
	-- read earlier costs nothing and gives the guard something to guard.
	-- Durable consent-receipt outbox: reload the receipts a previous launch
	-- could not deliver. Deliberately UNCONDITIONAL on the consent state — the
	-- exact opposite of the event spool below: a receipt documents an explicit
	-- decision, so delivering it is permitted (and is the record's whole legal
	-- point) precisely when the analytics pipeline is closed. It still costs a
	-- fresh consent-first install nothing: an empty outbox returns before any
	-- token is minted, so an undecided client stays fully dark. Loaded BEFORE
	-- the spool so the belt cross-check below settles the boot consent state
	-- first — the spool load/purge decision must read the FINAL state.
	local outbox_err
	-- A FRESH SESSION GETS A FRESH RESOLUTION. Resolving once is scoped to this
	-- client, not to the process: without this a second sdk.new() inherits the
	-- previous client's verdict, so one transient read failure fails closed
	-- until the engine itself restarts.
	storage.begin_consent_outbox_session(normalized)
	client.consent_outbox, outbox_err = storage.load_consent_outbox(normalized)
	-- A DEBT ANOTHER CLIENT LEFT IS THIS CLIENT'S TOO. The resolution is shared
	-- across `sdk.new` for one app scope, so a receipt accepted into it whose
	-- write failed is retained in memory and owed on disk -- and a client that
	-- did not adopt the debt treats it as durably retained, letting shutdown
	-- complete and a process exit lose the decision.
	client.consent_outbox_dirty = storage.consent_outbox_owed(normalized)
	-- TWO different facts, and only one is about the restored state. PRESERVING
	-- THE EVIDENCE is unconditional: a trail that could not be read must not be
	-- replaced by its salvageable subset whatever the record says, because a
	-- denied or unknown restore still dispatches the salvageable receipts and
	-- their acknowledgment rewrites the mirror over an entry that may be an
	-- undelivered denial. WITHHOLDING A GRANT is what stays conditional on
	-- there being a grant.
	if outbox_err ~= nil then
		client.consent_outbox_unreadable = true
		client.stats.consent_denial_possibly_undelivered = 1
		client:diagnose({
			scope = "consent",
			status = "unaccounted",
			code = "consent_denial_possibly_undelivered",
			-- WHICH THING TO GO AND LOOK AT. Computed where the read happened,
			-- because that is the only place the difference is visible: a store
			-- that never replied and a store that replied with something
			-- unusable both leave us without a trail, and they send an operator
			-- to different places. "store" is the device, "record" is the file.
			cause = storage.consent_outbox_unaccounted_cause(normalized),
		})
	end
	if outbox_err ~= nil and client.consent_state == "granted" then
		-- FAIL CLOSED on the granted restore, exactly as the unreadable
		-- marker arm does above and for the same reason. This trail is an
		-- accepted denial witness — shutdown() finalizes on a retained
		-- receipt alone when the record and the marker both failed to
		-- write — so a read that lost part of it cannot be read as "nothing
		-- was ever refused". The salvageable entries stay loaded: they are
		-- still deliverable, and the belt below still runs on them.
		--
		-- Memory-only, like the marker arm: the record is NOT rewritten (see
		-- persist_identity, which shadows on consent_unreadable_imposed), the
		-- file is not retired, and the next launch re-evaluates against a
		-- trail that may by then read cleanly.
		client.consent_restored_state = client.consent_state
		client.consent_restored_decided_at = client.consent_decided_at
		client.consent_restored_decision_seq = client.consent_decision_seq
		client.consent_unreadable_imposed = true
		-- The hold above is SEPARATE from this shared imposition flag on purpose. The shadow in
		-- persist_identity must cover BOTH arms — a manufactured denial must
		-- never be written down whichever file could not be read — but the
		-- outbox WRITE HOLD must key on THIS outbox failing and nothing else.
		-- Keyed on the shared flag it held a perfectly readable outbox hostage
		-- to an unreadable MARKER: an acknowledged receipt left the write owed
		-- and shutdown() then answered consent_pending forever.
		client.consent_state = "denied"
		client.consent_decided_at = nil
		client.consent_decision_seq = 0
		consent_state = client.consent_state
		-- Surfaced under its own code, not the marker's: the marker decided
		-- nothing here, and a diagnosis that misnames its cause sends the
		-- integrator to the wrong file.
		client:diagnose({
			scope = "consent",
			status = "restored",
			code = "consent_outbox_unreadable",
		})
	end

	if imposed_denial_marker then
		-- CONSOLIDATION: the marker imposed this boot's denied state; converge
		-- the identity record (which also carries any anonymous-id rewrite)
		-- and retire the marker only once the record durably holds the
		-- denial. A failed write leaves the marker armed — it stays the only
		-- durable witness until the record catches up at a later launch.
		if client:persist_identity() then
			storage.clear_consent_denial_marker(normalized)
		else
			client.stats.consent_persist_failed =
				client.stats.consent_persist_failed + 1
		end
	elseif stored.anonymous_id ~= anonymous_id
		and imposed_marker_code ~= "denial_marker_unreadable" then
		-- The anonymous-id self-heal rewrite (corrupt/oversized/missing
		-- stored anon) — but NEVER while the unreadable-marker arm has
		-- imposed its transient fail-closed denial:
		-- persist_identity writes the CURRENT consent state, so this
		-- rewrite would durably overwrite a real granted record with a
		-- denial manufactured from an unreadable file. The imposed state is
		-- memory-only by design — nothing egresses this session — and the
		-- heal simply re-runs at the next launch once the marker is
		-- readable again (until then each boot re-mints a fresh in-memory
		-- anon; no data flows under the imposed denial, so nothing is
		-- attributed to the unpersisted id).
		client:persist_identity()
	end
	if imposed_marker_code then
		-- Surface the fail-closed boot: the restored record did not decide
		-- this launch's consent state — the write-ahead marker (or its
		-- unreadable remains) did.
		client:diagnose({
			scope = "consent",
			status = "restored",
			code = imposed_marker_code,
		})
	end
	if override_replaced_actor then
		-- Surface the fresh-identity reset: the persisted decision was NOT
		-- carried over to the overriding actor (distinct from the load-time
		-- "identity_changed" receipt/spool drops — nothing here was sent or
		-- deleted, the old decision simply does not apply to the new actor).
		client:diagnose({
			scope = "consent",
			status = "dropped",
			code = "identity_override_changed",
		})
	end
	-- Remote config selects the anonymous ID only with granted consent; other
	-- states select an empty client scope. Live accessors keep dispatch and
	-- startup cache selection aligned with the client's current decision.
	if normalized.remote_config_enabled then
		client.remote_config = remote_config_mod.new(normalized, function()
			return client.anonymous_id
		end, function()
			-- Read live at dispatch: denial strips identity and attributes.
			return client.consent_state
		end)
	end
	if normalized.token_provider and not normalized.publishable_key
		and #client.consent_outbox > 0 then
		-- The narrow could-never-send anti-wedge drop, scoped to the ONE
		-- configuration where it is true: Mode B with no publishable key.
		-- Mode B tokens are minted bound to the CURRENT anonymous ID, so an
		-- ANON-keyed receipt whose decision-time anon snapshot no longer
		-- matches would pair the old actor with a token bound to the new
		-- anon and be rejected on every retry — a wedged head that blocks
		-- the rest of the trail forever. Drop exactly those at load —
		-- deterministic, surfaced via diagnostics — like the event spool's
		-- identity_changed rule below. The same rule covers the ACTOR
		-- itself: with no publishable key the minted token is the only
		-- credential, and it vouches solely for the current anon (or a
		-- user_verified receipt's verified user) — an anon-KIND receipt
		-- whose actor_identifier is NOT the current anon has no credential that
		-- could ever lawfully carry it: dispatched under the token it would
		-- be terminally rejected on the actor/subject mismatch or land the
		-- decision under the wrong actor, and retained it would hold
		-- set_anonymous_id's rotation guard in events_pending for as long
		-- as it sat anon-keyed in the outbox. With a publishable_key
		-- configured (Mode A, or Mode B + publishable_key), anon-keyed receipts
		-- dispatch under the key instead — the historic actor is the
		-- correct subject of those decisions — so nothing is dropped there.
		-- And a user_verified-keyed receipt is NEVER dropped for a
		-- merely-absent identity: it may be the only record of that actor's
		-- consent change (worst case an undelivered withdrawal), so it
		-- parks instead (receipt_parked) until a Mode B session vouches for
		-- its actor.
		local kept_receipts = {}
		local mismatched_receipts = 0
		for i = 1, #client.consent_outbox do
			local receipt = client.consent_outbox[i]
			if receipt.admission_basis or receipt.kind == "user_verified"
				or (receipt.anonymous_id == client.anonymous_id
					and receipt.actor_identifier == client.anonymous_id) then
				kept_receipts[#kept_receipts + 1] = receipt
			else
				mismatched_receipts = mismatched_receipts + 1
			end
		end
		if mismatched_receipts > 0 then
			-- AN INTENTIONAL REMOVAL, said out loud. These receipts name an
			-- actor no credential this session holds can send for, so they are
			-- not pending work -- and under a whole-list write the storage layer
			-- could not tell that from a list the caller had not seen, and would
			-- restore them. A restored anon grant then holds the event grant
			-- gate open for the session and blocks anon rotation.
			local held, dropped_keys = {}, {}
			for j = 1, #kept_receipts do held[kept_receipts[j]] = true end
			for i = 1, #client.consent_outbox do
				if not held[client.consent_outbox[i]] then
					dropped_keys[#dropped_keys + 1] = client.consent_outbox[i].idempotency_key
				end
			end
			local ok, reason = storage.drop_consent_receipts(client.config,
				dropped_keys)
			client:record_outbox_op(ok, reason)
			client:diagnose({
				scope = "consent",
				status = "dropped",
				code = "identity_changed",
				count = mismatched_receipts,
			})
		end
	end
	-- Monotonic mint floor: a FRESH decision must outrank every retained
	-- (stamp, seq) pair even when the record write failed — the retained
	-- receipt then carries the highest seq the install has minted — so the
	-- floor is the max over the record's seq, the marker's (imposed or
	-- not; an inert foreign-actor marker still witnesses a mint), and every
	-- retained receipt's. set_consent mints strictly above it.
	local consent_seq_floor = consent_decision_seq
	if marker_present and type(marker.decision_seq) == "number"
		and marker.decision_seq > consent_seq_floor then
		consent_seq_floor = math.floor(marker.decision_seq)
	end
	for i = 1, #client.consent_outbox do
		local retained_seq = client.consent_outbox[i].decision_seq
		if type(retained_seq) == "number" and retained_seq > consent_seq_floor then
			consent_seq_floor = math.floor(retained_seq)
		end
	end
	-- AND THE PROVENANCE SEQ THE BOOT JUST ADOPTED. A record can carry a valid
	-- provenance triplet while its consent value or decision pair is malformed,
	-- and then `consent_decision_seq` is 0 while the adopted provenance seq is
	-- not -- so the next genuine supersession would mint BELOW the pair it
	-- replaces, and the seq-first merge would put the older provenance back over
	-- it. The floor is the max over everything the install is known to have
	-- minted, and the provenance seq is such a witness exactly like a retained
	-- receipt's.
	if consent_superseded_unreadable_seq > consent_seq_floor then
		consent_seq_floor = consent_superseded_unreadable_seq
	end
	client.consent_seq_floor = consent_seq_floor
	-- The time of a decision has the same floor (set_consent).
	local consent_ms_floor = 0
	for _, stamp in ipairs({ consent_decided_at or "", client.consent_restored_decided_at or "",
		marker_present and marker.decided_at or "" }) do
		consent_ms_floor = math.max(consent_ms_floor, clock.from_iso(stamp) or 0)
	end
	for _, receipt in ipairs(client.consent_outbox) do
		consent_ms_floor = math.max(consent_ms_floor, clock.from_iso(receipt.decided_at) or 0)
	end
	client.consent_ms_floor = consent_ms_floor
	-- BELT against a stale granted record: the write-ahead marker above is
	-- the primary witness for a denial whose identity write failed, but a
	-- RETAINED (undelivered) denial receipt is durable evidence too — scoped,
	-- stamped, and already loaded. A denial-carrying receipt for THIS actor
	-- whose (decided_at, decision_seq) pair is STRICTLY newer than the
	-- restored record's decision proves the granted restore stale (the
	-- denial's record write never landed and its marker is gone or was
	-- never written — the pre-marker releases): boot the receipt's denial
	-- instead and converge the record best-effort; the receipt itself stays
	-- retained and delivers under its own rules. The strictness keeps a
	-- genuinely newer grant in charge — a same-pair or older denial receipt
	-- (a deny-then-grant whose denial receipt is still undelivered) never
	-- flips it; the seq half is what breaks a same-second stamp tie (see
	-- decision_pair_newer). A granted record without a provable decision
	-- stamp fails closed to the denial. Receipt scope still has to match.
	-- The belt runs against the RESTORED record even when an unreadable-
	-- evidence arm has already imposed a denial over it. Comparing against
	-- the imposed state would skip the belt entirely (it is no longer
	-- "granted") and lose the salvageable half of a damaged trail: a receipt
	-- that IS readable and IS strictly newer is concrete evidence, and
	-- concrete evidence should win over an unknown — including by being
	-- written down, which the imposition alone must never be.
	local belt_state = client.consent_state
	local belt_decided_at = client.consent_decided_at
	local belt_decision_seq = client.consent_decision_seq
	if client.consent_unreadable_imposed then
		belt_state = client.consent_restored_state
		belt_decided_at = client.consent_restored_decided_at
		belt_decision_seq = client.consent_restored_decision_seq
	end
	-- A retained forced denial also restores an older unknown/denied record
	-- when both its identity and marker writes failed. Reuse the same durable
	-- handoff before delivery can retire that last witness. Ordinary receipts
	-- still correct only grants; they do not manufacture consent on an unknown.
	if belt_state == "granted" or belt_state == "unknown" or belt_state == "denied" then
		local stale_denial = nil
		for i = 1, #client.consent_outbox do
			local receipt = client.consent_outbox[i]
			if type(receipt.categories) == "table"
				and receipt.categories.analytics == false
				and (belt_state == "granted" or receipt.reason == "denied_forced_minor")
				and receipt.anonymous_id == client.anonymous_id
				and type(receipt.decided_at) == "string"
				and decision_pair_newer(receipt.decided_at,
					receipt.decision_seq, belt_decided_at,
					belt_decision_seq)
				and (stale_denial == nil
					or decision_pair_newer(receipt.decided_at,
						receipt.decision_seq, stale_denial.decided_at,
						stale_denial.decision_seq)) then
				stale_denial = receipt
			end
		end
		if stale_denial then
			-- Concrete receipt evidence SUPERSEDES the unknown-evidence
			-- imposition, so the shadow ends here: from now on identity
			-- writes persist this denial, which is exactly what should be
			-- written down.
			--
			-- THIS IS NOT AN EXCEPTION TO "a silent restart never supersedes",
			-- and the distinction is worth stating because a later reader
			-- finding a boot path that clears an imposition will otherwise
			-- either copy it or delete it. What supersedes here is not the
			-- restart and not a default: it is a RECEIPT, which is an explicit
			-- act of the subject that we can read, compared by its own
			-- (stamp, seq) against the restored record's. The restart merely
			-- occasioned the comparison. It also moves in one direction only --
			-- the belt looks for a stale DENIAL under a restored grant -- so
			-- the worst it can do is refuse analytics the subject may have
			-- allowed, never the reverse.
			--
			-- Recorded with `receipt` as the witness, never `decision`: this
			-- act was performed EARLIER and merely read now, and the audit
			-- distinction between that and a fresh choice is the whole content
			-- of the rule.
			--
			-- ONLY WHEN AN IMPOSITION ACTUALLY STOOD. This block is reached by
			-- two roads: an unreadable trail imposed a denial and the belt is
			-- superseding it, or the marker and the outbox both loaded cleanly
			-- and the belt is merely correcting a stale readable grant. Nothing
			-- unreadable was superseded on the second road, so stamping there
			-- would record an event that did not happen -- and would overwrite
			-- genuine earlier provenance read off the record at boot with a
			-- fresher, false one. The flag is read BEFORE it is cleared, because
			-- clearing it is what this block does next.
			if client.consent_unreadable_imposed then
				client.consent_superseded_unreadable_at = stale_denial.decided_at
				client.consent_superseded_unreadable_by = "receipt"
				client.consent_superseded_unreadable_seq =
					stale_denial.decision_seq or 0
			end
			client.consent_unreadable_imposed = false
			-- consent_outbox_unreadable is deliberately NOT cleared here. The
			-- belt learned one thing — this readable receipt outranks the
			-- restored record — and nothing about the entries it could NOT
			-- read. An unreadable entry AFTER this denial is itself a later
			-- decision and may be a grant, so replacing the damaged file with
			-- the sanitized subset would discard a choice the user may have
			-- made. The denial persists; the trail stays protected until a
			-- fresh decision supersedes what could not be read.
			client.consent_restored_state = nil
			client.consent_restored_decided_at = nil
			client.consent_restored_decision_seq = 0
			client.consent_state = stale_denial.reason == "denied_forced_minor"
				and "denied_forced_minor" or "denied"
			client.consent_decided_at = stale_denial.decided_at
			client.consent_decision_seq = stale_denial.decision_seq or 0
			consent_state = client.consent_state
			if not client:persist_identity() then
				client.stats.consent_persist_failed =
					client.stats.consent_persist_failed + 1
				-- WITNESS PRESERVATION: this retained
				-- receipt is the denial's ONLY durable proof, and it is
				-- about to dispatch — a successful delivery removes it from
				-- the outbox, and with the convergence write failed the
				-- next launch would restore the stale grant with no witness
				-- left anywhere. Write the write-ahead marker as the
				-- receipt-independent witness (actor, flavor, and the
				-- receipt's own decision pair), and arm the same pending
				-- flags a live denial's failed writes arm: shutdown()
				-- refuses to finalize while the denial has no durable
				-- witness, and its retry path re-attempts both writes.
				local witness_durable = storage.save_consent_denial_marker(
					normalized, denial_marker_payload(client, client.consent_state))
				client.consent_denial_record_pending = true
				client.consent_denial_marker_pending = not witness_durable
			end
			client:diagnose({
				scope = "consent",
				status = "restored",
				code = "denial_receipt_newer",
			})
		end
	end
	-- Experiment-assignment consumer (dark unless `experiments_enabled`).
	-- Constructed after consent restoration so cached serving observes the
	-- final boot consent state. Restoration itself records no application.
	-- Constructed only when the flag is on — while off there is no subject-id
	-- mint, no fetch, no revalidation, no exposure and no new persistence
	-- keys. The subject id is SDK-managed: it is loaded from the identity
	-- record above (never from config — no host override path exists),
	-- minted lazily by the consumer at first need, and persisted through
	-- persist_identity. Experiment facts are enqueued through the normal
	-- analytics pipeline with the envelope identity rules the facts contract
	-- requires (no user_id; the standard anonymous_id — never the
	-- experiments subject id).
	if normalized.experiments_enabled then
		client.experiments = experiments_mod.new(normalized, {
			closing = function() return client.closing ~= nil or not client.initialized end,
			subject_id = function()
				if not experiments_mod.valid_subject_id(client.experiments_client_id) then
					-- No USABLE captured subject — nil, or a stored value
					-- that fails the wire grammar. Either way a sibling
					-- client in this process may have minted (or healed)
					-- AND persisted a valid subject since this client
					-- captured its copy: re-read the identity record at
					-- mint-decision time and adopt it — one install
					-- converges on ONE subject id (and one cache scope)
					-- instead of the second client re-minting over the
					-- sibling's. Gating on VALIDITY, not nilness, matters:
					-- a captured corrupt string must not block the reload
					-- while the consumer treats it as absent and mints. A
					-- raw field copy (the consumer validates the grammar);
					-- a sibling whose mint could not persist stays
					-- process-local by the documented failed-persist rule,
					-- so there is nothing on disk to adopt in that case.
					local persisted = storage.load(normalized) or {}
					-- Adopt only a VALID sibling value: copying a corrupt
					-- or oversized field would poison this client's
					-- identity writes the same way the init-time load
					-- guard prevents.
					if experiments_mod.valid_subject_id(persisted.experiments_client_id) then
						client.experiments_client_id = persisted.experiments_client_id
					end
				end
				return client.experiments_client_id
			end,
			store_subject_id = function(value)
				client.experiments_client_id = value
				return client:persist_identity()
			end,
			consent = function()
				return client.consent_state
			end,
			analytics_session = function()
				-- The CURRENT session, so nil after an end as before the first
				-- one: the background sweep's pre-session hold then holds after
				-- an end too, and no SDK tick opens the next session.
				return client.session_active and not client:session_deadline() and client.session_id or nil
			end,
			analytics_anonymous_id = function()
				return client.anonymous_id
			end,
			open_owed_session = function()
				-- The fact shape emit() below gives an immediate exposure:
				-- the same predicate, so the session opens exactly when that
				-- enqueue would have opened it — only earlier.
				return client:open_experiment_application_session()
			end,
			emit = function(event_name, props, event_id, overrides)
				-- `overrides` is the ARM-TIME identity of an owed fact
				-- (an exposure drained late must ride the session, the
				-- anonymous id, and the timestamp of the moment its
				-- treatment applied — not the current ones); absent
				-- fields mean "current".
				overrides = overrides or {}
				return client:enqueue_event(event_name, props, nil, {
					event_id = event_id,
					omit_user_id = true,
					session_id = overrides.session_id,
					anonymous_id = overrides.anonymous_id,
					event_ts = overrides.event_ts,
					retryable = overrides.retryable,
					retained_errors = overrides.retained_errors,
					terminal_errors = overrides.terminal_errors,
					sealed_fact = overrides.sealed_fact,
				})
			end,
			purge_facts = function()
				-- The real-subjects sentinel withdrew the assignments AND
				-- their subject-fact keys: experiment facts already
				-- accepted into the analytics pipeline carry those keys
				-- verbatim and must not egress on a later flush.
				return client:purge_experiment_facts()
			end,
			withdrawal_persist_pending = function()
				return client.withdrawn_debt_save_owed == true or client.declaration_spool_pending == true
					or client.spool_purge_pending == true
			end,
			withdraw_facts = function(experiment_key, fact_keys)
				-- An age refusal withdrew ONE experiment's owed
				-- applications for the refused subject: its facts already
				-- accepted into the analytics pipeline must not egress.
				return client:withdraw_experiment_facts(experiment_key, fact_keys)
			end,
			capture_fact = function(event_name, props, event_id, overrides)
				-- Drop-time durable capture: a durable entry delete with
				-- an exposure still owed must not let a process kill lose
				-- the fact — the spool copy replays it at the next launch.
				return client:capture_experiment_fact(
					event_name, props, event_id, overrides)
			end,
			spool_condemned_pending = function()
				-- Condemned facts still on the durable spool (a removal
				-- write that could not land): the condemnation marker
				-- must not retire over them.
				return client.condemned_spool_pending == true
			end,
			live_fact_keys = function(experiment_key)
				-- The fact-key history keeps a retired key only while a
				-- fact of the experiment on this pipeline still carries it.
				return client:live_experiment_fact_keys(experiment_key)
			end,
		})
	end
	-- Offline event spool: re-load the envelopes a previous launch could not
	-- deliver so they re-send (chunked to batch_size) before fresh events. The
	-- consent decision is rechecked first, and ONLY a launch that starts with
	-- a persisted GRANT loads the record for re-send. In every other state the
	-- record is purged at init, without sending:
	--   * a persisted denial — events captured before a revocation never
	--     outlive it (the documented denied semantics);
	--   * a disabled spool — envelopes persisted by an earlier configuration
	--     must not linger on disk, nor resend if the spool is later
	--     re-enabled;
	--   * an "unknown" consent state — the record cannot be PROVEN to have
	--     been written under a grant: a v0.5 install spooled while "unknown"
	--     was still open, an identity record that failed to read may have
	--     carried a denial whose purge is still owed (and init above already
	--     re-wrote the identity record without it), and a lost identity file
	--     leaves the same ambiguity. Without an affirmative persisted grant
	--     NOW, the envelopes are dropped rather than held for a later grant —
	--     the consent-first contract is that a grant opens the pipeline for
	--     FUTURE events only.
	-- The purge is attempted unconditionally and fails closed
	-- (spool_purge_pending) until it lands, so a failed purge is retried at
	-- every later dispatch point and at every later non-granted launch.
	-- The one exception is an event that names the non-objection declaration it
	-- was taken under: it stays on disk, unsent, until this launch declares the
	-- same for the same player (release_saved_events). Everything else in the
	-- record goes with the same write.
	local waiting = {}
	local untouched = consent_state == "unknown" and not marker_unreadable
		and restored_state == nil and not anonymous_id_regenerated
	if consent_state ~= "granted" and not untouched then
		-- A denial, a choice that cannot be read and a new player end what the
		-- service recorded of an earlier declaration.
		storage.save_non_objection(normalized, nil)
	end
	-- Server-requested backpressure survives a relaunch: when the record
	-- carries a still-future Retry-After deadline, seed the publish
	-- deferral so the startup resend waits out the remaining window
	-- (defer_publish's 24h clamp bounds wall-clock skew). An expired
	-- deadline is dropped by the rewrite below.
	local function restore_deadline(stored_deadline)
		if type(stored_deadline) ~= "number" then return end
		local remaining_ms = stored_deadline - clock.unix_ms()
		if remaining_ms > 0 then
			defer_publish(client, remaining_ms / 1000, true)
			-- The server-owned deadline, for the same reason the write
			-- side persists that one: this record only ever carries a
			-- server Retry-After, and re-persisting the effective value
			-- would let a client backoff armed later in this session
			-- inherit the server's authority at the next relaunch.
			client.spool_retry_after_ms = client.publish_server_retry_after_ms
		end
	end
	if untouched and normalized.spool_enabled then
		local saved, stored_deadline = storage.load_spool(normalized)
		for _, event in ipairs(saved) do
			if analytics_retry.mark(event) and not analytics_retry.expired(event, clock.unix_ms()) then
				waiting[#waiting + 1] = event
			end
		end
		if #waiting > 0 then restore_deadline(stored_deadline) end
	end
	if #waiting > 0 and client:write_spool_record(waiting) then
		client.non_objection_backlog = client.spool_record
		for _, event in ipairs(client.spool_record) do
			client.delivery_clocks[event.event_id] = analytics_retry.get(event)
		end
		client:purge_withdrawn_facts()
	elseif consent_state ~= "granted" or not normalized.spool_enabled then
		-- Attempt the purge UNCONDITIONALLY: gating it on a successful read
		-- would let a failed/corrupt read masquerade as "nothing to purge"
		-- and leave the stale file to replay after a later grant/re-enable.
		-- Clearing an absent record is an idempotent no-op.
		if not storage.clear_spool(normalized) then
			-- The purge itself failed. Fail closed: the record is never
			-- loaded or re-sent while the purge is owed, and later
			-- dispatch points keep retrying it until it lands.
			client.stats.spool_persist_failed = client.stats.spool_persist_failed + 1
			client.spool_purge_pending = true
		else
			-- The purge landed: the age-withdrawal debt goes with it.
			client:purge_withdrawn_facts()
		end
	else
		local spooled, stored_deadline, spool_miss =
			storage.load_spool(normalized)
		client.declaration_spool_pending = spool_miss == "unreadable"
		for _, event in ipairs(spooled) do client.delivery_clocks[event.event_id] = analytics_retry.get(event) end
		local expired = client:expire_delivery_batch(spooled)
		if #spooled > 0 then restore_deadline(stored_deadline) end
		local mismatched = 0
		if #spooled > 0 then
			-- Mode B tokens are minted bound to the CURRENT anonymous ID. When a
			-- configured anonymous_id override changed the identity at init,
			-- spooled envelopes carrying the previous one would be rejected
			-- server-side on every re-send. Drop them from the record at load —
			-- deterministic, and surfaced via diagnostics — instead of replaying
			-- them into a guaranteed rejection. Mode A has no token binding, so
			-- historic-identity envelopes re-send unchanged there (the historic
			-- actor is the correct one for those events). An event that waited for
			-- a non-objection declaration is covered by its own player's grant only.
			local kept = {}
			for i = 1, #spooled do
				local mark = analytics_retry.mark(spooled[i])
				if (not normalized.token_provider or spooled[i].anonymous_id == client.anonymous_id)
					and (not mark or non_objection_recording.releases(client, mark)) then
					kept[#kept + 1] = spooled[i]
				else
					mismatched = mismatched + 1
				end
			end
			if mismatched > 0 then
				spooled = kept
				client:diagnose({
					scope = "spool",
					status = "dropped",
					code = "identity_changed",
					count = mismatched,
				})
			end
		end
		local condemned = 0
		local condemnation_covers = false
		local condemnation_stamp_iso = nil
		if #spooled > 0 or spool_miss == "unreadable" then
			if client.experiments then
				condemnation_covers =
					client.experiments:condemnation_covers_current_scope()
				if condemnation_covers then
					condemnation_stamp_iso =
						client.experiments:condemnation_stamp_iso()
				end
			else
				-- Experiments DISABLED (the dark default, or a rollback
				-- launch after an enabled run): the consumer is not
				-- constructed, but the SPOOL is still live — and a prior
				-- enabled run's real-subjects condemnation may still be
				-- armed. A sentinel + failed spool rewrite + death leaves
				-- the sidecar marker as the ONLY guard against replaying
				-- the withdrawn subject-fact keys, so the marker is
				-- honored INDEPENDENTLY of the flag: the sidecar file is
				-- read directly, and with no subject/scope machinery
				-- constructed to disprove it, it condemns conservatively —
				-- the same fail-closed rule the consumer applies when its
				-- comparator goes blind. The marker is deliberately NEVER
				-- retired here: retiring requires proving the covered
				-- record AND spool durably clean, which only the full
				-- machinery can do — a marker whose facts are all
				-- post-stamp condemns nothing below and retires in the
				-- next ENABLED launch's first tick.
				local marker_stamp, _, marker_miss, declarations =
					storage.load_experiments_clear(normalized)
				client.declaration_recovery_records = declarations
				client.declaration_prune_pending = declarations and next(declarations) ~= nil
				if marker_stamp then
					condemnation_covers = true
					condemnation_stamp_iso = clock.iso_utc(marker_stamp)
				elseif marker_miss == "unreadable" then
					-- The sidecar READ failed: an armed condemnation may
					-- sit in the unreadable file. Fail closed exactly like
					-- the consumer's unknown-form marker — condemn with no
					-- stamp, which blanket-filters the experiment facts
					-- below (no partition is possible without the stamp).
					condemnation_covers = true
				end
			end
		end
		if spool_miss == "unreadable" and condemnation_covers then
			-- The spool READ failed while a condemnation is armed: spool
			-- cleanliness is UNPROVEN, not clean — the unreadable file may
			-- still hold pre-sentinel facts carrying withdrawn subject-fact
			-- keys, and nothing was filtered or rewritten this launch.
			-- Record the debt so the marker cannot retire on this launch's
			-- evidence (the retire chokepoint consults this flag); any
			-- later successful whole-file spool write proves cleanliness
			-- and clears it, and an unhealed file simply leaves the marker
			-- armed for the next launch's readable pass.
			client.condemned_spool_pending = true
		end
		if condemnation_covers then
			-- A real-subjects condemnation survived the exit (the sentinel's
			-- clear or its sidecar marker is still armed) AND covers the
			-- current scope: spooled experiment facts carrying the withdrawn
			-- subject-fact keys — a sentinel purge's failed spool rewrite
			-- followed by a process death leaves them here — must not
			-- re-send. The drop is PARTITIONED by the marker's own stamp,
			-- the record partition's dispatch-bound rule extended to the
			-- spool: a fact whose event_ts is STRICTLY AFTER the stamp
			-- postdates the sentinel's authority (a flip-back re-exposure
			-- captured before the exit) and SURVIVES; a fact at/before it
			-- is what the sentinel withdrew and drops. A marker whose
			-- in-scope facts are ALL post-stamp therefore condemns nothing
			-- — the settled-but-unretired sidecar case — and retires on
			-- the first tick instead of eating fresh facts. A stale marker
			-- from a retired environment/credential/subject never reaches
			-- this branch at all (fail-closed when nothing can disprove it:
			-- a blind consumer comparator, or no consumer at all).
			local stamp_iso = condemnation_stamp_iso
			local kept = {}
			for i = 1, #spooled do
				local env = spooled[i]
				local name = env.event_name
				local is_fact = name == "experiment_exposure"
					or name == "experiment_outcome"
				-- The boundary is biased to SURVIVE: envelope timestamps
				-- are second-granular while the marker stamp is
				-- milliseconds, so a fact captured in the SAME UTC second
				-- as the sentinel compares EQUAL — dropping it would eat a
				-- legitimate post-sentinel fact. Equal-or-after survives;
				-- the residual is the mirror-image ≤1s window in which a
				-- pre-sentinel fact shares the sentinel's second and
				-- escapes the drop — accepted and documented (the fact was
				-- real treatment reporting; the deterministic id keeps it
				-- collapsible server-side).
				if is_fact and not (stamp_iso ~= nil
					and type(env.event_ts) == "string"
					and env.event_ts >= stamp_iso) then
					condemned = condemned + 1
				else
					kept[#kept + 1] = env
				end
			end
			if condemned > 0 then
				spooled = kept
				client:diagnose({
					scope = "spool",
					status = "dropped",
					code = "experiments_condemned",
					count = condemned,
				})
			end
		end
		-- The durable age-withdrawal debt: spooled copies an age withdrawal
		-- settled before the process exited without the rewrite that removes
		-- them landing. Honoured whether or not experiments are enabled on
		-- this launch, like the condemnation marker: the spool is live either
		-- way. A copy is the withdrawn one only when its event_ts matches too.
		-- A debt that names nothing restored is stale (the rewrite landed, the
		-- file's clear did not) and is spent below with the rest.
		-- An UNREADABLE debt file may name any spooled fact: it fails closed
		-- like an unreadable condemnation marker without a stamp, dropping
		-- every restored experiment fact while host events restore. Nothing
		-- is held or spent for it: the file stays for a launch that can read
		-- it, where a debt the rewrite below already honoured names nothing
		-- and is spent as stale.
		local withdrawn = 0
		local debt, debt_miss = storage.load_withdrawn_facts(normalized)
		if debt or debt_miss == "unreadable" then
			client.withdrawn_fact_debt = debt
			local kept = {}
			for i = 1, #spooled do
				local env = spooled[i]
				local named
				if debt then
					local ts = type(env) == "table" and debt[env.event_id] or nil
					named = ts ~= nil and ts == (type(env.event_ts) == "string"
						and env.event_ts or "")
				else
					named = type(env) == "table"
						and (env.event_name == "experiment_exposure"
							or env.event_name == "experiment_outcome")
				end
				if named then
					withdrawn = withdrawn + 1
				else
					kept[#kept + 1] = env
				end
			end
			if withdrawn > 0 then
				spooled = kept
				client:diagnose({
					scope = "spool",
					status = "dropped",
					code = "experiments_withdrawn",
					count = withdrawn,
				})
			end
		end
		if #spooled > 0 or mismatched > 0 or condemned > 0 or withdrawn > 0 or expired > 0 then
			if #spooled == 0 then
				client.spool_retry_after_ms = nil
			end
			-- One durable rewrite: persists the identity drop and reapplies
			-- the CURRENT caps — a configuration that lowered the budgets
			-- trims an over-budget old record at load, oldest first (counted
			-- in spool_evicted) — and re-stamps or drops the stored deadline.
			-- A failed rewrite remains owed even when filtering left no
			-- surviving event whose later acknowledgement could retry it.
			if client:write_spool_record(spooled) then
				spooled = client.spool_record
			else
				client.spool_rewrite_pending = true
				-- Keep a condemnation marker alive until the file is clean.
				if condemned > 0 then client.condemned_spool_pending = true end
			end
			if withdrawn > 0 and client.withdrawn_fact_debt ~= nil then
				-- The rewrite that drops the withdrawn copies failed again:
				-- they stay on disk, and so does the debt that names them.
				client.spool_rewrite_pending = true
			end
		elseif client.withdrawn_fact_debt ~= nil and spool_miss ~= "unreadable" then
			-- Nothing restored for the debt to name: a stale debt.
			client:spend_withdrawn_facts()
		end
		if #spooled > 0 then
			client.spool_record = spooled
			client.spool_state = nil
			client:resend_spooled(spooled)
		end
	end
	if client.experiments then
		-- The spool is restored (or purged): only now may the experiments
		-- fact-key history prune, since a restored chunk under a retired key
		-- keeps that key.
		client.experiments:on_spool_restored()
	elseif client.declaration_recovery_records then
		for scope, experiments in pairs(client.declaration_recovery_records) do
			if experiments_mod.declaration_covers_scope(normalized, client.experiments_client_id, scope) then
				for key, marker in pairs(experiments) do
					local fact_keys = {}
					for _, fact_key in ipairs(marker.fact_keys) do fact_keys[fact_key] = true end
					client:withdraw_experiment_facts(key, fact_keys, true)
				end
			end
		end
		-- A known foreign scope cannot own this client's facts. Retain its
		-- witness until the actual cache and live fact references settle.
		client.declaration_recovery_records = nil
		client:prune_declaration_markers()
	end
	-- The retained receipts (reloaded above, before the spool) get their
	-- delivery attempt after the whole init settled — the same dispatch
	-- timing the load-at-the-end shape always had.
	client:try_send_consent_outbox()
	return client
end

function M.new(config, defer_init_diagnostics)
	local snapshot, snapshot_err = snapshot_config(config)
	if not snapshot then return nil, snapshot_err end
	config = snapshot
	-- Constructor diagnostics wait until scope ownership is adopted too.
	local pending = {}
	local constructing = true
	local hook = type(config) == "table" and config.diagnostics or nil
	local diagnostics
	if type(hook) == "function" then
		diagnostics = function(issue)
			if constructing then pending[#pending + 1] = issue else hook(issue) end
		end
	end
	local normalized, err = validate_config(config, diagnostics)
	if not normalized then return nil, err end
	local claim, claim_err = storage.claim_scope(normalized)
	if not claim then return nil, claim_err end
	local ok, client, build_err = pcall(construct, config, normalized)
	if not ok or not client then
		storage.release_scope(claim)
		if not ok then error(client, 0) end
		return nil, build_err
	end
	storage.adopt_scope(claim, client)
	constructing = false
	local function flush_init_diagnostics(is_current)
		local issues = pending
		pending = nil
		if not issues then return end
		for _, issue in ipairs(issues) do
			-- A hook may replace or shut down the facade. No later old issue
			-- may act on its replacement. Detach before any reentrant delivery.
			if is_current and not is_current() then break end
			pcall(hook, issue)
		end
	end
	if defer_init_diagnostics then
		return client, nil, flush_init_diagnostics
	end
	-- Standalone callers have no facade adoption step; preserve delivery before
	-- new() returns, after every constructor state transition has completed.
	flush_init_diagnostics()
	return client
end

function Client:persist_identity()
	if self.consent_unreadable_imposed and self.anonymous_id_regenerated then
		-- REFUSE THE WHOLE WRITE, not just the consent fields. Shadowing the
		-- decision is not enough here: this boot minted a NEW anon because the
		-- stored one was missing or corrupt, so the record would go to disk as
		-- (new actor, restored grant) — binding a decision to an actor that
		-- never made it. When the evidence heals, its denial belongs to the
		-- OLD actor, reads as foreign against the new id, and analytics reopen
		-- against a refusal that was never resolved.
		--
		-- The set_anonymous_id guard cannot cover this: the replacement is
		-- automatic at boot, and the write arrives later through something
		-- unrelated (an experiments subject-id persist, an owed-write retry).
		-- Marked owed; it lands once a fresh decision supersedes the unknown
		-- trail and the imposition ends.
		self.stats.consent_persist_failed = self.stats.consent_persist_failed + 1
		return false
	end
	local record = { anonymous_id = self.anonymous_id }
	local state = self.consent_state
	local decided_at = self.consent_decided_at
	local decision_seq = self.consent_decision_seq
	if self.consent_unreadable_imposed then
		-- A fail-closed state imposed from unreadable evidence is MEMORY
		-- ONLY. Every identity write goes through here — the anonymous-id
		-- rotation, the experiments subject-id store, the boot self-heal —
		-- and any one of them would otherwise stamp a manufactured denial
		-- over a real granted record, making a session refusal permanent and
		-- losing the grant even after the file heals. Shadowing at the one
		-- place that serializes consent covers every caller, present and
		-- future, instead of asking each to remember.
		state = self.consent_restored_state
		decided_at = self.consent_restored_decided_at
		decision_seq = self.consent_restored_decision_seq
	end
	if state == "granted" or consent_denied_state(state) then
		record.consent_analytics = state
		-- The decision's own (stamp, seq) pair rides the record so a later
		-- granted restore can be cross-checked against strictly-newer
		-- retained denial receipts (the boot belt); the seq breaks
		-- same-second stamp ties. Absent for legacy records — the belt then
		-- fails closed to a retained denial.
		if type(decided_at) == "string" then
			record.consent_decided_at = decided_at
			record.consent_decision_seq = decision_seq or 0
		end
	end
	-- The supersession rides EVERY identity write, exactly like the subject
	-- id below and for the same reason: an unrelated rewrite (an anon
	-- rotation, an experiments subject-id persist) must not drop a fact the
	-- record already carried. It is written OUTSIDE the state branch above --
	-- a supersession is a fact about the record's PROVENANCE, and gating it on
	-- the state would drop it for the one state that does not persist a
	-- consent key.
	do
		local at, by, seq = supersession_pair(
			self.consent_superseded_unreadable_at,
			self.consent_superseded_unreadable_by,
			self.consent_superseded_unreadable_seq)
		if at ~= nil then
			record.consent_superseded_unreadable_at = at
			record.consent_superseded_unreadable_by = by
			record.consent_superseded_unreadable_seq = seq
		end
	end
	-- The experiments subject id rides the identity record whenever one is
	-- held — including when the experiments flag is currently off — so an
	-- identity rewrite can never drop a previously minted id (dropping would
	-- silently re-bucket the subject on a later re-enable).
	if type(self.experiments_client_id) == "string" and self.experiments_client_id ~= "" then
		record.experiments_client_id = self.experiments_client_id
	end
	-- THE RECORD IS SHARED AND THIS WRITE IS WHOLE-RECORD, so a client that has
	-- not seen a supersession must not roll one back. Two clients on one scope
	-- are ordinary here: the second is constructed with whatever the record said
	-- at ITS init, and any later unrelated write of its own -- an anon rewrite,
	-- an experiments subject-id persist -- would otherwise rebuild the whole
	-- record from those stale fields and silently erase provenance the first
	-- client recorded in between. Same shape as the outbox hold, which had to
	-- move into the shared resolution for exactly this reason.
	--
	-- ACTOR-SAFELY: only a record for THIS anon can contribute. A record left by
	-- a different actor is not this subject's history, and merging it would
	-- reintroduce the cross-actor attribution the boot path refuses.
	--
	-- NEWER WINS, compared on the stamp, so a second supersession is not rolled
	-- back by a client still holding the first. One load on a path that was
	-- already doing a save.
	local durable = storage.load(self.config)
	if type(durable) == "table"
		and durable.anonymous_id == self.anonymous_id then
		local dat, dby, dseq = supersession_pair(
			durable.consent_superseded_unreadable_at,
			durable.consent_superseded_unreadable_by,
			durable.consent_superseded_unreadable_seq)
		if dat ~= nil and supersession_newer(dat, dseq,
			record.consent_superseded_unreadable_at,
			record.consent_superseded_unreadable_seq) then
			record.consent_superseded_unreadable_at = dat
			record.consent_superseded_unreadable_by = dby
			record.consent_superseded_unreadable_seq = dseq
		end
	end
	return storage.save(self.config, record)
end

-- True while undrained event work — queued, in an in-flight batch,
-- reloaded on the durable spool, or retained as an owed summary snapshot
-- (a BUILT summary a full queue refused; it replays verbatim) — carries a
-- USER identity snapshot other than `user_id`. Events snapshot the
-- identity in force at enqueue time
-- (and spooled envelopes re-send verbatim), so this is exactly the work a
-- credential minted after identifying as `user_id` could not vouch for: a
-- flush after the switch would ship the previous user's events under the
-- new user's Bearer — the event-plane twin of the consent actor/subject
-- mismatch. Anon-snapshotted work (a nil user snapshot: pre-identify
-- events, and facts under the omit_user_id contract) never counts — the
-- mint binds the CURRENT anon as bind_anon regardless of the verified
-- subject, so those envelopes stay vouched for across an identify. Spool
-- entries already settled (delivered or terminally rejected, awaiting only
-- their removal rewrite) can never re-send, so they never count either.
function Client:user_events_pending_for_other(user_id)
	for i = 1, #self.queue.items do
		local snapshot = self.queue.items[i].user_id
		if snapshot ~= nil and snapshot ~= user_id then
			return true
		end
	end
	if self.in_flight_batch then
		for i = 1, #self.in_flight_batch do
			local snapshot = self.in_flight_batch[i].user_id
			if snapshot ~= nil and snapshot ~= user_id then
				return true
			end
		end
	end
	for i = 1, #self.owed_summaries do
		local snapshot = self.owed_summaries[i].event.user_id
		if snapshot ~= nil and snapshot ~= user_id then
			return true
		end
	end
	for i = 1, #self.spool_record do
		local env = self.spool_record[i]
		if env.user_id ~= nil and env.user_id ~= user_id
			and not self.spool_settled[env.event_id] then
			return true
		end
	end
	-- Gameplay starts and sums of this user that wait behind a full queue, even
	-- when all it holds is anonymous. A flush lets them in.
	return self.user_id ~= nil and queue.size(self.queue) > 0 and lifecycle.has_owed_work(self)
end

function Client:discard_promotion_retries()
	self.promotion_epoch = {}
	if self.promotions then self.promotions.actions.shelf_reports = {} end
end

function Client:identify(user_id)
	if not valid_identity(user_id) then
		return false, "invalid_user_id"
	end
	local identity_changed = user_id ~= self.user_id
	if identity_changed then
		-- Gameplay starts and sums that wait were taken for the player of now:
		-- what the queue has room for goes in as theirs, before the check below. A
		-- sign-in ends a declaration with what it admitted, so what was begun before
		-- the declaration keeps out and waits for the next answer.
		lifecycle.flush_resources(self, self.consent_state ~= "granted")
	end
	-- A Mode B identity CHANGE is REFUSED while event work snapshotted to
	-- another verified user remains undrained (queued, in flight, or on the
	-- durable spool) — the event-plane twin of set_anonymous_id's rotation
	-- guard below, and the same pending-work refusal family. Accepting the
	-- switch would drop the cached token that vouches for that work (the
	-- invalidation below), and the next flush would mint for the NEW user
	-- and ship the previous user's events under a Bearer that cannot vouch
	-- for those envelopes — a rejected batch, or worse a misattributed one.
	-- The host flushes first, then re-identifies. Anon-snapshotted work
	-- never blocks (the mint's bind_anon vouches for it regardless of the
	-- verified subject), so the common track-then-first-identify flow is
	-- untouched — and Mode A is untouched wholesale: with no per-session
	-- credential there is nothing a switch could strand.
	if identity_changed and self.config.token_provider
		and self:user_events_pending_for_other(user_id) then
		return false, "events_pending"
	end
	if identity_changed then
		feedback.clear(self)
		self:discard_promotion_retries()
		purchase.invalidate(self)
	end
	self.user_id = user_id
	lifecycle.origin_changed(self)
	if identity_changed and self.config.token_provider then
		-- A cached Mode B JWT vouches for the session it was minted in — the
		-- anonymous session, or a previously identified user. Reusing it for
		-- work unlocked by THIS identity change (most immediately the parked
		-- user_verified receipt dispatch below) would send the new actor
		-- under a credential that cannot vouch for it: the consent route
		-- rejects an actor/subject mismatch terminally, dropping the receipt
		-- — a retained withdrawal included. Drop the cached token so the next
		-- dispatch mints one bound to the just-identified session (mirroring
		-- the anon-rotation token drop below), and bump the epoch so a mint
		-- already in flight discards its stale result on arrival. The
		-- pending-events refusal above guarantees the drop runs only when no
		-- other user's event work is still undrained, so it can never strand
		-- a previous user's envelopes under the next session's mint; the
		-- epoch fence keeps its own job — stale-mint protection — either way.
		self.token = nil
		self.token_expires_at_ms = nil
		self.token_epoch = self.token_epoch + 1
	end
	non_objection_recording.poll(self)
	if identity_changed and self.consent_deferral_armed_key then
		-- Consent-plane deferral hygiene for the actor switch: the open
		-- Retry-After/backoff window was armed by ONE dispatch head. If THIS
		-- identity change just parked that receipt, the window has outlived
		-- its owner — left in place it would hold the NEXT dispatchable head
		-- (possibly a fresh denial enqueued moments from now) for up to the
		-- 24h clamp while the arming receipt itself cannot retry at all.
		-- Reset the deferral and its attempt count so the new head paces
		-- itself from its own failures. A window whose arming receipt is
		-- still dispatchable is deliberately untouched: plain same-actor
		-- retries keep honoring it (the plane-wide pacing is the design).
		for i = 1, #self.consent_outbox do
			local receipt = self.consent_outbox[i]
			if receipt.idempotency_key == self.consent_deferral_armed_key then
				if self:receipt_parked(receipt) then
					self.consent_retry_after_ms = nil
					self.consent_backoff_attempt = 0
					self.consent_deferral_armed_key = nil
				end
				break
			end
		end
	end
	-- A newly presentable verified identity is a consent dispatch point: a
	-- user_verified receipt parked for exactly this actor (receipt_parked)
	-- becomes dispatchable the moment a Mode B session can vouch for it, so
	-- attempt delivery immediately instead of waiting for the next cadence.
	-- Cheap when nothing is parked for this actor: an empty or fully
	-- undispatchable outbox returns before any credential work.
	self:try_send_consent_outbox()
	return true
end

function Client:set_anonymous_id(anonymous_id)
	if not valid_identity(anonymous_id) or not header_identity.valid(anonymous_id) then
		return false, "invalid_anonymous_id"
	end
	if self.consent_unreadable_imposed and anonymous_id ~= self.anonymous_id then
		-- REFUSE a real ROTATION while the trail cannot be read. Re-asserting
		-- the id already in force moves no actor and can launder nothing, and
		-- hosts that routinely re-sync their stored id must not read a safe
		-- no-op as a failure. The unreadable evidence may
		-- hold a denial for the CURRENT anon; rotating carries the restored
		-- grant onto a new anon, and when the evidence heals next launch that
		-- denial is foreign to the new actor -- the marker reads as another
		-- actor's and the receipt belt skips it on the anon mismatch. The
		-- grant would reopen analytics under B despite an unresolved refusal
		-- by A. Refusing costs the host a retry; the alternative launders a
		-- denial through an identity change.
		return false, "consent_evidence_unreadable"
	end
	-- Mode B: the host's token_provider mints `bind_anon` from the
	-- anonymous_id returned by get_anonymous_id() at flush time, while events
	-- already queued (or in flight) carry the previous anon snapshot taken at
	-- track() time. Rotating the anon while a batch is pending would bind the
	-- token to the new anon but ship a payload carrying the old one, and the
	-- server rejects the whole batch. Require the host to flush first so the
	-- queued/in-flight anon and the next minted bind_anon stay aligned.
	-- Block rotation while any work bound to the OLD anon is pending, or a later
	-- mint/send would pair the new anon with old-anon data and be rejected:
	--   * queued / in-flight events carry the old anon snapshot;
	--   * token_request_in_flight: an async mint (e.g. a set_consent receipt) is
	--     running with the old anon and its callback would cache a stale-bind_anon
	--     JWT after we rotate;
	--   * retained ANON-KEYED consent receipts (the durable outbox — including
	--     receipts reloaded from a previous launch) carry the old anon
	--     actor_identifier and survive even after the token request settles
	--     (e.g. a token_provider error leaves them queued); their retry would
	--     mint for the new anon but send the old actor. A user_verified-keyed
	--     receipt never blocks rotation: it keys to the verified user and
	--     dispatches only under a JWT vouching for that user, so the anon id
	--     never enters its dispatch — and a PARKED one can outlive its
	--     actor's session indefinitely, so blocking on it would wedge
	--     rotation for as long as that user stays signed out
	--     (consent_outbox_anon_pending; an owed durable rewrite still
	--     blocks).
	--   * spooled envelopes loaded from a previous launch carry their historic
	--     anonymous_id snapshot; re-sending them under a token minted for the
	--     NEW anon would be rejected the same way, so rotation waits until the
	--     spool has drained.
	--   * OWED experiment-exposure snapshots are pending old-anon work that
	--     sits OUTSIDE the queue: their arm-time anonymous_id enters the
	--     envelope only when the sweep finally enqueues them, so a flushed
	--     queue does not mean the old anon is drained — rotating first would
	--     send the old-anon fact under a token minted for the new anon and
	--     the bind_anon check would reject the whole batch.
	--   * OWED summary snapshots are the same shape one step further along:
	--     a full queue refused an already-BUILT perf/network summary, and
	--     the built envelope carries the old anon verbatim (it re-enqueues
	--     verbatim once the queue frees — never re-stamped), so rotating
	--     first would ship an old-anon summary under a token minted for the
	--     new anon — the same whole-batch bind_anon rejection as the spool
	--     case.
	--   * gameplay starts and sums that wait for room keep the old anon too. The
	--     flush here puts in what fits, and a queue that takes no more is not
	--     empty, so the queue check covers them.
	-- The host retries the rotation once the pending work clears.
	if anonymous_id ~= self.anonymous_id then
		lifecycle.flush_resources(self, self.consent_state ~= "granted") -- as in identify
	end
	local rotating = self.config.token_provider and anonymous_id ~= self.anonymous_id
	if rotating and (queue.size(self.queue) > 0 or self.in_flight_batch ~= nil
		or self.token_request_in_flight or self:consent_outbox_anon_pending()
		or self:spool_pending()
		or #self.owed_summaries > 0
		or (self.experiments and self.experiments:has_owed_exposures())) then
		return false, "events_pending"
	end
	if anonymous_id ~= self.anonymous_id then
		-- A replacement actor does not inherit this actor's exclusion or
		-- the denied state from which a restart would reconstruct it.
		if self.consent_state == "denied_forced_minor" then
			self.consent_state = "unknown"
			self.consent_decided_at = nil
			self.consent_decision_seq = 0
		end
		-- PROVENANCE BELONGS TO THE SUBJECT WHO MADE THE DECISION, and this is
		-- the SECOND place the actor changes. The boot path already refuses to
		-- adopt a previous actor's provenance under a configured override; this
		-- runtime rotation bypassed that gate entirely and `persist_identity`
		-- would have serialised A's cached pair under B's identity, saying that
		-- B superseded evidence it never had. The repository treats a
		-- post-rotation id as a different person (`docs/crash.md:369-373`), so
		-- carrying consent history across it is a misattribution, not a
		-- convenience.
		--
		-- CLEARED rather than gated: unlike the boot path there is nothing to
		-- read back for the new actor, and a record for B carrying no
		-- provenance is honest -- B has superseded nothing.
		self.consent_superseded_unreadable_at = nil
		self.consent_superseded_unreadable_by = nil
		self.consent_superseded_unreadable_seq = 0
	end
	if self.anonymous_id ~= anonymous_id then
		play.stop(self)
		feedback.clear(self)
		self:discard_promotion_retries()
		purchase.invalidate(self)
	end
	self.anonymous_id = anonymous_id
	lifecycle.origin_changed(self)
	self:persist_identity()
	if rotating then
		-- A cached Mode B JWT was minted with bind_anon = the OLD anon. Even with
		-- the queue drained, can_publish() would reuse that still-valid token on
		-- the next flush, shipping the NEW anon under a Bearer bound to the old
		-- one (server rejects). Drop the cached token so the next publish mints a
		-- fresh one bound to the new anon.
		self.token = nil
		self.token_expires_at_ms = nil
	end
	non_objection_recording.poll(self)
	return true
end

-- Expose the persisted anonymous ID so the host can hand it to its own backend
-- at JWT-mint time (the backend signs `bind_anon` = this value). The SDK
-- guarantees CONSISTENCY — it always sends, on the wire, the same anonymous_id
-- it returns here — but it does not itself verify the bind.
function Client:get_anonymous_id()
	return self.anonymous_id
end

Client.set_play_attribution_consent = play.begin
Client.get_purchase_reference = purchase.get
Client.submit_feedback = feedback.submit
Client.fetch_purchase_reference = purchase.fetch

function Client:record_non_objection(record, callback)
	return non_objection_recording.record(self, record, callback)
end

function Client:analytics_admitted()
	return self.consent_state == "granted" or non_objection_recording.admitted(self)
end

-- The end of a non-objection declaration deletes what was taken under it, in
-- memory and on disk, without writing a consent decision. Without a grant the
-- saved queue holds nothing else.
function Client:discard_non_objection_events(keep_saved)
	self.delivery_epoch = self.delivery_epoch + 1
	local cleared = queue.size(self.queue)
	queue.drain(self.queue, cleared)
	if self.in_flight_batch and not self.publish_in_flight then
		cleared = cleared + #self.in_flight_batch
		self.in_flight_batch = nil
	end
	for i = 1, #self.spool_batches do cleared = cleared + #self.spool_batches[i] end
	self.spool_batches = {}
	if not keep_saved and #self.spool_record > 0 then
		self.non_objection_backlog = nil
		self.spool_record, self.spool_state, self.spool_index, self.spool_settled = {}, nil, {}, {}
		self.spool_rewrite_pending, self.spool_retry_after_ms = false, nil
		self.spool_purge_pending = true
		if not self:retry_spool_purge() then
			self.stats.spool_persist_failed = self.stats.spool_persist_failed + 1
		end
	end
	self.stats.dropped = self.stats.dropped + cleared + #self.owed_summaries
	self.owed_summaries = {}
	self.publish_retry_after_ms, self.publish_server_retry_after_ms = nil, nil
	self.publish_backoff_attempt = 0
	self.paused = nil
	self:close_session()
	self:reset_samplers()
end

-- What an earlier launch saved for a player who did not object goes ahead of the
-- fresh events once this launch may send it. Anything else it saved is deleted.
function Client:release_saved_events()
	local saved = self.non_objection_backlog
	if not saved or not self:analytics_admitted() then return end
	self.non_objection_backlog = nil
	local kept = {}
	for _, event in ipairs(saved) do
		if non_objection_recording.releases(self, analytics_retry.mark(event)) then
			kept[#kept + 1] = event
		else
			self.spool_settled[event.event_id] = true
		end
	end
	if #kept < #saved then
		-- Only the ended events leave the record: it may hold newer ones by now.
		self.stats.dropped = self.stats.dropped + #saved - #kept
		self:write_spool_record(self.spool_record)
	end
	self:resend_spooled(kept)
end

function Client:resend_spooled(events)
	local chunk = nil
	for i = 1, #events do
		self.spool_index[events[i].event_id] = true
		if not chunk or #chunk >= self.config.batch_size then
			chunk = {}
			self.spool_batches[#self.spool_batches + 1] = chunk
		end
		chunk[#chunk + 1] = events[i]
	end
	if #events > 0 and self.publish_retry_after_ms == nil then
		-- Undelivered work with NO persisted deadline is due NOW, not
		-- at the first flush tick. Only a SERVER-sent Retry-After is
		-- persisted, so the common restart — a transport failure, our
		-- own backoff, an app killed mid-outage — reloads with no
		-- deadline at all, and the resend then waited out the whole
		-- cadence: fifteen seconds by default, on recovery work that
		-- is ready. One tick, like the other nudges; a failure on that
		-- attempt arms a real window.
		self.flush_elapsed_seconds = self.config.flush_interval_seconds
	end
end

function Client:get_consent_state()
	return self.consent_state
end

-- Expose the CURRENT session id so the host can correlate other telemetry (a
-- crash report, a support ticket) with the analytics session it happened in.
-- Returns nil when no session is open — a `backend`-source client never opens
-- one, a client opens its first session lazily, and a session that has ENDED is
-- no longer current — so callers must tolerate nil rather than assume a string.
--
-- Gating on session_active is load-bearing, not defensive: session_end clears the
-- flag but deliberately retains self.session_id, so returning the raw field would
-- keep handing out a CLOSED session's id. Wired into crash config, that would
-- attribute a crash between session_end and the next session_start to a session
-- that was already over.
-- The ONLY writer of the session mirrors (session_id, session_sequence,
-- session_active, perf, network). They are read throughout the client and by
-- hosts' tests; the session values are the state.
function Client:mirror_session()
	local current = self.session or self.ended_session
	self.session_active = self.session ~= nil
	self.session_id = current and current.id or nil
	self.session_sequence = self:sequence_stream().sequence
	local samplers = self.session or self.sessionless
	self.perf, self.network = samplers.perf, samplers.network
end

-- The value whose sequence the next event continues: the open session, else
-- the last ended one (an event that carries its own session keeps the
-- enqueue stream's number, a documented residual), else the sessionless one.
function Client:sequence_stream()
	return self.session or self.ended_session or self.sessionless
end

-- Whether a runtime sample has somewhere to go. Only BETWEEN AN END AND THE
-- NEXT START does it not: a sample there belongs to no session and is dropped,
-- never summed under the ended one. Before the first session it waits in the
-- sessionless samplers, which the first session adopts; a backend source has
-- no sessions and keeps its samples sessionless.
function Client:sampling_open()
	if self:session_deadline() then
		-- Past the session's deadline: a sample now belongs to no
		-- session, and its summary must not cover time after its own end.
		return false
	end
	return self.session ~= nil or self.ended_session == nil or self.config.source == "backend"
end

-- The FIRST session adopts what was sampled before it, as it adopts owed
-- pre-session exposure snapshots; later sessions start empty. The sessionless
-- samplers are replaced only once the session is committed.
function Client:adopt_sessionless_samplers(fresh)
	fresh.perf, fresh.network = self.sessionless.perf, self.sessionless.network
end

function Client:renew_sessionless_samplers()
	self.sessionless.perf = sampling.new_perf()
	self.sessionless.network = sampling.new_network()
end

-- Drop samples from every retained owner. A consent teardown archives the
-- closing session without finalizing it, so its samples can still be present.
function Client:reset_samplers()
	if self.session then
		self.session.perf = sampling.new_perf()
		self.session.network = sampling.new_network()
	end
	if self.ended_session then
		self.ended_session.perf = sampling.new_perf()
		self.ended_session.network = sampling.new_network()
	end
	self.sessionless.perf = sampling.new_perf()
	self.sessionless.network = sampling.new_network()
	self:mirror_session()
end

function Client:get_session_id()
	if not self.session_active then
		return nil
	end

	return self.session_id
end

-- ── remote config ─────────────────────────────────────────────────────────────
--
-- Thin delegates over the remote-config client (shardpilot/remote_config.lua),
-- present only when `remote_config_enabled` is true. The fetch is always an
-- explicit game-triggered call — the SDK never fetches configuration on its
-- own. Every consent state can fetch, but only granted consent permits the
-- anonymous ID in its header. Other states omit identity and attributes.
-- The typed getters never fail: without configuration (or without remote
-- config at all) they serve the caller's default.

function Client:fetch_remote_config(callback)
	-- The callback is game code; never let it break the SDK.
	if not self.initialized then
		-- Like every other network-producing call on a torn-down client: no
		-- request is dispatched, nothing is written, game code is not called
		-- back later. The read-only getters below stay usable, like
		-- snapshot().
		if type(callback) == "function" then
			pcall(callback, { ok = false, from_cache = false, error = "shutdown" })
		end
		return false, "shutdown"
	end
	if not self.remote_config then
		if type(callback) == "function" then
			pcall(callback, {
				ok = false,
				from_cache = false,
				error = "remote_config_not_configured",
			})
		end
		return false, "remote_config_not_configured"
	end
	return self.remote_config:fetch(callback)
end

function Client:remote_config_value(key)
	if not self.remote_config then
		return nil
	end
	return self.remote_config:get_value(key)
end

function Client:remote_config_string(key, default)
	if not self.remote_config then
		return default
	end
	return self.remote_config:get_string(key, default)
end

function Client:remote_config_number(key, default)
	if not self.remote_config then
		return default
	end
	return self.remote_config:get_number(key, default)
end

function Client:remote_config_boolean(key, default)
	if not self.remote_config then
		return default
	end
	return self.remote_config:get_boolean(key, default)
end

function Client:remote_config_values()
	if not self.remote_config then
		return nil
	end
	return self.remote_config:get_values()
end

-- Replace the targeting attribute set enabled fetches send
-- (`nil`/empty clears). Inert without `remote_config_attributes_enabled`,
-- and even then attributes ride only while consent is granted — an unknown
-- or denied state fetches attribute-less. See shardpilot/remote_config.lua.
function Client:set_remote_config_attributes(attributes)
	if not self.remote_config then
		return false, "remote_config_not_configured"
	end
	self.remote_config:set_attributes(attributes)
	return true
end

function Client:remote_config_version()
	if not self.remote_config then
		return nil
	end
	return self.remote_config:get_version()
end

-- ── experiments ───────────────────────────────────────────────────────────────
--
-- Thin delegates over the experiment-assignment consumer
-- (shardpilot/experiments.lua), present only when `experiments_enabled` is
-- configured true. Unlike the remote-config fetch, the assignment plane IS
-- consent-gated (granted-only, forced-minor fully off — see the module
-- header); the getters serve nil rather than failing, so game code can ship
-- one code path with the control experience as its default.

function Client:fetch_experiment_assignment(experiment_key, attributes, callback)
	-- `attributes` is optional: (key, callback) is accepted too.
	if type(attributes) == "function" and callback == nil then
		callback = attributes
		attributes = nil
	end
	-- The callback is game code; never let it break the SDK.
	if not self.initialized or self.closing then
		-- No request is dispatched on a torn-down or closing client, nothing
		-- is written, game code is not called back later.
		if type(callback) == "function" then
			pcall(callback, { ok = false, from_cache = false, error = "shutdown" })
		end
		return false, "shutdown"
	end
	if not self.experiments then
		if type(callback) == "function" then
			pcall(callback, {
				ok = false,
				from_cache = false,
				error = "experiments_not_configured",
			})
		end
		return false, "experiments_not_configured"
	end
	return self.experiments:fetch(experiment_key, attributes, callback)
end

function Client:fetch_experiment_assignment_with_age_band(experiment_key, band, attributes, callback)
	if type(attributes) == "function" and callback == nil then
		callback, attributes = attributes, nil
	end
	if not self.initialized or self.closing or not self.experiments then
		return self:fetch_experiment_assignment(experiment_key, attributes, callback)
	end
	local declared, err = experiments_mod.attributes_with_age_band(band, attributes)
	if not declared then
		if type(callback) == "function" then
			pcall(callback, { ok = false, from_cache = false, error = err })
		end
		return false, err
	end
	return self:fetch_experiment_assignment(experiment_key, declared, callback)
end

function Client:experiment_variant(experiment_key)
	if not self.experiments then
		return nil
	end
	return self.experiments:variant(experiment_key)
end

function Client:experiment_payload(experiment_key)
	if not self.experiments then
		return nil
	end
	return self.experiments:payload(experiment_key)
end

function Client:apply_experiment_variant(experiment_key)
	if not self.initialized or self.closing then return nil, "shutdown" end
	if not self.experiments then return nil, "experiments_not_configured" end
	return self.experiments:apply_variant(experiment_key)
end

function Client:track_exposure(experiment_key)
	if not self.initialized or self.closing then
		return false, "shutdown"
	end
	if not self.experiments then
		return false, "experiments_not_configured"
	end
	return self.experiments:track_exposure(experiment_key)
end

function Client:track_outcome(experiment_key, outcome_key, outcome_value)
	if not self.initialized or self.closing then
		return false, "shutdown"
	end
	if not self.experiments then
		return false, "experiments_not_configured"
	end
	return self.experiments:track_outcome(experiment_key, outcome_key, outcome_value)
end

function Client:set_consent(decision, notice)
	if not self.initialized then
		return false, "shutdown"
	end
	-- Accepted decisions: the two booleans (true = granted, false = denied)
	-- plus the one string state "denied_forced_minor" — an age-gate-forced
	-- denial that is analytics-wise IDENTICAL to denied (drop + purge + zero
	-- analytics egress). Its exclusion also survives an ordinary denial,
	-- which cannot make a later grant eligible. The receipt distinguishes a
	-- band-forced decision from a chosen one. Feature-detect with sdk.supports("consent_state_denied_forced_minor").
	local next_state
	if decision == true then
		next_state = "granted"
	elseif decision == false then
		next_state = "denied"
	elseif decision == "denied_forced_minor" then
		next_state = "denied_forced_minor"
	else
		return false, "invalid_consent"
	end
	local granted = next_state == "granted"
	if not granted then play.revoke(self) end
	if not granted and self.flush_drains[1] then
		-- A revocation removes held events: a bounded flush whose deadline
		-- already passed answers first, as of now, so the purge cannot make
		-- it a success.
		self:settle_flush_drains()
	end
	if self.consent_state == "denied_forced_minor" then
		if granted then return false, "consent_forced_minor" end
		-- The forced denial already stands. A new reasonless receipt would
		-- erase its server provenance, so an ordinary denial is a no-op.
		if decision == false then return true end
	end
	local captured_notice, notice_warning = consent_notice.snapshot(notice)
	if notice_warning and granted then return false, notice_warning end
	local state_changed = self.consent_state ~= next_state
	-- Revocation cleanup completes before a new grant takes effect. The
	-- purge-owed flag is memory-only: if a grant were applied (and persisted)
	-- while the purge of an earlier revocation is still owed, a relaunch
	-- would see the granted decision and replay the pre-revocation record.
	-- Retry the purge here; while it keeps failing, the grant is NOT applied
	-- — the persisted decision stays denied, so every relaunch re-runs the
	-- purge at init and stays fail-closed until the stale record is gone.
	if granted and self.spool_purge_pending and not self:retry_spool_purge() then
		return false, "spool_purge_failed"
	end
	-- GRANT-APPEND FAILS CLOSED ON A DENIAL-FULL OUTBOX: when appending this
	-- grant's receipt would overflow the cap with no pre-existing pure grant
	-- for the denial-preferring eviction to take, the loop's only candidates
	-- are denial-carrying receipts — or the just-appended grant itself.
	-- Neither is acceptable: a recorded denial is the legal record and is
	-- never traded for a grant, and a grant receipt evicted before its
	-- DISPATCH would silently open the local pipeline with no grant row ever
	-- reaching the server (the grant-dispatch gate's release condition is
	-- dispatch — on a strict-consent workspace every later batch would be
	-- terminally suppressed). So the grant is REFUSED, extending the floor's
	-- fail-closed family (a grant is refused while a spool wipe is owed,
	-- above; it is equally refused while its receipt cannot be durably
	-- retained): the state does not flip, nothing is evicted, every denial
	-- stays, and the host retries once the outbox drains below the cap.
	-- Denial appends keep the shipped eviction semantics unchanged (oldest
	-- pure grant first; an all-denials overflow evicts the oldest denial —
	-- a fresh denial outranks a stale one).
	if granted and self:consent_outbox_denial_full() then
		return false, "consent_outbox_full"
	end
	if not granted then
		feedback.clear(self)
		self:discard_promotion_retries()
		self.delivery_epoch = self.delivery_epoch + 1
	end
	purchase.invalidate(self)
	if granted and self:analytics_admitted() then
		-- Gameplay starts and sums that wait were taken under the earlier answer:
		-- what the queue has room for goes in under it, BEFORE this one counts.
		lifecycle.flush_resources(self, true)
	end
	self.consent_state = next_state
	if state_changed and self.experiments then
		-- Every consent TRANSITION opens a new consent epoch: responses
		-- dispatched before it must not install their constructive half
		-- (destructive directives still land — the partition rule). A
		-- repeated same-state call is not a transition and fences nothing.
		self.experiments.consent_epoch = self.experiments.consent_epoch + 1
	end
	local purged = true
	if not granted then
		-- Denial ends attribution locally, without an end event. Discard the
		-- pause so a later grant cannot emit an end inside the denied interval.
		self.paused = nil
		self:close_session()
		local cleared = queue.size(self.queue)
		if cleared > 0 then
			queue.drain(self.queue, cleared)
		end
		if self.in_flight_batch and not self.publish_in_flight then
			cleared = cleared + #self.in_flight_batch
			self.in_flight_batch = nil
		end
		if #self.spool_batches > 0 then
			for i = 1, #self.spool_batches do
				cleared = cleared + #self.spool_batches[i]
			end
			self.spool_batches = {}
		end
		self.non_objection_backlog = nil
		storage.save_non_objection(self.config, nil)
		if cleared > 0 then
			self.stats.dropped = self.stats.dropped + cleared
		end
		-- Revoked consent also purges the durable spool: envelopes captured
		-- before the denial must not survive it on disk or be re-sent on a
		-- later launch. Cleared unconditionally (even with the spool disabled)
		-- so a record left by an earlier configuration cannot linger. If the
		-- durable purge fails, the spool goes fail-closed (no appends, loads,
		-- or resends) and the purge is retried at later dispatch points; the
		-- failure is surfaced to the caller below so it can also retry.
		self.spool_record = {}
		self.spool_state = nil
		self.spool_index = {}
		self.spool_settled = {}
		self.spool_rewrite_pending = false
		self.spool_retry_after_ms = nil
		if storage.clear_spool(self.config) then
			self.declaration_spool_pending = false
			self.spool_purge_pending = false
			self.spool_disk_deadline_ms = nil
			-- An emptied durable spool proves cleanliness exactly like a
			-- whole-file write does: nothing condemned can remain in a
			-- cleared record, so the condemnation debt settles with it and
			-- the fail-closed marker may retire once the record side is
			-- clean — instead of surviving the whole process on a stale
			-- flag.
			self.condemned_spool_pending = false
			-- Nor can a withdrawn copy remain: the age-withdrawal debt goes
			-- with the spool.
			self:purge_withdrawn_facts()
		else
			if not self.spool_purge_pending then
				self.stats.spool_persist_failed = self.stats.spool_persist_failed + 1
			end
			self.spool_purge_pending = true
			purged = false
		end
		-- Any 429/transport backoff deferral was set for the now-discarded batch,
		-- so it is stale. Clear it (and the backoff attempt count) or a later
		-- granted batch queued before the old deadline would be blocked until it
		-- expires — up to a 24h Retry-After — even though that batch is gone.
		self.publish_retry_after_ms = nil
		self.publish_server_retry_after_ms = nil
		self.publish_backoff_attempt = 0
		-- Sampled-but-not-yet-summarized runtime signals are in-memory
		-- analytics data too: drop them with the queue, or the first flush
		-- after a re-grant would summarize pre-denial activity. A summary
		-- already BUILT but still owed to a full queue is the same pre-denial
		-- data one step later — dropped with them, and COUNTED here: owed
		-- retention deliberately leaves the build-time queue_full refusal
		-- uncounted (the snapshot re-enqueues once room frees and is counted
		-- published when it delivers), so this wipe is the point where an
		-- owed summary becomes a real, terminal loss.
		self:reset_samplers()
		self.last_screen_name = nil
		if #self.owed_summaries > 0 then
			self.stats.dropped = self.stats.dropped + #self.owed_summaries
		end
		self.owed_summaries = {}
		if self.experiments then
			-- Withdraw both application stages and last-applied state.
			-- A later grant records nothing without an explicit application.
			self.experiments:on_analytics_purge()
		end
	end
	-- One decision, one (stamp, seq) pair: the identity record persists it
	-- (the boot belt's comparison base), the receipt below re-uses it, and
	-- a denied-state write-ahead marker carries it. The stamp is
	-- second-precision; the monotonic seq — minted strictly above the boot
	-- floor and every seq this session already minted — is what orders two
	-- decisions that share a second (Godot parity).
	-- It is also later than every decision before it, whatever the device clock
	-- says: the service and the next launch keep the later of two decisions, so
	-- with a clock that was set back the player's new answer would lose.
	self.consent_ms_floor = math.max(clock.unix_ms(), (self.consent_ms_floor or 0) + 1000)
	self.consent_decided_at = clock.iso_utc(self.consent_ms_floor)
	self.consent_decision_seq = math.max(self.consent_seq_floor or 0,
		self.consent_decision_seq or 0) + 1
	self.consent_seq_floor = self.consent_decision_seq
	if unreadable_trail_stands(self) then
		-- BOTH unreadable states, because this decision ends BOTH -- the two
		-- lines below clear them together, and gating the stamp on only the
		-- imposition lost provenance for the case the imposition never covers.
		-- The fail-closed imposition fires only on a restored GRANT; an outbox
		-- that fails to read under a restored `denied` or `unknown` sets
		-- `consent_outbox_unreadable` and nothing else. The trail is just as
		-- unreadable there, and this decision replaces it just as squarely: it
		-- clears the shared hold and appends a fresh receipt over it.
		--
		-- THE SUPERSESSION IS RECORDED, not just performed. Without this the
		-- successor record is indistinguishable from one written by a client
		-- that never met an unreadable trail, and the one moment a consent
		-- record most needs provenance -- the moment it replaced evidence
		-- nobody could read -- is the moment it carries none.
		--
		-- The WITNESS is a separate field from the timestamp because they are
		-- separate facts. "The subject decided just now" and "an older receipt
		-- was found to outrank the restored record" are both supersessions of
		-- an unreadable state and they carry different weight: only the first
		-- is an act performed NOW. Folded onto one channel, a reader auditing
		-- the record could not tell a fresh choice from an inference over old
		-- evidence -- which is the distinction the rule this implements is
		-- entirely made of.
		self.consent_superseded_unreadable_at = self.consent_decided_at
		self.consent_superseded_unreadable_by = "decision"
		-- THE SEQ IS NOT A THIRD FACT; it is how the ONE fact is ordered.
		-- `clock.iso_utc()` is second-precision, so two supersessions inside one
		-- second compare EQUAL and a strict `>` let a stale sibling save its
		-- older witness over the newer one -- and a backward clock adjustment
		-- did the same across seconds. The decision pair is what this codebase
		-- already orders consent by; provenance rides the same pair.
		self.consent_superseded_unreadable_seq = self.consent_decision_seq
	end
	-- An explicit decision ENDS any unreadable-evidence imposition: from here
	-- the in-memory state is the user's own choice and persists as itself.
	-- Without this the shadow would outlive its cause and every later identity
	-- write would resurrect the pre-imposition state over the decision just
	-- taken.
	self.consent_unreadable_imposed = false
	self.consent_outbox_unreadable = false
	self.consent_marker_unreadable = false
	-- AND THE SHARED TRAIL'S HOLD ENDS WITH IT. The client's own flag is no
	-- longer the whole fact: two clients for one scope share the resolution, so
	-- a hold cleared only here would leave the other one still withholding.
	storage.supersede_consent_outbox_hold(self.config)
	self.consent_restored_state = nil
	self.consent_restored_decided_at = nil
	self.consent_restored_decision_seq = 0
	local marker_durable = true
	if not granted then
		-- WRITE-AHEAD DENIAL MARKER — written BEFORE the identity write so a
		-- persist failure followed by a process exit cannot leave the stale
		-- pre-denial record as the only thing the next launch reads (it
		-- would restore "granted" against an explicit revocation). Init
		-- imposes a present marker over ANY restored record for its actor,
		-- retries the record write, and retires the marker only once the
		-- record durably holds the denial. A failed marker write is not
		-- surfaced on its own — the identity write below stays the primary
		-- durability and its failure keeps the consent_persist_failed
		-- contract — but shutdown() refuses to finalize while a denial has
		-- NO durable witness at all (record, marker, or retained receipt).
		-- THE MARKER CARRIES THE PROVENANCE TOO, because the failure it exists
		-- to survive is exactly the one that would lose it. Written BEFORE the
		-- identity save: if that save fails and the process exits, the next boot
		-- imposes this marker and consolidates the denial -- and without these
		-- two fields it would consolidate a decision that superseded an
		-- unreadable trail while recording no trace that it had. The retained
		-- receipt cannot reconstruct it either: the belt runs only against a
		-- restored GRANT. So the one path the marker is for is the one path the
		-- audit fact silently disappeared on.
		marker_durable = storage.save_consent_denial_marker(
			self.config, denial_marker_payload(self, next_state))
	end
	local persisted = self:persist_identity()
	if persisted then
		-- The identity record durably holds THIS decision, so the write-ahead
		-- marker has served its purpose — the denial's own marker, or a stale
		-- one a newer successfully-persisted decision just superseded
		-- (leaving that behind would impose an outdated denial over the fresh
		-- record at the next boot). Best-effort: an unretired same-state
		-- marker re-imposes idempotently and retires at the next
		-- consolidation point.
		storage.clear_consent_denial_marker(self.config)
	else
		self.stats.consent_persist_failed = self.stats.consent_persist_failed + 1
		self.stats.last_consent_error = "consent_persist_failed"
	end
	self.consent_denial_record_pending = (not granted) and not persisted
	self.consent_denial_marker_pending = (not granted) and not marker_durable
	local receipt_safe = self:send_consent_decision(captured_notice)
	if granted then
		self:release_saved_events()
		lifecycle.admitted(self)
	else
		self.last_screen_name = nil
		lifecycle.denied(self)
	end
	if not purged then
		-- The denial applied, but the durable spool purge
		-- failed: previously spooled envelopes are still on disk. Calling
		-- the same denial again retries it, and later dispatch points
		-- keep retrying on their own.
		return true, nil, "spool_purge_failed"
	end
	if not persisted then
		-- The decision is applied in memory and reported to the wire, but
		-- the durable write failed: success carries a durability warning.
		-- Repeating the same decision retries persistence.
		return true, nil, "consent_persist_failed"
	end
	if not receipt_safe then
		-- The decision applied and persisted, and its receipt is queued and
		-- delivering — but the receipt's durable append failed and delivery
		-- has not yet acknowledged it: until the retried write (or the
		-- delivery) lands, the receipt exists only in memory and a process
		-- death would lose it. Surfaced so the host knows the offline-commit
		-- durability guarantee is not yet in effect; the write itself is
		-- retried automatically at every dispatch point.
		return true, nil, "consent_outbox_persist_failed"
	end
	return true, nil, notice_warning
end

local function session_boundary_ms(session, candidate_ms)
	return math.max(session.last_event_ms or 0, candidate_ms)
end

-- Queue insertion has no callbacks. A replacement checks room for both events
-- before committing either, while ordinary enqueue keeps its single push.
local function commit_event(client, event, stream, now_ms)
	if not queue.push(client.queue, event) then return false end
	stream.sequence = event.session_sequence
	-- The normal frame pump owns dispatch, including the grant and retry
	-- gates. Arm it once after the first successful intake of this session.
	if stream.sequence == 1 and client.config.source == "client" then
		client.first_event_pending = true
	end
	if event.event_name == "app.backgrounded" then stream.background_reported = true end
	if now_ms then
		-- A backward clock change must not lower the session's high-water mark.
		stream.last_event_ms = math.max(stream.last_event_ms or 0, now_ms)
	end
	client.stats.enqueued = client.stats.enqueued + 1
	return true
end

function Client:session_start(props)
	-- A closing client has ended its session; it opens no other.
	if self.closing then
		return false, "shutdown"
	end
	local deadline = self:session_deadline()
	if deadline then
		local ended, end_err = self:run_boundary(deadline)
		if not ended then
			return false, end_err
		end
	end
	return self:start_session(props, nil)
end

-- The session that opens next. An event that is stored before that carries its
-- ID already (waiting_envelope).
function Client:next_session()
	return self.upcoming_session or new_session("session-" .. id.uuid())
end

-- `fact` is internal: the owed start after an end passes { retryable = true },
-- because a refused start remains owed to the next activity. Encoding or
-- queue refusals retain that obligation and do not count as a dropped event.
--
-- ⚠ THE NEW SESSION IS BUILT OFF TO THE SIDE and swapped in only once its
-- complete end/start boundary is ACCEPTED into the queue. The start is stamped
-- from the new value (its id, sequence 1); a refused replacement leaves
-- the open session, its samplers and its sequence exactly as they were --
-- nothing to roll back, because nothing was touched.
function Client:start_session(props, fact)
	local replaced = self.session
	if replaced then lifecycle.flush_session(self, replaced, 2) end
	local fresh = fact and fact.prepared_session or self:next_session()
	local first = replaced == nil and self.ended_session == nil
	if first then
		self:adopt_sessionless_samplers(fresh)
	end
	local start_fact = { session_table = fresh, retryable = fact ~= nil and fact.retryable or nil,
		retained_errors = fact and fact.retained_errors, terminal_errors = fact and fact.terminal_errors,
		stage = replaced ~= nil }
	local ok, err, staged_start = self:enqueue_event("app.session_started", props, nil, start_fact)
	if not ok then
		return false, err
	end
	if replaced then
		staged_start.now_ms = session_boundary_ms(replaced, staged_start.now_ms)
		staged_start.event.event_ts = clock.iso_utc(staged_start.now_ms)
		local ended, end_err, staged_end = self:enqueue_event("app.session_ended", { reason = "session_start" }, nil,
			{ session_table = replaced, event_ts = staged_start.event.event_ts, stage = true,
				retryable = start_fact.retryable, retained_errors = start_fact.retained_errors,
				terminal_errors = start_fact.terminal_errors })
		if not ended then return false, end_err end
		staged_end.now_ms = staged_start.now_ms
		if queue.size(self.queue) + 2 > self.queue.limit then
			return self:_record_refusal("queue_full", start_fact)
		end
		commit_event(self, staged_end.event, staged_end.stream, staged_end.now_ms)
		commit_event(self, staged_start.event, staged_start.stream, staged_start.now_ms)
	end
	if first then
		self:renew_sessionless_samplers()
	end
	self.promotions:start_session(self.ended_session)
	self.session = fresh
	self.ended_session = nil
	self:mirror_session()
	self:begin_session_clock(fresh)
	if replaced then
		-- A LIVE RENEWAL ENDS the session it replaces: its samples leave with
		-- it, under its own id, now that the renewal has been accepted.
		self:finalize_session(replaced)
	end
	if self.experiments then
		-- A new session accepts a new explicit application of each tuple.
		self.experiments:on_session_renewed()
	end
	return true
end

function Client:session_end(reason)
	if not self.initialized then
		return false, "shutdown"
	end
	if self.session == nil then
		-- An end never opens a session, including before the first activity.
		return true
	end
	local deadline = self:session_deadline()
	if deadline then
		return self:run_boundary(deadline)
	end
	if not self:analytics_admitted() then
		-- Without either admission basis, suppress the wire event but still
		-- complete the local session
		-- teardown (the same posture as shutdown) so session state never
		-- stays stuck active for a consent-blocked user.
		self:close_session()
		return true
	end
	if type(reason) ~= "string" or reason == "" then
		reason = "session_end"
	end
	lifecycle.flush_session(self, self.session, 1)
	local ok, err = self:enqueue_event("app.session_ended", { reason = reason })
	if not ok then
		return false, err
	end
	self:close_session()
	return true
end

-- ⚠ NOTHING OF AN ENDED SESSION CROSSES INTO THE NEXT ONE. The open session
-- becomes the ended one; its samples are finalized from ITS samplers under ITS
-- id (shutdown ends the session before its final flush, so they still
-- describe the ended session there); and the experiments plane attributes what
-- lived through it. The next session is a new value with empty samplers.
function Client:close_session(end_ts, end_ms)
	local closing = self.session
	if closing == nil then
		return
	end
	self.session = nil
	self.paused = nil
	self.ended_session = closing
	self:mirror_session()
	self:finalize_session(closing, end_ts, end_ms)
	if self.experiments then
		self.experiments:on_session_ended(closing.id)
	end
end

-- ⚠ A CLOSING SESSION TAKES ITS SAMPLES WITH IT, whatever else is owed. Its
-- perf and network summaries are built from its own samplers and stamped from
-- its own value; one the queue cannot take now is held as an owed snapshot
-- (the built event), and the samplers leave with the closed value. With
-- no analytics admission they are simply dropped with it. `end_ts` and `end_ms`,
-- when the session ended at an instant other than now (the session boundary),
-- stamp them at that instant and end the perf window there, so neither their
-- time nor their contents fall after their session's end.
function Client:finalize_session(closing, end_ts, end_ms)
	if not self:analytics_admitted() then
		return
	end
	self:drain_owed_summaries()
	local builds = {
		{ "perf_summary", sampling.perf_summary(closing.perf, end_ms) },
		{ "network_summary", sampling.network_summary(closing.network, self.config.transport) },
	}
	for _, build in ipairs(builds) do
		local name, summary = build[1], build[2]
		if summary then
			local ok, err, refused, stream = self:enqueue_event(name, summary, nil,
				{ retryable = true, retained_errors = queue_only_refusals, session_table = closing, event_ts = end_ts })
			if not ok and err == "queue_full" and refused then
				self:owe_summary(name, refused, stream)
			end
		end
	end
end

-- The host forwards its window events. A pause belongs to the session it
-- captured. Expiry closes that session; only a later host action opens one.
local DESKTOP_PLATFORMS = { windows = true, macos = true, linux = true }

local function window_signal(event, platform_name)
	local w = rawget(_G, "window")
	if event == nil or type(w) ~= "table" then
		return nil
	end
	if DESKTOP_PLATFORMS[platform_name] then
		-- Desktop: minimised is the background; a focus loss is alt-tab, and
		-- the game keeps running. The engine exports the iconify constant as
		-- WINDOW_EVENT_ICONFIED while its documentation spells
		-- WINDOW_EVENT_ICONIFIED; either is accepted, whichever is defined.
		if event == w.WINDOW_EVENT_ICONFIED or event == w.WINDOW_EVENT_ICONIFIED then
			return "background"
		end
		if event == w.WINDOW_EVENT_DEICONIFIED then
			return "foreground"
		end
		return nil
	end
	-- Mobile, web, and an undetected platform: focus is the only signal. The
	-- engine also sends a focus gain at startup; with no pause recorded it is
	-- nothing.
	if event == w.WINDOW_EVENT_FOCUS_LOST then
		return "background"
	end
	if event == w.WINDOW_EVENT_FOCUS_GAINED then
		return "foreground"
	end
	return nil
end

-- Returns persist()'s result on a background signal, true otherwise, and
-- (false, err) when a due boundary's end was refused (the pause is kept and
-- retried at the next resume or host activity).
function Client:on_window_event(event)
	if not self.initialized then
		return false, "shutdown"
	end
	local signal = window_signal(event, self.config.platform)
	if signal == "background" then
		local entering = not self.backgrounded
		if entering then
			lifecycle.pause(self, clock.unix_ms())
		end
		self.backgrounded = true
		self.promotions:pause()
		local session = self.session
		if session and (not self.paused or self.paused.session ~= session) then
			local now = clock.unix_ms()
			self.paused = { session = session, wall_ms = now, frames = self.frame_seconds }
			local elapsed = math.max(0, now - session.active_since_ms,
				(self.frame_seconds - session.active_since_frames) * 1000)
			session.active_ms = session.active_ms + elapsed
			-- Passive telemetry cannot renew an idle session or open a new one.
			if entering and not self.closing and self.config.source == "client"
				and not session.background_reported and self:analytics_admitted() and not self:session_deadline(now) then
				self:enqueue_event("app.backgrounded", { active_seconds = math.floor(session.active_ms / 1000) })
			end
		end
		local saved, err = self:persist()
		if entering and self.initialized and not self.closing and self:has_pending_publish_work() then
			-- Persistence remains the return value, independent of HTTP. The
			-- automatic path keeps the receipt order and retry deadlines.
			self:flush({ include_summaries = false, automatic = true })
		end
		return saved, err
	end
	if signal == "foreground" then
		local now = self.backgrounded and clock.unix_ms() or nil
		if self.backgrounded then
			lifecycle.resume(self, now)
		end
		if self.backgrounded and self.session then
			self.session.active_since_ms = now
			self.session.active_since_frames = self.frame_seconds
			self.session.background_reported = false
		end
		self.backgrounded = false
		local deadline = self:session_deadline()
		local ok, err = true, nil
		if deadline then ok, err = self:run_boundary(deadline) else self.paused = nil end
		self.promotions:resume(ok)
		return ok, err
	end
	return true
end

function Client:begin_session_clock(session)
	self.upcoming_session = nil
	local now = clock.unix_ms()
	session.active_since_ms, session.active_since_frames, session.active_ms = now, self.frame_seconds, 0
	self:record_activity(now)
	self.paused = self.backgrounded and { session = session, wall_ms = now, frames = self.frame_seconds } or nil
	lifecycle.session_opened(self, session)
end

function Client:record_activity(now)
	self.wall_high_water_ms = math.max(self.wall_high_water_ms or now, now)
	self.session.activity_ms, self.session.activity_frames = self.wall_high_water_ms, self.frame_seconds
end

-- Player input can renew an open session even when there is no event to
-- publish. A late input cannot bring an expired session back.
function Client:mark_activity()
	if self.closing or not self.initialized then return false, "shutdown" end
	local now = clock.unix_ms()
	if not self.session or self:session_deadline(now) then return false, "session_inactive" end
	self:record_activity(now)
	return true
end

local function expired_deadline(now, frames, anchor_ms, anchor_frames, timeout_seconds)
	local timeout_ms = timeout_seconds * 1000
	if math.max(now - anchor_ms, (frames - anchor_frames) * 1000) >= timeout_ms then
		return anchor_ms + timeout_ms
	end
end

function Client:session_deadline(now)
	local session = self.session
	if not session then return nil end
	now = now or clock.unix_ms()
	-- Remember the wall value without renewing the activity deadline.
	self.wall_high_water_ms = math.max(self.wall_high_water_ms or now, now)
	local frames = self.frame_seconds
	local idle = expired_deadline(now, frames, session.activity_ms, session.activity_frames,
		self.config.foreground_idle_timeout_seconds)
	local paused = self.paused
	if paused and paused.session == session then
		local background = expired_deadline(now, frames, paused.wall_ms, paused.frames,
			self.config.session_timeout_seconds)
		if background then return idle and math.min(idle, background) or background end
	end
	return idle
end

-- A refusal keeps the clocks and the session intact for the next attempt.
function Client:run_boundary(deadline)
	if not self:analytics_admitted() then
		self:close_session()
		return true
	end
	local closing = self.session
	lifecycle.flush_session(self, closing, 1)
	local stamp_ms = session_boundary_ms(closing, math.min(deadline, clock.unix_ms()))
	local end_ts = clock.iso_utc(stamp_ms)
	local ok, err = self:enqueue_event("app.session_ended", { reason = "idle_timeout" }, nil,
		{ session_table = closing, event_ts = end_ts, retryable = true })
	if not ok then return false, err end
	self:close_session(end_ts, stamp_ms)
	return true
end

local function trim_non_empty_ascii(value)
	if type(value) ~= "string" then
		return nil
	end
	local trimmed = value:match("^[ \t\n\v\f\r]*(.-)[ \t\n\v\f\r]*$")
	if trimmed == "" then
		return nil
	end
	return trimmed
end

local function copy_user_props(props)
	if props == nil then
		return {}
	end
	if type(props) ~= "table" then
		return nil, "invalid_props"
	end
	local out = {}
	for key, value in pairs(props) do
		if type(key) == "string" and key:sub(1, 3) == "sp_" then
			return nil, "reserved_prop_prefix"
		end
		out[key] = value
	end
	return out
end

function Client:screen_view(screen_name, props)
	if not self.initialized or self.closing then
		return self:_record_refusal("shutdown")
	end
	if not self:_require_client_source() then
		return self:_record_refusal("source_not_client")
	end
	local clean_name = trim_non_empty_ascii(screen_name)
	if not clean_name then
		return self:_record_refusal("invalid_screen_name")
	end
	local out, props_err = copy_user_props(props)
	if not out then
		return self:_record_refusal(props_err)
	end
	out.screen_name = clean_name
	out.previous_screen_name = self.last_screen_name
	local ok, err = self:track("app.screen_view", out)
	if not ok then
		if err == "consent_unknown" then
			return false, "consent_pending"
		end
		return false, err
	end
	self.last_screen_name = clean_name
	return true
end

function Client:feature_used(key, props)
	if not self.initialized or self.closing then
		return self:_record_refusal("shutdown")
	end
	if not self:_require_client_source() then
		return self:_record_refusal("source_not_client")
	end
	local clean_key = trim_non_empty_ascii(key)
	if not clean_key then
		return self:_record_refusal("invalid_feature_key")
	end
	local out, props_err = copy_user_props(props)
	if not out then
		return self:_record_refusal(props_err)
	end
	out.feature_key = clean_key
	local ok, err = self:track("app.feature_used", out)
	if not ok and err == "consent_unknown" then
		return false, "consent_pending"
	end
	return ok, err
end

-- Host props as they are at this moment, for an event that may go out later.
function Client:_snapshot_props(props)
	return copy_table(props, "invalid_props")
end

function Client:start_tutorial(tutorial_id, options)
	return tutorial.start(self, tutorial_id, options)
end

-- The progression schemas' bounds: attempt is a count from 1 that fits 16
-- bits; duration_ms and score are unsigned 32-bit integers.
local MAX_LEVEL_ATTEMPT = 65535
local MAX_LEVEL_UNSIGNED_32 = 4294967295

-- Integral, not "spelled as an integer": Lua 5.1 has ONE number type and no
-- lexical memory, so 2.0 and 2 are the same value by the time any validator
-- sees them and json.decode("2.0") is indistinguishable from json.decode("2").
-- The check is therefore mathematical -- 2.5 is refused, 2.0 is the integer 2
-- -- and the docs say exactly that rather than promising a rejection this
-- language cannot deliver.
local function is_integer(value)
	-- Finite, too: math.floor(math.huge) == math.huge, so an infinity passes
	-- an integrality test and json.encode then fails on it, dropping the
	-- WHOLE batch with terminal json_encode_failed — unrelated events
	-- included. NaN fails value == value.
	return type(value) == "number"
		and value == math.floor(value)
		and value == value
		and value > -math.huge
		and value < math.huge
end

-- Validates what every progression event requires and shapes the props: the
-- caller's extras first (a shallow copy, screen_view's shape -- the caller's
-- own table is never mutated), the canonical keys after them, so a typed
-- field cannot be contradicted through the map.
local function build_level_props(level_id, attempt, props)
	if type(level_id) ~= "string" or level_id == "" then
		return nil, "level_id_required"
	end
	if not is_integer(attempt) or attempt < 1 or attempt > MAX_LEVEL_ATTEMPT then
		return nil, "invalid_attempt"
	end
	local out = {}
	if type(props) == "table" then
		for key, value in pairs(props) do
			out[key] = value
		end
	end
	out.level_id = level_id
	out.attempt = attempt
	return out
end

local function valid_unsigned_32(value)
	return is_integer(value) and value >= 0 and value <= MAX_LEVEL_UNSIGNED_32
end

-- Producers declare when a refused event remains owed. Lifecycle/capture
-- retain every refusal; consumers with a retirement rule declare its errors.
-- Enqueue validation, admission and capacity refusals share this recorder.
function Client:_record_refusal(code, fact)
	local retained = fact and fact.retryable
		and (not fact.retained_errors or fact.retained_errors[code])
		and not (fact.terminal_errors and fact.terminal_errors[code])
	if not retained then self.stats.dropped = self.stats.dropped + 1 end
	self.stats.last_error = code
	return false, code
end

-- The progression schemas pin source to the constant "client" and the
-- envelope carries the CONFIGURED source, so a dedicated server's events
-- could never satisfy the schema: they would be rejected per event inside an
-- accepted batch and the fact lost. The verbs refuse instead, as the Go SDK's
-- backend-lane verbs refuse a non-backend source.
function Client:_require_client_source()
	if self.config and self.config.source and self.config.source ~= "client" then
		return false
	end
	return true
end

-- Typed progression verb: the canonical level_start. level_id is a non-empty
-- string and attempt an integer in 1..65535; extras in props ride along with
-- the canonical keys winning. Delivery is track's -- the consent gate and its
-- codes, the lazy session, the queue and the spool are unchanged.
function Client:track_level_start(level_id, attempt, props)
	if not self:_require_client_source() then
		return self:_record_refusal("source_not_client")
	end
	local out, err = build_level_props(level_id, attempt, props)
	if not out then
		return self:_record_refusal(err)
	end
	return self:track("level_start", out)
end

-- Typed progression verb: the canonical level_complete. duration_ms is an
-- integer in 0..4294967295 and score the same or nil; an absent score omits
-- the key -- and erases an extra spelling it, so nothing rides under a key
-- the schema types as an integer.
function Client:track_level_complete(level_id, attempt, duration_ms, score, props)
	if not self:_require_client_source() then
		return self:_record_refusal("source_not_client")
	end
	-- score and props are INDEPENDENTLY optional, as the signature in the
	-- README and the integration skill says, and Lua has no way to skip a
	-- positional argument. A table in the score slot with no props argument
	-- is therefore the props table: shift it, rather than refusing a call
	-- written exactly as documented. score is always a number, so
	-- the two can never be confused.
	if props == nil and type(score) == "table" then
		props = score
		score = nil
	end
	local out, err = build_level_props(level_id, attempt, props)
	if not out then
		return self:_record_refusal(err)
	end
	if not valid_unsigned_32(duration_ms) then
		return self:_record_refusal("invalid_duration")
	end
	if score ~= nil and not valid_unsigned_32(score) then
		return self:_record_refusal("invalid_score")
	end
	out.duration_ms = duration_ms
	out.score = score
	return self:track("level_complete", out)
end

-- Typed progression verb: the canonical level_fail. fail_reason is an
-- optional string; nil or an empty one omits the key and erases an extra
-- spelling it.
function Client:track_level_fail(level_id, attempt, duration_ms, fail_reason, props)
	if not self:_require_client_source() then
		return self:_record_refusal("source_not_client")
	end
	-- As in track_level_complete: fail_reason is always a string, so a table
	-- in its slot with no props argument is the props table.
	if props == nil and type(fail_reason) == "table" then
		props = fail_reason
		fail_reason = nil
	end
	local out, err = build_level_props(level_id, attempt, props)
	if not out then
		return self:_record_refusal(err)
	end
	if not valid_unsigned_32(duration_ms) then
		return self:_record_refusal("invalid_duration")
	end
	if fail_reason ~= nil and type(fail_reason) ~= "string" then
		return self:_record_refusal("invalid_fail_reason")
	end
	out.duration_ms = duration_ms
	if fail_reason == nil or fail_reason == "" then
		out.fail_reason = nil
	else
		out.fail_reason = fail_reason
	end
	return self:track("level_fail", out)
end

-- analytics.ad_impression_revenue.v1's bounds. That schema sets
-- additionalProperties to FALSE, so this verb takes no props table at all:
-- any undeclared key makes the ingest reject the event.
local MAX_IMPRESSION_ID = 256
local MAX_NETWORK = 128
local CURRENCY_LENGTH = 3
local MAX_REVENUE_PRECISION = 64
local MAX_AD_UNIT = 256
local MAX_AD_FORMAT = 64
local MAX_PLACEMENT = 256

-- JSON Schema's maxLength counts CODE POINTS; Lua 5.1's # counts BYTES. A
-- 100-character CJK network name is 300 bytes, so a byte-length check
-- refused an impression the schema accepts and lost the revenue event.
-- Count the replacement characters the server will see for malformed bytes.
local function code_point_length(value)
	local _, count = utf8.repair(value)
	return count
end

-- A trimmed string within its bound, or nil for anything the schema would
-- refuse: a non-string, an empty one, or one too long IN CODE POINTS.
local function bounded_string(value, max_length)
	if type(value) ~= "string" then
		return nil
	end
	local trimmed = value:match("^%s*(.-)%s*$")
	if trimmed == "" or code_point_length(trimmed) > max_length then
		return nil
	end
	return trimmed
end

-- Typed ad verb: the canonical ad_impression_revenue. impression_id
-- (1..256), network (1..128), revenue_micros (an integer at or above 0,
-- revenue in millionths of a currency unit) and currency (exactly three
-- characters, upper-cased to the ISO 4217 form because the fact layer groups
-- by the exact string) are required; the four optional strings are bounded
-- and omitted when empty.
--
-- Consent has two gates and this SDK owns one. The consent-first gate is
-- track's, unchanged, and the client-source pin applies. Beyond them the
-- ingest requires the workspace's ad_revenue consent posture
-- and suppresses the event per event, inside an ACCEPTED batch, with status
-- suppressed_ad_revenue_consent when that grant is missing; this SDK cannot
-- see or set that grant.
function Client:track_ad_impression_revenue(
	impression_id,
	network,
	revenue_micros,
	currency,
	revenue_precision,
	ad_unit,
	ad_format,
	placement
)
	if self.closing then
		return self:_record_refusal("shutdown")
	end
	if not self:_require_client_source() then
		return self:_record_refusal("source_not_client")
	end
	local impression = bounded_string(impression_id, MAX_IMPRESSION_ID)
	if not impression then
		return self:_record_refusal("invalid_impression_id")
	end
	local ad_network = bounded_string(network, MAX_NETWORK)
	if not ad_network then
		return self:_record_refusal("invalid_network")
	end
	if not is_integer(revenue_micros) or revenue_micros < 0 then
		return self:_record_refusal("invalid_revenue_micros")
	end
	if type(currency) ~= "string" then
		return self:_record_refusal("invalid_currency")
	end
	local code = currency:match("^%s*(.-)%s*$")
	if code_point_length(code) ~= CURRENCY_LENGTH then
		return self:_record_refusal("invalid_currency")
	end
	local out = {
		impression_id = impression,
		network = ad_network,
		revenue_micros = revenue_micros,
		currency = code:upper(),
	}
	local optionals = {
		{ "revenue_precision", revenue_precision, MAX_REVENUE_PRECISION },
		{ "ad_unit", ad_unit, MAX_AD_UNIT },
		{ "ad_format", ad_format, MAX_AD_FORMAT },
		{ "placement", placement, MAX_PLACEMENT },
	}
	for _, optional in ipairs(optionals) do
		local key, value, max_length = optional[1], optional[2], optional[3]
		if value ~= nil then
			-- Emptiness is judged AFTER trimming: a mediation network's
			-- whitespace placeholder (" ") is an ABSENT field, not a fatal
			-- one. The raw check that preceded this refused the whole
			-- impression over a space.
			if type(value) ~= "string" then
				return self:_record_refusal("invalid_" .. key)
			end
			local trimmed = value:match("^%s*(.-)%s*$")
			if trimmed ~= "" then
				if code_point_length(trimmed) > max_length then
					return self:_record_refusal("invalid_" .. key)
				end
				out[key] = trimmed
			end
		end
	end
	return self:enqueue_event("ad_impression_revenue", out, nil, { activity = true })
end

local reserved_event_names = {
	experiment_exposure = true, experiment_outcome = true,
	governed_action_result = true, app_runtime_ping = true,
	monitor_evaluation_recorded = true, llm_usage = true,
	support_assistant_feedback = true, ad_impression_revenue = true,
	session_started = true, session_ended = true,
}

function Client:_new_promotions_actions(selection, open_url)
	local function live()
		local enabled = self.initialized and not self.closing and self.config.promotions_enabled == true and self.config.source == "client"
		if enabled and self.ended_session then self.promotions:start_session(self.ended_session) end
		return enabled
	end
	local passive_refusals = {queue_full = true, session_inactive = true}
	local function snapshot(name, time_ms, props)
		return { name = name, time_ms = time_ms, epoch = self.promotion_epoch, props = props }
	end
	local function emit(name, card, time_ms, preview, retry, delivery)
		if retry and retry.epoch ~= self.promotion_epoch then return false, "stale" end
		if not live() or self.consent_state ~= "granted" then return end
		if retry and queue.size(self.queue) >= self.queue.limit and #self.owed_summaries >= MAX_OWED_SUMMARIES then
			return false, "queue_full", retry
		end
		local terminal = name == "promotion_shown" or name == "promotion_closed"
		local props = retry and retry.props or promotions_actions.properties(card, preview)
		if delivery == "defer" then
			-- Freeze the new occurrence behind the waiting shelf reports without opening a session.
			return false, nil, snapshot(name, time_ms, props)
		end
		local passive = delivery == "passive"
		local ok, err, event, stream = self:enqueue_event(name, props, nil,
			{ activity = not passive, promotion_ms = time_ms, retryable = terminal,
				retained_errors = passive and passive_refusals or queue_only_refusals })
		-- A deferred shelf report waits for real activity to open a session.
		if passive and err == "session_inactive" then return false, err, retry end
		if terminal and err == "queue_full" then
			-- Only reserve a fully built occurrence on a committed session.
			-- Share the bounded snapshot drain without evicting other work.
			if event and stream == self.session and #self.owed_summaries < MAX_OWED_SUMMARIES then
				self:owe_summary(name, event, stream)
				stream.last_event_ms = session_boundary_ms(stream, time_ms)
				if not passive then self:record_activity(clock.unix_ms()) end
				return true
			end
			return false, err, retry or snapshot(name, time_ms, props)
		end
		return ok, err
	end
	return promotions_actions.new(selection, live, emit, open_url, function()
		self:_record_refusal("queue_full")
	end)
end

-- `options` is the per-event options table; see envelope.track_options.
function Client:track(event_name, props, context, options)
	return self:enqueue_event(event_name, props, context, nil, true, options)
end

-- The shared enqueue path behind track() and the SDK-internal experiment
-- facts. `fact` (internal only — never host-supplied) carries the two
-- deviations an experiment fact needs from an ordinary event: a
-- server-stamped `event_id` (kept through every retry, so at-least-once
-- retries and same-session double emissions collapse server-side) and
-- `omit_user_id` (the facts contract forbids user_id on the envelope; the
-- identity is the standard anonymous_id alone). `retryable` declares that
-- the producer keeps refused work. `retained_errors` restricts that policy
-- (summaries retain only queue_full); `terminal_errors` names retirement
-- exceptions (the experiment consumer retires event_too_large). Everything else — the
-- consent-first gates, identity requirement, lazy session, queue caps —
-- applies to facts exactly as to events.
-- The owed start after an end (see enqueue_event), run by the next activity
-- that does not carry its own session. `fact` is the fact the activity will
-- enqueue with (nil for a host event). Returns true when nothing was owed or
-- the start was accepted; a refused start refuses the activity WITH it, never
-- filed under the ended session, and counts as the activity's drop unless the
-- activity is retryable. The explicit exposure calls this BEFORE it reads the
-- experiments marker, so the exposure's ids and arm state are the next
-- session's (experiments emit_entry_exposure).
local function activity_carries_session(client, fact)
	return fact ~= nil and (fact.session_table ~= nil
		or (type(fact.session_id) == "string" and fact.session_id ~= "")
		or client.config.source == "backend")
end

function Client:open_owed_session(fact, prepared_session, deadline)
	if deadline then
		local ended, end_err = self:run_boundary(deadline)
		if not ended then return self:_record_refusal(end_err, fact) end
	end
	if self.session ~= nil or self.ended_session == nil then
		return true
	end
	if prepared_session and queue.size(self.queue) + 2 > self.queue.limit then
		return self:_record_refusal("queue_full", fact)
	end
	local started, start_err = self:start_session(nil, { retryable = true, prepared_session = prepared_session })
	if not started then
		-- Today the start can only meet the same full queue the activity
		-- would meet; this holds the rule for any other refusal.
		return self:_record_refusal(start_err, fact)
	end
	return true
end

-- An explicit application is host activity even before its fact is sealed.
function Client:open_experiment_application_session()
	return self:open_session_for_activity({ omit_user_id = true })
end

-- Host activity whose event goes out later: an experiment application, a gameplay
-- resource call. It opens or renews the session as the event itself would. Pin
-- the initial lazy session now; background delivery must not choose it.
function Client:open_session_for_activity(fact)
	if self.config.source == "backend" then return true end
	local opened, err = self:open_owed_session(fact, nil, self:session_deadline())
	if not opened then return false, err end
	if self.session == nil and self.ended_session == nil then
		local lazy = self:next_session()
		self:adopt_sessionless_samplers(lazy)
		self.session = lazy
		self:mirror_session()
		self:begin_session_clock(lazy)
		self:renew_sessionless_samplers()
	end
	return self:mark_activity()
end

function Client:enqueue_event(event_name, props, context, fact, host_event, options)
	-- From the shutdown call on, the host adds nothing; the close's own
	-- session end and summaries still go through.
	if not self.initialized or (host_event and self.closing) then
		return self:_record_refusal("shutdown", fact)
	end
	if consent_denied_state(self.consent_state) then
		return self:_record_refusal("consent_denied", fact)
	end
	-- A grant or the host's non-objection declaration permits FUTURE ordinary
	-- events only. Before either, refuse before session, sample or queue work.
	-- Experiment facts still require a grant.
	if not self:analytics_admitted() or (self.consent_state ~= "granted"
		and (event_name == "experiment_exposure" or event_name == "experiment_outcome")) then
		if editor_message and self.consent_state == "unknown" then editor_message("choice", self.config) end
		return self:_record_refusal("consent_unknown", fact)
	end
	if fact and fact.built then return self:enqueue_built(fact) end
	local mark = self.consent_state ~= "granted" and non_objection_recording.mark(self) or nil
	-- A gameplay start or sum that waited for room is sent as what it was when
	-- it was taken: under that admission, for that player.
	local origin = fact and fact.origin
	if origin then mark = origin.mark ~= "granted" and origin.mark or nil end
	-- Keep ASCII-only normalization identical at admission and on the wire.
	-- Only public track calls reject owned names; typed producers bypass that
	-- predicate while retaining all lifecycle, consent and delivery gates.
	if type(event_name) == "string" then
		event_name = event_name:match("^[ \t\n\v\f\r]*(.-)[ \t\n\v\f\r]*$")
	end
	if type(event_name) ~= "string" or event_name == "" then
		return self:_record_refusal("event_name_required", fact)
	end
	if host_event then
		local name = event_name:gsub("^app%.", "", 1)
		if reserved_event_names[name] or promotions_actions.reserved(name) then
			return self:_record_refusal("reserved_event_name", fact)
		end
	end
	-- After the consent and name gates, before any session or queue effect.
	local schema_version, session_activity = envelope.track_options(options)
	if schema_version == false then
		return self:_record_refusal("schema_version_invalid", fact)
	end
	if not valid_identity(self.user_id) and not valid_identity(self.anonymous_id) then
		return self:_record_refusal("identity_required", fact)
	end
	local props_snapshot, props_err = copy_table(props, "invalid_props")
	if props_err then
		return self:_record_refusal(props_err, fact)
	end
	local context_snapshot, context_err = copy_table(context, "invalid_context")
	if context_err then
		return self:_record_refusal(context_err, fact)
	end
	-- Build the exact prospective stream before any automatic lifecycle effect.
	-- An invalid envelope cannot announce an owed start or expire the previous session.
	local managed = not activity_carries_session(self, fact)
		and (self.config.source ~= "backend" or self.session ~= nil or self.ended_session ~= nil)
	local passive_summary = event_name == "perf_summary" or event_name == "network_summary"
	local active_event = (host_event and session_activity ~= false and not passive_summary) or (fact and fact.activity)
	local event_ms = managed and clock.unix_ms()
	local deadline = managed and self:session_deadline(event_ms)
	local inactive = managed and (deadline or self.session == nil)
	if inactive and not active_event then
		return self:_record_refusal("session_inactive", fact)
	end
	local opens_owed = inactive and (deadline or self.ended_session ~= nil)
	local opens_lazy = inactive and not opens_owed
	local prepared_session
	if opens_owed or opens_lazy then
		prepared_session = self:next_session()
		if opens_lazy then self:adopt_sessionless_samplers(prepared_session) end
	end
	local user_id = self.user_id
	local event_id = nil
	local session_override = nil
	local anonymous_override = nil
	local ts_override = nil
	if fact then
		event_id = fact.event_id
		if fact.omit_user_id then
			user_id = nil
		end
		if origin then
			user_id, anonymous_override = origin.user_id, origin.anonymous_id
		end
		-- An owed experiment fact enqueued LATE carries the identity of
		-- the moment its treatment applied. The full envelope audit for a
		-- late-drained fact, field by field: event_id — server-stamped,
		-- derived from the arm-time snapshot; event_ts — the arm moment
		-- (overridden here); user_id — omitted by the facts contract;
		-- anonymous_id — the arm moment's (overridden here); session_id —
		-- the session the application belonged to (overridden here);
		-- props — the arm-time entry snapshot. The ONE enqueue-time field
		-- is session_sequence: it stays the enqueue-stream's counter — a
		-- documented residual, because back-numbering a foreign session's
		-- sequence would need a per-session counter registry, and the
		-- server's cross-session ordering key is the timestamp.
		if type(fact.session_id) == "string" and fact.session_id ~= "" then
			session_override = fact.session_id
		end
		if type(fact.anonymous_id) == "string" and fact.anonymous_id ~= "" then
			anonymous_override = fact.anonymous_id
		end
		if type(fact.event_ts) == "string" and fact.event_ts ~= "" then
			ts_override = fact.event_ts
		end
	end
	-- The session this event is stamped from: its own session value (a
	-- start's new session, a closing session's summary), else the OPEN one.
	-- An event never takes the ENDED session's id unless it carries it as its
	-- own; with none open (a backend source) it is sessionless. Its sequence
	-- comes from that value, or from the stream the client last numbered.
	local own = fact ~= nil and fact.session_table or nil
	local stream = own or prepared_session or self:sequence_stream()
	local now_ms = ts_override == nil and non_objection_recording.event_ms(self, event_ms or clock.unix_ms()) or nil
	-- Keep the original occurrence distinct from the admission clock. The
	-- wire timestamp cannot precede a prior event on this session stream.
	if fact and fact.promotion_ms then now_ms = session_boundary_ms(stream, fact.promotion_ms) end
	if fact and fact.taken_ms then
		-- A gameplay start or sum that waited keeps the time of its (last) call. It
		-- never looks taken later than now, also when the clock was set back since,
		-- nor earlier than its declaration admits, also when a grant came since.
		now_ms = math.max(math.min(now_ms, session_boundary_ms(stream, fact.taken_ms)), origin.from_ms or 0)
	end
	local event = {
		event_id = event_id or id.uuid(),
		event_name = utf8.repair(event_name),
		event_ts = ts_override or clock.iso_utc(now_ms),
		user_id = user_id,
		anonymous_id = anonymous_override or self.anonymous_id,
		session_id = session_override or (own and own.id) or (prepared_session and prepared_session.id)
			or (self.session and self.session.id) or nil,
		session_sequence = stream.sequence + 1 + (opens_owed and 1 or 0),
		props = props_snapshot,
		sealed_fact = fact and fact.sealed_fact or nil,
		context = context_snapshot,
		schema_version = schema_version,
	}
	analytics_retry.admit(event, mark)
	local admission_err = envelope.admission_error(self.config, self, event)
	if admission_err then
		return self:_record_refusal(admission_err, fact)
	end
	if opens_owed then
		local opened, open_err = self:open_owed_session(fact, prepared_session, deadline)
		if not opened then return false, open_err end
		if now_ms then
			now_ms = session_boundary_ms(prepared_session, now_ms)
			event.event_ts = clock.iso_utc(now_ms)
		end
	end
	self:register_delivery(event)
	if fact and fact.flush_ids then fact.flush_ids[event.event_id] = true end
	if fact and fact.stage then return true, nil, { event = event, stream = stream, now_ms = now_ms } end
	local ok = commit_event(self, event, stream, now_ms)
	if not ok then
		-- A RETRYABLE refusal is not a dropped event: the owed-snapshot
		-- machinery (exposure facts, the enqueue_summaries builds) keeps the
		-- work armed and re-enqueues it once the queue has room, so counting
		-- every full-queue attempt would inflate the dropped stat with
		-- events that eventually deliver — a summary would read as both
		-- dropped AND published across one refuse→owe→deliver cycle. The
		-- terminal loss points count instead (the denial wipe of owed
		-- snapshots). Terminal outcomes here (host events, immediate
		-- host-retried facts) still count.
		self:_record_refusal("queue_full", fact)
		-- The built (identity-stamped) event rides the refusal so
		-- enqueue_summaries can retain it as an owed snapshot: a summary
		-- must replay under the identity and session it was built with —
		-- never re-stamped with whatever actor is current when the queue
		-- finally frees — and be numbered in the stream it was stamped
		-- from, which rides with it. Other callers ignore the extra values.
		return false, "queue_full", event, stream
	end
	if opens_lazy then
		self.session = prepared_session
		self:begin_session_clock(prepared_session)
		self:renew_sessionless_samplers()
	end
	if active_event and self.session == stream and not (opens_lazy or opens_owed) then
		-- An event's explicit occurrence stamp does not supply the activity clock.
		self:record_activity(event_ms or now_ms or clock.unix_ms())
	end
	self:mirror_session()
	return true
end

-- The device clock was set back by this much (clock.follow).
function Client:shift_times(back)
	for _, wait in ipairs({ "publish_retry_after_ms", "publish_server_retry_after_ms", "consent_retry_after_ms",
		"spool_retry_after_ms" }) do
		if self[wait] then self[wait] = self[wait] - back end
	end
	for _, age in pairs(self.delivery_clocks) do analytics_retry.shift(age, back) end
	local timed = { self.non_objection or {}, self.closing or {} }
	for _, drain in ipairs(self.flush_drains) do timed[#timed + 1] = drain end
	for _, work in ipairs(timed) do
		if work.deadline_ms then work.deadline_ms = work.deadline_ms - back end
	end
	feedback.shift_times(self, back)
	purchase.shift_times(self, back)
	lifecycle.shift_times(self, back)
end

function Client:update(dt)
	play.tick(self)
	feedback.tick(self)
	purchase.poll(self)
	non_objection_recording.poll(self)
	if not self.initialized then
		return
	end
	if self.flush_drains[1] then
		-- A bounded flush whose deadline passed answers before this tick can
		-- dispatch anything more: the timeout bounds the work of the call.
		self:settle_flush_drains()
	end
	if type(dt) == "number" and dt > 0 then
		self.flush_elapsed_seconds = self.flush_elapsed_seconds + dt
		self.frame_seconds = self.frame_seconds + dt
	end
	local deadline = self:session_deadline()
	if deadline and not self.backgrounded and not self.closing then
		self:run_boundary(deadline)
	end
	if not self.closing and self.session_active and self:analytics_admitted()
		and type(dt) == "number" and not deadline then
		-- Frame samples are analytics data: a session kept active through a
		-- denial must not keep feeding the perf sampler, and a session past its
		-- idle deadline no longer owns samples.
		sampling.sample_frame(self.perf, dt)
	end
	if self.experiments then
		-- Revalidation cadence + the cache-restored exposure sweep. Runs
		-- before the flush check so a fact enqueued by this tick can ride
		-- this same update's flush; internally a no-op unless consent is
		-- granted and an assignment is cached.
		self.experiments:tick(dt)
	end
	self.promotions:tick()
	if not self.closing then
		lifecycle.tick(self, clock.unix_ms())
	end
	-- The full-queue trigger is suppressed while a RETAINED batch is inside
	-- its own backoff. The retained batch is dispatched first, so the queue
	-- behind it cannot drain, and start_publish_batch(automatic) refuses every
	-- attempt inside the window: neither side of the condition changes, and
	-- flush() runs on every frame for the length of a window approaching 60s,
	-- repeating the consent-outbox and deferred-storage work each tick. The
	-- retry clock below is what publishes this batch when its window ends —
	-- the same reason publish_retry_due() does not fire inside it
	-- .
	-- The consent plane holds the queue the same way and needs the same
	-- suppression: an undispatched GRANT receipt blocks every event leg by
	-- design (ordering, not pacing), so while that receipt sits inside its own
	-- window the queue cannot drain either — and a server Retry-After there
	-- can run to 24 hours, not 60 seconds. An earlier receipt ON THE WIRE
	-- holds it back the same way for a whole round trip, so the test is
	-- whether the outbox can dispatch at all, not whether a window is armed.
	--
	-- PENDING work, not only a retained batch. A failed mint over a full queue
	-- arms the publish clock with nothing retained — the drain never happened —
	-- and the queue that armed it is still full, so this trigger fired every
	-- frame and each flush called the HOST's token_provider again before
	-- start_publish_batch could enforce the deadline. That is worse than a
	-- spin: the 1–60s pacing exists precisely to keep a failing provider from
	-- being hammered, and the queue-only deadline walked straight around it.
	-- The BARE deadline here, deliberately, where the retry clock below asks
	-- the dispatch question instead. The two are not the same question and
	-- making them symmetric is a regression: an owed bypass is set precisely
	-- WHILE a mint is in flight, so honouring it here would fire this trigger
	-- every frame until the mint settles — the spin this gate exists to stop.
	-- The retry clock can honour it safely because it suppresses itself on
	-- token_request_in_flight a few lines further down; this trigger has no
	-- such guard, and does not need one while it asks only about the window.
	local publish_work_deferred =
		(self:has_pending_publish_work() and self:publish_deferred())
		or (self:grant_receipt_pending_dispatch()
			and (self:consent_dispatch_blocked() or self:next_dispatchable_receipt() == nil))
		or non_objection_recording.waiting(self)
	local first = self.first_event_pending and not self.publish_in_flight and not self.token_request_in_flight
	if ((first or queue.size(self.queue) >= self.config.batch_size) and not publish_work_deferred)
		or self.flush_elapsed_seconds >= self.config.flush_interval_seconds then
		self.flush_elapsed_seconds = 0
		self:flush({ include_summaries = false, automatic = true })
	elseif self:retry_due() then
		-- Retained work whose deadline has passed is due on the RETRY clock,
		-- not the batching one. flush() resets flush_elapsed_seconds as it
		-- always does; that costs nothing here, because the only state that
		-- reaches this branch is one where a retained batch or an undelivered
		-- receipt is already holding the pipeline and fresh queued events
		-- could not have published on this tick either.
		self:flush({ include_summaries = false, automatic = true })
	end
	if self.flush_drains[1] then
		self:pump_flush_drains()
	end
	if self.closing then
		self:advance_close()
	end
end

function Client:observe_ping_ms(ms)
	-- Consent-first: runtime samples are analytics data, dropped at the
	-- source while the pipeline is closed — they would otherwise surface in
	-- the first summary emitted after a later grant.
	if self.closing or not self:analytics_admitted() then
		return
	end
	-- Between an end and the next start a sample belongs to no session: it is
	-- dropped, never summed under the ended session. A backend source has no
	-- sessions, so its samples are kept sessionless.
	if not self:sampling_open() then
		return
	end
	sampling.sample_ping(self.network, ms)
end

function Client:observe_disconnect(reason)
	if self.closing or not self:analytics_admitted() or not self:sampling_open() then
		return
	end
	sampling.disconnect(self.network, reason)
end

-- Re-enqueue one owed summary snapshot with its BUILT event preserved: the
-- summary was built — identity stamped, sampler window consumed — at the
-- moment the full queue refused it, so the retry pushes that original
-- event verbatim (event_id, event_ts, user_id, anonymous_id, session_id)
-- instead of re-tracking under whatever actor/session is current at drain
-- time — an identify() or anon rotation between refusal and drain must not
-- misattribute samples collected under the old actor/session. That includes
-- session_sequence: owe_summary reserved it in the summary's own stream when
-- the queue refused it, so a closing session's summary that drains after the
-- next session opened is still the ended session's event, never a number from
-- the new session's counter under the old id, and persist()'s durable copy
-- carries the same number as the delivery.
function Client:enqueue_owed_summary(entry)
	if not self.initialized then
		return false, "shutdown"
	end
	if consent_denied_state(self.consent_state) then
		return false, "consent_denied"
	end
	if not self:analytics_admitted() then
		return false, "consent_unknown"
	end
	local admission_err = envelope.admission_error(self.config, self, entry.event)
	if admission_err then return self:_record_refusal(admission_err) end
	if not queue.push(self.queue, entry.event) then
		-- Still owed — never counted dropped here: like a retryable owed
		-- fact, the snapshot stays armed and re-enqueues once room frees.
		return false, "queue_full"
	end
	self.stats.enqueued = self.stats.enqueued + 1
	return true
end

-- Drain owed summary snapshots into the queue, oldest first, envelopes
-- preserved (enqueue_owed_summary). Only a still-full queue keeps an entry
-- owed; any other refusal is terminal for a summary (best-effort telemetry —
-- the terminal wipe points do the loss accounting). Shared by
-- enqueue_summaries and the flush loop: owed entries are PENDING WORK for
-- every flush — including the update cadence's include_summaries = false
-- flushes, which build nothing fresh but must still deliver what is already
-- built. Returns true when at least one entry entered the queue.
function Client:drain_owed_summaries()
	if #self.owed_summaries == 0 then
		return false
	end
	local owed = self.owed_summaries
	self.owed_summaries = {}
	local drained = false
	for i = 1, #owed do
		local entry = owed[i]
		local ok, err = self:enqueue_owed_summary(entry)
		if ok then
			drained = true
		elseif err == "queue_full" then
			self.owed_summaries[#self.owed_summaries + 1] = entry
		end
	end
	return drained
end

function Client:enqueue_summaries(flush_ids)
	-- Summary events ride the same consent gate as track(). While the
	-- pipeline is closed the accumulated samples are DROPPED, not held — the
	-- samplers are reset so runtime signals observed before a grant (or
	-- through a denial) can never surface in a summary emitted after a later
	-- grant. Owed summaries are analytics data from the same closed window:
	-- dropped with them (the denial wipe in set_consent counts them; this
	-- belt-and-suspenders clear is only reachable already-empty).
	if not self:analytics_admitted() then
		self:reset_samplers()
		self.last_screen_name = nil
		self.owed_summaries = {}
		return
	end
	-- Owed-first: a summary a FULL queue refused earlier was already built —
	-- its sampler window is consumed — so it re-enqueues ahead of any fresh
	-- one (older window first), envelope preserved.
	self:drain_owed_summaries()
	if (not self.session and self.config.source ~= "backend") or self:session_deadline() then
		-- Keep pre-session samples for the first client session. A due
		-- boundary finalizes its samples under the closing session's ID.
		return
	end
	if #self.owed_summaries > 0 then
		-- The queue is still full: leave the samplers accumulating (they
		-- self-bound at their sample caps) instead of consuming them into
		-- ever more owed snapshots. The owed list is bounded by the cap in
		-- owe_summary, not by this return: closing sessions add their own
		-- entries.
		return
	end
	-- Fresh builds enqueue through the retryable arm: a queue_full refusal is
	-- RETENTION (the built event becomes the owed snapshot below and
	-- re-enqueues once room frees), not a loss — counting it dropped would
	-- double-book a summary that later delivers as both dropped and
	-- published. The terminal loss point — the denial wipe of owed
	-- snapshots — counts instead.
	--
	-- Summarize the open session or a backend's sessionless samples.
	-- finalize_session builds a closing session's summaries separately.
	local perf = sampling.perf_summary(self.perf)
	if perf then
		local ok, err, refused, stream = self:enqueue_event("perf_summary", perf, nil,
			{ retryable = true, retained_errors = queue_only_refusals, flush_ids = flush_ids })
		if not ok and err == "queue_full" and refused then
			self:owe_summary("perf_summary", refused, stream)
		end
	end
	local network = sampling.network_summary(self.network, self.config.transport)
	if network then
		local ok, err, refused, stream = self:enqueue_event("network_summary", network,
			nil, { retryable = true, retained_errors = queue_only_refusals, flush_ids = flush_ids })
		if not ok and err == "queue_full" and refused then
			self:owe_summary("network_summary", refused, stream)
		end
	end
end

-- At most this many built summaries are held for a full queue. A closed
-- session can leave one of each kind; beyond the bound the OLDEST entry
-- without a durable copy is dropped, and counted, rather than holding every
-- session's window in memory.
--
-- ⚠ THE NUMBER IS RESERVED AT THE REFUSAL. The refused event already carries
-- its stream's next number; committing it here means later events of that
-- stream take the numbers after it, and the drain and persist()'s durable copy
-- both reuse it. Recomputed at drain, it came from whatever stream was current
-- (the next session's, under the old id), and two entries persisted together
-- shared one tentative number on disk. An entry dropped below leaves a gap in
-- its stream, never a duplicate.
--
-- ⚠ AN ENTRY WITH A DURABLE COPY IS NEVER DROPPED. persist() writes owed
-- entries to the spool as crash insurance and keeps the originals in memory,
-- and a record written by this process is pending work ONLY through its
-- original (spool_batches holds a previous launch's records). Dropping it
-- left an old-identity envelope on disk that no guard saw: an anonymous-id
-- rotation passed, and the next launch replayed it under the new id. Such an
-- entry leaves by delivery, which also removes its record. Entries kept this
-- way are bounded by the spool's own caps: a record the spool evicts makes its
-- entry droppable again.
function Client:owe_summary(event_name, event, stream)
	if stream and event.session_sequence > stream.sequence then
		stream.sequence = event.session_sequence
		self:mirror_session()
	end
	local owed = self.owed_summaries
	owed[#owed + 1] = { event_name = event_name, event = event }
	local i = 1
	while #owed > MAX_OWED_SUMMARIES and i <= #owed do
		if self.spool_index[owed[i].event.event_id] then
			i = i + 1
		else
			table.remove(owed, i)
			self.stats.dropped = self.stats.dropped + 1
		end
	end
end

-- GAMEPLAY STARTS AND SUMS THAT WAIT are not events yet. On its way to the disk
-- one becomes the event it will be, and stays that (`fact.built`): what is sent
-- later is what was stored, number and time included, because the service counts
-- no event that reaches it in two versions. One without a session gets the next
-- one, which opens under this ID.
function Client:waiting_envelope(name, props, fact, options)
	if not fact.built then
		if not fact.session_table and self.config.source ~= "backend" then
			self.upcoming_session = self:next_session()
			fact.session_table = self.upcoming_session
		end
		fact.stage = true
		local ok, _, built = self:enqueue_event(name, props, nil, fact, false, options)
		fact.stage = nil
		if not ok then return nil end
		local stream = built.stream
		fact.built, stream.sequence = built, built.event.session_sequence
		stream.last_event_ms = math.max(stream.last_event_ms or 0, built.now_ms)
		self:mirror_session()
	end
	return envelope.build(self.config, self, fact.built.event)
end

function Client:enqueue_built(fact)
	if fact.built.stream == self.upcoming_session then
		-- Its session has not opened yet. Nothing else did it, so this does.
		local opened, err = self:open_owed_session(fact, nil, self:session_deadline())
		if not opened then return false, err end
	end
	return self:enqueue_owed_summary(fact.built)
end

function Client:refresh_token()
	-- Mode A: no async token_provider is configured, so the standing
	-- Bearer is the non-secret publishable `publishable_key`. It never expires and is
	-- restored synchronously here (including after a 401 clears self.token), so
	-- the publish/consent paths treat the publishable_key exactly like a yielded JWT.
	-- The token_provider check keeps the precedence explicit for the one
	-- configuration where both credentials are present (remote config in
	-- Mode B): the ingest Bearer stays the minted token, never the publishable_key —
	-- the publishable_key authenticates only the remote-config fetch there.
	if self.config.publishable_key and not self.config.token_provider then
		self.token = self.config.publishable_key
		self.token_expires_at_ms = nil
		return true
	end
	if self.token_request_in_flight then
		return false
	end
	self.token_request_in_flight = true
	-- The mint is fenced to the identity epoch it was requested under: the
	-- host mints for its CURRENT session, so a callback landing after
	-- identify() changed the user would install a token vouching for the
	-- previous identity. Such a late callback still settles the in-flight
	-- flag but discards its result — the next dispatch point mints fresh.
	local epoch = self.token_epoch
	local provider_returned = false
	local ok, err = pcall(self.config.token_provider, function(new_token, new_expires_at, callback_error)
		self.token_request_in_flight = false
		-- Closed clients settle the request without installing or waking work.
		-- A refused shutdown leaves the client initialized for a retry.
		if not self.initialized then
			return
		end
		if epoch ~= self.token_epoch then
			-- DISCARDED, not failed: identify() moved the identity while this
			-- mint was in flight, so the token vouches for the previous actor
			-- and must not be installed. The retained work it was started for
			-- is still retained, though, and the dispatch point that started
			-- the mint already spent its one-shot nudge — so returning here
			-- left it with no token, no deadline and no wake until the whole
			-- flush interval elapsed.
			--
			-- A nudge rather than a backoff, unlike a failed settlement:
			-- nothing failed, and the next tick mints fresh under the new
			-- epoch. It cannot spin, because reaching this branch requires an
			-- identify() to have landed mid-mint.
			self:wake_pending_publish_work()
			return
		end
		if callback_error or type(new_token) ~= "string" or new_token == "" then
			self:fail_token_settlement()
			return
		end
		if new_expires_at ~= nil and type(new_expires_at) ~= "number" then
			self:fail_token_settlement()
			return
		end
		local born_stale = self:expiry_already_stale(new_expires_at)
		self.token = new_token
		self.token_expires_at_ms = new_expires_at
		-- A settled mint re-arms the wake it may have consumed. An
		-- ASYNCHRONOUS provider is where this matters: the retained 401
		-- batch's one-shot nudge is spent by the update() that STARTS the
		-- mint — that tick zeroes the elapsed counter, can_publish returns
		-- false while the mint is in flight, and nothing publishes — so
		-- without it the batch waits out the WHOLE flush interval after the
		-- token finally arrives. The stall the nudge removes, moved behind
		-- the mint. A synchronous provider never shows it, which is why the
		-- first version of that test could not have caught it.
		--
		-- It is NOT conditioned on the settle being asynchronous. A guard for
		-- that could not fail any test: a synchronous callback runs while its
		-- caller is on its way to publish anyway, and the arm is a no-op
		-- unless retained work exists, in which case one extra tick is
		-- already gated by publish_deferred. An untestable condition is a
		-- place for the two paths to drift, not protection.
		--
		-- It IS conditioned on the token being usable past this tick. A
		-- numerically valid expiry already inside the refresh lead installs a
		-- token can_publish() declares stale the very next time it looks, so
		-- the wake sends the next update() straight back into refresh_token()
		-- — which mints, settles, wakes, and mints again: the HOST's provider
		-- called once per frame, for as long as pending work exists.
		--
		-- The token is still INSTALLED and still used, which is why this
		-- withholds the wake rather than routing to fail_token_settlement:
		-- refresh_token() returns true whenever a token is present, so the
		-- publish goes out on the old credential while the refresh runs, and
		-- test_token_expiry_refresh pins exactly that
		-- contract. Discarding the token would break a provider whose tokens
		-- are simply shorter-lived than the configured lead.
		--
		-- With a lead longer than the provider's whole token lifetime, every
		-- publish attempt still asks for a new token. Withholding the wake
		-- limits this to once per flush instead of once per frame. Configure
		-- the lead to fit the provider's token lifetime to avoid that refresh.
		-- A synchronous answer is consumed by the current dispatch.
		-- Waking again would send the second event ahead of its interval.
		if not born_stale and provider_returned then
			self:wake_pending_publish_work()
			if self.backgrounded and not self.closing then
				self:pump_flush_drains()
			end
		end
	end)
	provider_returned = true
	if not ok then
		self.token_request_in_flight = false
		-- A synchronous provider may close the client before it throws.
		if self.initialized then
			self:fail_token_settlement()
		end
		return false
	end
	return self.token ~= nil
end

-- Whether an expiry is at or inside the refresh lead — i.e. a token carrying
-- it is due for replacement RIGHT NOW. The rule can_publish() uses to decide
-- it needs a token, stated once so the mint settlement can ask the same
-- question of a token it is about to install.
function Client:expiry_already_stale(expires_at_ms)
	if expires_at_ms == nil then
		return false
	end
	return clock.server_ms() >= expires_at_ms - self.config.token_refresh_lead_seconds * 1000
end

function Client:can_publish()
	if not valid_identity(self.user_id) and not valid_identity(self.anonymous_id) then
		self.stats.last_error = "identity_required"
		return false
	end
	local needs_token = not self.token
	if self.token and self.token_expires_at_ms then
		needs_token = self:expiry_already_stale(self.token_expires_at_ms)
	end
	if needs_token and not self:refresh_token() then
		return false
	end
	return true
end

local function is_retryable_publish_failure(err, unauthorized, retryable, mode_b)
	-- An auth failure's retryability is a mode concern and overrides any
	-- transport-supplied `retryable` hint (the transport is mode-agnostic and
	-- flags every 401 as retryable). A 401 is only worth retrying when a
	-- token_provider (Mode B) can mint a fresh JWT on the next attempt; in
	-- Mode A the Bearer is the static publishable key, so a retry would replay
	-- the same unauthorized request forever and wedge the retained batch —
	-- treat it as terminal and drop.
	if unauthorized or err == "unauthorized" then
		return mode_b == true
	end
	if retryable ~= nil then
		return retryable
	end
	return err == "http_0" or err == "http_unavailable" or err == "transient_429" or
		(type(err) == "string" and err:match("^transient_5%d%d$") ~= nil)
end

-- diag_field coerces a server-supplied diagnostic field (status/code) to a safe
-- string for the snapshot. These values come straight from the ingest response,
-- so a malformed or proxy-mangled body could carry a non-string (number/boolean/
-- table). Concatenating a non-scalar raises a Lua error, which — happening inside
-- the batch callback — would abort flush(); coerce scalars and drop the rest.
-- Surface a per-event or batch issue through the optional diagnostics hook and
-- record it on the snapshot so an integrator learns their events were
-- observed/rejected/suppressed inside an otherwise "successful" 202.
function Client:diagnose(issue)
	local status = diag_field(issue.status)
	local code = diag_field(issue.code)
	if code ~= "" then
		self.stats.last_event_issue = status .. ":" .. code
	else
		self.stats.last_event_issue = status
	end
	local hook = self.config.diagnostics
	if type(hook) == "function" then
		-- The hook is integrator code; never let it break the publish path.
		pcall(hook, issue)
	end
end

-- Return oldest-first copies so callers cannot mutate retained records.
function Client:get_rejections()
	local out = {}
	for i, record in ipairs(self.rejection_records) do
		out[i] = { event_id = record.event_id, status = record.status, code = record.code, message = record.message }
	end
	return out
end

-- Retain a copy before calling host diagnostics: the host may mutate its issue
-- table or throw. Ring eviction and warning throttling never reset stats.rejected.
function Client:retain_rejection(issue)
	local record = {
		event_id = diag_field(issue.event_id), status = diag_field(issue.status),
		code = diag_field(issue.code), message = diag_field(issue.message),
	}
	self.rejection_records[#self.rejection_records + 1] = record
	while #self.rejection_records > self.config.rejection_capacity do
		table.remove(self.rejection_records, 1)
	end
	if type(self.config.diagnostics) == "function" then
		return
	end

	local emit = self.rejection_warnings < 10
	if not self.rejection_warning_codes[record.code] and self.rejection_warning_code_count < 64 then
		self.rejection_warning_codes[record.code] = true
		self.rejection_warning_code_count = self.rejection_warning_code_count + 1
		emit = true
	end
	if emit then
		self.rejection_warnings = self.rejection_warnings + 1
		pcall(print, string.format("ShardPilot warning: event rejected id=%s code=%s message=%s",
			record.event_id, record.code, record.message))
	end
end

-- Parse a 202 batch body: keep the aggregate counters and surface every
-- non-accepted per-event outcome (observed / duplicate / rejected /
-- suppressed_no_consent / suppressed_ad_revenue_consent). A 202 is NOT
-- treated as full per-event success.
-- "duplicate" is terminal, not retryable: the batch is already cleared by the
-- success path, so nothing is re-sent here.
function Client:apply_batch_response(body, batch_count, http_status)
	local decoded = decode_body(body)
	if not decoded then
		-- No parseable body (or no decoder in this runtime): fall back to the
		-- legacy aggregate assumption so counters never regress.
		self.stats.accepted = self.stats.accepted + batch_count
		return
	end
	local accepted = to_count(decoded.accepted)
	local rejected = to_count(decoded.rejected)
	local duplicates = to_count(decoded.duplicates)
	if editor_message then
		if accepted > 0 then
			editor_message("connected", self.config)
		elseif rejected > 0 then
			local first = type(decoded.events) == "table" and decoded.events[1]
			editor_message("refused", self.config, http_status, type(first) == "table" and first.code)
		end
	end
	self.stats.accepted = self.stats.accepted + accepted
	self.stats.rejected = self.stats.rejected + rejected
	self.stats.duplicates = self.stats.duplicates + duplicates
	if type(decoded.events) ~= "table" then
		return
	end
	for _, entry in ipairs(decoded.events) do
		if type(entry) == "table" then
			local status = entry.status
			if status == "observed" then
				self.stats.observed = self.stats.observed + 1
			elseif status == "suppressed_no_consent" or status == "suppressed_ad_revenue_consent" then
				self.stats.suppressed = self.stats.suppressed + 1
			end
			if status ~= nil and status ~= "accepted" then
				local issue = {
					scope = "event",
					event_id = entry.event_id,
					status = status,
					code = entry.code,
					message = entry.message,
				}
				if status == "rejected" then
					self:retain_rejection(issue)
				end
				self:diagnose(issue)
			end
		end
	end
end

-- Parse the { error: { code, message, details:[{field,code,message}] } }
-- envelope on a non-2xx response and surface error.code plus the detail codes
-- through diagnostics, instead of leaving only the bare transport status. Any
-- token material stays out of the issue (only server-returned fields are read).
function Client:apply_error_envelope(err, response)
	local body = type(response) == "table" and response.response or nil
	local decoded = decode_body(body)
	local error_obj = decoded and decoded.error
	if editor_message and type(response) == "table" then
		editor_message("refused", self.config, response.status, type(error_obj) == "table" and error_obj.code)
	end
	if type(error_obj) ~= "table" then
		return
	end
	local detail_codes = nil
	if type(error_obj.details) == "table" then
		for _, detail in ipairs(error_obj.details) do
			-- STRING codes only. A truthy non-string code — a boolean, a
			-- nested object from a mangling proxy — used to be collected and
			-- then reached table.concat below, which RAISES inside the HTTP
			-- callback and aborts flush() before the failure can be
			-- classified, retained or dropped. The body is attacker- and
			-- middlebox-controlled, so a malformed envelope must degrade to
			-- "no codes matched", never to a throw.
			if type(detail) == "table" and type(detail.code) == "string" then
				detail_codes = detail_codes or {}
				detail_codes[#detail_codes + 1] = detail.code
			end
		end
	end
	if error_obj.code then
		self.stats.last_error = err .. ":" .. tostring(error_obj.code)
	end
	self:diagnose({
		scope = "batch",
		status = "rejected",
		code = error_obj.code,
		message = error_obj.message,
		detail_codes = detail_codes,
	})
	-- Returned so the caller can tell an ENCODING refusal from every other
	-- 400 without re-decoding the body. Matching on codes rather than on the
	-- bare status is the whole point: an ordinary validation failure must not
	-- change this client's transport.
	return detail_codes and table.concat(detail_codes, ",") or nil
end

-- Exponential-backoff-with-jitter fallback used when a retryable transport /
-- backpressure failure carries no Retry-After header. The first failure
-- retries on the next flush cadence without an extra wait; sustained failures
-- back off (doubling per consecutive failure up to a cap). A successful
-- publish resets the attempt counter.
local backoff_base_seconds = 1
local backoff_cap_seconds = 60

-- The wait for the given consecutive-failure attempt: full jitter in
-- [base, ceiling] with the ceiling doubling per attempt up to the cap —
-- never below the base so we always wait. Shared by the publish and
-- consent-receipt retry paths.
--
-- The FIRST failure shares the second's window rather than returning nil.
-- Nil meant "arm no deadline", which handed the retry to the next flush
-- tick — indistinguishable from immediate while that tick was one second, and
-- a fifteen-second stall at the interval this SDK now uses. Giving it
-- exactly the base reproduces the timing the old default actually
-- delivered while owing nothing to the batching cadence.
local function backoff_delay_seconds(attempt)
	if attempt < 1 then
		return nil
	end
	local exp = attempt - 2
	if exp < 0 then
		exp = 0
	end
	if exp > 16 then
		exp = 16
	end
	local ceiling = backoff_base_seconds * (2 ^ exp)
	if ceiling > backoff_cap_seconds then
		ceiling = backoff_cap_seconds
	end
	return backoff_base_seconds + random.unit() * (ceiling - backoff_base_seconds)
end

-- A mint that settled BADLY — the provider reported an error, handed back an
-- empty or non-string token or a bad expiry, or threw outright.
--
-- The successful path re-arms the wake its start consumed; this path has to as
-- well, and for the same reason: the update() that STARTED the mint spent the
-- retained 401 batch's one-shot nudge, and that batch has no deadline and is no
-- longer in the queue. Without an arm here a provider that recovers a moment
-- later is not tried until the whole flush interval elapses — fifteen seconds
-- under the new default, on a credential failure.
--
-- Armed on the BACKOFF rather than nudged to the next tick, which is the
-- difference between this and the success path. A failing provider fails
-- repeatedly, and a bare nudge would mint again every single frame — the same
-- unbounded loop the second-401 rule exists to stop, reached through the other
-- door.
--
-- BOTH planes, because a mint is started for either of them and this one
-- function is where both learn it failed. has_retained_publish_work() counts
-- event batches and spool chunks only, so a mint begun solely to vouch for a
-- consent receipt — the user_verified receipt whose dispatch calls
-- can_publish() — armed nothing at all: consent_retry_after_ms stayed nil,
-- consent_retry_due() cannot fire without it, and the receipt waited out the
-- full flush interval. Not an elseif: when both planes are holding work they
-- were both waiting on this token, and they keep separate deadlines and
-- separate attempt counters.
--
-- The consent arm asks whether a receipt was WAITING ON THIS MINT, not
-- whether the outbox is nonempty. Those differ, and the difference is worse
-- than the stall it was fixing: a mint started for EVENT work, with an outbox
-- holding only parked receipts or receipts the publishable key carries, armed
-- a consent deadline nothing was blocked on. Nothing clears it when it
-- expires with nothing dispatchable, so the wake fires forever and update()
-- calls flush() every frame.
function Client:fail_token_settlement()
	self.token = nil
	self.token_expires_at_ms = nil
	self.stats.last_error = "token_unavailable"
	-- The owed bypass dies with the mint it was owed through. It was recorded
	-- against the window that was live when the caller was turned away; the
	-- backoff armed just below is FRESH pacing toward a provider that has now
	-- failed, and the caller never overrode that. Leaving it set would let the
	-- next cadence flush call itself the caller's continuation and skip the
	-- new deadline — hitting the failing provider on the batching clock, which
	-- is the pacing this path exists to impose.
	self.publish_bypass_owed = false
	-- PENDING, not retained: a mint started for an ordinary partial queue has
	-- not drained it yet (can_publish runs before the drain), so the retained
	-- predicate is false and this armed nothing at all — while the flush that
	-- started the mint had already zeroed the cadence and a below-batch_size
	-- queue cannot trigger another. A failing provider was retried no sooner
	-- than the full interval.
	if self:has_pending_publish_work() then
		self:defer_backoff()
	end
	-- Only when the plane could actually have been waiting on this mint. A
	-- receipt already ON THE WIRE got its credential before the mint failed —
	-- its own outcome paces it — and a plane already inside a window is paced
	-- already; arming again would double-count the backoff ladder. Worse, the
	-- in-flight receipt can come back TERMINAL, and the terminal branch drops
	-- it without clearing a deadline that was armed in its name, so the next
	-- receipt in the trail inherits a window it never earned.
	local awaiting = not self:consent_dispatch_blocked() and self:receipt_awaiting_token() or nil
	if awaiting ~= nil then
		self:defer_consent_backoff()
		-- The window BELONGS to that receipt. Without recording whose it is,
		-- the actor-change cleanup cannot tell that its owner parked when
		-- identify() switches actors, and a freshly queued receipt for the
		-- new actor inherits a backoff it never earned — up to the 60s cap
		-- after repeated failures.
		self.consent_deferral_armed_key = awaiting.idempotency_key
	end
end

-- The oldest receipt whose dispatch would carry the MINTED TOKEN — the only
-- receipts a failed mint actually delays.
--
-- Mirrors the credential choice at the dispatch site: a user_verified receipt
-- is token-only, and an anon receipt keyed to THIS session's anonymous id
-- takes the token whenever a provider is configured. A historic-anon receipt
-- rides the publishable key and is not waiting on any mint; a parked receipt
-- is not dispatchable at all.
function Client:receipt_awaiting_token()
	if self.config.token_provider == nil or self.consent_outbox == nil then
		return nil
	end
	for i = 1, #self.consent_outbox do
		local receipt = self.consent_outbox[i]
		if not self:receipt_parked(receipt)
			and self:receipt_credential_available(receipt)
			and self:receipt_dispatch_needs_token(receipt) then
			return receipt
		end
	end
	return nil
end

-- Whether this receipt's dispatch would carry the MINTED TOKEN rather than
-- the publishable key. Lifted out of the two callers above and below so the
-- credential choice is stated ONCE and mirrors the dispatch site
-- (try_send_consent_outbox) verbatim rather than being re-derived at each
-- place that has to predict it — two spellings of the same rule is exactly
-- how the arm and the wake would come to disagree.
function Client:receipt_dispatch_needs_token(receipt)
	local vouched_by_token = self.config.token_provider ~= nil
		and (receipt.kind == "user_verified"
			or receipt.actor_identifier == self.anonymous_id)
	local used_publishable_key = not vouched_by_token and self.config.publishable_key ~= nil
	return not used_publishable_key
end

function Client:defer_backoff()
	self.publish_backoff_attempt = self.publish_backoff_attempt + 1
	local seconds = backoff_delay_seconds(self.publish_backoff_attempt)
	if seconds then
		defer_publish(self, seconds)
	end
end

function Client:publish_deferred()
	return self.publish_retry_after_ms ~= nil and clock.unix_ms() < self.publish_retry_after_ms
end

-- Whether the SERVER has asked us to wait, as opposed to our own backoff.
-- This is the half an explicit flush() must honour: a host calling flush() has
-- said what it wants and outranks our politeness, but it does not outrank the
-- endpoint's own instruction. Held apart from publish_retry_after_ms so a
-- short server hint inside a longer client window keeps its own expiry — see
-- defer_publish.
function Client:publish_server_deferred()
	return self.publish_server_retry_after_ms ~= nil
		and clock.unix_ms() < self.publish_server_retry_after_ms
end

-- An explicit flush() outranks our own backoff, but it cannot outrank a token
-- it does not have yet: with an ASYNCHRONOUS token_provider the caller's
-- attempt ends inside can_publish(), and what eventually publishes is an
-- AUTOMATIC flush driven by the settlement wake. start_publish_batch would
-- refuse that continuation against the very deadline the caller was entitled
-- to bypass, so the retry the host asked for waits out the remainder of a
-- window approaching 60s. Remember the owed bypass and let the continuation
-- carry the caller's intent.
--
-- Narrow on purpose: only for an explicit flush, only when an async mint is
-- what stopped it (a provider that throws settles synchronously and arms its
-- own backoff — there is no continuation to owe anything to), and only when
-- there is a CLIENT-owned window to bypass. A server deadline is never
-- bypassable, so it is never recorded here.
-- Whether the publish deadline refuses THIS attempt. The rule
-- start_publish_batch enforces, named so flush() can ask it before spending a
-- token mint on an attempt that is going to be refused.
--
-- Reads publish_bypass_owed without consuming it: the consumption belongs to
-- the dispatch attempt itself, and asking twice must give the same answer.
function Client:publish_dispatch_deferred(automatic)
	if not self:publish_deferred() then
		return false
	end
	if self:publish_server_deferred() then
		return true
	end
	return automatic and not self.publish_bypass_owed
end

function Client:owe_publish_bypass(automatic)
	if automatic or not self.token_request_in_flight then
		return
	end
	if self:publish_deferred() and not self:publish_server_deferred() then
		self.publish_bypass_owed = true
	end
end

-- Whether a retained batch's backpressure deadline has passed and it is owed
-- a retry NOW.
--
-- This client has no timer of its own: update(dt) is the only thing that
-- publishes, and it used to publish only on a full batch or an elapsed flush
-- interval. So an armed deadline never actually decided when a retry
-- happened — the next flush tick did, and the deadline merely had to be
-- earlier than it. At a one-second cadence the difference was invisible; at
-- fifteen it means a server saying Retry-After: 2 is answered somewhere in
-- the next fifteen seconds, and the client-side backoff schedule stops
-- describing anything at all.
--
-- publish_in_flight is excluded so a dispatch already on the wire does not
-- make this true every frame.
function Client:retry_due()
	return self:publish_retry_due() or self:consent_retry_due()
end

function Client:publish_retry_due()
	if self.publish_retry_after_ms == nil or self.publish_in_flight then
		return false
	end
	-- EFFICIENCY, not correctness, and worth saying so: start_publish_batch
	-- refuses an automatic dispatch inside the window anyway, so dropping
	-- this check changes no observable publish behaviour — a mutation that
	-- removes it survives the suite, deliberately reported rather than
	-- papered over with a contrived assertion. What it saves is calling
	-- flush() on every single frame for the whole window, which would also
	-- pump the consent outbox and the summary enqueue each frame.
	--
	-- The DISPATCH question, not the bare deadline: a window an owed bypass
	-- already overrides must not silence the wake that would deliver it. An
	-- explicit caller stopped by a mint has no wake of its own — the
	-- settlement arms one, but a consent handoff can swallow that flush, and
	-- then the only thing left is this predicate suppressing itself against a
	-- deadline the caller outranks.
	if self:publish_dispatch_deferred(true) then
		return false
	end
	-- A mint already in flight blocks this retry as surely as a live window:
	-- can_publish() cannot hand out a token it is still waiting for, so every
	-- tick would call flush(), be refused, and pump the consent outbox and
	-- deferred-storage work again for the whole latency of the provider. No
	-- HTTP request is on the wire, so publish_in_flight above cannot see it.
	-- Nothing is stranded by waiting: every settlement path re-arms this work
	-- — success and stale-epoch through wake_pending_publish_work, failure
	-- through fail_token_settlement's backoff.
	if self.token_request_in_flight then
		return false
	end
	-- A GRANT receipt inside its own window holds the event leg, and flush()
	-- returns at that gate before reaching the publish loop. Neither the
	-- deadline nor the retained batch changes, so this wake would fire on
	-- every frame for the length of a CONSENT window — where a server
	-- Retry-After runs to 24 hours, not 60 seconds. The receipt's own clock
	-- is the wake that ends this: consent_retry_due() fires when its window
	-- expires, the grant is handed over, the gate releases by key identity,
	-- and the same flush() goes on to publish this batch.
	--
	-- BLOCKED, not merely deferred: an earlier receipt already on the wire
	-- holds the grant back exactly as an armed window does, and that state
	-- lasts a whole request round trip. Not suppressed when the outbox can
	-- actually dispatch — then this wake is what pumps it, and the grant goes
	-- out on the very flush this predicate triggers.
	if self:grant_receipt_pending_dispatch()
		and (self:consent_dispatch_blocked() or self:next_dispatchable_receipt() == nil) then
		return false
	end
	-- Spool chunks count. A batch restored from a previous launch sits in
	-- spool_batches with in_flight_batch still nil until flush() picks a
	-- chunk, so keying this on in_flight_batch alone meant a persisted
	-- Retry-After could expire with nothing to notice: with an empty queue the
	-- resend then waited for the flush tick, up to fifteen seconds later than
	-- the server asked for.
	--
	-- Queued events count too, which is why this is the PENDING predicate and
	-- not the retained one: a deadline armed for a mint that failed over a
	-- partial queue would otherwise be a deadline nothing watches — armed,
	-- expired, and never acted on, because a below-batch_size queue cannot
	-- trigger a flush by itself either.
	return self:has_pending_publish_work()
end

-- Undelivered work this client is holding for a retry: a retained in-flight
-- batch, or chunks restored from a previous launch. Neither is in the queue any
-- more, so the batch-size trigger cannot fire for either.
function Client:has_retained_publish_work()
	if #self.spool_batches > 0 then
		return true
	end
	return self.in_flight_batch ~= nil and #self.in_flight_batch > 0
end

-- Publish work a token mint would carry: retained work, plus events still IN
-- the queue.
--
-- The queue half is what has_retained_publish_work() deliberately excludes,
-- and excluding it here was wrong for exactly one reason: a mint is started
-- from can_publish(), which flush() calls BEFORE it drains the queue. So a
-- mint begun for an ordinary partial queue settles with in_flight_batch still
-- nil and spool_batches still empty — the retained predicate sees nothing,
-- while the events that started the whole thing sit in the queue. A
-- below-batch_size queue cannot trigger a flush by itself, and the flush that
-- started the mint already zeroed the cadence, so nothing moved for the full
-- interval.
function Client:has_pending_publish_work()
	if self:has_retained_publish_work() then
		return true
	end
	return queue.size(self.queue) > 0
end

-- Make the next update() tick publish, for work that has no deadline of its
-- own. One tick, not a standing state: the tick zeroes the counter.
function Client:wake_pending_publish_work()
	if self:has_pending_publish_work() or
		(self.consent_outbox ~= nil and #self.consent_outbox > 0) then
		self.flush_elapsed_seconds = self.config.flush_interval_seconds
	end
end

-- The consent plane has the same problem and needs the same wake.
--
-- Receipts keep their own schedule (the server's Retry-After, else the shared
-- backoff), but flush() is what pumps the outbox and update() is what calls
-- flush(). So a receipt deferred one second on a client whose events plane is
-- perfectly healthy had no wake source at all except the flush tick — its
-- retry silently inherited the batching cadence, which is the one thing a
-- consent receipt's timing should never depend on.
--
-- DISPATCHABLE, not merely nonempty. An expired deadline over an outbox that
-- holds nothing sendable — every receipt parked, or waiting for a credential
-- this session has no configuration for — is a wake with no work behind it:
-- try_send_consent_outbox() finds nothing, so nothing clears the deadline,
-- and the wake fires on every single frame for the life of the process. The
-- deadline is left armed rather than cleared on purpose: a receipt that
-- becomes dispatchable later (the actor signs back in) then finds an already
-- expired window and goes at once.
function Client:consent_retry_due()
	if self.consent_send_in_flight or self:consent_send_deferred() then
		return false
	end
	local receipt = self:next_dispatchable_receipt()
	if receipt == nil then
		return false
	end
	if self.consent_retry_after_ms == nil and receipt.grant_retry_at_ms == nil then
		return false
	end
	-- A mint in flight blocks this receipt only if THIS receipt is the kind
	-- that rides the minted token. Delivery is serial and FIFO, so the head
	-- dispatchable receipt is the one that would go — and a historic-anon
	-- receipt riding the publishable key is not waiting on any mint, so
	-- suppressing its wake would strand it for the flush cadence. The
	-- events-plane test needs no such qualification: a mint in flight means
	-- there is no usable token at all, and every publish needs one.
	if self.token_request_in_flight and self:receipt_dispatch_needs_token(receipt) then
		return false
	end
	return true
end

-- ── consent-receipt outbox ────────────────────────────────────────────────────
--
-- Every new set_consent decision becomes exactly ONE receipt — the
-- `POST /v1/consent` payload snapshotted at decision time — appended to a
-- small durable outbox (storage.lua, per-app record "consent-outbox") so it
-- survives process death and offline play, and retried until the server
-- acknowledges it. The outbox is CONSENT-PLANE ONLY: it never carries event
-- envelopes, and — unlike the event spool — it is never consent-purged, and
-- its delivery is permitted while analytics consent is denied or unknown: a
-- receipt documents the decision itself, which is its legal purpose.
-- Receipts deliver serially, strictly in decision order (FIFO), so the
-- server applies the decision trail exactly as the player produced it.
-- Each receipt is keyed to the canonical actor chosen at decision time
-- (receipt_actor above) and carries that actor's class as `kind`; delivery
-- selects the dispatch credential PER RECEIPT, most-vouching first — the
-- minted Mode B token whenever it vouches for the receipt's actor (current
-- verified user, or current-anon subject in the dual configuration; grants
-- stay deliverable there), the publishable_key only for receipts the
-- token cannot vouch for (historic-anon) and in pure Mode A.
-- user_verified-keyed receipts dispatch only under a Mode B minted token,
-- never a publishable fallback: the route binds the actor to the token
-- subject, and a publishable-key dispatch would rebind or reject the write. A
-- user_verified receipt whose actor the current session cannot vouch for
-- PARKS (receipt_parked below) rather than dropping or dispatching wrong.

-- True while any consent-receipt state is still unsettled: a receipt awaiting
-- server acknowledgment (including receipts reloaded from a previous launch),
-- OR an owed durable rewrite. The dirty case matters even with an empty
-- mirror — a failed post-delivery prune leaves the acknowledged receipt on
-- disk, where the next launch reloads and re-sends it — so teardown's
-- consent_pending contract and the anon-rotation guard both wait for that
-- rewrite (the guard through consent_outbox_anon_pending below).
function Client:consent_outbox_pending()
	return #self.consent_outbox > 0 or self.consent_outbox_dirty
end

-- The anon-rotation guard's view of the outbox: only work BOUND TO THE OLD
-- ANON blocks a rotation. That is every ANON-KEYED retained receipt (its
-- actor IS the old anon — a post-rotation retry would mint for the new anon
-- and send the old actor) and any owed durable rewrite (a stale on-disk
-- record could replay an old-anon receipt on the next launch). A
-- user_verified-keyed receipt never blocks: it keys to the verified user,
-- dispatches only under a JWT vouching for that user, and survives anon
-- changes by design — a PARKED one (its actor signed out) could otherwise
-- hold set_anonymous_id in events_pending indefinitely.
function Client:consent_outbox_anon_pending()
	if self.consent_outbox_dirty then
		return true
	end
	for i = 1, #self.consent_outbox do
		if self.consent_outbox[i].kind ~= "user_verified"
			and not self.consent_outbox[i].superseded
			and (not self.consent_outbox[i].admission_basis or not self:receipt_parked(self.consent_outbox[i])) then
			return true
		end
	end
	return false
end

-- True when appending ONE more receipt would push the outbox over the cap
-- with fewer pre-existing pure grants than the overflow needs: the
-- denial-preferring eviction loop would then reach denial-carrying
-- receipts — or the incoming receipt itself, appended newest and therefore
-- the LAST pure grant it scans. set_consent(true) consults this to refuse
-- the grant (`consent_outbox_full`) instead of letting either happen;
-- see the gate there for the full rationale. Uses the storage layer's own
-- cap and pure-grant predicate so this prediction and the eviction loop
-- can never disagree.
function Client:consent_outbox_denial_full()
	-- ASKED OF THE LIST THE APPEND WILL SEE, not of this mirror. The two are
	-- normally equal and are not required to be: another `sdk.new` for the same
	-- app scope shares the resolution, so a mirror can be stale against it. A
	-- pre-check on the stale one PASSES while the append REFUSES, and by then
	-- the state has flipped -- a grant reported as granted whose receipt was
	-- never retained and never dispatched, with events flowing locally against
	-- a server that has no grant.
	local held = storage.consent_outbox_receipts(self.config)
	local overflow = #held + 1 - storage.max_consent_outbox_entries
	if overflow < 1 then
		return false
	end
	local evictable_grants = 0
	for i = 1, #held do
		if storage.receipt_is_non_denial(held[i]) then
			evictable_grants = evictable_grants + 1
			if evictable_grants >= overflow then
				return false
			end
		end
	end
	return true
end

-- Consent-receipt delivery paces its retries independently of the events
-- plane: the publish deferral belongs to event batches (and a denial
-- deliberately clears it), while receipt retries must keep backing off even
-- when the analytics pipeline is closed.
function Client:defer_consent(seconds)
	if type(seconds) ~= "number" or seconds <= 0 then
		return
	end
	if seconds > max_publish_defer_seconds then
		seconds = max_publish_defer_seconds
	end
	local deadline = clock.unix_ms() + math.floor(seconds * 1000)
	if not self.consent_retry_after_ms or deadline > self.consent_retry_after_ms then
		self.consent_retry_after_ms = deadline
	end
end

function Client:defer_consent_backoff()
	self.consent_backoff_attempt = self.consent_backoff_attempt + 1
	local seconds = backoff_delay_seconds(self.consent_backoff_attempt)
	if seconds then
		self:defer_consent(seconds)
	end
end

function Client:consent_send_deferred()
	return self.consent_retry_after_ms ~= nil and clock.unix_ms() < self.consent_retry_after_ms
end

-- Whether the outbox can hand ANYTHING to the transport on this tick: the
-- exact condition try_send_consent_outbox() refuses on, named once because
-- three separate places now have to predict it.
--
-- Delivery is serial, so a receipt already on the wire blocks the rest of the
-- trail just as firmly as an armed window does — and an undispatched GRANT
-- behind it goes on holding every event leg meanwhile. The wakes that would
-- otherwise fire into that state have to test BOTH halves; testing only the
-- window is what left the in-flight case spinning after the deferred one was
-- fixed.
function Client:consent_dispatch_blocked()
	return self.consent_send_in_flight or self:consent_send_deferred()
end

-- A user_verified-keyed receipt PARKS while the current session cannot
-- VOUCH FOR ITS ACTOR: it is dispatchable only when a Mode B
-- token_provider is configured AND the session's identified user is
-- exactly the receipt's actor. Everything else parks it — no
-- token_provider (a signed-out relaunch under the publishable key alone),
-- no identify() yet, or a DIFFERENT user signed in: the minted token
-- vouches for the current user, so dispatching another actor's receipt
-- under it would retry forever on the auth mismatch or be terminally
-- rejected — and dispatching under the publishable key would rebind or
-- reject the actor server-side. Either way an undelivered verified
-- decision (worst case a withdrawal) would be lost or wedge the trail.
-- A parked receipt is retained and persisted — still counted toward the
-- outbox cap and eviction — but excluded from dispatch selection and from
-- the grant-dispatch gate; it delivers verbatim, same idempotency_key, the
-- moment a Mode B session identifies as its actor again (identify() is a
-- consent dispatch point for exactly this reason). Parked-ness is DERIVED
-- here from the receipt's kind/actor and the current session, never
-- persisted as its own field.
-- NOTE: an explicit host API for discarding parked receipts (and the
-- verified-login re-key enqueue with its once-per-decision ledger) is
-- deliberately deferred pending godot-package ratification; until it
-- lands, a parked receipt's only exits are a vouching Mode B session or
-- cap eviction.
function Client:receipt_uses_publishable_key(receipt)
	local vouched_by_token = self.config.token_provider ~= nil
		and (receipt.kind == "user_verified"
			or receipt.actor_identifier == self.anonymous_id)
	return not vouched_by_token and self.config.publishable_key ~= nil
end

function Client:receipt_parked(receipt)
	if receipt.admission_basis then return not non_objection_recording.active(self, receipt) end
	if receipt.superseded then return true end
	if receipt.grant_retry_at_ms ~= nil
		and (receipt.actor_identifier ~= self.anonymous_id
			or not self:receipt_uses_publishable_key(receipt)) then
		return true
	end
	if receipt.kind ~= "user_verified" then
		return false
	end
	return not (self.config.token_provider
		and self.user_id == receipt.actor_identifier)
end

function Client:skip_consent_for_this_start(receipt)
	if self:receipt_parked(receipt) then return true end
	if receipt.grant_retry_at_ms == nil then return false end
	return self.consent_held_grants[receipt.idempotency_key] == true
		or self.consent_state ~= "granted"
		or self.consent_unreadable_imposed
		or self.consent_outbox_unreadable
end

function Client:skip_consent_dispatch(receipt)
	if self:skip_consent_for_this_start(receipt) then return true end
	local retry_at_ms = clock.saved_wait(receipt.grant_retry_at_ms, receipt.grant_retry_set_ms)
	return retry_at_ms ~= nil and retry_at_ms > clock.unix_ms()
end

-- True when some configured credential can lawfully carry this receipt's
-- actor: the minted Mode B token (it vouches for the current verified user
-- and for the CURRENT anon it binds as its subject) or the publishable
-- publishable_key (anon-keyed receipts, historic actors included). The Mode-B-only
-- load drop already removes anon receipts with a never-vouchable actor, so
-- this is the dispatch-side BELT for the same rule: a receipt nothing
-- vouches for is SKIPPED by selection — never handed to the token as a
-- fall-through non-vouching credential. user_verified receipts answer true
-- here by construction: receipt_parked (above) is the vouching gate for
-- that kind, and only the minted token ever carries it.
function Client:receipt_credential_available(receipt)
	if receipt.admission_basis then return non_objection_recording.active(self, receipt) end
	if receipt.kind == "user_verified" then
		return true
	end
	return self.config.publishable_key ~= nil
		or (self.config.token_provider ~= nil
			and receipt.actor_identifier == self.anonymous_id)
end

-- The oldest receipt eligible for dispatch under the current credential
-- configuration: parked receipts — and receipts no configured credential
-- vouches for — are skipped, never head-blocking, and deliverable receipts
-- behind them deliver (delivery order stays FIFO per actor, which is the
-- ordering guarantee the server relies on).
function Client:next_dispatchable_receipt()
	for i = 1, #self.consent_outbox do
		local receipt = self.consent_outbox[i]
		if not self:skip_consent_dispatch(receipt)
			and self:receipt_credential_available(receipt) then
			return receipt
		end
	end
	return nil
end

-- True while the durable outbox retains an analytics GRANT receipt that has
-- NOT yet been handed to the transport. Delivery is serial and in decision
-- order, so the only receipt that can have been handed over is the one
-- currently in flight — a grant anywhere else (held behind a deferral or
-- backoff window, queued behind another receipt, or simply not yet
-- dispatched, e.g. right after a relaunch that reloaded the durable outbox)
-- is still awaiting its handoff, and an event batch dispatched meanwhile
-- would overtake it on the wire: on a strict-enforce workspace those
-- post-grant events reach the server before the grant row exists and are
-- terminally suppressed. The condition is DISPATCH, never acknowledgment: a
-- grant in flight (handed to the transport, response pending) does not hold
-- events — its request already precedes any batch dispatched after it.
-- PARKED grants are skipped: a parked receipt is not dispatchable on this
-- launch at all, and holding the batch leg for it would wedge every flush
-- (and teardown's final flush) for as long as the credential stays absent.
function Client:grant_receipt_pending_dispatch()
	for i = 1, #self.consent_outbox do
		local receipt = self.consent_outbox[i]
		if not self:receipt_parked(receipt)
			and type(receipt.categories) == "table" and receipt.categories.analytics == true then
			-- The receipt being handed over right now releases the gate only
			-- for ITSELF (matched by key identity — with parked receipts
			-- skipped the in-flight receipt is not always the head): a later
			-- grant queued behind it (grant→deny→grant toggling before the
			-- first receipt settles) still holds events until its own
			-- handoff.
			if not (self.consent_send_in_flight
				and receipt.idempotency_key == self.consent_in_flight_key) then
				return true
			end
		end
	end
	return false
end

-- Rewrite the durable outbox record from the in-memory mirror. On a failed
-- write the mirror keeps ruling this process (retained receipts still
-- deliver), the write is marked owed (consent_outbox_dirty) and retried at
-- every consent dispatch point. On success the mirror adopts what storage
-- actually kept: the fixed entry cap evicts the OLDEST receipts first, and an
-- eviction of a still-undelivered receipt is counted and surfaced through
-- diagnostics. Returns true when the record matches the mirror.
-- WHAT AN OPERATION DID, recorded once. Three call sites would otherwise each
-- remember a different part of it -- the failure stat, the dirty flag, the
-- eviction diagnostic -- and the one that forgot would fail silently.
--
-- THE MIRROR FOLLOWS THE RESOLUTION ON BOTH PATHS. A write that did not reach
-- disk still HAPPENED in memory: the decision applies, the receipt dispatches,
-- and the trail is marked dirty for a later retry. Reading the mirror only on
-- success would let a transient disk failure silently undo the operation the
-- caller just performed.
-- `evicted` is ONLY ever an append's eviction count. A drop passes nil rather
-- than its removal count so removals cannot be mistaken for evictions.
-- THE HOLD STAYS WHERE IT WAS: in the client, in ONE place, in front of every
-- operation. While the trail is unreadable the damaged file is the evidence
-- this session's refusal rests on, and the in-memory list is only its
-- salvageable subset -- writing the subset over it destroys the evidence with
-- an ordinary acknowledgment rather than with anything resembling a decision.
--
-- The hold belongs to the client because it decides when writes are allowed
-- and clears its own flag when a fresh decision supersedes the unknown trail.
-- The storage resolution does not observe that flag transition.
-- THE HOLD IS ABOUT DISK, AND ONLY ABOUT DISK. The operation still happens in
-- memory: an acknowledged receipt cannot be re-sent by this process, and a
-- fresh decision applies now. Withholding both would leave the caller re-sending
-- a receipt the server already accepted, forever, because its mirror can never
-- lose it -- which is exactly what a first attempt at this guard did.
function Client:outbox_write_held()
	return self.consent_outbox_unreadable == true
end

-- A REFUSAL AND AN OWED WRITE ARE TWO FACTS, and `ok == false` was carrying
-- both. `consent_outbox_full` and `consent_outbox_invalid` mean the operation
-- was REFUSED -- nothing was accepted, so nothing is owed and a later flush has
-- nothing to converge. `held` and `write_failed` mean the operation HAPPENED in
-- memory and disk has not caught up, which is a debt. Marking a refusal as a
-- debt let the next flush clear it and report success for a receipt that was
-- never taken.
local OUTBOX_REFUSALS = {
	consent_outbox_full = true,
	consent_outbox_invalid = true,
}

function Client:record_outbox_op(ok, reason, evicted)
	self.consent_outbox = storage.consent_outbox_receipts(self.config)
	if self.consent_deferral_armed_key ~= nil then
		local armed_live = false
		for i = 1, #self.consent_outbox do
			local retained = self.consent_outbox[i]
			if retained.idempotency_key == self.consent_deferral_armed_key
				and not self:receipt_parked(retained) then
				armed_live = true
				break
			end
		end
		if not armed_live then
			self.consent_retry_after_ms = nil
			self.consent_backoff_attempt = 0
			self.consent_deferral_armed_key = nil
			self.consent_auth_retried_key = nil
			self.consent_zero_retried_key = nil
		end
	end
	-- EVICTIONS ARE REPORTED ON BOTH PATHS. An append over capacity whose
	-- durable write failed has ALREADY evicted in memory, and a later flush
	-- commits that permanently -- so counting it only on success loses the one
	-- signal capacity loss has.
	if (evicted or 0) > 0 then
		self.stats.consent_outbox_evicted = self.stats.consent_outbox_evicted + evicted
		self:diagnose({
			scope = "consent",
			status = "dropped",
			code = "outbox_overflow",
			count = evicted,
		})
	end
	if not ok then
		self.stats.consent_outbox_persist_failed = self.stats.consent_outbox_persist_failed + 1
		if not OUTBOX_REFUSALS[reason] then
			self.consent_outbox_dirty = true
		end
		return false, reason
	end
	self.consent_outbox_dirty = false
	return true
end


-- Retry an owed durable outbox write (a failed enqueue persist or a failed
-- post-delivery prune) so the record converges as soon as storage recovers,
-- instead of waiting for the next decision or a relaunch.
function Client:retry_consent_outbox_persist()
	if not self.consent_outbox_dirty then
		return true
	end
	return self:flush_consent_outbox()
end

-- Write what storage ALREADY HOLDS. The successor to persist_consent_outbox,
-- and the rename is the point: nothing is handed over, so the storage layer is
-- never asked to infer why a receipt is missing from a list it was given. What
-- survives unchanged is the HOLD -- while the trail is unaccounted the damaged
-- file is the evidence this session's refusal rests on, and writing the
-- salvageable subset over it destroys that evidence with an ordinary
-- acknowledgment rather than with anything resembling a decision.
function Client:flush_consent_outbox()
	local ok, reason = storage.flush_consent_outbox(self.config)
	return self:record_outbox_op(ok, reason)
end

-- Drop one delivered (or terminally rejected) receipt from the mirror and
-- prune it from the durable record. A failed prune never blocks the rest of
-- the trail: the mirror already dropped the entry (it cannot re-send this
-- process) and the rewrite is retried at later dispatch points; should the
-- app die first, the next launch re-sends the stale entry and the server
-- de-duplicates it on its idempotency_key.
function Client:remove_consent_receipt(idempotency_key)
	-- TOLD, not inferred from a list handed over. A whole-list write could not
	-- distinguish this deliberate removal from a receipt the caller simply had
	-- not seen, so the storage layer had to guess -- and guessing wrong here
	-- restores an acknowledged receipt and re-sends it forever.
	local ok, reason = storage.drop_consent_receipts(self.config,
		{ idempotency_key })
	self:record_outbox_op(ok, reason)
end

-- True when the durable consent outbox still RETAINS a denial-carrying
-- receipt for the current actor stamped at (or after) the latest decision —
-- durable evidence the boot belt reads, acceptable at teardown when the
-- identity record and the write-ahead marker both failed. A receipt that
-- already DELIVERED left the outbox and proves nothing to the next boot, so
-- it never satisfies this check.
function Client:denial_receipt_retained_durably()
	if self.consent_outbox_dirty
		or not storage.consent_outbox_is_durable(self.config) then
		return false
	end
	for i = 1, #self.consent_outbox do
		local receipt = self.consent_outbox[i]
		if type(receipt.categories) == "table"
			and receipt.categories.analytics == false
			and receipt.anonymous_id == self.anonymous_id
			-- An IN-FLIGHT receipt cannot witness across a teardown: its
			-- durability is about to be CONSUMED by its
			-- own acknowledgment — the async ack callback prunes it from
			-- the durable outbox, possibly after shutdown() already
			-- finalized on its evidence, leaving the stale pre-denial
			-- record as the only thing the next launch reads. The ack-side
			-- witness HANDOFF (the marker write at the prune) covers the
			-- receipt once it settles; until then it proves nothing here.
			and receipt.idempotency_key ~= self.consent_in_flight_key
			and type(receipt.decided_at) == "string"
			and (self.consent_decided_at == nil
				or decision_pair_newer(receipt.decided_at,
					receipt.decision_seq, self.consent_decided_at,
					self.consent_decision_seq)
				or (receipt.decided_at == self.consent_decided_at
					and (receipt.decision_seq or 0)
						== (self.consent_decision_seq or 0))) then
			return true
		end
	end
	return false
end

-- Snapshot the decision into a receipt and enqueue it for durable, ordered
-- delivery. Called from set_consent only — receipts exist for explicit
-- decisions, never for the undecided state. Returns true when this receipt
-- needs no further durability guarantee — durably appended, or already
-- acknowledged by a synchronous delivery — and false when it is still
-- undelivered with the durable append owed (a process death would lose it);
-- set_consent surfaces that as consent_outbox_persist_failed.
function Client:send_consent_decision(notice)
	local actor, kind = receipt_actor(self)
	local payload = {
		workspace_id = self.config.workspace_id,
		app_id = self.config.app_id,
		environment_id = self.config.environment_id,
		actor_identifier = actor,
		notice_version = notice and notice.notice_version,
		notice_locale = notice and notice.notice_locale,
		policy_version = notice and notice.policy_version,
		-- The actor's identity class, chosen by the same canonical
		-- selection as the actor itself. Persisted with the receipt and
		-- re-sent verbatim; it also drives the per-receipt dispatch
		-- credential and the parked predicate.
		kind = kind,
		categories = { analytics = self.consent_state == "granted" },
		-- The (stamp, seq) pair set_consent minted for THIS decision —
		-- shared with the identity record and any write-ahead denial
		-- marker, so the boot belt's strictly-newer comparison never trips
		-- over two clock reads (or two seq mints) of one decision. The seq
		-- is retention metadata like anonymous_id below: persisted with the
		-- receipt, never on the wire.
		decided_at = self.consent_decided_at or clock.iso_utc(),
		decision_seq = self.consent_decision_seq or 0,
		idempotency_key = id.uuid_v7(),
		-- Retention metadata, never sent on the wire: the decision-time
		-- anonymous id, so a later Mode B launch whose identity changed can
		-- recognize (and drop) an anon-keyed receipt its minted token could
		-- never send.
		anonymous_id = self.anonymous_id,
	}
	if self.consent_state == "denied_forced_minor" then
		-- The receipt itself records that this denial was band-forced,
		-- not chosen — the reason is the only difference from a plain denial.
		payload.reason = "denied_forced_minor"
	end
	-- ONE receipt, named as an append. The copy-to-avoid-aliasing dance this
	-- replaced existed because the mirror could alias the storage layer's
	-- shadow; the resolution hands out copies now, so there is nothing to alias
	-- and nothing for a call site to remember.
	local ok, reason, evicted = storage.append_consent_receipt(self.config, payload)
	self:record_outbox_op(ok, reason, evicted)
	local attempted = self:try_send_consent_outbox()
	if not attempted and not self.consent_send_in_flight then
		-- Never dispatched: no usable token yet (e.g. an async Mode B mint
		-- still in flight) or an open backoff window. The receipt stays
		-- durably retained and is retried at the next dispatch point
		-- (init/update/flush/shutdown) without another set_consent call.
		self.stats.consent_failed = self.stats.consent_failed + 1
		-- The analytics latch can name an unrelated validation/transport
		-- error. This undispatched receipt owns its own diagnostic.
		self.stats.last_consent_error = "token_unavailable"
	end
	-- Report on the CURRENT durability state, not the first write attempt:
	-- the dispatch path retries an owed write, so an append whose first write
	-- failed may already be durable by now. A failure is surfaced only when
	-- the record is still owed (dirty) AND this receipt is still awaiting
	-- delivery — a receipt the synchronous ack path already delivered and
	-- pruned has nothing left to lose (delivery is always attempted: the
	-- server-side record is the receipt's purpose; durability is the
	-- backstop for process death).
	if not self.consent_outbox_dirty then
		return true
	end
	for i = 1, #self.consent_outbox do
		if self.consent_outbox[i].idempotency_key == payload.idempotency_key then
			return false
		end
	end
	return true
end

-- Deliver the outbox serially, oldest dispatchable receipt first — one
-- receipt in flight at a time, so receipts arrive in DECISION ORDER (parked
-- receipts are skipped, which per-actor FIFO makes safe) and a
-- grant-then-deny can never settle deny-then-grant. Returns true when
-- nothing is dispatchable (empty, or every retained receipt is parked or
-- has no vouching credential) or a
-- dispatch was started (transport failures are counted inside the result
-- callback); false while delivery is blocked — a receipt already in flight,
-- an open backoff window, or no usable credential yet. The dispatch
-- credential is selected PER RECEIPT, most-vouching first: the minted
-- Mode B token whenever it vouches for the receipt's actor (the current
-- verified user, or the current anon the mint binds as its subject — so
-- current-anon grants stay deliverable in the dual configuration), the
-- publishable_key only for receipts the token cannot vouch for
-- (historic-anon actors) and in pure Mode A. Failure handling mirrors
-- the publish path: retryable outcomes keep the receipt for the next
-- dispatch point (a Retry-After or backoff paces the retry; a 401 under a
-- minted token re-mints and retries immediately), while terminal outcomes —
-- including a 401 on a dispatch that used the publishable key, whose static
-- credential cannot change — drop the receipt (surfaced through
-- diagnostics) rather than wedging every receipt queued behind it. A 401 is
-- classified by the credential the dispatch ACTUALLY USED: a
-- publishable-key 401 is terminal even in a dual-credential configuration,
-- and never invalidates the cached Mode B token.
function Client:try_send_consent_outbox()
	non_objection_recording.poll(self)
	-- A torn-down client dispatches nothing: a late async ack from a receipt
	-- that was in flight at shutdown() must not chain further /v1/consent
	-- traffic after the host tore the SDK down — the remaining durable
	-- receipts re-send at the next launch instead.
	if not self.initialized then
		return false
	end
	-- An owed durable write is retried on the same cadence as delivery.
	self:retry_consent_outbox_persist()
	local payload = self:next_dispatchable_receipt()
	if not payload then
		return true
	end
	-- NO explicit-flush carve-out here, unlike the events plane. The events
	-- gate is pacing — this SDK's politeness toward an endpoint that just
	-- failed — and a caller's intent may override it. This gate is ORDERING:
	-- an undispatched grant receipt must hold the event legs, or a post-grant
	-- event overtakes the grant on the wire and a strict-consent workspace
	-- suppresses it terminally. Correctness does not yield to caller intent,
	-- and the suite pins it either way (see the "dispatch-based, not
	-- window-based" case).
	if self:consent_dispatch_blocked() then
		return false
	end
	if payload.admission_basis then return non_objection_recording.send(self, payload) end
	local credential
	-- MOST-VOUCHING credential selection: the receipt rides the minted
	-- Mode B token whenever that token vouches for the receipt's ACTOR —
	-- the current verified user (a dispatchable user_verified receipt has
	-- already passed the vouching predicate), or the CURRENT anonymous id,
	-- which the mint binds as the token's subject — so in the dual
	-- token_provider + publishable_key configuration a current-anon receipt may
	-- carry a GRANT the publishable key terminally could not (the route
	-- accepts grants only from a credential bound to the actor). Only a
	-- receipt the token cannot vouch for falls back to the publishable key
	-- where one is configured: the HISTORIC-anon receipt, whose actor this
	-- session can no longer mint for — the key needs no mint and no
	-- identity gate and is the one credential that can still carry it (a
	-- historic-anon pure grant takes the documented terminal grant 403;
	-- the one-way anon-scope outcome) — and every anon receipt in pure
	-- Mode A, where no token exists.
	local used_publishable_key = self:receipt_uses_publishable_key(payload)
	if used_publishable_key then
		credential = self.config.publishable_key
	else
		if not self:can_publish() then
			return false
		end
		credential = self.token
	end
	local emit_kind = payload.grant_retry_at_ms ~= nil and payload.grant_emitted_kind
		or (payload.grant_retry_at_ms == nil and self.config.consent_kind_emission_enabled)
	local wire = {
		workspace_key = payload.workspace_id,
		app_key = payload.app_id,
		environment_key = payload.environment_id,
		actor_identifier = payload.actor_identifier,
		kind = emit_kind and payload.kind or nil,
		categories = payload.categories,
		decided_at = payload.decided_at,
		idempotency_key = payload.idempotency_key,
		reason = payload.reason,
		notice_version = payload.notice_version,
		notice_locale = payload.notice_locale,
		policy_version = payload.policy_version,
	}
	self.consent_send_in_flight = true
	self.consent_in_flight_key = payload.idempotency_key
	local dispatched = transport.send_consent(self.config, credential, wire,
		function(ok, err, unauthorized, retryable, response, retry_after_hint)
			self.consent_send_in_flight = false
			self.consent_in_flight_key = nil
			if ok then
				self.stats.consent_recorded = self.stats.consent_recorded + 1
				self.consent_retry_after_ms = nil
				self.consent_backoff_attempt = 0
				self.consent_deferral_armed_key = nil
				self.consent_auth_retried_key = nil
				self.consent_zero_retried_key = nil
				-- WITNESS HANDOFF: the prune below
				-- removes this receipt from the durable outbox — and while
				-- the standing denial's identity record AND marker writes
				-- are both still owed, a retained denial receipt may be the
				-- ONLY durable evidence a relaunch would read. Before
				-- consuming it, retry the write-ahead marker with the
				-- CURRENT decision's pair (storage may have healed since
				-- set_consent's attempt failed). Best-effort: a still-failed
				-- write keeps marker_pending armed, so shutdown() keeps
				-- refusing over the witness gap and its own retry path
				-- re-attempts both writes.
				if self.consent_denial_record_pending
					and self.consent_denial_marker_pending
					and consent_denied_state(self.consent_state)
					and type(payload.categories) == "table"
					and payload.categories.analytics == false then
					if storage.save_consent_denial_marker(self.config,
						denial_marker_payload(self, self.consent_state)) then
						self.consent_denial_marker_pending = false
					end
				end
				self:remove_consent_receipt(payload.idempotency_key)
				-- Chain the next retained receipt immediately (bounded by the
				-- outbox cap) so one healthy dispatch point drains the whole
				-- trail.
				self:try_send_consent_outbox()
				return
			end
			self.stats.consent_failed = self.stats.consent_failed + 1
			self.stats.last_consent_error = err
			if unauthorized and not used_publishable_key then
				-- Only the credential that failed is invalidated: a minted
				-- token is dropped for a fresh mint, while a publishable-key
				-- 401 must not clear a cached Mode B token that was never on
				-- this request.
				self.token = nil
				self.token_expires_at_ms = nil
			end
			if err == "http_403" and used_publishable_key and not payload.admission_basis
				and payload.kind == "anon" and payload.actor_identifier == self.anonymous_id
				and type(payload.categories) == "table" and payload.categories.analytics == true
				and storage.receipt_is_non_denial(payload)
				and self.consent_state == "granted"
				and not self.consent_unreadable_imposed and not self.consent_outbox_unreadable
				and is_anonymous_grant_refusal(response and response.response) then
				purchase.invalidate(self)
				local attempt = payload.grant_retry_attempt or 0
				local seconds = math.min(3600, 60 * (2 ^ attempt) * (1 + random.unit()))
				local hint = retry_after.seconds(response) or 0
				if hint > seconds then seconds = math.min(86400, hint) end
				local deadline = clock.unix_ms() + math.floor(seconds * 1000)
				local ok_defer, defer_reason = storage.defer_consent_grant(
					self.config, payload.idempotency_key, deadline, math.min(6, attempt + 1), emit_kind)
				if ok_defer or defer_reason == "consent_outbox_write_failed" then
					self:record_outbox_op(ok_defer, defer_reason)
					self.consent_held_grants[payload.idempotency_key] = true
					self.consent_backoff_attempt = 0
					self:try_send_consent_outbox()
					return
				end
			end
			if is_retryable_publish_failure(err, unauthorized, retryable,
				not used_publishable_key and self.config.token_provider ~= nil) then
				-- The receipt stays retained in the durable outbox for the
				-- next dispatch point. A 401 is an auth problem, not
				-- backpressure — never deferred (a minted-token dispatch
				-- re-mints and retries immediately); transport transients
				-- honor a Retry-After or back off so a dead endpoint is not
				-- hammered every tick.
				-- The receipt may have PARKED while its POST was in
				-- flight (identify() switched the vouched actor before
				-- the response landed): it settles retained but WITHOUT
				-- arming the plane deferral — the wait belongs to ITS
				-- retry sequence, and this receipt will not retry until
				-- a session vouches for its actor again; a fresh head
				-- behind it must not inherit the window.
				local still_retained = false
				for i = 1, #self.consent_outbox do
					if self.consent_outbox[i].idempotency_key == payload.idempotency_key then
						still_retained = true
						break
					end
				end
				if not still_retained then
					self:try_send_consent_outbox()
					return
				end
				if self:receipt_parked(payload) then
					return
				end
				if unauthorized then
					-- A minted-token 401. The comment above promises an
					-- immediate re-mint, and nothing delivered it: the
					-- receipt was retained and the token cleared, but no
					-- deadline was armed and no nudge given, so the retry
					-- inherited the batching cadence — fifteen seconds under
					-- the new default, on the plane whose timing must never
					-- depend on it.
					--
					-- Exactly the shape the event plane already handles, and
					-- bounded the same way: the FIRST 401 gets a one-shot
					-- wake, and a second for the same receipt means the fresh
					-- token did not help, so it paces on the backoff. Without
					-- that bound an endpoint answering 401 forever mints a
					-- token every frame.
					if self.consent_auth_retried_key == payload.idempotency_key then
						self:defer_consent_backoff()
						self.consent_deferral_armed_key = payload.idempotency_key
					else
						self.consent_auth_retried_key = payload.idempotency_key
						self:wake_pending_publish_work()
					end
				elseif retry_after_hint and retry_after_hint == 0 then
					-- An explicit "retry now" from the server. Falling through
					-- to the backoff turned the server's own zero into a
					-- one-second wait.
					--
					-- Bounded like the events plane's zero and like this
					-- plane's own 401: a SECOND zero for the same receipt
					-- means "retry now" is not working, and honouring it again
					-- costs a /v1/consent POST every frame. No superseded
					-- deadline to clear here, unlike the events plane — this
					-- plane has no explicit-flush carve-out at all
					-- (try_send_consent_outbox), so a live consent window
					-- would have refused this dispatch outright and there is
					-- no bypass that could have got past one.
					if self.consent_zero_retried_key == payload.idempotency_key then
						self:defer_consent_backoff()
						self.consent_deferral_armed_key = payload.idempotency_key
					else
						self.consent_zero_retried_key = payload.idempotency_key
						self:wake_pending_publish_work()
					end
				elseif retry_after_hint and retry_after_hint > 0 then
					self:defer_consent(retry_after_hint)
					self.consent_deferral_armed_key = payload.idempotency_key
				else
					self:defer_consent_backoff()
					self.consent_deferral_armed_key = payload.idempotency_key
				end
				return
			end
			-- Terminal: the server will never accept this payload (or the
			-- static publishable key can never authorize it). Drop it —
			-- surfaced through diagnostics — so the receipts queued behind it
			-- still deliver.
			self:remove_consent_receipt(payload.idempotency_key)
			self:diagnose({
				scope = "consent",
				status = "dropped",
				code = err,
			})
			self:try_send_consent_outbox()
		end)
	if not dispatched then
		-- The transport reported synchronously through the callback
		-- (http/json unavailable): the failure is already counted and the
		-- receipt retained per its retryability, so the dispatch counts as
		-- attempted either way.
		self.consent_send_in_flight = false
		self.consent_in_flight_key = nil
	end
	return true
end

-- ── offline event spool ───────────────────────────────────────────────────────
--
-- Envelopes the client could not deliver are persisted (see storage.lua) and
-- re-sent on a later launch through the normal publish machinery. Spooled
-- envelopes are stored and re-sent VERBATIM — the event_id and event_ts
-- stamped at track() time are never rebuilt or re-stamped, so the ingest
-- service can de-duplicate a re-send that raced an original delivery.
-- `spool_record` mirrors the persisted list and `spool_index` its event_ids,
-- so appends are de-duplicated and acknowledged batches are removed cheaply.

-- The experiments plane's two fact shapes on the analytics pipeline. Queue
-- items and wire envelopes both carry event_name, so one predicate serves
-- every surface.
local function is_experiment_fact(event)
	local name = type(event) == "table" and event.event_name or nil
	return name == "experiment_exposure" or name == "experiment_outcome"
end

-- Remove experiment facts from a batch IN PLACE and rebuild its cached wire
-- payload (the payload snapshots the envelopes at first attempt — a filtered
-- batch resending the unfiltered capture would defeat the purge). Returns
-- the number removed. `matches` narrows the removal (an age refusal's
-- per-experiment matcher); absent, every experiment fact goes.
local function filter_batch_facts(batch, matches)
	matches = matches or is_experiment_fact
	local kept = {}
	for i = 1, #batch do
		if not matches(batch[i]) then
			kept[#kept + 1] = batch[i]
		end
	end
	local removed = #batch - #kept
	if removed == 0 then
		return 0
	end
	for i = #batch, 1, -1 do
		batch[i] = nil
	end
	for i = 1, #kept do
		batch[i] = kept[i]
	end
	if batch.payload then
		if batch.spool_origin then
			-- Spool-origin batches carry the persisted envelopes verbatim
			-- as BOTH the array part and the payload: rebuild the payload
			-- from the filtered array (the envelopes must survive
			-- unrebuilt — event_id/event_ts round-trip intact).
			local envelopes = {}
			for i = 1, #kept do
				envelopes[i] = kept[i]
			end
			batch.payload = { events = envelopes }
		else
			-- Queue-origin batches rebuild lazily at the next dispatch
			-- (ensure_batch_payload); envelope.build is deterministic over
			-- the immutable event snapshots, so the kept envelopes are
			-- bit-identical to the first attempt's.
			batch.payload = nil
		end
	end
	return removed
end

-- A fact purge or withdrawal just emptied the restored spool chunks. A
-- deadline restored with them (or armed by their last attempt) belonged to
-- that work; with no restored chunk and no retained batch left, nothing it
-- was set for remains, so it is cleared, as it is for an emptied retained
-- batch (the consent-purge stale-deadline rule). Left armed, it would hold an
-- unrelated later event, even from an explicit flush(), for up to the
-- Retry-After cap. The withdrawal's own rewrite drops it from the durable
-- record; when that rewrite has nothing to withdraw, the caller drops it
-- with drop_cleared_spool_deadline. A batch on the wire keeps the deadline:
-- its settle decides. Returns true when the deadline was cleared.
function Client:clear_emptied_restore_deferral()
	if #self.spool_batches > 0 or self.in_flight_batch ~= nil then
		return false
	end
	self.publish_retry_after_ms = nil
	self.publish_server_retry_after_ms = nil
	self.publish_backoff_attempt = 0
	self.spool_retry_after_ms = nil
	return true
end

-- A withdrawal that cleared the restored deadline but found no durable fact
-- to withdraw: the restored facts had already left the record (a later
-- append evicted them at the caps), so no withdrawal write follows, and the
-- record keeps the deadline. Left there, the next launch restores it and
-- holds what the record kept. The record is rewritten without it, under the
-- append path's guards: never a disabled spool, a non-granted actor's, or one
-- whose purge is still owed (fail-closed). A failed write stays owed at
-- flush, persist and shutdown, even when no new envelopes need appending.
function Client:drop_cleared_spool_deadline()
	if self.spool_disk_deadline_ms ~= nil and self.spool_retry_after_ms == nil
		and self.config.spool_enabled and self.consent_state == "granted"
		and not self.spool_purge_pending then
		if not self:write_spool_record(self.spool_record) then
			self.spool_rewrite_pending = true
		end
	end
end

-- Purge experiment facts from every analytics pipeline surface. Invoked by
-- the experiments consumer when the real-subjects sentinel lands: the
-- withdrawn subject-fact keys ride these facts verbatim, and a fact that
-- ships after the platform flipped real subjects off keeps egressing what
-- the kill switch killed. SELECTIVE by event name — the host's events are
-- untouched (unlike the consent purge, which closes the whole plane).
-- Surfaces, in pipeline order: the memory queue (accepted facts below batch
-- size); the retained in-flight batch — only between attempts; a batch
-- actually ON THE WIRE is past recall (the consent purge's
-- publish-in-flight carve-out), and if that publish fails and retains, the
-- settle path filters it via experiment_purge_awaited; the in-memory spool
-- chunks awaiting re-send; and the durable spool record, converging through
-- the settled/rewrite machinery when the store is down. A failed rewrite
-- followed by process death before the retry lands re-sends those spooled
-- facts on the next launch — the documented storage-down-through-exit
-- residual family.
function Client:purge_experiment_facts()
	local purged = queue.remove_matching(self.queue, is_experiment_fact)
	if self.in_flight_batch then
		if self.publish_in_flight then
			self.experiment_purge_awaited = true
		else
			purged = purged + filter_batch_facts(self.in_flight_batch)
			if #self.in_flight_batch == 0 then
				self.in_flight_batch = nil
				-- The armed backpressure deferral belonged to the batch the
				-- purge just emptied — the consent-purge stale-deadline
				-- rule: leaving it would block the next granted batch for a
				-- window the server set for discarded work.
				self.publish_retry_after_ms = nil
				self.publish_server_retry_after_ms = nil
				self.publish_backoff_attempt = 0
				self.spool_retry_after_ms = nil
			end
		end
	end
	local deadline_cleared = false
	if #self.spool_batches > 0 then
		local kept_chunks = {}
		for i = 1, #self.spool_batches do
			local chunk = self.spool_batches[i]
			local kept = {}
			for j = 1, #chunk do
				if is_experiment_fact(chunk[j]) then
					purged = purged + 1
				else
					kept[#kept + 1] = chunk[j]
				end
			end
			if #kept > 0 then
				kept_chunks[#kept_chunks + 1] = kept
			end
		end
		self.spool_batches = kept_chunks
		deadline_cleared = self:clear_emptied_restore_deferral()
	end
	-- Durable spool: mark the fact envelopes settled — every successful
	-- write drops settled entries — and attempt the rewrite immediately; a
	-- failed write leaves spool_rewrite_pending for the normal retry
	-- cadence (flush/persist/shutdown dispatch points). The facts marked
	-- here are the durable shadows of copies already counted on the memory
	-- surfaces (or of prior-launch chunks counted above), so they do not
	-- bump the purged count again.
	local marked = false
	for i = 1, #self.spool_record do
		local env = self.spool_record[i]
		if is_experiment_fact(env) and type(env.event_id) == "string" then
			self.spool_settled[env.event_id] = true
			marked = true
		end
	end
	if marked and not self:write_spool_record(self.spool_record) then
		self.spool_rewrite_pending = true
		-- The withdrawn facts are still on disk: durable debt — the
		-- condemnation marker must not retire until a write lands.
		self.condemned_spool_pending = true
	end
	if deadline_cleared and not marked then
		self:drop_cleared_spool_deadline()
	end
	if purged > 0 then
		-- Terminal non-delivery by server mandate: counted like the
		-- consent purge counts its clears, never like a retryable sweep
		-- refusal.
		self.stats.dropped = self.stats.dropped + purged
	end
	self:owe_fact_key_prune()
	return purged
end

-- The facts of ONE experiment for ONE refused subject: an experiment fact
-- whose `experiment_key` prop is the refused key and whose `assignment_key`
-- prop is one of the subject's server-minted fact keys (`fact_keys`, a set).
-- With no known key NOTHING matches: the experiment key alone cannot tell
-- the refused subject's facts from another subject's (a re-minted subject's
-- predecessor, say), and those are legitimate. Queue items and wire
-- envelopes both carry props.
local function refused_fact_matcher(experiment_key, fact_keys)
	return function(event)
		if not is_experiment_fact(event) then
			return false
		end
		local props = event.props
		if type(props) ~= "table" or props.experiment_key ~= experiment_key then
			return false
		end
		return fact_keys ~= nil and fact_keys[props.assignment_key] == true
	end
end

-- True when a withdrawal still awaiting a publish's settle claims `event`.
local function withdrawal_awaited(awaited, event)
	if awaited then
		for i = 1, #awaited do
			if awaited[i](event) then
				return true
			end
		end
	end
	return false
end

-- Withdraw one experiment's facts for one refused subject from every
-- analytics pipeline surface. Invoked by the experiments consumer when an
-- `age_ineligible` refusal lands: the subject's owed applications for that
-- experiment are withdrawn, and facts already ACCEPTED into the pipeline
-- are owed applications too. The purge_experiment_facts surfaces, narrowed
-- to refused_fact_matcher: other experiments' facts and the host's events
-- are untouched. The memory queue; the retained in-flight batch — only
-- between attempts: a batch ON THE WIRE is past recall (the consent purge's
-- publish-in-flight carve-out), so its facts are neither counted as
-- withdrawn nor re-sent — a retained failure is filtered at settle and a
-- pre-settle persist/shutdown snapshot leaves them out
-- (experiment_withdrawals_awaited); the loaded spool chunks; and the
-- durable spool record, converging through the settled/rewrite machinery
-- when the store is down (the storage-down-through-exit residual family, as
-- for the sentinel purge). Returns the number withdrawn.
function Client:withdraw_experiment_facts(experiment_key, fact_keys, durable_witness)
	local matches = refused_fact_matcher(experiment_key, fact_keys)
	local withdrawn = queue.remove_matching(self.queue, matches)
	if self.in_flight_batch then
		if self.publish_in_flight then
			local awaited = self.experiment_withdrawals_awaited or {}
			awaited[#awaited + 1] = matches
			self.experiment_withdrawals_awaited = awaited
		else
			withdrawn = withdrawn + filter_batch_facts(self.in_flight_batch, matches)
			if #self.in_flight_batch == 0 then
				self.in_flight_batch = nil
				-- The emptied batch's deferral is stale (the purge's rule).
				self.publish_retry_after_ms = nil
				self.publish_server_retry_after_ms = nil
				self.publish_backoff_attempt = 0
				self.spool_retry_after_ms = nil
			end
		end
	end
	local deadline_cleared = false
	if #self.spool_batches > 0 then
		local kept_chunks = {}
		for i = 1, #self.spool_batches do
			local chunk = self.spool_batches[i]
			local kept = {}
			for j = 1, #chunk do
				if matches(chunk[j]) then
					withdrawn = withdrawn + 1
				else
					kept[#kept + 1] = chunk[j]
				end
			end
			if #kept > 0 then
				kept_chunks[#kept_chunks + 1] = kept
			end
		end
		self.spool_batches = kept_chunks
		deadline_cleared = self:clear_emptied_restore_deferral()
	end
	-- Durable spool: the durable shadows of copies counted above, or of a
	-- drop-time capture, or of a persist() snapshot taken before the
	-- refusal — marked settled and rewritten away, never counted again.
	local marked = {}
	for i = 1, #self.spool_record do
		local env = self.spool_record[i]
		if matches(env) and type(env.event_id) == "string" then
			self.spool_settled[env.event_id] = true
			marked[#marked + 1] = env
		end
	end
	if #marked > 0 and not self:write_spool_record(self.spool_record) then
		self.spool_rewrite_pending = true
		-- The withdrawn copies are still on disk, and the settled marks
		-- that keep them from re-sending die with the process: owe them
		-- durably, so an exit before a later write lands does not replay
		-- them at the next launch.
		-- A rollback launch already has the declaration witness in the
		-- existing clear record. Keep using it instead of creating an
		-- experimental debt file while the feature is disabled.
		if durable_witness then self.declaration_spool_pending = true
		else self:owe_withdrawn_facts(marked) end
	end
	if deadline_cleared and #marked == 0 then
		self:drop_cleared_spool_deadline()
	end
	if withdrawn > 0 then
		self.stats.dropped = self.stats.dropped + withdrawn
	end
	return withdrawn
end

-- The subject-fact keys (`assignment_key` props) that ONE experiment's facts
-- still live on this pipeline carry, as a set — the liveness question of the
-- experiments fact-key history, asked over the withdrawal's surfaces: the
-- memory queue; the in-flight batch, retained between attempts or ON THE
-- WIRE (a batch on the wire stays live until its settle, facts an age
-- refusal could not recall from it — experiment_withdrawals_awaited —
-- included); the loaded spool chunks; and the durable spool mirror, less the
-- entries already settled (acknowledged or withdrawn, their removal rewrite
-- still owed). Emission is synchronous, so no fact is ever between surfaces.
-- The experiments consumer adds its own owed snapshots.
function Client:live_experiment_fact_keys(experiment_key)
	local live = {}
	local function note(event)
		if is_experiment_fact(event) and type(event.props) == "table"
			and event.props.experiment_key == experiment_key
			and type(event.props.assignment_key) == "string" then
			live[event.props.assignment_key] = true
		end
	end
	for i = 1, #self.queue.items do
		note(self.queue.items[i])
	end
	local batch = self.in_flight_batch or {}
	for i = 1, #batch do
		note(batch[i])
	end
	for i = 1, #self.spool_batches do
		local chunk = self.spool_batches[i]
		for j = 1, #chunk do
			note(chunk[j])
		end
	end
	for i = 1, #self.spool_record do
		local env = self.spool_record[i]
		if type(env) == "table" and not self.spool_settled[env.event_id] then
			note(env)
		end
	end
	return live
end

-- Retire declaration witnesses only after their actual durable references settle.
function Client:prune_declaration_markers()
	if self.experiments or not self.declaration_prune_pending then return end
	if self.declaration_spool_pending or self.withdrawn_debt_save_owed or self.spool_purge_pending then return end
	local records, changed = experiments_mod.settled_declarations(self.config, function(key)
		return self:live_experiment_fact_keys(key)
	end)
	if not records then return end
	self.declaration_prune_owed = changed and not storage.save_experiment_declarations(self.config, records) or false
	self.declaration_prune_pending = next(records) ~= nil or self.declaration_prune_owed
end

-- A publish settled: drop history keys no fact carries any more.
function Client:prune_fact_key_history()
	self:prune_declaration_markers()
	if self.experiments then
		self.experiments:prune_fact_key_history()
	end
end

-- Facts just left the pipeline outside a settle (cap eviction, a purge): the
-- experiments fact-key history prunes on the next tick, not mid-operation.
function Client:owe_fact_key_prune()
	if self.experiments then
		self.experiments.fact_key_prune_owed = true
	end
end

-- Durably capture ONE experiment fact straight into the spool, bypassing the
-- memory queue. Invoked by the experiments consumer when a durable entry
-- DROP lands while that entry's exposure is still owed in memory: the delete
-- removes the only persisted source the fact could re-arm from, so a process
-- KILL before the next sweep/persist would lose it — the spool copy makes a
-- relaunch replay it. NARROW by contract: only drop-time capture — owed
-- facts whose entries live on stay memory-only until the ordinary
-- dispatch-point captures (persist/shutdown/failed publish). The snapshot
-- stays armed in memory afterwards: the live process still emits it through
-- the normal sweep, and the deterministic event_id makes the pair collapse —
-- a successful publish acks the spool copy away, a replayed copy after a
-- kill dedups server-side. Fails (false) without a durable write when the
-- spool is disabled, consent is not granted, storage is down (the
-- storage-down-through-exit residual), or no session identity exists to
-- stamp — a background capture must not lazily open a session any more than
-- the background sweep may.
function Client:capture_experiment_fact(event_name, props, event_id, overrides)
	if not self.initialized or self.consent_state ~= "granted" then
		return false
	end
	overrides = overrides or {}
	-- A background capture may keep its arm-time session, but may not borrow
	-- one whose deadline passed. Like capture after an end, refuse without
	-- opening a replacement; the live owed snapshot remains for its sweep.
	if not overrides.session_id and self:session_deadline() then
		return false
	end
	-- The CURRENT session only: an ended session is not one to capture into.
	local session_id = overrides.session_id
		or (self.session_active and self.session_id or nil)
	if type(session_id) ~= "string" or session_id == "" then
		session_id = nil
		-- Mirror the enqueue path's source-conditional session rule: a
		-- backend-source client legitimately ships sessionless envelopes
		-- (enqueue never lazily opens a session for it), so its drop-time
		-- capture must not refuse for lacking one — a backend owed fact
		-- behind a full queue would otherwise die with the entry on a
		-- kill. Every OTHER source still requires a session identity: a
		-- background capture opens no phantom session.
		if self.config.source ~= "backend" then
			return false
		end
	end
	local stream = self:sequence_stream()
	local props_snapshot = copy_table(props, "invalid_props")
	local event = {
		event_id = event_id,
		event_name = utf8.repair(event_name),
		event_ts = overrides.event_ts or clock.iso_utc(),
		user_id = nil,
		anonymous_id = overrides.anonymous_id or self.anonymous_id,
		session_id = session_id,
		session_sequence = stream.sequence + 1,
		props = props_snapshot,
		sealed_fact = overrides.sealed_fact,
		context = nil,
	}
	local admission_err = envelope.admission_error(self.config, self, event)
	-- Capture never retires its pending source fact; the eventual sweep owns
	-- terminal loss accounting, even if this durable-copy attempt cannot fit.
	if admission_err then return self:_record_refusal(admission_err, { retryable = true }) end
	stream.sequence = event.session_sequence
	self:mirror_session()
	self:register_delivery(event)
	local built = envelope.build(self.config, self, event)
	self.delivery_clocks[event.event_id] = analytics_retry.get(event)
	return self:spool_envelopes({ built })
end

-- True while envelopes loaded from a previous launch still await re-send.
function Client:spool_pending()
	return #self.spool_batches > 0
end

-- Build (once) and return the batch's wire payload. A retained batch keeps its
-- payload so retries and the spool always carry the exact envelopes of the
-- first attempt.
function Client:ensure_batch_payload(batch)
	if not batch.payload then
		local envelopes = {}
		for i, event in ipairs(batch) do
			envelopes[i] = envelope.build(self.config, self, event)
			self.delivery_clocks[event.event_id] = analytics_retry.get(event)
		end
		batch.payload = { events = envelopes }
	end
	return batch.payload
end

-- The append path's view of `spool_record`: per-entry size estimates and their
-- running total, so appending one envelope does not re-measure the backlog.
--
-- ⚠ THE IDENTITY CHECK IS THE INVARIANT. A state is trusted only while its
-- `events` IS the mirror table -- not a copy, the same table. Anything that
-- replaces spool_record wholesale therefore invalidates the state whether or
-- not it remembered to say so, and the cost of forgetting is one rebuild
-- rather than an admission decided against a record that no longer exists.
function Client:spool_state_for_record()
	local state = self.spool_state
	if state and state.events == self.spool_record then
		return state
	end
	state = storage.spool_state_for(self.spool_record)
	self.spool_record = state.events
	self.spool_state = state
	return state
end

-- Replace the persisted spool with `events` and refresh the client mirror
-- from what storage actually kept after cap eviction. Every write drops the
-- entries marked settled (acknowledged/terminally rejected but whose earlier
-- removal rewrite failed), so any successful write doubles as the deferred
-- removal; the record also carries the current backpressure deadline.
function Client:write_spool_record(events)
	local target = {}
	for i = 1, #events do
		local event = events[i]
		if type(event) == "table" and not self.spool_settled[event.event_id] then
			target[#target + 1] = event
		end
	end
	local saved = storage.save_spool(self.config, target,
		self.config.spool_max_events, self.config.spool_max_bytes, self.spool_retry_after_ms)
	if not saved then
		self.stats.spool_persist_failed = self.stats.spool_persist_failed + 1
		if next(self.spool_settled) ~= nil then
			-- The settled entries are still on disk: keep them marked and
			-- retry the rewrite at the next dispatch point.
			self.spool_rewrite_pending = true
		end
		return false
	end
	if #target > #saved then
		self.stats.spool_evicted = self.stats.spool_evicted + (#target - #saved)
		self:owe_fact_key_prune()
	end
	self.spool_record = saved
	-- The derived append state describes the PREVIOUS record. Dropping it
	-- here is belt; the identity check in spool_state_for_record is braces,
	-- so a future assignment site that forgets this costs a rebuild rather
	-- than an answer taken from a state that is not this record's.
	self.spool_state = nil
	self.spool_index = {}
	for i = 1, #saved do
		self.spool_index[saved[i].event_id] = true
	end
	self.spool_settled = {}
	self.spool_rewrite_pending = false
	self.declaration_spool_pending = false
	-- The whole file was just rewritten from the filtered state: no
	-- condemned content can remain on disk.
	self.condemned_spool_pending = false
	-- Nor any withdrawn copy: the age-withdrawal debt is spent.
	self:spend_withdrawn_facts()
	self.spool_disk_deadline_ms = self.spool_retry_after_ms
	return true
end

-- Owe the withdrawn spool copies `envelopes` durably (the age-withdrawal
-- debt): merged into the debt this process already holds, and written to the
-- debt file. A failed debt write is retried with the spool rewrite; both
-- failing through an exit is the storage-down residual.
function Client:owe_withdrawn_facts(envelopes)
	local debt = self.withdrawn_fact_debt or {}
	for i = 1, #envelopes do
		local env = envelopes[i]
		debt[env.event_id] = type(env.event_ts) == "string" and env.event_ts or ""
	end
	self.withdrawn_fact_debt = debt
	-- New withdrawn copies revoke an older proof that the debt was spent.
	self.withdrawn_debt_clear_owed = false
	self.withdrawn_debt_save_owed = not storage.save_withdrawn_facts(self.config, debt)
end

-- A spool write landed, so the file no longer holds any withdrawn copy: clear
-- the debt file. A failed clear stays owed at dispatch and snapshot points,
-- independently of whether another spool write or purge is needed.
function Client:spend_withdrawn_facts()
	if self.withdrawn_fact_debt == nil then
		return
	end
	self.withdrawn_debt_clear_owed = not storage.clear_withdrawn_facts(self.config)
	if not self.withdrawn_debt_clear_owed then
		self.withdrawn_fact_debt = nil
		self.withdrawn_debt_save_owed = false
	end
end

-- A spool purge landed, so no withdrawn copy remains for the debt to name:
-- its event ids and timestamps go with the spool. The debt file is cleared
-- when this process holds a debt or one is on disk, an unreadable one
-- included; with neither, no file is created. A failed clear keeps the debt
-- like a failed spend does.
function Client:purge_withdrawn_facts()
	if self.withdrawn_fact_debt == nil then
		local debt, miss = storage.load_withdrawn_facts(self.config)
		if debt == nil and miss ~= "unreadable" then
			return
		end
		self.withdrawn_fact_debt = debt or {}
	end
	self:spend_withdrawn_facts()
end

-- Retry a denied/disabled purge that could not land. While the purge is owed
-- the spool is fail-closed (nothing appended, loaded, or re-sent). Invoked on
-- the flush cadence (update-driven), from persist()/shutdown(), and before
-- any append.
function Client:retry_spool_purge()
	if self.withdrawn_debt_clear_owed then self:spend_withdrawn_facts() end
	storage.settle_non_objection(self.config)
	if not self.spool_purge_pending then
		return true
	end
	if storage.clear_spool(self.config) then
		self.spool_purge_pending = false
		-- Nothing can be owed beneath a completed purge.
		self.spool_settled = {}
		self.spool_rewrite_pending = false
		self.declaration_spool_pending = false
		self.spool_disk_deadline_ms = nil
		-- The emptied spool also settles any condemnation debt: an empty
		-- durable record proves cleanliness exactly like a successful
		-- whole-file write proves it, so the fail-closed marker may retire
		-- once the record side settles.
		self.condemned_spool_pending = false
		-- And the age-withdrawal debt goes with the spool.
		self:purge_withdrawn_facts()
		return true
	end
	return false
end

-- Retry settled-entry removals and cleared deadlines. A failed write leaves
-- the mirror unchanged; the next write filters settled entries and carries
-- the current deadline, without waiting for a new append or a relaunch.
function Client:retry_spool_rewrite()
	if not self.spool_rewrite_pending then
		return true
	end
	if self.withdrawn_debt_save_owed and self.withdrawn_fact_debt ~= nil then
		-- The debt write failed with the rewrite: it goes first, so the
		-- withdrawn copies are owed durably while the rewrite still fails.
		self.withdrawn_debt_save_owed = not storage.save_withdrawn_facts(
			self.config, self.withdrawn_fact_debt)
	end
	return self:write_spool_record(self.spool_record)
end

-- Append envelopes to the durable spool, skipping any already persisted — so
-- a batch that fails transiently more than once is spooled exactly once, and a
-- re-loaded spool batch is never appended again. Returns true when everything
-- new is durably recorded (vacuously true when nothing new).
function Client:spool_envelopes(envelopes)
	if not self.config.spool_enabled or not self:analytics_admitted() then
		return false
	end
	-- Fail-closed while a purge of the record is owed: retry it first, and
	-- never append to (or resurrect) a record that must be cleared.
	if self.spool_purge_pending and not self:retry_spool_purge() then
		return false
	end
	local fresh = {}
	local seen = {}
	local replaced = false
	for i = 1, #envelopes do
		local env = envelopes[i]
		local event_id = type(env) == "table" and env.event_id or nil
		if type(event_id) == "string" and event_id ~= "" then
			if self.spool_settled[event_id] then
				-- A replacement fact re-derived a deterministic id whose
				-- prior copy a sentinel purge condemned while the removal
				-- rewrite is still owed: capturing the replacement
				-- RE-LEGITIMIZES the id — clear the settled mark — and
				-- the stored envelope is ALWAYS overwritten with the
				-- replacement's bytes. The pre-sentinel copy can differ
				-- in props (a reissued subject-fact key: the withdrawn
				-- key must never resend) OR only in identity fields — and
				-- the identity matters just as much: the old copy carries
				-- a PRE-sentinel event_ts, which the relaunch's stamp
				-- partition would drop as withdrawn while this capture
				-- had reported the fact durable. The replacement's
				-- post-sentinel identity is the durable form, full stop.
				-- The write below must land (else the deferred-rewrite
				-- machinery converges the mirror and the capture reports
				-- not-yet-durable). Where a condemnation marker survives
				-- to the next launch, the scope-gated stamp partition
				-- governs every spooled fact equally. (An acked-but-
				-- unrewritten published id re-captured this way just
				-- resurrects a delivered envelope with fresher identity;
				-- the deterministic id collapses the re-send server-side.)
				self.spool_settled[event_id] = nil
				if self.spool_index[event_id] then
					for j = 1, #self.spool_record do
						local stored = self.spool_record[j]
						if type(stored) == "table"
							and stored.event_id == event_id then
							self.spool_record[j] = env
							replaced = true
							break
						end
					end
				end
			end
			if not self.spool_index[event_id] and not seen[event_id] then
				seen[event_id] = true
				fresh[#fresh + 1] = env
			end
		end
	end
	if #fresh == 0 and not replaced then
		return self:report_spool_capture(envelopes, {})
	end
	-- ⚠ THE APPEND PATH, AND WHY IT IS NARROW. Appending one envelope used to
	-- copy the whole record, re-estimate every entry in it (json.encode per
	-- envelope on real Defold), and rebuild the id index over the result --
	-- 437.6 envelopes re-measured per appended envelope at the default caps.
	--
	-- This handles the CLEAN STEADY STATE only: nothing settled awaiting a
	-- removal rewrite, nothing replaced in place, no rewrite or condemnation
	-- owed. Every one of those cases is a thing the whole-record rewrite
	-- establishes, and re-establishing them on a second mutation path is how
	-- a fast path becomes a source of quiet disagreement. They fall through
	-- to the rewrite below, which is unchanged.
	if not replaced
		and next(self.spool_settled) == nil
		and not self.spool_rewrite_pending
		and not self.condemned_spool_pending then
		local state = self:spool_state_for_record()
		local evicted = storage.spool_admit(state, fresh,
			self.config.spool_max_events, self.config.spool_max_bytes)
		local saved, shed = storage.write_spool_state(self.config, state,
			self.spool_retry_after_ms)
		if not saved then
			self.stats.spool_persist_failed = self.stats.spool_persist_failed + 1
			-- ⚠ NOTHING LANDED, SO THE DISK STILL HOLDS THE PRE-APPEND
			-- RECORD -- and admission had already mutated the mirror in
			-- place. Undo it, so the mirror describes the file again. The
			-- id index is untouched here on purpose: it is only updated
			-- after a write succeeds, so it is already pre-append.
			storage.spool_restore(state, fresh, evicted)
			return false
		end
		-- ⚠ ADDS BEFORE ERASES. An envelope of this batch can be evicted on
		-- arrival (it is admitted, then the caps push it straight back out),
		-- and it appears in BOTH lists. Erasing first would leave it marked
		-- present -- the same ordering bug the Godot port hit, where a batch
		-- member evicted on arrival stayed in the index and was never
		-- re-captured.
		for i = 1, #fresh do
			self.spool_index[fresh[i].event_id] = true
		end
		for i = 1, #evicted do
			self.spool_index[evicted[i].event_id] = nil
		end
		for i = 1, #shed do
			self.spool_index[shed[i].event_id] = nil
		end
		self.spool_record = saved
		self.stats.spool_evicted = self.stats.spool_evicted + #evicted + #shed
		if #evicted + #shed > 0 then
			self:owe_fact_key_prune()
		end
		self.spool_disk_deadline_ms = self.spool_retry_after_ms
		return self:report_spool_capture(envelopes, fresh)
	end
	local combined = {}
	for i = 1, #self.spool_record do
		combined[#combined + 1] = self.spool_record[i]
	end
	for i = 1, #fresh do
		combined[#combined + 1] = fresh[i]
	end
	if not self:write_spool_record(combined) then
		if replaced then
			-- The disk still carries the superseded (withdrawn-key) bytes
			-- while the mirror holds the replacement: converge through the
			-- deferred-rewrite machinery at the next dispatch point.
			self.spool_rewrite_pending = true
		end
		return false
	end
	return self:report_spool_capture(envelopes, fresh)
end

-- What a spool write actually captured, for both the append path and the
-- whole-record rewrite. ⚠ ONE IMPLEMENTATION ON PURPOSE: this is where the
-- durability contract is decided, and a second copy alongside the append path
-- would be a second place for it to drift from the one callers rely on.
--
-- Cap eviction may have discarded envelopes: the caps evict oldest-first
-- across the whole record, and once the older entries are gone the eviction
-- reaches into the batch being appended. Evicting entries this call was NOT
-- asked to persist is the documented FIFO; but ANY envelope of THIS request
-- that is absent from the saved record was not captured — whether it entered
-- as fresh, sat at its original position as an in-place replacement (the
-- resurrect path), or was ALREADY persisted by an earlier write and just got
-- pushed out by this very append (a persist() remnant whose older half this
-- write evicted while "succeeding"). Count the new survivors for the stat,
-- then verify the whole requested set, so a durability-dependent caller
-- (shutdown/persist) never claims a remnant safe on the strength of a write
-- that evicted part of it.
function Client:report_spool_capture(envelopes, fresh)
	local survivors = 0
	for i = 1, #fresh do
		if self.spool_index[fresh[i].event_id] then
			survivors = survivors + 1
		end
	end
	self.stats.spooled = self.stats.spooled + survivors
	for i = 1, #envelopes do
		local env = envelopes[i]
		local event_id = type(env) == "table" and env.event_id or nil
		if type(event_id) == "string" and event_id ~= ""
			and not self.spool_index[event_id] then
			return false
		end
	end
	return true
end

-- Ack-based removal: once the server acknowledged a batch (2xx) — or the batch
-- was terminally rejected — its envelopes leave the persisted spool, keyed by
-- their stable event_id. Returns how many entries the batch settled.
function Client:clear_spooled_batch(events)
	if next(self.spool_index) == nil then
		return 0
	end
	local payload = events.payload
	local sent = payload and payload.events or nil
	if type(sent) ~= "table" then
		return 0
	end
	local remove = nil
	local count = 0
	for i = 1, #sent do
		local env = sent[i]
		local event_id = type(env) == "table" and env.event_id or nil
		if event_id and self.spool_index[event_id] then
			remove = remove or {}
			remove[event_id] = true
			count = count + 1
		end
	end
	if not remove then
		return 0
	end
	-- Mark the entries settled, then rewrite the record without them. When
	-- the rewrite fails, the mirror keeps the entries and the removal stays
	-- pending: it is retried at the next dispatch point (and any later
	-- successful write settles it via write_spool_record's filter), so the
	-- disk converges as soon as storage recovers. Should the app relaunch
	-- first, the re-sent envelopes are de-duplicated by the ingest service on
	-- their event_id — but convergence does not depend on that: the retried
	-- rewrite is what removes them.
	for event_id in pairs(remove) do
		self.spool_settled[event_id] = true
	end
	self:write_spool_record(self.spool_record)
	return count
end

-- Persist every not-yet-acknowledged envelope: the retained/in-flight batch,
-- the queued events, and any extra already-built envelopes the caller must
-- capture in the SAME write (persist()'s still-owed summaries) — one write,
-- because a second append onto a near-full spool can evict what the first
-- one just captured (oldest-first) while only the second write's own batch
-- gets survivor-checked. (Loaded spool chunks are already persisted; the
-- append de-duplicates by event_id either way.) Returns true only when the
-- whole undelivered remnant is DURABLY recorded — a memory-only fallback
-- write or a remnant partially evicted by the caps does not qualify.
function Client:spool_undelivered(extra_envelopes)
	if not self.config.spool_enabled or not self:analytics_admitted() then
		return false
	end
	-- The in-memory fallback (hosts without the save-file API) keeps the
	-- in-process spool behavior working, but it dies with the process: a
	-- teardown or snapshot must never report those events as safe on disk.
	if not storage.spool_is_durable(self.config) then
		return false
	end
	local envelopes = {}
	if self.in_flight_batch then
		local payload = self:ensure_batch_payload(self.in_flight_batch)
		for i = 1, #payload.events do
			local env = payload.events[i]
			-- A sentinel purge that found this batch ON THE WIRE could not
			-- touch it (past recall) — the settle callback filters it at
			-- retention. But a persist/shutdown snapshot BEFORE the settle
			-- must not capture the withdrawn facts into the durable spool:
			-- a crash pre-settle would replay them at the next launch. The
			-- QUEUE part below is deliberately unfiltered — facts there
			-- postdate the purge (a flip-back re-exposure) and are
			-- legitimate. An age refusal's withdrawal that found the batch
			-- on the wire is held out the same way, for its facts only.
			if not (self.experiment_purge_awaited and is_experiment_fact(env))
				and not withdrawal_awaited(self.experiment_withdrawals_awaited, env) then
				envelopes[#envelopes + 1] = env
			end
		end
	end
	for i = 1, #self.queue.items do
		envelopes[#envelopes + 1] = envelope.build(self.config, self, self.queue.items[i])
	end
	if extra_envelopes then
		for i = 1, #extra_envelopes do
			envelopes[#envelopes + 1] = extra_envelopes[i]
		end
	end
	lifecycle.add_waiting(self, envelopes)
	return self:spool_envelopes(envelopes)
end

-- Snapshot every undelivered event into the durable spool while the client
-- keeps running — intended for a host window focus-lost/iconify listener, so
-- an app kill right after cannot lose the tail. Nothing is sent here, and the
-- events stay queued for normal delivery; a later acknowledged publish removes
-- its entries from the spool (ack-based, keyed by event_id).
function Client:persist()
	if not self.initialized then
		return false, "shutdown"
	end
	-- An owed durable consent-outbox write shares the snapshot moment: persist
	-- is the host's "the app may die now" signal, and the consent outbox is
	-- independent of event spooling — so this retry runs BEFORE the
	-- spool-disabled return below, or a spool-less configuration could never
	-- recover a failed receipt write from its focus-loss listener.
	-- Best-effort — the persist result stays about the EVENT snapshot.
	self:retry_consent_outbox_persist()
	if self.experiments then
		-- Owed durable experiment syncs share the snapshot moment too, and
		-- like the consent outbox they are independent of event spooling
		-- (consent-independent local disk state): a kill drop or refresh
		-- write still owed when the OS kills the app would leave a revoked
		-- assignment as reload truth. Retried before the spool gates below
		-- so even a spool-less configuration converges its cache here.
		self.experiments:retry_durable_sync()
	end
	-- A spent debt clear is independent of the disabled/denied snapshot gates.
	if self.withdrawn_debt_clear_owed then self:spend_withdrawn_facts() end
	if not self.config.spool_enabled then
		return false, "spool_disabled"
	end
	-- A pending denied/disabled purge takes priority over any snapshot: retry
	-- it, and report it while the spool stays fail-closed.
	if not self:retry_spool_purge() then
		return false, "spool_purge_failed"
	end
	if not self:analytics_admitted() then
		-- Without either admission basis there is nothing spoolable. Owed
		-- cache sync is consent-independent state that still needs reporting.
		if self.declaration_prune_owed or (self.experiments and self.experiments:has_owed_durable_sync()) then
			return false, "experiments_pending"
		end
		return true
	end
	if self.experiments then
		-- Owed exposure facts join the snapshot: the sweep is their normal
		-- emission (they enter the queue, stay queued for regular delivery,
		-- and ride the spool capture below — ack-based removal applies as
		-- to any spooled event). A fact the full queue still refuses stays
		-- owed and is reported below.
		self.experiments:sweep_owed()
	end
	-- Owed summaries join the snapshot too: their sampler windows are
	-- already consumed into the built events, so a process death after this
	-- persist would lose them even with the queue tail captured below.
	-- Enqueue what fits (owed-first, envelopes preserved — the same drain
	-- the flush cadence runs) so it rides the queue capture; an entry the
	-- still-full queue refuses joins the SAME durable write as the
	-- queue/in-flight remnant — ONE write, sized against the caps as a
	-- whole, because a separate second append could evict the just-captured
	-- tail (oldest-first) while its own survivor check still reported
	-- success — and stays owed in memory for normal delivery. The spool
	-- copy is crash insurance only: the event_id keeps the capture
	-- idempotent across repeated persists, the eventual acknowledged
	-- publish removes it (ack-based, like any persisted copy), and a
	-- relaunch re-sends it verbatim. When the whole remnant does not fit
	-- the caps, NOTHING is claimed durable — spool_persist_failed reports
	-- the truth instead of a partially evicted capture.
	local owed_direct = nil
	if #self.owed_summaries > 0 then
		local owed = self.owed_summaries
		self.owed_summaries = {}
		for i = 1, #owed do
			local entry = owed[i]
			local ok, err = self:enqueue_owed_summary(entry)
			if not ok and err == "queue_full" then
				self.owed_summaries[#self.owed_summaries + 1] = entry
				owed_direct = owed_direct or {}
				owed_direct[#owed_direct + 1] =
					envelope.build(self.config, self, entry.event)
			end
		end
	end
	-- Gameplay sums and starts that wait join it in the same way. During a close
	-- they keep out of the queue: its rounds send them (drain_waiting_gameplay).
	if not self.closing then lifecycle.flush_resources(self) end
	if not self:spool_undelivered(owed_direct) or not self:retry_spool_rewrite() then
		return false, "spool_persist_failed"
	end
	if self.experiments then self.experiments:prune_declaration_markers()
	else self:prune_declaration_markers() end
	if self.declaration_prune_owed or (self.experiments and (self.experiments:has_owed_exposures()
		or self.experiments:has_owed_durable_sync())) then
		-- Something owed was NOT captured (a full queue denied a swept
		-- fact, or the cache write is still failing): an OS kill right
		-- now would lose it, so the app-may-die snapshot must not claim
		-- safety. The host's recourse is a flush() and another persist().
		return false, "experiments_pending"
	end
	return true
end

-- Filter individual members, retaining the original IDs and payloads of
-- eligible siblings. The age object also suppresses duplicate accounting when
-- a persist snapshot and a queued copy refer to the same event.
function Client:register_delivery(event)
	analytics_retry.start(event, self.delivery_clocks[event.event_id])
	self.delivery_clocks[event.event_id] = analytics_retry.get(event)
end

function Client:expire_delivery_batch(events)
	local expired, now = {}, clock.unix_ms()
	for _, event in ipairs(events) do
		if analytics_retry.expired(event, now) then
			expired[#expired + 1] = event
			local age = analytics_retry.get(event)
			if not age or not age.expired then
				if age then age.expired = true end
				self.stats.spool_expired = self.stats.spool_expired + 1
				self.stats.dropped = self.stats.dropped + 1
				self:diagnose({ scope = "spool", status = "dropped", code = "spool_expired", event_id = event.event_id })
			end
		end
	end
	if #expired > 0 then
		filter_batch_facts(events, function(event) return analytics_retry.expired(event, now) end)
		self:clear_spooled_batch({ payload = { events = expired } })
	end
	return #expired
end

function Client:start_publish_batch(automatic)
	if self.publish_in_flight or not self.in_flight_batch or #self.in_flight_batch == 0 then
		return true, false, true
	end
	-- Backpressure: a 429 Retry-After (or backoff) deferral is still in effect.
	-- Hold the batch (it stays retained in in_flight_batch) and report
	-- not-dispatched so flush returns without republishing before the deadline.
	--
	-- WHOSE deadline it is decides whether an explicit flush honours it.
	--
	-- A SERVER-sent Retry-After binds everyone: the server told us to wait,
	-- and a caller's intent does not override that
	-- (test_retry_after_defers_next_publish pins exactly this).
	--
	-- Our OWN backoff does not bind an explicit caller. It is this client's
	-- politeness toward an endpoint that just failed, and it paces the
	-- AUTOMATIC retries update() drives; a host calling flush() or shutdown()
	-- has said what it wants. The suite is full of hosts doing precisely that
	-- — "must keep the singleton alive for a host retry loop" — and until the
	-- pacing change the distinction never had to be drawn, because the first hint-less
	-- failure armed no deadline at all and an immediate caller retry went
	-- straight out. Now that it arms one, the two cases have to be told
	-- apart rather than collapsed in either direction.
	--
	-- A bypass OWED to an explicit caller whose attempt was stopped by an
	-- asynchronous mint counts as that caller's own attempt: the continuation
	-- is nominally automatic, but it exists only because the host called
	-- flush(). Consumed here whether or not a deadline is live — the attempt
	-- the caller asked for is happening now, and a bypass left standing would
	-- outrank some unrelated future window.
	local refused = self:publish_dispatch_deferred(automatic)
	self.publish_bypass_owed = false
	if refused then
		return false, false, false
	end
	local events = self.in_flight_batch
	self:expire_delivery_batch(events)
	if #events == 0 then self.in_flight_batch = nil; return true, true, true end
	self:ensure_batch_payload(events)
	self.publish_in_flight = true
	local completed = false
	local succeeded = false
	local batch_count = #events
	local compress = self.config.request_compression_enabled and not self.compression_refused
	local epoch = self.delivery_epoch
	local function owns_batch()
		return self.initialized and self:analytics_admitted()
			and self.delivery_epoch == epoch and self.in_flight_batch == events
	end
	local function before_send()
		if not owns_batch() then return nil end
		-- Serialization may have taken long: an event can expire in between.
		self:expire_delivery_batch(events)
		if #events == 0 or not owns_batch() then return nil end
		batch_count = #events
		return self:ensure_batch_payload(events)
	end
	local returned = false
	local dispatched = transport.publish(self.config, self.token, events.payload, function(ok, err, unauthorized, retryable, response, retry_after, compressed)
		if self.flush_drains[1] then
			-- A response after a bounded flush's deadline must not make that
			-- flush a success: drains answer as of now, before this response
			-- changes what is held.
			self:settle_flush_drains()
		end
		completed = true
		succeeded = ok == true
		self.publish_in_flight = false
		-- A sentinel purge that ran while this batch was ON THE WIRE could
		-- not touch it (the attempt itself is past recall); settle the
		-- deferred recall now, whatever the outcome — a successful publish
		-- means the facts egressed with the attempt (the accepted
		-- carve-out), a retained failure filters them below.
		local purge_awaited = self.experiment_purge_awaited
		self.experiment_purge_awaited = false
		-- Likewise an age refusal's per-experiment withdrawal (its facts
		-- only): egressed on success, filtered from a retained failure.
		local withdrawals_awaited = self.experiment_withdrawals_awaited
		self.experiment_withdrawals_awaited = nil
		if err == "analytics_delivery_deferred" then
			if not owns_batch() and self.in_flight_batch == events then
				self.stats.dropped = self.stats.dropped + #events
				self.in_flight_batch = nil
				self:prune_fact_key_history()
			elseif #events == 0 then
				self.in_flight_batch = nil
				succeeded = true
			end
			return
		end
		-- A request already handed to HTTP is past recall. Settle its actual
		-- response even after consent changes; stale failures cannot act on a new epoch.
		if ok then
			if compressed then
				self.compression_proven = true
			end
			self.stats.published = self.stats.published + batch_count
			-- A successful publish clears any backpressure deferral/backoff.
			-- The server accepted a batch, so any stored backpressure window
			-- is over too: the next durable write drops it from the record.
			self.publish_retry_after_ms = nil
			self.publish_server_retry_after_ms = nil
			self.publish_backoff_attempt = 0
			self.spool_retry_after_ms = nil
			-- A 202 is NOT full per-event success: parse the body so observed /
			-- rejected / suppressed_no_consent outcomes are surfaced instead of
			-- silently counted as accepted. Duplicates are terminal; the batch
			-- is cleared here either way and never re-sent.
			local body = type(response) == "table" and response.response or nil
			self:apply_batch_response(body, batch_count, type(response) == "table" and response.status)
			if events.spool_origin then
				self.stats.spool_resent = self.stats.spool_resent + batch_count
			end
			-- Ack-based spool removal: the server owns these events now, so
			-- any persisted copies (a spooled re-send, a transiently failed
			-- batch, or a persist() snapshot) leave the durable record.
			self:clear_spooled_batch(events)
			if self.in_flight_batch == events then
				self.in_flight_batch = nil
			end
			-- Delivered facts no longer hold their fact-key history keys.
			self:prune_fact_key_history()
			-- Synchronous bridges are already inside flush's batch loop.
			-- An asynchronous reply may be our only turn before suspension.
			if returned and self.backgrounded and self.initialized and not self.closing then
				self:pump_flush_drains()
			end
			return
		end
		self.stats.failed_batches = self.stats.failed_batches + 1
		self.stats.last_error = err
		-- Surface the server error envelope (error.code + detail codes) on a
		-- non-2xx instead of leaving only the bare transport status.
		local detail_codes = self:apply_error_envelope(err, response)
		-- The completed attempt may report its outcome, but may not change
		-- credentials or retry state belonging to a later consent epoch.
		if not owns_batch() then
			if self.in_flight_batch == events then
				self.stats.dropped = self.stats.dropped + batch_count
				self.in_flight_batch = nil
			end
			self:prune_fact_key_history()
			return
		end
		if err == "transient_404" or err == "transient_421" then
			events.retire_connection = true
		end
		-- The ingest deployment cannot read this request's content coding.
		-- Stop compressing for the rest of the session and KEEP the batch: an
		-- encoding refusal arrives as an ordinary 400 — terminal by default,
		-- which would DROP the batch — but the next attempt sends different
		-- bytes, so it is retryable in the one way that matters. Without this,
		-- an SDK upgrade pointed at a server predating the coding would drop
		-- every batch permanently: a transport detail turned into total data
		-- loss.
		local encoding_refused = compressed == true
			and compression.is_encoding_refusal(detail_codes)
		if encoding_refused then
			self.compression_refused = true
		end
		-- Backpressure: honor a 429 Retry-After (whole seconds) by deferring the
		-- next publish attempt at least that long. Absent a header, fall back to
		-- exponential backoff with jitter on a transient transport/backpressure
		-- failure. A 401 is an auth problem, not backpressure: in Mode B it drops
		-- the stale JWT and retries immediately with a freshly minted one (never
		-- deferred); in Mode A the static key cannot change, so it is terminal.
		local mode_b = self.config.token_provider ~= nil
		-- A batch is retained for retry only when the failure is retryable AND
		-- this consent epoch still owns it; a denial recorded while the
		-- publish was in flight must drop it even after a new grant. A
		-- Mode A 401 is non-retryable, so the batch is dropped here too. Compute
		-- this FIRST so the deferral below is only set for a batch we keep.
		local retain = (is_retryable_publish_failure(err, unauthorized, retryable, mode_b) or encoding_refused)
			and not consent_denied_state(self.consent_state)
		if retain and (purge_awaited or withdrawals_awaited) then
			-- The failed batch is retained for retry, but a sentinel purge
			-- (or an age refusal's withdrawal, for its facts) ran
			-- mid-flight: the withdrawn facts must not ride the next
			-- attempt or the spool capture below. Filter them now (their
			-- spool shadows were already marked settled by the purge); an
			-- emptied batch has nothing left to retain, defer, or spool —
			-- and its facts were counted dropped per-item here, so the
			-- terminal not-retained accounting below must not run for it.
			local removed = filter_batch_facts(events, function(event)
				return (purge_awaited and is_experiment_fact(event))
					or withdrawal_awaited(withdrawals_awaited, event)
			end)
			if removed > 0 then
				self.stats.dropped = self.stats.dropped + removed
			end
			if #events == 0 then
				if self.in_flight_batch == events then
					self.in_flight_batch = nil
				end
				retain = false
				-- Nothing is retained, so no deferral may arm below — and
				-- any deadline a previous attempt of this batch armed is
				-- stale now (the consent-purge rule).
				self.publish_retry_after_ms = nil
				self.publish_server_retry_after_ms = nil
				self.publish_backoff_attempt = 0
				self.spool_retry_after_ms = nil
			end
		end
		if unauthorized then
			self.token = nil
			self.token_expires_at_ms = nil
		-- Defer the next publish ONLY for a retained batch. Deferring for a batch
		-- about to be dropped (denied meanwhile) would leave a stale deadline that
		-- blocks a later granted batch for the whole Retry-After/backoff window
		-- (up to the 24h clamp). A 401 is never deferred (handled above).
		elseif retain and retry_after and retry_after == 0 then
			-- Retry-After: 0 is an explicit "retry NOW", and the transport
			-- accepts it as a valid non-negative delay. Falling through to
			-- the backoff below would apply client backoff instead of honoring
			-- the explicit zero.
			if events.zero_retried then
				-- A SECOND zero for the same batch means "retry now" is not
				-- working: the server is answering immediately and failing
				-- immediately, and honouring it again buys a request PER
				-- FRAME for as long as it keeps saying so. Pace it like any
				-- other retryable failure — the same bound, and for the same
				-- reason, as a second 401 falling back to the backoff.
				self:defer_backoff()
			else
				events.zero_retried = true
				-- The wake is worthless while a superseded CLIENT deadline is
				-- still armed: an explicit flush() may have bypassed a live
				-- backoff to make this very attempt, and start_publish_batch
				-- refuses the automatic retry the wake triggers — so the
				-- server's own "retry now" waits out the remainder of a window
				-- approaching 60s. Cleared exactly as the 401 and
				-- encoding-refusal paths below clear it; the SERVER's deadline
				-- survives, because Retry-After outlives the attempt that
				-- received it.
				self.publish_retry_after_ms = self.publish_server_retry_after_ms
				self.publish_backoff_attempt = 0
				self.flush_elapsed_seconds = self.config.flush_interval_seconds
			end
		elseif retain and retry_after and retry_after > 0 then
			defer_publish(self, retry_after, true)
			-- A server-requested delay survives a relaunch: remember the
			-- (clamped) deadline so the spool write below stores it and a
			-- startup resend waits out the remaining window.
			--
			-- The SERVER-specific deadline, not the effective one. They differ
			-- exactly when a longer client-owned backoff is already armed:
			-- defer_publish keeps the later of the two as the effective wait,
			-- so persisting that stores a window the server never asked for —
			-- and the loader restores it as server-owned, which is the one
			-- kind of deadline an explicit flush may not bypass. A relaunch
			-- would then block explicit flushes for the remainder of OUR
			-- backoff, on the server's authority.
			self.spool_retry_after_ms = self.publish_server_retry_after_ms
		elseif retain and is_retryable_publish_failure(err, unauthorized, retryable, mode_b) then
			self:defer_backoff()
		end
		-- Go out on the NEXT TICK rather than waiting out the flush cadence.
		-- Neither of these shapes armed a deferral, and for the same reason:
		-- the work is ready now and there is nothing to wait for. An encoding
		-- refusal is not a retryable-transport failure, so neither the
		-- Retry-After arm nor the backoff arm above ran, and the batch itself
		-- is correct — only its framing was wrong. A Mode B 401 deliberately
		-- arms nothing so a freshly minted token can be tried at once.
		--
		-- Without the nudge such a batch has no wake source at all: it has
		-- already left the queue, so the batch-size trigger cannot fire for it
		-- either, and retry_due keys off an armed deadline. Under the 15s
		-- default that is a fifteen-second stall on a token refresh that
		-- completed immediately.
		if encoding_refused and retain then
			-- The nudge alone does not deliver the promised retry when an
			-- EXPLICIT flush bypassed a client-owned backoff to get here: that
			-- deadline is still armed, so start_publish_batch refuses the
			-- automatic flush this nudge triggers and the uncompressed retry
			-- waits out the remainder of a window approaching 60s. The
			-- deadline belongs to an attempt that has now been superseded.
			--
			-- The server's own deadline survives, exactly as it does when a
			-- bypassed attempt drops its batch: Retry-After outlives the
			-- attempt that happened to receive it, and only OUR politeness is
			-- discarded here.
			self.publish_retry_after_ms = self.publish_server_retry_after_ms
			self.publish_backoff_attempt = 0
			-- Bounded by construction: compression_refused latches above, so
			-- the retry is uncompressed and cannot be refused the same way.
			self.flush_elapsed_seconds = self.config.flush_interval_seconds
		elseif retain and unauthorized then
			if events.auth_retried then
				-- A SECOND 401 for the same batch means the freshly minted
				-- token did not help, so this is not a stale-token race any
				-- more. Pace it like any other retryable failure: without
				-- this, an endpoint answering 401 forever is retried — and a
				-- token minted — on every single frame.
				self:defer_backoff()
			else
				events.auth_retried = true
				-- The wake is worthless while a superseded CLIENT deadline is
				-- still armed: an explicit flush() may have bypassed a live
				-- backoff to make this very attempt, and start_publish_batch()
				-- refuses the automatic retry the wake triggers — so the
				-- "immediate authenticated retry" waits out the remainder of a
				-- window approaching 60s. Cleared exactly as the
				-- compression-refusal path above clears it, and for the same
				-- reason; the SERVER's deadline survives, because Retry-After
				-- outlives the attempt that received it.
				self.publish_retry_after_ms = self.publish_server_retry_after_ms
				self.publish_backoff_attempt = 0
				self.flush_elapsed_seconds = self.config.flush_interval_seconds
			end
		end
		if retain then
			-- Durably spool a transiently failed batch (appended once — the
			-- event_id index de-duplicates repeats) so an app kill before the
			-- in-process retry succeeds cannot lose it. Permanent rejects are
			-- NEVER spooled: they would fail forever on every later launch.
			-- ensure_batch_payload: a mid-flight fact purge invalidates a
			-- queue-origin batch's cached payload; rebuild it here so the
			-- spool captures exactly the kept envelopes.
			self:spool_envelopes(self:ensure_batch_payload(events).events)
			-- The append is a no-op when every envelope is already persisted
			-- (a spooled re-send failing again); an extended server-requested
			-- deadline must still reach the record.
			if self.spool_retry_after_ms and #self.spool_record > 0
				and self.spool_retry_after_ms ~= self.spool_disk_deadline_ms then
				self:write_spool_record(self.spool_record)
			end
		end
		if not retain and self.in_flight_batch == events then
			self:note_terminal_drop(events, err)
			self.stats.dropped = self.stats.dropped + batch_count
			self.in_flight_batch = nil
			-- The batch is gone, so any deadline armed for it is stale — the
			-- same rule the consent-purge path applies. This became reachable
			-- when an explicit flush() gained the right to BYPASS our own
			-- backoff: that attempt can now run inside a live client window
			-- and come back terminal, and leaving its deadline standing would
			-- block the next automatic publish for the rest of a window that
			-- belongs to discarded work — up to the 60s backoff cap.
			--
			-- A server-owned deadline is NOT cleared here: Retry-After is the
			-- endpoint asking for quiet, and that instruction outlives the
			-- batch that happened to receive it.
			self.publish_retry_after_ms = self.publish_server_retry_after_ms
			self.publish_backoff_attempt = 0
			-- A terminally rejected batch also leaves the spool, or it would
			-- be re-sent (and re-rejected) on every later launch. Surfaced via
			-- diagnostics so the drop of durable entries is observable.
			local removed = self:clear_spooled_batch(events)
			if removed > 0 then
				self:diagnose({
					scope = "spool",
					status = "dropped",
					code = err,
					count = removed,
				})
			end
		end
		-- A dropped batch, or withdrawn facts filtered out of a retained one,
		-- no longer holds its fact-key history keys either.
		self:prune_fact_key_history()
	end, compress, before_send, events.retire_connection)
	returned = true
	if not dispatched and self.publish_in_flight then
		self.publish_in_flight = false
	end
	return dispatched, completed, succeeded
end

function Client:flush(options)
	if type(options) ~= "table" then
		options = {}
	end
	if self.initialized and not self.closing then
		lifecycle.tick(self, clock.unix_ms())
	end
	-- Keep the dispatch budget even if a synchronous response settles and
	-- removes its drain. Automatic dispatch can serve every still-live drain.
	local deadline_ms = options.deadline_ms
	if not deadline_ms then
		for _, drain in ipairs(self.flush_drains) do
			if not deadline_ms or drain.deadline_ms > deadline_ms then
				deadline_ms = drain.deadline_ms
			end
		end
	end
	-- Retry deferred durable-spool work first — before any other spool
	-- operation: a failed denied/disabled purge keeps the spool fail-closed
	-- until it lands, and a failed ack-removal rewrite must settle as soon as
	-- storage recovers. Both ride the flush cadence (update-driven).
	self:retry_spool_purge()
	self:retry_spool_rewrite()
	self:prune_declaration_markers()
	-- Retained consent receipts (the durable outbox) ride the same dispatch
	-- cadence as queued events and are handed to the transport strictly
	-- BEFORE this cycle's event batch; their outcome never affects the flush
	-- result. The order is load-bearing on strict-enforce workspaces
	--: dispatching the receipt first shrinks the window in which a
	-- post-grant batch reaches the server before the grant's /v1/consent row
	-- exists and is terminally suppressed (per-event suppressed_no_consent).
	-- Sequencing only — the batch never waits on the receipt's
	-- acknowledgment.
	self:release_saved_events()
	self:try_send_consent_outbox()
	if options.include_summaries ~= false then
		self:enqueue_summaries(options.summary_ids)
	end
	self.flush_elapsed_seconds = 0
	if self.publish_in_flight then
		-- Owed summaries count as pending work here too: a "successful"
		-- flush over one would strand a BUILT event memory-only (its sampler
		-- window is already consumed) until some later flush.
		if self.in_flight_batch or queue.size(self.queue) > 0 or self:spool_pending()
			or #self.owed_summaries > 0 then
			return false, "pending"
		end
		return true
	end

	-- The event-batch leg of
	-- this flush is held while the outbox retains a DISPATCHABLE analytics
	-- GRANT receipt that has not yet been HANDED TO THE TRANSPORT (the
	-- dispatch above may have started only one receipt, and http.request is
	-- asynchronous — a grant held behind a deferral/backoff window, queued
	-- behind another receipt, or awaiting its first post-relaunch dispatch
	-- has not been handed over yet). Publishing meanwhile would invert the
	-- receipt-before-batch ordering and hand a strict-enforce workspace
	-- post-grant events with no consent row to admit them (terminal
	-- suppressed_no_consent). The condition is dispatch, NOT acknowledgment
	-- (the rejected ack-gating variant): a grant in flight releases the gate
	-- with its response still pending. The gate only fires when there ARE
	-- events to hold: an empty pipeline must keep returning success so a
	-- durably-retained undispatched receipt alone never blocks teardown
	-- (shutdown's outbox-durability contract). PARKED verified-keyed grants
	-- never gate — they cannot dispatch on this launch at all, and holding
	-- the batch leg for them would wedge every flush until the Mode B
	-- credential returns (grant_receipt_pending_dispatch skips them). Owed
	-- summaries are events this flush would otherwise publish (the loop
	-- drains them into freed room), so they hold the gate like queued work.
	--
	-- Events of a player who did not object wait here too, for the answer
	-- itself: nothing of theirs leaves before the service has recorded the
	-- declaration.
	if (self:grant_receipt_pending_dispatch() or non_objection_recording.waiting(self))
		and (self.in_flight_batch ~= nil or queue.size(self.queue) > 0 or self:spool_pending()
			or #self.owed_summaries > 0) then
		-- The consent preflight above can itself have started the mint (a
		-- token-vouched grant calls can_publish()), and this return happens
		-- before the publish loop's own bypass hooks ever run. An explicit
		-- caller whose attempt ends here is owed the same bypass as one whose
		-- attempt ends at the events-side mint: the continuation that finally
		-- publishes is the automatic flush the settlement wake drives, and it
		-- would be refused against the deadline the caller outranked.
		self:owe_publish_bypass(options.automatic == true)
		return false, "consent_receipt_pending"
	end

	-- The publish deadline is enforced HERE, before a token is acquired.
	-- can_publish() runs first inside the loop, so a cadence tick landing
	-- inside a live window would mint — calling the HOST's token_provider —
	-- purely for start_publish_batch to refuse the dispatch a few lines later.
	-- At the 15s default inside a 60s backoff that is four provider calls
	-- where the pacing promises one, and the retry the window is pacing still
	-- ends up riding the batching clock.
	--
	-- Gated on there being pending work so this cannot change the empty-client
	-- result: with nothing to publish the loop returns success before reaching
	-- can_publish() anyway. Placed AFTER the consent dispatch and the gate, so
	-- an events-plane window never holds up the consent plane.
	if self:has_pending_publish_work() and self:publish_dispatch_deferred(options.automatic == true) then
		return false
	end

	while true do
		if deadline_ms and clock.unix_ms() >= deadline_ms then
			return false, "pending"
		end
		-- Spend the immediate wake on the attempt, including a token
		-- request. Any retry now follows normal delivery pacing.
		self.first_event_pending = nil
		local token_ready = false
		if not self.in_flight_batch then
			local resend_spool = self:spool_pending()
			if not resend_spool and queue.size(self.queue) == 0 then
				-- Owed summaries are THIS flush's pending work: the
				-- enqueue_summaries above may have BUILT them against a
				-- queue this loop has since drained (summaries are built
				-- before the first batch frees any room), and returning
				-- success over one would strand a built summary memory-only
				-- — a Mode B caller following the documented
				-- flush-then-re-identify recourse would hit events_pending
				-- right after a "successful" flush. Re-drain into the freed
				-- room and keep publishing; if an entry still cannot
				-- enqueue, report pending truthfully instead of success.
				if #self.owed_summaries > 0 then
					self:drain_owed_summaries()
				end
				if queue.size(self.queue) == 0 then
					if #self.owed_summaries > 0 then
						return false, "pending"
					end
					return true
				end
			end
			if not self:can_publish() then
				self:owe_publish_bypass(options.automatic == true)
				return false
			end
			-- A synchronous host token provider can consume the remaining budget.
			if deadline_ms and clock.unix_ms() >= deadline_ms then
				return false, "pending"
			end
			token_ready = true
			if resend_spool then
				-- Envelopes spooled by an earlier launch re-send BEFORE the
				-- fresh queue drains, through the same token/consent/deferral
				-- gates. The payload is the persisted envelopes verbatim —
				-- never rebuilt — so event_id/event_ts survive the round trip.
				-- (`platform` is the one field normalised at LOAD, before this
				-- point, because a stale spelling would fail the whole batch.)
				local chunk = table.remove(self.spool_batches, 1)
				local batch = { spool_origin = true, payload = { events = chunk } }
				for i = 1, #chunk do
					batch[i] = chunk[i]
				end
				self.in_flight_batch = batch
			else
				self.in_flight_batch = queue.drain(self.queue, self.config.batch_size)
			end
		end
		if not token_ready and not self:can_publish() then
			self:owe_publish_bypass(options.automatic == true)
			return false
		end
		if deadline_ms and clock.unix_ms() >= deadline_ms then
			return false, "pending"
		end
		local dispatched, completed, succeeded = self:start_publish_batch(options.automatic == true)
		-- Preflight expiry can complete a successful local drain without HTTP.
		if (completed and not succeeded) or (not completed and not dispatched) then
			return false
		end
		if self.publish_in_flight then
			return false, "pending"
		end
	end
end

-- ── bounded flush ─────────────────────────────────────────────────────────────
--
-- The public flush(timeout_seconds, callback) is bounded_flush: it delivers
-- what this client holds at the moment of the call (queued events, a batch on
-- the wire or retained for retry, spool chunks from an earlier launch, owed
-- summaries) until all of it is delivered or the timeout passes. Client:flush
-- above stays the one dispatch step that update(), shutdown and this drain all
-- drive. The callback runs exactly once, on the main loop (from this call or
-- from update()), with (true) or (false, code):
--   pending                  the timeout passed; the remnant stays queued and,
--                            with the durable spool on, is written to it
--   spool_persist_failed     the timeout passed and the durable spool write of
--                            the remnant failed
--   consent_receipt_pending  the timeout passed with the batch still held
--                            behind an undispatched consent grant receipt
--   shutdown                 the client was shut down first
--   <error code>             the server refused this call's events terminally
-- Events the SDK removes itself (a consent purge, retry-age expiry) count as
-- done: success means nothing from the call is still held.
local DEFAULT_FLUSH_TIMEOUT_SECONDS = 10

-- Every event id this client still holds for delivery, mapped to its event
-- name (or true when the held copy carries none).
function Client:pending_delivery_ids()
	local ids = {}
	local function hold(event)
		ids[event.event_id] = event.event_name or true
	end
	for i = 1, #self.queue.items do
		hold(self.queue.items[i])
	end
	local batch = self.in_flight_batch
	if batch then
		for i = 1, #batch do
			hold(batch[i])
		end
	end
	for i = 1, #self.spool_batches do
		local chunk = self.spool_batches[i]
		for j = 1, #chunk do
			hold(chunk[j])
		end
	end
	for i = 1, #self.owed_summaries do
		local event = self.owed_summaries[i].event
		if event then
			hold(event)
		end
	end
	return ids
end

-- A batch the server refused terminally: every waiting drain that holds one
-- of its exact event ids ends with that refusal once its other events settle.
function Client:note_terminal_drop(events, code)
	for _, drain in ipairs(self.flush_drains) do
		for i = 1, #events do
			if drain.ids[events[i].event_id] then
				drain.failed = drain.failed or tostring(code or "rejected")
				break
			end
		end
	end
end

function Client:bounded_flush(timeout_seconds, callback)
	local function refuse(code)
		if type(callback) == "function" then
			pcall(callback, false, code)
		end
		return false, code
	end
	if callback ~= nil and type(callback) ~= "function" then
		return false, "invalid_callback"
	end
	if not self.initialized then
		return refuse("shutdown")
	end
	if timeout_seconds == nil then
		timeout_seconds = DEFAULT_FLUSH_TIMEOUT_SECONDS
	end
	if type(timeout_seconds) ~= "number" or timeout_seconds ~= timeout_seconds
		or timeout_seconds <= 0 or timeout_seconds == math.huge then
		return refuse("invalid_timeout_seconds")
	end
	if not self.closing then lifecycle.flush_requested(self) end
	local drain = {
		ids = self:pending_delivery_ids(),
		deadline_ms = clock.unix_ms() + timeout_seconds * 1000,
		callback = callback,
		registering = true,
	}
	self.flush_drains[#self.flush_drains + 1] = drain
	-- The explicit attempt: summaries are built now and belong to this call,
	-- and an explicit caller outranks this client's own backoff, as before.
	-- Anything else that appeared meanwhile (a host hook tracking from inside
	-- the dispatch) was not held at the call and is not part of it.
	-- The summary builder registers its exact ids before dispatch can re-enter.
	self:flush({ deadline_ms = drain.deadline_ms, summary_ids = drain.ids })
	drain.registering = nil
	self:settle_flush_drains()
	return true
end

-- Dispatch the next batch as soon as the last one settles, rather than on the
-- batching cadence, but never inside a deferral window or a mint in flight.
function Client:pump_flush_drains()
	if not self.publish_in_flight and not self.token_request_in_flight
		and (self:has_pending_publish_work() or #self.owed_summaries > 0)
		and not self:publish_dispatch_deferred(true) then
		self:flush({ include_summaries = false, automatic = true })
	end
	self:settle_flush_drains()
end

-- End every drain whose events are all settled, or whose deadline passed. With
-- `ending` (teardown) every drain still waiting ends with that code.
function Client:settle_flush_drains(ending)
	if not self.flush_drains[1] then
		return
	end
	local pending = self:pending_delivery_ids()
	local now = clock.unix_ms()
	local kept, done = {}, {}
	local deadline_code
	for _, drain in ipairs(self.flush_drains) do
		local waiting = drain.registering == true
		for id in pairs(drain.ids) do
			if pending[id] then
				waiting = true
				break
			end
		end
		if not waiting then
			done[#done + 1] = { drain, drain.failed == nil, drain.failed }
		elseif ending then
			done[#done + 1] = { drain, false, ending }
		elseif now >= drain.deadline_ms then
			deadline_code = deadline_code or self:flush_deadline_code()
			done[#done + 1] = { drain, false, deadline_code }
		else
			kept[#kept + 1] = drain
		end
	end
	self.flush_drains = kept
	for _, result in ipairs(done) do
		local drain = result[1]
		if drain.callback then
			pcall(drain.callback, result[2], result[3])
		end
	end
end

-- Why a drain's deadline passed with its events still held.
function Client:flush_deadline_code()
	if self:grant_receipt_pending_dispatch() or non_objection_recording.waiting(self) then
		return "consent_receipt_pending"
	end
	if self.config.spool_enabled and self:analytics_admitted()
		and storage.spool_is_durable(self.config) then
		-- Owed summaries join the same durable write as the queue and the
		-- batch on the wire, as persist() does: one write, sized as a whole.
		local owed = nil
		for i = 1, #self.owed_summaries do
			owed = owed or {}
			owed[#owed + 1] = envelope.build(self.config, self, self.owed_summaries[i].event)
		end
		if not self:spool_undelivered(owed) then
			return "spool_persist_failed"
		end
	end
	return "pending"
end

-- ── bounded shutdown ──────────────────────────────────────────────────────────
--
-- The public shutdown(timeout_seconds, callback) is bounded_shutdown. It ends
-- the open session (app_final; a pause already past its deadline ends with
-- idle_timeout at that deadline; with no open session nothing is sent), drains
-- what the client holds the way flush() does, and tears the client down once
-- that settles and storage holds what it must, or at the deadline with
-- whatever is left. Nothing keeps a closing client alive past its deadline.
-- The callback runs once, on the main loop, with (true) or (false, code):
--   pending               the deadline passed; the remnant is in the durable
--                         spool for the next launch
--   spool_persist_failed  at the deadline storage could not finish required
--                         persistence or acknowledged-copy cleanup (a
--                         diagnostic names what remains owed)
--   <error code>          the server refused events of the final flush
--                         terminally
--   shutdown              the client was already shut down
-- A second call, during the close or after it, gets the first call's answer.

-- The codes a drain answers at its deadline, as opposed to a terminal refusal.
local DEADLINE_CODES = {
	pending = true,
	spool_persist_failed = true,
	consent_receipt_pending = true,
}

-- The codes the synchronous finish step uses to stay alive for a retry.
local RETRY_CODES = {
	consent_pending = true,
	experiments_pending = true,
	spool_persist_failed = true,
	queue_full = true,
	pending = true,
}

function Client:bounded_shutdown(timeout_seconds, callback)
	if callback ~= nil and type(callback) ~= "function" then
		return false, "invalid_callback"
	end
	local closing = self.closing
	if closing then
		if closing.result then
			if callback then
				pcall(callback, closing.result[1], closing.result[2])
			end
			return closing.result[1], closing.result[2]
		end
		closing.callbacks[#closing.callbacks + 1] = callback
		return true
	end
	if not self.initialized then
		if callback then
			pcall(callback, false, "shutdown")
		end
		return false, "shutdown"
	end
	if timeout_seconds == nil then
		timeout_seconds = DEFAULT_FLUSH_TIMEOUT_SECONDS
	end
	if type(timeout_seconds) ~= "number" or timeout_seconds ~= timeout_seconds
		or timeout_seconds <= 0 or timeout_seconds == math.huge then
		if callback then
			pcall(callback, false, "invalid_timeout_seconds")
		end
		return false, "invalid_timeout_seconds"
	end
	lifecycle.before_shutdown(self, clock.unix_ms())
	closing = {
		deadline_ms = clock.unix_ms() + timeout_seconds * 1000,
		callbacks = { callback },
	}
	self.closing = closing
	play.stop(self)
	feedback.clear(self)
	self.last_screen_name = nil
	purchase.poll(self)
	self.promotions:close()
	non_objection_recording.poll(self, "shutdown")
	-- An experiment fetch still in flight is abandoned now: a non-adult age
	-- declaration riding one ends unanswered, before the final drain.
	if self.experiments then
		self.experiments:abort_declarations()
	end
	-- The session ends first, once. A refusal (a full queue) is retried by
	-- the finish step after the drain has made room.
	self:session_end("app_final")
	self:bounded_flush(timeout_seconds, function(ok, code)
		closing.drained = closing.drained or { ok, code }
	end)
	if non_objection_recording.waiting(self) then
		-- The recording has ended with the close, so its answer cannot release
		-- these events any more: the finish step saves them now.
		closing.drained = closing.drained or { false, "pending" }
	end
	-- The process may end before the answer (a host closing from final()
	-- gets no later update): what is still held goes to the durable spool
	-- now, as persist() writes it, and its delivery removes that copy.
	if not closing.drained then
		self:persist()
	end
	self:advance_close()
	return true
end

-- Gameplay starts and sums that waited behind a full queue leave in rounds, as
-- long as there is time: what fits goes in and is drained like the rest, and the
-- session ends after the last of it. A drain repeats what fails for a passing
-- reason. A round the server refuses for good is the answer of the close, but it
-- does not end it: the rest gets a round of its own. What the deadline leaves, the
-- finish step keeps on disk or answers for.
function Client:drain_waiting_gameplay(closing)
	while closing.drained and not DEADLINE_CODES[closing.drained[2]] and self:analytics_admitted()
		and (lifecycle.has_owed_work(self) or (closing.gameplay_rounds and self.session_active)) do
		closing.refused = closing.refused or closing.drained[2]
		local left_ms, before = closing.deadline_ms - clock.unix_ms(), queue.size(self.queue)
		lifecycle.flush_resources(self)
		if not lifecycle.has_owed_work(self) then
			self:session_end("app_final")
		end
		if left_ms <= 0 or queue.size(self.queue) == before then
			return
		end
		closing.gameplay_rounds = true
		closing.drained = nil
		self:bounded_flush(left_ms / 1000, function(ok, code)
			closing.drained = closing.drained or { ok, code }
		end)
		if not closing.drained then
			self:persist()
		end
	end
end

-- Finish the close once the drain has settled, or force it at the deadline.
-- Runs from bounded_shutdown and from every update() while closing.
function Client:advance_close()
	local closing = self.closing
	if not closing or closing.result then
		return
	end
	self:drain_waiting_gameplay(closing)
	local expired = clock.unix_ms() >= closing.deadline_ms
	if not closing.drained and not expired then
		return
	end
	if not closing.drained then
		-- The deadline passed before the drain answered (an untimed write can
		-- outlast it): answer as the drain would at its deadline, before the
		-- teardown below ends it with "shutdown".
		closing.drained = { false, self:flush_deadline_code() }
	end
	local spooled_before = #self.spool_record
	local ok, err = self:shutdown()
	if not ok and not RETRY_CODES[err] and not self:close_remnant_held() then
		-- A terminal refusal dropped what the finish step dispatched; the
		-- queue is clean now, so the step completes on its next run.
		closing.refused = closing.refused or err
		spooled_before = #self.spool_record
		ok, err = self:shutdown()
	end
	if ok then
		local drained = closing.drained
		if closing.refused then
			return self:finish_close(false, closing.refused)
		elseif drained and drained[1] == false and not DEADLINE_CODES[drained[2]] then
			return self:finish_close(false, drained[2])
		elseif (drained and drained[1] == false) or #self.spool_record > spooled_before then
			return self:finish_close(false, "pending")
		end
		return self:finish_close(true)
	end
	if not expired then
		-- Storage is not holding everything yet: retry on the next tick,
		-- until the deadline.
		return
	end
	self:force_close(err)
end

-- Anything this client still holds for delivery or capture.
function Client:close_remnant_held()
	return self.in_flight_batch ~= nil or queue.size(self.queue) > 0
		or self:spool_pending() or #self.owed_summaries > 0
end

-- The deadline passed with storage still failing: tear down anyway and say
-- what could not be kept. A denial that neither the identity record nor its
-- marker could store would let the next launch restore the earlier grant, so
-- the stored identity (and the grant in it) is deleted first: a delete can
-- succeed where a write fails, and the next launch then boots with consent
-- unknown.
function Client:force_close(err)
	local kept = {}
	if consent_denied_state(self.consent_state)
		and self.consent_denial_record_pending and self.consent_denial_marker_pending
		and not self:denial_receipt_retained_durably() then
		local deleted = storage.delete_identity(self.config)
		kept[#kept + 1] = deleted and "denial_stored_as_unknown" or "denial_not_stored"
	end
	if self:close_remnant_held() then
		local owed = nil
		for i = 1, #self.owed_summaries do
			owed = owed or {}
			owed[#owed + 1] = envelope.build(self.config, self, self.owed_summaries[i].event)
		end
		if not self:spool_undelivered(owed) then
			kept[#kept + 1] = "remnant_not_stored"
		end
	end
	self:diagnose({
		scope = "shutdown",
		status = "dropped",
		code = "spool_persist_failed",
		message = tostring(err) .. (kept[1] and (": " .. table.concat(kept, ", ")) or ""),
	})
	self:finish_teardown()
	return self:finish_close(false, "spool_persist_failed")
end

-- Record the close's answer and give it to every caller waiting for it.
function Client:finish_close(ok, code)
	local closing = self.closing
	if self.initialized then
		self:finish_teardown()
	end
	closing.result = { ok, code }
	local callbacks = closing.callbacks
	closing.callbacks = {}
	for i = 1, #callbacks do
		pcall(callbacks[i], ok, code)
	end
end

-- The synchronous finish step of bounded_shutdown (below): end the session,
-- one final dispatch, durable capture of what is left, then teardown. It
-- answers (false, code) and keeps the client alive when something could not
-- be made durable yet; bounded_shutdown retries it until its deadline and then
-- tears down regardless.
function Client:shutdown()
	if self.initialized and not self.closing then
		lifecycle.before_shutdown(self, clock.unix_ms())
	end
	play.stop(self)
	feedback.clear(self)
	self.last_screen_name = nil
	self.promotions:close()
	self.non_objection_closing = true
	purchase.poll(self)
	non_objection_recording.poll(self, "shutdown")
	non_objection_recording.discard_undurable(self)
	-- Shutdown always uses app_final; caller reasons belong to session_end().
	-- An experiment fetch still in flight is abandoned here: a non-adult age
	-- declaration riding one ends now, unanswered, before the final flush.
	if self.experiments then
		self.experiments:abort_declarations()
	end
	-- One more chance for an owed denied/disabled purge to land before
	-- teardown (flush below retries it too; a still-failing purge is re-run
	-- at the next launch by the persisted denial/disabled configuration).
	self:retry_spool_purge()
	local suppress_wire = not self:analytics_admitted()
	local session_end_owed = false
	if not suppress_wire then
		-- Gameplay starts and sums that waited for room go before the session
		-- end, here and in the loop below. While some still wait the queue is full
		-- and refuses the end.
		lifecycle.flush_resources(self)
	end
	if self.session_active then
		-- session_end completes the local teardown even while consent is
		-- denied or unknown (the wire event is suppressed inside session_end);
		-- summary events are suppressed below via include_summaries.
		local session_ok, session_err = self:session_end("app_final")
		if not session_ok then
			if session_err == "queue_full" then
				-- A FULL queue is exactly the scenario the flush below
				-- exists to drain (and the one that leaves an exposure
				-- owed): it must not short-circuit shutdown's last-chance
				-- housekeeping. The session end is retried after the flush
				-- frees the room, best-effort like the rest of the exit
				-- path.
				session_end_owed = true
			else
				return false, session_err
			end
		end
	end
	local ok, err = self:flush({ include_summaries = not suppress_wire })
	if not ok then
		-- The final flush could not deliver everything. When the durable spool
		-- captures the whole undelivered remnant, teardown completes anyway:
		-- the envelopes are safe on disk and re-send on the next launch, so a
		-- host retry loop is no longer needed for events. With the spool
		-- disabled (or the remnant not durably saved) the old contract holds:
		-- report the failure and stay alive for a host retry.
		--
		-- A terminal rejection during the final flush DROPS the batch: there
		-- is no remnant left, and a vacuously "successful" capture of nothing
		-- must not upgrade that failure to a clean teardown. Surface the old
		-- (false, err) contract instead; a repeated shutdown() call then
		-- completes normally — the queue is already clean — exactly as before
		-- the spool existed. Pending spool chunks count as a remnant: they
		-- are already durably persisted, so finalizing over them is safe.
		local has_remnant = self.in_flight_batch ~= nil
			or queue.size(self.queue) > 0 or self:spool_pending()
		if not has_remnant or not self:spool_undelivered() then
			return false, err
		end
		-- The remnant is now durably on disk: EVICT it from the in-memory
		-- queue so the post-flush housekeeping (the deferred session end,
		-- owed exposure facts) has room to enqueue. The spooled envelopes
		-- re-send at the next launch; keeping the memory copies would both
		-- wedge that housekeeping behind a still-full queue and double-send.
		queue.drain(self.queue, queue.size(self.queue))
	end
	if self:consent_outbox_pending() then
		-- Undelivered consent receipts behave like the event spool at
		-- teardown: when every retained receipt is durably on disk, the
		-- client tears down — the receipts survive the process and re-send at
		-- the next launch (that durability is the outbox's whole point).
		-- Without a durable backend, or while the durable write itself is
		-- still owed, the old contract holds: report consent_pending and stay
		-- alive so the host can retry shutdown once a token or storage
		-- recovers, instead of silently dropping a decision at teardown.
		self:retry_consent_outbox_persist()
		if self.consent_outbox_dirty or not storage.consent_outbox_is_durable(self.config) then
			return false, "consent_pending"
		end
	end
	if consent_denied_state(self.consent_state)
		and (self.consent_denial_record_pending or self.consent_denial_marker_pending) then
		-- A denial with NO durable witness must not be finalized away: with
		-- the identity record and the write-ahead marker both failed AND no
		-- retained receipt left (a delivered receipt leaves the outbox and
		-- stops no restore), a teardown here would let the next launch read
		-- the stale pre-denial record and boot GRANTED against an explicit
		-- revocation. Retry both writes now; failing that, accept a durably
		-- RETAINED denial receipt (the boot belt reads it). Only when no
		-- durable witness exists anywhere does teardown stay retryable
		-- (consent_pending family), exactly like an undurable outbox above.
		-- Residual, documented: a process KILL before any durable write
		-- lands loses the denial without trace — no client-side ordering can
		-- close that; this refusal covers every exit the host controls.
		if self:persist_identity() then
			storage.clear_consent_denial_marker(self.config)
			self.consent_denial_record_pending = false
			self.consent_denial_marker_pending = false
		elseif self.consent_denial_marker_pending
			-- The decision's full pair rides every marker write (a seq-less
			-- marker would lose the same-second tie-break at the next boot's
			-- stale-marker comparison), and so does the supersession pair --
			-- both through the one builder, so a fifth writer cannot omit
			-- either by being written somewhere else.
			and storage.save_consent_denial_marker(self.config,
				denial_marker_payload(self, self.consent_state)) then
			self.consent_denial_marker_pending = false
		end
		if self.consent_denial_record_pending and self.consent_denial_marker_pending
			and not self:denial_receipt_retained_durably() then
			return false, "consent_pending"
		end
	end
	-- Post-flush housekeeping LOOP: the flush freed queue room, so the
	-- deferred session end and the owed exposure facts get their chance to
	-- enqueue — in PASSES, because the freed room may be as small as one
	-- slot (buffer_size = 1 is a valid config): each pass enqueues what
	-- fits (waiting gameplay work, then the session end, first), then
	-- delivers or durably spools it to free room for the next pass. The loop ends
	-- when nothing deliverable is owed, or when a pass moves nothing —
	-- and the shutdown contract governs throughout: every owed fact is
	-- SENT, durably SPOOLED, or shutdown stays retryable, never dropped
	-- by a "successful" teardown. Owed durable cache syncs are disk-side
	-- housekeeping (no queue room involved): they get a retry each pass
	-- and deliberately stay a non-blocker — a still-failing cache write
	-- re-converges from the durable machinery at the next launch.
	local owed_session_end = session_end_owed
	while true do
		local enqueued_any = false
		if not suppress_wire then
			local before_resources = queue.size(self.queue)
			lifecycle.flush_resources(self)
			enqueued_any = queue.size(self.queue) > before_resources
		end
		if owed_session_end and self.session_active then
			-- The room the full queue denied session_end() may exist now:
			-- complete the session teardown. Only a STILL-full queue is
			-- retryable by a later pass; any other failure keeps the old
			-- contract — report it and stay alive for a host retry.
			local retry_ok, retry_err = self:session_end("app_final")
			if retry_ok then
				owed_session_end = false
				enqueued_any = true
			elseif retry_err ~= "queue_full" then
				return false, retry_err
			end
		end
		if not suppress_wire and #self.owed_summaries > 0 then
			-- Summary events the full queue refused during the final flush's
			-- enqueue_summaries (their sampler windows are already consumed
			-- into the owed snapshots): give them the freed room, after the
			-- session end. What enqueues here is delivered or durably
			-- spooled by this pass's flush below; a still-full queue keeps
			-- the remainder owed for the next pass.
			local before_summaries = queue.size(self.queue)
			self:enqueue_summaries()
			if queue.size(self.queue) > before_summaries then
				enqueued_any = true
			end
		end
		if self.experiments then
			self.experiments:retry_durable_sync()
			-- Sweep owed exposure facts — as many as the queue admits this
			-- pass — so a treatment applied under a FULL queue does not
			-- exit without its fact. FINAL sweep: pre-session snapshots the
			-- tick sweep held for their first-session attribution drain
			-- here too — no later session_start can double-arm at
			-- teardown, and the fact must not exit unemitted (it rides the
			-- exit-time session, lazily opened at the very end when none
			-- ever existed).
			local before_sweep = queue.size(self.queue)
			self.experiments:sweep_owed(true)
			if queue.size(self.queue) > before_sweep then
				enqueued_any = true
			end
		end
		if self:analytics_admitted() and self.session_active
			and not owed_session_end then
			-- The final drain lazily opened a session (a pre-session owed
			-- fact with no session ever started rides the exit-time
			-- session): it must close like every session this shutdown
			-- finalizes. Pick it up as an owed session_end so the next
			-- pass enqueues and delivers it — tearing down here would
			-- leave session_active with no session_end on the wire. Only
			-- reachable for drain-opened sessions: a session active at
			-- shutdown entry either ended before the loop (inactive now)
			-- or is already carried by owed_session_end.
			owed_session_end = true
		end
		-- Owed exposures and owed summaries count as deliverable only on the
		-- granted plane: a non-granted state cannot enqueue them (the
		-- purge/consent canon governs those snapshots, not the exit path).
		local still_owed = (owed_session_end and self.session_active)
			or (self:analytics_admitted() and #self.owed_summaries > 0)
			or (not suppress_wire and lifecycle.has_owed_work(self))
			or (self.consent_state == "granted" and self.experiments ~= nil
				and self.experiments:has_owed_exposures())
		if enqueued_any then
			-- Past the deadline of a bounded close this sends nothing more: what
			-- is left goes to the durable spool, or the close answers for it.
			local sent, send_err = self:flush({ include_summaries = false,
				deadline_ms = self.closing and self.closing.deadline_ms })
			if not sent then
				-- Same posture as the first flush: a terminal rejection
				-- dropped the batch (no remnant), and a vacuous capture
				-- must not upgrade that failure.
				local has_remnant = self.in_flight_batch ~= nil
					or queue.size(self.queue) > 0 or self:spool_pending()
				if not has_remnant or not self:spool_undelivered() then
					return false, send_err
				end
				-- Durably captured: EVICT the remnant so the next pass has
				-- room (the spooled envelopes re-send at the next launch;
				-- memory copies kept would wedge the loop and double-send).
				queue.drain(self.queue, queue.size(self.queue))
			end
		end
		if not still_owed then
			break
		end
		if not enqueued_any then
			-- A full pass moved nothing into the queue while something is
			-- still owed: no forward progress is possible, and finalizing
			-- would silently drop the owed facts — stay retryable.
			return false, "queue_full"
		end
	end
	if self.experiments then
		-- Owed durable cache syncs got a retry on every housekeeping pass;
		-- if the store is STILL failing here, the per-key intents (a kill
		-- drop, a refresh write, an owed whole-record clear) are memory-
		-- only and a teardown now would leave a revoked assignment as
		-- reload truth at the next launch. Stay retryable instead —
		-- persist() parity. (This supersedes the earlier best-effort
		-- posture for the FAILING-store case; a healthy store never
		-- reaches this point owed.)
		self.experiments:retry_durable_sync()
		if self.experiments:has_owed_durable_sync() then
			return false, "experiments_pending"
		end
	end
	-- Delivery can finish while its acknowledged copy still needs a removal
	-- rewrite. Keep the close retryable until that final storage work lands;
	-- the bounded close reports the failure if its deadline arrives first.
	if self.spool_rewrite_pending then
		return false, "spool_persist_failed"
	end
	self:finish_teardown()
	return true
end

-- Stop the client. Both configuration consumers stop with it (a
-- response still in flight must not install, persist, or call back into game
-- code from now on), and a bounded flush still waiting ends with it: its
-- events were delivered, refused, or left to the spool by the final flush.
function Client:finish_teardown()
	play.stop(self)
	feedback.clear(self)
	self.last_screen_name = nil
	self.non_objection_closing = true
	purchase.invalidate(self)
	purchase.poll(self)
	non_objection_recording.poll(self, "shutdown", true)
	if self.remote_config then
		self.remote_config:teardown()
	end
	if self.experiments then
		self.experiments:teardown()
	end
	self.initialized = false
	storage.release_scope(self.storage_claim)
	self.storage_claim = nil
	self:settle_flush_drains("shutdown")
end

function Client:snapshot()
	local out = {}
	for key, value in pairs(self.stats) do
		out[key] = value
	end
	return out
end



return M
