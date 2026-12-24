# Start without the age question

README.md gets this sentence at the end of "Send your first event": "In some places a
game may start without asking the player's age: see
[Start without the age question](docs/sdk-reference.md#start-without-the-age-question)."

AGENTS.md: the rule on non-objection snapshots gets these sentences. There are two closed
forms. `eligible_adult` has four attestations, `not_asked` has three and no `eligible`;
each is taken whole or refused. The second one is for an anonymous installation only.

AGENTS.md: the rule on the mark of saved events gets these sentences. A declaration of an
adult after `not_asked` goes on with the same admission and its mark. The mark says with a
`~` that nobody had asked the age, so a later launch takes such events over too. The
service counts an event on a record that was made before it: when both records are owed,
`not_asked` goes first, and if the service refuses that one, what was taken under it ends
and the adult's admission begins anew.

AGENTS.md: `age_ads_rules = true` asks for version 1 of the age and ads rules and stays
byte for byte what it was. Version 3 is asked for with `3`. The shared answers are in
`test/golden/age-ads-rules-v3.json`, and the second declaration in
`advisory-non-objection.not-asked.v1.json` beside it.
