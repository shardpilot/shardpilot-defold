# Core screen_view / feature_used / start_tutorial and optional Gameplay Layer

Target files for the next fold: `AGENTS.md`.

- Core (`shardpilot/client.lua`, `shardpilot/sdk.lua`, `shardpilot/internal/tutorial.lua`, `shardpilot/internal/lifecycle.lua`) upgrades `screen_view(name, props)` (`app.screen_view` v1 with automatic `previous_screen_name`), adds `feature_used(key, props)` (`app.feature_used` v1) and `start_tutorial(id, { resumed, props })` (non-nil tutorial object with `:step(name, index, props)`, `:complete(props)`, `:skip(props)`), and provides an internal weak-reference lifecycle bridge for pause, resume, clock-shift, consent admission/denial, periodic tick, and shutdown notifications. Core names nothing of games.
- Optional module `shardpilot/gameplay.lua` provides SDK-owned progression handles (`start_progression`, `current_progression`, `restore_progression`, `:finish(result, options)`, `:reopen()` with `continues` and late-start-after-consent / denial-emptying) and resource accounting (`earn`, `spend` with 1-minute / progression-end / pre-background / shutdown aggregation into `economy_tx` v3 for game clients and `economy_tx` v2 for backend sources, plus standalone own-props sends and `sp_` key guard).
- `conformance/gameplay-v1.json` and `test/test_gameplay.lua` verify all eight scripts and contract checks.
