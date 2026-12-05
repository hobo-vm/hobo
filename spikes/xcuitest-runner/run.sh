#!/bin/bash
# Builds the runner, makes a private device set with one booted device, installs the runner and
# launches it with simctl (no xcodebuild at run time). Prints the device set and UDID.
#
#   ./run.sh <work dir>            # e.g. ./run.sh /tmp/xcuitest-spike
#   ./client.py '{"cmd":"ping"}'
#   xcrun simctl --set <work dir>/devset shutdown all; xcrun simctl --set <work dir>/devset delete all
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=${1:?usage: run.sh <work dir>}
device_type=${DEVICE_TYPE:-iPhone 17}
runtime=${RUNTIME:-com.apple.CoreSimulator.SimRuntime.iOS-27-2}
port=${HOBO_RUNNER_PORT:-22087}
mkdir -p "$work/devset"
set_=(xcrun simctl --set "$work/devset")
platform=$(xcrun --sdk iphonesimulator --show-sdk-platform-path)/Developer

# 1. Build once: a generated project (xcodegen), build-for-testing, no signing.
if [ ! -d "$work/dd/Build/Products/Debug-iphonesimulator/HoboRunnerUITests-Runner.app" ]; then
    (cd "$here" && xcodegen generate --quiet)
    t=$(date +%s)
    xcodebuild build-for-testing -quiet -project "$here/HoboRunner.xcodeproj" -scheme HoboRunnerUITests \
        -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$work/dd" \
        CODE_SIGNING_ALLOWED=NO
    echo "build: $(( $(date +%s) - t ))s"
fi
swiftc -O "$here/mkconfig.swift" -o "$work/mkconfig"
runner="$work/dd/Build/Products/Debug-iphonesimulator/HoboRunnerUITests-Runner.app"
host="$work/dd/Build/Products/Debug-iphonesimulator/HoboRunnerHost.app"

# 2. A device in a private set, booted headless.
udid=$("${set_[@]}" list devices -j | python3 -c 'import json,sys
d=[x["udid"] for v in json.load(sys.stdin)["devices"].values() for x in v]
print(d[0] if d else "")')
if [ -z "$udid" ]; then udid=$("${set_[@]}" create spike "$device_type" "$runtime"); fi
t=$(date +%s)
"${set_[@]}" bootstatus "$udid" -b >/dev/null || true
echo "boot: $(( $(date +%s) - t ))s"

# 3. Install the runner (and the host app, for typing tests) and write its configuration
#    into the runner's own data container.
"${set_[@]}" install "$udid" "$runner"
"${set_[@]}" install "$udid" "$host"
bundle=$("${set_[@]}" get_app_container "$udid" dev.hobo.spike.runner.xctrunner)
data=$("${set_[@]}" get_app_container "$udid" dev.hobo.spike.runner.xctrunner data)
"$work/mkconfig" "$bundle/PlugIns/HoboRunnerUITests.xctest" HoboRunnerUITests "$data/tmp/hobo.xctestconfiguration"

# 4. Launch it: XCTest and friends come from Xcode's simulator platform through DYLD_*.
start=$(python3 -c 'import time; print(time.time())')
SIMCTL_CHILD_XCTestConfigurationFilePath="$data/tmp/hobo.xctestconfiguration" \
SIMCTL_CHILD_DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks:$platform/Library/PrivateFrameworks" \
SIMCTL_CHILD_DYLD_LIBRARY_PATH="$platform/usr/lib" \
SIMCTL_CHILD_HOBO_RUNNER_PORT="$port" \
    "${set_[@]}" launch --terminate-running-process \
    "$udid" dev.hobo.spike.runner.xctrunner
for _ in $(seq 1 1200); do nc -z 127.0.0.1 "$port" 2>/dev/null && break; sleep 0.05; done
nc -z 127.0.0.1 "$port" 2>/dev/null || { echo "runner not listening after 60s" >&2; exit 1; }
python3 -c "import time; print('runner listening after %.2fs' % (time.time() - $start))"
echo "set: $work/devset  udid: $udid"
# --stdout/--stderr left no file for the runner; its NSLog lines are in the device's log:
echo "log: xcrun simctl --set $work/devset spawn $udid log show --last 5m --predicate 'eventMessage CONTAINS \"hobo-runner\"'"
