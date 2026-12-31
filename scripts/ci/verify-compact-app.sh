#!/bin/bash
set -euo pipefail
contents="${1:?Pass the path to RxCode.app}/Contents"
for binary in "$contents/MacOS/RxCode" "$contents/PlugIns/RxCodeDesktopWidget.appex/Contents/MacOS/RxCodeDesktopWidget"; do
    test "$(lipo -archs "$binary")" = arm64 || { echo "Expected an arm64-only binary: $binary" >&2; exit 1; }
done
resources="$contents/Resources"
test -s "$resources/FlowcyComponents.json"
for preset in cat robot dog puff; do
    test -s "$resources/mobile-pet-$preset.png"
done
if find "$resources" \( -name 'pet-*.png' -o -name 'RxCodeDesignPlayer.app' -o -name '*Cmlx.bundle' -o -name 'FlowcyMLX.app' \) -print | grep .; then
    echo "A downloadable component was embedded in the main app." >&2
    exit 1
fi
