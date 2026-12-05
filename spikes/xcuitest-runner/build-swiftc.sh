#!/bin/bash
# Builds the runner with no Xcode project and no xcodebuild: Xcode's XCTRunner.app template,
# renamed, with the test bundle compiled by swiftc into its PlugIns, signed ad hoc.
#
#   ./build-swiftc.sh <out dir>     # makes <out dir>/HoboRunner.app, bundle id dev.hobo.runner.xctrunner
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: build-swiftc.sh <out dir>}
id=${RUNNER_ID:-dev.hobo.runner}
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
platform=$(xcrun --sdk iphonesimulator --show-sdk-platform-path)/Developer
app="$out/HoboRunner.app"
xctest="$app/PlugIns/HoboRunnerUITests.xctest"

rm -rf "$app"
mkdir -p "$out"
cp -R "$platform/Library/Xcode/Agents/XCTRunner.app" "$app"
mv "$app/XCTRunner" "$app/HoboRunner"
plutil -replace CFBundleExecutable -string HoboRunner "$app/Info.plist"
plutil -replace CFBundleName -string HoboRunner "$app/Info.plist"
plutil -replace CFBundleIdentifier -string "$id.xctrunner" "$app/Info.plist"

mkdir -p "$xctest"
xcrun --sdk iphonesimulator swiftc -target arm64-apple-ios27.0-simulator -sdk "$sdk" \
    -F "$platform/Library/Frameworks" -I "$platform/usr/lib" -L "$platform/usr/lib" \
    -module-name HoboRunnerUITests -parse-as-library -swift-version 6 -O \
    -emit-library -Xlinker -bundle \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks -Xlinker -rpath -Xlinker @loader_path/Frameworks \
    -framework XCTest -o "$xctest/HoboRunnerUITests" "$here/Runner/RunnerTests.swift"
cat > "$xctest/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>HoboRunnerUITests</string>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleName</key><string>HoboRunnerUITests</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
  <key>MinimumOSVersion</key><string>27.0</string>
  <key>XCTContainsUITests</key><true/>
</dict></plist>
EOF
codesign -f -s - "$xctest"
codesign -f -s - --entitlements "$app/RunnerEntitlements.plist" "$app" 2>/dev/null || codesign -f -s - "$app"
echo "$app"
