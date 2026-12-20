## README.md

Run `test/bench_sdk.lua` with Lua 5.1, LuaJIT or Lua 5.4. Each case reports
the signed change in Lua heap bytes per enqueued event and CPU time per
call. Set `SHARDPILOT_BENCH_ITERATIONS` to a positive integer to override
the default of 2,000 calls per case. Compare runs on the same host with
the same runtime, collector settings and iteration count.

## AGENTS.md

Keep the two full collections before each baseline and automatic collection
during the loop. Sample the heap again without forcing a final collection.
The difference includes uncollected garbage and can be negative. It cannot
measure total allocated bytes. Require every event to enqueue with zero
drops before reporting a case.
