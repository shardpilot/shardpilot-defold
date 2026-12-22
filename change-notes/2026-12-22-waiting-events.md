# Waiting events and the server's clock

The README's status section should say that events of a player who did not
object wait for the service, saved with the offline events, and leave once it
has recorded the declaration. Contributor instructions should say that a time
sent by the service is read through `clock.server_ms`, never compared with the
device clock directly.
