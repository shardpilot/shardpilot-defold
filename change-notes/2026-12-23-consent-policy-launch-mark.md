# Consent policy first-launch mark

README.md should note that the first consent-policy request sent to the network
in each process launch carries `"launch": "first"` automatically in memory, with
no caller option. Later and concurrent requests omit the field and keep their
existing request body. Needs the ShardPilot service of 23 December 2026 or
later; an older self-hosted copy answers 400 to the first request.

Contributor instructions should retain the eight launch-mark test scenes
covering sequential and concurrent calls, no-status transport failures before
the deadline, HTTP status answers, deadline expiry, pre-send refusals,
focus/locale/invalidate reuse, and a fresh process launch.
