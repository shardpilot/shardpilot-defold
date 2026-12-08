# Analytics batch retries and consent policy origin

Add HTTP `421` and an untyped HTTP `404` to the transient analytics batch outcomes in the README's offline durability section. Mention that retries preserve the existing event identities and delivery deadlines.

In the README's consent regime section, describe `ingest_url` as the preferred policy origin when the deployment serves the lookup there. Keep `app_url` as the default and point readers to the configuration guide for native connection handling. Preserve tests for typed refusals, strict fallback, and the age limit when updating the contributor instructions.
