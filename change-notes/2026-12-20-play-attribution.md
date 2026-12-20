README — Link to [Google Play install attribution](../docs/configuration.md#google-play-install-attribution).
The copy-in Android bridge is optional. Use a publishable key, enable
`play_install_referrer_enabled` and reassert the player's separate attribution
choice after each launch.

AGENTS — Preserve the pure Lua dependency. Test Play with the SDK suite on all
three Lua runtimes and run `test/play/run.sh` with a JDK. Keep service callbacks
free of referrer reads. Require a live choice and grant receipt before reading.
