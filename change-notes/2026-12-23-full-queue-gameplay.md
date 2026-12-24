# What a full event queue does to gameplay sums, starts and ends

Target files for the next fold: `README.md`, `AGENTS.md`.

`README.md`, after the bullets on progression and tutorial handles:

- When the event queue is full, `finish()`, `step()`, `complete()` and `skip()` answer `false, "queue_full"` and change nothing: call them again. A start waits and goes out when there is room, with the props and the time of its call. An accepted `earn()` or `spend()` always waits, at most 64 sums at once; a call that would open a 65th answers `false, "queue_full"` and keeps nothing.
- `identify()`, `set_anonymous_id()` and a new consent answer drop a start that still waits. A waiting sum goes out for the player it was taken from.
- An accepted call is saved when the game may be killed: at once in the background, and with a pause, `persist()` or `shutdown()`. `docs/events.md` has a table of what each answer means.

`README.md`, the bullet that begins "Started before consent and still open when consent is granted", now says:

- Started before consent and still open when consent is granted: the SDK emits the start event with `late = true` in the session that the game opens next, so `set_consent(true)` and `session_start()` make one visit. Without a session for a minute the start opens one. Ended before consent: never sent. Consent denial empties open progressions and tutorials and drops pending resource buckets.

`AGENTS.md`:

- Gameplay starts and sums that wait for room keep the player, the admission and the consent decision of their own call. A new path that changes one of them calls `lifecycle.origin_changed`; a start is then dropped, a sum keeps its origin. Test each change with a full queue, there and back.
- A refused gameplay or tutorial call leaves its object untouched for every refusal code, except before the consent answer.
- An object that a denial emptied stays dead by name too: a call that takes an object as an option asks `lifecycle.was_denied`. An event that names an object whose start waits follows that start.
- In a frame, waiting work leaves a tenth of the queue to new calls. Test sharing with a queue of at least ten places.
- A gameplay sum or a waiting start belongs to the session of its call. Every path that ends a session calls `lifecycle.flush_session` first and leaves the places that its own events need. A delivery neither renews nor opens a session.
- A sum or a start that was written to the disk is sent byte for byte as it was written (`Client:waiting_envelope`): the service counts no event that reaches it in two versions. A path that drops one takes its copy off the disk.
- Every accepted gameplay or tutorial call ends in `lifecycle.settle`, which saves it in the background.
- Waiting work goes out before the session end of a close, and a refused round does not end the close. While the queue is full a frame neither allocates nor counts a drop for it.
