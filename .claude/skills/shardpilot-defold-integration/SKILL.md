---
name: shardpilot-defold-integration
description: The long reference of the ShardPilot Defold SDK — the consent-first contract and consent policy by country, remote config, crash reporting, offline durability. To connect a game use connect-a-game.
---

# ShardPilot Defold SDK integration

**To connect a game, follow [connect-a-game](../connect-a-game/SKILL.md) and not this page.** 
What follows is the long reference of `shardpilot-defold` (the pure-Lua Defold SDK
for ShardPilot analytics, remote config, and crash reporting), for a game that
resolves the rules of each country before it starts the SDK. Every behavioral claim below is written from the
SDK source in this repository. When this skill and the code disagree, the code
wins — and the README plus `docs/` (configuration, events, crash, privacy) are
the deeper reference.

## What the SDK does today (honest scope)

- **Analytics events**: buffers app-first events in a bounded in-memory queue
  and batches them to `POST {ingest_url}/v1/events:batch` over Defold's
  `http.request`. JSON in, per-event outcomes surfaced back. No native
  extension — pure Lua source, written against Lua 5.1/LuaJIT (Defold's
  embedded runtime).
- **Analytics admission**: an explicit grant or a host's non-objection
  declaration admits ordinary analytics, including ad impression revenue. Events
  of a declaration wait until the service has recorded it. Consent stays unknown.
  Recording uses the publishable key when no token provider is configured, with
  an anonymous actor and server enablement, region and workspace acceptance gates.
  What waits is saved with the offline events. See the [recording API](../../../docs/privacy.md#non-objection-recording);
  the quick start below keeps that path closed without independent host authority.
- **Offline durability**: a bounded per-app durable event spool re-sends
  undelivered events on a later launch; consent receipts have their own
  durable outbox.
- **Remote config**: explicit `GET`-based fetch with an ETag-revalidated
  durable last-known-good cache and typed getters. No automatic refresh —
  every fetch is an explicit call. Without granted consent it omits identity
  and targeting attributes and uses a separate cache scope.
- **Experiments (off by default)**: a server-evaluated variant assignment
  consumer behind `experiments_enabled = true`, which also requires
  `app_url` AND `publishable_key`. It requires analytics consent `granted`,
  and fails closed (no variant served, getters `nil`) until experiments are
  enabled server-side for the app — so a build with the flag on simply runs
  the control experience. See the README's "Experiments" section and
  `docs/configuration.md`.
- **Crash reporting**: a separate `shardpilot.crash` module posting crash
  report JSON to a dedicated crash ingest endpoint, with PII scrubbing,
  write-ahead pending storage, and deterministic non-fatal sampling.
- **Not provided today**: no automatic remote-config refresh, no packaged
  release ZIP assets (source archives
  only). (Live Lua script-error capture IS available as the opt-in
  `crash_hooks_enabled` crash flag, default off — see the crash
  section.)
- **Deployment availability is not verified by this SDK source.** Use an
  endpoint supplied for your environment. The SDK is v0 alpha and the API
  may change before v1.

## Install

Version pin (CI-checked): this skill matches shardpilot-defold `v0.31.0`.

This version includes request compression, a 15-second flush default, independent retry pacing, typed progression/ad verbs, and terminal rejection history; these were absent from `v0.10.1`.

Two supported paths:

1. **Vendor the `shardpilot/` directory** into your project. Copy the whole
   directory; it is self-contained Lua source. (This repo's
   `[library] include_dirs = shardpilot` line in `game.project` exists to
   expose the folder to dependency consumers — you do not need it in your own
   game when vendoring.)
2. **Pin a Defold library dependency** to a published tag's source archive:

```ini
[project]
dependencies#0 = https://github.com/shardpilot/shardpilot-defold/archive/refs/tags/v0.31.0.zip
```

`v0.31.0` is the version this skill matches, and it is the same pin the
README's Installation section carries.

The earlier off-main `v0.10.1` tag still declares `0.10.0`; see the [changelog](../../../CHANGELOG.md).

Ordinary tags DO come from the merge of the matching version-bump commit, never
before it, so for those there is a short window right after the merge in which
the URL above does not resolve yet — if it 404s, WAIT for the tag rather than
pinning an earlier one. Do not fall back to `v0.6.0` through `v0.10.0`. Note
there
is no packaged ZIP asset attached to any GitHub Release — the tag source
archive is the only hosted dependency URL. Pin a tag rather than tracking
`main` so your build does not shift under you between releases.

Then:

<!-- doc-region: none -- the dependency line, not the integration flow -->
```lua
local shardpilot = require "shardpilot.sdk"
local crash = require "shardpilot.crash" -- only if you use crash reporting
```

## Credentials

Two analytics auth modes; configure **exactly one** (plus one exception below):

- **Mode A — `publishable_key`**: the publishable `sp_ingest_…` ingest key. It is
  **non-secret by design** — safe to embed client-side, used directly as the
  `Bearer`, never expires. This is the normal choice for a shipped game
  client. One platform-side limit matters for consent: a publishable key can
  record consent denials, and anonymous grants where the service accepts them — see
  the consent section.
- **Mode B — `token_provider`**: an async function yielding a short-lived
  per-tenant **ingest JWT minted by your backend** (your backend holds the
  signing secret and binds the token to the current anonymous ID). Use this
  when you want per-player, revocable ingest credentials. Signature:
  `token_provider = function(callback) callback(token, expires_at_unix_ms, err) end`.
  The SDK handles refresh lead, expiry, and 401-remint.

With neither credential, init returns `auth_required`. Supply both only for
`app_url` or client purchase references to avoid `auth_mode_conflict`.
Setting `app_url` requires `publishable_key` even in Mode B
(`remote_config_publishable_key_required`).

Crash reporting uses a separate **`crash:write` API key** (`crash_key`),
used directly as the `Bearer` on the crash endpoint.

**Never hardcode secrets** in game code or the game repo. The publishable
`sp_ingest_…` key is the only credential designed to ship inside the client.
The Mode B signing secret lives on your backend only — never in the game.
Inject real key values from your build pipeline or a non-committed config;
in committed code use placeholders like `<YOUR-PUBLISHABLE-INGEST-KEY>`.
Tokens are memory-only in the SDK — auth material is never written to disk.

## Init

⚠ **`shardpilot.init` is NOT the first call. `consent_policy.prepare` is, and
`init` belongs inside its callback.** Requiring the SDK only loads code; `init`
builds the client, which loads the persisted scope record and **mints an
anonymous identifier** — an identity created for a player whose consent regime
has not been established yet. Resolve the policy first, and initialise only
when policy authority permits it. This build cannot authenticate consent plans:
`plan_used` stays false and `operation_blocks` is nil (unknown). The quick start
keeps all plan-dependent lanes closed, even with an adult player's grant. An
unsigned strict plan, unsigned SOFT plan or unsigned empty block list supplies
no authority. The later flow requires established policy authority; the quick
start has no independent one:

> Every block below is extracted byte for byte from
> `examples/minimal/main.script`. `test/test_documented_regions.lua` checks
> that the README and this guide match those source regions. Update the
> example first, then regenerate its quoted blocks.
>
> Replace the placeholder values (`workspace-example`, `user-example`, the
> localhost URLs) and the two globals — `host_age_band` is your age step and
> `present_consent_notice` is your screen. Nothing else needs editing to run.

The state the flow keeps, and why each piece of it exists:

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

One context, resolved on every trigger:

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

**The two globals you replace.** The age step comes first and is yours; so is
the screen. The placeholders below answer with the regime's own default, which
is what a player who closes the screen without touching the switch does:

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

The host screen calls `callback(granted, explicitly_decided)`. Mark an actual
On/Off choice with `true`, and the untouched default with `false`. Explicit Off
persists a denial in every regime; explicit On persists a grant. An untouched
SOFT default creates no grant or receipt and needs the host's separate
non-objection recording path. This signal grants no policy authority and does
not make SOFT processing available.

**Closing a lane is not a player decision.** A lane the policy closes is
stopped with `shutdown()` — never `set_consent(false)` or
`crash.set_enabled(false)`, which record a decision nobody made:

<!-- doc-region: suspend-analytics -->
```lua
-- ⚠ SUSPENDING A LANE IS NOT A PLAYER DECISION, AND MUST NOT BE WRITTEN AS
-- ONE. set_consent(false) records and persists an explicit denial and queues
-- its backend receipt; crash.set_enabled(false) persists an opt_out that
-- outlives the launch. Neither happened here: the POLICY changed, nobody
-- chose anything. shutdown() stops the client, writes no choice, and leaves
-- the player's standing answer intact for the next permissive plan.
local function suspend_analytics(reason)
	if not analytics_running then
		return
	end
	print("shardpilot: analytics suspended (" .. reason .. ")")
	-- shutdown() ends the session, delivers what is queued within its timeout
	-- (10 s by default) and answers on the main loop. update() keeps pumping
	-- the closing client, so the flag stays set until that answer: until then
	-- the module still holds it, and a new init() would be refused.
	analytics_closing = true
	shardpilot.shutdown(nil, function(ok, err)
		if not ok then
			print("shardpilot suspend ended with " .. tostring(err))
		end
		analytics_closing = false
		analytics_running = false
	end)
end
```

<!-- doc-region: suspend-crash -->
```lua
-- ⚠ shutdown() CAN SAY "NOT YET". A crash POST dispatched in the real runtime
-- completes on a later frame, so while one is in flight shutdown returns
-- false, "pending" — the client is still initialised and still needs pumping.
-- Clearing the flag anyway would lose the retry: final() would skip it, and a
-- later start_crash would init over a client that never finished. So the flag
-- means "a client exists that has not finished shutting down", and it is
-- cleared only when shutdown says so.
local function suspend_crash(reason)
	if not crash_running then
		return
	end
	local ok, err = crash.shutdown()
	if ok then
		print("shardpilot: crash reporting suspended (" .. reason .. ")")
		crash_running = false
	else
		print("shardpilot: crash shutdown pending (" .. tostring(err) .. "); retrying")
	end
end
```

**Opening the analytics lane.** `init` builds the client and mints an
anonymous identifier, so it happens here and not at launch. Under Mode B
`identify` can refuse with `events_pending`; the answer is then not recorded
and nothing starts, and draining and retrying is yours — see the README's
host-requirements list:

<!-- doc-region: start-analytics -->
```lua
-- `newly_answered` is true only when a notice has just been completed. A
-- RESTORED answer re-initialises the client and stops there: client.new reads
-- the persisted consent decision back (client.lua:789-805), so calling
-- set_consent again would re-persist a decision nobody made twice and enqueue
-- a second receipt for it — a policy suspension would show up in the consent
-- trail as a player changing their mind.
-- Returns whether the fresh answer was CONSUMED — false means the write is
-- owed and the caller must keep it pending.
local function start_analytics(granted, decision, newly_answered, notice, explicit_decision)
	-- ⚠ init CAN FAIL, and a lane marked running on a client that was never
	-- built is a lane final() will try to shut down and update() will try to
	-- drive.
	local started_ok, start_err = shardpilot.init({
		ingest_url = "http://localhost:8080",
		workspace_key = "workspace-example",
		app_key = "app-example",
		environment_key = "develop",
		token_provider = function(callback)
			callback("client-token-placeholder", nil, nil)
		end,
		-- Remote config (optional). A separate endpoint from ingest_url; it
		-- authenticates with the publishable_key, so enabling it under
		-- Mode B requires the publishable_key too. See docs/configuration.md.
		app_url = "http://localhost:8081",
		remote_config_enabled = true,
		publishable_key = "sp_ingest_publishable_placeholder",
	})
	if not started_ok then
		print("shardpilot init failed: " .. tostring(start_err))
		return false
	end
	analytics_running = true

	-- ⚠ identify CAN REFUSE. Under Mode B, switching identity while the
	-- previous one still has undelivered events returns false, "events_pending"
	-- (client.lua:2124-2126): those envelopes were unlocked by a credential
	-- minted for the OTHER subject, so sending them after the switch would
	-- misattribute them. Draining them — flush, then re-identify — is the
	-- host's business and this quick start does not do it. What it must not do
	-- is record a consent decision for an identity the client did not accept.
	local identified, identify_err = shardpilot.identify("user-example")
	if not identified then
		print("shardpilot identify refused: " .. tostring(identify_err) ..
			"; flush and re-identify before recording consent (the host's to do)")
		return false
	end

	if not newly_answered then
		-- ⚠ A RESTORED GRANT STILL NEEDS ITS SESSION. The client is new; the
		-- consent decision came back from disk with it, but the session did
		-- not. Starting one without set_consent is the point: the decision is
		-- restored, not re-made.
		if granted then
			shardpilot.session_start()
		end
		return true
	end
	-- Each explicit decision posts a consent receipt kept in a durable outbox
	-- until the server acknowledges it, so a decision made offline still
	-- reaches the backend on a later launch. A DECLINE is recorded the same
	-- way — or set_consent("denied_forced_minor") when your age gate forces it
	-- (feature-detect with
	-- shardpilot.supports("consent_state_denied_forced_minor")).
	-- Only an untouched SOFT default is notice/non-objection. An explicit
	-- Off or On is a decision under every regime and must reach set_consent.
	-- Eligible hosts use record_non_objection with their own fresh evidence
	-- and wait for its trusted ACK. The current resolver cannot authorize
	-- this later flow, and this example supplies no independent authority.
	if not decision.explicit_grant_required and granted == true and not explicit_decision then
		print("shardpilot: SOFT regime — record the notice/non-objection basis yourself; " ..
			"set_consent is for an explicit decision")
		return true
	end

	-- ⚠ set_consent CAN FAIL TOO — a full consent outbox, a failed durable
	-- write. Starting the session anyway would emit events under a grant that
	-- was never recorded, which is the one ordering the consent outbox exists
	-- to prevent. The answer stays pending and is retried on the next trigger.
	local recorded, consent_err, consent_warning = shardpilot.set_consent(granted, notice)
	if not recorded then
		print("shardpilot consent not recorded: " .. tostring(consent_err) ..
			"; owed (retrying it is the host's — see the README)")
		return false
	end
	if consent_warning then
		print("shardpilot consent applied with warning: " .. consent_warning)
	end
	if granted then
		shardpilot.session_start()
	end

	-- Remote config: fetch explicitly (the SDK never fetches on its own).
	-- Getters serve the durable last-known-good snapshot immediately —
	-- including offline and before this fetch completes — and the caller's
	-- default until any configuration is available.
	shardpilot.fetch_remote_config(function(result)
		if not result.ok then
			print("shardpilot remote config unavailable: " .. tostring(result.error))
		end
	end)
	spawn_rate = shardpilot.remote_config_number("spawn_rate", 1.0)
	return true
end
```

**The crash lane is decided separately** and its flag comes from `crash.init`'s
own result, because a `crash_running` that lies makes `final()` shut down a
reporter that was never created:

<!-- doc-region: start-crash -->
```lua
local function start_crash()
	-- A separate module, endpoint, and crash:write key — see docs/crash.md.
	-- init auto-forwards a previous-session native crash dump (set
	-- previous_crash_capture_enabled = false for the manual flow). ⚠ THE FLAG COMES
	-- FROM THE RESULT: a crash_running that lies makes final() shut down a
	-- reporter that was never created.
	local ok, err = crash.init({
		crash_url = "http://localhost:8080",
		crash_key = "sp_crash_write_placeholder",
		app_key = "app-example",
		crash_component = "game-client",
		-- crash_hooks_enabled = true, -- opt-in Lua error auto-capture
	})
	crash_running = ok and true or false
	if not ok then
		print("shardpilot crash init failed: " .. tostring(err))
	end
end
```

**The one reconcile path.** Every trigger resolves the policy again and then
makes the running lanes match the answer. It closes on its own authority and
opens only on the player's:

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

**The lifecycle that drives it:**

<!-- doc-region: lifecycle -->
```lua
function init(self)
	resolve_and_reconcile()

	-- The window listener is installed HERE rather than inside a lane, because
	-- resume must be observed whether or not a lane was ever started: a closed
	-- lane needs nothing, but an open one has to be closeable. NOTE: Defold
	-- keeps a single window listener (window.set_listener replaces any
	-- previously set one), so put these branches inside your game's existing
	-- listener.
	if window and window.set_listener then
		window.set_listener(function(self, event, data)
			-- ... your existing resize/focus/iconify handling ...
			if event == window.WINDOW_EVENT_FOCUS_GAINED then
				-- Resume fences previous requests and resolves again before
				-- forwarding the event to any running client.
				consent_policy.invalidate()
				resolve_and_reconcile()
			end
			if analytics_running then
				-- Every window event goes to the SDK. A background signal
				-- snapshots undelivered events to the durable spool (on mobile
				-- an iconified app can be killed without final() ever running)
				-- and pauses the session; a foreground signal ends a session
				-- that stayed away session_timeout_seconds or longer. The
				-- next meaningful event opens the next session.
				shardpilot.on_window_event(event)
			end
		end)
	end
end

function update(self, dt)
	elapsed = elapsed + (dt or 0)

	if pending_notice then
		local deliver = pending_notice
		pending_notice = nil
		deliver()
	end

	-- ⚠ THE PLAN'S OWN DEADLINE, AND THE LANES STOP FIRST. A running lane was
	-- authorised by a plan that has now run out; it does not get to keep
	-- running while the replacement is fetched, or "expired" would mean
	-- nothing until the next unrelated trigger.
	if revalidate_at and elapsed >= revalidate_at then
		revalidate_at = nil
		suspend_analytics("plan_expired")
		suspend_crash("plan_expired")
		consent_policy.invalidate()
		resolve_and_reconcile()
	end

	if analytics_running then
		shardpilot.update(dt) -- drives flush timer + frame sampling
	end

	-- The pass a closing lane deferred, once the close has answered.
	if reconcile_owed and not analytics_closing then
		reconcile_owed = false
		resolve_and_reconcile()
	end
end

function final(self)
	-- The two lanes shut down separately, because they start separately.
	if crash_running then
		local crash_ok, crash_err = crash.shutdown()
		if not crash_ok then
			print("shardpilot crash shutdown not complete: " .. tostring(crash_err))
		end
		crash_running = false
	end
	if analytics_running then
		-- shutdown() ends the session and starts a bounded final flush. What it
		-- still holds is written to the durable offline spool at once and re-sent
		-- on the next launch, so the process may end before the answer arrives;
		-- the answer matters to a host that keeps running.
		shardpilot.shutdown(nil, function(ok, err)
			if not ok then
				print("shardpilot shutdown ended with " .. tostring(err))
			end
		end)
		analytics_running = false
	end
end
```

The local fallback is strict, default OFF, explicit grant required, crash OFF,
server analytics denied and child handling minimised. A well-formed unsigned
response reports `plan_unsigned`. A requested, validated advisory is detached
reference data for the host, never applied or cached by the SDK. No plan text,
restriction authority or authenticated validity window is forwarded. Preserve independent host restrictions
and treat unknown operation blocks as closed, never as an empty authorized set.
See the README's **Consent regime** section for the full contract.

The configuration itself:

<!-- doc-region: none -- the configuration table, whose fields are documented under it -->
```lua
local ok, err = shardpilot.init({
  ingest_url     = "<YOUR-INGEST-BASE-URL>",   -- https required outside localhost; no path/query
  workspace_key   = "<YOUR-WORKSPACE-KEY>",
  app_key         = "<YOUR-APP-KEY>",
  environment_key = "develop",
  publishable_key        = "<YOUR-PUBLISHABLE-INGEST-KEY>", -- Mode A (or token_provider for Mode B)
  -- app_url = "<YOUR-APPLICATION-ORIGIN>", -- optional; requires publishable_key
  -- remote_config_enabled = true, -- explicit opt-in
  -- app_version = "1.2.3", app_build = "456",
  -- diagnostics = function(issue) print(issue.scope, issue.status, issue.code) end,
})
```

Required: `ingest_url`, `workspace_key`, `app_key`, `environment_key`, and one
auth credential. `init` returns `true`, or `false, err` with a specific code
(`ingest_url_required`, `invalid_ingest_url`, `auth_required`,
`auth_mode_conflict`, `remote_config_publishable_key_required`, …). Useful defaults:
`batch_size = 25` (1–100), `buffer_size = 1000`,
`flush_interval_seconds = 15` (partial batches wait; empty queues send nothing),
full batches publish immediately, `flush()` runs on demand, and retries use their own clock,
`http_timeout_seconds = 15`, `spool_enabled = true`,
`spool_max_events = 500`, `spool_max_bytes = 262144` (max 393216),
`request_compression_enabled = true`.

**Batch bodies over 1 KiB are compressed**, with `Content-Encoding: deflate`
(RFC 1950 zlib) rather than gzip: the engine's `zlib` module produces that
framing and nothing else, and framing gzip by hand would mean a pure-Lua CRC32
over every batch on the flush path — a frame hitch traded for the bytes this
buys. Three things follow when you integrate:

- **The ingest body cap applies to the UNCOMPRESSED body.** Compression buys
  throughput, not headroom — keep sizing against `batch_size` as before.
- **You do not need to coordinate the rollout.** A deployment that cannot read
  the coding answers `400` with detail code `unsupported_content_encoding`; the
  client stops compressing for the session and re-sends the same batch
  uncompressed on the next tick, so the events land.
- **Engine builds without `zlib` simply do not compress.** The module is
  feature-detected; its absence is an ordinary uncompressed publish, never an
  error.

Set `request_compression_enabled = false` to opt out.

Wire the frame loop and teardown:

<!-- doc-region: none -- the one-line lifecycle reminder; the real lifecycle is the extracted region above -->
```lua
function update(self, dt) shardpilot.update(dt) end  -- drives flush timer + frame sampling
function final(self)      shardpilot.shutdown() end  -- bounded; what is held is spooled at once
```

Identity: a UUIDv7 `anonymous_id` is generated and persisted per app on first
init; `shardpilot.identify(user_id)` upgrades attribution. Identifiers are
capped at 512 bytes — oversized values are **rejected**
(`invalid_user_id` / `invalid_anonymous_id`), never truncated. The optional
`diagnostics` hook is the SDK's push-side observability surface: it receives
issue tables with `scope = "event" | "batch" | "consent" | "spool"`, plus
`"experiments"` once `experiments_enabled` is on — that scope carries the
skipped-exposure and failed-cache-persist conditions, so an integration that
switches exhaustively on the list must include it or discard exactly the
diagnostics that reveal a measurement gap.

## The consent-first contract (as implemented here)

This SDK implements the ShardPilot consent-first contract in full. Integrate
it exactly as below; the failure modes are silent data loss or compliance
bugs.

- **Four persisted states**: `unknown` (default) / `granted` / `denied` /
  `denied_forced_minor`. Record decisions with
  `shardpilot.set_consent(true | false | "denied_forced_minor")`.
- **Before admission.** Without a grant or a current recording ACK, every
  `track`/`screen_view`/`session_start` call returns
  `false, "consent_unknown"` and the event is **dropped, not held** — nothing
  is queued, nothing is spooled, zero analytics wire traffic. A grant opens
  the pipeline for future events only. A recording ACK also opens ordinary
  analytics for future events without durable buffering.
  After a denial the same calls return `false, "consent_denied"`. Runtime
  samples (`observe_ping_ms`, `observe_disconnect`, frame sampling) are
  dropped at the source while the pipeline is closed.
- **Grant-only spool.** Only a launch that starts with a persisted **grant**
  loads the offline event spool. Any non-granted init (denied, unknown, or an
  unreadable identity record) **purges** the spool without sending. A failed
  purge fails closed: the spool stops accepting/loading/re-sending, and
  `set_consent(true)` is refused (`false, "spool_purge_failed"`) until the
  purge lands — a grant never resurrects pre-revocation data.
- **Durable consent-receipt outbox.** Every explicit decision becomes exactly
  one receipt, retained in a durable per-app outbox (at most **32 entries**,
  oldest evicted first) until the server acknowledges it. Delivery is
  automatic — serial, oldest first, in decision order, retried with
  `Retry-After`/backoff pacing at every dispatch point
  (init/`update`/`flush`/`shutdown`) and across launches. You never deliver
  receipts yourself and there is no receipt endpoint to call: recording the
  decision with `set_consent` is the entire integration surface. Receipt
  delivery is consent-plane traffic — it stays permitted while analytics
  consent is denied or unknown, because the receipt documents the decision
  itself.
- **Confirm the installation's analytics grant.** With a publishable key,
  a qualifying `403 consent_grant_requires_verified_credential` can defer a
  durable anonymous grant until a later launch. A newer decision supersedes it.
  For checkout, enable `purchase_reference_enabled` and call
  `sdk.fetch_purchase_reference(callback)` explicitly. On success pass the
  UUID unchanged to the store. The SDK keeps the value in memory only.
- **Receipts before batches.** On each flush cycle, retained receipts are
  handed to the transport strictly **before** that cycle's event batch —
  sequencing (handoff order) only; the batch never waits for the receipt's
  acknowledgment. While an analytics **grant** receipt is still awaiting its
  handoff, the event batch waits for it; a `flush(timeout_seconds, callback)`
  whose deadline passes meanwhile answers `false, "consent_receipt_pending"`
  in its callback — expected and self-resolving on the next dispatch; do not
  treat it as an error.
- **Forced-minor denial.** For age-gate-forced denials (under-age
  players), record `set_consent("denied_forced_minor")`. Analytics-wise it is
  identical to `denied` (drop + purge + zero analytics egress); the receipt
  alone carries `reason = "denied_forced_minor"` so the backend can tell a
  band-forced denial from a chosen one. In a forced-minor session the **only**
  analytics-plane wire request is that denial receipt. Check the SDK
  version and its advertised capabilities before relying on this behaviour.
- **Start without the age question** *(new in `v0.29.0`)*. Only a game for a general
  audience of 13 and older, and only where the service allows it now. Ask at every
  launch with `age_ads_rules = 3` and `advisory = true`. Leave the question out only
  when `age_ads_rules.start_without_age_question` is `true` and `advisory.estimate` is
  `SOFT_OPT_OUT`; otherwise, also without an answer, ask the age first. Then show the
  line and the switch and declare `age_evidence_class = "not_asked"` without
  `eligible`. `age_question_required` means: ask the age now. An adult age told later
  is the same declaration as `"eligible_adult"`; what was taken before goes on. A lower
  age is `set_consent("denied_forced_minor")`. Copy the code of the chapter "Start
  without the age question" in `docs/sdk-reference.md`; never write the player's
  answer yourself.
- **Feature detection.** `shardpilot.supports(capability)` works before
  `init()` and returns `false` for unknown names on older and newer SDKs
  alike. Keys today: `"consent_receipt_outbox"`,
  `"consent_state_denied_forced_minor"`,
  `"experiments_assignment"`, `"experiments_age_band"`, `"event_schema_version"`
  (`track(name, props, context, { schema_version = n })`, n an integer
  1..65535; anything else answers `schema_version_invalid`),
  `"start_without_age_question"`.
  `"schema_revision_declaration"` returns `false`. Gate new call shapes on it — including the
  experiment surface, whose config field an older SDK would silently ignore:

<!-- doc-region: none -- the feature-detection API, outside the quick-start flow -->
```lua
if shardpilot.supports("consent_state_denied_forced_minor") then
  shardpilot.set_consent("denied_forced_minor")
else
  shardpilot.set_consent(false)
end

-- Same guard before the experiment surface: an older pinned SDK ignores
-- experiments_enabled silently and has none of these five calls.
if shardpilot.supports("experiments_assignment") then
  shardpilot.fetch_experiment_assignment("menu_layout", function(result) end)
end
```

`set_consent` returns `true`, or `false` with a code — and whether the
decision applied depends on the code. On `consent_persist_failed` (the durable
identity write failed — call again to retry) and
`consent_outbox_persist_failed` (receipt not yet durably captured; the write
retries automatically) the in-memory decision DID apply.
`spool_purge_failed` is two-sided: on a **denial** it means the denial applied
but the durable spool purge is still owed (retried automatically at later
dispatch points); on a **re-grant** it means the grant was **not** applied —
the persisted state stays denied until the purge lands — so retry
`set_consent(true)` and do not proceed as if granted.

## Sending analytics events

### Core app helpers and optional Gameplay Layer

Every app has three core helpers on `shardpilot.sdk` (no game concepts in core):

- `shardpilot.screen_view(name[, props])` — emits `app.screen_view` v1 with
  `screen_name` and automatic `previous_screen_name` (omitted on the first
  screen).
- `shardpilot.feature_used(key[, props])` — emits `app.feature_used` v1 with
  `feature_key`.
- `shardpilot.start_tutorial(id[, { resumed, props }])` — returns a tutorial
  object (never `nil`) with `:step(name, index[, props])`, `:complete([props])`,
  and `:skip([props])`. Emits `tutorial_start` v1 (omitted when `resumed = true`),
  `tutorial_step_complete` v1 (`step_order = index`), `tutorial_complete` v1,
  and `tutorial_skip` v1 (`step_id` last reached).

Games can additionally require the **optional** `shardpilot.gameplay` module
(or `gameplay.new(client)` when using `shardpilot.new(config)`):

<!-- doc-region: none -- optional gameplay layer and core screen_view/feature_used/start_tutorial examples -->
```lua
local shardpilot = require "shardpilot.sdk"
local gameplay = require "shardpilot.gameplay"

-- Core app calls
shardpilot.screen_view("home", { tab = "play" })
shardpilot.feature_used("dark_mode", { enabled = true })
local tut = shardpilot.start_tutorial("onboarding_v1")
tut:step("connect_account", 1)
tut:skip({ trigger = "skip_button" })     -- or tut:complete()

-- 1. Progressions (kind: [a-z_], 1..40 chars, no digits)
local match = gameplay.start_progression("match", "dust_arena", {
  mode = "5v5",
  uuid = match_uuid,
})
local round = gameplay.start_progression("round", "round_1", { index = 1, parent = match })
round:finish("draw", { score = 0.5 })
match:finish("success", { score = 3, props = { placement = 1 } })

-- Continue the same try after a reward ad or gem spend (increments continues):
local run = gameplay.start_progression("run", "endless_desert", { mode = "daily" })
run:finish("ended", { score = 5000 })
run:reopen()
run:finish("ended", { score = 8400 })

-- Look up newest open progression or restore from save (sends no start):
local active = gameplay.current_progression("quest")
local quest = gameplay.restore_progression(saved_uuid, "quest", "escort_merchant", {
  elapsed_ms = 20000,
})

-- 2. Resources (coins, energy, lives, idle scales such as 1.5e33)
--    Calls without own props aggregate per minute, at progression finish, and before background.
gameplay.earn("coins", 50, "level_reward", { balance_after = 350, progression = match })
gameplay.spend("stardust", 1.5e33, "prestige_upgrade", {
  item_type = "upgrade",
  item_id = "quantum_reactor",
  balance_after = 2.5e32,
})
```

- **Wire versions**: `progression_start` and `progression_end` use schema
  version `1` from a game client (`2` from a backend source); `economy_tx` uses
  schema version `3` from a game client (`2` from a backend source);
  `tutorial_start`, `tutorial_step_complete`, `tutorial_complete`,
  `tutorial_skip`, `app.screen_view`, and `app.feature_used` use schema version
  `1`.
- **Foreground timing**: progression and tutorial handles measure active
  foreground milliseconds excluding background intervals reported via
  `on_window_event`, and preserve elapsed time across backward clock jumps. Pass
  `duration_ms` in `finish(result, options)` (or call `prog:set_duration_ms(ms)`)
  to override. A killed process emits no implicit end event.
- **Consent**: objects started before consent work locally and emit their start
  with `late = true`, in the session that the game opens next, if still open when
  consent is granted; objects ended before
  consent are never sent; a consent denial empties open objects and drops
  pending resource buckets.
- **Rules**: `start_progression` and `start_tutorial` never return `nil`
  (refused handles return `false, reason`); custom `props` keys may not begin
  with `sp_` and typed keys win; no call throws, blocks a frame, or allocates
  per frame; custom events continue through `shardpilot.track()`. Purchases stay
  server-reported or store-connected, and crashes use `shardpilot.crash`.

### General tracking and legacy level verbs

<!-- doc-region: none -- the consent API surface, listed call by call -->
```lua
shardpilot.set_consent(true)                    -- prerequisite: nothing flows before this
shardpilot.session_start()                      -- emits app.session_started
shardpilot.screen_view("menu")                  -- emits app.screen_view with previous_screen_name
shardpilot.track("play_cta_click", { cta_source = "main_menu" })
shardpilot.observe_ping_ms(42)                  -- feeds network_summary
```

- The event-enqueue helpers (`track`, `screen_view`, `session_start`) return
  `ok, err`. `track` failure codes: `consent_unknown`, `consent_denied`,
  `event_name_required`, `identity_required`, `invalid_props`,
  `invalid_context`, `queue_full`, `shutdown`.
- The typed progression verbs *(new in `v0.10.2`)* —
  `sdk.track_level_start(level_id, attempt[,
  props])`, `sdk.track_level_complete(level_id, attempt, duration_ms[, score][,
  props])`, `sdk.track_level_fail(level_id, attempt, duration_ms[, fail_reason][,
  props])` — emit the canonical `level_start` / `level_complete` / `level_fail`
  and validate the schema's bounds before anything is queued. Their own codes,
  on top of `track`'s: `level_id_required`, `invalid_attempt` (an integral
  number in 1..65535 — `2.5` is refused; `2.0` is the integer 2, because Lua
  5.1 has one number type), `invalid_duration` and `invalid_score`
  (integral, 0..4294967295),
  `invalid_fail_reason`, and `source_not_client` — these schemas are
  client-source only. An absent `score` or empty `fail_reason` is omitted from
  the wire even when `props` carries that key.
