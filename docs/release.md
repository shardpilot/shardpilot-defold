# Release

Each SDK version is published as the matching Git tag and GitHub Release. The in-tree version sets the intended tag and release
(currently `v0.32.0` for both). The owner publishes them after the release checks. This is an early alpha
pre-release: the API is unstable and may change before v1.

**Tag lag is normal, and the version above leads the tag.** In-tree version
claims move in the version-bump commit; the tag and GitHub Release are cut
from that commit's merge, afterwards. So between the merge and the tagging
step the version named here is **pending**, not published, and its archive URL
404s. `git tag -l` on a fresh fetch is the authority on what is actually
published, not this line.

**Do not fall back to an earlier tag.** Do not use `v0.6.0` through `v0.10.0`
as a fallback. If the pending tag 404s, WAIT for it.

**`v0.10.1` itself is an exception to the ordering below**, and it is worth
knowing so its tree does not look like a mistake. It was cut as a
documentation-only patch directly on top of `v0.10.0` rather than from a
version-bump merge, so it still declares `M.VERSION = "0.10.0"`. That was
deliberate: a version bump in it would have made the patch harder to verify.

## Publish an SDK version

Use Bash, Git and GitHub CLI from a clean checkout of the public repository. Confirm the release pull request has merged and the required checks have passed. Run the following blocks in the same shell. For this release, confirm the merged changes include both the native build stamp and the updated getting-started guide.

```bash
set -euo pipefail
repo=shardpilot/shardpilot-defold
tag=v0.32.0
git fetch origin main
test -z "$(git status --porcelain)"
commit=$(git rev-parse HEAD)
test "$commit" = "$(git rev-parse origin/main)"
git log -1 --format='%H %s'
test "$(awk '/^## v/ { print $2; exit }' CHANGELOG.md)" = "$tag"
./scripts/check_versions.sh
./scripts/check_library.sh
./scripts/check_public_surface.sh
work=$(mktemp -d)
awk -v tag="$tag" '/^## / { if (seen) exit; seen = ($2 == tag); next } seen { print }' CHANGELOG.md > "$work/notes.md"
test -s "$work/notes.md"
cat "$work/notes.md"
git archive --format=zip --prefix="shardpilot-defold-${tag#v}/" "$commit" > "$work/review.zip"
unzip -tq "$work/review.zip"
```

Read the notes and confirm the printed commit is the intended release. GitHub provides the tagged source archive used by Defold. It needs no separately uploaded binary. Check for an existing tag before creating one.

```bash
remote=$(git ls-remote --tags origin "refs/tags/$tag")
test -z "$remote"
test -z "$(git status --porcelain)"
git tag -a "$tag" "$commit" -m "$tag"
./scripts/check_versions.sh --release
git push origin "refs/tags/$tag"
```

If a tag already exists, stop and verify its target. Never move a published tag. For a local tag left by an interrupted run, check its commit and the remote before continuing. After a push, confirm the tag resolves to the reviewed commit and the tag checks passed. If only publication failed, resume at the missing release step after this verification.

```bash
published=$(git ls-remote --tags origin "refs/tags/$tag^{}" | awk '{print $1}')
test "$published" = "$commit"
gh release create "$tag" --repo "$repo" --verify-tag --title "$tag" --notes-file "$work/notes.md"
gh release view "$tag" --repo "$repo" --json tagName,isDraft,isPrerelease,url
curl --fail --location --silent --show-error "https://github.com/$repo/archive/refs/tags/$tag.zip" --output "$work/published.zip"
unzip -tq "$work/published.zip"
for file in game.project shardpilot/version.lua CHANGELOG.md; do
  unzip -p "$work/published.zip" "shardpilot-defold-${tag#v}/$file" | cmp - "$file"
done
```

Confirm the release is public and the dependency resolves in a clean Defold project. Keep the release URL and commit ID. If the release already exists, skip creation and run the readback steps.

## v0.32.0 release notes

