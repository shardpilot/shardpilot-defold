# What a full event queue does to gameplay sums, starts and ends

Target files for the next fold: `README.md`, `AGENTS.md`.

`README.md`, after the bullets on progression and tutorial handles:

- When the event queue is full, `finish()`, `step()`, `complete()` and `skip()` answer `false, "queue_full"` and change nothing: call them again. A start waits and goes out when there is room. An accepted `earn()` or `spend()` always waits, at most 64 sums at once; a call that would open a 65th answers `false, "queue_full"` and keeps nothing.
- `identify()`, `set_anonymous_id()` and a new consent answer drop a start that still waits. A waiting sum goes out for the player it was taken from.

`AGENTS.md`:

- Gameplay starts and sums that wait for room keep the player, the admission and the consent decision of their own call. A new path that changes one of them calls `lifecycle.origin_changed`; a start is then dropped, a sum keeps its origin. Test each change with a full queue, there and back.
- A refused gameplay or tutorial call leaves its object untouched for every refusal code, except before the consent answer.
- Waiting work goes out before the session end of a close, so it opens no session. While the queue is full a frame neither allocates nor counts a drop for it.