- The typed ad verb *(new in `v0.10.2`)*
  `sdk.track_ad_impression_revenue(impression_id, network,
  revenue_micros, currency[, revenue_precision, ad_unit, ad_format,
  placement])` emits `ad_impression_revenue`. It takes NO props table — that
  schema forbids undeclared keys — and revenue rides as an integer in
  millionths of a currency unit. Its own codes: `invalid_impression_id`,
  `invalid_network`, `invalid_revenue_micros`, `invalid_currency`, one per
  optional field, and `source_not_client`. Beyond the SDK's own gate the
  ingest applies the workspace's `ad_revenue` consent posture and can
  suppress the event per event inside an ACCEPTED batch with
  `suppressed_ad_revenue_consent`; this SDK cannot see that grant. The observer calls
  (`observe_ping_ms`, `observe_disconnect`) return **nothing** — they feed the
  samplers only while consent is granted and are silent no-ops otherwise; do
  not wrap them in `ok, err` handling.
- Batches dispatch when the queue reaches `batch_size` or every
  `flush_interval_seconds`, driven by `update(dt)`; `flush()` forces a cycle.
  A session is opened lazily on the first `track` if you never called
  `session_start` (the server requires a `session_id` for client sources).
- `persist()` snapshots undelivered events into the durable spool without
  sending. `on_window_event(event)` does this on a background signal and also
  drives the automatic session boundary, so forward every window event to it;
  call `persist()` directly only where there is no window listener.
