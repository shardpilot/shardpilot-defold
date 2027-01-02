# Changelog

## Unreleased

## v0.32.0

- More Games can show a demo in the system web view with a native close control and retry. Copy the optional native package from the matching source tag. On iOS, also supply `pause_for_promotion_demo` and keep the SDK update running while gameplay is paused. The regular Lua dependency keeps its browser fallback.
- Google Play shelf cards can use the same install link in the store button and demo when the host records a separate Play attribution grant. Without that grant or a card code, the store action keeps the direct listing. Opening a demo alone does not count as a store click.

## v0.31.1

- The open More Games shelf stays visible for up to one minute while the five-minute refresh completes. An unchanged reply renews the shelf without another impression. Play still requires a fresh lineup.
- In the sample, tapping an eligible demo card or its primary **Play** button opens the demo. **Open** takes the player to the store.

## v0.31.0

- The More Games shelf can show **Play** alongside **View**. Play opens a demo in the system browser and leaves the shelf available on return. Playing a demo does not count as a store click. Promotions remain off by default.
- Custom cards can use `has_promotion_demo` and `open_promotion_demo`. A shelf renderer can update its Play button with `set_demo`. Play expires five minutes after the last confirmed lineup, even if the offline card is still visible.
- Both demo calls clear saved promotion counters and the previous counter grant when given a child context.
- The lineup reader accepts new fields at every level while continuing to check known values.

## v0.30.7

- A native crash reported after an update keeps the crashed app version and build when available. If the dump lacks a valid stamp, the SDK leaves the version unknown. Reserve Defold crash field 25 for this metadata. The optional identity snapshot stays off by default.
- On Android, a captured LuaJIT process ABI can help identify the engine library in a base APK. Upload the matching unstripped library with the app version.
- The getting-started guide and integration instructions explain how to choose keys, start a session, control crash reporting and find a failed connection.

## v0.30.6

- An explicit missing analytics grant can now be recorded in the optional
  native crash snapshot. It suppresses both IDs on current reports too.
- Linux crash reports omit the kernel version.
- Session starts can include normalized device details when permitted.

## v0.30.5

### New for your game

