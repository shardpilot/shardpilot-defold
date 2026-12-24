# Privacy And Tokens

For iOS, explicitly merge the SDK's `v0.11.0` manifest fragment into the
game-owned manifest. The [iOS privacy guide](ios-privacy.md) maps data types,
consent defaults and linkage, documents system-information minimization, and describes
the final archive/report evidence still required.

ShardPilot Defold SDK v0 keeps tokens in memory only. Client tokens are
memory-only — they are never written to the identity record, the crash-retry
sidecar, or the offline event spool. The live event queue is in-memory; only
undeliverable event envelopes are persisted, to the bounded offline spool
described below (disable with `spool_enabled = false` for a fully
memory-only event path).

Durable storage is namespaced per configured app. The identity record —
the generated UUIDv7 anonymous ID and the analytics consent decision; plus, when
a decision has superseded a consent trail this device could not read, the
timestamp of that decision, which kind of act it was (`"decision"` for a
choice the player made, `"receipt"` for an earlier choice recovered from an
undelivered receipt), and that decision's per-install sequence number — a
monotone counter, carrying no clock and no identifier, which exists only to order
two such acts that share a second — so that a consent record can state its own
provenance
instead of being indistinguishable from one written by a device that never met
an unreadable trail; plus,
once a run with `experiments_enabled` has minted one, the SDK-minted
experiment subject id (`spcid_…`) — is
written through
`sys.get_save_file("shardpilot.w<workspace-hex>.a<app-hex>", "identity")`
with `sys.save`/`sys.load`. Each raw identifier byte becomes two lowercase hex
digits; punctuation and case stay distinct even on a case-insensitive filesystem.
Every record category uses this base, with separate filenames or category suffixes.
An app-only crash scope uses an empty workspace segment. The storage-path format
changes here; records under earlier namespaces are not imported. Backend path
limits and write failures still use the storage failure behavior described below.
When the Defold `sys` API is unavailable, the record degrades to in-memory
state for the process lifetime.

Read the current in-memory decision with `client:get_consent_state()` or
`shardpilot.get_consent_state()`: `unknown`, `granted`, `denied`, or
`denied_forced_minor`. Reading has no network or persistence side effects and
does not prove that a decision is durable or its receipt was delivered. The
module returns `unknown` without a default client, including after successful
shutdown; a still-held client instance reports that instance's last state.

