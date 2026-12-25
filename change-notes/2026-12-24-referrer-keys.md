# Known keys of the Play install referrer

README.md needs no new sentence: the configuration guide says what the install report has.

AGENTS.md: the rule on Play gets these sentences. The install report names keys of the
referrer only from the closed list in `shardpilot/play_wire.lua`, in that order, and says
`other` once for the rest. Neither a value nor the name of an unlisted key leaves the
parser. The service has the same list and must know a new name before the SDK sends it.
