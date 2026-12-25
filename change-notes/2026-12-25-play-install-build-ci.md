# Add CI build-server gate for optional/play_install

README.md: no change required (CI verification only).

AGENTS.md: CI now compiles `optional/play_install/` on Defold's build server across the oldest (`1.14.0`) and newest (`1.14.2`) documented Defold engine versions for `arm64-android` and `arm64-ios` via `scripts/ci_play_install_build.sh`.
