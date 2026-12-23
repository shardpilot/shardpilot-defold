# Full-queue retention and 64-bucket cap for gameplay resources and handles

Target files for the next fold: `README.md`, `AGENTS.md`.

- `shardpilot.gameplay` caps waiting aggregated resource buckets at 64 distinct keys (a 65th distinct key returns `false, "queue_full"` and keeps nothing; two same-key sums exceeding `1e308` stay two separate buckets within the 64-bucket limit).
- Accepted buckets refused by a full event queue are retained and retried once room frees across 60-second ticks (probing only the oldest due bucket with zero per-tick allocations while full), progression finish, background pause, and multi-pass shutdown up to its deadline.
- `finish()`, `step()`, `complete()`, and `skip()` refused by `queue_full` leave progressions and tutorials open and unchanged with their clocks running; `start_progression()` and `start_tutorial()` return working handles whose start event emits once queue room returns.
