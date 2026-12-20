## README.md

If the session ends while a shelf impression is waiting for delivery,
dismissing the shelf keeps its close behind that impression. Both wait
for player activity when there is no active session.

## AGENTS.md

Exercise a full event queue and snapshot buffer, session end, drain
and dismissal before the next activity. Check that passive updates leave
the session inactive, then deliver one impression before one close on
resumption. Preserve the 40-report limit and the original occurrence times.
