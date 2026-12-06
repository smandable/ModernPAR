#!/bin/bash
# Runs the PARKit unit tests for CI (ci.yml and release.yml) with a hang watchdog.
#
# A PTY (script -q) makes test output line-flush: without it the runner block-buffers and a
# wedged run dies with an empty log, pointing at nothing.
#
# CI has twice gone silent about a minute into the tests and stayed silent until the step's
# 20-minute timeout killed it, with no clue where it stopped. A healthy run takes under four
# minutes, so if the tests are still running after TEST_WATCHDOG_SECONDS (default 480), this
# prints the test processes and samples each one's stacks into the log, then stops the run
# and fails. Otherwise the exit status is the tests' own. The step's timeout-minutes stays as
# the backstop.
#
# Usage: Scripts/test-watchdog.sh [command…]   (default: swift test --package-path Packages/PARKit)
set -uo pipefail

LIMIT="${TEST_WATCHDOG_SECONDS:-480}"
POLL="${TEST_WATCHDOG_POLL:-5}"
PATTERN="${TEST_WATCHDOG_PATTERN:-xctest|swiftpm-testing-helper|PackageTests}"
[ $# -gt 0 ] || set -- swift test --package-path Packages/PARKit

script -q /dev/null "$@" </dev/null &
RUN=$!

waited=0
while kill -0 "$RUN" 2>/dev/null; do
  if [ "$waited" -ge "$LIMIT" ]; then
    echo
    echo "::error::test-watchdog: tests still running after ${LIMIT} s; sampling and stopping the run"
    echo "=== test processes ==="
    ps -axww -o pid,ppid,etime,%cpu,stat,command | grep -E "$PATTERN|swift-test|swift test" | grep -v grep
    for pid in $(pgrep -f "$PATTERN"); do
      echo "=== sample $pid: $(ps -o command= -p "$pid") ==="
      sudo -n sample "$pid" 5 2>/dev/null || sample "$pid" 5 || echo "sample failed for $pid"
    done
    pkill -TERM -f "$PATTERN"
    kill -TERM "$RUN" 2>/dev/null
    sleep 3
    pkill -KILL -f "$PATTERN"
    kill -KILL "$RUN" 2>/dev/null
    wait "$RUN" 2>/dev/null
    exit 124
  fi
  sleep "$POLL"
  waited=$((waited + POLL))
done

wait "$RUN"
