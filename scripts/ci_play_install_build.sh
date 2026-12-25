#!/usr/bin/env bash
set -euo pipefail

# Native extension build gate (CI `play-install-build` job): compile
# optional/play_install/ inside an empty Defold project on Defold's build
# server for the oldest and newest Defold engine versions documented for it,
# targeting Android and iOS.
#
# Usage: ./scripts/ci_play_install_build.sh <defold-version> <platform>
#   defold-version: 1.14.0 or 1.14.2
#   platform:       arm64-android or arm64-ios

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <defold-version> <platform>" >&2
  exit 2
fi

DEFOLD_VERSION="$1"
PLATFORM="$2"

# Pins — bump version, engine sha1, and bob.jar sha256 together.
# Defold 1.12.0 and newer require OpenJDK 25 (docs/release.md).
case "$DEFOLD_VERSION" in
  1.14.0)
    DEFOLD_SHA1="d295ed4edff2e49072719835713e625f409849f1"
    BOB_SHA256="d8cbe667757ca1c5f4dfd251bc98660c35e7a65ac84bf0207ccef7607de6d1a1"
    ;;
  1.14.2)
    DEFOLD_SHA1="6e41e89fcfe6b560631b4387edbe3740c398f73c"
    BOB_SHA256="360254ced485cd1ed35c56143acefc3954ee3753745e110699643c9fc9cdf7c9"
    ;;
  *)
    echo "unsupported Defold version: ${DEFOLD_VERSION} (expected 1.14.0 or 1.14.2)" >&2
    exit 2
    ;;
esac

case "$PLATFORM" in
  arm64-android|arm64-ios)
    ;;
  *)
    echo "unsupported platform: ${PLATFORM} (expected arm64-android or arm64-ios)" >&2
    exit 2
    ;;
esac

BUILD_SERVER="${DEFOLD_BUILD_SERVER:-https://build.defold.com}"
BOB_URL="https://d.defold.com/archive/${DEFOLD_SHA1}/bob/bob.jar"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

for tool in java curl sha256sum mktemp find; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "required tool missing: $tool" >&2
    exit 1
  }
done

test -f optional/play_install/ext.manifest || {
  echo "missing optional/play_install/ext.manifest" >&2
  exit 1
}

bob_cache_dir="${BOB_CACHE_DIR:-$repo_root/.ci-cache/bob}"
mkdir -p "$bob_cache_dir"
bob_cache_dir="$(cd "$bob_cache_dir" && pwd -P)"
bob_jar="$bob_cache_dir/bob-${DEFOLD_VERSION}-${DEFOLD_SHA1}.jar"

verify_bob() {
  echo "${BOB_SHA256}  ${bob_jar}" | sha256sum -c - >/dev/null
}

if [[ -f "$bob_jar" ]] && verify_bob; then
  echo "bob.jar ${DEFOLD_VERSION}: cache hit (sha256 verified)"
else
  rm -f "$bob_jar"
  echo "downloading bob.jar ${DEFOLD_VERSION} (${DEFOLD_SHA1})"
  curl -fsSL --retry 3 --retry-delay 5 -o "$bob_jar" "$BOB_URL"
  verify_bob || {
    echo "bob.jar sha256 mismatch — refusing to run an unverified build tool" >&2
    exit 1
  }
  echo "bob.jar ${DEFOLD_VERSION}: downloaded (sha256 verified)"
fi

java -jar "$bob_jar" --version

tmp_base="${TMPDIR:-/tmp}"
tmp_base="${tmp_base%/}"
work_dir="$(mktemp -d "${tmp_base}/defold-play-install-XXXXXX")"
cleanup() {
  local base="${tmp_base:-}"
  local target="${work_dir:-}"
  [[ -n "$base" && -d "$base" && ! -L "$base" ]] || return 0
  local base_real
  base_real="$(cd "$base" && pwd -P)" || return 0
  local name="${target#"${base}/"}"
  [[ -n "$name" && "$name" != "$target" && "$name" != */* && "$name" != "." && "$name" != ".." && "$name" == defold-play-install-* ]] || return 0
  [[ -d "$target" && ! -L "$target" ]] || return 0
  local target_real
  target_real="$(cd "$target" && pwd -P)" || return 0
  [[ "$target_real" == "${base_real}/${name}" ]] || return 0
  rm -rf "$target_real"
}
trap cleanup EXIT

mkdir -p "$work_dir/main" "$work_dir/input"
cp -R optional/play_install "$work_dir/play_install"

cat >"$work_dir/input/game.input_binding" <<'EOF'
# Intentionally empty: this harness only compiles the native extension.
EOF

cat >"$work_dir/game.project" <<'EOF'
[project]
title = ShardPilot Play Install Build Check
version = 0.0.1

[bootstrap]
main_collection = /main/main.collectionc

[input]
game_binding = /input/game.input_bindingc

[android]
package = com.shardpilot.playinstallcheck

[ios]
bundle_identifier = com.shardpilot.playinstallcheck
EOF

cat >"$work_dir/main/main.collection" <<'EOF'
name: "default"
scale_along_z: 0
EOF

java -Xmx2g -jar "$bob_jar" \
  --root "$work_dir" \
  --platform="$PLATFORM" \
  --architectures="$PLATFORM" \
  --variant=release \
  --build-server="$BUILD_SERVER" \
  build

native_outputs="$(find "$work_dir/build/$PLATFORM" -maxdepth 3 -type f \( -name '*dmengine*' -o -name '*.so' \) 2>/dev/null | sort || true)"
if [[ -z "$native_outputs" ]]; then
  echo "expected native engine output under build/${PLATFORM}, found:" >&2
  find "$work_dir/build/$PLATFORM" -maxdepth 3 -type f 2>/dev/null >&2 || true
  exit 1
fi
echo "native outputs (${PLATFORM}):"
printf '%s\n' "$native_outputs"

echo "optional/play_install build passed (Defold ${DEFOLD_VERSION}, ${PLATFORM})."
