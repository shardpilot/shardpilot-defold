# Optional age band in consent policy requests

## README.md

When supplying `age_band` to `consent_policy.prepare`, give both
`vocabulary` and `band` as valid UTF-8 strings with 1–32 Unicode code
points and at least one non-whitespace character each. The SDK sends the
original values unchanged. The resolver ignores this optional hint.
Omit it when requesting the age and ads rules.

## AGENTS.md

Test both members with multibyte text, Unicode whitespace and malformed
input. Keep the existing byte limits on other fields. The request hint
does not select a policy or change the local strict default.
