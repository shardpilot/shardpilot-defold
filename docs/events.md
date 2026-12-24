# Events

Ordinary events have used canonical scope keys since `v0.13.0` and
require an updated ingest consumer. The selected event version is unchanged.

All events use app-first ShardPilot ingest fields:

- `event_id`
- `schema_version`
- `event_name`
- `source`
- `event_ts`
- `workspace_key`
- `app_key`
- `environment_key`
- `session_id`
- `session_sequence`
- `platform`
- `app_version`
- `app_build`
- `props` (omitted from new envelopes when empty or absent)
- `context`

Do not use legacy public SDK fields: `project_id`, `game_id`, `env`,
`event_ts_server`, `event_seq_session`, or top-level `build_version`.

Built-in helpers enqueue (wire `event_name`, with the helper in parentheses
where it differs):

- `app.screen_view` (from `screen_view()` with automatic `previous_screen_name`)
- `app.feature_used` (from `feature_used()`)
- `tutorial_start`, `tutorial_step_complete`, `tutorial_complete`,
  `tutorial_skip` (v1; from `start_tutorial()` and `:step()`, `:complete()`,
  `:skip()`)
- `level_start`, `level_complete`, `level_fail` (from the existing typed
  progression verbs `track_level_start()`, `track_level_complete()`,
  `track_level_fail()`)
- `ad_impression_revenue` (from `track_ad_impression_revenue()`)
- `app.session_started` (from the `session_start()` helper)
- `app.session_ended` (from the `session_end()` helper)
- `perf_summary`
- `network_summary`

The optional `shardpilot.gameplay` module additionally enqueues:

- `progression_start`, `progression_end` (v1 from a game client, v2 from a
  backend source; from `gameplay.start_progression()` /
  `gameplay.restore_progression()`, `:finish(result, options)`, and `:reopen()`)
- `economy_tx` (v3 from a game client with `count` aggregation, v2 from a
  backend source; from `gameplay.earn()` / `gameplay.spend()`)

Every name on this list is registered in the platform's schema registry, as
measured on 2026-08-29. Ingest refuses an event name with no registered schema
**per event**: inside the `202` it is `rejected` with `schema_not_found`, and
the events batched alongside it are stored. Only a batch in which every event is
unregistered is a whole-batch `400`. Either way the event produces no fact, so
this list being accurate is not documentation hygiene.

## Reserved names

Public `track()` refuses SDK-owned and runtime-only names with
`false, "reserved_event_name"`: `experiment_exposure`, `experiment_outcome`,
`governed_action_result`, `app_runtime_ping`, `monitor_evaluation_recorded`,
`llm_usage`, `support_assistant_feedback`, `ad_impression_revenue`,
`session_started` and `session_ended`.

Matching trims ASCII whitespace, removes exactly one leading `app.`, then
compares case-sensitively. Empty or ASCII-whitespace-only names return
`false, "event_name_required"`. Each name refusal increments `dropped` once,
sets `last_error`, and reaches neither the queue, spool nor transport. Shutdown
and consent refusals take precedence. Admitted names use the same ASCII trim
on the wire; Unicode whitespace is preserved.

Use `session_start()` / `session_end()`, `track_ad_impression_revenue()` and
the experiment methods for their owned events. These typed producers retain
their existing behavior. Ordinary names, including `app.screen_view`,
`level_start`, `level_complete`, `level_fail`, `perf_summary`, `network_summary`,
`purchase` and `economy_tx`, remain available to `track()`. Local admission does
not guarantee acceptance by the server schema.

## Event schema version

`track(name, props, context, options)` takes an optional fourth argument, an
options table. Its one key, `schema_version`, selects the version of the
event's contract:

```lua
-- "boss_defeated" stands for one of your own events whose tracking plan
-- registers schema version 2.
shardpilot.track("boss_defeated", { boss_id = "golem" }, nil, { schema_version = 2 })
```

- Without options, or with `schema_version` absent, the event uses version `1`.
- A present value must be an integer from `1` through `65535`. It is sent as
  the event's top-level `schema_version`, a JSON integer.
- Anything else is refused with `false, "schema_version_invalid"`: a value of
  another type or outside that range, a fraction, a non-finite number, an
  options value that is not a table, or a key other than `schema_version`.
  Nothing is coerced or replaced with the default. The refusal counts one drop
  and sets `last_error`. It comes after the shutdown, consent and name checks,
  and before any session or queue effect.