- Session starts now include `props.crash_reporting` when the SDK knows
  whether crash reports can arrive. Initialize the crash singleton before
  analytics sessions. Disabled reporting yields `off`, confirmed delivery
  yields `on`, and a permanent refusal yields `failed`. The first session
  can omit the field while the asynchronous check is pending. Results last
  up to seven days. See [reporting status](docs/crash.md#reporting-status).

### Before updating

Device non-objection recording requires server-side enablement.

## v0.30.4

Published by mistake without changes. The archive contains v0.30.3.
Use v0.30.5 for crash reporting status.

## v0.30.3

### Fixes

- A Windows crash before the first snapshot may include a probable symbol
  lookup ID and version when the dump and the next launch share an engine
  hash. The actual release fields remain empty.

## v0.30.2

### Fixes

- Events, session boundaries, consent receipts and crash reports keep
  milliseconds in their UTC timestamps. Events already queued by earlier
  versions keep their original timestamps and IDs when delivered.

## v0.30.1

### Fixes

- **The Google Play install report arrives.** The player's choice about attribution went out
  as plain JSON, and the service takes it only as
  `application/vnd.shardpilot.purpose-decision+json`. It refused the choice, so no version
  of this SDK has reported an installation yet. No change in your game is needed.
- **The Google Play install part builds with Defold 1.14.0 too.** `optional/play_install/`
  declared itself in the way that came with Defold 1.14.2, so every build of a game on an
  older engine failed, also for iOS and desktop. It now knows both. Copy the folder again
  when your game uses it.

## v0.30.0

### New for your game

- **The Android install report now names which known keys the install link had.**
  Previously, `label` or `google_click` alone could not distinguish a complete
  campaign link from an unrelated referrer string or show which Google click
  parameter arrived. With
  [Google Play install attribution](docs/configuration.md#google-play-install-attribution)
  and the player's permission, `play.referrer_keys` now lists known key names
  in canonical order (such as `gclid` and `utm_source`) and maps any unlisted
  key to `other` once, without ever sending a value.

### If you update and change nothing

- A game without Google Play install attribution sends the same requests as before. A
  report that an earlier version saved for a retry is sent as it was saved.

### Needs the new service

- `referrer_keys` needs a ShardPilot service that knows it. An older self-hosted copy
  answers 400 to such a report, and the SDK does not send it again: update the service first.

## v0.29.0

### New for your game

- **Start without the age question, where the service allows it.** `consent_policy.prepare`
  takes `age_ads_rules = 3`, and `decision.age_ads_rules.start_without_age_question` says
  whether a game for a general audience of 13 and older may start at once.
  `record_non_objection` takes a second declaration, `age_evidence_class = "not_asked"`.
  The error `age_question_required` means: ask the age now. When the player tells an adult
  age later, declare `"eligible_adult"`: waiting events, the open session, rounds and
  tutorials go on, also when the game was closed in between.
  [Start without the age question](docs/sdk-reference.md#start-without-the-age-question)
  has the code. `supports("start_without_age_question")` detects it.
- `decision.age_ads_rules.minimum_ad_measurement_age` is the age from which a game may
  measure its own advertising. It comes with `age_ads_rules = 3` too.

### If you update and change nothing

- The SDK sends the same requests as before. `age_ads_rules = true` still gets version 1
  of the rules, and declarations as `"eligible_adult"` keep their events as before.

### Needs the new service

- `age_ads_rules = 3` needs the ShardPilot service of 24 December 2026 or later. An older
  self-hosted copy answers `invalid_request`: the decision then has neither rules nor an
  advisory, and the game asks the age as if there were no answer.

## v0.28.0

### New for your game

- **Ready calls for what a game does.** `screen_view(name)` names the previous screen by
  itself, `feature_used(key)` sends `app.feature_used`, and `start_tutorial(id)` returns
  an object for the steps and the end of a tutorial.
- **Rounds and resources**, in the optional module `shardpilot.gameplay`.
  `start_progression` returns an object for one level, match or run. `finish` needs a
  result, `reopen` goes on with the same try, and time in the background does not count.
  `current_progression` gives the newest open one, and `restore_progression` goes on with
  one after a restart. `earn` and `spend` add equal calls up to one event a minute.
- **An accepted call is sent, and a refused one changed nothing.** Every call says why it
  refuses, and [What an answer means](docs/events.md#what-an-answer-means) lists every
  reason. What waits for room in the queue leaves before its session ends. A gameplay or
  tutorial call in the background, such as the reward of an ad, is saved at once. A pause,
  `persist` and `shutdown` save what is still open or waits, for the next launch.
- A tutorial or a round that begins before the answer about consent sends its start with
  `late = true` after a yes or a non-objection declaration, in the session that the game
  opens next. So `set_consent(true)` followed by `session_start()` gives one visit.
- One page for an AI coding tool that connects your game:
  `.claude/skills/connect-a-game/SKILL.md`.

### If you update and change nothing

- The calls you use send the same events as before: `track`, `session_start`,
  `session_end`, `track_level_start`, `track_level_complete`, `track_level_fail` and
  `track_ad_impression_revenue`. Events that v0.27.0 left on the device are sent.
- `app.screen_view` carries `previous_screen_name` from the second screen on.
- `screen_view` refuses an empty name, a `backend` source, and props that are not a table
  or have a key that begins with `sp_`. Before the answer about consent it returns
  `consent_pending`, where it returned `consent_unknown`.

## v0.27.0

- The first consent-policy request sent to the network in each launch now
  carries `"launch": "first"` automatically so studios can count game starts
  before consent; concurrent and later requests in the same launch omit the
  field and stay byte-for-byte unchanged. Needs the ShardPilot service of
  23 December 2026 or later; an older self-hosted copy answers 400 to the first
  request.

## v0.26.3

- A pause ends when it should, also after the device clock was set back. The SDK keeps
  the end of a pause as a clock time, so a clock that went back an hour made the pause an
  hour longer. While the game runs, the pauses of remote config, experiments, promotions
  and feedback now move with the clock, and so does the time a purchase reference or a
  feedback answer may take.
- A pause that was saved with events, crash reports, a consent answer or an install
  attribution ends at the next launch when the clock is more than a minute behind the
  moment the pause was saved. Before, a clock that was set back a month kept a consent
  answer from the service for a month.

## v0.26.2

- The first events of a player who did not object are accepted. The service takes an
  event only when its time is later than the declaration, and both travel in whole
  seconds. A session started right after `record_non_objection` had the declaration's
  own second and was refused, once for each new player. Such events now carry the
  second after it, also when the device clock was set back behind the declaration.
  Device non-objection recording requires server-side enablement.
- A player's new answer about analytics is dated after the previous one, also when the
  device clock was set back in between. The service and the next launch keep the later
  of two answers, so an older one could win: a new consent stayed without effect, and
  a refusal whose own record could not be written was forgotten at the next launch.

## v0.26.1

- An event whose answer never came stays deliverable for the full seven days. It is
  repeated under its ID, so it counts once. Before, the SDK deleted it 15 minutes
  after its first try, and at the next launch when the device clock was set back in
  between. A player whose network failed for a quarter of an hour lost those events.
- Sending no longer waits for the disk. A batch of saved events first had to save the
  time of its try, so a device whose storage was full stopped sending. Its events
  leave now.

- Crash reports can say when analytics consent is the reason the game
  left out the player. A missing ID by itself still gives no reason.
  Device non-objection recording requires server-side enablement.

- Start with a single consent-checked session in the [quickstart](README.md).
  The [full reference](docs/sdk-reference.md) retains the advanced integration details.

## v0.26.0

- Events of a player who did not object wait for the service instead of being
  refused. They are taken from the `record_non_objection` call on, saved on the
  device with `spool_enabled`, and sent in order with their own times once the
  service has recorded the declaration. A terminal refusal, a denial, another
  player or a different declaration deletes them. Before, every event ahead of
  the acknowledgement was refused, so a launch on a slow network could stay
  unheard. Device non-objection recording requires server-side enablement.
- Waiting events survive the end of the game. The next launch keeps them until
  the host declares the same for the same player, or that player grants consent.
  Where the service recorded the same declaration in an earlier launch, events
  leave at once. `persist()` no longer answers `non_objection_memory_only`.
- After a timeout or another retryable answer `record_non_objection` goes on by
  itself. The callback still runs once.
- `http_timeout_seconds` is 15 by default instead of 2, and so is the deadline of
  `consent_policy.prepare`, whose `deadline_seconds` accepts 1 to 15.
- The device clock no longer judges a time that comes from the service: the end
  of a consent policy or a token, a `Retry-After` date, the window of a promotion.
  A device clock some minutes ahead made every fresh policy look expired, and its
  player stayed unheard at every launch.
- A device clock that is set back no longer delays sending or expires events that
  were never sent.
- Consent policy requests of one context no longer end each other: each caller
  gets its own answer. The reasons `superseded` and `clock_regressed` are gone.

- Crash reports can say when analytics consent is the reason the game
  left out the player. A missing ID by itself still gives no reason.
  Device non-objection recording requires server-side enablement.

- Start with a single consent-checked session in the [quickstart](README.md).
  The [full reference](docs/sdk-reference.md) retains the advanced integration details.
- Debug builds report a missing analytics choice, first confirmed delivery
  and first refusal once per run. Release builds omit these messages.

## v0.25.0

- Send the first admitted client event of each session on the next eligible
  update. Later events follow the normal batch interval.
- Attempt pending events immediately after the pause snapshot. Report
  `app.backgrounded` once in an admitted session with its active seconds.
  Preserve the original IDs on replay and respect retry deadlines.
  Device non-objection recording requires server-side enablement.
- Apply the player's choice in the independent-client example.

- Keep a shelf dismissal behind its pending impression when the session
  ends and the queue drains before the shelf closes.

- Add [Google Play install attribution](docs/configuration.md#google-play-install-attribution)
  through an optional Android bridge. It defaults to off and requires a
  separate permission and server enablement. Device non-objection recording
  also requires server-side enablement.

## v0.24.0 — 2026-12-18

- Report ad impression revenue after an analytics grant or a current, acknowledged
  non-objection. A refusal or replacement discards queued impressions from the
  old recording. Device non-objection recording requires server-side enablement.

- Submit [categorical feedback](docs/configuration.md#player-feedback)
  to a host callback after explicit consent. Retries
  reuse the operation ID while the client stays open.

- Count the optional consent policy age-band fields in Unicode code points and reject blank values before sending a request.

- Recover a malformed Promotions media index using bounded storage slots and keep incomplete files unreadable.
- Use a private random stream for Promotions selection so it does not affect game draws.
- Keep shown and closed reports retryable when the queue fills. Repeating the report on its original handle does not double-count the impression. Keep event timestamps in session order.
- Keep rendered shelf cards visible during delivery congestion and retry up to 40 deferred shelf reports in memory.

## v0.23.0 — 2026-12-13

- Request an optional purchase reference for App Store or Google Play checkout with a consented anonymous installation.

- A server that temporarily requires verified credentials for anonymous consent grants can now accept the original pending receipt on a later SDK start. Retries respect backoff and yield to a newer denial.

## v0.22.2 — 2026-12-07

- Retain analytics batches after HTTP `421` or a `404` without a typed ingest error. Retries keep the original event IDs and delivery age limits. An application `404` still settles the batch as a refusal.
- `consent_policy.prepare` accepts `ingest_url` when the deployment serves the policy lookup on that origin. Native lookups on the app origin ask the peer to close the connection before analytics starts.

## v0.22.1 — 2026-12-05

- Native Windows dumps recognize the bundled executable, use module basenames, and can capture the build’s exact PDB identity for symbol lookup after restart. The Windows placeholder is reported as a generic native crash.

## v0.22.0 — 2026-12-04

- Promotions gives native Defold games a More Games shelf and a data API for
  drawing their own cards. Turn on `promotions_enabled` with a
  Promotions-enabled app endpoint. The SDK revalidates the lineup and
  prepares verified local assets before display.
- Device counters require a separate publisher-collected grant. Shown,
  clicked, and closed events require explicit analytics consent and use the
  existing event spool.
- Device non-objection recording requires server-side enablement.

## v0.21.0 — 2026-11-23

- `consent_policy.prepare` takes `age_ads_rules = true` (off by default) to ask
  for the version 1 age and ads rules, and returns them as
  `decision.age_ads_rules`, including `personalised_ads_mode`. Such a request
  sends no age band. A malformed or unknown-version rules part makes the reply
  `invalid_response`. Without the option the request and the decision are
  unchanged.
- The version 1 rules carry the required member `teen_ads`, returned as
  `decision.age_ads_rules.teen_ads`. It is `nil` outside the European Economic
  Area. Inside it, it is the teen rule `digital_consent_age` (13 to 16) with
  `below_digital_consent_mode = "no_consent_only"`, and only a rules part that
  requires the consent window in the `consent_window` mode carries it. A
  missing `teen_ads`, or a teen rule with another age, mode or key, makes the
  reply `invalid_response`.
- Device non-objection recording requires server-side enablement.

## v0.20.1 — 2026-11-14

- A `429` crash response with error code `crash_monthly_quota_fatal_reserve`
  now holds only non-fatal reports for its `Retry-After`: the resend pass
  skips them and still sends fatal reports, and they are sent after the
  window. Any other `429` keeps pacing every crash report as before.
- Device non-objection recording requires server-side enablement.

## v0.20.0 — 2026-11-14

- Non-fatal crash reports are capped per crash client by
  `crash_session_max_reports` (default 100, an integer of at least 1). The
  cap counts after sampling, never applies to fatal reports, and refused
  reports are counted as `session_capped` in `snapshot()`.
- `crash_sample_every` now defaults to `1`, so every admitted non-fatal report
  is sent with `non_fatal_sample_one_in = 1`. The previous default was `10`;
  set `crash_sample_every = 10` to keep it.
- Device non-objection recording requires server-side enablement.

## v0.19.0 — 2026-11-09

- Foreground sessions end after 1800 seconds of inactivity by default. Set
  `foreground_idle_timeout_seconds` to change the deadline.
- Resuming after an idle boundary defers the next start until a meaningful
  event. Runtime summaries, sampling and retries never renew or reopen it.
- Call `mark_activity()` for input without an event. Pass
  `{ session_activity = false }` to `track()` for passive telemetry.
- Device non-objection recording requires server-side enablement.

## v0.18.2 — 2026-11-08

### Tests

- Replay the public wire-conformance corpus through the SDK response handlers.
  Verify the pinned fixture bytes and report request coverage for every case.
- Align consent-policy fixture notices with the published text after removal of
  the legacy prefix.
- Use private temporary Git configuration files with scoped cleanup in test
  fixtures.

### CI

- Give each Bob dependency build its own temporary server and bound loopback port.

### Server requirements

- Device non-objection recording requires server enablement, a server-resolved
  `SOFT_OPT_OUT` country, and the workspace owner's active acceptance. Consent
  stays unknown after recording.

## v0.18.1 — 2026-11-04

- Native crash context revocation fails closed: a granted snapshot carries a link
  token recorded durably before its identifiers are written and removed before every
  clear, and the next launch attaches identifiers only for a recorded link. If both
  the durable store and the engine fail during revocation, the previous identifiers
  can still be reported.
- On a host without a save-file backend, native reports carry no identifiers.
- `set_native_context` returns `false, "native_snapshot_persist_failed"` when the
  save-file write of the link token fails: the snapshot keeps version and build but
  no identifiers, and a later granted `set_native_context` call tries again. Without
  a usable save-file path (no save-file API, or none resolves) the call succeeds,
  and native reports carry no identifiers.
- Device non-objection still requires server enablement, a server-resolved
  `SOFT_OPT_OUT` country and the workspace owner's active acceptance; it is not a grant.

## v0.18.0 — 2026-11-03

- Add default-off native crash context snapshots with captured build/version and
  explicitly granted pseudonymous identifiers. Hosts maintain lifecycle updates;
  replay checks app/scope and never substitutes current identity or build.
- Device non-objection still requires server enablement, a server-resolved
  `SOFT_OPT_OUT` country and the workspace owner's active acceptance; it is not a grant.

## v0.17.1 — 2026-10-27

- Isolate durable records by scope and kind in bounded filenames, including on Android.
- Device non-objection still requires server enablement, a server-resolved `SOFT_OPT_OUT` country, and the workspace owner's active acceptance.

## v0.17.0 — 2026-10-24

- A rejected publishable key settles non-objection recording immediately on 401;
  token-provider clients keep their refresh-and-retry path.

- Record non-objection with the configured publishable key when no token provider
  is configured. The actor remains anonymous after `identify()`; token providers
  keep precedence without fallback. Identity changes fence pending and admitted
  episodes. Consent stays unknown, denial still blocks, and basis events remain
  memory-only.
- Device recording requires server enablement, a matching server-resolved
  `SOFT_OPT_OUT` country, and the workspace owner’s active acceptance. A recording
  acknowledgement does not promise event admission.

## v0.16.0 — 2026-10-23

- The non-objection recording basis is accepted only by servers that enable it.
  Closed host snapshots and trusted recording preserve current actor, notice
  and denial checks; a recorded basis never becomes an explicit consent grant.

- Add trusted non-objection recording on instances and the singleton. A valid ACK
  opens future ordinary analytics in the current process while consent stays
  unknown; experiments, ad revenue and durable event spooling still need a grant.
- Basis events remain memory-only after a later grant, including retained and
  re-queued work during persist, retry and shutdown. Only new grant-created
  events become spoolable. Basis work can be lost on crash or kill. A new host
  call and ACK are required after relaunch; shutdown drains admitted work within
  its bound, and a denial purges it.

## v0.15.0 — 2026-10-22

- Consent preparation exposes a validated advisory reference to the host while its
  strict defaults and unsigned-plan refusal remain unchanged. The SDK does not
  apply or cache the estimate.

- A bounded shutdown whose own spool write outlasts its deadline answers `false, "pending"` with the remnant on disk, instead of `false, "shutdown"`.

- Removed unwrapped remote-config body acceptance for replies and cached records; malformed refreshes preserve the last valid wrapped snapshot.

- Removed stored-receipt kind backfill and missing anonymous-snapshot acceptance; incomplete metadata keeps the trail unaccounted.

- Removed over-capacity stored-receipt rewrites during removal and retry; fresh append bounds and eviction reporting remain.

- Assignment replies and cached entries require complete serving pins; revision zero and a false kill gate remain valid.
- Removed subject backfill for cached assignments and scope-less numeric clear-marker handling; incomplete caches are dropped and unreadable markers fail closed.

- Removed identifier upgrade fixtures and notes; current admission and receipt-write bounds remain shared.

- Pending crash replay requires encoded bodies and their original token, timestamp and fatal marker.
- Removed replay conversion from root `source` to `component`; retries preserve the exact encoded report body.

- Removed replay-time platform conversion; stored envelopes retain the platform chosen when they were built.

- Removed spool event-name conversions and the obsolete wire-name stamp. Replay preserves stored event names.

- A later `adult` declaration fences the experiment's older fetches: an older
  non-adult fetch's `age_ineligible` refusal that lands after the adult call
  withdraws nothing and keeps the cached assignment serving, and the adult
  fetch's answer decides. The adult fetch's own `age_ineligible` refusal still
  withdraws what the player owes.

- Failed removal of a withdrawn restored spool's Retry-After deadline retries
  at flush, persist and shutdown, even when every remaining event is already
  spooled. A recovered store no longer carries that stale delay into relaunch.

- Failed clears of spent experiment withdrawal debt retry on dispatch, persist
  and shutdown, including denied or spool-disabled clients. New withdrawals
  retain their debt until their own spool rewrite succeeds.

- Platform and experiment-transport detection request non-secure system info,
  avoiding the unused protected identifier read while preserving platform mapping.

- Size-cap evictions retain keys in memory even when durable history cannot fit.
  Unchanged live history is not rewritten every update. Apply mismatches skip
  refetches when the occurrence's version, variant or assignment key was superseded before dispatch.

- Bounded flushes exclude summaries created by host hooks during dispatch.
  Unconfirmed-age diagnostics run after withdrawal, so reentrant fetches and
  shutdown cannot be followed by stale withdrawal writes. Closing clients keep
  experiment housekeeping active while stopping assignment revalidation, including
  mismatch corrections and grammar retries; grammar recovery keeps the subject intact.

- Experiment grammar retries retain their original host-call order across later
  age declarations. Pending declarations preserve exempt synthetic assignments
  against older age-gated assignments or per-key refusals. Plane-wide authorization
  refusals and withdrawals remain effective after a newer answer settles for one
  experiment.

- A second live analytics client for the same workspace/app returns
  `storage_scope_in_use` before storage access. Ownership lasts through shutdown
  and releases after teardown, failed construction or collection of an unreachable
  client. Different apps can run side by side.

- Client teardown cancels remote-config fetches still in flight: late responses
  cannot change the cache or getters and their callbacks do not run. Replace a
  client after its shutdown callback without waiting separately for those fetches.

- A bounded `flush()` stops starting event batches when its deadline is reached,
  including on synchronous HTTP bridges. Unsent events remain available for a
  later dispatch.

## v0.14.0 — 2026-10-15

Prepare the next alpha source release; publication follows owner tagging.

- Remote Config uses the two-key route and sends the anonymous ID only in
  `X-ShardPilot-Anonymous-Id` under granted consent. Anonymous-ID setters and
  nonempty configured overrides reject unsafe header bytes; fetches validate
  the selected header identity before dispatch.

- Consent requests use literal `workspace_key`, `app_key` and `environment_key`
  scope fields while retaining private records, actor values and decision identity.

- Standalone crash configuration takes `app_key`; the earlier `app_id` setting
  is refused, including mixed spellings. New crash requests use `app.key` and
  preserve the configured scope, native identities and private storage names.

## v0.13.0 — 2026-10-14

Prepare the next alpha source release; publication follows owner tagging.

- Analytics configuration uses `workspace_key`, `app_key` and `environment_key`;
  the three earlier configuration names are refused. Ordinary event envelopes
  use the canonical scope names at the selected event version. This release
  requires the updated ingest consumer. Private storage scope values and
  other transport formats keep their existing contracts.
- `track(name, props, context, options)` takes an optional options table whose
  one key, `schema_version`, selects the event's contract version: an integer
  from 1 through 65535, sent as the event's `schema_version`; 1 when absent.
  Any other value or key answers `false, "schema_version_invalid"` before the
  event is queued. The selection stays with the event through retries and the
  offline spool. Typed producers keep version 1 and sealed experiment facts
  keep version 2. `shardpilot.supports("event_schema_version")` is `true`.
- A `408` answer is retried like a `429` on analytics batches, consent
  receipts and crash reports. Before, it was terminal: the batch, receipt or
  report was dropped.
- `Retry-After` is read the same way on every plane: delta-seconds or an HTTP
  date (all three spellings), a floor for the next attempt, capped at 24
  hours. Analytics batches, consent receipts and experiment assignment and
  apply requests used to ignore an HTTP date.
- Remote config honours `Retry-After`. A `429` or `5xx` carrying it opens a
  window for that identity's scope, and a fetch inside it stays off the
  network: it serves the cached snapshot with the same error, or fails
  without a cache, and `fetch_remote_config` returns `false` with that code.
  Before, remote config ignored the header and every fetch reached the
  server.
- A terminal answer now fails closed for the rest of the session. On remote
  config, a `401`, `403`, `3xx` or other `4xx` clears the getter snapshot,
  so the getters serve your defaults, and no later fetch serves the cache
  until a `200` or a `304` reopens the scope. The durable record is kept for
  the next session. A `404` with the exact code `remote_config_not_published`
  clears the record as well. On experiment assignment, a `3xx` or other
  `4xx` closes that experiment: the getters return `nil`, applications,
  exposures and outcomes answer `no_assignment`, a transient failure serves
  nothing, and the revalidation cadence stops asking for it until an
  explicit fetch for it is answered or the next session. Before, remote
  config getters kept the last values and assignment kept serving and
  probing the cached variant.

- Retry failed remote-config cache removals at every later fetch and diagnose
  `cache_clear_failed` once per pending clear. Read the current durable record
  before removal; preserve fresher or foreign records and a same-stamp different
  body. Apply the same rule to failed-overwrite cleanup, retaining a body just
  confirmed by `304`. A newer response from a diagnostics hook keeps its snapshot.
  Pending removal is instance-local; storage failure through process exit can
  still leave the old record available to the next session.

- A sealed experiment fact may carry members, in the fact or its props, and an
  `attestation` value this release does not know. They are forwarded unchanged
  inside the signed bytes instead of deferring the occurrence on every retry.
  A `server_attested` fact, a fact that carries the raw subject, and a fact
  with a top-level member the SDK owns on the analytics envelope are still
  refused.

- Clarify that shutdown deadlines advance while the host calls `update()`,
  and use a custom event in the per-event schema-version example.

## v0.12.0 — 2026-10-12

### Migration from `v0.11.2`

Names and calls change hard, with no aliases. Update host code as follows:

| `v0.11.2` | `v0.12.0` |
|---|---|
| `flush()` returning `true`/`false` | `flush(timeout_seconds, callback)`; read the answer in the callback ([Flush](docs/configuration.md#flush)) |
| `shutdown(reason)` | `shutdown(timeout_seconds, callback)`; no reason, the session ends with `app_final` ([Shutdown](docs/configuration.md#shutdown)) |
| retry `shutdown()` until it returns `true` | wait for the shutdown callback; the client ends by the deadline while `update()` keeps running |
| configuration and crash setting names | the "Removed name → Replacement" table below |
| `experiments_requires_remote_config_url` | `experiments_requires_app_url` |
| `remote_config_attributes_requires_remote_config_url` | `remote_config_attributes_requires_app_url` |
| `remote_config_api_key_required` | `remote_config_publishable_key_required` |
| `crash_api_key_required` | `crash_key_required` |
| `invalid_sample_every` | `invalid_crash_sample_every` |
| `invalid_capture_previous_on_boot` | `invalid_previous_crash_capture_enabled` |
| `invalid_publish_timeout_seconds` | `invalid_http_timeout_seconds`, crash `invalid_crash_http_timeout_seconds` |
| `invalid_token_refresh_lead_ms` | `invalid_token_refresh_lead_seconds` |

- `shutdown(timeout_seconds, callback)` replaces `shutdown(reason)`. It ends an
  open session with `app_final` (a pause past its deadline ends with
  `idle_timeout` at that deadline), writes what the client holds to the
  durable spool at once, delivers it like `flush()` within the timeout
  (default 10 s), and tears the client down when that settles or at the
  deadline. The callback answers once on the main loop: `true`, or `false`
  with `pending` (the remnant is in the spool), `spool_persist_failed`
  (storage could not keep everything; a `shutdown` diagnostic names it), the
  server's terminal refusal, `shutdown` or `invalid_timeout_seconds`. A
  second call on the same client gets the first answer. From the call on,
  events, `session_start`, exposures, outcomes, variant applications and
  experiment fetches answer `shutdown`. The close advances from `update()`, so
  the client is torn down by its deadline only while the host keeps calling
  `update()`. A denial whose identity and marker writes both failed deletes
  the stored identity before teardown, so the next launch starts with
  consent unknown. The module releases its default client once the close
  ends.

- `flush(timeout_seconds, callback)` replaces the Boolean `flush()`. It delivers
  what the client holds at the call, batch after batch from `update()`, until
  all of it is settled or the timeout (default 10 s) passes, and answers once
  on the main loop: `true`, or `false` with `pending`, `spool_persist_failed`,
  `consent_receipt_pending`, `shutdown`, `not_initialized`, the server's
  terminal refusal, or `invalid_timeout_seconds`. Events the SDK removes itself
  count as settled. The return value says only whether the call was taken. See
  [Flush](docs/configuration.md#flush).

- Every request to a ShardPilot service carries
  `X-ShardPilot-SDK: defold/<version>`, the version being the release constant
  in `shardpilot/version.lua`. HTML5 builds need the server's CORS to allow the
  header before they upgrade.

- Crash reports and the consent-policy request send one of the twelve
  platform values (`windows`, `macos`, `linux`, `android`, `ios`, `tvos`,
  `web`, `ps4`, `ps5`, `xbox`, `switch`, `other`), folded through the same
  table as analytics. `crash.init` no longer fails with `platform_required`:
  an unrecognized system is `other`, and a configured value that cannot be
  mapped (including one carrying personal data) is sent as `other` and
  reported once as `platform_unmapped`, so the raw string never travels.
  Per-report and module platforms are folded too. The consent-policy request
  accepts all twelve values; a missing or non-string platform is still refused
  locally.

- Successful analytics shutdown discards pending token-provider completions,
  including synchronous provider failures after closure, without changing the
  closed client's diagnostics or scheduling work. Refused shutdowns stay live.
- Storage uses one reversible byte-encoded workspace/app namespace for identity,
  consent, analytics and crash records. Punctuation and case no longer collapse
  different scopes. Earlier storage namespaces are not imported.

- Analytics and crash instances expose only documented operations. Implementation
  state and class tables stay private; `flush()` has no private options.

- Host configuration uses explicit credential, origin and duration names with
  no aliases. Unknown old keys are refused before callbacks or storage work.
  `remote_config_enabled` defaults to `false`: an application origin alone no
  longer enables fetches. Experiments retain their independent switch.

  | Removed name | Replacement |
  |---|---|
  | `api_key` | `publishable_key` |
  | `remote_config_url` | `app_url` plus `remote_config_enabled` for remote config |
  | consent-policy `endpoint` | `app_url` |
  | `publish_timeout_seconds` | `http_timeout_seconds` |
  | `token_refresh_lead_ms` | `token_refresh_lead_seconds` (divide the number by 1000; default 60) |
  | `crash_ingest_url` | `crash_url` |
  | `crash_api_key` | `crash_key` |
  | `crash_source` | `crash_component` (no fallback alias) |
  | crash `publish_timeout_seconds` | `crash_http_timeout_seconds` |
  | `sample_every` | `crash_sample_every` |
  | `script_error_capture_enabled` | `crash_hooks_enabled` |
  | `capture_previous_on_boot` | `previous_crash_capture_enabled` |

  `crash_sample_every = 0` disables non-fatal reports, including custom sampling;
  fatal reports still bypass sampling.

  Validation errors use the new names, including `invalid_publishable_key`,
  `remote_config_publishable_key_required`, `experiments_requires_app_url`,
  `remote_config_attributes_requires_app_url`, `invalid_http_timeout_seconds`,
  `invalid_token_refresh_lead_seconds`, `crash_key_required`,
  `invalid_crash_component`, `invalid_crash_sample_every`,
  `invalid_crash_http_timeout_seconds`, `invalid_crash_hooks_enabled`, and
  `invalid_previous_crash_capture_enabled`. Defaults otherwise remain unchanged.

- Removed schema-set revision declaration from engine requests. There is no
  `schema_revision` configuration key or exported default revision module;
  the `schema_revision_declaration` capability now answers `false`.
  Per-event `schema_version` is unchanged. Remove the setting from host
  configuration; `false`, empty strings and overrides are all unknown keys.

- Bound analytics replay to seven days from local intake and fifteen minutes
  from the first potentially delivered HTTP attempt. Persist local clocks
  outside envelopes, retain original payloads, and diagnose expired members as
  `spool_expired` with their original IDs. Legacy or invalid clock metadata is
  dropped conservatively; retry cannot renew either budget. Responses already
  on the wire retain their actual accounting after consent changes, while
  failed old attempts cannot retry under a later grant. Preflight expiry counts
  as a successful local drain for `flush()` and `shutdown()`.
  Failed startup cleanup remains pending until a later rewrite succeeds,
  including when expiry removes every restored event.

- New deterministic exposure IDs use RFC 9562 UUIDv5 with a fixed SDK namespace
  and SHA-1 of the canonical exposure tuple, computed in pure Lua.
  The same exposure tuple keeps the same ID, explicit re-arms remain distinct,
  and queued or spooled retries preserve their original IDs.

- Public `track()` refuses reserved event names with `reserved_event_name` and
  empty or ASCII-whitespace-only names with `event_name_required`. Each name
  refusal counts one drop, records the diagnostic, and sends nothing. Matching
  trims ASCII whitespace, removes one leading `app.`, and is case-sensitive;
  the wire keeps the same trim without folding Unicode whitespace. Migrate
  direct session, ad-revenue and experiment event calls to their typed methods;
  ordinary custom events remain available. See [reserved names](docs/events.md#reserved-names).

- Remote-config fetches omit the anonymous ID and targeting attributes under
  unknown, denied and forced-minor consent. Granted requests keep per-client
  bucketing; host user IDs are never sent. Identifier-free cache values and
  validators use a separate scope, including on restart, and responses keep
  the scope selected at dispatch when consent changes before arrival.

- Replacing an open analytics session now queues its end with reason
  `session_start` before the new start, atomically with respect to queue
  capacity. A refused replacement preserves the old session and sequence.
  Its summaries keep their original session; an expired pause still ends
  with `idle_timeout`. The shared boundary timestamp never precedes the old
  session's last event, even after a wall-clock rollback. Replacement needs
  two free queue slots.

- `set_consent(decision, notice)` accepts optional notice-version, locale and
  policy-version identifiers per decision. Valid values are snapshotted through
  durable receipt retry/reload. Malformed metadata on denial is omitted with
  warning `consent_notice_invalid`; on grant it refuses without changing state.
  The minimal policy example forwards the identifiers from the presented notice,
  never its text. Existing forced-minor no-op and durability warnings remain.

- Analytics and crash constructors now reject unsupported configuration keys
  with `unknown_config_key` instead of silently ignoring them. This includes
  misspellings and options belonging to the other client. Remove unsupported
  keys before upgrading. Both constructors snapshot raw table entries before
  validation and host hooks; inherited fields count as absent, and later caller
  mutations cannot change the captured values.
  Analytics `transport` is an optional string label for network summaries;
  non-string values now return `invalid_transport` before storage or wire work.

- `set_consent` now reports applied decisions with `true, nil, warning` when
  identity persistence, spool purge or receipt persistence remains owed.
  Refused decisions retain `false, code`. Read the third return value for
  `consent_persist_failed`, `spool_purge_failed` and
  `consent_outbox_persist_failed` warnings instead of treating them as refusal.
  A forced-minor grant returns `false, "consent_forced_minor"` even after purge
  recovery. Ordinary denial still succeeds, keeps
  `denied_forced_minor`, and creates no new receipt. The persisted state retains
  the restriction across restart without a separate exclusion flag. A successful
  anonymous-ID replacement clears the prior actor's exclusion and starts the
  replacement at `unknown`; same-ID and refused replacements retain it.

- Crash reports emit the root `component` key. `crash_component` is the only
  configuration option for it; there is no deprecated fallback alias.
  Durable replay renames old root `source` keys without changing value bytes,
  nested fields or crash IDs. Older prepared-table records are encoded once and
  receive the same rename. Both-key records remain queued without dispatch.

- Added `get_consent_state()` on the module and client to read the current
  in-memory consent decision without sending or persisting it. The module returns
  `unknown` before initialization and after successful shutdown.

- The module's `init(config)` refuses another initialization while its default
  client is live or being constructed, returning `false, "already_initialized"`.
  Call `shutdown()` successfully before initializing a replacement. The module's
  `get_anonymous_id()` returns `nil` when no default client is installed.

- Analytics preserves all twelve canonical platform values and uses `other`
  when configuration or detection cannot supply one. Existing aliases and
  diagnostics remain; present stored platform fields use the same fallback.

- `consent_policy`: the resolver's optional **advisory part** can now be
  requested and is delivered as `decision.advisory`. It is a non-binding
  estimate for the connection's jurisdiction, served only to a request that
  asks for it, for a workspace that accepted the advisory terms.
  - Ask for it with `advisory = true` in the context. Absent or `false`
    sends the request earlier releases sent, and any other value is refused
    locally (`invalid_request`, no request made). A request that asked never
    shares a cache entry with one that did not.
  - The advisory is validated like the rest of the plan:
    - `jurisdiction` and `row_id` are a two-letter code or `OTHER`;
    - `estimate` is `SOFT_OPT_OUT`, `STRICT_OPT_IN` or `nil`, and always
      `nil` for `OTHER`;
    - `row_status` is `COUNSEL_PENDING` and `row_basis` is `ai_draft`;
    - `advisory_basis` is non-empty, at most 2048 bytes and free of control
      characters;
    - `matrix` carries a 40-character commit, a 64-character SHA-256 and a
      calendar date;
    - `resolved_by` is `server_country` or `unknown`, and `unknown` means
      `OTHER`.
  - Every member is required once the advisory is present, and only the
    estimate may be null. A malformed advisory, or one the request did not ask
    for, makes the plan unreadable (`invalid_response`).
  - It **never changes the decision**: the regime, `analytics_choice_default`,
    `explicit_grant_required` and every flag are the plan's alone. A fallback
    carries no advisory, and a refusal never exposes one.

## v0.11.2 — 2026-10-02

- The README and `docs/configuration.md` now state that the SDK supports one
  live client per app in a process, and how to replace one. Two live clients
  of one app work from separate in-memory copies of the app's records, so an
  `age_ineligible` refusal received by one does not reach the other. Docs
  only; no behaviour change.
  ([#126](https://github.com/shardpilot/shardpilot-defold/issues/126),
  [#145](https://github.com/shardpilot/shardpilot-defold/issues/145))
- An `age_ineligible` withdrawal, or the withdrawal of an unanswered non-adult
  age declaration, now survives a storage failure followed by an exit. When
  the offline spool cannot be rewritten to remove the withdrawn facts, the SDK
  records them, by event id and timestamp, in a separate
  `experiments-withdrawn` save file; the next launch drops them from the
  restored spool before anything is sent, with experiments enabled or not, and
  any spool write that lands clears the file. Before, the next launch sent
  them. A launch with no such file behaves as before. A launch that cannot
  read the file drops every restored experiment fact rather than send the
  withdrawn ones, and keeps the file for a launch that can; a spool purge that
  lands (a consent denial, or a launch without a persisted grant or with the
  spool disabled) clears the file with the spool, so the event ids and
  timestamps it names do not outlive the facts. Two more cases of the same
  kind: a kill switch that drops an assignment whose own write had failed
  now keeps its fact-key history write owed until it lands (and `persist()`
  reports `experiments_pending` meanwhile), instead of losing the key when that
  write fails; and an unanswered non-adult declaration whose fetch was answered
  with a 401 or 403 now withdraws the queued facts under the key the cached
  assignment carried when the declaration was made, which the latch had
  cleared from memory.
  ([#127](https://github.com/shardpilot/shardpilot-defold/issues/127))

- An `age_ineligible` experiment refusal now withdraws what the refused player
  still owes for that experiment: an exposure not yet emitted, and the
  experiment's exposure and outcome facts that are queued, held for a retry,
  or in the offline spool, including copies written by `persist()`. None of
  them is sent or replays after a restart; before, they were delivered, and the
  refusal itself wrote the owed exposure to the spool. A batch already being
  sent is not recalled, but is not retried or persisted either. Other
  experiments' facts are unaffected, and `kill_switch`, `targeting_unmatched`
  and the traffic-gate miss keep delivering owed facts as before. Queued and
  spooled facts are matched by the player's subject fact key; when neither the
  response nor the player's cached assignment or owed exposure carries one,
  they are left as they are.
  ([#121](https://github.com/shardpilot/shardpilot-defold/issues/121))
- The `age_ineligible` withdrawal now also reaches the player's facts built
  under an earlier subject fact key of the same experiment. The server issues
  a new key with every published version, and a kill switch removes the cached
  assignment, so a refusal after a republish, or after a kill switch whose
  owed exposure was captured and then emitted, used to miss those queued,
  retained and spooled facts and deliver them. The SDK now keeps those keys
  per experiment in a `fact_key_history` section of the experiment cache
  record, in the same write that replaces or deletes the entry, and drops
  each key once no queued, in-flight, spooled or owed fact carries it. The
  history survives a restart. A record written by an earlier release loads
  with an empty history; an earlier release reading a newer record ignores
  the section and drops it when it rewrites the record. `kill_switch` still
  keeps and delivers owed facts.
  ([shardpilot/shardpilot-go#138](https://github.com/shardpilot/shardpilot-go/issues/138))
- A non-adult age declaration now takes effect when it is made, not only when
  the server answers it. From the moment a fetch declares `age_band` or
  `custom_attribute_age_band` as anything other than exactly `adult` for an
  experiment, and until that fetch ends, `experiment_variant` and
  `experiment_payload` return `nil` for it, `track_exposure` and
  `track_outcome` return `no_assignment`, revalidation does not re-send the
  earlier declaration, and an exposure still owed in memory for it is not
  emitted. An answer from the server applies as before: `age_ineligible`
  withdraws what the player owes, `kill_switch` keeps it. If the fetch ends
  without one (a transient failure such as a `503` or a timeout, a
  `401`/`403`, a consent refusal, a superseded response, or a `shutdown()`
  while it is in flight), the experiment is withdrawn as for
  `age_ineligible`: the cached assignment leaves memory and disk, and the
  player's owed exposure and undelivered facts for it are withdrawn. A
  response to an earlier fetch of that experiment that arrives afterwards
  installs nothing. Before, the cached adult assignment kept serving and
  recording, and revalidation kept declaring `adult`. A later `adult`
  declaration is decided by its own fetch, and a re-admitted player is
  exposed again under a new event id. A synthetic-subject assignment, which
  has no age gate, keeps serving (while the declaration is pending it records
  no outcome under a server fact key): an unanswered declaration keeps it and
  withdraws only the client-id applications still owed from before it.
  ([#125](https://github.com/shardpilot/shardpilot-defold/issues/125))
- An `age_ineligible` refusal, or the real-subjects sentinel, that removes
  every event of the spool a launch restored now also clears the Retry-After
  deadline restored with them. Before, the deadline stayed in memory and in
  the spool file, so an unrelated event tracked afterwards was not sent even
  by an explicit `flush()` until it expired, up to the Retry-After cap. The
  spool file drops the deadline at once too, even when newer events had
  already pushed the restored ones out of a full spool, so the next launch
  does not restore it and hold those events. A deadline still has its effect
  while restored events remain, or while a failed batch is held for retry.
  ([#123](https://github.com/shardpilot/shardpilot-defold/issues/123))
- The exposure slots an `age_ineligible` withdrawal retires (so that a
  re-admitted player is exposed under a new event id) are now forgotten once
  their session has ended or been renewed and no exposure still owed from that
  session remains. Before, each session with such a withdrawal left a small
  entry in memory for the life of the process.
  ([#124](https://github.com/shardpilot/shardpilot-defold/issues/124))

## v0.11.1 — 2026-09-29 — undeclared cached experiment assignments are not restored

- A client-id experiment assignment cached without an age declaration, such as
  one v0.10.x persisted, is no longer restored after a restart. It serves
  nothing and arms no exposure until the next fetch, which carries the current
  declaration, decides it. Before, it was served until its first revalidation,
  about 300 s later, which the platform refuses with `age_ineligible`.
  Assignments cached with a declaration, and synthetic-subject assignments,
  restore as before. ([#118](https://github.com/shardpilot/shardpilot-defold/issues/118))

## v0.11.0 — 2026-09-29 — age admission and session lifecycle

- **Upgrade behavior:** this is a pre-1.0 minor bump. An authoritative
  `age_ineligible` response now clears a cached variant that v0.10.3 kept
  serving as stale. Undeclared and non-adult players stay ineligible; games
  must declare an eligible age band to receive an assignment. The new API
  and session lifecycle changes below require integration review.
- Treat `age_ineligible` as an authoritative experiment refusal, preserving
  its reason and withdrawing memory/durable assignments without transient
  retries. Unknown future reasons remain malformed.
- Add `fetch_experiment_assignment_with_age_band` with `unknown`,
  `under_threshold`, and `adult`; undeclared players are ineligible by default.
  Preserve age declarations through normalization, attribute limits and durable
  revalidation without promoting a non-adult or padded value to adult.
  Detect the new method with `supports("experiments_age_band")`; unavailable
  client lifecycle errors retain precedence. Remote-config targeting keeps
  its existing normalization, and the privacy inventory includes persisted age.

- Module `init()` defers boot diagnostic hooks until the first `update()`,
  after adopting the client. Hook-triggered shutdown/re-init stops stale delivery
  and pumping; standalone `new()` and runtime diagnostics retain synchronous
  delivery. Boot counters/latches remain available immediately.
- Supply an iOS privacy manifest fragment with explicit game-owned merge
  instructions, collection/linkage/consent notes and the unused engine IDFV
  read. Final iOS archive and Xcode privacy-report verification remains owed;
  the pure-Lua fragment is not automatically bundled.
- `snapshot().suppressed` now includes `suppressed_ad_revenue_consent`
  alongside `suppressed_no_consent`, once per returned event. Diagnostics
  and terminal delivery behavior are unchanged.
- Typed progression/ad validation refusals now increment `snapshot().dropped`
  once and latch their returned code in `last_error`. Refusals already counted
  by the enqueue path are not counted again; accepted calls are unchanged.
- New analytics text replaces malformed UTF-8 with U+FFFD, and typed length
  limits count the repaired value as ingest does. Event names, nested property
  and context keys/values, and version/build metadata share the same repair.
  Identities, persisted history, crash and remote config are unchanged; see
  `docs/configuration.md` for the scope and replacement collisions.
- New crash reports serialize SDK-owned fatality and, for a sampled-in
  non-fatal report with the default counter, its known 1-in-N rate. Custom
  samplers and unrepresentable rates stay unknown. Retry bodies retain the
  capture-time annotations; older spooled bodies remain unchanged. The default
  sampling rate remains one in ten.
- Drop-time experiment capture without an arm-time session now refuses once
  the current background pause expires. It neither files a new fact into the
  timed-out session nor opens a replacement; an explicit arm-time session is
  preserved. The live owed exposure remains available for its later sweep.
- Empty event properties are omitted from new envelopes. Hosts that encode an
  empty Lua table as an array no longer produce an invalid `props: []` that
  rejects every event in the same batch. Non-empty properties are preserved.
- `session_end([reason])` now defaults empty or non-string reasons to
  `session_end`, opens nothing when no session exists, and is available through
  the module singleton. Shutdown uses `app_final` regardless of a caller
  argument, including when its end is retried after a full queue.
- Analytics denial (including `denied_forced_minor`) now closes the current
  session locally and discards its background deadline. Re-grant followed by
  resume or tracked activity announces a fresh session instead of continuing
  the pre-denial session or emitting an end inside the denied interval.
- **An automatic session boundary.** Forward your window listener's events to
  `on_window_event(event)`; it replaces the `persist()` call there, which it
  performs on a background signal.
  - A background stay of `session_timeout_seconds` (new, default 30; positive
    and finite) or longer ends the session at the resume with
    `reason = "idle_timeout"`, stamped at pause + timeout and never before the
    session's own last event. The next session starts at once.
  - On mobile and web the signal is focus; on desktop it is iconify only,
    under either spelling of the engine's iconify constant.
  - The boundary is idempotent with `session_end()` and `shutdown()`. It
    never ends a session the host replaced during the stay. Activity past the
    deadline runs it first, and a `session_start()` past the deadline ends
    the timed-out session before starting the next. A session that opens
    while the app is still in the background is paused from its own start, so
    a second background stay ends it as well. The paused session's
    summaries stay in it, stamped at its end, and its samplers stop at the
    deadline: nothing observed after it is counted in them.
  - Elapsed time is the larger of wall time and summed `update(dt)`. A
    backward wall-clock correction during a mobile background stay can still
    merge two sessions, since no frames run there; this is a stated limit.
- After `session_end()`, the next event opens a new session announced by its
  own `app.session_started`. It used to carry the ended session's id, after
  that session's `app.session_ended`, so the ended session's length ran on
  over everything played after it. Events that describe the ended session
  still ride it: the perf and network summaries that `shutdown()` builds after
  ending the session, and a late experiment fact that carries the session it
  was armed in. A second `session_end()` is a no-op, so each session gets
  exactly one `app.session_ended`. After an end, a background `update()` tick
  opens no session, and a drop-time experiment capture is refused, as before
  any session exists.
- Nothing of an ended session crosses into the next one:
  - A session's perf and network summaries are built when it ends (or when an
    explicit `session_start()` replaces it), under its own id, and the next
    session starts with empty samplers.
  - An experiment assignment applied after an end is exposed once, in the next
    session. It used to be exposed twice when its first emission was held
    back, once under the session that had already ended.
  - A `track_exposure()` after an end opens the next session first, so it
    yields the automatic exposure plus the explicit extra one, both in that
    session. It used to yield only one.
  - A backend-source client that explicitly opened and ended a session renews
    on its next event like any other; one that never opened a session still
    has none. A backend client's own facts and summaries never open a
    session.
- A session is one value (its id, sequence and samplers), replaced whole:
  - A new session is swapped in only once its `app.session_started` is
    accepted. A refused `session_start()` leaves the open session, its
    samples and its sequence exactly as they were.
  - A closing session always takes its samples with it, even while an older
    summary is still owed. A summary held for a full queue keeps the number
    it took in the session that collected it when the queue refused it. It
    drains, and `persist()` writes it to the spool, with that number: never
    one from the next session's counter, and never one another held summary
    also carries. At most 8 built summaries are held for a full queue;
    beyond that the oldest one without a durable copy is dropped and counted
    in `dropped`. One that `persist()` has written to the spool is kept until
    it is delivered, so an anonymous-id rotation still waits for it.
  - A ping or disconnect observed between an end and the next start is
    dropped. Samples taken before the first session are summarized in it.
- Keep the last accepted consent plan's `operation_blocks` through strict
  fallbacks and ordinary `consent_policy.invalidate()` calls. Each newer
  accepted plan replaces the entire set, including an empty set. Selecting a
  different validated context forgets the previous set and fences its pending
  callbacks; returning to that context starts fresh. The state is memory-only:
  a module reload or process restart followed by an outage starts with `[]`.
- Every consent decision now carries `operation_blocks` and
  `operation_blocks_source`: `plan` for an accepted plan (including a cache
  hit), `preserved` for a fallback retaining its set, or `none` before any plan
  has been accepted for the active context. Returned lists are independent
  copies. This does not enable new resolver outputs or change optional consent.

## v0.10.3 — 2026-09-20 — prepare the consent regime before SDK initialization

- Add the standalone `shardpilot.consent_policy` module from #92:
  `validate_context(context)`, `prepare(context, callback)` and `invalidate()`.
  Preparation imports no other SDK module and does not initialize telemetry,
  create an identifier, load a spool or install a capture hook. Resolve first;
  a decision is neither the player's consent nor permission to send events.
  Merged in commit `c82358700fb6f2f22b462791825aaff3b7378d6f`.
- The release-1 **server resolver contract** is `STRICT_OPT_IN`; the module's
  README describes no path to `SOFT_OPT_OUT` or non-empty `operation_blocks`
  in that release. The Lua parser can read future `SOFT_OPT_OUT` plans and
  `minimal_diagnostics_for_minors` crash profiles; the only accepted
  server-analytics value is `denied`.
  The release record does not verify deployment state or enable those lanes.
- **Future-release gates:** before making those resolver outputs reachable,
  close [#94](https://github.com/shardpilot/shardpilot-defold/issues/94), for
  recording a notice/non-objection basis and preserving an explicit Off, and
  [#95](https://github.com/shardpilot/shardpilot-defold/issues/95), for keeping
  known operation blocks through strict fallbacks in the module, per context
  and without relaxing restrictions. These are known limits of v0.10.3;
  parsing future plan values does not complete those integration paths.
- Invalid context is refused locally before a request. Missing transport,
  unavailable clock/JSON support, rejected or malformed responses, expired
  plans and failed/offline requests take the strict fallback: the analytics
  choice defaults `off`, an explicit grant is required, crash is `off`,
  server analytics is `denied`, child rules are `minimised`, and
  `plan_used = false`. Strict fallback still permits the host to ask under
  its own notice text; it does not suppress the consent screen. Superseded
  or invalidated responses cannot
  deliver their old plan. There is no reuse of cached permission after failure.
- **Permissive decisions are never cached.** An analytics choice default
  other than `off`, a crash profile other than `off`, server analytics other
  than `denied`, or child rules other than `minimised` prevents caching.
  Only decisions with that conservative tuple may be
  reused: one in-memory entry scoped to the complete context, with its initial
  window bounded by 300 seconds, `expires_at` and `max_age_seconds`. A backward
  wall-clock step can extend that closed-only window. Nothing is
  persisted by this module. A cold or invalidated resolution still makes a
  request even when the resolver returns strict; this is not zero network use.
- **Host requirements:** follow the README's consent-regime integration
  contract, including all twelve obligations listed there:
  - Retry pending `crash.shutdown()` while pumping updates; do not treat a
    crash lane as closed until shutdown succeeds.
  - Keep analytics marked running until `shardpilot.shutdown()` succeeds;
    retry it and never initialize over the still-live client.
  - Re-resolve on a host schedule if a closed-cache window must remain exact
    across a backward wall-clock step.
  - Before retrying a consent write, discard an answer whose notice version
    or language has changed and present the notice again.
  - Map every operation block to its restricted action and refuse that action;
    an unmapped block closes all optional lanes, regardless of consent.
  - Own Mode B identity and consent retries on the existing client; retry
    `identify` after draining `events_pending`, and create consent debt only
    for a fresh answer, never a restored grant.
  - Retry an owed `session_start` after the grant is recorded, or explicitly
    record that no session was started.
  - Retry or surface a failed background `persist()` snapshot.
  - Retry a pending grant only under a fresh permitting decision with the
    same `consent_text_version` and `presented_language` the player answered.
    The quick start reports a refused consent write and performs no retry;
    retrying the owed write is entirely the host's responsibility.
  - Fence superseded same-context host reconciliation callbacks by generation.
  - Use bounded backoff to re-resolve transient strict fallbacks while active.
  - Fence callbacks after teardown and remove the installed window listener.
  Also invalidate and re-resolve on the documented lifecycle/context changes
  and before optional admission. Schedule re-resolution by
  `valid_for_seconds`; cache expiry does not stop a lane already running.
- **Limits:** non-null `store_region` is refused; no country is inferred here.
  Signatures are not verified: plans must carry `signature: null`; a missing
  field or a non-null signature is rejected. A two-second HTTP
  timeout is requested and late responses fall back to strict; the module
  has no independent timer guaranteeing callback delivery if transport never
  calls back. The host must honor the plan's restrictions and perform
  the lifecycle work above. The minimal example is not a production adapter.

## v0.10.2 — 2026-09-18

- Release the SDK evidence witness (#90), terminal batch rejections, typed progression/ad events, request compression, and consent/spool repairs.
- The misplaced off-main `v0.10.1` tag points to `32e5589e` and still declares `0.10.0`; `v0.10.2` returns to tagging the version-bump merge on `main`.

- Retain per-event `202` rejections in a configurable in-memory ring (default
  `64`), exposed as copies through `client:get_rejections()` and the singleton
  `shardpilot.get_rejections()`. Without a diagnostics hook, emit bounded
  default warnings identifying rejected events. Rejection totals remain
  cumulative, terminal entries leave the retry spool, and Boolean `flush()`
  behavior is unchanged. See [Batch verdicts](docs/sdk-reference.md#batch-verdicts).

- **Typed ad verb: `track_ad_impression_revenue`.** The canonical
  `ad_impression_revenue` event (analytics.ad_impression_revenue.v1) on the
  client and the `shardpilot.sdk` singleton: `impression_id` (1..256),
  `network` (1..128), `revenue_micros` (an integer at or above 0 — revenue in
  millionths of a currency unit) and `currency` (exactly three characters,
  upper-cased to the ISO 4217 form) required; `revenue_precision`, `ad_unit`,
  `ad_format` and `placement` optional, bounded by the schema's lengths and
  omitted when empty. Refusals: `invalid_impression_id`, `invalid_network`,
  `invalid_revenue_micros`, `invalid_currency`, one per optional field, and
  `source_not_client`.

  **It takes no props table, unlike the progression verbs:** that schema sets
  `additionalProperties: false`, so an undeclared key makes the ingest reject
  the event.

  **Consent has two gates and this SDK owns one.** Beyond `track`'s
  consent-first gate the ingest requires the workspace's `ad_revenue` consent
  posture and suppresses the event per event, inside an ACCEPTED batch, with
  `suppressed_ad_revenue_consent` when that grant is missing. This SDK can
  neither see nor set it, and it hands back no per-event array. What carries
  the outcome is `stats.last_event_issue` — the most recent non-accepted
  per-event result as `status` or `status:code`. Note that `stats.suppressed`
  does NOT count it: that counter increments for `suppressed_no_consent` only
  (shardpilot-defold#77).

- **Typed progression verbs: `track_level_start`, `track_level_complete`,
  `track_level_fail`.** The canonical `level_start`, `level_complete` and
  `level_fail` events (analytics.level_start.v1 / level_complete.v1 /
  level_fail.v1) built from typed arguments rather than a hand-assembled props
  table, on the client and on the `shardpilot.sdk` singleton. Each validates
  the schema's bounds before anything is queued and answers the SDK's
  `false, code` convention: `level_id_required` (a non-empty string),
  `invalid_attempt` (an integral number in 1..65535 — `2.5` is refused, while
  `2.0` IS the integer 2: Lua 5.1 has one number type and no lexical memory,
  so a validator cannot tell `json.decode("2.0")` from `json.decode("2")`),
  `invalid_duration` and `invalid_score` (integral, 0..4294967295),
  `invalid_fail_reason` (a string), and `source_not_client`
  when the SDK is configured as a server or backend, because these schemas pin
  `source` to the constant `client` and the envelope carries the configured
  one. An absent `score` or an empty `fail_reason` omits its key AND erases an
  extra spelling it, so nothing rides under a key the schema types otherwise.
  Extras ride along with the canonical keys written after them and the caller's
  own table is never mutated. Everything else is `track()`'s, unchanged: the
  consent-first gate and its codes, the lazy session, the queue, the spool.

  This does not reopen the 2026-08-29 removal of `tutorial_start` /
  `tutorial_step_complete` / `tutorial_complete`: those names had no registered
  schema, which was the reason they went. `docs/events.md` now says so where
  the removal is recorded.

<!-- Folded into the next "## vX.Y.Z" heading at release time; kept at a
     deeper heading level so scripts/check_versions.sh keeps reading the
     topmost RELEASED version from the first "## " heading. -->

- **BREAKING: `session_end` now goes on the wire as `app.session_ended`.** The
  name this SDK sent had no schema in the platform registry, so its events were
  stored and produced no fact anywhere — invisible in every report. The
  registered name is pinned by `analytics.session_ended.v1`'s own `event_name`
  const, and ingest is changing to reject an unregistered name with a
  **whole-batch 400**, which would have refused every batch carrying a shutdown
  event along with its valid siblings.

  The `session_end()` method is unchanged — this is the wire name only. If you
  query or alert on `event_name = "session_end"`, update those to
  `app.session_ended`.

- **BREAKING: the `tutorial_start`, `tutorial_step_complete` and
  `tutorial_complete` helpers are removed.** They emitted names with no schema
  in the registry, so like `session_end` their events already produced no fact,
  and once ingest begins rejecting unregistered names they would have taken
  whole batches down.

  They were not renamed — no registered equivalent exists — and no schema was
  minted for them. Game-specific names and tracking helpers belong in a game's
  own adapter rather than in a universal telemetry SDK, and the other four
  ShardPilot SDKs already work that way: Defold was the only one shipping typed
  game verbs.

  **Migration:** `client:track("your_event", { … })` with whatever name your
  analytics contract registers. The removed helpers wrapped nothing else.

- **A configured `platform` is now folded to the vocabulary ingest accepts, and
  reported when it is not recognised.** Behaviour change for hosts that set
  `platform` explicitly; no change for hosts that leave it to detection.

  The ingest vocabulary is closed — `web`, `ios`, `android`, `windows`,
  `macos`, `linux` — and a batch carrying one out-of-vocabulary platform is
  rejected **in full**, every event in it. `config.platform` is typed by a
  human, so `platform = "Windows 11"` (or `"win-x64"`, or `"PC"`) reached that
  door as written and failed every batch the client sent. Spellings the fold
  understands — `Windows`, `WIN32`, `OSX`, `html5`, `browser`, `steamdeck`,
  case and padding included — now arrive as the canonical member.

  A value that is **not** recognised is omitted rather than sent: the field is
  optional at the door, so an event without it is accepted while an event with
  a wrong one is not. Omitting it silently would leave you believing a value
  you set was understood, so it is reported through `diagnostics` as
  `{ scope = "config", status = "ignored", code = "platform_unmapped" }`.
  Setting nothing reports nothing — detection is the ordinary path, and a
  warning there would fire on every correctly configured game.

  A blank `platform` now counts as unset (detection answers) instead of
  reaching the wire as an empty string, which `config.platform or ...` did
  because Lua has no falsy empty string.

  **The offline backlog is folded at load, not only the live config.** Spooled
  envelopes are re-sent verbatim rather than rebuilt, so events spooled by an
  earlier launch would otherwise keep failing after the upgrade — and because a
  batch is rejected whole, each stale envelope would take the fresh events
  batched beside it down too. Every value present on a restored envelope is
  folded or removed — an earlier launch wrote `config.platform` unvalidated, so
  a blank or a non-string may be sitting there — while an absent key is left
  absent. Unrecognised values are reported once with a count; `event_id` and
  `event_ts` are untouched.

  **The crash platform is untouched.** `crash.init` resolves its own, a crash
  report may carry any lowercase token (`ps5`, `switch`, `steam`), and that
  value takes part in crash-group fingerprinting — folding it would
  refingerprint existing groups. A test builds both clients from one config
  table and fails if the crash value moves.

- **Documentation cleanup.** No API, wire-format or behaviour change.

- **Retry wakes now cover every shape of retained work, and a server's
  `Retry-After` keeps its own expiry.** Retry pacing is independent of
  `flush_interval_seconds` and handles these retained-work cases:

  - A retained **Mode B 401** arms no deadline on purpose — a freshly minted
    token should be tried at once — but the batch has already left the queue,
    so nothing woke it and it waited out the whole cadence. It now retries on
    the next `update(dt)`. A SECOND 401 for the same batch means the fresh
    token did not help, so that one paces on the ordinary backoff instead of
    minting a token every frame.
  - A **spool restored at startup** sits in the resend queue with no batch
    selected until a publish runs, so neither an expired persisted
    `Retry-After` nor the common no-deadline restart had anything to wake it.
    Both do now.
  - A **server-sent `Retry-After` is tracked separately** from our own
    backoff. Ownership used to be recorded only when the server's deadline was
    the longer of the two, so a `Retry-After: 1` arriving inside a two-second
    client window was marked client-owned — and the next explicit `flush()`
    bypassed a server instruction outright. An explicit flush now waits out
    exactly the server's window and no more.
  - A **client window whose batch is then dropped** no longer blocks the next
    automatic publish. This became reachable only when an explicit `flush()`
    gained the right to bypass our own backoff: that attempt can run inside a
    live window and come back terminal, leaving a deadline that belonged to
    discarded work — up to the 60s backoff cap.

  `docs/configuration.md`'s copyable configuration no longer pins
  `flush_interval_seconds = 1`, which would have kept the old
  one-request-per-event behaviour for anyone starting from it.

- **Analytics batch bodies over 1 KiB are now compressed** with
  `Content-Encoding: deflate`, controlled by the new
  `request_compression_enabled` config (default `true`). A batch body is the
  same envelope keys repeated per event, so it compresses hard. Sub-threshold
  bodies are sent as-is, because zlib framing costs 6 bytes before the deflate
  stream's own overhead and makes a single-event batch bigger rather than
  smaller; so is any body compression fails to shrink.

  **`deflate`, not `gzip`, and deliberately.** The engine's `zlib` module
  produces RFC 1950 zlib framing and nothing else. Framing gzip by hand needs a
  CRC32 over the whole uncompressed batch — zlib's own trailer is Adler-32, a
  different checksum, so there is nothing to borrow — which means a pure-Lua
  CRC32 over tens of kilobytes on the flush path: a frame hitch traded for the
  bytes this change exists to save. The ingest server reads RFC 1950 on the
  `deflate` coding for exactly this reason.

  The ingest body cap still applies to the **uncompressed** body, so
  compression buys throughput and not headroom.

  A deployment that cannot read the coding never costs events: it answers `400`
  with detail code `unsupported_content_encoding`, and the client stops
  compressing for the session and **keeps** the batch, re-sending it
  uncompressed on the next tick. An encoding refusal is the one ordinary 400
  this SDK does not treat as terminal, because the next attempt sends different
  bytes. The match is on that detail code and never on the bare 400 — an
  unrelated validation failure must neither change the transport nor start
  retaining batches the server rejected permanently.

  Engine versions without the `zlib` module simply do not compress: the module
  is feature-detected and its absence is an ordinary uncompressed publish.

## v0.10.1 — 2026-08-20 — early alpha

- **Documentation-only release.** No API, wire-format or behaviour change. This
  tag is cut directly on top of `v0.10.0` and still declares
  `M.VERSION = "0.10.0"`.

## v0.10.0 — 2026-07-30 — early alpha

- **Crash reports can now be attributed to a player.** New optional
  `anonymous_id` / `session_id` crash config, each a `function` resolved per
  report or a fixed string. Pass `shardpilot.get_anonymous_id` to track the
  analytics id (rotations included) in one line. Without it, reports are
  byte-identical to before — no actor field at all.
  - Why it matters: with no actor key a crash cannot be counted against an
    active-player denominator (so "share of players who never crashed" is not
    computable), cannot be matched to that player's diagnostics opt-out, and
    cannot be reached by a per-player deletion request.
  - The value is hashed server-side; the raw id is not stored on the crash
    record. A raw **account** id is never sent — crash ingest is API-key
    authenticated, so a client-asserted account id is unverified and is never
    used as the actor key.
  - A malformed value (free text, email, IP, JWT, any
    `user_`/`player_`/`customer_`/`device_`-prefixed id — digit-free ones like
    `user_alice` included — or over 512 bytes) drops the FIELD, never the
    report; a getter that throws is caught for the same reason.
  - The key is stamped from config and is NOT a per-event override: a caller
    cannot put its own `anonymous_id` on an event.
  - A **previous-session** dump forwarded on the next launch carries no actor
    key: the id available then belongs to whoever is playing now, and stamping
    it would mis-key both consent and deletion.
- New `shardpilot.get_session_id()` on the analytics client — the current
  session id, or `nil` when no session is open — so the host can correlate other
  telemetry with the analytics session.

- **Remote config: dark opt-in targeting-attribute pass-through.**
  `remote_config_attributes_enabled = true` (default `false` — while off the
  fetch URL is byte-identical to today's attribute-less path and the new
  setter is inert; the flag without `remote_config_url` is rejected with
  `remote_config_attributes_requires_remote_config_url`) plus
  `set_remote_config_attributes(attributes)` (client method and facade;
  `nil`/empty clears) makes each `fetch_remote_config` carry the stored
  attribute set as sorted, injectively percent-escaped query parameters so
  server-side delivery rules can target this client. The vocabulary, bounds,
  and normalization are the experiment consumer's, verbatim (allowlist +
  `custom_attribute_<name>`, ≤512-byte values, 64-attribute cap,
  out-of-vocabulary names dropped client-side, never sent). PRIVACY CONTRACT:
  attributes ride ONLY while the consent state read at dispatch time is
  granted — unknown consent and both denied states (forced-minor included)
  keep the fetch attribute-less (config delivery stays consent-neutral,
  serving the untargeted defaults), and a consent downgrade strips attributes
  from the very next fetch. Targeting is 100% server-evaluated; the durable
  last-known-good cache stays one scope-keyed record whose scope deliberately
  excludes the attribute set — a cached body may reflect the previously sent
  attributes until the next successful fetch (documented v1 limit).
- **Crash: boot auto-capture, engine symbol identity, opt-in script-error
  capture.** `crash.init` now forwards the previous-session
  native dump itself (`capture_previous_on_boot = false` keeps the manual
  flow; the persisted opt-out still leaves the one-shot dump unread). The
  `dmengine` module's `debug_id` is synthesized as `dmengine-<engine sha1>`
  from the DUMP's own `SYSFIELD_ENGINE_HASH` (the crashed engine's build;
  `sys.get_engine_info()` is the fallback) — matching Defold's published
  per-release engine symbols — while other modules stay name-keyed. New dark
  `script_error_capture_enabled` flag (default off) installs a
  `sys.set_error_handler` handler forwarding unhandled Lua errors as fatal
  `lua_error` reports (traceback — or the message, when a callback passes no
  traceback — as `raw_text`, 10-per-session cap, never throws into the
  engine); the install itself is opt-out-honest: an opted-out boot leaves the
  game's handler slot untouched and the install defers to the re-enabling
  `set_enabled(true)`.

- **A changed configured `anonymous_id` no longer inherits the previous
  actor's consent (fresh identity on override mismatch).** A config
  `anonymous_id` override that replaces a DIFFERENT valid persisted
  anonymous id used to install the new actor while restoring the old
  record's consent decision — the fresh actor booted `granted` without ever
  deciding, loaded the old actor's offline spool, and the boot rewrite
  durably re-recorded the old decision under the new id. Fleet rule
  adopted: such an override boots a FRESH identity — consent `unknown`, the
  persisted decision ignored (never applied to the new actor), the spool
  purged through the standard non-granted init path (a failed purge fails
  closed under the owed-wipe rule, refusing `set_consent(true)` with
  `spool_purge_failed` until the wipe lands), and the override persisted
  with no consent state carried over. A matching override — or none —
  restores unchanged. Surfaced via the `diagnostics` hook as
  `{ scope = "consent", status = "dropped", code = "identity_override_changed" }`.
  The Mode B in-spool `identity_changed` drop (and the Mode A verbatim
  re-send) still applies to identity changes inside a restored grant, e.g.
  the corrupt/oversized-stored-anon self-heal.
- **The consent-plane deferral resets when an actor change parks the
  receipt that armed it.** The consent Retry-After/backoff window is
  plane-wide by design, but when `identify()` switches the vouched actor
  and thereby PARKS the arming dispatch head, the window used to outlive
  its owner — holding the next dispatchable head (possibly a fresh denial)
  for up to the 24h clamp while the parked receipt could not retry at all.
  An actor change that parks the arming head now clears the deferral and
  its backoff attempt count; plain same-actor retries, and identity changes
  that do not park the arming head, keep honoring the window unchanged.
  Likewise a receipt that parks while its POST is in flight settles
  retained without arming the window.
- **Exit summaries survive a full queue: shutdown work rides the durable
  spool.** Building `perf_summary`/`network_summary` consumes the sampler
  state, and a full queue at the final flush silently dropped both built
  summaries (the flush enqueues them before any room is freed) even though
  the next step delivers or durably spools the queue. A summary refused by
  a full queue is now retained as an owed snapshot (bounded at one per
  summary type — no fresh summary is built while one is owed) and
  re-enqueued once room frees; shutdown's housekeeping passes drain owed
  summaries after the deferred session end and refuse to finalize over one
  — like every other owed exit work, a summary is sent, durably spooled, or
  shutdown stays retryable. A denial still drops owed summaries with the
  rest of the un-egressed analytics data — and that wipe is where an owed
  summary counts in `snapshot().dropped`: the queue_full refusal that
  parked it is retention, not loss, so a summary that later delivers is
  counted once (published), never double-booked as dropped. The owed
  snapshot is the BUILT event: actor, anonymous id, session, and
  timestamps replay verbatim (an `identify()` or anon change between
  refusal and drain cannot misattribute the old window's samples), Mode
  B's pending-work refusals (`identify()`'s `events_pending`, the
  anon-rotation guard) count owed summaries like queued events, and owed
  entries are pending work for EVERY `flush()` — the flush loop re-drains
  them into the room it frees and only reports success once nothing stays
  owed (the documented Mode B flush-then-re-identify recourse cannot hit
  `events_pending` right after a successful flush), with the update
  cadence's summary-less flushes delivering already-built owed entries
  too. `persist()` captures owed summaries as well — enqueued when the
  queue has room, and otherwise joined to the queue/in-flight remnant in
  ONE durable write sized against the spool caps as a whole: a partially
  evicted capture reports `spool_persist_failed` instead of claiming
  durability over envelopes the append itself pushed out — so a
  focus-loss snapshot cannot lose a consumed sampler window and cannot
  overreport what survived it.

- **A denial survives a failed identity write: the write-ahead denial
  marker.** With a grant persisted on disk, `set_consent(false)` (or
  `"denied_forced_minor"`) whose identity persist failed used to surface
  `consent_persist_failed` and leave the OLD granted record authoritative —
  an app exit before a successful retry made the next `init()` restore
  `granted` and analytics flowed against an explicit revocation. Every
  denied-state decision now writes a small per-app write-ahead marker
  (actor, flavor, decision stamp) BEFORE the identity write; init imposes a
  present marker over whatever the record restored for ITS OWN actor
  (`denied_forced_minor` flavor preserved), converges the record, and
  retires the marker only once the record durably holds the denial. The
  marker never manufactures a decision for a fresh or overriding actor — a
  foreign-actor marker stays inert AND stays on disk while its own actor's
  record is unresolved — and an UNREADABLE marker fails closed over a
  granted restore only (crash-plane opt-out precedent), without rewriting
  the record. Belt: a RETAINED (undelivered) denial receipt for this actor
  whose decision pair is strictly newer than the restored record's blocks a
  granted restore too (the identity record now persists
  `consent_decided_at` for the comparison; a legacy stampless grant fails
  closed to the retained denial). The comparison orders the PAIR
  `(decided_at, decision_seq)`: the stamp is second-precision, so a
  monotonic per-install decision seq — minted with every decision, shared
  by the record, the marker, and the receipt, retention-only (never on the
  wire), legacy values backfilling 0 — breaks a same-second grant→denial
  tie fail-closed (with both the marker and record writes failed, the
  retained receipt's higher seq imposes the denial), while a genuinely
  newer same-second re-grant, its record carrying the higher seq, stays in
  charge; fresh mints always rise strictly above every retained seq (the
  floor is re-derived from record, marker, and retained receipts at boot).
  Marker imposition compares the same pair: a stale marker the RECORD
  strictly supersedes (a later grant landed durably while the grant-side
  best-effort marker clear failed) is retired at boot, never imposed —
  while an equal-or-newer marker keeps imposing fail-closed. The
  unreadable-marker fail-closed state is strictly TRANSIENT: the
  anonymous-id self-heal rewrite is deferred while it is in effect, so the
  memory-only imposed denial can never durably overwrite a real granted
  record (the heal re-runs once the marker is readable). And when the boot
  belt imposes a denial from a retained receipt but its convergence write
  fails, the write-ahead marker is written as the receipt-independent
  witness (carrying the receipt's decision pair) before the receipt — the
  denial's only durable proof — dispatches and leaves the outbox; the
  shutdown pending flags arm alongside. An IN-FLIGHT denial receipt never
  counts as the teardown witness (its own acknowledgment is about to
  consume it — the async ack prunes it from the durable outbox, possibly
  after a teardown that finalized on its evidence), and the ack path
  performs the WITNESS HANDOFF: before pruning a denial receipt while the
  record AND marker writes are both still owed, it retries the marker
  write with the current decision's pair, so consuming the receipt can
  never consume the denial's last durable evidence. The experiments
  consumer is now constructed AFTER the boot belt, so its construction-time
  cache restore reads the final belt-settled consent state — a stale
  granted restore no longer arms a live exposure snapshot that the belt's
  denied flip would leave unreconciled (it arms as re-arm INTENT, like any
  non-granted restore).
  Teardown: `shutdown()` refuses
  (`consent_pending`) while the latest denial has NO durable witness at
  all — record, marker, and retained receipt (a delivered receipt leaves
  the outbox and proves nothing to the next boot) — retrying both writes
  before refusing. Surfaced via diagnostics as `{ scope = "consent",
  status = "restored", code = "denial_marker_imposed" |
  "denial_marker_unreadable" | "denial_receipt_newer" }`. Residual,
  documented: a process KILL before any durable write lands still loses
  the denial without trace — no client-side ordering can close that
  window.
- **Canonical-actor consent-receipt keying.** A consent receipt's actor is now chosen by the event plane's
  canonical-actor rule at decision time: the verified `user_id` ONLY when a
  Mode B `token_provider` backs the session and the host has identified
  (`kind = "user_verified"`); the SDK-managed `anonymous_id` with
  `kind = "anon"` in every other case — a Mode A self-asserted `user_id` is
  never the receipt actor (the publishable key cannot vouch for it, and the
  server binds the write to the caller's own anon scope regardless). This
  retires the v0.9.1 user-first snapshot, which took a set `user_id` even in
  Mode A. Delivery selects the dispatch credential PER RECEIPT,
  most-vouching first: the minted Mode B token whenever it vouches for the
  receipt's actor — the current verified user, or the CURRENT anonymous id
  the mint binds as its subject, so a current-anon grant stays deliverable
  in the dual `token_provider` + `api_key` configuration — and the
  publishable `api_key` only for receipts the token cannot vouch for: a
  HISTORIC-anon actor (the key is the one credential that can still carry
  it, with no mint; a historic-anon pure grant takes the documented
  terminal grant 403 — the one-way anon-scope outcome), and every anon
  receipt in pure Mode A. `user_verified` receipts go only under the
  minted Mode B token, never a publishable fallback. A consent 401 is classified by
  the credential the dispatch actually used: a publishable-key 401 is
  terminal even in a dual-credential configuration and no longer invalidates
  the cached Mode B token; a minted-token 401 still re-mints and retries.
- **Kind-carrying consent receipts, emitted by default with an escape
  hatch.** Every receipt persists its actor's identity class
  (`kind ∈ {"anon", "user_verified"}` — the SDK never produces any other
  value, `"user_unverified"` included) and re-sends it verbatim in the
  `/v1/consent` body next to `actor_identifier`. Emission is ON by default;
  the new config `consent_kind_emission_enabled = false` (boolean;
  `invalid_consent_kind_emission_enabled` otherwise) suppresses the WIRE
  field only, as the escape hatch for a deployment whose ingest service
  still strict-decodes the pre-amendment schema
  (a deployment that has not taken the amendment 400-rejects a kind-bearing
  body as an unknown field) — the kind is still chosen, persisted, and used for
  dispatch-credential selection. The outbox load sanitizer holds records to
  the same closed set: entries with a non-allowlisted kind drop fail-safe,
  and legacy pre-kind entries are kept with kind backfilled to `"anon"`
  (the server bound every pre-kind client write to the caller's anon
  scope, so anon is the class those receipts were recorded under).
- **Denial-preferring consent-outbox cap eviction.** Overflow at the fixed
  32-entry cap now evicts the oldest PURE-GRANT receipt first; a
  denial-carrying receipt (any false category value — the forced-minor
  reason-bearing denial included) is evicted, oldest first, only when
  everything over the cap carries denials. A recorded denial is the
  compliance-critical write — a lost denial fail-opens the actor
  server-side, while a lost grant only delays pipeline opening and is
  re-writable. Everything else about the cap is unchanged: eviction happens
  only during a successful save, a failed write never evicts, and evictions
  stay counted (`consent_outbox_evicted`) and diagnosed
  (`outbox_overflow`). The grant side of the rule FAILS CLOSED: when
  appending a grant's receipt would overflow the cap with no pre-existing
  pure grant to evict (a denial-full outbox), `set_consent(true)` is
  refused with the distinct `false, "consent_outbox_full"` — the state
  does not flip, nothing is evicted, every denial stays retained — and the
  same grant succeeds once the outbox drains below the cap. This extends
  the floor's fail-closed family (a grant already refuses while a spool
  wipe is owed; it now equally refuses while its receipt cannot be durably
  retained), preserves the dispatch-gate premise (the gate's release
  condition is DISPATCH — a grant receipt evicted before dispatch would
  silently open the local pipeline with no grant row ever reaching the
  server, into strict-mode suppression), and never trades a denial (the
  legal record) for a grant. Denial appends are unchanged: an all-denials
  overflow still evicts the oldest denial — a fresh denial outranks a
  stale one.
- **Verified-keyed receipts park until a session vouches for their actor.**
  A `user_verified`-keyed receipt is dispatchable only while a Mode B
  `token_provider` is configured AND the session's identified user is
  exactly the receipt's actor; in every other session — no `token_provider`
  (a signed-out relaunch under the publishable key alone), no `identify()`
  yet, or a DIFFERENT user signed in — it PARKS instead of dispatching
  wrong or dropping (another actor's token would retry forever on the auth
  mismatch or be terminally rejected; the publishable key would rebind or
  reject the actor). A parked receipt stays retained and durably persisted
  — still counted toward the cap and eviction — is excluded from dispatch
  selection and from the events-plane grant-dispatch gate (a parked grant
  never wedges `flush()` or teardown; the gate's in-flight exemption is
  keyed by `idempotency_key`, since with parking the dispatch head is not
  always the queue front), and delivers verbatim, same `idempotency_key`,
  the moment a Mode B session identifies as its actor again — `identify()`
  is now a consent dispatch point for exactly that — so an undelivered
  verified denial survives signed-out relaunches. Parked-ness is derived at
  load/dispatch from the receipt's kind and actor, never persisted as its
  own field. A parked receipt never blocks a Mode B `set_anonymous_id`
  rotation: the rotation guard counts only consent work bound to the OLD
  anon — anon-keyed retained receipts and an owed durable rewrite — since a
  verified-keyed receipt keys to its user and survives anon changes by
  design (its actor may stay signed out indefinitely, and blocking on it
  would wedge rotation for exactly that long). And the dispatch `identify()`
  unlocks never rides the previous session's credential: an identity CHANGE
  drops the cached Mode B token — and a mint still in flight across the
  change discards its stale result — so the unpark dispatch mints fresh for
  the just-identified session (an actor/subject mismatch on `/v1/consent`
  is terminal and would drop the receipt, a retained withdrawal included).
  The mirror-image guard covers the EVENT plane: `identify()` REFUSES an
  identity change (`false, "events_pending"` — `set_anonymous_id`'s
  pending-work family) while event work snapshotted to another verified
  user is still queued, in flight, or on the durable spool, so the token
  drop can never strand a previous user's undrained events under the next
  user's mint — the host flushes first, then re-identifies.
  Anon-snapshotted work never blocks (the mint's `bind_anon` vouches for
  it regardless of the verified subject), and Mode A is untouched.
  The load-time `identity_changed` drop narrows to
  the one configuration where a receipt could never send on any credential
  — Mode-B-ONLY — and there covers both could-never-send shapes: anon-keyed
  entries with a mismatched decision-time anon snapshot, and anon-KIND
  entries whose stored ACTOR no credential can ever vouch for (a legacy
  pre-kind entry carrying v0.9.1's user-first actor, backfilled to anon
  with its anon snapshot still current — the token vouches only for the
  current anon, and retained anon-keyed it would additionally wedge the
  rotation guard in `events_pending`); dispatch selection also skips a
  no-credential receipt as a belt, never falling through to a non-vouching
  token. With an `api_key` configured, historic-anon
  receipts dispatch under it instead — the historic actor is the correct
  subject of those decisions. The identity re-key enqueue on verified
  login, its durable once-per-decision ledger, and an explicit host API for
  discarding parked receipts are deliberately deferred pending
  godot-package ratification.
- **Experiment-assignment consumer, dark behind
  `experiments_enabled` (default `false`).** New module
  `shardpilot/experiments.lua`: fetches the server-evaluated assignment from
  `GET {remote_config_url}/api/v1/runtime/experiments/assignment`
  (the remote-config host, publishable-key bearer — the same credential as the
  remote-config fetch), serves the assigned variant through
  `shardpilot.fetch_experiment_assignment(experiment_key, [attributes],
  callback)` / `experiment_variant(key)` / `experiment_payload(key)`, and
  keeps a scope-stamped durable last-known-good cache (corrupt = miss).
  While the flag is off — the default — ZERO experiment code paths execute:
  no subject-id mint, no fetch, no revalidation timer, no exposure emit, no
  new persistence keys; the public calls answer
  `experiments_not_configured` / nil. Enablement for real traffic is
  governed by the platform's flag-flip registry preconditions; the endpoint
  itself answers 403 until the platform flips it, which this client treats
  fail-closed like any unauthorized answer.
- **SDK-managed experiment subject id.** Assignment fetches identify the
  subject with an SDK-minted id (`spcid_` + 32 lowercase hex — a UUIDv7
  with the dashes removed) persisted in the durable identity record. There
  is deliberately NO host override path: no config field is read for it and
  no setter exists. It is minted lazily at first need, validated against
  the wire grammar on load, re-minted only on storage loss/corruption
  (fresh-install re-bucketing semantics), carried forward across
  identity-record rewrites even while the flag is off, and egresses ONLY as
  the assignment fetch's `subject_key` — never in analytics events, props,
  or envelope identity. It is distinct from `anonymous_id`; the
  remote-config fetch identity is unchanged this wave.
- **Assignment-plane semantics.** Stickiness is entirely the server's
  deterministic hash (the SDK never re-buckets locally; the cache is a
  latency/offline device). The three not-assigned shapes — reason absent
  (deterministic traffic-gate miss), `targeting_unmatched`, `kill_switch` —
  all drop the cached assignment, a kill additionally guaranteeing no
  exposure is emitted for it. 401/403 fail CLOSED: nothing is served for
  the outcome, in-memory serving stops and revalidation halts until re-init
  or a later authorized fetch; the durable record is retained (remote-config
  parity) except under the server's real-subjects kill sentinel, which
  drops it together with its subject-fact key. 404 is permanent per
  experiment (treated as not-assigned, never served stale). 503 (the
  endpoint's kill-state-unavailable answer), 429, other 5xx, offline and
  timeouts are transient: the last-known-good assignment is served with the
  error surfaced, `Retry-After` is honored on 429 AND 5xx, and the
  revalidation cadence backs off exponentially otherwise. Targeting
  attributes ride the fixed server vocabulary (`geo`, `app_version`,
  `device_type`, `install_date`, `user_segment`) plus `custom_attribute_*`
  (suffix 1-64 chars); values are trimmed and bounded to 512 bytes, at most
  64 attributes ride one fetch (sorted-key order), and names outside the
  vocabulary are never sent.
- **Periodic revalidation (the SDK-side kill-switch reach).** Cached
  assignments are re-fetched — batched per tick, one GET per entry, each
  re-sending its last host-supplied attributes — every 300 s with ±10%
  jitter while the SDK runs, consent is granted, and at least one
  assignment is cached. Kill latency is bounded by this cadence and stated
  honestly: an offline client keeps its last-known-good variant
  indefinitely. A parked revalidation never blocks `shutdown()`.
- **Consent integration (granted-only plane).** Assignment fetches, cached
  serving, revalidation, and the subject-id mint all require analytics
  consent `granted`: under `unknown` or either denial flavor — the
  forced-minor state in particular — the consumer produces ZERO experiment
  traffic on both planes, refuses fetches with the standard distinct codes
  (`consent_unknown` / `consent_denied`), and the getters serve nil. The
  durable cache record is retained unserved through a downgrade (the
  remote-config fail-closed posture: never destroy the record, never serve
  it either) and a later re-grant serves it again. Experiments therefore
  require analytics consent by design — deliberately stricter than the
  remote-config fetch, which stays consent-free.
- **Exposure/outcome fact lane (ships dark with the same flag).**
  `experiment_exposure` rides the normal analytics pipeline (queue → batch
  → spool → consent gates) at most once per (experiment, version, subject)
  per session, emitted when the assigned variant is first applied — a fresh
  fetch resolution, or the first granted tick serving a cache-restored
  assignment — with a deterministic `event_id` so at-least-once retries and
  same-session double emissions collapse server-side as duplicates. The
  emission timing and id derivation are a PROPOSED SDK convention pending
  platform ratification. `shardpilot.track_exposure(key)` re-arms
  explicitly (a distinct deterministic id per arm);
  `shardpilot.track_outcome(key, outcome_key, outcome_value)` records
  host-defined outcomes as distinct facts. Facts carry the server-minted
  subject-fact key VERBATIM as the `assignment_key` prop for
  client_id-unit assignments (the raw subject id is structurally rejected
  there) and omit `user_id` per the facts contract, keeping the standard
  `anonymous_id` as the envelope identity. NOTE: the ingest service
  currently rejects these event names from game-embedded publishable keys
  by design; until the lane is enabled for the workspace, an emitted
  exposure is expected to come back as a per-event reject, surfaced through
  diagnostics and tolerated silently otherwise — that server-side block is
  load-bearing and stays authoritative.
- Feature-detect with `shardpilot.supports("experiments_assignment")`. New
  behavioral suite `test/test_experiments.lua` joins the CI interpreter
  matrix, and the engine-real bob-build harness now requires
  `shardpilot.experiments` so the module is compiled by the library build.

- **CI gained an engine-real `bob-build` leg** to validate the tree as
  an actual Defold library. On every PR and push to `main`,
  `scripts/ci_bob_build.sh` packages the WORKING TREE with
  `scripts/package_release.sh`, serves that ZIP over localhost as the
  dependency URL of a minimal committed consumer project
  (`test/bob-harness/`, whose main script requires `shardpilot.sdk`,
  `shardpilot.crash`, and `shardpilot.remote_config`), and runs Defold's
  command-line builder on it (`java -jar bob.jar resolve build`,
  x86_64-linux, release variant with archive) — so packaging or
  library-contract breakage is caught before a tag is cut, not after.
  Bob is deterministic and supply-chain-pinned: Defold 1.13.0 by engine
  sha1 with a sha256-verified `bob.jar` download (cached in CI, re-verified
  on every run) on Temurin 25. Scope honesty: this leg proves dependency
  resolution plus build-time compilation only — it does not start the
  engine or exercise runtime behavior, which remains covered by the
  interpreter test legs.

- **`track_outcome` rejects non-finite outcome values.** `outcome_value` now
  requires a **finite** number: `NaN` and `±inf` are Lua numbers that satisfied
  the old `type(...) == "number"` check but have no JSON representation, so
  one accepted value poisoned the entire batch it rode in — a terminal encode
  failure drops that batch, unrelated events included, and permanent failures
  are never spooled. They are refused at the call now
  (`invalid_outcome_value`), before anything is enqueued. Same finite
  discipline the experiment version field already used.

- **Experiments are documented for integrators.** The README gained an
  "Experiments" section and `docs/configuration.md` an "Experiments" knob
  section covering `experiments_enabled` (default `false`), the
  `remote_config_url` + `api_key` configuration that enabling it also
  requires, the five public calls, the granted-consent-only rule, and the
  fail-closed behavior while the server has not enabled experiments for the
  app. The honest edges are documented alongside them: the fetch's
  synchronous return is dispatch status, not the assignment (read the
  callback); the transient error family is `transient_<status>`, not
  `http_<status>`; `queue_full` is a retryable refusal from the explicit fact
  calls; automatic exposure is at-most-once and is skipped for an assignment
  with no server-supplied attribution key; durable caching is best effort
  (size-capped, oldest-evicted, memory-only without a save-file backend);
  serving a cached assignment through a failure is fenced by the targeting
  attributes it was evaluated under; the real-subjects `403` also drops the
  stored record; and disabling the flag after an enabled run still runs the
  spool rollback filter.

## v0.9.1 — 2026-07-19 — early alpha

- **Host-supplied identifiers are clamped to 512 bytes at acceptance**
  (code follow-up to the save-file-limit caveats documented in #30).
  `identify(user_id)` and `set_anonymous_id(id)` reject identifiers over 512
  bytes exactly like empty/non-string input (`invalid_user_id` /
  `invalid_anonymous_id`, previous identity retained), and an out-of-bounds
  config `anonymous_id`/`user_id` — or a legacy oversized persisted anonymous
  ID — is ignored in favor of the stored or freshly generated identity.
  Oversized input is rejected, never truncated: truncation could collide
  distinct identities. Identifiers are persisted verbatim in the identity
  record and in every retained consent receipt (`actor_identifier` plus the
  decision-time `anonymous_id` snapshot), and the 32-entry consent outbox
  deliberately has no byte budget or failed-write eviction — so before the
  clamp a few oversized identifiers could push those records past Defold's
  ~512 KB `sys.save` cap, persistently failing the outbox write and wedging
  `shutdown()` in `consent_pending`. With the clamp the worst-case outbox
  stays around ~46 KB and identity-record writes stay far under the cap.
  Records written before the clamp existed self-heal at load: an oversized
  persisted anonymous ID is replaced by a fresh identity, and outbox
  receipts carrying oversized identifiers are dropped by the load-time
  sanitizer (fail-safe, like any other malformed entry — such a receipt can
  never be durably rewritten alongside new decisions), so a previously
  wedged install becomes writable again on upgrade.

## v0.9.0 — 2026-07-18 — early alpha

- **Batch ingest now declares the SDK's schema-set revision** — the client
  half of the ingest schema-revision handshake. Every
  `POST {ingest_url}/v1/events:batch` request carries an
  `X-ShardPilot-Schema-Revision` request header with the revision of the
  ingest envelope-schema set this SDK build was provisioned
  against (new module `shardpilot/schema_revision.lua`; the value is a
  public content digest of the service's embedded schema files — not a
  secret — and is re-synced whenever the service's schema set changes).
  The header rides ONLY the events-batch route: the consent, crash, and
  remote-config requests never carry it, and it rides only on batches that
  already passed the consent gate (consent-first semantics unchanged).
  While the server-side handshake mode is `off` (today's default in every
  environment) the header is provably ignored, so emission is inert until
  the service arms `log`/`enforce`. New config knob `schema_revision`:
  default (nil) declares the built-in revision, a non-empty string
  overrides the declared value, `false` or `""` stops declaring — an
  undeclared batch always passes the server's check, in every mode.
  Feature-detect with `shardpilot.supports("schema_revision_declaration")`.
- **`schema_revision_mismatch` 409s are terminal for the batch.** When an
  armed (`enforce`) ingest service rejects a batch with a `409` whose
  `error.code` is `"schema_revision_mismatch"`, the batch takes the
  existing terminal-failure path — dropped, never retried (the server
  sends no `Retry-After`; a retry from the same build can never succeed),
  never retained or spooled for a later launch — and a clear log line
  names the declared revision, the revision the service serves (read from
  the response header when present), and the fix (re-sync the constant or
  set `schema_revision = false`). Discrimination is by `error.code`, never
  by the bare `409` status: the other ingest 409 codes keep their existing
  handling.

## v0.8.1 — 2026-07-18 — early alpha

- **`Retry-After` is now honored on 5xx responses, not only 429.**
  The transport parsed the `Retry-After`
  header on every response but passed it to the client only in the 429
  branch; a retryable 5xx fell back to the client's own full-jitter
  exponential backoff. The ingest service's strict-consent
  mode-unknown/consent-store-outage lane answers a whole-batch
  `503` with `Retry-After: 5`, so post-outage recovery is now paced by the
  server's hint — the deferral (and its persisted spool deadline, 24h
  clamp) works exactly as it already did for 429, on both the events plane
  and the consent-receipt outbox. No behavior change for responses without
  the header.
- **Receipt-before-batch flush ordering pinned.** Within one
  flush cycle the consent-receipt outbox was already handed to the transport
  strictly before the event batch at every dispatch point
  (init/update/flush/shutdown); this ordering is now documented as
  load-bearing and pinned by a regression test. On a strict-enforce
  workspace it shrinks the window in which a post-grant batch
  reaches the server before the grant's `/v1/consent` row exists and is
  terminally suppressed. Sequencing only — the batch never waits on the
  receipt's acknowledgment.
- **Event batches are held until every retained analytics GRANT receipt has
  been handed to the transport.** A grant parked in a server-requested
  Retry-After window or the client's own jittered backoff, queued behind
  another receipt in the serial outbox, or awaiting its first
  post-relaunch dispatch has not been handed over yet — publishing events
  meanwhile would invert the receipt-before-batch ordering, and on a
  strict-enforce workspace those post-grant events reach the server before
  the grant row exists and are terminally suppressed. The gate releases on
  DISPATCH, never acknowledgment: a grant in flight lets the batch follow
  with the receipt's response still pending, an empty event pipeline is
  never gated (a durably retained receipt alone cannot block shutdown
  teardown), and a relaunch needs no persisted window — the retained grant
  re-dispatches at init ahead of any batch the fresh process can publish.

## v0.8.0 — 2026-07-13 — early alpha

- **`buffer_size` default raised from `200` to `1000`** — the cross-SDK
  canonical in-memory queue capacity.
  The Go, Unity, and Unreal SDKs and the platform docs all default the
  bounded event queue to 1000; the Defold SDK now matches, so a burst that
  used to drop at 200 queued events is retained like on every other
  ShardPilot SDK. Explicitly configured `buffer_size` values are unaffected,
  and the queue stays memory-only. The offline spool caps
  (`spool_max_events = 500`, `spool_max_bytes = 262144`) are deliberately
  NOT raised to the Unity/Unreal 2000/1 MiB values: Defold's save-file API
  caps a persisted record at 512 KB, so the spool budget stays clamped at
  384 KB max with the same ~524-bytes-per-event ratio the other SDKs use —
  a documented per-platform adaptation, not drift. As before, a shutdown
  remnant larger than the spool caps surfaces honestly (`spool_evicted`,
  `shutdown()` returning `false` while undelivered events remain).

## v0.7.0 — 2026-07-11 — early alpha

- **Durable consent-receipt outbox: receipts now survive process death and
  retry until acknowledged.** Every explicit `set_consent` decision becomes
  exactly one receipt (the `POST {ingest_url}/v1/consent` payload snapshotted
  at decision time, with its own `idempotency_key`), appended to a new small
  per-app durable record (`consent-outbox`) and delivered **serially, in
  decision order** — so a grant made right after a denial can never settle on
  the server as deny-after-grant. Previously the receipt was retained
  in memory only (lost with the process), only for the no-token-yet and
  Mode B 401 cases, and only the LATEST undelivered decision was kept; any
  other transport failure — a 500, a network error, an offline commit —
  silently lost the receipt. Now:
  - **Delivery failures never throw into game code and never give up on
    transient errors**: a retryable outcome (offline, timeout, `429`, `5xx`,
    a Mode B 401) keeps the receipt at the head of the outbox and retries at
    every dispatch point — init, the update-driven flush cadence, explicit
    `flush()`, and `shutdown()` — honoring a `Retry-After` and otherwise
    backing off exponentially with jitter, on a **consent-plane deferral
    independent of the events plane's** (a denial clears the publish deferral
    but must not unthrottle receipt retries). A successful delivery prunes
    the receipt from the durable record immediately; a failed prune rewrite
    is retried and, if the app dies first, the next launch's re-send is
    de-duplicated server-side on the receipt's `idempotency_key`.
  - **Terminal outcomes are pruned, not replayed forever**: a permanent `4xx`
    — including a Mode A 401, whose static publishable key cannot change —
    drops the receipt (surfaced through the `diagnostics` hook, scope
    `consent`) so the receipts queued behind it still deliver. Under Mode B
    auth, receipts retained under a previous anonymous id are likewise
    dropped at load (`identity_changed`, mirroring the event spool's rule):
    each entry stores its decision-time anon snapshot as retention metadata
    (never sent on the wire), and a token minted for the new identity could
    only replay them into a guaranteed rejection that wedges the trail.
    Mode A re-sends historic actors unchanged.
  - **A failed durable append is surfaced, not silent**: while the receipt is
    still undelivered without a durable copy, `set_consent` returns
    `false, "consent_outbox_persist_failed"` — the decision itself applied
    and delivery still proceeds; the write retries at every dispatch point,
    including `persist()` even when the event spool is disabled
    (`spool_enabled = false`), since the outbox is independent of event
    spooling. A receipt already acknowledged by a synchronous delivery needs
    no durability and reports success.
  - **The outbox is consent-plane ONLY**: it never carries event envelopes,
    and it is **never consent-purged** — unlike the offline event spool, it
    loads and delivers on denied and unknown launches alike, because a
    receipt documents the decision itself (that is its legal purpose; see
    `docs/privacy.md`). An empty outbox still costs a fresh consent-first
    install nothing: no token is minted and zero requests leave the device.
  - **Bounded, no TTL**: at most 32 receipts, oldest evicted first (the
    newest decisions are the operative ones; evictions of undelivered
    receipts are counted in `consent_outbox_evicted` and diagnosed as
    `outbox_overflow`). Only the cap evicts — a FAILED durable write never
    does: it fails the save, the receipts stay in the in-memory mirror
    (still delivering), and the write is retried at every dispatch point, so
    a transient storage failure can never silently drop a receipt while
    reporting success. There is deliberately no age limit — an undelivered
    receipt is retried until acknowledged. A malformed record on disk is
    fail-safe: garbled entries are dropped at load, never sent, never a
    crash, and never a blocker for the well-formed receipts around them.
  - **`shutdown()` no longer waits on a durably retained receipt**: like the
    event spool, a receipt that is safely on disk re-sends on the next
    launch, so teardown completes — and a receipt still in flight at
    teardown settles its own bookkeeping without chaining further requests
    (a torn-down client dispatches nothing). The
    `false, "consent_pending"` contract remains when the receipt could NOT
    be durably captured (no save-file API on the host, or the durable write
    itself failing — tracked and retried via
    `consent_outbox_persist_failed`), and an owed post-delivery prune
    rewrite counts as pending too: a Mode B `set_anonymous_id` rotation
    waits for it (`events_pending`), or the stale on-disk receipt would
    reload at the next launch and replay an old actor under a token minted
    for the new one.
  - New snapshot counters: `consent_outbox_evicted`,
    `consent_outbox_persist_failed`. Durable storage grows from five to
    **six** small bounded per-app records.
- **New consent decision `set_consent("denied_forced_minor")`** — the
  age-gate-forced denial state the age gate's minor mode requires. Analytics-wise it is IDENTICAL to `denied`: events
  drop at enqueue with `consent_denied`, the queue clears, in-flight batches
  are discarded, the durable spool purges fail-closed, samplers reset, and a
  launch that starts with the persisted state purges the spool and transmits
  nothing. The one difference is the receipt: it carries
  `reason = "denied_forced_minor"`, so the backend per-actor gate can tell a
  band-forced denial from a chosen one. In a forced-minor session the sole
  analytics-plane request on the wire is that receipt POST (covered by a
  dedicated test). The state is superseded like any other: a later
  `set_consent(true)`/`set_consent(false)` (the band-correction path)
  applies normally and posts a fresh, reason-less receipt. Any other string
  is still rejected with `invalid_consent`; the `set_consent` parameter is
  now documented as `decision` (`true` | `false` | `"denied_forced_minor"`).
- **New capability discovery: `shardpilot.supports(capability)`** — usable
  before `init()`, returns `true` for `"consent_receipt_outbox"` and
  `"consent_state_denied_forced_minor"`, and `false` for anything unknown on
  older and newer SDKs alike, so a game can feature-detect call shapes that
  are not new functions (the way `crash.set_enabled` presence can be
  checked).
- README/docs updated for the receipt-outbox semantics (`README.md`,
  `docs/privacy.md` — new "Consent-receipt outbox" record section — and
  `docs/events.md`), and release references bumped (version `0.7.0`; latest
  published tag `v0.6.0`).

## v0.6.0 — 2026-07-11 — early alpha

- **BREAKING: consent-first analytics — "unknown" no longer transmits.** The
  analytics pipeline now opens only under an explicit granted decision.
  Previously the default `unknown` consent state was fully open (only an
  explicit denial blocked); now, while consent is `unknown` — a fresh install,
  or an identity record that cannot be read — `track()`, `screen_view()`, and
  `session_start()` return the new distinct error `false, "consent_unknown"`
  and the event is **dropped, not held**: nothing is queued, nothing is
  written to the durable offline spool, `flush()`/`update()`/`persist()` are
  clean no-ops, summary events are not enqueued, no consent receipt is sent,
  and there is **zero analytics wire traffic**. Runtime samples follow the
  same rule: `observe_ping_ms` / `observe_disconnect` / frame sampling are
  dropped at the source while the pipeline is closed, and a denial resets the
  samplers — a `perf_summary`/`network_summary` emitted after a grant can
  never carry pre-consent or denied-period activity. Because dropped means
  dropped,
  no pre-consent data ever exists at rest; `set_consent(true)` opens the
  pipeline for FUTURE events only. Integrations must now call
  `set_consent(true)` (wired to their consent UX) before any events flow — the
  quick start, both README examples, and docs show the sequence.
  - **Only a launch that starts with a persisted grant loads the offline
    spool.** Any init in a non-granted state — denied, unknown, or an
    unreadable identity record — purges the record instead of holding it: a
    spool without an affirmative grant behind it cannot be proven to have
    been written under one (a v0.5 install spooled while `unknown` was still
    open, and an unreadable identity record may have carried a denial whose
    purge is still owed), so its envelopes are dropped rather than re-sent
    under a later grant. The purge fails closed (`spool_purge_pending`) and
    is retried at later dispatch points and at every later non-granted
    launch. `session_end()` and
    `shutdown()` complete their local teardown while consent is unknown with
    the same suppressed-wire posture the denied state already had.
  - A consent-state read failure now **fails closed**, for the wire and for
    data at rest alike: an unreadable identity record resolves to `unknown`,
    which transmits nothing (previously it resolved to `unknown` and
    transmitted everything) and — via the purge rule above — clears the
    offline spool, so possibly pre-revocation envelopes never outlive a lost
    denial.
  - `denied` semantics are unchanged: events drop at enqueue with
    `consent_denied`, the queue clears, in-flight batches are discarded on
    completion, the spool purges fail-closed, and explicit decisions are
    still reported to `POST {ingest_url}/v1/consent` (no receipt is ever sent
    for the undecided state).
  - Remote config remains deliberately **not** consent-gated (configuration
    delivery carries no analytics payload) — unchanged.

- **BREAKING(-ish): crash reporting gains a persisted client-side opt-out and
  fails closed on an unreadable state.** Crash reporting stays **ON by
  default** — it needs no first-run decision — but the crash plane previously
  had no client-side gate at all (suppression was server-side only). New
  facade + instance API:
  - `crash.set_enabled(false)` persists a per-app opt-out (a new one-boolean
    `crash_enabled` settings record stored alongside the pending sidecar) and
    stops **collection**, not just sending: `emit`, `emit_fatal`,
    `capture_previous`, and `resend_pending` all return
    `false, "crash_disabled"`, no report is prepared or written to the
    pending sidecar, the pending backlog is neither loaded nor re-sent (it
    ages out under its ~7-day TTL — enforced by a maintenance read at every
    `init`/`new` even while disabled, so an opted-out install cannot keep
    already-scrubbed crash bodies on disk past the TTL), and the
    previous-session native dump is
    left **unread** — the engine's one-shot store is not consumed, so the
    dump survives for a later enabled launch. The breadcrumb ring is emptied
    at the flip and `record_breadcrumb` refuses new entries while disabled,
    so a report emitted after a re-enable can never carry opt-out-period
    activity. The gate also holds mid-pass:
    a disable landing while a serial resend pass is in flight stops the pass
    before its next dispatch.
  - `crash.is_enabled()` returns the state plus a reason
    (`"opt_out"` / `"settings_read_failed"` / `"not_initialized"`) while
    disabled.
  - **Fail closed on read failure:** an ABSENT settings record (fresh
    install) applies the default — enabled; a record that cannot be READ (a
    thrown `sys.load`, a corrupt file) — or that loads carrying a malformed,
    non-boolean `crash_enabled` — starts the client **disabled** and
    nothing is collected or sent until an explicit `set_enabled(...)`
    persists a readable decision again. `storage.lua` now distinguishes
    absent from failed reads for this record instead of swallowing both into
    "absent", and the in-process settings fallback is seeded only by writes
    that actually persisted — a failed `set_enabled(true)` can never reopen
    a fail-closed client at a later same-process init.
  - A failed durable write at `set_enabled` returns
    `false, "crash_persist_failed"` while the in-memory decision still
    applies for the session (call again to retry), mirroring
    `consent_persist_failed`.
  - The crash opt-out is independent of the analytics consent state: the two
    planes are configured, stored, and gated separately (crash reports carry
    no actor identity and are PII-scrubbed before anything touches disk or
    the wire).

- README release references updated for the bump (version `0.6.0`, latest
  published tag `v0.5.0`), and the instance-API example gained the required
  `set_consent(true)` call alongside the quick start.
- Durable storage grows from four to **five** small bounded per-app records:
  the new crash-reporting settings record joins the identity record, offline
  event spool, pending-crash sidecar, and remote-config cache. Documented in
  `docs/privacy.md` / `docs/crash.md` (new "Opting out" section), and the
  consent-first contract in the README, `docs/events.md`, and
  `docs/configuration.md`.
- This is an early alpha pre-release. The API is unstable and may change before v1.

## v0.5.0 — 2026-07-06 — early alpha

- **Remote config fetch with a durable last-known-good cache and typed
  getters.** A new `remote_config_url` config field enables
  `fetch_remote_config(callback)` — an explicit, game-triggered
  `GET {remote_config_url}/config/v1/{workspace_id}/{environment_id}/{client_id}`
  authenticated with the publishable `api_key` (`client_id` = the persisted
  anonymous ID) — plus typed getters
  (`remote_config_string/number/boolean/value/values/version`) that never
  fail and serve the caller's default until configuration is available.
  `remote_config_version()` reads the `version` from the response wrapper
  only — it is response metadata, never taken from the configuration map.
  - **ETag revalidation and offline fallback.** A `200` serves fresh values
    and overwrites the one bounded per-app cache record; later fetches
    revalidate with `If-None-Match`, and a `304` — or any transient failure
    (offline, `408`, `429`, `5xx`, malformed body) — serves the cached
    snapshot with `from_cache = true`. A `304` also renews the record's
    freshness stamp, in memory and (best-effort) in the durable record: the
    endpoint just confirmed the body as current, so the record outranks
    same-scope records stamped while the request was in flight — though it
    never displaces a fresher record carrying a different body (a `304`
    validates at server handling time, not delivery time). The snapshot
    survives restarts, so an offline launch still gets the last served
    configuration. Responses arriving out of order (two fetches in flight)
    can never roll a newer configuration back or sneak values in after a
    newer fail-closed outcome; a response for an identity rotated away
    mid-flight is dropped; freshness stamps stay monotonic across backward
    wall-clock jumps, so a record being installed can never rank below the
    records it supersedes; and a failed cache write keeps the freshest
    served configuration as the in-process fallback while clearing the
    durable record it superseded (never a fresher one another same-app
    client persisted meanwhile), so neither this process nor a restart can
    revive rolled-back values.
  - **Fail-closed on `401`/`403`; permanent errors never serve the cache.**
    An unauthorized fetch reports `unauthorized` and never serves the cached
    snapshot (a revoked or wrong key must not keep supplying configuration);
    the cache record itself is left untouched for a later authorized
    revalidation. Any other non-transient status (`404`, an unexpected
    redirect, other `4xx`) fails the same way instead of reporting stale
    values as a healthy fetch.
  - **Scope-checked cache.** The record is stamped with the (workspace,
    environment, client, url) scope it was fetched for; any other scope —
    including a rotated anonymous ID — treats it as a miss and overwrites it
    on the next successful fetch.
  - **Auth carve-out.** The remote-config endpoint accepts the publishable
    `api_key` only, so enabling remote config under Mode B requires the
    `api_key` too (`remote_config_api_key_required`) — the one configuration
    where both credentials are valid together (the minted token keeps the
    ingest Bearer; the `api_key` authenticates only the config fetch).
  - Not consent-gated (configuration delivery carries no analytics payload),
    no automatic refresh (every fetch is an explicit call), no experiment
    assignment or exposure events.

- **Write-ahead crash-report durability with byte-identical resend.** Crash
  delivery is no longer fire-once for live reports: EVERY report that reaches
  dispatch — a live `emit_fatal`, a sampled-in `emit`, a previous-session dump
  forward alike — is persisted to the bounded per-app pending sidecar
  **before** its send attempt, holding the exact encoded wire body. An entry
  settles (is removed) only when the server accepts it (2xx, including an
  accepted-but-suppressed report) or rejects it terminally (non-retryable
  4xx); a retryable failure — offline, `429`, `5xx` — keeps it durable, and a
  later launch re-sends the SAME bytes, de-duplicated server-side by the
  stable `crash_id` embedded in the body.
  - **Serial resend with backpressure that survives relaunches.** The resend
    pass (run first by `capture_previous()`, or manually via
    `resend_pending()`) dispatches strictly one report at a time, oldest
    first; a retryable failure stops the whole pass, and a server
    `429 Retry-After` window is stored with the sidecar (clamped to one day,
    spent/absurd values self-clean) so a relaunch inside the window keeps
    waiting it out — surfaced via `snapshot().resend_deferred_until_ms`. An
    accepted send clears the window; a kill mid-pass loses nothing and the
    pass resumes where it left off.
  - **Bounds with fatal-first retention.** At most 8 reports / 64 KB per
    encoded body / 384 KB total (well under the documented 512 KB `sys.save`
    cap). Over a bound, the oldest **non-fatal** reports are evicted before
    any fatal one — a burst of handled errors can never displace a pending
    fatal crash — and the report being saved is never the one evicted. An
    oversized single body is rejected up front without evicting anything;
    entries older than ~7 days are discarded on read.
  - **Durability stays honest.** A failed durable write returns no token and
    falls back to an in-session, memory-only retention (surfaced via
    `snapshot().persist_failed`) that an in-session pass can retry but a
    restart loses; pending entries written by an older build (prepared-report
    tables) are still adopted, re-sent, and settled. New snapshot counters:
    `persisted` / `persist_failed`.


- **Durable offline event spool with resend on next launch.** The analytics
  event queue was memory-only: an app kill lost the unflushed tail, and offline
  play silently dropped events. Undeliverable event envelopes are now persisted
  to a per-app spool and re-sent on a later launch. Envelopes are spooled and
  re-sent **verbatim** — the `event_id`/`event_ts` stamped at `track()` time are
  never rebuilt — so the ingest service de-duplicates a re-send that raced an
  original delivery, and re-sends are safe.
  - **What gets spooled:** a batch whose publish failed for a transient reason
    (network unreachable, timeout, `429`, `5xx` — the same classification that
    already retains a batch for in-process retry, including a Mode B `401`,
    which is retried with a fresh token; a Mode A `401` is terminal and is
    never spooled); the undelivered remnant (queue + in-flight batch) at
    `shutdown()`; and an explicit `persist()` snapshot (see below). Permanent
    `4xx` rejects are **never** spooled — they would fail forever.
  - **Resend:** on init the spool is loaded and re-sent through the normal
    publish machinery — chunked to `batch_size`, before fresh events, honoring
    the same token/consent/`Retry-After`/backoff gates. Entries leave the
    record only after the server acknowledged their batch (2xx) — ack-based
    removal keyed by `event_id`. A permanent `4xx` on a spooled batch also
    removes it (surfaced via the `diagnostics` hook, scope `"spool"`); a
    transient failure keeps it for the next launch. A failed removal rewrite
    keeps the entries marked settled and retries on the flush cadence until
    storage recovers. A `429` `Retry-After` received while a batch is spooled
    is stored with the record (`retry_after_until_ms`): a relaunch inside the
    window waits out the remainder before re-sending, bounded by the same
    24-hour clamp as the in-process deferral. The caps are re-applied to a
    previously persisted record at load, so lowered budgets trim an old
    record (oldest first).
  - **`shutdown()` semantics:** when the final flush cannot deliver and the
    remnant is durably spooled, `shutdown()` now completes the teardown and
    returns `true` (the events are safe on disk; a host retry loop is no
    longer needed for them). Durable capture is strict: on a runtime without
    the save-file API (memory-only fallback), or when the caps evicted part of
    the remnant being captured itself, `shutdown()` keeps the old contract and
    returns `false, err` — and so does a **permanent** rejection during the
    final flush, which drops the batch and leaves nothing to spool (the
    failure surfaces instead of a vacuous clean teardown; a repeated
    `shutdown()` call completes normally since the queue is already clean).
    It still returns `false, "consent_pending"` while
    a consent decision awaits a token — consent receipts are not spooled. With
    `spool_enabled = false` the previous contract is unchanged.
  - **New `persist()`** (instance + singleton): snapshots every undelivered
    event into the spool without sending or tearing down — call it from a
    window focus-lost/iconify listener (the SDK never installs global
    listeners itself; see the README recipe — note the runtime keeps a single
    window listener, so add the branch to your existing one). Later
    acknowledged delivery removes the snapshot entries. Reports
    `false, "spool_persist_failed"` when the snapshot was not durably and
    fully captured (same strictness as `shutdown()`).
  - **Consent & identity:** a persisted "denied" decision clears the spool at
    load without sending — the purge runs unconditionally, so a record that
    cannot even be read is still cleared; `set_consent(false)` at runtime
    also purges it.
    Denied actors never have events on disk. If the durable purge itself
    fails, `set_consent(false)` returns `false, "spool_purge_failed"` and the
    spool goes fail-closed (nothing appended, loaded, or re-sent) while the
    purge is retried automatically at later dispatch points and at the next
    launch; a failed init-time purge (persisted denial or disabled spool)
    behaves the same. Revocation cleanup completes before a new grant takes
    effect: `set_consent(true)` retries an owed purge first and is not
    applied while it keeps failing (`false, "spool_purge_failed"`; the
    persisted decision stays denied), so a relaunch can never replay the
    pre-revocation record under a granted decision. Under Mode B auth, an init-time
    `anonymous_id` override drops spooled envelopes carrying the previous
    identity at load — the minted token binds the current identity, so
    re-sending them would be rejected — surfaced via `diagnostics`
    (scope `"spool"`, code `identity_changed`); Mode A re-sends
    historic-identity envelopes unchanged.
  - **Bounds:** new config knobs `spool_enabled` (default `true`),
    `spool_max_events` (default `500`), and `spool_max_bytes` (default
    `262144`, max `393216` — headroom under the documented 512 KB save-file
    cap). Over a cap the OLDEST entries are evicted first. The byte bound uses
    the JSON-encoded length when the runtime provides an encoder, else a
    conservative per-field estimate. Setting `spool_enabled = false` also
    deletes any previously persisted spool record at the next init.
  - **Safety:** a corrupted or garbled spool record is discarded and the
    client starts clean — the spool never errors into game code. The spool
    stores only the envelope tables that were already bound for the wire —
    never tokens — under the same per-app namespace as the identity record
    (file `"spool"`), with the same in-memory fallback outside Defold. This is
    consistent across our SDKs.
- `snapshot()` gains `spooled`, `spool_resent`, `spool_evicted`, and
  `spool_persist_failed` counters.
- Mode B anonymous-ID rotation now also waits for pending spooled work
  (`events_pending`), since spooled envelopes carry their historic
  `anonymous_id` snapshot.
- This is an early alpha pre-release. The API is unstable and may change before v1.

## v0.4.0 — 2026-07-06 — early alpha

- Adds **crash reporting** as a separate `require "shardpilot.crash"`
  module. Crash reports
  are sent — one per crash — to a **dedicated** crash ingest endpoint
  `POST {crash_ingest_url}/api/v1/crashes/ingest` with a `crash:write` API key as
  the `Bearer`, carrying the crash report JSON body. A crash is
  **never** wrapped as a `mobile_crash` analytics event on `/v1/events:batch`. The
  crash client has its own config (`crash_ingest_url`, `crash_api_key`, `app_id`,
  `crash_source`, `sample_every`, …), independent of the analytics client.
- Stamps the component-slug **`source`** on every crash report,
  configured via `crash_source` (mirroring how the analytics `source` is
  configured), defaulting to empty/bare-app, and validated as the slug
  `^[a-z0-9][a-z0-9-]{0,62}$` (≤63 chars) before the wire. A per-report `source`
  overrides the configured default.
- **Fatal crashes are never sampled.** `emit_fatal` (and the dump-forward path)
  bypass the sampler entirely; only non-fatal `emit` is subject to `sample_every`
  / a custom `sampler`.
- **Surfaces the ingest response and server backpressure.** `snapshot()` now reports
  `suppressed` (crashes the server accepted but did NOT store because the actor withheld
  consent — counted apart from `accepted`), `last_warning` (the most recent non-fatal
  server processing notice), and `last_retry_after` (the most recent server-instructed
  `Retry-After`, in whole seconds, from a `429`/`503` — previously the `503` value was
  dropped); the diagnostics hook also receives `retry_after`. The response body was
  previously discarded; it is now parsed best-effort (a `2xx` with an unparseable body is
  still an accepted crash) and only when the runtime exposes `json.decode`.
- **PII scrubbing:** every caller-populated
  string is stripped of emails, `player_`/`user_`/`customer_`/`device_`
  raw-identifier prefixes (both a bare id like `user_4242` and one embedded in
  free-form text like `failed for user_4242`, while ordinary prose such as
  `user_id is null` is preserved), IPv4/IPv6 literals, and JWT-shaped dotted
  tokens. A
  frame `function` from the trusted native-dump path is scrubbed as a code symbol
  (a package-qualified name survives; an embedded email/IP still blanks it); a
  manual caller's frame `function` gets the full content scrub. The native crash
  **trace text** (`raw_text`) is scrubbed as code (it is full of scoped/dotted
  symbols like `Player::Update` and `java.lang.RuntimeException`), so a frame-less
  fatal reported only as a trace is not blanked over a code symbol and dropped — a
  real email/IP/token inside it is still removed. The app
  version/build are scrubbed with a version-aware rule so a dotted version such as
  `1.2.3.4` is kept rather than mistaken for an IP, and the operator-set `app_id`
  is treated as product scope (a slug like `user_app`/`customer_portal` is kept,
  not mistaken for a raw actor id). A
  `context.session_id` carrying disallowed identifier material rejects the whole
  report. Free-text fields also have the username segment of a user-home path
  (`/Users/<name>/`, `/home/<name>/`, `C:\Users\<name>\`) replaced with
  `<redacted>`, preserving the rest of the path. Crash state is held **in memory**,
  except a small bounded per-app sidecar that retains a previous-session dump
  report when its send fails for a temporary (retryable) reason, so it can be
  resent on a later launch; that entry is cleared on success or terminal rejection.
- **Auto-capture** of a previous-session **native** crash via Defold's built-in
  `crash` module: `crash.capture_previous()` reads `crash.load_previous()` on next
  launch and forwards a native crash event (`instruction_addr` frames + a module
  map, signal-derived exception type, OS sys-fields) as a fatal report. Because a
  native engine crash is unrecoverable in Lua, the model is
  **load-on-next-launch**; limits (no per-frame module attribution, no debug IDs,
  no breadcrumbs from the dead session, platform dependence) are documented in
  [`docs/crash.md`](docs/crash.md). Because the native dump is one-shot
  (consumed when it is read), a previous-session report whose send fails for a
  **temporary** reason (offline, rate-limited, or a server error) is persisted to a
  small per-app sidecar and resent on the next `capture_previous()` rather than
  being lost; the queue is bounded (count + size) and a terminal rejection is not
  retried. The sidecar uses the same guarded persistence as the identity record,
  so a host without durable storage falls back to in-memory for the process.
- Adds a manual emit API (`emit`, `emit_fatal`), a breadcrumb ring
  (`record_breadcrumb`, bounded to 50), a `diagnostics` hook + `snapshot()` for
  per-report outcomes, and both singleton and instance (`crash.new`) APIs.
- **Config is validated up front** at `crash.init` / `crash.new`: an `app_id` that
  carries PII/secret content, or a `platform` that is neither configured nor
  auto-detectable on the current runtime, fails initialization with a clear error
  (`invalid_app_id`, `platform_required`) instead of returning a client whose every
  later report would be dropped.
- This is an early alpha pre-release. The API is unstable and may change before v1.

## v0.3.0 — 2026-07-06 — early alpha

- Dual-mode ingest auth. The SDK now supports BOTH:
  - Mode B (existing): an async `token_provider` that yields a per-tenant
    ingest JWT (refresh, expiry-lead, 401-retry, in-flight race guard).
  - Mode A (new): a non-secret publishable `api_key` (the `sp_ingest_...`
    key, safe to embed client-side) used directly as the `Bearer` credential
    with no token round-trip. Configure `api_key` instead of `token_provider`.
  Mode is selected by presence: a configured `token_provider` takes effect
  (Mode B); otherwise the `api_key` is the standing Bearer (Mode A). Exactly
  one auth source is required — configuring both is rejected with
  `auth_mode_conflict`, configuring neither with `auth_required`.
- `anonymous_id` is ALWAYS sent on the wire for every source (client and
  service) in both auth modes; the server requires it.
- `track()` now lazily opens a session (synthesizing `session_id`) for
  non-backend sources, so events tracked before `session_start()` carry the
  `session_id` the server requires instead of being whole-batch rejected.
- Adds `get_anonymous_id()` (instance + singleton) so the host can read the
  persisted anonymous ID and hand it to its own backend at JWT-mint time. The
  SDK guarantees consistency — it sends, on the wire, the same anonymous ID it
  returns — but does not itself verify the backend's `bind_anon`.
- This is an early alpha pre-release. The API is unstable and may change before v1.

## v0.2.0 — 2026-07-06 — early alpha

- BREAKING: built-in helpers emit canonical wire event names. `session_start()`
  emits `app.session_started` and `screen_view(...)` emits `app.screen_view`.
  Helper API names are unchanged.
- Generates a UUIDv7 anonymous ID on first init and persists it through
  `sys.get_save_file("shardpilot.<workspace_id>.<app_id>", "identity")`
  (segments sanitized) with `sys.save`/`sys.load`, degrading gracefully to
  in-memory state when the Defold `sys` API is unavailable. The record is
  namespaced per configured app so two games on the same device never share
  an anonymous ID or consent decision.
- Adds `set_consent(analytics_granted)` with tri-state consent
  {unknown, granted, denied} persisted next to the anonymous ID. Denied drops
  events at enqueue, clears the pending queue, and discards in-flight batches
  on completion instead of retrying them. Explicit decisions are reported
  fire-and-forget to `POST {ingest_url}/v1/consent` over the same
  authenticated transport as the events batch; a decision made before an auth
  token is available is retained and sent at the next dispatch point.
- Parses the per-event status array in a `202` events-batch response
  (`{ accepted, rejected, duplicates, events:[{event_id, status, code, message}] }`)
  instead of assuming a `202` means full per-event success. Aggregate counters
  are kept on the snapshot and each non-accepted outcome
  (`observed`, `duplicate`, `rejected`, `suppressed_no_consent`) is surfaced
  through the new optional `diagnostics` config hook and `snapshot()`
  (`observed`, `suppressed`, `last_event_issue`), so integrators learn when
  their events are unregistered, blocked, or consent-suppressed. A `duplicate`
  is terminal and is never re-sent.
- Honors `429` backpressure: reads the `Retry-After` response header (whole
  seconds) and defers the next publish attempt by at least that long
  (clamped to a sane upper bound), retaining the batch. When the header is
  absent on a transient failure, falls back to exponential backoff with full
  jitter; a successful publish resets the backoff. A `401` still refreshes the
  token and retries immediately.
- Parses the `{ error: { code, message, details:[{field, code, message}] } }`
  envelope on a non-2xx response and surfaces `error.code` plus the detail
  codes via the `diagnostics` hook and `last_error`, instead of reporting only
  the bare HTTP status. No token material is included in the surfaced issue.
- This is an early alpha pre-release. The API is unstable and may change before v1.

## v0.1.1 — 2026-05-23 — early alpha

- Documentation re-cut. CHANGELOG and README cleaned up; library surface unchanged from v0.1.0.
- Defold dependency URL updated to recommend the v0.1.1 archive.
- This is an early alpha pre-release. The API is unstable and may change before v1.

## v0.1.0 — 2026-05-23 — early alpha

- Provides a pure Lua Defold library source SDK under `shardpilot/`.
- Includes Defold `game.project` library metadata with `shardpilot` as the include directory.
- Supports singleton and instance APIs for identity, sessions, screen views, custom events, updates, flush, and shutdown.
- Sends app-first batched event payloads to `{ingest_url}/v1/events:batch` without legacy public SDK fields.
- Keeps token and queue state in memory only, with Lua tests and static library checks.
- This is an early alpha pre-release. The API is unstable and may change before v1.
