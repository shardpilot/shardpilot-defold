# Release

Each SDK version is published as the matching Git tag and GitHub Release. The in-tree version sets the intended tag and release
(currently `v0.22.0` for both). The owner publishes them after the release checks. This is an early alpha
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

**Check an off-main tag before you push it.** A tag archive is fetchable the
moment the tag exists, and a `push`-triggered workflow necessarily runs after
that point — so the check that counts is the one you run first. This applies to
any tag cut from somewhere other than a merge on `main`, as `v0.10.1` was.

Run `./scripts/check_public_surface.sh` from a checkout OF THE TAGGED TREE
before pushing the tag. From a detached worktree at the tag:

```bash
git worktree add /tmp/tagcheck <the-commit-to-tag>
cd /tmp/tagcheck && ./scripts/check_public_surface.sh   # must exit 0
```

This is a procedure, not a gate, and it is written down here because that is
the honest description of it — the run before the push is the whole control.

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

CI now runs this same resolve+build proof on every PR and push to `main`: the
`bob-build` job calls `scripts/ci_bob_build.sh`, which pins the Defold version,
engine sha1, and `bob.jar` sha256 (bump all three together, deliberately),
packages the working tree with `scripts/package_release.sh`, serves the ZIP
over localhost, and builds `test/bob-harness/` against it as a real library
dependency. That is a build-time proof only — it does not start the engine or
check runtime behavior.