- Only the table's own entries count. A value inherited through `__index` is
  not an option, and `__pairs` does not hide a key.
- The selected version is copied when `track()` accepts the event. It stays
  with that event through retries and the offline spool.
- Events in one batch may carry different versions.
- The typed producers (`screen_view`, the level and ad-revenue verbs, session
  events, summaries) keep version `1`, and sealed experiment facts keep version
  `2`. None of them takes the option.

The service decides whether the version exists for that event. An unregistered
or inactive version comes back as that event's own verdict
(`schema_version_rejected` or `schema_inactive`). The SDK does not retry with
another version. Detect the option with
`shardpilot.supports("event_schema_version")`.

## Event size

Each newly admitted analytics event must fit in **2,048 bytes** of complete,
uncompressed JSON; exactly 2,048 is allowed. Envelope fields, context, UTF-8
bytes, escaped characters and sealed-fact bytes all count. Only whitespace
outside the JSON element is excluded; interior whitespace still counts.

An oversized event returns `false, "event_too_large"` before queueing, records
one local refusal, and leaves valid queued neighbours available for delivery.
This also applies to typed/session events, summaries and sealed experiment
facts. Missing or failed JSON encoding returns `json_unavailable` or
`json_encode_failed` locally. Automatic session transitions wait until the
triggering event passes this precheck. Refusal accounting follows the producer's
retention rule: lifecycle obligations and failed durable-copy attempts remain
owed; experiment facts retain failures except terminal oversize; summaries retain
only queue pressure. A retained attempt is not counted as dropped, including
validation and encoding failures. Retirement counts the loss once.
Previously persisted envelopes are not rewritten.

## Session end reasons

**New in `v0.11.0`:** `session_end([reason])`, on a client or the module singleton,
preserves a non-empty string reason. An absent, empty or non-string reason uses
`session_end`. With no session open, the call emits nothing and opens nothing;
a second end is also a no-op. `shutdown()` uses `app_final`, including a retry
after queue pressure, and takes no reason. Both methods resolve
an already-expired background pause first, emitting one `idle_timeout` end at
its deadline and opening no replacement. End events require no duration prop,
and are suppressed unless analytics consent is granted.

## Core `screen_view`, `feature_used`, `start_tutorial` and optional Gameplay Layer (`shardpilot.gameplay`)

The core SDK keeps `screen_view(name, props)` (`app.screen_view` v1 with
automatic `previous_screen_name`), `feature_used(key, props)`
(`app.feature_used` v1), and `start_tutorial(id, { resumed, props })`
(`tutorial_start`, `tutorial_step_complete` with studio-given `index`,
`tutorial_complete`, `tutorial_skip` v1) domain-neutral.

Games can require `shardpilot.gameplay` (verified against
`conformance/gameplay-v1.json`) for:

- **Progressions**: `gameplay.start_progression(kind, name, options)` (`kind` in
  `[a-z_]` 1..40, no digits; optional `index`, `attempt`, `mode`, real `uuid`,
  `parent`, `props`), `gameplay.current_progression(kind, name)`, and
  `gameplay.restore_progression(id, kind, name, options)` return SDK-owned
  progression objects (never `nil`: refused calls return a refused object with
  its error code). Progressions measure active foreground duration excluding
  background pauses from `on_window_event`, finish via
  `:finish(result, { score, reason, duration_ms, props })` (`success`,
  `failure`, `draw`, `abandoned`, or `ended`), and support `:reopen()` to
  continue the same try (carrying `continues` on the later `progression_end`).
- **Consent**: an object that was started before the answer and is still open when
  the answer allows it (a grant, or a non-objection declaration) sends its start
  with `late = true`, in the session that the game opens next, with
  `session_start()` or with any event. So `set_consent(true)` followed by
  `session_start()` is one visit. When no session opens for a minute, the start
  opens one; so do a pause, `flush()`, `persist()`, a sign-in after a grant and an event
  of the object itself. A sign-in ends a declaration, and the start waits for the next
  answer. Objects ended before the answer are never sent;
  consent denial empties open objects and drops pending resource buckets.
  An object held through a denial, or started, restored or resumed under one,
  answers `false, "consent_denied"` for good, also after a later grant, and so
  does an `earn()`, a `spend()` or a new progression that names it. A tutorial
  step before the answer is not sent, but it counts: the next step is timed from
  it, and `skip()` names it as the last one.
