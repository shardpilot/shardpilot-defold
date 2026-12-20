# Contributor instructions

- Keep Git fixture configuration in private temporary files with scoped cleanup.
  Preserve `GIT_CONFIG_NOSYSTEM=1` where it is set.

- Native context stays default-off; preserve byte-exact native payload controls.
  Read snapshots from the captured dump, bind scope/app, clear before lifecycle
  transitions and never borrow the restarting client's identity or build.
  Record a granted link before writing IDs; unlink before every clear; attach only listed links.

- Keep SDK code compatible with Lua 5.1 and LuaJIT.
- Build Bob's fixture in a private directory and derive its dependency URL from the job's bound loopback socket.
- Keep all checked release pins aligned; release notes must state the server enablement prerequisite for non-objection recording.
- Keep non-objection snapshots separate from consent and policy authority. Assert the vendored contract profile and decoded goldens; local locale validation is structural, with registry membership decided by the server.
- Consent advisory references are detached host data, never SDK authority or cache. Preserve validation and every strict fallback field.
- Keep dispatch deadlines effective on asynchronous and synchronous HTTP bridges.
  Check time again after acquiring a token. Retain unsent events and answer each
  bounded flush callback once.
- For delivery changes, run every `test/test_*.lua` suite under Lua 5.1, LuaJIT
  and Lua 5.4, plus the library, version and public-surface checks in `scripts/`.
- For delivery changes, update the configuration guide and `CHANGELOG.md`.
  Record the README and contributor wording in `change-notes/` for the next rollup.
- Keep Windows executable and PDB identity bound to the crashed session.
  Without the extra option preserve snapshot bytes and field 26 ownership.
- Keep the default Lua dependency pure. For Play, run the SDK suite on all
  three Lua runtimes and `test/play/run.sh` with a JDK. Require a live choice
  and grant receipt before a read. Service callbacks only report readiness.
- Test purchase references on each runtime with offline retention, final
  consent checks, callback reentrancy and late replies. Keep checkout
  independent of consent retries.
- For feedback test stable operation IDs, withdrawal, identity changes,
  duplicate answers and offline retries on all three runtimes. Keep the
  seven allowed themes and reject other input before invoking the callback.
- Test both age-band members with multibyte text, Unicode whitespace and
  malformed input. Preserve other byte bounds and the strict default.
  The hint never selects a policy.
- For Promotions preserve relaunch, interrupted-write and byte-budget tests.
  Fill the queue and snapshot buffer together. Check a single counter update,
  timestamp order across sessions and cancellation on withdrawal.
- Client teardown must fence remote-config responses before cache writes or callbacks.
- Reserve app storage ownership before persistence. Release it on completed teardown,
  failed construction and collection; keep external-writer freshness tests effective.
- Preserve host-call order through experiment retries. Key fences must retain
  plane-wide authority; older per-key refusals, closures and age-gated installs
  must preserve synthetic exemptions during pending declarations.
- A later adult declaration fences the experiment's older fetches; its own
  `age_ineligible` answer still withdraws.
- Bounded flushes own exact call-built summary IDs, including terminal refusals.
- Emit withdrawal diagnostics after state changes; host hooks can fetch or close.
- Closing clients keep experiment housekeeping but start no assignment revalidation,
  including mismatch corrections and grammar retries; do not remint while closing.
- Adopt all cap retirements before diagnostics, even when durable history is evicted.
- Apply mismatch correction compares the occurrence's version, variant and assignment key.
- Schedule cap-history pruning for newly adopted keys; retain unchanged live keys.
- System-information probes must request ignore_secure; preserve protected fallbacks.
- Retry spent withdrawal-debt clears after purge; new debt cancels old clear authority.
- Failed deadline-only spool rewrites stay owed at flush, persist and shutdown.
- Drive boot-diagnostic reentrancy cases with current records and configuration warnings.
- Build platform-replay fixtures through the current client persistence path.
- Build crash replay fixtures through capture; keep fresh encoding failures settled.
- Keep current identifier-boundary and receipt-write controls when trimming old fixtures.
- Require serving pins on every assignment reply and cached entry; reject subjectless caches and treat scope-less numeric clear markers as unreadable.
- Enforce consent-outbox capacity at append; preserve held and failed-write behavior for removal and retry.
- Require receipt kind and anonymous snapshot on restore; preserve unaccounted-trail holds, actor checks and malformed-sequence fallback.
- Require the values-object wrapper on remote-config replies and cache reads; keep empty objects valid and wrapper metadata separate from config keys.
- Keep non-objection recording bounded, with token-provider precedence and anonymous-only publishable-key actors. Preserve identity fences even when an unverified user change leaves that anonymous actor unchanged. Admit only future ordinary analytics after ACK; keep consent unknown and special consumers grant-only. Stamp each event at creation; basis events stay memory-only through later grants, retries, owed re-queues and shutdown, with a fresh host call required after relaunch; preserve bounded shutdown drain and stale-callback fences.
- Treat a non-objection 401 as terminal without a token provider; keep token-provider refresh-and-retry controls.
- Shutdown may retire undurable non-objection records with an explicit diagnostic; preserve denial receipts and exercise the actual shutdown method with and without its retirement call.
- Preserve Android record-kind, scope separation, relaunch and bounded-filename scenes.
- Never edit `test/conformance/v1/`: re-vendor the whole directory, update `source.json`, and run `scripts/check_conformance_pack.py` and `test/test_conformance.lua`. Review every new `UNSUPPORTED` reason or expected-class exception.
- Keep consent-policy fixture notices aligned with the published disclaimer.
- Keep activity clocks separate from event stamps. Passive telemetry and window
  signals cannot renew or open a session. An owed start and its triggering
  track need room for both events.
