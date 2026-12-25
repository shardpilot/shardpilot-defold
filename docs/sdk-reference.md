# Defold SDK reference

For your first session, see the [quickstart](../README.md).

> Pure-Lua Defold source SDK for ShardPilot app-first telemetry — no native
> extension required. Buffers app-first analytics events in a Defold game,
> publishes them to the ShardPilot analytics ingest API, and fetches
> ETag-cached remote config with a durable last-known-good fallback.

ShardPilot is app-first: this SDK buffers analytics events and publishes them to
the ingest API. The wire shape and identity rules follow ShardPilot's app-first
analytics model and its dual-mode client ingest auth; games are a domain pack,
not the platform boundary.

## Status

Consent-policy fixtures preserve the informational disclaimer from the resolver response.

Native crash context is [opt-in](crash.md#optional-capture-time-context): hosts
can preserve the crashed build and explicitly granted pseudonymous IDs in the engine
dump. The default native payload is unchanged; lifecycle updates belong to the host.
IDs attach only while their durable link is recorded; revocation removes it first.
For a bundled Windows executable, [publish matching Windows symbols](crash.md#publish-matching-windows-symbols-from-ci)
and set `native_engine_debug_id` so the scoped snapshot identifies its exact PDB.

- **v0 alpha, pre-1.0, API unstable.** This is public-preview source only. The
  surface may change before v1 with no backward-compatibility guarantee.
- For hosted analytics use `https://ingest.shardpilot.com`. For development
  and evaluation use your test environment's ingest URL.
- **Version `0.30.1`.** `game.project`, `shardpilot/version.lua`, and the top
  [`CHANGELOG.md`](../CHANGELOG.md) entry all report `v0.30.1`; the `v0.30.1` tag
  is created by the owner after the version-bump merge (pending until then).

## What it does

- Provides a pure Lua dependency in `shardpilot/`. The optional Android
  bridge for [Google Play install attribution](configuration.md#google-play-install-attribution)
  is a separate copy-in directory. Use a publishable key, enable
  `play_install_referrer_enabled` and reassert the player's separate attribution
  choice after each launch. Play access requires a matching grant receipt.
- Offers [purchase references](configuration.md#purchase-references)
  on both the default module and individual clients. Opt in to fetch one.
  The getter reads only the in-memory value.
- Sends [categorical player feedback](configuration.md#player-feedback)
  to an optional host callback for forwarding to your own backend after
  explicit consent. Queued feedback lives in memory and can be lost on exit.
- Buffers app-first events in a bounded in-memory queue and publishes them in
  batches over the Defold global `http.request`. When `http.request` is absent
  (e.g. a plain Lua host) dispatch returns `http_unavailable` and events stay
  queued.
- **Survives offline play and app kills.** Undeliverable events (a transiently
  failed batch, the remnant at `shutdown()`, or an explicit `persist()`
  snapshot) are written to a bounded per-app durable spool and re-sent on a
  later launch with their original `event_id`, so the ingest service
  de-duplicates re-sends. See [Offline durability](#offline-durability-event-spool).
- Emits canonical helpers: `session_start()` → `app.session_started`,
  `session_end([reason])` → `app.session_ended` (the next meaningful event
  opens a new session after an explicit end or an idle boundary), and
  `screen_view(name)` → `app.screen_view`. See
  [session boundaries](#offline-durability-event-spool). The typed
  progression verbs
  *(new in `v0.10.2`)*
  `track_level_start(level_id, attempt)` → `level_start`,
  `track_level_complete(level_id, attempt, duration_ms[, score])` →
  `level_complete` and `track_level_fail(level_id, attempt, duration_ms[,
  fail_reason])` → `level_fail`, the typed ad verb
  *(new in `v0.10.2`)*
  `track_ad_impression_revenue(impression_id, network, revenue_micros,
  currency[, revenue_precision, ad_unit, ad_format, placement])` →
  `ad_impression_revenue`, plus arbitrary `track(name, props)`.
- **Session helpers (new in `v0.11.0`):** `session_end([reason])` is available on both
  a client and the module singleton. It ends only an open session; `shutdown()`
  ends an open session with `app_final` and takes no reason. See
  [session end reasons](events.md#session-end-reasons) for defaults and
  background expiry.
- Generates and persists a UUIDv7 anonymous ID per configured app and supports
  `identify(user_id)` to upgrade attribution to a known user.
- Generates identifiers and retry jitter with a private xoshiro128** generator,
  leaving the game's `math.random` / `math.randomseed` sequence untouched.
  It seeds once per process from available high-resolution wall time, CPU time, wall-clock
  seconds and a Lua table address, plus browser Web Crypto when available on
  HTML5. These sources reduce same-time launch collisions but do not guarantee
  unique seeds. IDs and pending-crash record tokens are **not cryptographic**
  and must not be used as secrets or authentication credentials.
- **Consent-first analytics.** Records an explicit consent decision over the
  states `unknown` / `granted` / `denied` / `denied_forced_minor` (the
  age-gate-forced denial, which gates exactly like `denied`) and transmits
  under an explicit grant or a separately acknowledged non-objection for
  ordinary analytics. Without either, the default `unknown` state
  drops events at enqueue with `consent_unknown` — nothing queued,
  nothing spooled, zero wire traffic. Explicit decisions post a consent
  receipt retained in a **durable outbox** until the server acknowledges it,
  so a receipt survives process death and offline commits. See
  [Privacy & consent](#privacy--consent).
- **Capability discovery.** `shardpilot.supports(capability)` feature-detects
  SDK abilities before `init()` — `"consent_receipt_outbox"`,
  `"consent_state_denied_forced_minor"`,
  `"experiments_assignment"`, `"experiments_age_band"` (New in `v0.11.0`), and
  `"event_schema_version"` (since `v0.13.0`; `track()`'s fourth options argument, see
  [the events guide](events.md#event-schema-version)); unknown names return `false` on older and
  newer SDKs alike, so integrations can gate new call shapes safely.
  `"analytics_non_objection"` identifies ordinary analytics of a player who did not object.
  `"start_without_age_question"` (since `v0.29.0`) identifies the
  [start without the age question](#start-without-the-age-question).
  `"promotions_shelf"` identifies the More Games shelf and Promotions data API.
  `"schema_revision_declaration"` returns `false`.
- Samples basic runtime signals via `update(dt)`, `observe_ping_ms(ms)`, and
  `observe_disconnect(reason)`.
- Reports **crashes** through a separate `require "shardpilot.crash"`
  module to a dedicated crash ingest endpoint with a `crash:write` key — never as
  an analytics event. Stamps a component-slug `component`, scrubs PII, sends
  every non-fatal report by default (`crash_sample_every = 1`, capped at
  `crash_session_max_reports`, default 100, per crash client) while **always**
  sending fatal ones, and forwards a
  previous-session native crash dump on next launch — automatically from
  `crash.init` (disable with `previous_crash_capture_enabled = false`), with the
  engine module's symbol identity synthesized as `dmengine-<version_sha1>`
  and an opt-in (default-off) Lua script-error auto-capture
  (`crash_hooks_enabled`). Every dispatched report is
  persisted **write-ahead** to a bounded per-app sidecar and re-sent on a later
  launch until the server acknowledges it — byte-identical, one report at a
  time. Crash reporting is **on by default** with a persisted per-app opt-out
  (`crash.set_enabled(false)`) that stops collection entirely and **fails
  closed** when the persisted state cannot be read. See
  [`docs/crash.md`](crash.md).
- Fetches **remote config** from the remote-config endpoint with an
  ETag-revalidated durable cache and typed getters
  (`remote_config_number("spawn_rate", 1.0)`), serving the last-known-good
  snapshot across restarts and offline launches, and failing closed on
  `401`/`403`. Every fetch is an explicit game-triggered call; without granted
  consent it omits identity and targeting attributes. See
  [Remote config](#remote-config).
- Serves **experiments** — server-evaluated variant assignments with a durable
  last-known-good cache, periodic revalidation, and exposure/outcome facts.
  **Off by default** behind `experiments_enabled`, requires analytics consent
  `granted`, and fails closed (no variant served) until experiments are
  enabled server-side for your app. See [Experiments](#experiments).
- Shows **Promotions** in an editable More Games shelf and provides verified
  local cards for custom rendering. Enable it for an app with a
  Promotions-enabled endpoint. Selection leaves the game's random stream
  untouched. The creative cache can recover from a damaged index. When the
  queue fills, the shelf keeps cards visible and retries deferred shown and
  closed reports on foreground updates, even after dismissal. Automatic
  retries wait for an active session and leave its idle timer unchanged.
  See [Promotions](configuration.md#promotions) for custom card retries.

Public `track()` refuses reserved names with `false, "reserved_event_name"` and
empty or ASCII-whitespace-only names with `false, "event_name_required"`.
Each name refusal counts one drop and sends nothing. Use the typed session,
ad-revenue and experiment methods for their owned events; see
[reserved names and matching rules](events.md#reserved-names).

New analytics events over 2,048 bytes of complete encoded JSON are refused
locally with `event_too_large` before queueing; equality is allowed. See
[event size](events.md#event-size) for what counts and the local error codes.

## Installation

`game.project` exposes only the SDK folder as a Defold library:

```ini
[library]
include_dirs = shardpilot
```

The recommended path today is to vendor the `shardpilot/` directory into your
project. Alternatively, pin the repo as a Defold library dependency to a
published tag's source archive — after owner tagging, the latest tag is `v0.30.1`:

```ini
[project]
dependencies#0 = https://github.com/shardpilot/shardpilot-defold/archive/refs/tags/v0.30.1.zip
```

Note that no packaged release ZIP asset is attached to any GitHub Release yet —
the tag source archive above is the only hosted dependency URL. Tags are
normally created from the merge of the matching version-bump commit, so
immediately after that merge lands there is a short window in which the URL
404s.

**If it 404s, wait — do not pin an earlier tag.** Do not pin `v0.6.0` through
`v0.10.0`; use `v0.10.1` or later (`v0.10.1` has no source difference from
`v0.10.0`). `v0.5.0` and earlier predate most of what this README documents.

The historical `v0.10.1` tag lacks request compression, the 15-second flush default, independent retry pacing, typed progression/ad verbs, and terminal rejection history. These are included in `v0.10.2`.

Then require the modules. **The policy module is the one the startup path
begins with** — see the quick start below and
[Consent regime](#consent-regime):

<!-- doc-region: none -- the two-line shape of the whole integration, not the flow itself -->
```lua
local consent_policy = require "shardpilot.consent_policy" -- resolve FIRST
local shardpilot = require "shardpilot.sdk"                -- init inside its callback
```

## Quick start

For a command-line sender using the checked-in SDK, see the
[headless evidence sender](../examples/evidence-sender/README.md). With its environment
configured, run `.venv-evidence-sender/bin/python examples/evidence-sender/send.py`.

Minimal Defold script (see [`examples/minimal/`](../examples/minimal)):

> **Policy first.** Resolve before `shardpilot.init`, which creates client
> state and may mint an identifier. This build has no consent-plan verifier or
> trusted signing key. Every plan is unused, including `signature: null`:
> `plan_used = false`, strict default OFF, crash OFF, server analytics denied
> and child handling minimised. A well-formed unsigned response reports
> `reason = "plan_unsigned"`; malformed responses retain their validation reason.
>
> **Unknown operation restrictions keep plan-dependent operations closed.**
> `operation_blocks = nil` means unknown, not an authorized empty set. Neither
> a player grant nor unsigned `SOFT_OPT_OUT` can remove that barrier. The minimal
> example has no independent policy authority, so it starts no lane in this
> build. A separately reviewed host policy remains the host's responsibility.
>
> Requests and response shapes still follow the published `ConsentPolicyPlan`
> schema. Shape, scope and expiry checks cannot authenticate a response.
> See [Consent regime](#consent-regime) for the fallback contract.

> The blocks below are extracted byte for byte from
> `examples/minimal/main.script`. `test/test_documented_regions.lua` checks
> that the README and packaged integration guide match those source regions.
> Update the example first, then regenerate its quoted blocks.
>
> The helpers this section does not quote — `suspend_analytics`,
> `suspend_crash`, `start_analytics`, `start_crash` — are in the example, and
> the packaged skill under `.claude/skills/` carries the whole file.

The state, and what each piece of it is for:

<!-- doc-region: state -->
```lua
-- This build cannot authenticate consent plans. The unknown-block guard below
-- keeps every plan-dependent lane closed, including under a player grant.
-- The later consent/lifecycle flow is reached only with established policy
-- authority; this quick start supplies no independent authority.
-- ⚠ POLICY FIRST, AND ONE RECONCILE PATH FOR THE WHOLE LIFECYCLE. A consent
-- regime is not decided once at launch: the plan expires, the notice text
-- changes, the policy is revoked, the app comes back after a week. Every one
-- of those is the same question — resolve the policy again, then make the
-- running lanes match the answer — so there is exactly one function that does
-- it, and every trigger calls it.
--
-- The requires below are not the barrier — requiring shardpilot.sdk loads code
-- and creates nothing (sdk.lua:1-4). init() is: it builds the client, which
-- loads the persisted scope record and mints an anonymous identifier
-- (client.lua:763-787).
local consent_policy = require "shardpilot.consent_policy"
local platform = require "shardpilot.platform"
local shardpilot = require "shardpilot.sdk"
local crash = require "shardpilot.crash"

-- ⚠ "RUNNING" MEANS AN INITIALISED CLIENT EXISTS THAT HAS NOT BEEN SHUT DOWN.
-- It is lifecycle state, not a consent state, and final() reads it to know
-- what is still owed a shutdown.
local analytics_running = false
local crash_running = false
-- A shutdown() still closing the analytics client: it answers on a later
-- frame, and the flag above stays set until then. A reconcile pass that meets
-- it owes one more pass once the close has ended.
local analytics_closing = false
local reconcile_owed = false

-- The player's standing answer, and the notice text it was given against. It
-- SURVIVES a suspension — a plan expiring is not a reason to ask again — and
-- is discarded only when the text or language changes, because then the answer
-- was given to a notice this player never saw.
local answered = nil
local notice_open = false
-- ⚠ THE SCREEN CAN BE OVERTAKEN. A notice is the one place in this flow where
-- an unbounded amount of real time passes with the player somewhere else, and
-- the world can change under it — most sharply when the host's age step
-- corrects the band to minor or unknown. The counter below rises when that
-- happens; an answer arriving from a screen opened under an older one is not
-- stored, because it belongs to a question this flow is no longer asking.
local notice_generation = 0

-- The plan's own deadline, in seconds on the clock below. Cache expiry
-- protects the next lookup and stops nothing that is already running.
local elapsed = 0
local revalidate_at = nil

-- ⚠ A VERDICT WITH NO LIFE IS NOT RUNNABLE, and scheduling by it directly is a
-- spin. max_age_seconds = 0 means "do not reuse this": it authorises the one
-- answer and nothing after it, so valid_for_seconds is 0 and there is no
-- window in which a lane could run. Re-resolving every frame is a flood
-- against the resolver dressed up as diligence, so the retry is bounded and
-- backs off.
local MIN_REVALIDATE_SECONDS = 30
local MAX_REVALIDATE_SECONDS = 300
local revalidate_backoff = MIN_REVALIDATE_SECONDS

-- This quick start shows the direct integration path without a Mode B
-- identify-retry state machine. Production retry requirements are listed
-- in the README under "host requirements".

-- Where this example parks a remote-config value; your game reads it wherever
-- it needs the tuned number.
local spawn_rate = 1.0
```

Keep one policy context and resolve it on every trigger. The lookup uses
`app_url` by default. If your deployment serves the consent policy lookup on
the analytics origin, prefer `ingest_url` in that context. See the
[configuration guide](configuration.md) for native
connection handling.

<!-- doc-region: policy-context -->
```lua
-- The policy context, in one place, because it is resolved on every trigger
-- and several copies is how they drift apart.
local function policy_context()
	return {
		app_url = "http://localhost:8082",
		workspace_key = "workspace-example",
		app_key = "app-example",
		environment_key = "develop",
		app_version = "1.0.0",
		locale = "en",
		platform = platform.detect(),
	}
end
```

**The age step is yours and it comes first.** An unknown or minor band means
minimised handling: the analytics question is not put at all, and the crash
lane stays shut whatever the plan's `crash_profile` says.

<!-- doc-region: host-age-band -->
```lua
-- ⚠ YOUR AGE STEP GOES HERE, AND IT COMES FIRST. The policy endpoint is
-- public and credential-free, so it can never establish anyone's age; the band
-- is the host's own, and an unknown or minor band means minimised handling —
-- the analytics question is NOT put and nothing optional starts. Returning nil
-- means "unknown", which is what a quick start with no age step honestly is.
function host_age_band()
	return nil
end
```

**The screen is yours too.** The current unknown-block guard prevents this
placeholder from opening. Once policy authority is established, it answers with the regime's own
default — off under `STRICT_OPT_IN`, on under `SOFT_OPT_OUT` — which is what a
player who closes it without touching the switch does. It answers from
`update()` rather than synchronously, because a real screen does.

The screen calls `callback(granted, explicitly_decided)`. Pass `true` as the
second value when the player deliberately chooses On or Off; pass `false` for
the untouched default. Explicit Off is persisted as a denial under every
regime. Explicit On is recorded as a grant; an untouched SOFT default writes no
grant or receipt and needs the host's separate non-objection recording path.
This callback does not establish policy authority or enable SOFT processing.

<!-- doc-region: present-notice -->
```lua
-- ⚠ YOUR CONSENT UI GOES HERE. It is a GLOBAL so you can replace it with your
-- own screen when an authenticated policy can authorize that flow.
--
-- Until you replace it, it answers with the REGIME'S OWN DEFAULT, which is
-- what a player who closes the screen without touching the switch does: off
-- under STRICT, on under SOFT. It also answers LATER, from update(), because a
-- real screen does — and an example whose notice answers synchronously gets
-- "nothing before the player's final choice" for free without exercising it.
local pending_notice = nil
function present_consent_notice(decision, callback)
	pending_notice = function()
		callback(decision.analytics_choice_default == consent_policy.CHOICE_DEFAULT_ON, false)
	end
end
```

**One reconcile path for the whole lifecycle.** Given a fresh decision, make
the running lanes match it: it CLOSES on its own authority and OPENS only on
the player's. Read it once and the rest of this section is commentary.

<!-- doc-region: reconcile -->
```lua
local reconcile

local function resolve_and_reconcile()
	consent_policy.prepare(policy_context(), reconcile)
end

-- ⚠ THE ONE PATH. Given a FRESH decision, make the running lanes match it.
-- It CLOSES on its own authority and OPENS only on the player's: a lane the
-- new decision permits still needs an answer, and a resume that could open a
-- lane would be a grant issued by a focus event.
reconcile = function(fresh)
	print("shardpilot consent regime: " .. tostring(fresh.regime) ..
		(fresh.plan_used and "" or " (strict fallback: " .. tostring(fresh.reason) .. ")"))

	-- (a) The notice the standing answer was given against. A different text
	-- version or language means the running grant belongs to a notice this
	-- player never saw, so it stops and the notice is presented again.
	-- ⚠ ONLY A PLAN CAN CHANGE THE NOTICE. A strict fallback carries no
	-- consent_text_version at all, so comparing against it read every outage as
	-- "the text changed" and threw away an answer the player really did give. A
	-- fallback still CLOSES — that is (b) below — it just does not erase the
	-- standing answer.
	if fresh.plan_used and answered
		and (fresh.consent_text_version ~= answered.text_version
			or fresh.presented_language ~= answered.language) then
		suspend_analytics("consent_text_changed")
		-- ⚠ AND THE CRASH LANE GOES WITH IT. The notice the player read is what
		-- the session rests on; a crash reporter left running under text nobody
		-- saw is the same defect as an analytics client left running under it.
		-- It restarts only after the new answer, through the pending-choice
		-- gate in (e).
		suspend_crash("consent_text_changed")
		answered = nil
	end

	-- (b) Whatever this decision closes, closes now.
	-- ⚠ A LANE THE PLAYER NEVER OPENED IS NOT ONE TO CLOSE HERE. The regime no
	-- longer closes the analytics lane by itself: what closes it is the age
	-- step below, or the player's own answer, or a suspension for one of the
	-- named triggers.
	--
	-- ⚠ BUT A REGIME THAT NOW REQUIRES AN EXPLICIT GRANT DOES CLOSE ONE GIVEN
	-- WITHOUT ONE. A non-objection recorded under SOFT is not an explicit
	-- grant, so when STRICT arrives the standing answer no longer satisfies the
	-- regime: the lane stops and the question is put again, with the default
	-- the new plan carries.
	-- No plan_used gate here, unlike the notice-text rule below: a FALLBACK is
	-- the strict regime, and it requires an explicit grant just as a strict
	-- plan does. A grant given explicitly survives a fallback; a non-objection
	-- does not.
	if answered and fresh.explicit_grant_required and not answered.explicit_decision then
		suspend_analytics("explicit_grant_now_required")
		answered = nil
	end
	if fresh.crash_profile ~= consent_policy.CRASH_MINIMAL then
		suspend_crash("crash_profile_off")
	end

	-- (c) The plan's own life. A fallback carries no validity and schedules
	-- nothing: it established nothing that could expire.
	if fresh.valid_for_seconds and fresh.valid_for_seconds <= 0 then
		print("shardpilot: the verdict has no validity window; no lane started")
		suspend_analytics("no_validity_window")
		suspend_crash("no_validity_window")
		revalidate_at = elapsed + revalidate_backoff
		revalidate_backoff = math.min(revalidate_backoff * 2, MAX_REVALIDATE_SECONDS)
		return
	end
	revalidate_backoff = MIN_REVALIDATE_SECONDS
	revalidate_at = fresh.valid_for_seconds and (elapsed + fresh.valid_for_seconds) or nil

	-- (c2) Unknown restrictions cannot authorize any plan-dependent operation.
	-- A known non-empty list also closes this quick start: it has no mapping
	-- from restriction names to individual actions. A player grant lifts neither.
	if fresh.operation_blocks == nil then
		print("shardpilot: operation restrictions are unknown; no lane opened")
		suspend_analytics("operation_blocks_unknown")
		suspend_crash("operation_blocks_unknown")
		return
	end
	if #fresh.operation_blocks > 0 then
		print("shardpilot: the plan carries " .. #fresh.operation_blocks
			.. " operation block(s) this quick start cannot map ("
			.. table.concat(fresh.operation_blocks, ", ") .. "); no lane opened")
		suspend_analytics("operation_blocks")
		suspend_crash("operation_blocks")
		return
	end

	-- (d) The ANALYTICS lane.
	--
	-- This later flow requires established operation restrictions above.
	-- A strict choice defaults off and requires an explicit grant; a regime
	-- default never overrides the independent policy-authority gate.
	--
	-- The AGE step comes first and is the host's own: an unknown or minor band
	-- means minimised handling, so the question is not put at all.
	local band = host_age_band()
	local minimised = band == nil or band == "minor"
	if minimised then
		print("shardpilot: age band unknown or minor; minimised handling, no analytics question")
		suspend_analytics("minimised_handling")
		-- ⚠ AND THE CRASH LANE CLOSES WITH IT, HERE AND AT (e) BELOW. The
		-- comment at (e) claimed an unknown or minor band kept the lane shut
		-- while the code did nothing of the kind: `band` was local to this
		-- block and (e) was reached by fall-through, so a plan carrying
		-- crash_profile "minimal_diagnostics_for_minors" opened a crash
		-- reporter on a MINOR. That profile is a release-2 path needing a
		-- reviewed child flow this quick start does not have.
		suspend_crash("minimised_handling")
		-- ⚠ AND THE FRESH ANSWER DOES NOT SURVIVE THIS BRANCH. Suspending a
		-- lane leaves `answered` standing on purpose — a plan expiring is no
		-- reason to ask again — but an answer given moments ago under a band
		-- that has since been corrected is a different thing: keeping it meant
		-- that when the band later read eligible again, start_analytics
		-- recorded that grant WITHOUT PRESENTING A NOTICE. One screen, one
		-- answer, a correction in between, and a consent receipt written for a
		-- player who was never asked a second time.
		--
		-- WHICH STATE IS KEPT AND WHY: a standing decision that was already
		-- ESTABLISHED AND RECORDED survives (fresh_answer is nil once the
		-- receipt landed), because it belongs to a notice the player did see
		-- and a write that completed. Only the unrecorded, in-flight answer is
		-- discarded — and a notice still open is voided, so the answer that
		-- arrives from it is not stored either.
		if answered and answered.fresh_answer then
			answered = nil
		end
		if notice_open then
			notice_open = false
			notice_generation = notice_generation + 1
		end
	elseif analytics_closing then
		-- ⚠ A LANE STILL CLOSING CANNOT OPEN OR ASK YET: init() is refused
		-- until the close answers. This decision is not kept for later; the
		-- policy is resolved again, fresh, once the close has ended (update()).
		reconcile_owed = true
		return
	elseif not analytics_running then
		if answered then
			if start_analytics(answered.granted, fresh, answered.fresh_answer == true, answered.notice, answered.explicit_decision) then
				answered.fresh_answer = nil
			end
		elseif not notice_open then
			notice_open = true
			local generation = notice_generation
			local presented_notice
			if fresh.plan_used then
				presented_notice = {
					notice_version = fresh.consent_text_version,
					notice_locale = fresh.presented_language,
					policy_version = fresh.policy_version,
				}
			end
			present_consent_notice(fresh, function(granted, explicitly_decided)
				if generation ~= notice_generation then
					-- The band was corrected while this screen was open. The
					-- answer belongs to a question no longer being asked, and
					-- storing it is how it gets recorded later without asking.
					print("shardpilot: consent answer discarded; the age band changed "
						.. "while the notice was open")
					return
				end
				notice_open = false
				answered = {
					text_version = fresh.consent_text_version,
					language = fresh.presented_language,
					notice = presented_notice,
					granted = granted,
					-- Keep what the player did, rather than the old regime.
					-- Off is always a decision; SOFT On needs the host's
					-- explicit-choice signal to differ from its default.
					-- A strict answer retains its existing decision semantics.
					explicit_decision = explicitly_decided == true or granted == false or fresh.explicit_grant_required,
					fresh_answer = true,
				}
				-- Re-resolve after the answer and fence responses dispatched
				-- before it; the earlier decision is not fresh authority.
				consent_policy.invalidate()
				resolve_and_reconcile()
			end)
			return
		else
			return
		end
	end

	-- (e) The CRASH lane, decided separately — the analytics answer does not
	-- close it, and a permitted crash profile does not open analytics. It is
	-- reached only once no choice is pending: the crash reporter is a capture
	-- hook, and the first-run guarantee is that none exists before the player's
	-- final choice.
	--
	-- ⚠ crash_profile "off" MEANS "THE RESOLVER OFFERS NO APPROVED CRASH
	-- PROFILE IN THIS RELEASE" — it is what every request is answered with
	-- today. It does NOT amend a host's own separately reviewed crash gate:
	-- a host that has one (its own basis, its own opt-out, minors forced off)
	-- keeps it running unchanged. A host WITHOUT one keeps the lane closed
	-- under "off", which is what this quick start does, because a quick start
	-- has no reviewed gate. Either way an unknown or minor band keeps it shut —
	-- `minimised` is that band, read above and tested here so the sentence is
	-- the code rather than a promise about it.
	if fresh.crash_profile == consent_policy.CRASH_MINIMAL and not crash_running
		and not minimised then
		start_crash()
	end

	-- The SERVER-SIDE analytics lane is a BASIS, not a toggle, and this example
	-- sends nothing on it. If your backend does, gate it on
	-- fresh.server_analytics, whose only value in this release is "denied".
	-- The objection route is manual — the rights page or the privacy address —
	-- and nothing in this SDK can record or satisfy it.
	if fresh.server_analytics == consent_policy.SERVER_ANALYTICS_DENIED then
		print("shardpilot: server-side analytics denied")
	end

	-- ⚠ THE NOTICE IS THE RESOLVER'S WORDS, CARRIED VERBATIM. It says what
	-- kind of answer this is; show or log it as your contract requires, and do
	-- not summarise it.
	if fresh.notice then
		print("shardpilot policy notice: " .. fresh.notice)
	end
end
```

For multiple independent clients, use the instance API instead of the
singleton:

<!-- doc-region: none -- the module surface, not the integration flow -->
```lua
local sdk = require "shardpilot.sdk"
local client = sdk.new(config)

client:identify("user-123")
-- Call from the consent dialog for both a grant and a withdrawal.
local function on_analytics_choice(granted)
    local applied, reason, warning = client:set_consent(granted)
    if warning then print("consent warning", warning) end
    if not applied then print("consent refused", reason) end
    return applied
end

-- Wire the decision and button messages to this script.
function on_message(self, message_id, message)
    if message_id == hash("analytics_choice") and type(message.granted) == "boolean" then
        on_analytics_choice(message.granted)
    elseif message_id == hash("play_pressed") then
        client:track("play_cta_click", { cta_source = "main_menu" })
    end
end

function final(self)
    client:shutdown(10, function(ok, code) print("shutdown", ok, code) end)
end
```

Most methods return `ok, err` so callers can branch on failures (e.g.
`not_initialized`, `consent_pending`).

[`flush(timeout_seconds, callback)`](configuration.md#flush) starts no further
event batch once its deadline is reached, including on synchronous HTTP bridges.
Time spent acquiring a token counts toward that deadline. Unsent events remain
queued or spooled for a later dispatch.
The call owns the exact summaries its own step builds. A summary created by a
synchronous host hook during dispatch does not extend the call or supply its refusal.
While shutdown drains, experiment persistence and owed facts continue; assignment
revalidation stops, including mismatch correction fetches, grammar retries and
work between keys when a host hook starts shutdown. Grammar recovery also leaves
the current subject intact while closing.

Platform and experiment-transport detection request system information with
`ignore_secure = true`, omitting engine-protected identifiers. Platform names and
the `other` fallback retain their existing behavior; see the
[iOS privacy guide](ios-privacy.md#engine-apis-and-system-information-minimization).

## AI-assisted integration

Connecting a game with an AI coding tool (Claude Code or similar)? Point it at
[`.claude/skills/connect-a-game/SKILL.md`](../.claude/skills/connect-a-game/SKILL.md).
It is one page: what every game sends, with the calls, and the check that all of
it has arrived.

For the details this repo ships a second, customer-facing integration skill at
[`.claude/skills/shardpilot-defold-integration/SKILL.md`](../.claude/skills/shardpilot-defold-integration/SKILL.md)
— point your tool at it for the install paths, credential rules, the
consent-first contract, and a verify-your-integration checklist, all written
against this SDK's source. Claude Code picks it up automatically when working
inside this repository. The ShardPilot docs site (`docs.shardpilot.com`) is
pre-launch and not yet live; once it launches it will also publish an
`llms.txt` family for machine consumption — until then, this repository's
README, `docs/`, and the skill above are the reference.

## Configuration

Canonical analytics scope configuration was introduced in `v0.13.0` and requires an ingest
consumer that accepts canonical scope keys. The new tag is pending until owner
tagging; earlier tags retain their own contract. Supply workspace, app and environment keys; database row
IDs are not substitutes. The old configuration names are refused, including
when mixed with the canonical names.

`init(config)` / `new(config)` take a Lua table. Required: `ingest_url`,
`workspace_key`, `app_key`, `environment_key`, and **exactly one** of
`token_provider` (Mode B) or `publishable_key` (Mode A) — see [Authentication](#authentication).

Unsupported keys return `unknown_config_key`, including misspellings and keys
belonging to the other client. A constructor returns `nil, code`; a facade
`init` returns `false, code`, before storage, token callbacks or HTTP work.
See the [configuration guide](configuration.md) for the error behavior.

Constructors capture the table's raw entries once before validation or host
hooks. Metatable-provided fields are absent; use explicit table entries for
required options. Later changes to the caller's table do not change the captured
configuration. Function options retain their normal callback behavior.

The module holds one default client. While it is being constructed, remains
live or is still closing, another `init(config)` returns
`false, "already_initialized"` without constructing a replacement. Call `init`
again once `shutdown()`'s callback has run: the default client is released when
it is torn down. A refused configuration leaves the module available for another
initialization attempt. `new(config)` creates an independent client instance.

| Field | Default | Notes |
|---|---|---|
| `ingest_url` | — (required) | `https://…`, or `http://` only for `localhost`/`127.0.0.1`/`::1`; no query/fragment/path |
| `app_url` | `nil` | Application-service base URL (same shape rules as `ingest_url`); a **separate** service from the ingest endpoint. Requires `publishable_key` — see [Remote config](#remote-config) |
| `remote_config_enabled` | `false` | Enables remote config; requires `app_url`. Setting an address alone does not enable fetches. Experiments have their own switch. |
| `remote_config_attributes_enabled` | `false` (dark) | Opt-in: fetches carry the attributes stored via `set_remote_config_attributes` as query parameters — only while consent is **granted** (unknown/denied fetch without identity or attributes). Requires `app_url` — see [Remote config](#remote-config) |
| `experiments_enabled` | `false` (off) | Opts into the experiment-assignment consumer. Requires **both** `app_url` and `publishable_key` — see [Experiments](#experiments) |
| `play_install_referrer_enabled` | `false` | Enables [Google Play install attribution](configuration.md#google-play-install-attribution) with the optional Android bridge. |
| `purchase_reference_enabled` | `false` | Enables [purchase reference](configuration.md#purchase-references) requests. |
| `feedback_sender` | omitted | Host callback for [player feedback](configuration.md#player-feedback). |
| `promotions_enabled` | `false` | Enables the [More Games shelf and custom cards](configuration.md#promotions). Supply the app endpoint, publishable key and app version. |
| `promotions_placements` | omitted | Optional distinct placement keys for the lineup request. Pass the chosen shelf placement to `show_more_games_shelf`. |
| `promotions_store` | inferred from platform | Overrides the default store with `google_play` or `app_store`. |
| `workspace_key` | — (required) | Tenant key |
| `app_key` | — (required) | Product key |
| `environment_key` | — (required) | Environment scope (e.g. `local` / `develop` / `stage` / `prod`); any non-empty string is accepted |
| `token_provider` | — | **Mode B** (one of `token_provider`/`publishable_key` required): `function(callback)` → `callback(token, expires_at_unix_ms, err)` |
| `publishable_key` | — | **Mode A** (one of `token_provider`/`publishable_key` required): non-secret publishable `sp_ingest_…` key used directly as the `Bearer` |
| `source` | `"client"` | One of `client`, `server`, `backend` |
| `transport` | omitted | Optional string label on `network_summary`, such as `"websocket"`; non-strings return `invalid_transport`. This does not select the SDK HTTP transport. |
| `app_version` | `nil` | Sent in the event envelope and required for Promotions lineup requests. |
| `app_build` | `nil` | Sent in the envelope |
| `platform` | auto-detected | Analytics uses the detected or configured canonical value; missing or unknown values use `other`. See `docs/configuration.md`. |
| `anonymous_id` | generated | UUIDv7 generated on first init if not provided Limited to 512 bytes before persistence. |
| `user_id` | `nil` | Initial known-user attribution |
| `batch_size` | `25` | Flush trigger, 1–100 |
| `rejection_capacity` | `64` *(new in `v0.10.2`)* | Retained per-event rejection entries (positive integer); see [Batch verdicts](#batch-verdicts). |
| `buffer_size` | `1000` | Max queued events (≥1); cross-SDK canonical default |
| `flush_interval_seconds` | `15` (was `1`) *(new in `v0.10.2`)* | How long a **partial** batch waits after the first session event. The first admitted event triggers delivery on the next update (>0). Not a heartbeat — an empty queue publishes nothing. A full `batch_size` publishes immediately and `flush()` on demand; retry pacing runs on its own clock and does not follow this value *(new in `v0.10.2`)*. |
| `session_timeout_seconds` | `30` | Background timeout in seconds (>0, finite). Forward window events to `on_window_event` to enable it. |
| `foreground_idle_timeout_seconds` | `1800` | Inactivity timeout in seconds (>0, finite). Advance the SDK with `update(dt)`. |
| `http_timeout_seconds` | `15` | Per-request timeout (>0) |
| `request_compression_enabled` | `true` *(new in `v0.10.2`)* | Compress analytics batch bodies over 1 KiB with `Content-Encoding: deflate` (RFC 1950 zlib — see [Request compression](#request-compression)). Sub-threshold bodies go uncompressed: zlib framing makes a single-event batch bigger, not smaller. No-op on engine versions without the `zlib` module. |
| `token_refresh_lead_seconds` | `60` | Refresh lead before token expiry (≥0) |
| `spool_enabled` | `true` | Durable offline event spool ([details](#offline-durability-event-spool)); `false` also clears a previously persisted record at init |
| `spool_max_events` | `500` | Max spooled entries (≥1); oldest evicted first |
| `spool_max_bytes` | `262144` | Approx. spool size budget (1024–393216); oldest evicted first |

**One client per app.** Keep one live client per configured app
(`workspace_key` and `app_key`) in a process. A second `new(config)` returns
`nil, "storage_scope_in_use"` before reading or writing storage; `init(config)`
returns `false` with that error when a `new` instance already owns its app. Changing
the environment does not create a separate storage scope. To replace a client,
call `shutdown()` and wait for its callback, then create the next one. Teardown
discards remote-config responses still in flight and cancels their callbacks.
Failed construction and collection of an unreachable client also release ownership.
Different raw workspace/app keys have distinct scopes, including punctuation and
case differences. Clients of different apps are independent; create each with
`new(config)` and keep every instance (`init` holds one default client). See
[`docs/configuration.md`](configuration.md#one-client-per-app).

Set `ingest_url` to `https://ingest.shardpilot.com` for ShardPilot-hosted
analytics. Use your test environment's ingest URL for local development and evaluation.

## Batch verdicts

A `202` batch response is a transport completion, not confirmation that every event was accepted. The SDK retains each rejected event's ID, status, code, and message in an in-memory rejection ring (default 64 entries, configurable, oldest evicted first), while the rejection counter remains cumulative. A configured logger or observer handles diagnostics; otherwise the default channel warns for the first ten rejected events, then once per previously unseen code, retaining at most 64 code keys to bound both memory and session output. Logging limits never suppress the ring. Terminal rejections leave the retry spool and are not resent; accepted siblings settle once. Where a flush result is available, inspect its rejected count and retained entries even when transport completion succeeded. Use the public ring accessor for automatic publishes too. The ring is diagnostic history for this client instance, not durable storage or a retry queue; restarting the client clears it.

For the [ingest batch contract](https://docs.shardpilot.com/api/ingest/#batch-verdicts),
read `client:get_rejections()` or the initialized singleton's
`shardpilot.get_rejections()`. They return oldest-first copies containing
`event_id`, `status`, `code`, and `message`. Set `rejection_capacity` to a
finite positive integer (default `64`); invalid values fail initialization with
`invalid_rejection_capacity`. This surface is new in `v0.10.2`.

A parsed `202` that contains rejections settles its events, so
[`flush()`](configuration.md#flush) answers success for them. `snapshot().rejected`
counts the server's cumulative rejected totals; `last_event_issue` retains the
latest non-accepted status and code. The ring also records automatic publishes.
Only per-event `rejected` entries enter it; whole-batch errors and other statuses
continue through their existing counters and diagnostics. Configure
`diagnostics = function(issue) ... end` to replace the default `print` warnings.
Even if this hook mutates its issue or throws, the retained copy survives.

## Authentication

The ingest endpoint accepts two credential kinds; configure **exactly one**:

- **Mode B — `token_provider`**: an async function yielding a short-lived per-tenant
  ingest JWT minted by your backend. The SDK manages refresh, expiry-lead, and 401-retry.
- **Mode A — `publishable_key`**: the non-secret publishable `sp_ingest_…` key, used directly as
  the `Bearer`. Safe to embed client-side, never expires, no token round-trip.

Set `token_provider` for token-based ingest (Mode B) or `publishable_key` for
Mode A. Without either credential, initialization returns `auth_required`.
Both modes send the anonymous ID. You can supply both credentials with
`app_url` or client purchase references. Otherwise initialization returns
`auth_mode_conflict`. Setting `app_url` requires the publishable key even
in Mode B (`remote_config_publishable_key_required`).

For [purchase references](configuration.md#purchase-references), set
`purchase_reference_enabled = true` and call `sdk.fetch_purchase_reference(callback)`
before checkout. The SDK uses the publishable key for this request. Check
that the installation's analytics grant was recorded. A qualifying grant
refusal can leave a durable receipt pending until a later launch.

## Wire contract

The SDK sends `POST {ingest_url}/v1/events:batch` with app-first fields:
`event_id`, `schema_version`, `event_name`, `source`, `event_ts`,
`workspace_key`, `app_key`, `environment_key`, `session_id`, `session_sequence`,
`platform`, `app_version`, `app_build`, and optional `props` and `context`.
Empty or absent event properties are omitted from new envelopes, so their wire
shape does not depend on how the host JSON encoder treats an empty Lua table.
Non-empty properties keep their values, including nested arrays.

Legacy public-SDK fields are **never** emitted: `project_id`, `game_id`, `env`,
`event_ts_server`, `event_seq_session`, and top-level `build_version`. Of these,
`project_id`, `game_id`, `event_ts_server`, `event_seq_session`, and
`build_version` are CI-guarded by
[`scripts/check_library.sh`](../scripts/check_library.sh). See
[`docs/events.md`](events.md).

The SDK sends no `X-ShardPilot-Schema-Revision` header. There is no schema-set
revision setting or exported default digest;
`shardpilot.supports("schema_revision_declaration")` returns `false`.
Individual event envelopes keep their existing `schema_version`.

Every request to a ShardPilot service (event batches, consent receipts, crash
reports, remote config, experiment assignment and apply, and the consent-policy
request) carries `X-ShardPilot-SDK: defold/<version>`, where `<version>` is
`shardpilot/version.lua`'s release constant without build metadata. The SDK sets
no `User-Agent`. An HTML5 build needs a server whose CORS allows this header.

## Offline durability (event spool)

Spool replay preserves stored event names and the platform chosen when each envelope was built.

Player devices go offline and games get killed mid-session. To keep those
events, the SDK persists undeliverable event envelopes to a small durable
per-app spool and re-sends them on a later launch. Enabled by default
(`spool_enabled = true`).

**What is spooled, and when.**

- A batch whose publish failed for a **transient** reason such as an
  unreachable network, timeout, HTTP `408`, `421`, `429`, `5xx`, or `404`
  without a typed ingest error. In-process and spool retries preserve the
  original event IDs and follow the existing delivery deadlines. A typed
  HTTP `404` settles the batch as a refusal. A Mode B `401` can retry with a
  fresh token. A Mode A `401` is terminal.
- The **undelivered remnant at `shutdown()`** (queue, the batch on the wire,
  owed summaries). `shutdown()` writes it to the spool as soon as it starts,
  so a process that ends before the answer loses nothing, and its delivery
  removes that copy. What is still undelivered at the deadline stays in the
  spool and the callback answers `false, "pending"`. "Durably" is strict: on
  a runtime without the save-file API (where the spool falls back to process
  memory), with the spool disabled, or when the caps would evict part of the
  remnant, the client still tears down at the deadline, the callback answers
  `false, "spool_persist_failed"`, and a `shutdown` diagnostic names what was
  lost. A **permanent** rejection during the final flush answers that
  refusal's code. A consent receipt safe in the durable consent outbox
  re-sends next launch; one that cannot be stored is retried until the
  deadline and then reported the same way (see
  [Privacy & consent](#privacy--consent)).
- An explicit **`persist()`** snapshot (instance + singleton): writes every
  undelivered event to the spool without sending or tearing down, while the
  client keeps running. It reports `false, "spool_persist_failed"` when the
  snapshot could not be durably and fully captured (same strictness as
  `shutdown()`).
- **With experiments enabled, two more lifecycle failures exist — and the two
  methods report the same debt differently.** Both refuse to claim safety
  while something owed has not been captured, but the code depends on which
  debt and which call:

  | Owed debt | `persist()` reports | `shutdown()` answers at its deadline |
  |---|---|---|
  | assignment-cache write still failing | `experiments_pending` | `spool_persist_failed` |
  | application not sealed, or sealed fact not captured | `experiments_pending` | `spool_persist_failed` |

  `persist()`'s code is **retryable**, exactly like `spool_persist_failed`:
  drive `update()` and call again. `shutdown()` retries the same debt itself
  until its deadline, then tears down and names it in a `shutdown`
  diagnostic.

  The table describes `persist()` **only when the spool is enabled**. With
  `spool_enabled = false`, `persist()` returns `false, "spool_disabled"`
  before it looks at experiment debt at all, so neither row can be returned —
  a host waiting for `experiments_pending` there would wait forever. The
  assignment-cache sync still runs first in that mode, so a spool-less
  configuration converges its cache; it is only the *reporting* that stops at
  `spool_disabled`. `shutdown()` is unaffected.

  Exposure debt also holds the **Mode B anonymous-id rotation**:
  `set_anonymous_id` refuses with `events_pending` while an experiment
  exposure is still owed, alongside the queue and spool conditions it already
  checked. Flushing the ordinary queue is not always enough — an exposure can
  stay owed behind earlier queue pressure — so a host that rotates identity
  must drain and retry rather than assume one flush cleared the way.

  One rotation refusal does **not** clear by draining:
  `set_anonymous_id` returns `false, "consent_evidence_unreadable"` when the
  retained consent-receipt trail on disk exists and could not be read, so a
  stored grant is being withheld for this session. That trail may hold a
  refusal by the CURRENT anonymous id, and rotating would carry the withheld
  grant onto a new one — where a healed trail's old-id receipts are treated
  as another actor's and dropped, reopening analytics against a refusal that
  was never resolved. Recovery is a **fresh decision**: call `set_consent`
  with the choice the user makes now, which supersedes whatever could not be
  read and releases the rotation. Flushing, waiting and retrying will not
  clear it — nothing is pending to drain. Re-asserting the id already in
  force is a no-op and is never refused.
- Permanent `4xx` rejects are **never** spooled — they would fail forever.

**Resend.** On the next `init`/`new`, spooled envelopes are re-sent through
the normal publish machinery — chunked to `batch_size`, **before** fresh
events, honoring the same token, consent, `Retry-After`-deferral, and backoff
gates. Envelopes are stored and re-sent **verbatim**: the `event_id` and
`event_ts` stamped at `track()` time are never rebuilt, so the ingest service
de-duplicates a re-send that raced an original delivery. Entries leave the
spool when the server acknowledges their batch (2xx) — ack-based removal
keyed by `event_id` — or when a re-send is permanently rejected (surfaced via
the `diagnostics` hook with `scope = "spool"`). A transient re-send failure
keeps the entry for a later launch while its delivery age remains eligible. If the removal rewrite itself hits
a storage error, the entries stay marked settled and the rewrite is retried on
the flush cadence until it lands. A server-requested delay also survives a
relaunch: when a `429` `Retry-After` arrives while a batch is spooled, the
deadline is stored with the record, and a launch inside that window waits out
the remainder before re-sending (bounded by the same 24-hour clamp as the
in-process deferral).

When experiment withdrawal empties the restored work, its deadline is removed
from the spool too. A failed deadline-only rewrite retries at `flush()`,
`persist()` and `shutdown()`, even when no new event needs appending. Deadlines
for remaining restored work or a retained batch stay effective.

**Delivery age.** Each accepted event has a local intake clock, separate from
`event_ts`. Events expire seven days after intake. A try without an answer sets
no limit of its own: the event is repeated under its original ID, and counts once
by it.
A request already handed to HTTP settles its actual response even if consent
changes before the reply. A failed old attempt cannot retry under a new grant.
Retries never renew the seven days. Expiry is checked after serialization and
before `http.request`, for live batches as well as restored spool entries.
Eligible members retain their original envelope bytes and IDs. Expired members
are dropped individually, counted in `snapshot().spool_expired`, and reported
with diagnostic code `spool_expired` and their original `event_id`.
A batch emptied by preflight expiry counts as a successful local drain for
`flush()` and `shutdown()`, without an HTTP request.
If removing expired records fails at startup, the normal flush cadence retries
the cleanup after storage recovers, even when no events remain to publish.

The spool stores the intake time as local metadata outside the wire envelope.
Sending never waits for the disk: a batch leaves also when the storage cannot be
written. A missing or invalid intake time counts as expired. One ahead of the
device clock, which was set back since, starts again. `Retry-After` cannot extend
the seven days.
Use only [one live client per app](#configuration); shut down the old client
successfully before constructing its replacement.

**Caps.** The spool is bounded by `spool_max_events` (default 500) and
`spool_max_bytes` (default 256 KB, max 384 KB to keep headroom under the
save-file API's documented 512 KB per-record cap; the size estimate is
approximate). Over a cap, the **oldest** entries are evicted first. When the
eviction reaches into the batch being captured itself, `shutdown()` /
`persist()` report failure (the in-memory copy is kept for in-process retry)
rather than claiming the whole remnant is safe. The caps are re-applied to a
previously persisted record at load, so lowering the budgets trims an old
record (oldest first) durably.

**Consent & identity.** A persisted "denied" consent decision clears the spool
at load without sending anything — the purge runs even when the record cannot
be read (a corrupt record is still cleared); `set_consent(false)` at runtime
purges it too. A denied player's events never linger on disk. If the durable
purge itself fails (a storage error), `set_consent(false)` returns
`true, nil, "spool_purge_failed"` and the spool goes **fail-closed** — nothing is
appended, loaded, or re-sent — while the purge is retried at later dispatch
points (and at the next launch) until it lands; calling `set_consent(false)`
again retries it immediately. Revocation cleanup completes **before** a new
ordinary grant takes effect: an otherwise permitted `set_consent(true)` while that purge is still owed
retries it first and, if it still fails, returns `false, "spool_purge_failed"`
without applying the grant — the persisted decision stays denied, so a
relaunch cannot replay the pre-revocation record. A configured
`anonymous_id` override that replaces a DIFFERENT persisted identity boots a
**fresh identity** in both auth modes: consent starts `unknown`, the
previous actor's spool is purged at init, and their persisted decision is
never applied to the new actor (see [`docs/privacy.md`](privacy.md)).
Within a restored grant, Mode B tokens are minted bound to the *current*
anonymous ID — so when the stored anonymous id itself was replaced at load
(the corrupt/oversized-record self-heal), spooled envelopes carrying the
previous one are dropped from the record at load (surfaced via the
`diagnostics` hook as `scope = "spool"`, code `identity_changed`) instead of
being re-sent into a guaranteed rejection; Mode A has no token binding and
re-sends historic-identity envelopes unchanged. Disabling the spool
(`spool_enabled = false`) also deletes any previously persisted record at the
next init. The spool stores the envelope fields already bound for the wire and the local
intake times — never tokens. See [`docs/privacy.md`](privacy.md).

**Recommended: forward your window events.** The SDK never installs global
listeners itself — on mobile an iconified app can be killed without `final()`
ever running. Defold keeps a **single** window listener (`window.set_listener`
replaces any previously set one), so add the call inside your existing
listener rather than registering a new one:

<!-- doc-region: none -- the Defold window listener, quoted from the engine API rather than from the example -->
```lua
window.set_listener(function(self, event, data)
  -- ... your existing resize/focus/iconify handling ...
  shardpilot.on_window_event(event)
end)
```

`on_window_event` snapshots like `persist()` on a background signal and
returns its result. Both include the sums and starts of the optional
[gameplay module](events.md#core-screen_view-feature_used-start_tutorial-and-optional-gameplay-layer-shardpilotgameplay)
that wait. It attempts to send the queue immediately, including
`app.backgrounded` with integer `props.active_seconds` for an admitted session.
The SDK skips that event if the host already reported it. Network delivery
remains best effort. See [pause delivery](configuration.md#pause-delivery).

Session boundaries work as follows.

- **Which events count.** On mobile and web, focus lost and gained. On desktop,
  only iconify and deiconify: a focus loss there is alt-tab, and the game keeps
  running. The engine exports the iconify constant as `WINDOW_EVENT_ICONFIED`,
  while its documentation spells `WINDOW_EVENT_ICONIFIED`; either is accepted.
  Other events are ignored.
- **Idle boundaries.** `update(dt)` closes a foreground session after
  `foreground_idle_timeout_seconds` without activity. A pause of at least
  `session_timeout_seconds` closes the session on resume. The first due
  deadline wins. The end has reason `idle_timeout` and is stamped at the
  deadline, clamped to now on a clock rollback and to the last event if later.
- **Activity.** An accepted host `track()` call refreshes the idle clock by
  default. Use `mark_activity()` for player input that has no event. It emits
  nothing and returns `false, "session_inactive"` if the session is absent or
  expired. Use `track(name, props, context, { session_activity = false })` for
  periodic telemetry. Passive tracks and summaries neither refresh nor start a
  session. A client-source passive track without a live session returns
  `false, "session_inactive"`.
- **Resuming.** A resume by itself queues no start. The next accepted
  meaningful event queues one start and then the event under the new ID.
  If fewer than two queue slots are free, the pair stays owed. With a
  one-slot queue, use an explicit `session_start()` and flush before tracking.
- **Replacing an open session.** `session_start()` first queues its
  `app.session_ended` with reason `session_start`, then the new session's start.
  Both events share the boundary timestamp, never before the old session's
  last event even if the wall clock moves back, and retain their own session
  ids and sequences. Replacement requires two free queue slots; `false,
  "queue_full"` leaves the existing session unchanged. Flush and retry; with
  `buffer_size = 1`, explicitly end and flush the old session before starting
  the next. Invalid start properties also leave the old session unchanged.
- **A session that opens in the background is paused from its own start.**
  That covers the next session after a boundary run by host activity, a
  `session_start()`, and a session the next event opens. A second stay of
  `session_timeout_seconds` or longer therefore ends it too, stamped
  `session_timeout_seconds` after it opened and never before its own last
  event.
- **Sampling.** Frames and network observations after an idle deadline stay
  outside that session. Its final summaries use its ID and end timestamp.
- **What it never does.** A session you ended or replaced during the stay is
  not ended by it. `session_end()` or `shutdown()` over an expired deadline gives
  that single end, and opens no session only to end it. A `session_start()`
  over an expired deadline ends the timed-out session first, then starts the one
  next session. Without an analytics admission basis, it closes the session
  locally and sends nothing.
- **Elapsed time** is the larger of wall time and the summed `update(dt)`, so
  a backward clock correction is covered while frames run (a minimised desktop
  game).
- ⚠ **Limit: a backward clock correction during a mobile stay.** No frames
  run while a mobile app is suspended, and pure Lua reaches no monotonic clock.
  So a backward wall-clock correction during a mobile background stay can hide
  an expired boundary, and the two sessions merge.
- ⚠ **Limit: a kill in the background.** An app killed in the background sends
  no end. Its session ends at its last event.

Events persisted this way are removed from the spool as soon as their normal
delivery is acknowledged, so the snapshot costs nothing when the app keeps
running.


## Request compression

*(New in `v0.10.2`; `v0.10.1` sends every body uncompressed.)*

Analytics batch bodies over 1 KiB are compressed with
`Content-Encoding: deflate`. A batch body is the same envelope keys repeated
per event — close to the best case deflate has — so a full batch comes down to
a few percent of its size. Bodies under the threshold are sent as-is, because
zlib framing costs 6 bytes before the deflate stream's own overhead and makes a
single-event batch bigger rather than smaller.

**Why `deflate` and not `gzip`, when the other ShardPilot SDKs send gzip.** The
engine's `zlib` module produces RFC 1950 zlib framing and nothing else. Framing
gzip by hand needs a CRC32 over the whole uncompressed batch, and there is
nothing to borrow — zlib's own trailer is Adler-32, a different checksum — so
it would mean a pure-Lua CRC32 over tens of kilobytes on the flush path: a
frame hitch traded for the bytes this feature exists to save. The ingest server
reads RFC 1950 on the `deflate` coding for exactly this reason. It is the same
lane, the same body cap, and the same refusal codes as the gzip SDKs.

Three things worth knowing:

- **The ingest body cap applies to the UNCOMPRESSED body.** Compression buys
  throughput, not headroom — keep sizing against `batch_size` as before.
- **A deployment that cannot read the coding never costs you events.** It
  answers `400` with detail code `unsupported_content_encoding`; the client
  stops compressing for the rest of the session and **keeps** the batch,
  re-sending it uncompressed on the next tick. An encoding refusal is the one
  ordinary 400 this SDK does not treat as terminal, because the next attempt
  sends different bytes. The match is on that detail code and never on the bare
  400 — an unrelated validation failure must not change your transport, nor
  start retaining batches the server rejected permanently.
- **Engine versions without `zlib` simply do not compress.** The module is
  feature-detected; its absence is an ordinary uncompressed publish, never an
  error.

Set `request_compression_enabled = false` to opt out entirely.

## Remote config

Teardown cancels in-flight fetch callbacks and discards their responses without
changing the cache or getters. Do not keep host state waiting on such a callback
across shutdown; use the shutdown callback to know when replacement is safe.

Set `remote_config_enabled = true` together with `app_url` and
`publishable_key` before fetching. The switch defaults to `false`; an address
alone does not construct the consumer. Experiments use their own switch.

<!-- doc-region: none -- the remote-config API, which the flow only parks a value from -->
```lua
shardpilot.fetch_remote_config(function(result)
  -- result = { ok, from_cache, error?, values?, version? }
end)

-- Typed getters read the last served snapshot; they never touch the network,
-- never fail, and return the default until config is available.
local spawn_rate = shardpilot.remote_config_number("spawn_rate", 1.0)
local motd = shardpilot.remote_config_string("motd", "")
local hard_mode = shardpilot.remote_config_boolean("hard_mode", false)
```

The fetch uses the publishable `publishable_key` as the `Bearer` and the URL
`GET {app_url}/config/v1/{workspace_key}/{environment_key}` in every consent state.
With granted consent, `X-ShardPilot-Anonymous-Id` carries the persisted anonymous
ID for per-client bucketing. Unknown, denied and forced-minor consent omit the
identity header and all targeting attributes.
The host user ID is never sent; config requests have no body. The endpoint answers
`{ "version": <number>, "values": { key: value } }` with an `ETag`; the getters
serve the `values` map, and `remote_config_version()` reads the wrapper's
`version` only — it is response metadata, never a configuration value.
Replies and cached bodies require the `values` object wrapper. An unwrapped
body is malformed and cannot replace a valid cached snapshot.
Responses are cached in a durable per-app record
(`{scope, etag, body, fetched_at_ms}`) through the same `sys.save` storage
seam as the identity record and the spools.

Fetch semantics:

- **200** — fresh values are served (`from_cache = false`) and the cache is
  overwritten.
- **304 Not Modified** — subsequent fetches revalidate with `If-None-Match`,
  and the cached snapshot is served (`from_cache = true`); the record's
  freshness stamp is renewed (best-effort in the durable record too), since
  the endpoint just confirmed the body as current. A fresher record with a
  **different** body persisted while the request was in flight is never
  displaced by the renewal — a 304 validates at server handling time, not
  delivery time.
- **Transient failure** (offline, a request timeout (`408`), `429`, `5xx`,
  malformed body) — the cached snapshot is served with `from_cache = true`
  and `error` carrying the reason; with no usable cache, or after a terminal
  answer closed the scope (below), the fetch fails.
- **`Retry-After` paces the next fetch.** A `429` or `5xx` that carries
  `Retry-After` (delta-seconds or an HTTP date, capped at 24 hours) opens a
  window for that identity's scope. Until it ends, `fetch_remote_config`
  stays off the network and answers like that response: the cached snapshot
  with the same `error`, or a failure without a cache. It then returns
  `false` with that code. A later `Retry-After` can lengthen the window but
  never shorten it. A response that lands after a newer settled answer, or
  after the identity rotated away from its scope, does not open one.
  Without a readable `Retry-After` nothing is paced.
- **`401`/`403` fails closed** — the fetch reports `unauthorized` and the
  cached snapshot is **not** served, so a revoked or wrong key never keeps
  supplying config. The getters serve your defaults for the rest of the
  session. The cache file is kept: the next session preloads it, and a later
  authorized fetch revalidates against its ETag.
- **Any other status is a permanent failure** — a `404` for a removed
  environment, an unexpected redirect, other `4xx`: retrying cannot help, so
  the fetch fails (`http_<status>`) instead of reporting stale values as a
  healthy `ok = true`. As with `401`/`403`, the getters serve your defaults
  and the record is kept. A `404` whose error envelope carries the exact
  code `remote_config_not_published` means nothing is published, so the
  cached record is cleared too, in memory and on disk.
  A failed removal reports `cache_clear_failed` once for that pending clear.
  Every later fetch retries it, including paced calls and unavailable transports.
  Removal requires a fresh store read and preserves fresher, foreign-scope or
  same-stamp different-body records. A successful `200` or `304` cancels that
  pending removal. Failed-overwrite cleanup follows the same removal rule while
  keeping a just-revalidated body. Pending work is local to this client instance:
  if it ends before storage recovers, a later session may preload the old record
  until an authoritative fetch closes or replaces it.
- **A closed scope serves no cache.** After a `401`, `403` or permanent
  failure, a transient failure, a `Retry-After` window and a missing
  transport all fail instead of serving the cached snapshot. A `200`, or a
  `304` that revalidates the kept record, reopens the scope. Closure lives in
  memory, so it ends with the session.

The cache is scoped to the `(workspace_id, environment_id, client_id,
app_url)` tuple; a record written by any other scope is a miss (its
ETag is never sent, its values never served) and is overwritten by the next
successful fetch. Identifier-free requests use an empty client component, so
identified values and ETags are not reused for them, including on restart.
The scope selected at dispatch also labels the eventual response, even if
consent changes while it is in flight. Rotating the anonymous ID re-scopes
identified fetches. Getters retain the last served snapshot until another
response replaces it or a terminal answer clears it; a consent change alone
does not clear that snapshot.

**Honest boundaries:**

- **Guaranteed:** after one successful fetch, the last-known-good snapshot
  survives restarts and is served offline (from the durable record; on hosts
  without the `sys` save-file API the cache is memory-only and lasts for the
  process lifetime, like the identity record).
- **Not guaranteed / not provided:** the SDK never fetches on its own — there
  is no automatic or interval refresh, no `Cache-Control` interpretation, and
  no push; every fetch is an explicit call. Remote config carries no
  experiment assignment and emits no exposure events — that is a separate,
  default-off plane with its own endpoint and its own consent rule; see
  [Experiments](#experiments). A config body
  large enough to approach the documented 512 KB `sys.save` cap — or any
  body whose durable write fails — is still served and stays the in-process
  offline fallback, but is not persisted (surfaced via `diagnostics`), and
  the older persisted record it superseded is cleared (best-effort; a
  fresher record persisted meanwhile by another client of the same app is
  left in place) so a restart serves the game's defaults rather than
  rolled-back values. Before the first successful fetch on a fresh install,
  getters serve the caller's defaults.
- Fetching remains available in every consent state. The anonymous ID and
  targeting attributes require granted consent; the other states use the
  identifier-free route. See [`docs/privacy.md`](privacy.md).
- **Targeting attributes also require a dark opt-in.** The attribute flag does
  not enable remote config: `remote_config_enabled = true` is needed first.
  With
  `remote_config_attributes_enabled = true`, attributes stored via
  `shardpilot.set_remote_config_attributes({ geo = "US", … })` ride each
  fetch as sorted, percent-escaped query parameters so **server-side**
  delivery rules can target this client (`nil`/empty clears the set; the
  setter is inert while the flag is off). The vocabulary and bounds are the
  experiment consumer's, verbatim: `geo`, `app_version`, `device_type`,
  `install_date`, `user_segment`, plus `custom_attribute_<name>`
  (≤512-byte values, 64-attribute cap; out-of-vocabulary names are dropped
  client-side, never sent). Attributes ride **only while consent is
  granted**: unknown consent or either denied state (forced-minor included)
  uses the identifier-free route without targeting attributes. The fetch
  still happens and serves the configuration published for that route. The SDK
  still evaluates no rules client-side, and the durable cache stays one
  record per (workspace, environment, client, url) scope, targeted or not —
  a cached body may reflect the previously sent attribute set until the
  next successful fetch (documented v1 limit).

## Experiments

**Off by default.** The experiment-assignment consumer is dark behind
`experiments_enabled = true`. While the flag is off — the default — no
experiment code path executes at all: no subject id is minted, no request is
made, no revalidation timer runs, no exposure is emitted, and no new durable
record is written. The public calls answer `false, "experiments_not_configured"`
and the getters return `nil`, so game code that already calls them keeps
running its control experience unchanged.

One deliberate exception, and it only applies to a build that had experiments
**on** in an earlier run: turning the flag back off does not strand whatever
that run left behind. `init()` still reads the small clear marker and filters
any matching experiment facts out of the offline spool, so a
rollback launch cannot replay withdrawn assignment data. A build that has
never had the flag on has no such state, and this path does nothing.

**Enabling experiments takes three config fields, not one.** Setting the flag
by itself is rejected at `init()`:

| Setting this… | …also requires | Otherwise `init()` returns |
|---|---|---|
| `experiments_enabled = true` | `app_url` | `false, "experiments_requires_app_url"` |
| `app_url` | `publishable_key` | `false, "remote_config_publishable_key_required"` |

The assignment endpoint is served by the **same host** as the remote-config
fetch and authenticates with the **same publishable `publishable_key`**, so a valid
experiments configuration always carries all three fields together:

<!-- doc-region: none -- the configuration table, whose fields this section documents one by one -->
```lua
shardpilot.init({
  ingest_url = "https://…",
  app_url = "https://…", -- required by experiments_enabled
  publishable_key = "sp_ingest_…",         -- required by app_url
  workspace_key = "workspace-example",
  app_key = "app-example",
  environment_key = "develop",
  experiments_enabled = true,
})
```

In Mode B, `token_provider` and `publishable_key` are configured *together* (the
documented exception to "exactly one" — see [Authentication](#authentication)):
the token stays the ingest `Bearer`, the `publishable_key` authenticates the
remote-config, assignment and experiment apply requests. Feature-detect the surface before
`init()` with `shardpilot.supports("experiments_assignment")`. The separate
`shardpilot.supports("experiments_age_band")` capability detects the age-band
method; the original experiment capability does not promise that newer method.

### API

The age-band method below is new in **v0.11.0** and is absent from `v0.10.3`;
feature-detect the method as shown below.

<!-- doc-region: none -- the experiments API, which the minimal example does not use -->
```lua
if not shardpilot.supports("experiments_age_band")
    or type(shardpilot.apply_experiment_variant) ~= "function" then
  return -- Keep the control experience on an older SDK.
end

-- Fetch for a player your game has declared adult. `attributes` is optional —
-- (experiment_key, age_band, callback) is accepted too. The synchronous return is
-- DISPATCH status, not the answer: `true` means the request went out and the
-- result will arrive through the callback; `false, err` means the call was
-- refused before dispatch (and the callback still reports that refusal).
-- Read the assignment off the callback -- with one exception: shutdown()
-- cancels the callbacks of requests still in flight, so do not park state
-- that only a callback can release across a shutdown.
shardpilot.fetch_experiment_assignment_with_age_band("menu_layout", "adult", function(result)
  -- result = { ok, from_cache, assigned?, variant_key?, variant_payload?,
  --            version?, boundary?, reason?, error? }
  -- `boundary` is a copy of the server's boundary table, passed through on a
  -- 200 for host introspection (e.g. `assignment_unit`, `production_rollout`).
  -- Read it if you want it; the SDK itself only acts on `assignment_unit`.
  if result.ok and result.assigned then
    local variant = shardpilot.apply_experiment_variant("menu_layout")
    if variant then
      apply_layout(variant, shardpilot.experiment_payload("menu_layout"))
    end
  end
end)

-- With optional targeting attributes (server-evaluated; see below):
shardpilot.fetch_experiment_assignment_with_age_band("menu_layout", "adult",
  { geo = "US" }, function(result) end)

-- Cached getters: never touch the network, never fail, never re-bucket.
-- Both return nil when there is no assignment to serve — treat nil as the
-- control experience.
local variant = shardpilot.experiment_variant("menu_layout") -- variant key string, or nil
local payload = shardpilot.experiment_payload("menu_layout") -- variant payload copy, or nil

-- Call at the point your game acts on the variant. Repeated calls count once
-- per experiment, version, subject and session. No network runs in this call.
local applied, err = shardpilot.apply_experiment_variant("menu_layout")

-- Record an additional explicit application when your measurement needs one.
shardpilot.track_exposure("menu_layout") -- ok, err

-- Outcomes use the last explicit application's pinned inputs. Use integer
-- units (for example, cents), with absolute value at most 2^53.
shardpilot.track_outcome("menu_layout", "purchase_cents", 499) -- ok, err
```

| Call | Returns | Failure codes you can branch on |
|---|---|---|
| `fetch_experiment_assignment(key, [attributes], callback)` | `true` = dispatched, or `false, err` = refused before dispatch; the assignment arrives through `callback` unless `shutdown()` cancels it first | pre-dispatch: `not_initialized`, `shutdown`, `experiments_not_configured`, `experiment_key_required`, `consent_unknown`, `consent_denied`, `http_unavailable`, `json_unavailable`. In the callback's `result.error`: `disabled`, `unauthorized`, `not_found`, `bad_request`, `malformed_response`, `stale_subject`, `superseded`, `consent_unknown`, `consent_denied`, `consent_changed`, `http_0`, `transient_408`, `transient_429`, `transient_<5xx>`, and `http_<status>` for anything unclassified |
| `fetch_experiment_assignment_with_age_band(key, age_band, [attributes], callback)` | The same dispatch status and callback as `fetch_experiment_assignment` | The same failures, plus `invalid_experiment_age_band` for an unsupported band or conflicting canonical attribute, and `invalid_experiment_attributes` for a non-table attributes argument |
| `experiment_variant(key)` | variant key `string`, or `nil` | — (never fails) |
| `experiment_payload(key)` | the variant payload (a copy), or `nil` | — (never fails) |
| `apply_experiment_variant(key)` | variant key, or `nil`; optional `err` | `not_initialized`, `shutdown`, `experiments_not_configured`, `experiment_key_required`, `no_assignment`, `consent_unknown`, `consent_denied`, `queue_full`; a served variant with `serving_pins_missing` or `exposure_no_subject_fact_key` applies without recording |
| `track_exposure(key)` | `ok, err` | `not_initialized`, `shutdown`, `experiments_not_configured`, `experiment_key_required`, `no_assignment`, `consent_unknown`, `consent_denied`, `exposure_no_subject_fact_key`, `serving_pins_missing`, `queue_full` |
| `track_outcome(key, outcome_key, outcome_value)` | `ok, err` | `not_initialized`, `shutdown`, `experiments_not_configured`, `experiment_key_required`, `consent_unknown`, `consent_denied`, `no_assignment` (no explicit application, or authorization/age hold), `invalid_outcome_key` (1–128 ASCII letters, digits, `_`, `.`, `:`, `-`) and `invalid_outcome_value` (an integer with absolute value ≤2^53) |

`queue_full` from an application call means the next analytics session could
not open while its lifecycle events were queued. Flush and retry before acting
on a returned variant. An accepted application or outcome goes into a separate
FIFO of eight records per experiment; overflow drops the oldest with a
`fact_skipped` / `owed_overflow` diagnostic. A full analytics queue keeps an
already sealed record until room is available.

Two callback rules worth internalizing. **Consent can close the plane while a
request is in flight** — a downgrade mid-flight resolves the callback with
`consent_unknown` / `consent_denied`, and a deny→re-grant that raced the
response resolves it with `consent_changed`; all three mean no variant, and
all three reach you through `result.error`, not the synchronous return.
**`shutdown()` cancels in-flight callbacks** — a request dispatched before a
successful shutdown never calls back at all, by design, so never leave state
parked that only a callback can release.

The fetch is
`GET {app_url}/api/cp/v1/runtime/experiments/assignment?app_key=&environment_key=&experiment_key=&subject_key=`
with the publishable `publishable_key` as the `Bearer`. The subject is an
**SDK-minted, SDK-managed** id (`spcid_` + 32 hex) persisted in the durable
identity record: there is deliberately no config field and no setter for it,
it is distinct from the anonymous ID, and it egresses **only** to the configured remote-config host as `subject_key` in assignment
fetches and application requests — never in an analytics event, prop, or
envelope identity.

Its persistence is **best effort, and that has a stickiness consequence.** On
a host with no working save-file backend, or when the durable write simply
fails (diagnosed, not fatal), the minted id stays memory-only — so the next
launch mints a *new* subject, and the server, bucketing on that id, may put
the player in a different variant. Long-run stickiness is only as good as the
identity record's durability on the platform you ship to. This is also why
the id is never host-settable: there is no supported way to pin it yourself.

### Fetch semantics

- **Assigned** — the variant is served (`assigned = true`) and cached in
  memory plus one durable per-app record, so a later launch serves the
  last-known-good variant offline. Stickiness is entirely the server's
  deterministic hash; this client **never re-buckets locally** — the cache is
  a latency/offline device, not an assignment authority. The durable half is
  **best effort**: the record has a fixed size cap and evicts the
  oldest-fetched assignments to stay under it, and on a host without a
  working save-file backend it degrades to process-local memory. An evicted
  or unpersisted assignment keeps serving for the rest of the process, and
  the loss is never a wrong serve — but **recovering it is your call, not the
  SDK's.** The revalidation cadence only refreshes experiments already in the
  cache; it cannot rediscover a key that is missing, so a launch that starts
  without the record stays on the control path until your code calls
  `fetch_experiment_assignment` for that key. Fetch the experiments you care
  about at startup rather than assuming the cache repopulates itself.
- **Variant payloads are copied with a depth limit of 16 nested tables.**
  Both the install and `experiment_payload` use the same bounded copy, and a
  subtree at or below that depth is dropped (`nil`) rather than rejected — so
  a payload nested 16+ deep reaches your game silently truncated. Keep
  variant payloads shallow; they are meant to be configuration, not a
  document tree.
- **Not assigned** — `ok = true, assigned = false`. Known `reason` values are
  absent (a deterministic traffic-gate miss),
  `"targeting_unmatched"`, `"kill_switch"` (an operator kill), or
  `"age_ineligible"` (no eligible adult declaration). Future reason strings
  become `"unknown"` and also install the not-assigned verdict. These outcomes
  drop the cached assignment, and a kill additionally stops any *future*
  exposure for it. It does **not** retroactively suppress a treatment that
  already ran: an exposure still owed at kill time — the variant was applied
  but the fact had not left yet, e.g. the queue was full — is deliberately
  retained and emitted afterwards, because an application that happened is a
  fact about the past. A `experiment_exposure` arriving shortly after a kill
  is therefore expected behavior, not a client violating the kill.
  `"age_ineligible"` is the exception: it withdraws what the refused player
  still owes for that experiment, as described under
  [Declare the player's age band](#declare-the-players-age-band).
- **Unknown assignment units** — a future `boundary.assignment_unit` string
  becomes `"unknown"`; the result is not assigned with reason `"unknown"`.
  It clears the affected cached treatment and creates no new exposure. Only
  `client_id` and `synthetic_subject_key` can install or restore a treatment.
  Other response members remain open; malformed types, nulls, required fields
  and cross-scope answers retain their validation rules.
- **`401`/`403` fail closed** — nothing is served, getters return `nil`, and
  revalidation stops until re-`init()` or a later authorized explicit fetch.
  A `403` with `error.code` `runtime_disabled`, `experiments_disabled`, or
  `experiment_assignment_disabled` reports `result.error = "disabled"` and a
  `disabled` diagnostic with that code. Other `401`/`403` responses report
  `unauthorized`. The durable record is retained except for exact `403`
  `real_subjects_disabled`, which withdraws every cached assignment and owed
  experiment fact.
  Per-experiment response ordering does not suppress these plane-wide refusals.
- **Subject refusals** — exact `400` `subject_id_invalid` or
  `subject_pii_marker` remints the SDK's subject once per process and retries
  with the same targeting attributes and original host-call order, including
  against a later age declaration. Other `400` codes never remint;
  `500` `definition_invalid` keeps the transient/stale policy.
- **Error envelope** — assignment and apply use status plus exact,
  case-sensitive `error.code`. Human messages, retired flat error strings,
  unknown codes, and malformed or ambiguous envelopes grant no special action.
  This build requires a server that supplies the structured SDK error envelope;
  it does not also match older server messages.
- **`404`** — permanent for that experiment key: treated as not-assigned,
  never served stale, and the revalidation cadence stops asking for it.
- **Any other `3xx` or `4xx`** (`302`, `409`, `422` and the like) — terminal
  for that experiment. The fetch fails with `http_<status>`, the getters
  return `nil`, `apply_experiment_variant`, `track_exposure` and
  `track_outcome` return `no_assignment`, and the revalidation cadence stops
  asking for it. A transient failure serves nothing for it either. The cached
  record is kept: an explicit fetch for the experiment that the server
  answers reopens it, and the next session starts from the kept record. A
  non-`200` `2xx` is not terminal and leaves the cached assignment
  serving.
- **Transient** (`429`, `5xx`, `408`, offline, timeout, malformed body) — the
  cached assignment is served with `from_cache = true` and `error` carrying
  the reason (`transient_429`, `transient_<5xx>`, `transient_408`, `http_0`,
  `malformed_response`); `Retry-After` is honored on `429` and `5xx`, as
  delta-seconds or an HTTP date, capped at 24 hours. An unreadable
  `Retry-After` is ignored, and the client falls back to its own jittered
  backoff. **Serving stale is attribute-fenced:** the
  cached assignment comes back only when the failing fetch asked with the
  same normalized targeting attributes it was evaluated under. Fetch the same
  experiment with a different `geo` (or any other changed attribute) and a
  transient failure returns `ok = false, from_cache = false` instead — a
  variant chosen for one targeting context is never handed back as the answer
  to another.

Cached assignments are re-fetched roughly every **300 s (±10% jitter)** while
the SDK is running, consent is granted, and at least one assignment is cached
— that cadence is the SDK's share of the kill-switch reach. Stated honestly:
**an offline client keeps its last-known-good variant indefinitely.**

### Declare the player's age band

`fetch_experiment_assignment_with_age_band` accepts exactly `"unknown"`,
`"under_threshold"`, or `"adult"`. The game determines this band and is
responsible for its declaration as the data controller. This is not age
verification and does not grant analytics consent or override a forced-minor
refusal. The declaration is scoped to this fetch and is sent as `age_band`.
It is retained with a cached assignment for revalidation; the caller's
attributes table is not changed. A client-id assignment cached without any age
declaration (such as one v0.10.x stored) is not restored after a restart: it
serves nothing until the next fetch decides it.

The legacy `fetch_experiment_assignment` remains available and supplies no age
by default. An undeclared player is not eligible for client-id experiments.
A server response with `reason = "age_ineligible"` returns `ok = true`,
`assigned = false`, `from_cache = false`, and that exact `reason`. Like a
targeting miss, it removes the memory and durable assignment and stops its
revalidation; use the normal experience. A later explicit fetch may declare a
new band. A future reason string becomes `"unknown"` and clears the assignment;
it does not acquire the age-specific withdrawal effect.

Unlike the other not-assigned reasons, an `age_ineligible` response also
withdraws what the refused player still owes for that experiment: an exposure
not yet emitted, and every `experiment_exposure` or `experiment_outcome` for
that experiment and player that is queued, held for a retry, or in the offline
spool (including copies a `persist()` already wrote). None of them is sent,
and none replays after a restart. A later `track_outcome` for the experiment
returns `no_assignment`. Other experiments' facts are not affected. The
player's facts are recognized by its subject fact key, taken from the response
or from the player's own cached assignment or owed exposure; when none carries
one, facts already queued or spooled are left as they are, since they cannot
be told apart from another player's. The server issues a new subject fact key
with every published version of an experiment, so the SDK also remembers, per
experiment, the player's earlier keys while facts under them are still queued,
being sent or spooled: a refusal after a republish, or after a kill switch
removed the cached assignment, withdraws those facts too, in the same process
and after a restart. A key is forgotten once its last fact is delivered,
dropped or withdrawn, including cap-retired keys. Memory retains keys even when
the durable history exceeds its cap. Unchanged live history is not rewritten every
update. A batch
that is already being sent when the response arrives cannot be recalled: it
is not retried if that send fails, and a `persist()` before it settles does
not write its facts to disk. If the offline spool cannot be rewritten
(storage failing), the withdrawn facts are recorded in a separate file, and
the next launch drops them from the spool before anything is sent, whether or
not experiments are enabled on it. Only when that file cannot be written
either, and the app exits before a later write succeeds, can the next launch
still send them. A debt-file clear that fails after a successful spool write or
purge remains owed. Flush-cadence updates, `persist()` and `shutdown()` retry it
even while consent is denied or event spooling is disabled.

A declaration other than `adult` takes effect when it is made. From the moment
a fetch declares `age_band` or `custom_attribute_age_band` as anything other
than exactly `adult` for an experiment, and until that fetch ends,
`experiment_variant` and `experiment_payload` return `nil` for it,
`track_exposure` and `track_outcome` return `no_assignment`, and revalidation
does not re-send the earlier declaration. What the player already owes waits
for the server's answer, which applies as described above: an exposure still
owed in memory is not emitted until then (facts already queued are sent as
usual). If the fetch ends without one (a transient failure, `401`/`403`, a
consent refusal, a response superseded by a newer one, or a `shutdown()`
while it is in flight), the experiment is withdrawn as for
`age_ineligible`: the cached assignment leaves memory and disk, and what the
player owes for it is withdrawn. A response to an earlier fetch of that
experiment that arrives afterwards installs nothing. The `diagnostics` hook
reports this withdrawal as `status = "withdrawn"` with
`code = "age_declaration_unconfirmed"`.
This diagnostic runs after withdrawal and persistence, so a synchronous hook can
fetch a newer assignment or complete shutdown without the old withdrawal resuming.
Grammar retries keep that earlier call's order too. While a non-adult declaration
is pending, older per-key refusals and age-gated assignments cannot remove, close
or replace an exempt synthetic assignment. Plane-wide authorization and withdrawal
still apply.

Before dispatch, the SDK also saves a pending-declaration witness in its existing
`experiments-clear` record. If the process dies without a callback or `shutdown()`,
the next launch treats that declaration as unconfirmed: it withholds the old
age-gated assignment and withdraws the recorded subject-fact keys before replaying
the spool. Synthetic-unit assignments remain exempt. A rollback launch with
experiments disabled filters those facts too, without constructing the consumer
or creating an additional experiment record. Witnesses use the full assignment
scope; a known different subject, environment, endpoint or credential is preserved.
Omitting the assignment endpoint or credential on rollback does not disprove a witness.
A witness stays while its covered cache or facts remain, or their durable cleanup
cannot be proved, and is removed once those references settle. The shared clear
record is bounded to 393216 estimated bytes; an oversized update fails whole,
without truncating an existing witness. Failed witness writes are retried and make
`persist()` return `false, "experiments_pending"`. If storage remains unwritable
through process death before the witness can be saved, recovery cannot establish
the declaration; this is the same storage-down-through-exit limitation as the
other privacy markers. An `adult` declaration made while a
non-adult one is pending replaces it and is decided by its own fetch; a fetch
that declares no age leaves it pending. An `adult` declaration also fences the
experiment's older fetches: an `age_ineligible` refusal to a fetch sent before
the adult call withdraws nothing, while the adult fetch's own refusal still
withdraws. A synthetic-subject assignment has no
age gate and keeps serving (while the declaration is pending, `track_outcome`
records nothing under a server fact key it carries): an unanswered declaration
keeps it and withdraws only the client-id applications still owed from before
it.

Both `age_band` and the older `custom_attribute_age_band` attribute are
preserved as admission inputs, including at the attribute limit. Every present
spelling must be exactly `adult` for age eligibility: a blank, padded or
non-adult declaration cannot be replaced by an adult alias. Oversized or
non-string declarations become `unknown`. The new API rejects a conflicting
`age_band` before dispatch and preserves any alias for the server to evaluate.
Declaring adult permits evaluation; it does not promise a variant or bypass
other eligibility and consent checks.

### Before the server enables experiments for your app

Experiments must be enabled **server-side for your app** as well. Until that
happens, the assignment endpoint answers `403` with a feature-disabled code,
and this client **fails closed**:

- the fetch reports `ok = false, error = "disabled"`;
- **no variant is served** — not even a previously cached one;
- `experiment_variant` / `experiment_payload` return `nil`, so your game runs
  its control experience;
- in-memory serving and the revalidation cadence stop until you re-`init()` or
  a later fetch is authorized.

So turning `experiments_enabled` on in a build is safe on its own: with
nothing enabled server-side you get the control path, not an error state your
game has to handle specially.

### Consent, targeting, and facts

- **Granted-only plane.** Every assignment fetch, cached serve, revalidation
  tick, and subject-id mint requires analytics consent `granted`. Under
  `unknown` or either denial flavor (forced-minor included) the consumer
  produces **zero** experiment traffic, refuses fetches with
  `consent_unknown` / `consent_denied`, and the getters serve `nil`. The
  durable cache record is retained but not served through a downgrade, and a
  later re-grant serves it again. This is deliberately **stricter** than
  `fetch_remote_config`, which is not consent-gated.
- **Targeting attributes** ride the fixed server vocabulary — `geo`,
  `app_version`, `device_type`, `install_date`, `user_segment`, plus
  `custom_attribute_<name>` where the suffix is **1–64 bytes** (measured in
  bytes, not code points — a multibyte suffix that looks short enough can
  still be over the limit, and an over-limit name is dropped silently; keep
  custom attribute names ASCII). Targeting values are trimmed and bounded to
  512 bytes. Age declarations follow the admission rules above instead of
  trimming; their slots count toward the same 64-attribute limit. Names outside
  the vocabulary are
  dropped client-side and never sent. Matching is **100% server-evaluated**;
  the SDK evaluates no rules.
- **Explicit application records exposure.** Call `apply_experiment_variant`
  exactly where your game acts on the returned variant. Fetching, revalidation,
  getters, cache restoration, session renewal and consent re-grant record
  nothing by themselves. An explicit application counts once per experiment,
  version, subject and session; `track_exposure` records an additional
  application. `track_outcome` follows the last explicit application, even if a
  later fetch has served a different version.
- **Two delivery stages.** `update()` first posts the pinned application to
  `{app_url}/api/cp/v1/runtime/experiments/exposures` or `outcomes`
  using the existing `publishable_key`. It carries the served version, revision, kill
  gate, served time, application time, normalized fetch attributes, subject and
  a random occurrence ID minted once. An outcome adds its own occurrence ID,
  time, key and integer value. Nothing is re-read from a newer assignment.
  The apply response supplies the fact and seal. The SDK then forwards those
  exact signed JSON bytes through its analytics queue, batching and spool,
  with `schema_version: 2`, literal `workspace_key`, `app_key`,
  `environment_key`, `source: client`, and the analytics anonymous/session
  identity. It omits `user_id`. Ordinary analytics events retain their existing
  v1 envelope. Raw subjects never reach analytics; analytics identities never
  reach the apply endpoint. A new attribution key returned by apply must be
  saved for later age withdrawal before the fact can be forwarded.
- **Retry and withdrawal.** A `200` with a valid matching fact seals the record.
  The fact may carry members and an `attestation` value this release does not
  know; they travel unchanged inside the signed bytes. A fact is refused as
  malformed when it is `server_attested`, carries the raw subject, or has a
  top-level member the SDK adds to or removes from the analytics envelope.
  `401`/`403` holds it and stops apply traffic until an authorized fetch;
  `403` `experiment_apply_disabled` reports a `disabled` diagnostic and keeps
  unsent facts; `403` `real_subjects_disabled` withdraws all owed records and
  cached assignments. Other `4xx` responses are terminal, except `408` and `429`.
  Exact `409` `not_assigned` with a `details` array entry whose `field` is
  `reason` and `code` is `age_ineligible` withdraws that subject's experiment
  facts. `409` `version_mismatch`, `variant_mismatch`, or `unit_not_recordable`
  drops the refused fact and refetches assignment with current targeting,
  unless a newer host request or assignment already supersedes the occurrence.
  This includes changes to version, variant or assignment key before apply dispatch.
  Offline, timeout, malformed responses, `3xx`, `408`, `429` and `5xx`
  keep the occurrence and retry with backoff and `Retry-After` (delta-seconds or an HTTP date).
  Redirects are refused, including HTML5's browser transport. Queue overflow
  and terminal apply responses report `fact_skipped`; deferred failures report
  `fact_deferred`. Analytics per-event rejections remain terminal and visible
  through the existing rejection ring. Retries keep the sealed ID and bytes;
  a new application uses a new occurrence ID.
- **Persistence and consent.** Unsealed applications are memory-only: `persist()`
  performs no network work and reports `false` while any remain. Sealed facts
  can use the existing durable spool. `shutdown()` tries the network within its
  existing deadline, but an offline exit can lose unsealed records. A denial
  purges both stages and clears the last application; a re-grant requires a
  fresh explicit application. Assignment replies require serving revision,
  kill-gate and timestamp fields, including not-assigned replies. Revision `0`,
  kill gate `false` and the server's zero-time string are valid. Cached entries
  require those pins and a nonempty subject; incomplete entries cannot restore.
  A numeric clear marker without a scope is unreadable and recovery fails closed.
  Corrupted in-memory pins return `serving_pins_missing` on application; a missing
  server fact key returns `exposure_no_subject_fact_key`. Neither records a fact.


## Crash wire contract

Crashes use a **separate** module and endpoint. The crash client
(`require "shardpilot.crash"`) takes the literal `app_key` setting and sends one report per crash as
`POST {crash_url}/api/v1/crashes/ingest` with a `crash:write` API key as
the `Bearer`, carrying the crash report JSON body: `crash_id`
(UUIDv7), `occurred_at`, `app{key,version,build_id}`, a component-slug `component`,
`platform`, `os`, `exception`, `modules[]`, `threads[]`/`frames[]`,
`breadcrumbs[]`, `fingerprint_components[]`, and `metadata`. A crash is **never**
wrapped as a `mobile_crash` analytics event on `/v1/events:batch`. Fatal reports
bypass sampling and the cap. Since `v0.20.0` every non-fatal report is sent by
default (`crash_sample_every = 1`; it was `10`), and at most
`crash_session_max_reports` (default 100) are admitted per crash client; later
ones are dropped and counted as `session_capped`; a previous-session native crash dump is forwarded on next launch
via `crash.capture_previous()`, which first re-sends any reports whose earlier
delivery was never confirmed — every dispatched report is persisted write-ahead
to a bounded per-app sidecar (exact wire bytes, replayed without decoding or
re-encoding and de-duplicated by `crash_id`; a `429 Retry-After` window persists across
relaunches and stops the serial resend pass, except that a `429` coded
`crash_monthly_quota_fatal_reserve` holds only non-fatal reports, with the deadline in
`snapshot().resend_deferred_until_ms`). See [`docs/crash.md`](crash.md).

## Consent regime

`shardpilot/consent_policy.lua` requests a consent plan before SDK initialization.
It imports only the pure consent-version predicate, so it cannot mint an
identifier, load a spool or install a capture hook. **This build has no verifier
or trusted signing key. No response supplies plan authority.** A missing,
null, empty, malformed, unknown-key or otherwise unverifiable signature keeps
the plan unused. A well-formed plan with `signature: null` reaches the explicit
`plan_unsigned` refusal; other validation failures retain their own reasons.
A requested advisory may still be returned as read-only reference data after
shape, scope and time validation. It is not cryptographically authenticated and
changes none of the strict decision fields or the host’s existing restrictions.

<!-- doc-region: none -- the consent-policy module surface, listed field by field below -->
```lua
local consent_policy = require "shardpilot.consent_policy"

consent_policy.prepare(context, function(decision) ... end)
```

`context` is validated locally before anything is sent, and a value outside
its closed vocabulary **costs no request**: `app_url` (the same URL rule
`ingest_url` and `crash_url` obey — **https anywhere, plain http only
for a loopback host**, no userinfo, query, fragment or path), `workspace_key`, `app_key`, `environment_key`,
`app_version`, `locale`, `platform` (use `platform.detect()`; another spelling
is folded to one of the twelve platform values, and one that cannot be mapped is
sent as `other`), and optionally `deadline_seconds` (1 to 15, 15 by default: how
long the callback may take; a host whose screen cannot wait sets less),
`store` and `age_band` — which is accepted, sent as given, and **ignored by
the resolver in this release** — and `advisory`, which must be `true` or
`false`: `true` asks the resolver for the advisory part, and without it the
version 3 request asks for the plan alone. `age_ads_rules` (default off) asks for
the age and ads rules: `true` sends `age_ads_rules_schema: 1` and gets version 1,
as before, and `3` gets version 3, which also says where a game may
[start without the age question](#start-without-the-age-question). Such a request
cannot carry `age_band` (it is refused locally). Without it the request is
unchanged. Version 3 needs the ShardPilot service of 24 December 2026 or later: an
older self-hosted copy answers `invalid_request`. The scope uses public keys; retired
`workspace_id`, `app_id`, and `environment_id` fields, including mixed contexts,
are refused locally. `store_region` is **not accepted** in this release: a
non-null value carries a country claim, and refusing it here is what stops it
travelling.

For the optional `age_band` hint to `consent_policy.prepare`, supply both
`vocabulary` and `band` as valid UTF-8 strings of 1–32 Unicode code points,
each with at least one non-whitespace character. The SDK sends the original
values unchanged. Omit this hint when requesting age and ads rules.

The callback receives **exactly one decision, exactly once**:

| Field | Meaning |
|---|---|
| `regime` | Always `STRICT_OPT_IN` in this build |
| `crash_profile` | `off` |
| `server_analytics` | `denied` |
| `child_rules` | `minimised` |
| `analytics_choice_default` | `off`; this choice default supplies no processing authority |
| `explicit_grant_required` | `true`; a grant alone does not establish unknown policy restrictions |
| `plan_used` | Always `false`; `reason` says why |
| `operation_blocks` | `nil`: the authenticated restriction set is unknown. **Do not coerce this to `{}` or authorize plan-dependent operations from it** |
| `operation_blocks_source` | `none` |
| `notice`, `policy_version`, `consent_text_version`, `presented_language`, `band_vocabulary`, `band_vocabulary_version` | `nil`; unsigned plan content is not forwarded as authority |
| `advisory` | Detached reference data when requested and fully validated; otherwise `nil`. The host decides how to use it; the SDK never applies or caches it. |
| `age_ads_rules` | When requested, the rules of a resolved reply, in the version that was asked for, as a detached table: `rules_version`, `minimum_admission_age`, `minimum_personalised_ads_age`, `ad_sdk_consent_window_required`, `ad_sdk_separate_consent_age_ranges` (half-open `{ min_age, max_age_exclusive }` ranges), `personalised_ads_mode` (`consent_window`, `opt_out` or `opt_in`), `teen_ads` (`nil` outside the European Economic Area; inside it the teen rule `{ digital_consent_age, below_digital_consent_mode }`: an age from 13 to 16, and `no_consent_only` for admitted players below that age) and `text_ids` (`admission`, `consent_window`, `separate_ads_consent`, each optional). Version 3 adds `minimum_ad_measurement_age` (from which age the game may measure its own advertising) and `start_without_age_question` (`true` or `false`). Otherwise `nil`. A missing part means no rules, and a host without rules treats the mode as `opt_in`; a malformed or unknown-version part makes the reply `invalid_response`. That includes an unknown mode, a missing `teen_ads`, a teen rule with another age, mode or key or without the consent window, and a start without the age question where another rule of the place needs the age. The SDK neither stores nor applies them. `shardpilot.supports("consent_policy_age_ads_rules")` detects this. |
| `valid_for_seconds` | `nil`; no authenticated plan lifetime was established |

**Local strict fallback.** Missing, unreadable, out-of-scope, expired and
unauthenticated plans leave every plan-dependent operation closed. Host
restrictions remain in force; a response cannot remove them. Unknown blocks
are distinct from a known empty block list. This applies on the first call,
after invalidation, on context changes, during outages and after process restart.

**No response cache or learned restrictions.** Every locally valid `prepare`
with available dependencies makes a request. Unsigned strict plans are unused
just like unsigned permissive plans, and neither is retained. The module still
fences the responses of an earlier context and validates a frozen request
context. Requests of one context stand side by side, and each caller gets its own
answer. Adding usable authenticated plans requires a verifier, trusted keys
and tests of that complete authority path; replacing a null signature with a
string is insufficient.

### The age step, and the two things it decides

⚠ **The age step comes first, and it is yours.** The policy endpoint is public
and credential-free by construction, so it can never establish anyone's age —
the SDK never sees a trusted one. An **unknown or minor** band means minimised
handling: the analytics question is **not put**, nothing optional starts, and
the crash lane stays closed. The one exception is a place where the service allows a
[start without the age question](#start-without-the-age-question). An eligible band alone cannot open the choice flow while operation restrictions
are unknown; the minimal example remains closed.

The local fallback sets `child_rules = "minimised"`. Read it as what it is: the public bootstrap cannot establish
age, so the minimised-mode prohibitions — no advertising identifiers, no
profiling, no experiments, no third-party optional sharing — stand for
**everyone** in this release, and plan-dependent first-party analytics remains closed while restrictions are unknown.

`flags.crash_profile` is `off` on every response too, and that means **the
resolver offers no approved crash profile in this release** — not that crash
reporting must stop. A host with its own separately reviewed crash gate (its
own basis, its own opt-out, minors forced off) keeps that gate running
unchanged; generic policy flags do not amend it. A host **without** one keeps
the crash lane closed under `off`, which is what the minimal example does,
because a quick start has no reviewed gate. Either way, an unknown or minor
band keeps it shut.

### What the minimal example does not do — host requirements

[`examples/minimal/main.script`](../examples/minimal) is a **quick start**, not a
production integration. Its current unknown-block guard starts no processing lane. A production host
with independent policy authority must also implement the lifecycle obligations
below; the later flow in the example is not evidence of authenticated admission.

- **Retry `crash.shutdown()` until it succeeds before treating a `CRASH_OFF`
  closure as enforced.** It returns `false, "pending"` while a crash POST is in
  flight, and the host must keep pumping `http.update` and retrying; until it
  returns true the reporter is still live, so the lane is not actually closed.
  The example keeps the state and retries at teardown, which is enough to show
  the shape and not enough to guarantee the closure.
- **Keep `analytics_running` until `shardpilot.shutdown()`'s callback runs,
  and never `init()` over a live client.** The analytics client keeps closing
  (and needs `update()`) until its deadline at the latest, and the module
  refuses a second `init()` until then ([one client per app](#configuration)).
- **Check notice compatibility BEFORE paying an owed consent write.** A failed
  `set_consent` leaves a debt; if the next decision carries a different
  `consent_text_version` or `presented_language`, paying that debt records the
  **old** answer against text the player never saw. Discard the debt with the
  answer and present the notice again. (The minimal example applies the same
  invariant in `reconcile`, where a plan whose text
  version **or** language has moved discards the stored answer rather than
  reusing it.)
- **Map every `operation_blocks` name to the action it restricts, and refuse
  that action.** These are restrictions no consent choice lifts, so a grant
  does not open what a block closed. An **unmapped** name closes everything —
  no question, no analytics, no crash — which is what the minimal example does
  for every name, because a quick start has no vocabulary to map them with. In
  this build the authenticated set is unknown (`nil`), which also closes all
  plan-dependent operations. An unsigned `[]` supplies no authority.
- **Own the Mode B identity and consent retries.** The quick start does not
  carry them, deliberately — it shows the straight path. A production host
  must: mark the client as existing **before** calling `identify`, so a later
  resolution never builds a second one over the first; drain and retry
  `identify` on the **existing** client after `events_pending`; create consent
  debt only for a **fresh** answer, never for a restored grant, which goes
  through the session-start path instead.
- **Retry an owed `session_start` after a grant is recorded.** A grant whose
  receipt landed but whose `session_start` did not leaves the lane open with
  no session behind it; the example does not track that debt, and a production
  integration must retry the start or record that it never happened.
- **Retry or surface a failed background snapshot.** `persist()` on focus loss
  can fail — a full or unwritable spool — and the example neither retries it
  nor reports it. An interruption before delivery can lose unsaved events.
- **Retry a pending grant only against a fresh decision that still permits
  analytics and still matches the answered notice.** Retrying an owed
  `set_consent` is entirely the host's responsibility; the quick start reports
  the refused write and performs no retry. Before retrying, a production
  integration must confirm that the newest decision still
  opens the lane and still carries the `consent_text_version` and
  `presented_language` the player answered, or a write owed under one policy
  lands under another.
- **Fence overlapping same-context resolutions in the host.** Each `prepare`
  answers its own callback, so two reconcile paths in flight can apply out of
  order. A production
  integration keeps a resolution generation and ignores any callback that is
  not the newest.
- **Back off after a transient strict fallback while foregrounded.** A
  fallback carries no `valid_for_seconds`, so nothing is scheduled and the
  next resolution waits for an unrelated trigger. A host that wants to recover
  from a brief outage needs its own bounded, backed-off retry.
- **Fence asynchronous callbacks and remove the window listener in
  `final()`.** A policy resolution or a notice answer that arrives after
  teardown will happily start a lane on a torn-down script; the host needs a
  generation or a disposed flag that every callback checks, and must clear the
  listener it installed.

`consent_policy.invalidate()` is what the host calls on the named
re-resolution triggers — launch and resume, a network or permitted storefront
change, an age correction, a language or text change, a workspace or app
change, a policy revocation, and before the first optional admission. A
request already in flight when it fires can no longer answer.
No plan or restriction list is retained by this build.

**Plan text is read before it is decoded.** Defold's `json.decode` returns a
plain table for both `{}` and `[]` and marks neither, so the container type is
erased by the decode — an object supplied where the schema says a list would
read as an empty list. The raw response is therefore scanned first, with a
JSON-aware walk that unescapes each key before comparing it (a literal search
is bypassed by `"operation\u005fblocks"`) and skips every value whole, so a
key of the same name nested in another object is not mistaken for the
top-level one.

> `SOFT_OPT_OUT` is a recognized wire value. It never changes the decision
> without authentication, regardless of what the resolver emits.

### Start without the age question

In some places a game for a general audience of 13 and older may start at once. It tells the player in one line what it
collects and shows where to turn that off. The service knows these places, so the game asks it at every launch. A game for
children, or one whose audience includes children under 13, never starts this way.

1. Ask for the rules and the advisory reference in one request: `age_ads_rules = 3` and `advisory = true`.
2. Leave the question out only when `age_ads_rules.start_without_age_question` is `true` and `advisory.estimate` is
   `SOFT_OPT_OUT`. In every other case, also without an answer in time, ask the age first as before.
3. Show the line and the switch, start the SDK, and declare `"not_asked"` at every launch.

<!-- doc-region: none -- a start without the age question, run as it stands by its own test -->
```lua
local consent_policy = require "shardpilot.consent_policy"
local platform = require "shardpilot.platform"
local shardpilot = require "shardpilot.sdk"

local function declare(place, adult)
	shardpilot.record_non_objection({
		advisory = { matrix = place.matrix, row_id = place.row_id, jurisdiction = place.jurisdiction },
		age_evidence_class = adult and "eligible_adult" or "not_asked",
		attestation = {
			notice_provided = true,
			free_simple_objection_provided = true,
			did_not_object = true,
			eligible = adult or nil,
		},
		notice_version = "start-line-1",
		notice_locale = "en",
		policy_version = "privacy-7",
	}, function(ok, code)
		if code == "age_question_required" then
			ask_the_age()
		end
	end)
end

consent_policy.prepare({
	app_url = config.app_url,
	workspace_key = config.workspace_key,
	app_key = config.app_key,
	environment_key = config.environment_key,
	app_version = config.app_version,
	locale = "en",
	platform = platform.detect(),
	age_ads_rules = 3,
	advisory = true,
}, function(decision)
	local rules, place = decision.age_ads_rules, decision.advisory
	if not (rules and rules.start_without_age_question and place and place.estimate == "SOFT_OPT_OUT") then
		ask_the_age()
		return
	end

	assert(shardpilot.init(config))
	-- After a yes or a no in an earlier launch the SDK starts with that decision.
	if shardpilot.get_consent_state() == "unknown" then
		show_the_line_and_the_switch()
		declare(place, false) -- true once the player has told an adult age
	end
	shardpilot.session_start()
end)
```

`age_question_required` means that the service sees the player in another place now, or cannot tell the place. What waited is
deleted, and the game asks the age. A player signed in through a token provider is always asked: for them the call answers
`non_objection_ineligible`.

While nobody has asked the age, ordinary events and ad revenue go out, and crash reports too when the game calls
`crash.init` after it has shown the line. Experiments, promotions, remote-config targeting and purchase references stay
closed: `fetch_purchase_reference` answers `consent_required`, and the checkout goes on without a reference. An unknown age
is no adult age for your ad SDKs either: give them the settings for a minor.

What the player does later decides what follows:

| The player | The game calls |
|---|---|
| turns it off | `set_consent(false)` |
| tells an age below one of the minimum ages | `set_consent("denied_forced_minor")`, final for this installation, and `crash.set_enabled(false)` if crash reports run |
| tells an adult age | the same declaration as `"eligible_adult"`, from then on at every launch |

An adult age costs nothing that was taken before. Waiting events, the open session, rounds and tutorials go on, also when the
game was closed in between. The service keeps both records, and an event counts on a record that was made before it. A first
record that is still on its way therefore goes out first. `shardpilot.supports("start_without_age_question")` detects all of
this.

## Privacy & consent

When a durable anonymous analytics grant sent with a publishable key receives
HTTP `403` with `error.code = "forbidden"` and exactly one detail
`{field = "categories", code = "consent_grant_requires_verified_credential"}`,
the SDK holds analytics batches and retains the receipt with bounded backoff.
It honors `Retry-After` up to 24 hours. On a later launch after the deadline
it resends the original body using the recorded `consent_kind_emission_enabled`
setting even if configuration changed. A newer consent decision bypasses
and retires that receipt immediately.

`set_consent(decision, notice)` optionally takes a per-call table with exactly
`notice_version`, `notice_locale`, and `policy_version`. Supply the identifiers
of the notice the player actually saw from your independently established
host policy. Current `consent_policy.prepare` fallbacks carry none; unsigned
response fields must not be used to fill this mapping:

<!-- doc-region: none -- Per-call notice mapping, not the complete integration flow. -->
```lua
local notice = {
  notice_version = presented.consent_text_version,
  notice_locale = presented.presented_language,
  policy_version = presented.policy_version,
}
local applied, code, warning = shardpilot.set_consent(granted, notice)
```

Omitting the table preserves the existing behavior. A supplied table must carry
all three strings, with version ids of 1–64 ASCII letters, digits, dots,
underscores, plus signs, slashes or hyphens and a locale of 2–35 bytes matching
BCP 47 structure. The version rule is shared with the policy validator.
Locale spelling is preserved; this is a syntax check, not a language registry
lookup. Notice text and other members are refused. Invalid notice metadata on
a grant returns `false, "consent_notice_invalid"` without changing the decision.
On denial it applies the decision, sends the receipt without any notice fields,
and returns `true, nil, "consent_notice_invalid"` when there is no other pending
warning. When several applied warnings coexist, the single returned slot uses
this priority: `spool_purge_failed`, `consent_persist_failed`,
`consent_outbox_persist_failed`, `consent_actor_invalid`, `consent_notice_invalid`.

The values are copied before host callbacks and stored with that receipt for
retry and restart. A later call, caller-table mutation or policy response cannot
relabel an earlier receipt. Ordinary denial while already forced-minor remains
a no-op preserving its original receipt; the notice carrier cannot authorize
an ordinary grant over that state. The [minimal example](../examples/minimal/README.md)
shows the policy-to-receipt handoff. Server acceptance and deployment are
separate prerequisites; the client does not prove the notice was displayed.


- **iOS manifest (new in `v0.11.0`):** merge the supplied
  [`PrivacyInfo.xcprivacy` fragment](../shardpilot/privacy/PrivacyInfo.xcprivacy)
  into the game's own manifest using the
  [iOS integration guide](ios-privacy.md). It does not bundle itself;
  preserve engine/dependency declarations and verify the final archive.
- **Tokens are memory-only.** Auth material is never written to disk. The live
  event queue is in-memory; only undeliverable event envelopes are persisted,
  to the bounded offline spool
  ([above](#offline-durability-event-spool)) — set `spool_enabled = false` for
  a fully memory-only event path.
- **Durable storage is ten small bounded records** per configured app — the
  last four only ever created by the features that own them (a consent
  denial, and a run with `experiments_enabled` on): the
  identity record (anonymous ID + consent decision; plus, when a decision has
  superseded a consent trail this device could not read, **the timestamp of that
  decision, which kind of act it was** — `"decision"` for a choice the player
  made, `"receipt"` for an earlier choice recovered from an undelivered receipt —
  **and that decision's per-install sequence number**, which orders two such acts
  that share a second; retained so a consent record can say where it came from; plus, once a run with
  `experiments_enabled` has minted one, the SDK-minted experiment subject id,
  which every later identity rewrite carries forward **even on launches with
  the flag off**; so clearing only the two experiment records below does not
  remove every persisted experiment identifier), the offline event spool
  (only envelopes already bound for the wire; cleared on acknowledgment and on
  consent denial), the consent-receipt outbox (undelivered `/v1/consent`
  receipts only — at most 32, denial-preferring eviction: the oldest pure
  grant is evicted first and a denial only when everything over the cap
  carries denials; pruned the moment the
  server acknowledges one; never event payloads, never purged by a denial —
  see the consent bullet below), a bounded, per-app, TTL'd pending-crash
  sidecar (see the crash note below) that holds the already-PII-scrubbed wire
  body of EVERY dispatched crash report — a live `emit`/`emit_fatal` and a
  previous-session dump forward alike — written before its send attempt and
  removed as soon as the server acknowledges or terminally rejects it, the
  crash-reporting settings record (the persisted `crash.set_enabled` opt-out
  boolean, nothing else), the
  remote-config cache (the last served config body + ETag, no analytics
  payload; overwritten by the next successful fetch), the small write-ahead
  consent denial marker (written before a denial is applied so the denial
  survives a crash mid-purge; no analytics payload — it carries the denial and,
  when that denial superseded an unreadable consent trail, the same provenance
  pair the identity record holds, so the fact is not lost if the identity write
  is what failed), and — created only by a
  run with `experiments_enabled` on — the experiment-assignment cache, its
  clear marker, and the age-withdrawal record (`experiments-withdrawn`: the
  event ids and envelope timestamps, `event_ts`, of withdrawn experiment facts
  still in the spool, written only when an age withdrawal's spool rewrite
  fails, and cleared by the next spool write or purge that lands). The cache
  and the clear marker are the SDK's most identifier-bearing storage and are
  retained across a consent downgrade and across a later launch with the flag
  off: the cache holds the SDK-minted subject id, the server-minted
  assignment and subject-fact keys (earlier subject-fact keys too, while an
  undelivered fact still carries one), the variant payload, **and the normalized
  targeting attributes the assignment was evaluated under** — so
  user-specific values your game passes to `fetch_experiment_assignment` are
  written to disk; the clear marker holds a whole-cache clear timestamp and scope,
  and pending declaration witnesses with their experiment and subject-fact keys. Each scope
  contains workspace, environment, subject id, base URL, and a non-secret hash
  fingerprint of the API key — never the key. See
  [docs/privacy.md](privacy.md) for the full at-rest inventory. The identity
  record is written through
  `sys.get_save_file("shardpilot.w<workspace-hex>.a<app-hex>", "identity")` with
  `sys.save`/`sys.load`. The per-app namespace prevents two games on one device
  from sharing an anonymous ID or consent state. Outside Defold (e.g. a plain
  Lua test host) it degrades gracefully to in-memory state. `get_anonymous_id()`
  returns the persisted anonymous ID so a host can hand it to its own backend at
  token-mint time (Mode B); the SDK always sends that same anonymous ID on the wire.
  The module getter returns `nil` before initialization and after shutdown
  completes; it keeps returning the current ID while the client is closing.
- **`get_consent_state()`** reads `unknown`, `granted`, `denied`, or
  `denied_forced_minor` from the client, without sending or persisting anything.
  Both a client instance and the module expose it. The module returns `unknown`
  before initialization and after shutdown completes. A retained instance still
  reports its last state after shutdown. This is the current in-memory decision,
  not confirmation that its storage write or receipt delivery succeeded.
`client:record_non_objection(record, callback)` and
`shardpilot.record_non_objection(record, callback)` record an independently
established host attestation using the configured credential. With no
`token_provider`, the publishable key records the current anonymous actor, even
after `identify()`. A configured token provider retains precedence and never
falls back to that key. The SDK advisory alone does not establish eligibility.
The server must enable device recording, resolve a matching `SOFT_OPT_OUT`
country, and have the workspace owner’s active acceptance for this basis.
A publishable-key `401` is terminal; a token-provider `401` refreshes and retries.
Feature-detect admission support with `supports("analytics_non_objection")`.

From the call on the SDK takes ordinary events, including revenue recorded with
`track_ad_impression_revenue`. They wait, and nothing is sent, until the service
has recorded the declaration. The server checks each event independently. The
record gives no permission to target ads. `get_consent_state()` remains
`"unknown"`. Experiments and remote-config targeting still require an explicit
grant. Another declaration, another player or scope, a denial and a refusal of the
service end the old one and delete its events. One change deletes nothing:
`"eligible_adult"` after `"not_asked"`, for a player who tells the age later.

With `spool_enabled` the waiting events survive the end of the game. The next
launch sends them after the same declaration for the same player, after that
player's `"eligible_adult"` when nobody had asked the age, or after a grant. The
separate receipt outbox remains durable, retains retry keys,
timestamps and payloads, protects denials at capacity, and parks restored
requests until a fresh matching host attestation. The callback answers once
within `http_timeout_seconds`, including token acquisition and encoding. A
terminal refusal, including an unrecognized locale, drops that record. Without
durable storage, shutdown retires pending records with a `shutdown_undurable`
diagnostic and preserves denial receipts. See [the API contract](privacy.md#non-objection-recording)
and [configuration](configuration.md#non-objection-recording).

- **`set_consent(decision)`** records an explicit decision — `true`
  (granted), `false` (denied), or the string `"denied_forced_minor"` — over
  the states `unknown` (the default), `granted`, `denied`, and
  `denied_forced_minor`; the default pipeline is **consent-first**. Without
  a grant or a separate current non-objection ACK, `track`/`screen_view`/
  `session_start` return `false, "consent_unknown"` and the event is
  **dropped, not held** — nothing is queued or spooled, `flush`/`persist` are
  no-ops, no consent receipt goes out, and runtime samples
  (`observe_ping_ms` / `observe_disconnect` / frame sampling) are dropped at
  the source — a later summary can never carry pre-consent (or
  denied-period) activity. Only a launch that starts with a persisted grant
  loads the offline spool; any non-granted init (denied, unknown, or an
  unreadable identity record) **purges** it instead — a record without an
  affirmative grant behind it cannot be proven to have been written under
  one. A grant opens the pipeline for FUTURE
  events only. An unreadable identity record resolves to `unknown`, so a
  consent-state read failure fails **closed**, for the wire and for data at
  rest alike. `denied` drops events at
  enqueue (`consent_denied`), clears the pending
  queue, discards in-flight batches instead of retrying, and purges the
  offline spool. **New in `v0.11.0`:** denial also closes the current session locally
  and discards its pending background deadline. After a re-grant, the next
  resume or tracked activity announces a distinct session; no end is emitted
  for the denied interval. `"denied_forced_minor"` — the persisted decision for
  age-gate under-threshold players — is treated by every analytics gate
  exactly like `denied` (same refusals, same cleanup, same
  purge-at-every-launch). Its receipt carries
  `reason = "denied_forced_minor"` so the backend per-actor gate can tell a
  band-forced denial from a chosen one. In a forced-minor session the sole
  analytics-plane request on the wire is that receipt POST. An ordinary grant
  is refused with `false, "consent_forced_minor"`, including after purge recovery.
  `set_consent(false)` still succeeds, keeps `denied_forced_minor`, and creates
  no new receipt. The persisted state and original forced-denial receipt retain
  the restriction across restart; no separate exclusion flag is stored.
  It cannot make a later grant eligible; ordinary consent calls do not provide
  an age-band reversal mechanism. A successful `set_anonymous_id` replacement
  of that actor clears the old exclusion and starts the replacement at `unknown`;
  a same-ID call or refused replacement preserves it. Storage holds one current
  identity per app; apply the replacement actor's own consent and age decision.
  The first result says whether the decision applied; `false, code` means it
  was refused, while `true, nil, warning` reports an applied decision with
  unfinished durability or purge work. A healthy decision returns `true`.
  The decision is
  applied in memory and persisted to the identity record; if that durable write
  fails, `set_consent` returns `true, nil, "consent_persist_failed"` (the in-memory
  decision and the wire report still proceed). If the identity record persisted
  but the durable spool purge failed, it returns `true, nil, "spool_purge_failed"`
  and the spool stays fail-closed while the purge is retried automatically at
  later dispatch points; an otherwise permitted `set_consent(true)` retries that purge first
  and is **not applied** (same `false, "spool_purge_failed"` return, persisted
  decision stays denied) until the purge lands — revocation cleanup completes
  before a new grant takes effect. Retry the same decision with `set_consent`
  to retry persistence, otherwise the decision can be lost on restart. An ordinary
  denial under `denied_forced_minor` is a no-op, not a persistence retry. When several
  writes fail together, the warning precedence remains identity persistence,
  spool purge, then consent-outbox persistence.
- Explicit consent decisions are reported to `POST {ingest_url}/v1/consent` over
  the same authenticated transport; consent never rides the event envelope.
  The body uses literal `workspace_key`, `app_key` and `environment_key` scope
  fields. Actor values, decision timestamps and idempotency keys stay unchanged.
  Every new decision becomes exactly one receipt (with its own `idempotency_key`);
  ordinary denial under `denied_forced_minor` preserves the existing decision. Receipts
  are keyed to the **canonical actor** at decision time — the verified `user_id`
  with `kind = "user_verified"` only when a Mode B `token_provider` backs an
  identified session; the SDK-managed `anonymous_id` with `kind = "anon"` in
  every other case (a Mode A self-asserted `user_id` is never the receipt
  actor) — and retained in the **durable consent-receipt outbox** until the
  server acknowledges it, delivered serially, in decision order. Stored receipts
  require their `kind` and decision-time anonymous-ID snapshot; incomplete
  entries are refused and keep the trail unaccounted. The `kind`
  rides the wire body by default (`consent_kind_emission_enabled = false` is
  the escape hatch for pre-amendment ingest deployments — see
  `docs/configuration.md`), and each receipt dispatches under the
  **most-vouching credential**: the minted Mode B token whenever it vouches
  for the receipt's actor (the current verified user, or the current anon
  the mint binds as its subject — so current-anon grants stay deliverable
  in the dual configuration), the publishable `publishable_key` only for
  historic-anon receipts the token cannot vouch for and in pure Mode A. A
  `user_verified` receipt **parks** while the current session cannot vouch
  for its actor — no `token_provider`, no `identify()` yet, or a different
  user signed in: retained durably, skipped by dispatch and the grant gate,
  delivered verbatim the moment a Mode B session identifies as that actor
  again (`identify()` is a consent dispatch point) — so an undelivered
  verified denial survives signed-out relaunches. Transient
  failures — no token yet (e.g. an async Mode B `token_provider` still in
  flight), a minted-token 401, offline, timeout, `429`, `5xx` — keep the
  receipt and retry at every dispatch point (init/`update`/`flush`/`shutdown`) with
  `Retry-After`/backoff pacing, across launches, until delivered; permanent
  rejections (including a publishable-key 401, classified by the credential
  the dispatch actually used) are dropped and surfaced through the
  `diagnostics` hook (`scope = "consent"`). In a Mode-B-ONLY configuration
  (no publishable key), anon-keyed receipts
  retained under a previous anonymous id are dropped at load like the event
  spool's `identity_changed` rule (each entry keeps a decision-time anon
  snapshot as retention metadata, never sent on the wire) — a minted token
  binds the current identity, so replaying them could only wedge the trail;
  with a `publishable_key` configured, historic-anon receipts re-send under it
  unchanged. Receipt delivery is
  **consent-plane traffic**: it stays permitted while analytics consent is
  denied or unknown — the receipt documents the decision itself — and the
  outbox never carries analytics events. If the receipt's durable append
  fails while it is still undelivered, `set_consent` returns
  `true, nil, "consent_outbox_persist_failed"` (the decision applied; delivery
  still proceeds and the write retries automatically — including from
  `persist()` even with the event spool disabled). On a **denial-full
  outbox** — 32 retained receipts with no pure grant available to evict —
  `set_consent(true)` is refused with `false, "consent_outbox_full"`:
  the grant is not applied and nothing is evicted (a recorded denial is
  never traded for a grant, and a grant receipt evicted before dispatch
  would open the local pipeline with no grant row ever reaching the
  server); retry once the outbox drains. Denial appends still apply at the
  cap (an all-denials overflow evicts the oldest denial). The append enforces
  this bound; acknowledgment removals and owed-write retries preserve the retained
  list. `shutdown()` completes
  over a durably retained receipt (it re-sends next launch — a receipt still
  in flight at teardown never chains further requests). A receipt that cannot
  be durably captured is retried until the deadline; then the client tears
  down anyway and answers `false, "spool_persist_failed"`. A denial that
  neither the identity record nor its marker could store deletes the stored
  identity first, so the next launch starts with consent unknown instead of
  restoring the earlier grant.
- **Crash reporting is on by default, with a persisted opt-out.** Crash
  reports ride their own plane, independent of analytics consent:
  `crash.set_enabled(false)` persists a per-app opt-out that stops
  COLLECTION — `emit`/`emit_fatal`/`capture_previous`/`resend_pending` return
  `false, "crash_disabled"`, no sidecar entry is written, the breadcrumb ring
  is emptied and refuses new entries, and the
  previous-session native dump stays unread. `crash.is_enabled()` reports the
  state. If the persisted opt-out record cannot be READ (storage error or a
  malformed record — not
  merely absent on a fresh install), the crash client **fails closed** and
  sends nothing until a new `set_enabled` decision is persisted. A disabled
  client still runs the pending sidecar's ~7-day TTL maintenance at init, so
  already-captured reports age out on schedule while the opt-out holds. See
  [`docs/crash.md`](crash.md#opting-out).
- **Pending-crash sidecar.** Every dispatched crash report — a live
  `emit`/`emit_fatal` and a previous-session dump forward alike — has its
  already-PII-scrubbed wire body written to a small, bounded, per-app sidecar
  BEFORE the send attempt, so a process death or transient failure (offline /
  rate-limited / server error) never loses it; crash reports carry no actor
  identity keys. A pending report older than about seven days is discarded on
  read (a retention limit), and any entry is removed as soon as its report is
  accepted or terminally rejected. See
  [`docs/crash.md`](crash.md#privacy).
- **Remote config remains available without a grant.** Unknown and both denied
  states omit the anonymous ID and targeting attributes. Only granted consent
  permits the ID in its header; the host user ID is never sent. The cached record
  holds the served body, ETag, scope and fetch timestamp, with an empty client
  component for identifier-free requests.
- The SDK does not log tokens or full payloads, and makes no
  provider/model/GitHub/billing/account-management write calls. See
  [`docs/privacy.md`](privacy.md) and [`SECURITY.md`](../SECURITY.md).

## Continuous integration

### CI runner routing

CI jobs on `main` use the organization's restricted `public-sdks` self-hosted Linux x64 runner group. All pull requests, other branch pushes, and tag pushes use GitHub-hosted Ubuntu runners. The runner group permits only this repository's `ci.yml` on `main`; changing a PR's runner selector cannot grant it self-hosted access.

Changes to CI or validation scripts intentionally fail `gate-integrity` and require explicit maintainer review under the gate-change procedure. Every other CI check must pass. After a reviewed workflow change lands, verify the complete CI run on `main`, including the Lua matrix and Bob build.

CI resolves and builds the Lua library with Defold 1.14.2. Bob uses a private
fixture project and a dependency server on a kernel-assigned loopback port.
The Linux bundle runs in a virtual display, fetches Remote Config from the
fixture and checks the returned value.

Git fixtures use private temporary configuration files. Run
`bash test/check_git_config_isolation.sh` to check for direct assignments to the null device, including wrapped and commented assignments.

## Project layout

| Path | Purpose |
|---|---|
| `shardpilot/sdk.lua` | Public entrypoint: singleton API + `new()` factory |
| `shardpilot/client.lua` | Client object: config validation, queue/flush lifecycle |
| `shardpilot/envelope.lua` | App-first event envelope construction |
| `shardpilot/queue.lua` | Bounded in-memory event queue |
| `shardpilot/transport.lua` | Batch/consent dispatch (`/v1/events:batch`, `/v1/consent`) |
| `shardpilot/remote_config.lua` | Remote-config fetch (`GET /config/v1/...`), ETag cache, typed getters |
| `shardpilot/header_identity.lua` | Anonymous-ID validation for HTTP headers |
| `shardpilot/experiments.lua` | Experiment-assignment consumer (off by default): assignment fetch, explicit application, signed exposure/outcome forwarding |
| `shardpilot/storage.lua` | The **only** module allowed to call `sys.save`/`sys.load` |
| `shardpilot/clock.lua` · `id.lua` · `platform.lua` · `sampling.lua` | Time, UUIDv7, platform detect, runtime sampling |
| `shardpilot/consent_policy.lua` | Consent-regime preparation before SDK init; imports nothing from this SDK |
| `shardpilot/version.lua` | Version string constant |
| `shardpilot/crash.lua` | Public crash entrypoint: singleton API + `new()` factory |
| `shardpilot/crash/client.lua` | Crash client: config, sampling, emit/emit_fatal/capture_previous |
| `shardpilot/crash/event.lua` | Crash report JSON body shape, normalize, sanitize, validate |
| `shardpilot/crash/sanitize.lua` | Crash PII scrubbing (emails, IPs, raw-id prefixes, tokens) |
| `shardpilot/crash/breadcrumbs.lua` | Bounded breadcrumb ring |
| `shardpilot/crash/transport.lua` | Crash dispatch (`/api/v1/crashes/ingest`) |
| `shardpilot/crash/dump.lua` | Previous-session native dump → crash event |
| `game.project` | Defold library metadata (`[library] include_dirs = shardpilot`) |
| `examples/minimal/` | Copy-pasteable usage example |
| `test/` | Lua test harness: every `test/test_*.lua`, which is also exactly what CI runs + Defold collection/script |
| `docs/` | configuration · events · crash · privacy · release |
| `scripts/` | `check_library.sh` (content guard), `package_release.sh` |

## Conventions & boundaries

- The default library stays pure Lua. Keep native files outside `shardpilot/`
  and copy `optional/play_install/` separately for Android attribution.
- **No durable I/O beyond the enumerated records** (identity, event spool,
  consent-receipt outbox, consent denial marker, crash-retry sidecar,
  crash-reporting settings, remote-config cache, Promotions records, the
  opt-in Play attribution record, the experiment-assignment
  cache, the experiment clear marker, and the experiment age-withdrawal
  record). The last three are **created** only by a run with
  `experiments_enabled` on — but once created they persist, and a later run
  with the flag **off** still reads the clear marker and the age-withdrawal
  record to filter withdrawn experiment facts out of the spool. For a storage
  or privacy audit: the flag gates creation, not the existence or the reading
  of these records.
  `io.*`, `os.execute`, and browser/local storage are forbidden in source;
  `sys.save`/`sys.load`/`sys.get_save_file` are confined to
  `shardpilot/storage.lua`, which writes only the identity record, the bounded
  offline event spool, the bounded consent-receipt outbox, the small
  write-ahead consent denial marker, the bounded, TTL'd
  crash-retry sidecar, the one-boolean crash-reporting settings record, the
  single bounded remote-config cache record, Promotions records, the
  scoped Play attribution record, and the experiment-assignment
  cache record plus its clear marker and the age-withdrawal record.
- **No raw/provider/token/billing surface.** Terms like `raw_payload`, `prompt`,
  `access_token`, `github_token`, `billing` must not appear in SDK or example
  source.
- The README itself is **content-guarded** by `scripts/check_library.sh` (it
  requires the wire-contract line above). Run the guard after editing docs:
  ```bash
  ./scripts/check_library.sh
  lua5.1 test/test_sdk.lua
  ```

The non-objection contract scenes in `test/test_sdk.lua` read the exact bundle
under `test/golden/` and assert its wire validation profile and decoded goldens.
`shardpilot.non_objection` captures closed host attestations and acknowledgement
shapes separately from consent. Its locale check is the structural BCP 47 subset;
the server decides registry membership. A captured attestation supplies no policy
authority or consent grant. `test/test_start_without_age_question.lua` runs the second
form of that declaration, what follows when the player tells the age later, and the
code of [the chapter about it](#start-without-the-age-question).

`test/test_conformance.lua` feeds every case of the public wire-conformance corpus,
vendored whole under `test/conformance/v1/`, to this SDK's own response handlers
and asserts each outcome class. It compares a request byte for byte only where the
SDK builds it from the case's own inputs with the declared credential (the remote
config GET with a publishable key); every other case prints `UNSUPPORTED` with its
reasons. `scripts/check_conformance_pack.py` verifies the bodies against
`corpus_sha256`, and `manifest.json`, `roster.json` and `.gitattributes` against the
digests `test/conformance/source.json` records from the documentation commit it names.


## Compatibility

Record filenames combine their kind with a bounded scope fingerprint, preserving scope separation on Android.

- **Engine:** Defold (uses `sys`, `http.request`); degrades to in-memory
  identity state when `sys` is absent, and dispatch returns `http_unavailable`
  when `http.request` is absent.
- **Lua runtime:** Defold's embedded runtime is LuaJIT / Lua 5.1-compatible;
  write SDK source against Lua 5.1 language features so it runs in-game.
- **Test runner:** CI runs the test suite under `lua5.1` and `luajit` as the
  gating interpreters (matching Defold's embedded runtime), plus `lua5.4` as an
  extra host-only leg; when validating locally, run the tests under Lua 5.1 or
  LuaJIT and avoid Lua 5.2+ syntax or APIs that would fail inside the engine.
- **License:** Apache-2.0.

## Roadmap

Planned / deferred (not yet implemented):

- Provision the public ingest domain and publish a hosted Defold dependency URL.
- Durable persistence for tokens is intentionally out of scope (tokens stay
  memory-only by design); undeliverable events are covered by the offline
  event spool.

See [`CHANGELOG.md`](../CHANGELOG.md) and [`docs/release.md`](release.md).

## Related

- The **ShardPilot platform** — receives the event batches this SDK publishes
  (`/v1/events:batch`) and issues and introspects the ingest credentials
  (publishable `sp_ingest_…` keys and, for Mode B, the per-tenant signing secret
  your backend uses to mint ingest JWTs).
- [`shardpilot-go`](https://github.com/shardpilot/shardpilot-go) — the public Go
  client SDK.

## License

Apache-2.0. See [`LICENSE`](../LICENSE) and [`NOTICE`](../NOTICE).
