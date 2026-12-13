# Anonymous grant 403 deferral and cross-restart recovery

- `README.md`: note that when the server refuses a durable anonymous publishable-key analytics grant with HTTP 403 (`error.code = "forbidden"` and a single `details` entry `{field = "categories", code = "consent_grant_requires_verified_credential"}`), the SDK retains the receipt with bounded backoff (honouring `Retry-After` up to 24h) and replays the exact wire body on a later launch once the deadline elapses, while holding analytics batches until the receipt settles and letting any newer consent decision bypass and supersede it immediately.
- `AGENTS.md`: no rule changes; focused coverage added to `test/test_sdk.lua`.