- `shutdown(timeout_seconds, callback)` ends the open session with
  `app_final`, writes what the client holds to the spool at once, delivers it
  within the timeout (default 10 s) while `update()` keeps pumping, and tears
  the client down when that settles or at the deadline. The callback answers
  once: `true`, `false, "pending"` (the remnant is in the spool, re-sent next
  launch) or `false, "spool_persist_failed"` (storage could not keep
  everything; a `shutdown` diagnostic names it). Nothing needs a retry: the
  client ends by its deadline while `update()` keeps running.
- The SDK sends no schema-set revision header and exports no default digest.
  There is no `schema_revision` configuration key; constructors reject it with
  `unknown_config_key`.

## Remote config

Set `app_url` and `remote_config_enabled = true` to construct this consumer;
the switch defaults to false. Experiments can use `app_url` independently.
Explicit fetch only — the SDK never fetches on its own; there is no automatic
or interval refresh. The fetch is
`GET {app_url}/config/v1/{workspace_key}/{environment_key}` in every consent state.
Granted consent permits the persisted anonymous ID in `X-ShardPilot-Anonymous-Id`.
Unknown and both denied states omit that header and all targeting attributes.
The host user ID is never sent and there is no request body. Fetches authenticate with the publishable
`publishable_key`. Identifier-free requests use an empty client cache component and
never reuse identified values or ETags, including on restart. Responses retain
the scope selected at dispatch, even when consent changes before they arrive.
Getters keep their last served snapshot until another response replaces it.

