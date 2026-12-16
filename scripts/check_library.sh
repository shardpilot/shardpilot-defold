#!/usr/bin/env bash
set -euo pipefail

required_files=(
  README.md
  LICENSE
  NOTICE
  CHANGELOG.md
  SECURITY.md
  game.project
  shardpilot/sdk.lua
  shardpilot/client.lua
  shardpilot/feedback.lua
  shardpilot/envelope.lua
  shardpilot/envelope_platform.lua
  shardpilot/queue.lua
  shardpilot/transport.lua
  shardpilot/remote_config.lua
  shardpilot/header_identity.lua
  shardpilot/experiments.lua
  shardpilot/clock.lua
  shardpilot/id.lua
  shardpilot/platform.lua
  shardpilot/sampling.lua
  shardpilot/storage.lua
  shardpilot/version.lua
  shardpilot/compression.lua
  shardpilot/crash.lua
  shardpilot/crash/client.lua
  shardpilot/crash/event.lua
  shardpilot/crash/sanitize.lua
  shardpilot/crash/breadcrumbs.lua
  shardpilot/crash/transport.lua
  shardpilot/crash/dump.lua
  test/harness.collection
  test/harness.script
  test/test_sdk.lua
  test/test_crash.lua
  test/test_remote_config.lua
  test/test_experiments.lua
  test/bob-harness/game.project
  test/bob-harness/main/harness.collection
  test/bob-harness/main/harness.script
  test/bob-harness/input/game.input_binding
  docs/crash.md
  examples/minimal/README.md
  examples/minimal/main.script
  docs/configuration.md
  docs/events.md
  docs/privacy.md
  docs/release.md
  scripts/check_library.sh
  scripts/check_versions.sh
  scripts/package_release.sh
  scripts/ci_bob_build.sh
  .github/workflows/ci.yml
)

for file in "${required_files[@]}"; do
  test -f "$file" || { echo "missing required file: $file" >&2; exit 1; }
done

grep -q '^\[library\]' game.project || { echo "missing [library] section" >&2; exit 1; }
grep -q '^include_dirs = shardpilot$' game.project || { echo "library include_dirs must be shardpilot only" >&2; exit 1; }

if grep -RInE 'native_extension|extension|\.c$|\.cpp$|\.mm$|\.java$|Extender' shardpilot game.project; then
  echo "native extension or Extender reference is not allowed in v0" >&2
  exit 1
fi

if grep -RInE 'project_id|game_id|event_ts_server|event_seq_session|build_version' shardpilot; then
  echo "legacy public SDK field names must not appear in SDK source" >&2
  exit 1
fi

if grep -RInE 'io\.|os\.execute|localStorage|IndexedDB|sessionStorage' shardpilot; then
  echo "durable local storage or file writes are not allowed in SDK source" >&2
  exit 1
fi

if grep -RInE 'sys\.save|sys\.load|sys\.get_save_file' --exclude=storage.lua shardpilot; then
  echo "sys persistence calls are only allowed in shardpilot/storage.lua" >&2
  exit 1
fi

# The category is a single literal in the feedback theme set. Keep blocking
# every other occurrence, including a second copy or a suffix on that line.
if matches=$(grep -RInE 'provider_payload|raw_payload|prompt|completion|access_token|github_token|billing' shardpilot examples); then
  if ! awk '/^shardpilot\/feedback[.]lua:[0-9]+:\t\tbilling = true,$/ && !seen++ {next}
            {print; bad=1} END {exit bad}' <<< "$matches"; then
    echo "forbidden raw/provider/model/token/billing terms found outside boundary docs" >&2
    exit 1
  fi
elif [[ $? -ne 1 ]]; then
  echo "could not check library boundary" >&2
  exit 1
fi

grep -q 'POST {ingest_url}/v1/events:batch' README.md || { echo "README missing wire contract" >&2; exit 1; }
grep -q 'POST {crash_url}/api/v1/crashes/ingest' README.md || { echo "README missing crash wire contract" >&2; exit 1; }
grep -q 'GET {app_url}/config/v1/{workspace_key}/{environment_key}' README.md || { echo "README missing remote-config wire contract" >&2; exit 1; }
grep -q 'memory-only' docs/privacy.md || { echo "privacy doc missing memory-only boundary" >&2; exit 1; }
grep -q 'is published as the' docs/release.md || { echo "release doc must state the published release" >&2; exit 1; }

echo "shardpilot Defold library static check passed"