`set_consent(decision, notice)` records an explicit consent decision — `true`
(granted), `false` (denied), or the string `"denied_forced_minor"` (an
age-gate-forced denial) — over the consent states {unknown, granted, denied,
denied_forced_minor}. An explicit **granted** decision opens the event pipeline. The separate
[non-objection API](#non-objection-recording) can admit ordinary analytics after
a server ACK while the actual consent state stays unknown.

- **Unknown without an acknowledged non-objection** (the initial state on a
  fresh install — and what an unreadable identity record resolves to) transmits
  **no analytics events**: `track`, `screen_view`,
  and `session_start` return `false, "consent_unknown"` and the event is
  **dropped, not held** — nothing is queued, nothing is written to the
  offline event spool, `flush`/`update`/`persist` are clean no-ops, no
  consent receipt is sent, and runtime samples (`observe_ping_ms`,
  `observe_disconnect`, frame sampling) are dropped at the source so no later
  summary can carry pre-consent activity. There is
  **zero analytics wire traffic** and **no pre-consent data at rest**; a
  storage failure that loses the consent record therefore **fails closed**.
- **Only a launch that starts with a persisted grant loads the offline
  spool.** Any init in a non-granted state — denied, unknown, or an
  unreadable identity record — **purges** the spool record instead: a record
  found without an affirmative grant behind it cannot be proven to have been
  written under one (a pre-consent-first install spooled while "unknown" was
  still open, and an unreadable record may have carried a denial whose purge
  is still owed), so its envelopes are dropped rather than held for a later
  grant.
- **Granted** opens the pipeline for FUTURE events only — events and samples
  dropped while consent was unknown are gone by design.
- **The persisted decision belongs to the actor that made it.** A configured
  `anonymous_id` override that replaces a DIFFERENT valid persisted
  anonymous id boots a **fresh identity**: consent starts `unknown`, the
  previous actor's persisted decision is ignored — never applied to the new
  actor, which must decide for itself — the offline spool is purged through
  the standard non-granted init path (a failed purge fails closed under the
  same owed-wipe rule), and the identity rewrite persists the override with
  **no consent state carried over**, so the old decision is not re-recorded
  under the new id. A matching override — or none — restores the persisted
  decision unchanged. The reset is surfaced via the `diagnostics` hook as
  `scope = "consent"`, code `identity_override_changed`. Retained consent
  receipts are unaffected: they document the previous actor's own decisions
  and keep their normal load/delivery rules.
- **Denied** drops events at enqueue (`false, "consent_denied"`), clears the
  pending queue, discards in-flight batches on completion instead of retrying
  them, and purges the offline spool (see below). **New in `v0.11.0`:** it also closes
  the current session locally without an end event and discards its pending
  background deadline. A re-grant does not continue that session: the next
  resume or tracked activity announces a fresh `app.session_started`, at
  sequence 1. No delayed end is emitted for time spent under denial. A resume
  while still denied emits nothing; an accepted fresh start clears the restart
  obligation, while a queue-full refusal leaves it for retry.
  An explicit `session_end()` cancels that resume obligation, even when denial
  already closed the session; the next tracked activity can still start anew.
- **`denied_forced_minor`** is the band-forced denial the age-gate flow
  persists for under-threshold players. Every analytics gate treats it
  exactly like **denied** — same `consent_denied` refusals, same queue/
  in-flight/spool cleanup, same zero analytics egress on every later launch.
  Its consent receipt carries
  `reason = "denied_forced_minor"` so the server-side per-actor gate can tell
  a band-forced denial from one the player chose. In a forced-minor session
  the **only** analytics-plane request that leaves the device is that receipt
  POST. An ordinary grant is refused with `false, "consent_forced_minor"`,
  even after storage and purge recover. An ordinary denial still succeeds,
  keeps `denied_forced_minor`, and creates no new receipt. The scoped persisted
  state and original forced-denial receipt retain the restriction across restart;
  no separate exclusion flag is stored. Ordinary setters cannot reverse that
  exclusion. A successful anonymous-ID replacement clears the prior actor's
  exclusion and starts the replacement at `unknown`; same-ID and refused
  replacements keep it. The per-app store holds the current identity, so the
  host supplies the replacement actor's own consent and age decision.
  Feature-detect with
  `shardpilot.supports("consent_state_denied_forced_minor")`.

Setter success means the decision applied. An applied decision whose identity
write fails returns `true, nil, "consent_persist_failed"`; a failed spool purge or
undelivered receipt write uses `spool_purge_failed` or
`consent_outbox_persist_failed` in the same third value. When failures coincide,
that is their warning order. Refused decisions return `false, code` without
applying the requested state. Healthy decisions return `true`.

Explicit decisions are reported to `POST {ingest_url}/v1/consent` and never
ride the event envelope. Each new decision becomes exactly one receipt —
literal `workspace_key`, `app_key` and `environment_key` fields, the actor identifier and its `kind`,
`categories{analytics}`, a `decided_at` stamp, an `idempotency_key`, and
(forced-minor only) the `reason` — retained in the **durable
consent-receipt outbox** (see below) until the server acknowledges it:
receipts survive process death, re-send on later launches, and retry with
backoff until delivered, in decision order.

The private outbox keeps its existing scope names and values. Retries preserve
the actor, decision time, notice and idempotency key; no identity is reminted.

**The receipt's actor is the canonical actor**, chosen at
decision time exactly like the event plane binds identity: the verified
`user_id` (`kind = "user_verified"`) only when a Mode B `token_provider`
backs the session and the host has called `identify()`; the SDK-managed
`anonymous_id` (`kind = "anon"`) in every other case. A Mode A
self-asserted `user_id` is never the receipt actor — the publishable key
cannot vouch for it, and the server binds a publishable-key write to the
caller's own anon scope regardless. The `kind` rides the wire body by
default; `consent_kind_emission_enabled = false`
(see `docs/configuration.md`) suppresses the wire field for deployments
whose ingest service still strict-decodes the pre-amendment body — the
kind is still chosen, persisted, and used to pick the dispatch credential.
Credential selection is **most-vouching**: a receipt is sent under the
minted Mode B token whenever that token vouches for the receipt's actor —
the current verified `user_id`, or the current `anonymous_id` the mint
binds as its subject, so a current-anon grant stays deliverable in the
dual `token_provider` + `publishable_key` configuration — and under the
publishable `publishable_key` only when the token cannot vouch for it: a
HISTORIC-anon receipt (the key is the one credential that can still carry
it, and a refused historical grant is ineligible for deferred retry), and
every anon receipt in pure Mode A. `user_verified` receipts go only under
the minted Mode B token, never a publishable fallback.
`shutdown` tears the client down over pending receipts at once when they
are safely on disk; otherwise it retries the write until its deadline, then
tears down anyway and answers `false, "spool_persist_failed"`. While consent is unknown no receipt exists to send: the
receipt reports an explicit player decision, never the absence of one.

**Receipt delivery is consent-plane traffic, not analytics.** A receipt is
sent — and a retained receipt keeps retrying — even while analytics consent
is denied (either flavor) or unknown: the receipt documents the decision
itself, which is its legal purpose — it is what drives server-side
per-actor suppression and erasure consent rows, so a denial that never
reached the server would be a denial the backend could not honor. This is
consent traffic with no event payload. An install with no explicit decision
(an empty outbox) sends no receipts. Explicit identifier-free remote-config
fetches and separately configured crash reporting follow their own rules.

**Publishable-key receipts.** Denials, including forced-minor denials, apply
within the key's scope. The service can also accept anonymous grants when
enabled. If verification is required, a qualifying HTTP 403 with detail
`consent_grant_requires_verified_credential` can leave the original durable
grant in the [consent queue](configuration.md) for a later launch. A newer
decision supersedes it. Client-key consent writes consume ingest budget
whether accepted or rejected. A local grant alone cannot establish server
consent or authorize a purchase reference.

**Crash reporting is separate from analytics consent.** It is ON by default
(no first-run decision needed) with a persisted per-app opt-out:
`crash.set_enabled(false)` stops collection — not just sending — and is
honored on every later launch (see the crash sidecar section below). If the
persisted opt-out record cannot be **read** (a storage error — as opposed to
cleanly absent on a fresh install), the crash client **fails closed** and
sends nothing until an explicit `set_enabled` decision is persisted again.

- Durable storage is limited to ten small, bounded records, all written
  through Defold `sys.save`: the identity record described above, a bounded
  crash-retry sidecar, the crash-reporting settings record (both described
  below), the bounded offline event spool, the bounded consent-receipt
  outbox (both described below), the remote-config cache (described
  below), the small write-ahead consent denial marker (written before a
  denial is applied so the denial survives a crash mid-purge; no analytics
  payload — it carries the denial and, when that denial superseded an unreadable
  consent trail, the same provenance pair the identity record holds, so the fact
  is not lost if the identity write is what failed), and — created only by a run with `experiments_enabled` on — the
  experiment-assignment cache, its clear marker, and the age-withdrawal
  record, all three detailed below. The last four exist only once the feature
  that owns them has run: a build that has never denied consent and never
  enabled experiments carries six. No cookies and no other browser or
  tracking storage.

### What the experiment records hold (experiments-enabled builds only)

The first two records below are the most identifier-bearing storage the SDK
writes, and both are **retained across a consent downgrade and across a later
launch with `experiments_enabled` off** — retention is deliberate (see the
experiments consent rules), but it means an at-rest review must account for
them.

- **Experiment-assignment cache** — one size-capped record per app, holding
  per cached experiment: the **SDK-minted subject id** (`spcid_…`), the
  server-minted `assignment_key` and, for client-id-unit assignments, the
  server-minted `subject_fact_key`, the `variant_key`, the SDK's
  **depth-bounded copy of the variant payload** — structurally identical to
  what the server sent down to 16 levels of nesting, below which subtrees are
  truncated and never reach disk, so an at-rest audit should not expect a
  deeper subtree to be present — the `version`, its exact wire spelling, the
  `assignment_unit`, the fetch timestamp, `served_revision` (exact wire spelling),
  `served_kill_gate`, `served_at`, and — this is the part worth reviewing — the **normalized
  targeting attributes and age declarations the assignment was evaluated under**.
  These come from the host's `fetch_experiment_assignment` attributes or
  `fetch_experiment_assignment_with_age_band` declaration and attributes: `geo`,
  `app_version`, `device_type`, `install_date`, `user_segment`, and any
  `custom_attribute_<name>` values, including the age alias
  `custom_attribute_age_band`, plus canonical `age_band`. The age-band method
  inserts the host's declared `unknown`, `under_threshold`, or `adult` value;
  the SDK does not infer a player's age. Assignment normalization preserves
  age strings verbatim within the size bound and maps unusable age values to
  `unknown`, so they cannot become an adult declaration. These normalized
  values persist with a cached assignment for later revalidation.
  **If your game passes user-specific targeting values or an age declaration,
  those values are written to disk here.** An authoritative `age_ineligible`
  response removes that experiment's assignment and attributes from this
  cache and stops its revalidation; it does not erase the separate identity
  record or override the consent-downgrade retention described above. It
  also removes that experiment's undelivered exposure and outcome facts for
  the refused player from the offline event spool, matched by the player's
  subject fact key; when neither the response nor the player's cached
  assignment or owed exposure carries one, they are left in place. The same
  record also keeps a `fact_key_history` section: per experiment, the
  server-minted `subject_fact_key` values of the player's earlier assignments
  (a republished version rotates the key; a kill switch removes the
  assignment), including a new attribution key returned by apply, for as long
  as an undelivered fact still carries one, so a
  later `age_ineligible` refusal can withdraw those facts too. A key leaves
  the section once its last fact is delivered, dropped or withdrawn.
  A fetch declaring a non-adult age that ends without the server's answer
  (for example, a transient failure) removes the same data.
- **Experiment clear marker** — not merely a timestamp: it stores a timestamp
  **and the record scope**. That scope is a derived string over the workspace
  id, environment id, the SDK-minted subject id, the remote-config base URL,
  and a short non-secret fingerprint of the API key (a hash — the key itself
  is never written to disk). The same file also holds a versioned
  `declarations` section: pending non-adult declarations indexed by full scope
  and experiment key, with the server-minted subject-fact keys they cover.
  This section holds no targeting attributes or event payloads. It is saved
  before dispatch so process death cannot restore the previous adult assignment
  as though the declaration never happened. Recovery withholds that assignment
  and filters the covered undelivered facts, even on a rollback launch with
  experiments disabled. Synthetic-unit assignments are exempt. Independent
  whole-cache clears and declaration updates preserve each other's sections.
  Witnesses remain while their covered assignment or facts survive, or storage
  cannot prove their cleanup, and leave once those references settle. The file
  is capped at 393216 estimated bytes; an oversized update fails without
  discarding existing witnesses. Failed writes remain owed and surface as
  `experiments_pending` from `persist()`. A process death before any successful
  witness write retains the storage-down-through-exit limitation. This extends
  the existing clear record; the durable inventory remains ten records.
- **Experiment age-withdrawal record** (`experiments-withdrawn`) — written
  only when an age withdrawal (an `age_ineligible` refusal, or a non-adult
  declaration that ends unanswered) cannot rewrite the offline spool to
  remove the withdrawn facts. It holds the **event id and envelope timestamp
  (`event_ts`)** of each withdrawn experiment fact still in the spool, and
  nothing else, so the next launch drops those copies before anything is
  sent, with `experiments_enabled` on or off. It is cleared by the next spool
  write that lands and by any spool purge that lands (a consent denial, or a
  launch without a persisted grant or with the spool disabled). A launch that
  cannot read it drops every restored experiment fact instead, and keeps it
  for a launch that can. A failed clear after a successful spool write or purge
  remains owed at later dispatch, persist and shutdown points, even while
  consent is denied or spooling is disabled. New withdrawal debt revokes the
  older clear until its own removal rewrite lands.

- **The identity record also holds a copy of the subject id.** Once minted it
  is stored as `experiments_client_id` in the identity record described at the
  top of this document, and every later identity rewrite carries it forward —
  **including on launches with `experiments_enabled` off.** This matters for
  an erasure review: deleting the experiment records above does *not*
  remove every persisted experiment identifier, because this copy is what
  makes the subject sticky across launches in the first place.

The subject id is SDK-minted, never host-settable, and egresses only as the
assignment fetch's `subject_key`; it is never attached to an analytics event.
Erasing this at-rest state is a matter of clearing the app's saved data — the
SDK exposes no separate purge for it, and clearing only the experiment records
leaves the identity record's copy behind.
- All persistence goes through Defold `sys.save` only; on HTML5 builds Defold
  backs `sys.save` with browser storage, still limited to those records.

## Offline event spool

When an event batch cannot be delivered for a transient reason (offline,
rate-limited, or a server error), when undelivered events remain at
`shutdown()`, or when the host calls `persist()`, the event envelopes are
written to a per-app spool so a later launch can re-send them (de-duplicated
by the service on the stable event id). This spool:

- stores the **event envelopes already bound for the wire**, plus the local
  intake time per event ID. It stays outside the wire envelope; **never tokens**;
- is **bounded** by both an entry count (`spool_max_events`) and an
  approximate serialized size (`spool_max_bytes`), evicting the oldest
  entries first, so it can never grow without limit;
- is **per-app** (namespaced like the identity record) so two games on one
  device never share a spool;
- **honors consent**: only a launch that starts with a persisted grant loads
  it — ANY non-granted init (denied, unknown, or an unreadable identity
  record) clears it at load without
  sending — the purge runs even when the record cannot be read, so a corrupt
  record is still cleared — and `set_consent(false)` purges it at runtime; a
  denied actor's
  events never linger on disk, and neither do envelopes that cannot be
  proven to have been captured under a grant. Should the durable purge itself fail, the
  applied denial returns `true, nil, "spool_purge_failed"`; the spool goes **fail-closed**
  (nothing appended, loaded, or re-sent), and the purge is retried at later
  dispatch points and at the next launch until it lands. Revocation cleanup
  completes **before** an otherwise permitted grant takes effect: `set_consent(true)` is not
  applied while that purge is owed (the persisted decision stays denied), so
  pre-revocation events can never replay under a granted decision;
- expires individual events after seven days from local intake or fifteen
  minutes from the first potentially delivered HTTP attempt. Proven-unsent
  attempts and received `4xx` do not start a new ambiguity budget, but cannot
  clear an earlier one. Missing, invalid or future clocks expire conservatively,
  including legacy records; expiry reports `spool_expired` with the original ID.
  The clocks survive restart and are independent of the envelope's `event_ts`;
- is **cleared on acknowledgment** — entries are removed as soon as the
  server accepts their batch, or on a permanent rejection (never retried); a
  failed removal rewrite keeps them marked and retries until storage
  recovers;
- may store a server-requested **backpressure deadline** (a `429`
  `Retry-After` timestamp) so a relaunch does not hammer
  a server that asked for space;
- is **cleared on an identity change under Mode B auth** — envelopes whose
  anonymous ID no longer matches the client's are dropped at load rather than
  re-sent;
- **discards a corrupted record** and starts clean rather than erroring into
  game code;
- goes through Defold `sys.save` only (browser storage on HTML5); and
- can be **disabled** with `spool_enabled = false` — disabling also deletes
  any previously persisted spool record at the next init.

## Consent-receipt outbox

Optional notice provenance is three short identifiers, never notice text. The
[per-call carrier](sdk-reference.md#privacy--consent) is captured with its decision
and retained through retry and reload; it is not mutable client configuration.
A malformed tuple already on disk follows the existing unreadable-receipt hold,
rather than being silently stripped and resent under the original retry key.

Every explicit `set_consent` decision produces one consent receipt for
`POST {ingest_url}/v1/consent`. Until the server acknowledges it, the receipt
is retained in a small per-app durable outbox so an offline or crashed commit
still produces a server-side consent record once connectivity returns. This
outbox:

- stores only **consent receipts** — the decision's category flags, the
  canonical actor identifier the decision was keyed to and its `kind`
  (`"anon"` or `"user_verified"`, see above), the workspace/app/environment
  scope, a `decided_at` timestamp, an `idempotency_key`, (for the
  forced-minor state) the `reason`, and one piece of retention metadata that
  never reaches the wire: the decision-time anonymous id snapshot; **never
  event payloads and never tokens**;
- is **consent-plane only, in both directions**: no analytics data ever
  enters it, and — unlike the event spool — it is **never consent-purged**
  and its delivery is permitted while analytics consent is denied or
  unknown, because the receipt documents the decision itself (that is the
  record's legal purpose: server-side per-actor suppression and erasure rows
  act on it). An empty outbox produces zero traffic — an undecided install
  stays fully dark;
- delivers **serially, in decision order**, so the server applies the
  decision trail exactly as the player produced it;
- is **retried until acknowledged**: transient failures (offline, timeout,
  `429`, `5xx`) keep the receipt and retry at init, on the update/flush
  cadence, and at shutdown, honoring `Retry-After` and otherwise backing off
  exponentially — deliberately **no TTL**. Permanent rejections are dropped
  (surfaced through the `diagnostics` hook) so they cannot wedge the trail;
- is **pruned on success** — an acknowledged receipt leaves the record
  immediately; a re-send that raced an acknowledgment is de-duplicated
  server-side on the receipt's `idempotency_key`;
- is **bounded** (32 receipts) with **denial-preferring eviction**: overflow
  evicts the oldest pure-GRANT receipt first, and a denial-carrying receipt
  is evicted (oldest first) only when everything over the cap carries
  denials — a recorded denial is the compliance-critical write (a lost
  denial fail-opens the actor server-side), while a lost grant only delays
  pipeline opening and is re-writable — so the record can never grow
  without limit. The grant side of the same rule **fails closed**: when
  appending a grant's receipt would overflow the cap with no pure grant
  available to evict (a denial-full outbox), `set_consent(true)` is
  refused with `false, "consent_outbox_full"` — the state does not
  flip, nothing is evicted, every denial stays — and succeeds once the
  outbox drains below the cap; a denial append still applies (an
  all-denials overflow evicts the oldest denial in favor of the fresh
  one);
- is **fail-safe against corruption**: a malformed entry on disk is dropped
  at load — never sent, never a crash, never a blocker for well-formed
  receipts. Every retained receipt requires an allowlisted `kind` and its
  decision-time anonymous-ID snapshot. Missing or invalid metadata marks the
  trail unaccounted; ordinary retries cannot overwrite that evidence;
- **parks `user_verified` receipts while the current session cannot vouch
  for their actor** — no `token_provider` configured (a signed-out relaunch
  under the publishable key alone), no `identify()` yet, or a different
  user signed in (another actor's minted token could never deliver the
  receipt): a parked receipt is retained and persisted — still counted
  toward the cap — but excluded from dispatch and from the events-plane
  grant gate (it never wedges `flush()` or teardown, and never blocks a
  Mode B `set_anonymous_id` rotation — only anon-keyed receipts and an
  owed durable rewrite do, since a verified receipt keys to its user, not
  the anon), and delivers verbatim, same `idempotency_key`, the moment a
  Mode B session identifies as its actor again (`identify()` is a consent
  dispatch point) — always under a token minted for the vouching session:
  an identity change drops the cached Mode B token and fences any mint
  still in flight, so an unparked receipt never rides a credential minted
  for a previous session — so an undelivered verified denial survives
  signed-out relaunches;
- is **cleared on an identity change only when the receipt could never
  send**: in a Mode-B-ONLY configuration (no publishable `publishable_key`),
  anon-keyed receipts whose decision-time anonymous id no longer matches
  the client's are dropped at load (diagnosed as `identity_changed`) rather
  than replayed into a guaranteed auth rejection that would wedge the
  trail; with an `publishable_key` configured (Mode A, or Mode B + `publishable_key`),
  historic-anon receipts re-send under the publishable key unchanged — the
  historic actor is the correct subject of those decisions — and
  `user_verified` receipts are never dropped this way (they park, above);
- **surfaces a failed durable append**: when the write fails while the
  receipt is still undelivered, `set_consent` returns
  `true, nil, "consent_outbox_persist_failed"` (the decision itself applied and
  delivery still proceeds and retries) — the write is retried at every
  dispatch point, including `persist()` even with the event spool disabled;
- is **per-app** (namespaced like the identity record) and goes through
  Defold `sys.save` only (browser storage on HTML5), degrading to in-memory
  retention for the process lifetime outside Defold — in that degraded mode
  `shutdown()` keeps trying to deliver an undelivered receipt until its
  deadline and then answers `spool_persist_failed`, because nothing durable
  would survive the exit.
  After teardown the client dispatches nothing: a receipt still in flight
  settles its local bookkeeping, and the remaining durable receipts re-send
  on the next launch instead of chaining more requests.

## Crash-retry sidecar

If a previous-session crash report cannot be sent on the next launch because the
network is temporarily unavailable (offline, rate-limited, or a server error),
the prepared report is written to a small, per-app sidecar so it can be resent on
a later launch. This sidecar:

- stores only an **already PII-scrubbed** crash report (the same scrub applied
  before any report leaves the device);
- is **bounded** (a small fixed number of entries, each size-capped) so a
  persistently failing send can never grow the file without limit;
- is **per-app** (namespaced like the identity record) so two games on one
  device never share a queue;
- is **TTL-bounded**: a pending report older than about seven days is discarded
  on read rather than resent;
- is **local to the device** and goes through Defold `sys.save` only (browser
  storage on HTML5);
- is **cleared on success** — an entry is removed as soon as its report is
  accepted or terminally rejected, so it never accumulates; and
- **honors the opt-out**: while crash reporting is disabled, no entry is
  written (reports are not collected at all, not merely unsent — breadcrumbs
  included) and the
  existing backlog is neither loaded nor re-sent — it stays where it is,
  bounded by the ~7-day TTL, which a disabled client still enforces with a
  maintenance read at init (expired entries are pruned from disk even while
  the opt-out holds). Entries captured earlier under an enabled state
  re-send only if crash reporting is re-enabled while they are still within
  the TTL.

## Crash-reporting settings record

Crash reporting is ON by default and needs no first-run decision; an explicit
`crash.set_enabled(false)` persists the opt-out. This record:

- stores only the **boolean opt-out decision** (`crash_enabled`) — no
  identifiers, no payloads, no tokens;
- is **per-app** (namespaced like the pending-crash sidecar) so two games on
  one device never share an opt-out;
- is **fail-closed on read failure**: an absent record on a fresh install
  applies the default (enabled), but a record that cannot be READ (a storage
  error or corruption) — or that loads with a malformed, non-boolean
  decision — disables crash reporting entirely — nothing is
  collected or sent — until a later `set_enabled` call persists a readable
  decision again; and
- goes through Defold `sys.save` only (browser storage on HTML5), degrading
  to in-memory state for the process lifetime outside Defold.

## Remote-config cache

When remote config is enabled (`remote_config_enabled = true` with `app_url`
and `publishable_key`; default `false`), the last successfully
served configuration is kept in one durable per-app record so a restart or an
offline launch still gets the previously fetched values. This cache:

- stores only the **served configuration body and its ETag** — data the server
  sent TO the device — plus the (workspace, environment, client, url) scope
  string it was fetched for and a fetched-at timestamp; **never tokens**, and
  no analytics payload of any kind;
- is **per-app** (namespaced like the identity record) and additionally
  **scope-checked**: a record written for any other workspace, environment,
  client id, or endpoint is never served and is overwritten by the next
  successful fetch;
- is **one bounded record**, overwritten in place — it cannot accumulate;
- remains **available in every consent state**: unknown and both denied states
  omit the anonymous ID header and targeting attributes. The anonymous
  ID is sent only with granted consent; the host user ID is never sent and
  the request has no body. Identifier-free requests use an empty client cache
  component, so identified cache values and ETags are not loaded for them,
  including on restart. Responses retain their dispatch scope across consent
  changes. Getters keep their last served snapshot until a response replaces
  it; denial alone does not clear that snapshot;
- carries **targeting attributes only under an explicit grant** and opt-in
  (dark by default): with the targeting opt-in
  (`remote_config_attributes_enabled = true`) the attributes the game stores
  can accompany an already enabled fetch (`remote_config_enabled = true`).
  The attribute flag does not construct the consumer. Values set
  via `set_remote_config_attributes` ride the fetch as query parameters so
  server-side delivery rules can target this client — and they ride ONLY
  while the consent state read at dispatch time is granted. Unknown consent
  and both denied states (the forced-minor denial included) keep the fetch
  identifier-free and serve the configuration published for that route. The cache scope
  deliberately excludes the attribute set (one record per scope, targeted or
  not): a cached body may reflect the previously sent attributes until the
  next successful fetch; and
- is **never served after an unauthorized fetch outcome**: a `401`/`403`
  fails closed instead of serving the cached snapshot, so a revoked key
  cannot keep supplying configuration.
- No token logging.
- No full event payload logging.
- No anonymous stitching by default.
- No pre-auth publishing by default.
- No provider, model, GitHub, billing, or account-management write calls.
- No automatic actions.

Do not send raw customer/player payloads, raw provider payloads, tokens,
secrets, diffs, patches, code/file/archive content, prompts, completions, or
unsanitized stack/backtrace payloads.

Use HTTPS for non-local production-like URLs. Public production readiness is not
claimed by this source SDK wave.


## Non-objection recording

The host may call `client:record_non_objection(record, callback)` (or the same
singleton method) only after independently establishing an eligible untouched
opt-out default. This API does not make that decision, interpret the country
matrix, or turn the SDK advisory into authority. Explicit On/Off still use
`set_consent`; a prior denial or forced-minor denial refuses this path.

The closed `record` contains `advisory` (matrix commit/hash/date, row and
jurisdiction), `age_evidence_class`, `attestation`, and `notice_version`,
`notice_locale`, `policy_version`. The evidence is `"eligible_adult"` when the player
told an adult age, with all four attestations `true`, or `"not_asked"` when nobody
asked it, with `notice_provided`, `free_simple_objection_provided` and
`did_not_object` `true` and without `eligible`. The second form is for an
installation, not for a player signed in through a token provider
(`non_objection_ineligible`), and only for places whose rules allow a
[start without the age question](sdk-reference.md#start-without-the-age-question).
The service checks the place at every record, whatever the credential, and answers
`age_question_required` when the game must ask. Scope, canonical actor,
kind, time and retry key come from the client. It writes the separate
`advisory_non_objection` basis for analytics, with no categories or consent grant.
Local locale validation is structural; a server locale refusal is terminal.

With `publishable_key` and no `token_provider`, the current anonymous ID is the
actor (`kind = "anon"`), including after `identify()`. A configured token provider
keeps precedence and never falls back to the publishable key. Device recording
requires server enablement, a matching server-resolved `SOFT_OPT_OUT` country,
and the workspace owner’s active acceptance for this basis. The host cannot
choose its region by copying an advisory reference. A recording ACK releases
what this declaration left waiting; it does not promise server event
admission, which continues to check the basis and active acceptance.

```lua
-- These values come from the host's independent eligibility and notice flow.
local record = {
    advisory = host_reference,
    age_evidence_class = "eligible_adult",
    attestation = {
        notice_provided = true, free_simple_objection_provided = true,
        did_not_object = true, eligible = true,
    },
    notice_version = host_notice_version,
    notice_locale = host_notice_locale,
    policy_version = host_policy_version,
}
client:record_non_objection(record, function(ok, code)
    if ok then client:track("optional_activity") end
end)
```

The return value reports acceptance for recording. The bounded
callback reports `(true, nil, acknowledgement)` only after a valid server ACK
for the same current host decision, identity and scope. From the call on the SDK
takes ordinary events, including ad impression revenue, along with session
lifecycle and perf/network samples, and holds them back: nothing of them is sent
before the service has recorded the declaration. The earliest time such an event
carries is the second after the declaration. A pending reply keeps them
waiting; a refused or malformed one deletes them. Reporting revenue gives no
permission to target ads. Consent still reads `unknown` and the SDK counts no
grant. Experiment assignment/facts, remote-config identity/attributes and diagnostics
keep their own existing rules. No record is written implicitly by init, prepare,
rendering, tracking or a restored file.

A different declaration ends the old episode and deletes what it left waiting; the
same one made again goes on with it. So does `"eligible_adult"` after `"not_asked"`,
for a player who tells the age later: the service keeps both records, and the first
one goes out first while it has no answer. If the service refuses it, or an outbox
full of decisions has no room for it, what was taken until then is deleted and the
adult's episode begins anew. Identity, notice or scope changes fence old
work; a denial purges it immediately and forgets the recorded declaration. A later
strict, fallback or expired plan uses the host's existing bounded shutdown to
stop new activity and drain already-admitted work, without synthesizing a grant
or denial. Teardown clears the episode. A relaunch requires a fresh matching host
attestation, even when a pending receipt was restored.

**What is kept on the device:** with `spool_enabled`, events of a declaration are
saved like other offline events and within the same limits of number, size and
age. Each carries a mark, two digests: of the player and of the declaration, and
the sign `~` between them when nobody had asked the age. A
later launch sends them only after the same declaration for the same player is
recorded, after that player's `"eligible_adult"` when nobody had asked the age, or
after a grant of that player. A denial, another player, another
declaration or a refusal of the service deletes them. The receipt outbox is
separate: its bounded records retain their original payload, time and key across
retries. A no-storage shutdown explicitly retires undurable non-objection receipts
with `shutdown_undurable`; it preserves denial receipts and callback fences.