<!-- doc-region: none -- the remote-config API, which the flow only parks a value from -->
```lua
shardpilot.fetch_remote_config(function(result)
  -- result = { ok, from_cache, error?, values?, version? }
end)
local spawn_rate = shardpilot.remote_config_number("spawn_rate", 1.0)
local motd       = shardpilot.remote_config_string("motd", "")
local hard_mode  = shardpilot.remote_config_boolean("hard_mode", false)
```

Semantics to rely on: 200 serves fresh values and overwrites the durable
cache; 304 serves the cache (`from_cache = true`); transient failures
(offline, 408, 429, 5xx, malformed body) serve the last-known-good cache with
`error` set; **401/403 fail closed** (`error = "unauthorized"`, cache not
served); any other status is a permanent failure (`http_<status>`). Typed
getters never touch the network and serve the caller's default until config is
available; the last-known-good snapshot survives restarts and offline
launches. `remote_config_version()` reads the response wrapper's `version`
metadata.

Client teardown discards remote-config responses still in flight and cancels
their callbacks. Use the shutdown callback before creating a replacement client.

Targeting attributes are a dark opt-in and — unlike the fetch —
granted-consent-only. They do not enable remote config: the consumer needs
`remote_config_enabled = true` first. Then `remote_config_attributes_enabled = true` plus
`shardpilot.set_remote_config_attributes({ geo = "US", … })` makes fetches
carry the experiment attribute vocabulary (`geo`, `app_version`,
`device_type`, `install_date`, `user_segment`, `custom_attribute_<name>`;
≤512-byte values, 64-attribute cap, sorted; out-of-vocabulary names dropped,
never sent) as query parameters for server-side delivery rules. Attributes
ride ONLY while consent is granted — unknown or denied consent (forced-minor
included) fetches without identity or attributes. Default
`false`: the fetch URL stays byte-identical to the attribute-less path and
the setter is inert. The flag requires `app_url`
(`remote_config_attributes_requires_app_url` otherwise).

