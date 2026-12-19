#!/bin/bash
# The integration tests, as `make integration-test` runs them inside its host-wide lock, with the
# environment it sets (HOBO_BIN and the rest). Stops what an earlier run that was killed left
# running, then runs the tests, then stops what this run left (scripts/stop-test-vms.sh): a test
# that the runner kills, or that a Ctrl-C ends, doesn't stop its own VMs. HOBO_TEST_SKIP, a regular
# expression, leaves out the tests whose names it matches (scripts/ci.sh, for the macOS build).
set -u
cd "$(dirname "$0")/.."
scripts/stop-test-vms.sh "$HOBO_BIN"
# A handler and not '' (ignored), which swift test would inherit: this shell lives past a Ctrl-C
# to clean up, and the tests still get it.
trap : INT TERM HUP
status=0
swift test --filter HoboVMTests ${HOBO_TEST_SKIP:+--skip "$HOBO_TEST_SKIP"} || status=$?
scripts/stop-test-vms.sh "$HOBO_BIN"
exit "$status"
