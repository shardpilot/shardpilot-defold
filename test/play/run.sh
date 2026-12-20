#!/usr/bin/env bash
# Compile the Android source with the test service in a separate classpath.
set -euo pipefail
cd "$(dirname "$0")/../.."
classes="$(mktemp -d)"
trap 'find "$classes" -type f -name "*.class" -delete; find "$classes" -depth -type d -empty -delete' EXIT
javac -d "$classes" optional/play_install/src/java/com/shardpilot/defold/PlayReferrer.java \
  test/play/android/content/Context.java test/play/com/android/installreferrer/api/*.java test/play/PlayTest.java
java -cp "$classes" PlayTest
