# Pauses and a device clock that is set back

Contributor instructions should say that whoever keeps the end of a wait as a clock time
follows the clock (`clock.follow` and a `shift_times(back)` method), so that the wait keeps
its length when the device clock is set back while the game runs.

They should also say that a wait written to the disk is written with the moment it was
saved, and read back through `clock.saved_wait(end_ms, saved_ms)`: it no longer holds when
the clock is more than a minute behind that moment.
