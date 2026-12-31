# Crash reporting

The ShardPilot Defold SDK reports crashes to a **dedicated crash ingest
endpoint**, separate from analytics events. A crash report is **never** wrapped
as a `mobile_crash` analytics event — it is a crash report JSON body, sent to:

```
POST {crash_url}/api/v1/crashes/ingest
Authorization: Bearer <crash:write API key>
Content-Type: application/json
```

The module lives under `shardpilot/crash/` and is loaded with
`require "shardpilot.crash"`. It has its own client, config, and ingest URL,
independent of the analytics client.

## Configuration

Unknown keys, including misspelled options or analytics-only options, are refused
with `unknown_config_key` before any storage or HTTP work. `crash.new()` returns
`nil, code`; `crash.init()` returns `false, code` and keeps its previous client.
`crash_component` is the only component setting.

Constructors capture the table's raw entries once before validation or host
hooks. Metatable-provided fields are absent; use explicit table entries for
required options. Later changes to the caller's table do not change the captured
configuration. Function options retain their normal callback behavior.

```lua
local crash = require "shardpilot.crash"

crash.init({
  crash_url = "https://crashes.example.com", -- crash ingest base URL
  crash_key    = "sp_crash_...",                -- a crash:write API key
  app_key           = "app-example",                  -- must match the key's app scope
  app_version      = "1.4.2",
  app_build        = "4201",
  crash_component  = "game-client",                  -- component slug (optional)
  -- crash_sample_every      = 1,   -- every-Nth NON-fatal is sent (deterministic counter; fatal always sent)
  -- crash_session_max_reports = 100, -- admitted NON-fatal reports per client (at least 1)
  -- crash_http_timeout_seconds = 30,
  -- sampler = function(event) return true end,       -- custom NON-fatal sampler
  -- diagnostics = function(issue) ... end,            -- per-report failure hook
  -- previous_crash_capture_enabled = false,   -- keep the manual capture_previous() flow
  -- crash_hooks_enabled = true, -- opt-in Lua script-error auto-capture (dark by default)
})
```

