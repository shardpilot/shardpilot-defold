# Standard game calls v1

Target files for the next fold: `AGENTS.md`.

- `shardpilot/game_standard.lua` implements the standard game calls (`round_started`, `round_ended`, `tutorial_started`, `tutorial_step`, `tutorial_finished`, `screen`, `currency_earned`, `currency_spent`, `feature`), exposed on both `shardpilot.sdk` and client instances, with foreground duration tracking that excludes background time and shifts with backward clock adjustments.
- `conformance/game-standard-v1.json` is the verbatim cross-SDK conformance table verified by `test/test_game_standard.lua`. Keep `round_started`/`round_ended`, tutorial timing, `previous_screen_name`, `economy_tx` v2 `match_id` correlation, and the absence of a client `purchase` call aligned with that table.
