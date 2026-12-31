#!/bin/bash
set -euo pipefail
out="${2:?Specify a component output directory}"
version="${3:-1.0.0}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
mkdir -p "$out"
stage=$(mktemp -d "$out/player.XXXXXX")
app="$stage/RxCodeDesignPlayer.app"
ditto --arch arm64 "$1" "$app"
binary="$app/RxCodeDesignPlayer"
test "$(lipo -archs "$binary")" = arm64
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = app.rxlab.flowcy.design-player
test "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$app/Info.plist")" = iPhoneSimulator
strip -x "$binary"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
ditto -c -k --norsrc --keepParent "$app" "$out/Flowcy-player-$version.zip"