Check the [More Games shelf](configuration.md#more-games-shelf) with and without the optional native package. Verify close, rotation, a failed first page, retry and restoration of the previous game and sound state. On Android also check Back and the direct and attributed store destinations. On iOS check the host pause and restore callbacks. Use a test game and a test listing.

## v0.31.1 release notes

Open More Games and delay the five-minute refresh. Check that the shelf stays open, that Play returns after an unchanged reply, and that a full minute without a valid answer closes the online shelf. Tap both the card and Play to try the demo. Tap Open to visit the store.

## v0.31.0 release notes

Check the [More Games shelf](configuration.md#more-games-shelf) with a demo and a plain card. Play should open the demo in the system browser. Return to the game and confirm View still opens the store. If the device goes offline, the cached card can remain after Play expires. Check that a child context clears previously saved promotion counters.

## v0.30.7 release notes

Reserve engine user field 25 for the build stamp. After a crash, install a newer version before forwarding the dump. Confirm the report names the earlier build and carries no player or session identifier by default. A crash before initialization has no stamp. Check a test build and a store build against the [first session guide](../README.md) and [native crash setup](crash.md#which-build-crashed).

## v0.30.6 release notes

With native context enabled, check a dump before a choice, after a denial
and with granted analytics. Confirm that the next launch uses only the
captured decision. Linux reports omit the kernel version.

## v0.30.5 release notes

Verify a first session while the readiness check is pending, then a later
session after a successful reply. Confirm the existing opt-out prevents
the check and that the first event stays unchanged. No crash report is
needed. See [reporting status](crash.md#reporting-status).

Device non-objection recording requires server-side enablement.

## v0.30.4 release notes

Published by mistake without changes. The archive contains v0.30.3.
Use v0.30.5 for crash reporting status.

## v0.30.3 release notes

For a Windows game with native snapshots enabled and a configured PDB ID,
check a startup crash before the first snapshot. When the dump and the
next launch have the same engine hash, the report can carry a probable
build for symbol lookup. A game update can keep the same engine, so the
version and location are estimates. A captured snapshot takes precedence.
A missing or different hash leaves the build unknown.

See [Windows crashes before the first snapshot](crash.md#windows-crashes-before-the-first-snapshot).
Device non-objection recording requires server-side enablement.

## v0.30.2 release notes

Check two events recorded 40 milliseconds apart in the same second. Their UTC
timestamps should have three fractional digits and remain distinct after a
restart. Upgrade with an event queued by v0.30.1 and verify its original ID
and whole-second timestamp reach the service unchanged. Custom parsers should
accept both forms. Device non-objection recording requires server-side enablement.

## v0.30.1 release notes

On Android with Google Play install attribution enabled, verify that recording the
attribution purpose choice sends `Content-Type: application/vnd.shardpilot.purpose-decision+json`
to `/v1/consent` and that the install attribution report arrives without needing game-side
changes. Verify that a project bundling `optional/play_install/` builds cleanly on both
Defold 1.14.0 and Defold 1.14.2 across Android, iOS, and desktop after recopying the
folder. Device non-objection recording requires server-side enablement.

## v0.30.0 release notes

On Android with Google Play install attribution enabled and granted, verify that a
campaign install referrer sends `play.referrer_keys` with only known key names in
canonical order (`other` once for any unlisted key, never a value, and `sp_token`
omitted), and that retries and relaunches send the same bytes. Verify that a game
without Google Play install attribution sends unchanged requests. `referrer_keys`
requires a ShardPilot service that accepts the field. Device non-objection
recording requires server-side enablement.

## v0.29.0 release notes

In a place where the service allows a start without the age question, start a game that
declares `"not_asked"`, play, and tell an adult age. The service must hold both records,
and everything played must arrive in one session. Repeat with the network off until the
age is told, and with a restart in between.

Then start the game from a place that is not on the list, or with an audience of children
declared in the console: `start_without_age_question` must be `false`, and a declaration
sent anyway must be answered with `age_question_required`. Turn the switch off, and in
another installation tell the age 12: nothing may arrive after either.
Device non-objection recording requires server-side enablement.

## v0.28.0 release notes

Begin a tutorial before the consent answer, say yes and call `session_start()`. One
session must hold `app.session_started` and the late `tutorial_start`. Repeat with a
non-objection declaration, and with a sign-in between the declaration and the first
session. Device non-objection recording requires server-side enablement.

Put the game into the background, call `gameplay.earn()` there and stop the game by
force. Then turn the network off, play until a call answers `queue_full`, and quit. After
each restart with a network every call that answered `true` must arrive, once.

## v0.27.0 release notes

Start the game against a ShardPilot service of 23 December 2026 or later and
confirm that only the first consent-policy request handed to the network in the
process launch carries `"launch": "first"`, while concurrent and later
requests in the same launch omit the field.

## v0.26.3 release notes

Let the service answer a batch of events with 429 and a `Retry-After` of ten minutes. Set
the device clock back one day and wait ten minutes: the events must arrive. Repeat with a
restart after the clock was set back: they must arrive at once. With the right clock they
must wait the ten minutes, also after a restart.

## v0.26.2 release notes

On a device without earlier data, declare a player who did not object and start the
session in the same moment. The service must accept `app.session_started`.
Device non-objection recording requires server-side enablement.

Decline analytics, set the device clock back one day and consent. The next events must
arrive. Repeat in the other order: nothing may arrive, also after a restart.

## v0.26.1 release notes

Send a batch whose answer never arrives, end the game and start it again an hour later,
once with the right clock and once with the device clock one day back. The event must
arrive under its first ID. Repeat on a device without free storage.

## v0.26.0 release notes

Set the device clock 10 minutes and one day ahead and back, and delay every answer
of the service by three seconds. In each case the events of a player who did not
object must arrive, each once and with its own time, and a player who declined
must stay unheard. End the game before the first answer, start it again with the
same declaration and check that the earlier events arrive.

Verify that a current crash carries the omission reason only when the
actor callback explicitly returns it and both IDs are absent. Repeat
with a missing callback and an earlier dump. Both omit the reason.
Device non-objection recording requires server-side enablement.

## v0.25.0 release notes

Verify that the first session event reaches the service on the next eligible
update, even when the player leaves after five seconds. Then repeat with a
20-second session and numbered events. Background the app and
check for the final number and `app.backgrounded` under the original
session before restarting. Repeat with a forced stop. Replayed events keep
their IDs. Test a declined choice separately. Device non-objection recording
requires server-side enablement.

## v0.24.0 release notes

Use `track_ad_impression_revenue` after an analytics grant or a current
non-objection acknowledgement. Device non-objection recording requires
server-side enablement. Test that a denial or replacement drops queued
impressions and that experiments still require an explicit grant.

To collect [categorical feedback](configuration.md#player-feedback), configure
a host callback and obtain explicit analytics consent. Verify that retries
reuse the operation ID while the client stays open.

## v0.23.0 release notes

Enable anonymous analytics grants on the service before testing a publishable-key grant.
If verification is required, confirm a qualifying HTTP 403 keeps the original durable
grant for a later launch and a new denial supersedes it.

Enable purchase reference issuance and follow the [checkout guide](configuration.md#purchase-references).
Check that a recorded grant permits the explicit fetch, that a missing grant yields
`consent_required` and that a withdrawal clears the cached UUID. Use test purchases.
Device non-objection recording still requires server-side enablement for the application.

## v0.22.0 release notes

Promotions requires an enabled application lineup endpoint. On a native test build,
exercise lineup revalidation, creative prefetch, the More Games shelf and opening the store.
See the [Promotions integration guide](configuration.md#promotions).
Device non-objection recording also requires server-side enablement for the application.

## v0.17.0 release notes

Non-objection recording supports the configured publishable key when no token
provider is present. It uses the anonymous actor even after `identify()`, while
token-provider precedence and identity fences remain effective. Before adopting
this release, enable device recording on the server and ensure the workspace
owner’s acceptance is active; the server must resolve a matching `SOFT_OPT_OUT`
country. A recorded ACK opens local ordinary analytics, with consent unknown
and basis events memory-only. Server event admission still checks the basis.
The source archive stays pending until owner tagging.

## v0.16.0 release notes

This release adds trusted non-objection recording for future ordinary analytics.
Only servers that enable the basis accept its records. A trusted ACK opens a
process-local episode while consent stays unknown; experiments and ad revenue
still require an explicit grant. Basis-created events remain memory-only even
after a later grant, and relaunch requires a fresh host call and ACK. See the
[recording contract](privacy.md#non-objection-recording).

## v0.14.0 release notes

This release prepares literal consent scope keys, standalone crash `app_key`
configuration with `app.key` requests, and the two-key Remote Config route with
a Granted-only anonymous-ID header. Unsafe configured or selected header
identities receive a typed refusal. See the [changelog](../CHANGELOG.md) for
the complete notes. The release archive remains pending until owner tagging.

Release ordering: merge the version-bump commit — it moves every in-tree
version claim together, which `./scripts/check_versions.sh` enforces — then
immediately tag that merge commit as `v<version>` and publish the GitHub
Release from it (verify with `./scripts/check_versions.sh --release`, which
asserts the tag exists and points at HEAD).

`scripts/package_release.sh` prepares the reviewable ZIP of the Defold library
project files for a tagged release. Pin the Defold library dependency to the
release archive for the tag — see the README for the exact `game.project`
dependency URL.

Manual Defold/Bob release check:

```bash
java -jar bob.jar resolve build
```

Bob is distributed by Defold through GitHub Releases under `bob/bob.jar` and
through the `d.defold.com` archive addressed by engine sha1. Defold 1.12.0 and
newer require OpenJDK 25.

The `bob-build` job runs on pull requests and pushes to `main`. It pins the
Defold version, engine SHA-1, and `bob.jar` SHA-256 together. Bob resolves the
working-tree ZIP as a real library dependency, compiles it, and bundles an
x86-64 Linux release executable. The engine then fetches Remote Config from
the loopback fixture and verifies the expected fresh value through the SDK.

For the same local check, use x86-64 Linux with OpenJDK 25, Python 3, `curl`,
`zip`, `unzip`, and `sha256sum`. The runtime needs Xvfb, `xauth`, OpenAL, and
OpenGL with software rendering. Run this command from the repository root.

```bash
LIBGL_ALWAYS_SOFTWARE=1 ALSOFT_DRIVERS=null xvfb-run -a ./scripts/ci_bob_build.sh
```