## Crash reporting

Crash reporting is a **separate module with separate init and credentials** —
crashes are never wrapped as analytics events, and analytics consent does not
gate them.

<!-- doc-region: none -- the crash module surface, documented separately from the flow -->
```lua
local crash = require "shardpilot.crash"
crash.init({
  crash_url = "<YOUR-CRASH-INGEST-BASE-URL>", -- base URL only; route appended by the SDK
  crash_key    = "<YOUR-CRASH-WRITE-KEY>",       -- crash:write scope
  app_key           = "<YOUR-APP-KEY>",
  app_version      = "1.2.3",
  -- platform = "windows", -- auto-detected in-engine; outside Defold an
  --                       -- unrecognised runtime is sent as "other"
  -- crash_hooks_enabled = true, -- opt-in Lua script-error auto-capture (dark by default)
})
-- crash.init auto-forwards last session's native dump;
-- set previous_crash_capture_enabled = false to call crash.capture_previous() manually instead.
crash.record_breadcrumb("menu.open")
```

- Reports go to `POST {crash_url}/api/v1/crashes/ingest` as a crash
  report JSON body (`crash_id` UUIDv7, `occurred_at`, `exception`,
  `threads[]`/`frames[]`, `breadcrumbs[]`, …). Lua-level errors use
  pre-symbolicated frames (`function`/`file`/`line`); native dump frames are
  resolved server-side.
