#!/bin/bash
#
# test.sh — run the unit tests with a watchdog on the test host.
#
# The unit tests are hosted in the app. A test that never ends therefore leaves a
# hidden Diptychon process behind, and one that allocates in a loop can take the
# whole machine with it: on 2026-12-01 such a loop reached 36 GB in 90 seconds.
# This script stops the test host when it passes MEMORY_LIMIT_MB, and stops the
# whole run after TIME_LIMIT_S. It never touches an installed Diptychon: it only
# matches the binary inside its own build folder.
#
# Usage: scripts/test.sh [extra xcodebuild arguments]
#   scripts/test.sh -only-testing:DiptychonTests/DataSafetyTests

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

TMP="${TMPDIR:-/tmp}"
DERIVED_DATA="${TMP%/}/diptychon-test-dd"
# Matched against running processes. Relative on purpose: the process reports the
# path with symlinks resolved (/private/var/…), which the folder variable is not.
HOST="diptychon-test-dd/Build/Products/Debug/Diptychon.app/Contents/MacOS/Diptychon"
LOG="$DERIVED_DATA/test.log"
MEMORY_LIMIT_MB="${MEMORY_LIMIT_MB:-1500}"
TIME_LIMIT_S="${TIME_LIMIT_S:-600}"

ARGS=("$@")
[ ${#ARGS[@]} -eq 0 ] && ARGS=(-only-testing:DiptychonTests)

mkdir -p "$DERIVED_DATA"
xcodegen generate >/dev/null

xcodebuild test -scheme Diptychon -derivedDataPath "$DERIVED_DATA" \
  -test-timeouts-enabled YES \
  -default-test-execution-time-allowance 60 \
  -maximum-test-execution-time-allowance 60 \
  "${ARGS[@]}" > "$LOG" 2>&1 &
XCODEBUILD=$!

STOPPED=""
STARTED=$(date +%s)
while kill -0 "$XCODEBUILD" 2>/dev/null; do
  for pid in $(pgrep -f "$HOST"); do
    rss_kb="$(ps -o rss= -p "$pid" | tr -d ' ')"
    if [ "${rss_kb:-0}" -gt $((MEMORY_LIMIT_MB * 1024)) ]; then
      STOPPED="test host $pid passed ${MEMORY_LIMIT_MB} MB"
      kill -9 "$pid" 2>/dev/null
    fi
  done
  if [ $(( $(date +%s) - STARTED )) -gt "$TIME_LIMIT_S" ]; then
    STOPPED="run passed ${TIME_LIMIT_S} s"
    pkill -9 -f "$HOST"
    kill -9 "$XCODEBUILD" 2>/dev/null
    break
  fi
  sleep 2
done
wait "$XCODEBUILD" 2>/dev/null
STATUS=$?
pkill -9 -f "$HOST" 2>/dev/null

grep -E "\.swift:[0-9]+(:[0-9]+)?: error: " "$LOG" | sed -E "s#$REPO_ROOT/##" | sort -u
grep -E "Executed [0-9]+ tests" "$LOG" | tail -1
grep -E "\*\* TEST (SUCCEEDED|FAILED) \*\*" "$LOG" | tail -1
if [ -n "$STOPPED" ]; then
  echo "watchdog: stopped — $STOPPED. The test that was running:"
  grep -E "Test Case .* started" "$LOG" | tail -1
  exit 1
fi
echo "full log: $LOG"
exit "$STATUS"
