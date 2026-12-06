#!/bin/bash
# Runs the PARKit unit tests for CI (ci.yml and release.yml) with a hang watchdog.
#
# A PTY (script -q) makes test output line-flush: without it the runner block-buffers and a
# wedged run dies with an empty log, pointing at nothing.
#
# CI has gone silent partway into the tests and stayed silent until the step's 20-minute
# timeout killed it, with no clue where it stopped. The tests are built first, with no time
# limit of their own (a cold build on CI takes about five minutes). A healthy test run then
# takes under four minutes, so if the tests are still running after TEST_WATCHDOG_SECONDS
# (default 480), this prints the test processes and samples each one's stacks into the log,
# then stops the run and fails with 124. Otherwise the exit status is the build's or the
# tests' own. The step's timeout-minutes stays as the backstop.
#
# Usage: Scripts/test-watchdog.sh [command…]
#   With no command: swift build --build-tests, then swift test --skip-build, for
#   Packages/PARKit. With a command (for trying the watchdog out): that command, watched.
set -uo pipefail

LIMIT="${TEST_WATCHDOG_SECONDS:-480}"
POLL="${TEST_WATCHDOG_POLL:-5}"
PATTERN="${TEST_WATCHDOG_PATTERN:-xctest|swiftpm-testing-helper|PackageTests}"
if [ $# -eq 0 ]; then
  script -q /dev/null swift build --build-tests --package-path Packages/PARKit </dev/null \
    || exit $?
  set -- swift test --skip-build --package-path Packages/PARKit
fi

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