- **Resources**: `gameplay.earn()` and `gameplay.spend()` accept positive finite
  floating-point amounts (including idle scales such as `1.5e33`). The texts of
  all these calls have at most 128 characters. On a game
  client, calls without own `props` aggregate by direction, resource, reason,
  item, and progression and emit `economy_tx` v3 (with summed `amount`, `count`
  omitted when `1`, and last `balance_after`) once per minute, at progression
  finish, before background, and on clean shutdown; calls with own `props` emit
  standalone, and so do calls whose sum could outgrow the
  [event size](#event-size). At most 64 distinct resource buckets wait at once; a call that
  would open a 65th bucket returns `false, "queue_full"` without storing it,
  while existing buckets keep folding (two same-key sums exceeding `1e308` stay
  two separate buckets within the 64-bucket limit). Backend sources emit
  `economy_tx` v2.
- **Refusals**: apart from the consent rules above, a refused `finish()`,
  `step()`, `complete()` or `skip()` changes nothing, whatever its code
  (`queue_full`, `event_too_large`, `shutdown`): the object stays open with its
  clock running, and the call can be made again.
- **Background and `persist()`**: in the background the phone may end the game at
  any moment, so an accepted resource, progression or tutorial call leaves at once and is
  written to the durable spool. It belongs to the paused session, however long the pause lasts, and its
  time is never after the end of that session. A pause and `persist()` close the
  open sums and write them, with the sums and starts that wait, for the next launch.
  What was written is sent as it was written. With `spool_enabled = false`, or when
  the disk refuses, all that waits is in memory only, and `persist()` says so.
  `flush()` delivers events: an open sum is not one yet.
- **Full queue**: accepted sums wait for room and go out when there is some; so
  do the starts of `start_progression()` and `start_tutorial()`, late ones
  included, whose calls answer `"queue_full"` and give a working object. A start
  goes out as it was called, with those props and that time, or with the time of a
  later event of its session that went ahead (a late one has the time at which its
  session opened), and whatever names its object (an end, a step, a
  resource call, a child) follows it. As many starts wait as the queue holds
  events, and at least 1000; one past that gives an object that refuses. What
  waits leaves a tenth of the queue to new calls, so it does not keep the end of
  another round out. While the queue is full, a frame builds nothing for what
  waits.
- **Sessions**: an accepted `earn()` or `spend()` opens or renews the session at
  its call, as an event does. Its sum belongs to that session, with the time of
  the last call in it or of a later event that went ahead, and leaves ahead of the
  session end. If only the end finds
  a place, the sum goes out later, still in the old session. The same holds for a
  start that waits. Neither opens a session to be delivered; what found no open
  session at its call belongs to the next one.
- **Another player or a new answer**: before `identify()`,
  `set_anonymous_id()` or `set_consent(true)` takes effect, the SDK sends what
  the queue has room for. A start that still waits is then dropped, counted once
  in `dropped`, and never sent under the new player or answer; its object goes
  on. A sum that still waits is kept and goes out for the player it was taken
  from. A denial, or the end of the non-objection declaration it was accepted
  under, drops it. With a `token_provider`, `identify()` refuses with
  `events_pending` while starts or sums of another signed-in player are not out;
  flush and call it again.
- **Close**: `shutdown()` sends the starts and sums that wait before it ends the
  session; see [Shutdown](configuration.md#shutdown).
- **Custom props**: keys beginning with `sp_` are refused, and typed keys always
  win over custom props.

### What an answer means

Each call returns `ok, err`, or an object and `err`; an object that refuses says why with `:is_refused()` and `:error()`, and
`:is_ended()`, `:elapsed_ms()` and, for a progression, `:continues()` read its state.
An accepted call is sent. A refused call changed nothing.

| `err` | Meaning |
| --- | --- |
| `consent_pending` | No answer yet. `start_tutorial()` and `start_progression()` still give an object that works. Everything else is not kept. |
| `consent_denied` | The player said no. An object that was open then refuses for good, also after a later yes. |
| `queue_full` | The queue has no room, or 64 sums wait already. A start waits by itself; make any other call again later. |
| `event_too_large` | The event would be over 2,048 bytes: shorten the names or the props. |
| `reserved_prop_prefix`, `invalid_props` | A key begins with `sp_`, or the props cannot be read. |
| `invalid_...` | The named argument is unusable, such as `invalid_kind` for a kind with a digit, or `invalid_amount` for an amount that is not above 0. |
| `already_ended`, `not_ended` | A second end without `:reopen()`, or a `:reopen()` of one that is open. |
| `source_not_client` | `screen_view()`, `feature_used()` and tutorials are for a game client, not for a `backend` source. |
| `shutdown`, `client_not_initialized` | The client is closed or closing, or `init` has not run. |

`earn()` and `spend()` know a progression by its object. An ID that you pass instead is
taken as it is, also one of an object that a denial emptied.

### Custom events and summaries

All existing helpers (`track_level_start`, `track_level_complete`,
`track_level_fail`, `track_ad_impression_revenue`) and arbitrary custom events
via `track()` remain unchanged.

`perf_summary` aggregates frame samples from `update(dt)` and uses
`avg_fps`, `p50_frame_time_ms`, `p95_frame_time_ms`, `max_frame_time_ms`,
`frames_sampled`, and `duration_ms`.

`network_summary` aggregates `observe_ping_ms(ms)` and
`observe_disconnect(reason)` using `avg_ping_ms`, `p50_ping_ms`,
`p95_ping_ms`, `max_ping_ms`, `ping_sample_count`, `disconnect_count`, and
`transport`.

Game-specific event names should be sent through the generic `track()` call
from your own integration code; they are not hardcoded SDK core behavior.

Ordinary analytics, including `track_ad_impression_revenue()`, require an
analytics grant or a [non-objection declaration](privacy.md#non-objection-recording).
Events taken under a declaration wait until the service has recorded it, and
nothing is sent before. Consent stays `unknown`. A different declaration or a
refusal discards what waits. Experiments require an explicit grant.

Without either basis, tracking drops the event and returns
`false, "consent_unknown"`. After `set_consent(false)` or
`set_consent("denied_forced_minor")`, it returns `false, "consent_denied"`.
Frame, ping and disconnect samples also stop while admission is closed.
Denial resets the samplers. Consent receipts use a separate durable outbox
and can still reach `/v1/consent` while analytics is closed.

## Offline durability

Every event carries a stable `event_id` stamped at `track()` time. When a
batch cannot be delivered for a transient reason (network unreachable,
timeout, `429`, `5xx`), or undelivered events remain at `shutdown()`, or the
host calls `persist()`, the already-built envelopes are written to a durable
per-app spool and re-sent — verbatim, never re-stamped — on a later launch,
before fresh events. Because the `event_id` survives the round trip, the
ingest service de-duplicates a re-send that raced an original delivery, so a
spooled event is counted once even if both copies arrive.

Spooled entries are removed only after the server acknowledges their batch
(2xx), keyed by `event_id`; a permanent `4xx` also removes them (they would
fail forever) and surfaces through the `diagnostics` hook. A failed removal
rewrite keeps the entries marked settled and retries on the flush cadence
until storage recovers. Permanent rejects
are never spooled in the first place. The spool is bounded
(`spool_max_events` / `spool_max_bytes`, oldest evicted first — the caps are
re-applied to an old record at load), honors the
consent decision (a denial clears it; a failed purge leaves the spool
fail-closed and is retried), and is disabled with
`spool_enabled = false` (which also deletes a previously persisted record at
init). A `429` `Retry-After` received while a batch is spooled is stored with
the record: a relaunch inside the window waits out the remainder before
re-sending. Durable capture is strict: when the runtime has no save-file API,
or
the caps evicted part of the remnant being captured, `shutdown()`/`persist()`
report `spool_persist_failed` instead of claiming durability. A config
`anonymous_id` override that replaces a different persisted identity boots a
fresh identity — consent `unknown`, spool purged at init (see
[`docs/privacy.md`](privacy.md)). Within a restored grant, Mode B auth drops
spooled envelopes whose anonymous id no longer matches the client's at load
(diagnostics code `identity_changed`); Mode A
re-sends historic identities unchanged. See the README's "Offline
durability" section for the window-listener recipe and
[`docs/configuration.md`](configuration.md) for the knobs.