| Key | Required | Meaning |
| --- | --- | --- |
| `crash_url` | yes | The crash ingest **base** URL (no path/query/fragment). `https` is required outside loopback. The `/api/v1/crashes/ingest` route is appended by the SDK. |
| `crash_key` | yes | A `crash:write` API key, used directly as the `Bearer` credential. |
| `app_key` | yes | App/project scope; must match the API key's app scope. A product slug such as `user_app` or `customer_portal` is fine; a value carrying real PII (an email, an IP, a token, a digit-bearing raw actor id) fails `crash.init` with `invalid_app_key`. |
| `app_version`, `app_build` | no | Defaults for live reports. A native dump keeps the crashed session's build. When the version is omitted, native capture reads `project.version`. |
| `native_snapshot_enabled`, `native_snapshot_scope` | no | Default-off [capture-time context](#optional-capture-time-context); scope is required when enabled. |
| `native_engine_debug_id` | no | Windows PDB GUID and age from the shipped engine, as 33–40 hexadecimal characters. Requires capture-time context. |
| `platform` | no | One of `windows`, `macos`, `linux`, `android`, `ios`, `tvos`, `web`, `ps4`, `ps5`, `xbox`, `switch` or `other`. Auto-detected from `sys.get_sys_info`; an unrecognized system is `other`. A configured value is folded through the same table as analytics (`Mac` is `macos`, `html5` is `web`); one it cannot map is sent as `other` and reported once as `{ scope = "config", status = "ignored", code = "platform_unmapped" }`. A per-report `platform` is folded the same way and falls back to the configured one; a module's `platform` that cannot be mapped is omitted, so the module takes the crash's own. A crash client is never refused for its platform. |
| `crash_component` | no | Component slug (see below); no fallback configuration alias. |
| `crash_sample_every` | no | Every-Nth sampling for **non-fatal** reports (default 1, every report). Above 1, a deterministic per-process counter transmits calls N, 2N, 3N, … — the first N−1 non-fatals of a process are always dropped, so a process emitting fewer than N non-fatals in its lifetime reports none. Set `0` to disable non-fatal reports, including the custom sampler. Fatal reports are **never** sampled. |
| `crash_session_max_reports` | no | Admitted **non-fatal** reports per crash client, from `init` to `shutdown` (default 100; an integer of at least 1, so it cannot be removed). It counts after sampling: a sampled-out report spends none, and a report over the cap is dropped and counted as `session_capped` in `snapshot()`. Fatal reports are **never** capped. |
| `crash_http_timeout_seconds` | no | Per-request timeout (default 30). |
| `sampler` | no | A custom `function(event) -> boolean` for non-fatal reports when `crash_sample_every` is positive. Zero disables non-fatals before this callback; fatal reports bypass it. |
| `diagnostics` | no | A hook invoked with `{ scope, status, code, retryable, response }` when a report is rejected or unauthorized. |
| `anonymous_id` | no | The pseudonymous actor key a report is attributed to — a `function` resolved per report (pass `shardpilot.get_anonymous_id` to track the analytics id, including later rotations) or a fixed string. Absent means reports carry no actor key, as before. See [Attributing crashes to a player](#attributing-crashes-to-a-player). |
| `session_id` | no | The session a crash happened in; same `function`-or-string shape. `shardpilot.get_session_id` returns `nil` until a session opens, which is handled. |
| `previous_crash_capture_enabled` | no | **Default `true`**: `crash.init` itself forwards the previous-session native dump and runs one resend pass — no manual `capture_previous()` call needed. Set `false` to keep the manual flow (e.g. to defer the network work past your loading screen). Instance clients built with `crash.new` are unaffected either way — they always use the manual call. |
| `crash_hooks_enabled` | no | **Default `false` (dark)** — opt-in Lua script-error auto-capture. When `true`, the SDK installs a [`sys.set_error_handler`](https://defold.com/ref/stable/sys/#sys.set_error_handler) handler — at construction while crash reporting is enabled, or at the `set_enabled(true)` that re-enables it (an opted-out or fail-closed boot leaves the game's handler slot untouched; a runtime opt-out after install leaves the SDK's handler in place as a guaranteed no-op, since the sys API cannot restore a previous handler) — that forwards each unhandled script error as a **fatal** `lua_error` report (message → `exception.reason`, traceback → `raw_text`, source → context), capped at **10 reports per session** so a per-frame error loop cannot flood the ingest door. Defold has a **single** process-wide error-handler slot: opting in replaces any handler the game installed (and a later `sys.set_error_handler` by game code replaces the SDK's). Keep this off and call `emit_fatal` from your own handler if you need both. |

### The `component` slug

`crash_component` is the **component slug** within the app: the game client vs each
backend service, so a multi-repo product attributes crashes per component under
one app id. A nonempty slug is stamped on every report as the root `component` key and is part of the server-side
crash group key.

This mirrors how the analytics SDK's `source` is configured (a config field
defaulted onto every event), but the **value space is different**: the crash
`component` is a lowercase DNS-style slug — `^[a-z0-9][a-z0-9-]{0,62}$`, max 63
chars — **not** the analytics `client` / `server` / `backend` enum.

- Omit it (or set `""`) for a **bare app** with no component dimension — the
  field is then absent from the wire.
- A per-report `source` (passed in the event table) overrides the configured
  default.
- The slug is validated **before** it reaches the wire; an invalid value is
  rejected.

Whitespace around `crash_component` is trimmed. An invalid nonblank value is
rejected; an empty value omits the component. The event-table `source` override
remains supported, but its wire key is `component`.

Pending reports replay their exact encoded body. The stored component, nested
keys and crash ID remain unchanged.

## Reporting status

Initialize the crash singleton for the same app before starting analytics
sessions. A session records `props.crash_reporting` as `off` when the singleton
is absent, disabled or for another app. If your policy disables crash
reporting, leave the singleton uninitialized or disable it before the next
engine tick. Separate instances created with `crash.new` do not set this field.

When enabled, the singleton schedules an asynchronous
`GET /api/v1/crashes/ready?app_key=…` with the crash bearer on the next
engine tick. It sends no report or player identifier. A 204 response or a
successful upload sets `on`. A permanent refusal of the app, address or key
sets `failed`. An offline device, timeout or temporary server error leaves
the result unknown until a later launch or a conclusive upload.
A session that starts while the result is unknown omits the field.
An answer never rewrites an earlier session.

A result lasts seven days for the same app, endpoint, crash key and app
version. The cache stores a digest of the configuration, the result and
the check time. It contains no bearer or player data.

## Manual emit

Build an event table and emit it. `emit` is subject to sampling; `emit_fatal` is
**always** sent.

```lua
crash.emit_fatal({
  exception = { type = "lua_error", reason = tostring(err) },
  threads = {
    {
      id = "main",
      crashed = true,
      frames = {
        { ["function"] = "game.update", file = "game/update.lua", line = 42 },
      },
    },
  },
})
```

Two frame shapes are accepted:

- **Pre-symbolicated** — a frame with a `function` (and optional `file`/`line`),
  no native module/address. This is the natural shape for a Lua-level error. No
  `modules` are required.
- **Native** — a frame with an `instruction_addr` (`0x…` hex), resolved
  server-side against a `modules` map. At least one module must be present; a
  per-frame module reference is optional (the server records `module_missing`
  when it cannot attribute an address).

### Breadcrumbs

```lua
crash.record_breadcrumb("menu.open")
```

Up to 50 most-recent breadcrumbs are attached to the next report (a bounded
ring; the oldest are dropped on overflow). Names are scrubbed and must match
`^[A-Za-z][A-Za-z0-9_.:-]{0,127}$`; a name carrying disallowed content is
dropped.

## Fatal reports are never sampled

A fatal crash is reported **every time**, regardless of `crash_sample_every` or a
custom `sampler` — `emit_fatal` (and the dump-forward path) bypass the sampler
entirely. Only `emit` (non-fatal) is sampled, and the default sampler is
**deterministic, not probabilistic**: a per-process counter transmits every
Nth call (every call at the default `1`; the 10th, 20th, … at `10`), so the
first N−1 non-fatals of any process are always dropped. A sampled-out `emit` looks exactly like a sent
one at the call site. `crash_sample_every = 0` disables every non-fatal report
before the custom `sampler` runs. At a positive rate, a custom `sampler`
(e.g. `function() return true end`) can admit every non-fatal.

**New in `v0.11.0`:** newly captured reports carry SDK-stamped `fatal` on the wire.
An admitted non-fatal report also carries `non_fatal_sample_one_in` when the
default counter's rate is an integer from 1 through 1,000,000. Custom samplers,
including those that throw and keep the report, leave the rate unknown and omit
that field; rates outside the representable range are omitted too. Caller
event fields cannot supply either annotation. Both are serialized at capture,
so retries preserve the original decision even after configuration changes.
Older spooled bodies replay unchanged and carry no inferred annotations.

## Opting out

Crash reporting is **on by default** — it exists to keep the game working and
needs no first-run decision — with a persisted, per-app opt-out:

```lua
crash.set_enabled(false)        -- persists the opt-out (per app)
local on, reason = crash.is_enabled()
crash.set_enabled(true)         -- back to the default
```

- **Disabling stops collection, not just sending.** While disabled, `emit`,
  `emit_fatal`, `capture_previous`, and `resend_pending` all return
  `false, "crash_disabled"`; no report is prepared, nothing is written to the
  pending sidecar, and the previous-session native dump is left **unread**
  (reading it would consume the engine's one-shot store — it stays available
  for a later enabled launch). The breadcrumb ring is emptied at the flip and
  `record_breadcrumb` refuses new entries while disabled — retained
  breadcrumbs would otherwise attach to the first report after a re-enable.
  The already-persisted pending backlog is
  neither loaded nor re-sent; it stays on disk under its ~7-day TTL — which a
  disabled client still enforces with a maintenance read at every
  `init`/`new` (expired entries are pruned from disk while the opt-out
  holds) — and
  re-sends only if crash reporting is re-enabled within that window.
- **The decision persists across launches** in a small per-app settings
  record (`crash_enabled`), stored alongside the pending sidecar. A new
  client for the same app honors it at `init`/`new` time.
- **A read failure fails closed.** An ABSENT record (a fresh install) applies
  the default — enabled. A record that cannot be READ (a thrown `sys.load`, a
  corrupt file) — or that loads carrying a malformed, non-boolean
  `crash_enabled` — is a different thing: the player may have opted out, so
  the
  client starts **disabled** and sends nothing; `is_enabled()` then returns
  `false, "settings_read_failed"`. A later explicit `set_enabled(...)`
  rewrites the record and recovers the client (a `set_enabled` whose durable
  write FAILED never seeds the in-process fallback, so a fail-closed state
  cannot be reopened by an unpersisted decision).
- **A failed persist is surfaced.** `set_enabled` applies the decision in
  memory for this session either way; when the durable write fails it returns
  `false, "crash_persist_failed"` — call it again to retry, otherwise the
  decision can be lost on restart.
- The opt-out is independent of the analytics consent state: the two planes
  are configured, stored, and gated separately.

## Auto-capture: previous-session native crash dump

**A native engine crash in Defold (SIGSEGV/SIGABRT) is not recoverable in
Lua** — the process is already dead, so there is no in-process hook to run.
Defold instead writes a native crash dump to
disk through its built-in [`crash`](https://defold.com/ref/stable/crash/)
module, which the **next launch** reads.

The Defold auto-capture model is therefore **load-on-next-launch**, and it is
**automatic from `crash.init`**: init forwards a prior-session
native crash itself, so plain boot wiring is just

```lua
function init(self)
  crash.init({ ... }) -- auto-forwards a prior-session native crash, if any
end
```

Set `previous_crash_capture_enabled = false` to keep the manual flow instead —
`crash.capture_previous()` then works exactly as before (and is what
`crash.new` instance clients always use). The boot auto-capture is
best-effort (it can never fail `init`) and honors the persisted opt-out: on a
disabled client the one-shot dump stays **unread**, so a later re-enable can
still forward it.

`capture_previous()` (what the boot auto-capture runs):

1. Calls `crash.load_previous()` (one-shot — the dump is removed from disk on a
   successful load).
2. Reads the backtrace (`crash.get_backtrace`), module list
   (`crash.get_modules`), signal (`crash.get_signum`), and OS sys-fields, and
   builds a **native** crash event: `instruction_addr` frames + a `modules`
   map. The prepared report is persisted **write-ahead** (see *Durability*
   below) and QUEUED as a fatal report (never sampled) behind any older
   pending backlog.
3. Runs **one serial resend pass** covering the older backlog and the
   just-queued dump, oldest first — crash reports get the first shot at the
   network, before the host typically starts analytics traffic, and one
   report at a time so server backpressure can stop the pass. (When there is
   no new dump, the pass still runs for the pending backlog.)

Return value: `(true, true)` when a dump was found and durably queued for the
pass, `(true, false)` when there was no dump, `(false, err)` on a forward
failure.

### Which build crashed

Reserve field **25** of the [Defold crash user fields](https://defold.com/ref/stable/crash-lua/) for the SDK. When crash reporting is enabled, initialization writes one build stamp containing the app key, optional scope, version, build and, where available on Android, the LuaJIT process ABI. It carries no player or session identifier. Initialize the crash client early and keep one owner per engine. Disabling reporting or shutting down clears the stamp.

After an app update, native replay uses the build recorded in the dump. A crash before initialization, an older dump without a stamp, an unreadable field or a different app or scope leaves the build unknown. The next launch cannot supply missing values. A stamp fits in 255 bytes. The SDK omits oversized values and drops the build number first if the pair does not fit.

For Android, upload each unstripped engine library with the version that shipped it. For example, run `shardpilot symbols upload --platform android --channel release --app-version 1.2.3 lib/arm64-v8a/libgame.so` using an app-scoped upload key. A split APK can identify its ABI by name. A base APK needs the ABI of the crashed process.

### Optional capture-time context

`native_snapshot_enabled = true` opts into native dump context. It defaults to false;
with no identity on native reports. Linux reports omit the kernel version. Also set
`native_snapshot_scope` to a stable, non-secret workspace/environment identifier.
Scope and app keys must be 1–96 ASCII letters, digits, dots, underscores, colons or
hyphens. Never put credentials in this field. Replays from another scope or app
remain unlinked. The captured app version/build replace the sending launch's values;
missing, malformed or interrupted snapshots do not inherit the sending build.

After an explicit analytics grant, call:

```lua
crash.set_native_context({ consent = "granted", anonymous_id = anonymous_id,
  session_id = session_id })
```

Call `crash.set_native_context(nil)` **before** withdrawing consent or changing
identity/scope; submit fresh granted context after a session or identity change.
Before the player has chosen, call `crash.set_native_context({ consent = "unknown" })`.
After denial, pass `{ consent = "denied" }` or `{ consent = "denied_forced_minor" }`
as appropriate. These snapshots retain the reason for omitting identity without
storing either ID. A clear with `nil` carries no consent evidence. Non-objection
is not a grant.
This is the host's synchronous lifecycle responsibility: Lua cannot query consent
inside a fatal native crash. The dump contains the last successfully submitted
context, so a host that does not refresh it can leave stale identifiers. Existing
live-report identity getters are independent and still need the host's consent gate.

Supplying `native_engine_debug_id` also reserves field **26** for the exact Windows executable identity. It is saved when the scoped snapshot is written. On the next launch the SDK uses the captured value only for the identified engine executable. Leave field 26 available to the SDK on builds that enable this option. Without the option, the SDK does not write that slot.

The SDK reserves engine user fields **27–31** (255 bytes each), clears before writing
and commits its marker last. Reserve those slots exclusively; one opted-in client
may own them per process. Disable and shutdown clear them; re-enable starts without
identifiers. Finish shutdown before replacing an opted-in client. IDs are scrubbed;
oversized IDs and build fields are omitted, never truncated. Unreadable dump context
is omitted. Write failures are returned by
`set_native_context`; an unsupported engine returns
`native_snapshot_unavailable` while ordinary crash reporting stays available.
Native capture still depends on the platform dump writer. These extra values can
be persisted in the engine dump and the crash retry sidecar; enable only with the
corresponding host disclosure and lifecycle integration.

Granted identifiers are linked. Before writing them, the SDK records a random link
token in a small per-app durable list (the last four tokens) and appends that token
to its marker; a refresh reuses the token. Every revocation (non-granted context,
`set_enabled(false)` or `shutdown()`) removes the token before clearing the fields.
The next launch attaches identifiers only when the dump's token is in the list it
reads then; an absent or unreadable list attaches none, while the captured version
and build still apply. A grant whose save-file write of the token fails is written
without identifiers and returns `native_snapshot_persist_failed`; a later granted
call tries again. If both the durable store
and the engine fail when identifiers are revoked, the revocation cannot be recorded
and the next native report can still carry the previous identifiers. The list is
read only from durable storage, never from memory: without a usable save-file path
(no save-file API, or none resolves), a grant succeeds and keeps its token in
memory only, so native reports carry no identifiers; crash delivery is unchanged.

### Limits of native dump forwarding

- **No per-frame module attribution.** The engine exposes a flat backtrace and a
  separate module list; frames carry an address but no module reference. The
  server resolves each address against the module map (recording
  `module_missing` where it cannot disambiguate).
- **Engine identity.** The SDK recognizes the standard engine basenames. On Windows it also recognizes a uniquely identifiable bundled `.exe` when the dump lists no standard engine name. An ambiguous list of executables keeps their individual basenames. Module names and fallback debug IDs use only the last path component.
- **Matching symbols.** A scoped snapshot can identify the Windows executable by its exact PDB GUID and age. Otherwise the engine uses `dmengine-<engine sha1>` from the dump, falling back to the engine info when the dump omits the hash. That hash identifies the Defold revision. Two native-extension builds from the same revision can have different symbols. Other modules use the basename fallback.
- **Windows exception type.** Defold uses the same numeric placeholder for an explicitly requested dump and an unhandled exception. The SDK reports it as `native_crash`. The dump alone does not distinguish the cause.
- **No breadcrumbs from the dead session.** Breadcrumbs recorded before a native
  crash are lost with the process; only the next session's breadcrumbs attach to
  manual reports.
- **A dump with a backtrace but no module map is dropped** — it is not
  symbolicatable and would be an unresolvable report.
- **Platform-dependent.** Capture depends on the native dump writer being
  available on the platform/build. Where it is not, manual `emit` / `emit_fatal`
  still work.

### Windows crashes before the first snapshot

A startup crash can happen before the game runs Lua. With native snapshots
enabled and a Windows PDB ID configured, the SDK may send a probable build
for symbol lookup. This requires empty snapshot fields, one matching
executable and an engine hash recorded in the dump that matches the current
engine. A missing or different hash, partial snapshot or unreadable fields
leave the build unknown. A captured snapshot takes precedence.

The optional `app.derived_build` holds the reporting build's `debug_id` and,
when available, its scrubbed `version`. The module retains the engine ID.
A game update between the crash and the next launch can keep the same
engine but change the executable. Treat the resulting names and version as
an estimate. The hint never fills the crash's version, build ID, release
version, player ID or session ID.

### Publish matching Windows symbols from CI

1. Build the release engine with its actual native extensions, architecture and compiler settings. When bundling with Bob, request `--with-symbols`. Retain the exact bundled executable and its matching `dmengine.pdb` as private CI artifacts. Exclude the PDB and symbol files from the game distribution.
2. Generate a Breakpad `.sym` from that pair with your Windows symbol tool. Verify the executable references the same PDB GUID and age. The fourth field on the `.sym` file's `MODULE` line is its debug ID. Supply that value to `native_engine_debug_id` during crash client initialization, with `native_snapshot_enabled = true` and a stable `native_snapshot_scope`. If packaging runs again to embed this value, verify the final executable still matches the PDB.
3. Set `SHARDPILOT_SYMBOLS_KEY` via your CI secret store and upload the verified symbol file:

   ```sh
   shardpilot symbols upload --platform windows --channel release ./out/game.sym
   ```

   The service reads the ID from the Breakpad header. A PDB upload on a service with PDB conversion enabled instead takes `--format pdb --debug-id "$PDB_DEBUG_ID"` and the matching PDB file. Verify the upload receipt against the build's ID. Keep the generated symbols private.

## Opt-in script-error auto-capture

`crash_hooks_enabled = true` (default **false** — dark) installs a
[`sys.set_error_handler`](https://defold.com/ref/stable/sys/#sys.set_error_handler)
handler at client construction while crash reporting is ENABLED (an opted-out
boot defers the install to the `set_enabled(true)` that re-enables reporting,
so the game's single handler slot is never replaced for an opted-out player;
a runtime opt-out after install leaves the SDK handler as a guaranteed no-op
— the sys API cannot restore a previous handler). Each unhandled Lua script error is forwarded
as a **fatal** report shaped like the manual-emit contract: `exception.type
= "lua_error"`, the error message as `exception.reason`, the traceback as
`raw_text` (scrubbed server-shape like every free-text field), and the
handler's `source` string as a context entry. The handler:

- respects the opt-out exactly like every collection point (a disabled client
  collects nothing),
- is capped at **10 reports per session** — fatal reports bypass sampling, so
  the cap is the only brake on a per-frame error loop,
- never raises back into the engine's error path (everything is pcall-guarded).

Defold exposes **one** process-wide error-handler slot, so opting in replaces
any handler the game installed. If you need your own handler, keep this flag
off and call `emit_fatal` from it yourself — the flow documented before
script-error auto-capture existed.

## Durability: the pending-crash sidecar

Every report that reaches dispatch — a live `emit_fatal`, a sampled-in
`emit`, a dump forward alike — is persisted **write-ahead** to a small,
bounded per-app sidecar (a `sys.save` file) **before** its send attempt: the
process may die during the send, the network may be down, and a dump-sourced
report is a consumed one-shot with no other copy. What is stored is the exact
**encoded wire body** (already PII-scrubbed; auth material is never part of
the body), so a later resend is **byte-identical** to the original attempt and
the crash ingest service de-duplicates it by the stable `crash_id` embedded in
the body.

- **Settlement.** An entry is removed as soon as its send is **accepted**
  (2xx — including an accepted-but-suppressed report) or **terminally
  rejected** (a non-retryable 4xx that would fail forever). A retryable
  failure — offline, `408`, `429`, `5xx`, or HTTP `400`/`404` with the exact parsed
  `error.code` `kind_not_enabled` — leaves it persisted. The disabled-kind
  exception applies only to crash ingest. Bare/unknown-code refusals, malformed
  bodies and message text containing that name keep ordinary status handling.
  Retention preserves the original body, crash ID, kind and clocks.
- **Resend: one at a time, oldest first.** `capture_previous()` (and a manual
  `resend_pending()`) runs a serial pass: the next report is dispatched only
  from the previous one's settlement, so a `429`/`Retry-After` stops the whole
  pass instead of racing every pending report into backpressure. Delivered
  reports leave the sidecar as the pass advances — an app kill mid-pass loses
  nothing and a partial delivery resumes on the next launch. A server
  `Retry-After` is stored with the sidecar (clamped to one day; a spent or
  absurd stored deadline self-cleans) so the backpressure window survives a
  relaunch; while it holds, the pass defers and the deadline is surfaced via
  `snapshot().resend_deferred_until_ms`. Delta-seconds and HTTP-date values
  are supported. Retry-After is a floor, capped at 24 hours. Without a hint,
  host-driven retries wait for jittered exponential backoff: at least one
  second, with a ceiling doubling from one to 60 seconds. This local deadline
  also gates memory-only recovery if storage fails; only the server floor is
  persisted. Both memory and disk use the same deadline plausibility rule:
  expired deadlines or deadlines beyond their source's bound after clock
  rollback are discarded (60 seconds local, 24 hours server). A plausible
  server floor remains effective even if the local deadline is discarded.
  No timer or background loop is created.
  A current accepted send clears pacing; an older acceptance cannot erase a
  newer failure's window. Non-fatal live reports join the paced backlog; fatal
  live sends retain their existing immediate-attempt behavior. Opt-out, purge
  and retention limits still apply.
- A `429` with the error code `crash_monthly_quota_fatal_reserve` (the rest of
  the monthly quota is kept for fatal reports) holds only non-fatal reports for
  its `Retry-After`: the pass skips them and still sends fatal ones, and an
  accepted fatal send does not end that window. Its deadline is surfaced as
  `snapshot().resend_deferred_until_ms`.
- **Bounds.** At most **8 reports**, each at most **64 KB** encoded, at most
  **384 KB** total (Defold documents a 512 KB `sys.save` cap; the budget stays
  well under it). When a bound is exceeded the oldest **non-fatal** reports
  are evicted first; the oldest **fatal** report is evicted only to admit
  another FATAL one — a sidecar full of fatal reports REJECTS a non-fatal
  newcomer outright (it falls to the session-only memory retention) rather
  than displacing a fatal crash, and the report being saved is never the one
  evicted. A report whose body alone exceeds the per-record cap is rejected
  up front without evicting anything. Entries older than about seven days
  are discarded on read (a local retention limit).
- **Durable means durable.** `save` returns a removable token only when the
  entry is confirmed written to the durable store. When the durable write
  fails outright (quota, no `sys` API), the report is retained **in memory
  only** for the session — surfaced via `snapshot().persist_failed` — and an
  in-session resend pass can still retry it, but it does **not** survive a
  process restart. Memory fallback is a degradation, never counted as
  durability.
- **Honest limits.** The write-ahead persist runs on the emitting thread at
  emit time; a native engine crash (SIGSEGV) never reaches Lua at all, so live
  emits cannot cover it — that path is covered by the engine's own dump plus
  the next-launch forward above, whose prepared report is persisted before its
  first send. A death inside the small window between `crash.load_previous()`
  consuming the dump and the write-ahead persist landing loses that report —
  the dump is one-shot by engine design.

## Attributing crashes to a player

By default a crash report says *what* broke but not *who* it happened to. That
is enough to group and rank crashes, but not enough to answer the question a
reliability dashboard exists to answer — **what share of players never crashed** —
because that needs the crashed players to be identifiable within the active
population. It also means a crash cannot be matched to that player's diagnostics
opt-out, and cannot be removed by a per-player deletion request.

Pass `anonymous_id` to give reports an actor key. If you already use the
analytics SDK, read its current decision in the callback. The SDK resolves the
callback on each report, so it picks up changes of identity.

```lua
local shardpilot = require "shardpilot.sdk"
local crash = require "shardpilot.crash"

crash.init({
    crash_url = "https://crash.example.com",
    crash_key = "<crash:write key>",
    app_key = "your-app-key",
    anonymous_id = function()
        if shardpilot.get_consent_state() == "granted" then
            return shardpilot.get_anonymous_id()
        end
        return nil, "no_analytics_consent"
    end,
    session_id = function()
        if shardpilot.get_consent_state() == "granted" then
            return shardpilot.get_session_id()
        end
    end,
})
```

If your game leaves out the actor because the player has not agreed to
analytics, return `nil, "no_analytics_consent"` from the crash client's
`anonymous_id` callback. Omit the session ID as well. The current report
then includes `"identity_withheld":"no_analytics_consent"`. Use plain
`nil` for a missing ID when the reason is unknown.

The explicit reason also suppresses the session ID. A failed callback or a
report with an ID carries no such reason. For a previous launch, only an
opted-in native snapshot with the decision recorded at capture can provide the
reason. Setting the field on an event has no effect.
The callback describes a choice your game already applied. It does not
change analytics consent or enable crash collection.

Use the **same** id your analytics client uses, or crashes and players will not
join. A plain string works too, for a host that has one fixed id:
`anonymous_id = "install-abc123"`.

Details worth knowing:

- **The value is hashed server-side.** The raw id is not stored on the crash
  record; it is turned into a keyed digest that is also what diagnostics consent
  and deletion requests key on.
- **A raw account id is never sent.** Crash ingest authenticates with an API
  key, so there is no verified signed-in subject — an account id asserted by the
  client is unverified and is never used as the actor key. There is deliberately
  no option to send one.
- **A malformed value drops the field, not the report.** Free text, an email, an
  IP, a JWT, any `user_`/`player_`/`customer_`/`device_`-prefixed id (with or
  without digits — `user_alice` as well as `user_4242`), or anything over 512
  bytes is discarded and the crash still ships. A getter that throws is caught
  for the same reason: it is your code running while the process is already
  dying.
- **By default a previous-session crash carries no actor key.** The dump forwarded on the
  next launch describes a process that died earlier; the id available now belongs
  to whoever is playing now, which after a rotation is a different person.
  Stamping it would mis-key both consent and deletion, so that report stays
  device-scoped and anonymous. Opted-in [native context](#optional-capture-time-context)
  restores only the captured, explicitly granted identifiers, never these getters.

## Privacy

Every caller-populated string is PII-scrubbed before the wire (matching the Go
SDK rules): no emails, no `player_` / `user_` / `customer_` / `device_`
raw-identifier prefixes, no IPv4/IPv6 literals, and no JWT-shaped dotted tokens.
A frame `function` is a code symbol whether it comes from the native dump path or
a manual caller's frame, so it is always scrubbed as a symbol: a package-qualified
or dotted name (`game.player.update`, `java.lang.RuntimeException`) survives, while
an embedded email/IP, a digit-bearing raw identifier, or a real token still blanks
it. Free-text fields (an exception reason, raw crash text, a breadcrumb message)
get the full, aggressive content scrub instead. A
`context.session_id` carrying disallowed identifier material rejects the whole
report. The `source` slug is scrubbed like any other identifier. Free-text fields
(such as an exception reason, raw crash text, or a breadcrumb message) also have
the username segment of a user-home path (`/Users/<name>/`, `/home/<name>/`,
`C:\Users\<name>\`) replaced with `<redacted>`, keeping the rest of the file path
useful without leaking the OS account name.

The only crash state that leaves memory is the pending-crash sidecar described
under *Durability* — the exact already-scrubbed wire body of a report whose
delivery has not been confirmed yet (the same bytes that go to the server —
nothing rawer, no credentials), local to the device, bounded in count and
size, discarded after about seven days, and removed as soon as the report is
accepted or terminally rejected — plus the one-boolean settings record
described under *Opting out* (the persisted `crash_enabled` decision, nothing
else).

Crash reports carry an actor identity **only when you configure one** (see
*Attributing crashes to a player* below). Two rules are unchanged and remain
absolute: `session_id` / `anonymous_id` / `user_id` / `device_id`-style keys are
still stripped from the `device`, `context`, and `metadata` maps you supply — a
raw identifier can never reach the wire through a free-form map — and a raw
**account** id is never sent at all. When you configure no identity, the report
is exactly what it was before: device-scoped and anonymous, with no actor field.

What the configured key is: a pseudonymous per-install id, hashed server-side
into a keyed digest. The raw value is not stored on the crash record. The
pending-crash sidecar holds the already-scrubbed wire body, so it carries the
same field and nothing rawer.

While crash reporting is disabled no report is collected at all, and an
unreadable opt-out record disables it fail-closed.
