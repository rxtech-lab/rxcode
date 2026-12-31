#!/bin/bash
set -euo pipefail

# Xcode copies some prebuilt frameworks intact even with ARCHS=arm64.
# Work on the staged product only. lipo retains the signed arm64 slice.
frameworks="${1:?Pass the path to the staged RxCode.app}/Contents/Frameworks"
test -d "$frameworks"
while IFS= read -r -d '' binary; do
    case "$(file -b "$binary")" in
        Mach-O*) ;;
        *) continue ;;
    esac
    if [[ "$(lipo -archs "$binary")" != arm64 ]]; then
        echo "Keeping arm64 in ${binary#"$frameworks"/}"
        lipo "$binary" -thin arm64 -output "$binary"
    fi
    test "$(lipo -archs "$binary")" = arm64
done < <(find "$frameworks" -type f -print0)
