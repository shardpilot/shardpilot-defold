# An event stays deliverable for seven days

The README's status section should say that an event expires seven days after it
was taken and by nothing else, that a try without an answer is repeated under the
same event ID, and that a batch leaves also when the storage cannot be written.

Contributor instructions should say that no write to the device may stand before a
request, that the age of an event is its intake time alone, and that an intake time
ahead of the device clock, which was set back since, starts again.
