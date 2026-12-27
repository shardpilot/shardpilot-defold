# UTC timestamps

Document three fractional digits on new SDK timestamps in the integration
guide. Keep whole-second stored events readable and replay them unchanged.
Check two calls in the same second on the wire, including a restart, when
changing time or delivery code. Keep promotion windows on their original
whole-second comparison and format each Play timestamp only once.
