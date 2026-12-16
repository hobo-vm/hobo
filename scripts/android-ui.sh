#!/bin/bash
# Builds hobo ui's Android helper (UIAndroid/) and copies it, ready to commit, to
# Sources/HoboVM/Resources/UI/hobo-ui-android.jar, beside the digest of the sources it came from,
# which `make test` checks, so that building hobo itself needs no Java.
#
#   scripts/android-ui.sh build   build it (make android-ui)
#   scripts/android-ui.sh check   fail if the jar is older than UIAndroid/ (make test)
#
# Building needs a JDK ($JAVA_HOME, or Homebrew's openjdk) and the Android SDK ($ANDROID_HOME, or
# ~/Library/Android/sdk) with these packages:
#   sdkmanager "platforms;android-36" "build-tools;36.0.0"
set -euo pipefail
cd "$(dirname "$0")/.."

out=Sources/HoboVM/Resources/UI
digest_file=$out/hobo-ui-android.sources.sha256
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
platform=$sdk/platforms/android-36/android.jar
d8=$sdk/build-tools/36.0.0/d8

sources_digest() {
    (cd UIAndroid && find . -type f -name '*.java' | LC_ALL=C sort | xargs shasum -a 256) | shasum -a 256 | cut -d' ' -f1
}

case "${1:-}" in
check)
    if [ ! -f "$out/hobo-ui-android.jar" ] || [ "$(cat "$digest_file" 2>/dev/null)" != "$(sources_digest)" ]; then
        echo "error: $out/hobo-ui-android.jar is out of date with UIAndroid/; run make android-ui" >&2
        exit 1
    fi
    ;;
build)
    export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk}
    for needed in "$JAVA_HOME/bin/javac" "$platform" "$d8"; do
        if [ ! -e "$needed" ]; then
            echo "error: no $needed; see the top of $0 for what building needs" >&2
            exit 1
        fi
    done
    work=$(mktemp -d "${TMPDIR:-/tmp}/hobo-android-ui.XXXXXX")
    trap 'rm -rf "$work"' EXIT
    # The framework's hidden classes are reached by reflection, so the public SDK compiles it.
    "$JAVA_HOME/bin/javac" --release 11 -Xlint:-options -cp "$platform" -d "$work/classes" $(find UIAndroid/src -name '*.java')
    PATH=$JAVA_HOME/bin:$PATH "$d8" --release --min-api 26 --lib "$platform" --output "$work/hobo-ui-android.jar" $(find "$work/classes" -name '*.class')
    cp "$work/hobo-ui-android.jar" "$out/hobo-ui-android.jar"
    sources_digest > "$digest_file"
    echo "Built $out/hobo-ui-android.jar"
    ;;
*)
    echo "usage: $0 build|check" >&2
    exit 2
    ;;
esac
