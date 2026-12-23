# Optional Gameplay Layer and core screen/feature helpers

Target files for the next fold: `AGENTS.md`.

- Core (`shardpilot/client.lua`, `shardpilot/sdk.lua`) adds domain-neutral `screen(name, props)` (`app.screen_view` v1 with automatic `previous_screen_name`) and `feature(key, props)` (`app.feature_used` v1), plus an internal weak-reference lifecycle observer bridge (`shardpilot/internal/lifecycle.lua`) for pause, resume, and clock-shift notifications. Core names nothing of games.
- Optional module `shardpilot/gameplay.lua` provides stateful progression handles (`start`, `resume`, `:complete`, `:fail`, `:draw`, `:abandon`, `:finish`), stateful tutorial handles (`tutorial`, `:step`, `:complete`, `:skip`), and resource helpers (`earn`, `spend` with floating-point amounts and `economy_tx` v3 for game clients / v2 for backend sources).
- `conformance/gameplay-v1.json` is the verbatim cross-SDK conformance table verified by `test/test_gameplay.lua` across all eight genre scripts and all three contract checks.