- **Legitimate-interest posture with a persisted opt-out.** Crash reporting is
  ON by default (no first-run decision needed). `crash.set_enabled(false)`
  persists a per-app opt-out that stops **collection**, not just sending:
  `emit`/`emit_fatal`/`capture_previous`/`resend_pending` return
  `false, "crash_disabled"`, nothing is written, the breadcrumb ring is
  emptied and refuses entries, and the previous-session dump stays unread. If
  the persisted opt-out record cannot be read (or is malformed), the client
  **fails closed** — disabled until a new `set_enabled` decision persists.
  `crash.is_enabled()` returns `enabled, reason`
  (`"opt_out" | "settings_read_failed" | "not_initialized"`).
- **Fatal is never sampled**; non-fatal `emit` is sampled deterministically
  1-in-N (`crash_sample_every`, default 1 sends every one; at N the first N−1
  non-fatals of a process are dropped), then capped per client
  (`crash_session_max_reports`, default 100, at least 1). `crash_sample_every = 0` disables
  all non-fatal reports, including a custom `sampler`; at a positive rate,
  a custom sampler returning `true` admits every non-fatal.
- **Write-ahead durability (best-effort)**: before its send attempt, every
  dispatched report is persisted to a bounded per-app pending sidecar
  (8 records / 64 KB each / 384 KB total, ~7-day TTL) and re-sent
  byte-identical on a later launch until acknowledged (de-duplicated by
  `crash_id`). When that durable write fails (storage quota/failure, an
  oversized body, or a host without the save-file API), the report is
  retained only in a bounded in-session memory fallback — still dispatched
  and retryable in-session, but it does **not** survive process death;
  `crash.snapshot().persist_failed` counts these.
  `crash.capture_previous()` runs a resend pass; `crash.resend_pending()`
  retries later in-session.
