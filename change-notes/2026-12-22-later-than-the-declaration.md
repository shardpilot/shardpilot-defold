# Events are later than the declaration

Contributor instructions should say that the service takes an event of a player who did
not object only when its time is later than the declaration, that both travel in whole
seconds, and that `non_objection_recording.event_ms` therefore gives the event times.

They should also say that a decision is never dated at or before the previous one of
this install (`consent_ms_floor`, read back from the record, the denial marker and the
retained receipts).
