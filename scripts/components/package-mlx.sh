#!/bin/bash
set -euo pipefail
out="${2:?Specify a component output directory}"
version="${3:-1.0.0}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
mkdir -p "$out"
stage=$(mktemp -d "$out/worker.XXXXXX")
app="$stage/FlowcyMLX.app"
ditto "$1" "$app"
binary="$app/Contents/MacOS/FlowcyMLX"
test "$(lipo -archs "$binary")" = arm64
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = app.rxlab.flowcy.mlx
test -s "$app/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
strip -x "$binary"
codesign --force --options runtime --timestamp --sign "Developer ID Application: Rxlab LIMITED (T7GYB573Y6)" "$app"
codesign --verify --deep --strict -R='anchor apple generic and identifier "app.rxlab.flowcy.mlx" and certificate leaf[subject.OU] = "T7GYB573Y6"' "$app"
ditto -c -k --norsrc --keepParent "$app" "$stage/submission.zip"
if [ -n "${APPLE_ID:-}" ]; then
    : "${APPLE_ID_PWD:?Missing notary password}" "${APPLE_TEAM_ID:?Missing notary team}"
    auth=(--apple-id "$(printf '%s' "$APPLE_ID" | tr -d '\r\n')" --team-id "$(printf '%s' "$APPLE_TEAM_ID" | tr -d '\r\n')"
          --password "$(printf '%s' "$APPLE_ID_PWD" | tr -d '\r\n')")
else
    auth=(--keychain-profile "${NOTARY_PROFILE:-rxcode-extension-notary}")
fi
xcrun notarytool submit "$stage/submission.zip" "${auth[@]}" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
ditto -c -k --norsrc --keepParent "$app" "$out/Flowcy-mlx-$version.zip"