- **Opt-in Lua script-error auto-capture** (`crash_hooks_enabled =
  true`, default **off**): the SDK installs a `sys.set_error_handler` handler
  forwarding each unhandled script error as a fatal `lua_error` report
  (message → reason, traceback → `raw_text`), capped at 10 per session and
  gated on the opt-out. Defold has ONE process-wide handler slot — opting in
  replaces a game-installed handler; keep it off and call `crash.emit_fatal`
  from your own handler if you need both.
- **Engine-module symbol identity**: the `dmengine` module's `debug_id` is
  synthesized as `dmengine-<version_sha1>` from `sys.get_engine_info()`, so
  uploading Defold's published per-release engine symbols under that debug id
  makes engine frames resolve; other modules stay name-keyed (the engine
  exposes no debug ids for them).

## Offline / spool expectations

- Enabled by default (`spool_enabled = true`). Bounded: `spool_max_events`
  (default 500) and `spool_max_bytes` (default 256 KB, hard max 384 KB under
  the engine's 512 KB save-record cap); over a cap the **oldest** entries are
  evicted first.
- Spooled on: transient publish failures (offline, timeout, 429, 5xx, Mode B
  401), the undelivered remnant at `shutdown()`, and explicit `persist()`
  snapshots. Permanent rejects are never spooled.
- Resend on the next launch: verbatim envelopes (original `event_id` +
  `event_ts`, so the server de-duplicates), chunked to `batch_size`, before
  fresh events, through the same token/consent/backoff gates. Entries leave
  the spool on server acknowledgment (ack-based, keyed by `event_id`).
- Events expire seven days after local intake. A try without an answer sets no
  limit: retries keep the original envelope bytes and IDs, and an event counts
  once by its ID. A missing or invalid intake time expires; one ahead of the
  device clock starts again. `snapshot().spool_expired` and the matching
  diagnostic name each expired original event ID. Sending does not wait for the
  disk. See the README delivery-age contract and one live client per app.
- A `429 Retry-After` deadline persists with the record and is honored across
  relaunch (clamped to 24 h).
- Consent rules override durability: denied purges the spool; only a
  granted launch loads it (see the consent section).
- On hosts without Defold's save-file API the spool falls back to process
  memory and `shutdown()`/`persist()` honestly report `spool_persist_failed`
  rather than claiming durability.

## Verify your integration

Run this checklist in-game (or in a host with `http.request` available)
against a reachable ingest endpoint. Every observation below is the SDK's real
surface — no guessing from logs.

1. **Policy first**: `consent_policy.prepare(context, cb)` calls back exactly
   once. In this build every response is unused: verify `plan_used = false`,
   strict default OFF, and `operation_blocks = nil` (unknown). The quick start
   must initialize no processing lane, even for an adult granting consent.
   Remaining runtime checks below require an independent host policy; the
   unsigned policy response cannot establish that prerequisite.
2. **Init**: inside that callback, `shardpilot.init(cfg)` returns `true`. A
   `false, err` here is a config mistake; the `err` code names the field.
3. **Consent-first sanity**: before any grant, `shardpilot.track("t")` returns
   `false, "consent_unknown"` — if it returns `true`, you are not on the
   consent-first pipeline you think you are.
4. **Grant**: `shardpilot.set_consent(true)` returns `true`.
5. **Emit a test event**: `shardpilot.track("integration_test", { ok = true })`
   returns `true` (enqueued).
6. **Deliver**: keep calling `shardpilot.update(dt)` from your script's
   `update`, or call `shardpilot.flush(10, function(ok, code) ... end)`. HTTP
   is async, so the answer arrives in the callback on a later frame; the
   return value only says the call was taken. `true` means everything held at
   the call was delivered; `false, "pending"` means the timeout passed with
   events still queued, and `false, "consent_receipt_pending"` that a grant
   receipt was still awaiting handoff.
7. **Confirm acceptance** via `local s = shardpilot.snapshot()` (a copy of the
   client counters):
   - `s.enqueued` ≥ 1, `s.published` ≥ 1, and **`s.accepted` ≥ 1** — the
     server 202 body is parsed per event, so `accepted` counts events the
     server actually accepted, not just batches sent.
   - In Mode B, `s.consent_recorded` ≥ 1 once the grant receipt is
     acknowledged. In Mode A do **not** expect that for a grant: the platform
     accepts only denial receipts from a publishable key, so the grant
     receipt is terminally rejected (surfaced via the `diagnostics` hook,
     `scope = "consent"`) and the grant must be recorded server-side through
     your backend (see the consent section).
   - Nonzero `s.rejected` / `s.suppressed` / `s.duplicates` mean per-event
     problems: check `s.last_event_issue` (a `status:code` string) and the
     `diagnostics` hook (`scope = "event"`, e.g. status
     `suppressed_no_consent` on a strict-consent workspace whose grant
     receipt has not landed server-side yet).
   - `s.last_error` holds the last transport/server error
     (e.g. `unauthorized`, `http_0`, `transient_429`) — `unauthorized` in
     Mode A means a wrong/revoked publishable key and is terminal for the
     batch.
8. **Remote config** (if configured): `fetch_remote_config(cb)` calls back
   with `result.ok = true` and your published `values`; a second fetch
   typically serves the ETag-revalidated cache (`from_cache = true`).
9. **Crash plane** (if configured): `crash.emit_fatal({ exception = { type =
   "lua_error", reason = "integration test" }, threads = { { id = "main",
   crashed = true, frames = { { ["function"] = "test.verify" } } } } })`
   returns `true`; then `crash.snapshot()` shows `emitted` ≥ 1 and, after the
   async callback, `accepted` ≥ 1 (`suppressed` counts reports the server
   accepted but did not store; `last_error`/`last_issue` name failures).
   Outside the Defold engine, set `platform` explicitly in `crash.init` if
   you want a specific value: auto-detection cannot identify the runtime there
   and the report is sent as `other`.
10. **Offline durability**: go offline, `track` a granted event, then make it
   durable **before** killing the app — a kill right after `track` alone
   loses the event, because `track` only queues it in memory. Either call
   `persist()` (or run `shutdown()`), or keep pumping `update` until the
   failed offline publish spools the batch (`snapshot().spooled` ≥ 1). Then
   kill, relaunch, come back online — `snapshot()` shows `spool_resent` ≥ 1
   and the event arrives with its original `event_id`.
11. **Shutdown**: `shardpilot.shutdown(10, function(ok, code) ... end)`
    answers `true` in its callback once everything is delivered (keep pumping
    `update` until then; see the shutdown notes above).

## Known limitations (release preparation 2026-10-02 for `v0.11.2`)

The consent-regime host requirements and limits are recorded in the
[v0.11.0 release notes](../../../CHANGELOG.md); preparing a policy does not
replace the application's lifecycle or consent handling. Rechecked the three
existing limits against source at `247b6615` on 2026-10-02, including all four
changed library files since `v0.11.1`. They still hold: `v0.11.2` changes
experiment age withdrawal, fact-key history and pending age declarations,
without changing the CI, script-error-handler or deployment boundaries.
The additional experiment limits below follow from those source changes;
this is not a verification of a deployed service.

- **CI builds the library but does not run your integrated game.** CI runs
  every `test/test_*.lua` suite under Lua 5.1, LuaJIT and host-only Lua 5.4,
  and its `bob-build` job resolves and builds a real Defold library harness.
  Validate gameplay and lifecycle behavior in your own engine integration.
- **Lua script-error auto-capture is OPT-IN and replaces the handler slot**:
  live Lua errors report only when `crash_hooks_enabled = true`
  (default off), and opting in installs the SDK's `sys.set_error_handler`
  handler into Defold's single process-wide slot — keep the flag off and
  call `crash.emit_fatal` from your own handler if you need both.
- **Platform availability is a deployment fact.** Production ingest and
  hosted documentation availability are not verified by this source check.
  Use the endpoint supplied for your environment and the in-repo `docs/`
  for the SDK contract.
- **One live client per configured app.** Clients sharing `workspace_key`
  and `app_key` use the same persisted records but separate in-memory state;
  one client's age refusal does not stop the other's serving or delivery.
  Follow the replacement lifecycle in
  [configuration](../../../docs/configuration.md#one-client-per-app).
- **Age withdrawal cannot recall facts already on the wire.** They may have
  been delivered; the client filters them from a retained failed batch and
  from a pre-settle persistence snapshot so they are not retried. This is
  not a server-side erasure guarantee.
- **Withdrawal durability depends on successful storage.** If removing
  withdrawn facts from the spool fails, a separate debt record prevents
  their replay on restart. If both the spool rewrite and that debt write
  keep failing through process exit, the old durable facts can replay.
  Without the save-file API, the fallback is process-local memory.
- **The experiment record's size cap can discard fact-key history.** When
  its approximate 393216-byte cap still cannot be met after evicting all
  assignment entries, the stored history is omitted too. Memory retains
  those keys for this process, but a restart can lose the keys needed to
  match older spooled facts to a later age refusal. This bounds the durable
  record; it does not guarantee complete history across restarts.
