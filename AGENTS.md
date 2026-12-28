# AGENTS.md — ShardPilot Defold SDK

## What this repository is and is not

Public pure-Lua Defold SDK (`shardpilot-defold`) for ShardPilot analytics, crash reporting, Remote Config, opt-in Promotions, optional gameplay helpers, and optional Play install referrer integration (`optional/play_install/`).
**Not here:** native dependencies in the default Lua library, private infrastructure or internal tracking identifiers, or server-side backend credentials.

## Map: where a change of X goes

- **Public Lua API & core client:** `shardpilot/sdk.lua`, `shardpilot/client.lua`, `shardpilot/version.lua`, `shardpilot/clock.lua`, `shardpilot/storage.lua`, `shardpilot/retry_after.lua`.
- **Internal lifecycle & tutorials:** `shardpilot/internal/{lifecycle,tutorial}.lua`.
- **Optional gameplay layer & conformance:** `shardpilot/gameplay.lua`, `conformance/gameplay-v1.json`, `test/test_gameplay.lua`.
- **Consent, non-objection & crash reporting:** `shardpilot/non_objection_recording.lua`, `shardpilot/crash/`, `test/golden/`, `test/fixtures/crash/`.
- **Promotions & optional Google Play extension:** `shardpilot/promotions_*.lua`, `shardpilot/play_*.lua`, `optional/play_install/`, `test/play/run.sh`.
- **Lua test suites, benchmarks & wire conformance:** `test/test_*.lua`, `test/bench_*.lua`, `test/conformance/v1/`, `test/bob-harness/`.
- **Release, surface & build scripts (protected by `gate-integrity`):** `scripts/` (`check_library.sh`, `check_versions.sh`, `check_public_surface.sh`, `check_conformance_pack.py`, `ci_bob_build.sh`, `ci_play_install_build.sh`).
- **Docs & customer skills (keep):** `README.md`, `docs/` (`sdk-reference.md`, `configuration.md`, `privacy.md`, `crash.md`, `events.md`, `release.md`), `.claude/skills/connect-a-game/SKILL.md` (copied from developer docs), `.claude/skills/shardpilot-defold-integration/SKILL.md`.

## Commands that work today

Run from the repository root (Defold embeds Lua 5.1 / LuaJIT; Lua 5.4 is an extra CI check):

- **Static syntax, library & version checks:** `bash -n scripts/*.sh`, `./scripts/check_library.sh`, `./scripts/check_versions.sh`, `python3 scripts/check_conformance_pack.py`.
- **Static & gate unit tests:** `python3 scripts/test_library_files.py`, `python3 scripts/test_library_wire.py`, `python3 scripts/test_gate_integrity.py`, `python3 scripts/test_bob_dependency.py`.
- **Focused Lua suite:** `lua5.1 test/test_<name>.lua` (also run under `luajit` and `lua5.4` when installed; CI runs every `test/test_*.lua` plus `python3 scripts/check_consent_advisory.py <interp>`).
- **Play extension & benchmarks:** `test/play/run.sh` (requires JDK), `<interp> test/bench_sdk.lua`, `<interp> test/bench_spool_append.lua`.
- **Hosted CI-only checks:** `secret-scan` (gitleaks), `gate-integrity`, `public-surface` + `surface-ratchet-controls`, `bob-build` (OpenJDK 25 + Xvfb), `play-install-build` (Defold build server `1.14.0`/`1.14.2` Android/iOS).

## Rules the code does not show

- **Keep the repository public-safe:** Never commit internal tracking IDs, private repo/service names, or real credentials in code, docs, commits, or pull requests (`public-surface` and `gitleaks` run on every push and PR).
- **Keep core SDK pure Lua 5.1 + LuaJIT compatible:** Default `shardpilot/` modules must have zero native dependencies; native Android/iOS code belongs under `optional/play_install/`.
- **Do not modify `scripts/` in feature or doc PRs:** The `gate-integrity` CI job intentionally fails whenever a PR alters `scripts/` (gate changes land separately with explicit review).
- **Preserve `README.md` checked anchors and regions:** Keep the three wire-endpoint lines (`scripts/check_library.sh`), the exact version/tag/archive lines (`scripts/check_versions.sh`), and `<!-- doc-region: ... -->` markers on every fenced Lua block (`test/test_documented_regions.lua`).
- **Use the SDK clock helpers for every deadline and wait:** In-memory waits follow `clock.follow` (`shift_times(back)`); persisted waits save their write time and read via `clock.saved_wait(end_ms, saved_ms)`; server times use `clock.server_ms` (never compare directly with the device clock). Events expire 7 days after intake and by nothing else; no disk write stands before a request; decisions never predate `consent_ms_floor`; new timestamps carry UTC milliseconds while keeping whole-second stored records readable.
- **Keep consent, non-objection, and crash boundaries fail-closed:** Advisories are detached host data and never SDK authority; the first policy request per launch sends `"launch": "first"`; `age_ads_rules = true` stays v1 byte-for-byte while `3` requests v3. Non-objection declarations (`eligible_adult` 4 attestations; `not_asked` 3 attestations, anonymous-only) hold events with a player/declaration mark (sending `not_asked` before a later adult declaration) and set event times via `non_objection_recording.event_ms`. Native crash context stays default-off, keeps restarting client identity/build out of captured fields (marking Windows startup hints as derived/probable), and preserves `test/fixtures/crash/` byte-for-byte.
- **Preserve gameplay/tutorial origin and queue contracts:** Core stays game-neutral; waiting gameplay starts/sums keep their call origin (`lifecycle.origin_changed`, `lifecycle.was_denied`, `lifecycle.flush_session`, `lifecycle.settle`), reserve 1/10 of the queue for new calls, and replay persisted envelopes byte-for-byte (`Client:waiting_envelope`). Passive updates/window signals never open or renew a session.
- **Keep Play referrer keys closed:** `shardpilot/play_wire.lua` emits only allowlisted `referrer_keys` names in order plus `other` (never values or unlisted names; add new names on the service first).
- **Never hand-edit `test/conformance/v1/`:** Re-vendor the whole directory, update `source.json`, and run `python3 scripts/check_conformance_pack.py` and `test/test_conformance.lua`.

## Traps

- **CI runs on EVERY branch push, not only `main`:** This repository is public, so `secret-scan` and `public-surface` scan every pushed branch immediately with no workflow-level cancellation.
- **Git fixture tests must stay isolated:** Put fixture Git config in private temporary files with scoped cleanup and preserve `GIT_CONFIG_NOSYSTEM=1`; Bob fixtures derive their dependency URL from the job's bound loopback socket.
- **`.claude/skills/connect-a-game/SKILL.md` is a cross-SDK copy:** Edit the canonical page in developer documentation first and copy it here rather than diverging locally.
- **All `test/test_*.lua` files are auto-discovered by CI:** Benchmarks must stay named `test/bench_*.lua` so they are not executed as assertion suites, and `bench_sdk.lua` requires zero drops before reporting.
