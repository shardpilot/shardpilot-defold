# Windows startup crash reports

Document the optional derived build in the native snapshot section.
Keep the recorded engine ID on the executable. A same-engine hint is for
symbol lookup and display only. Captured fields take precedence. A missing
hash or a partial snapshot supplies no hint.

For the contributor guide, keep the restarting client's identity and build
out of captured fields. The separate Windows startup hint is marked as
derived and never counts as a proven version. We accept the rare error
that an intervening update on the same engine can yield the wrong names
and version. Always describe both as probable.
