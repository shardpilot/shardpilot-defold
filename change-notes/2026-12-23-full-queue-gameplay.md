# What a full event queue does to gameplay sums, starts and ends

Target file for the next fold: `AGENTS.md`. `README.md` says it since v0.28.0.

`AGENTS.md`:

- Gameplay starts and sums that wait for room keep the player, the admission and the consent decision of their own call. A new path that changes one of them calls `lifecycle.origin_changed`; a start is then dropped, a sum keeps its origin. Test each change with a full queue, there and back.
- A refused gameplay or tutorial call leaves its object untouched for every refusal code, except before the consent answer.
- An object that a denial emptied stays dead by name too: a call that takes an object as an option asks `lifecycle.was_denied`. An event that names an object whose start waits follows that start.
- In a frame, waiting work leaves a tenth of the queue to new calls. Test sharing with a queue of at least ten places.
- A gameplay sum or a waiting start belongs to the session of its call. Every path that ends a session calls `lifecycle.flush_session` first and leaves the places that its own events need. A delivery neither renews nor opens a session.
- A sum or a start that was written to the disk is sent byte for byte as it was written (`Client:waiting_envelope`): the service counts no event that reaches it in two versions. A path that drops one takes its copy off the disk.
- Every accepted gameplay or tutorial call ends in `lifecycle.settle`, which saves it in the background.
- Waiting work goes out before the session end of a close, and a refused round does not end the close. While the queue is full a frame neither allocates nor counts a drop for it.
