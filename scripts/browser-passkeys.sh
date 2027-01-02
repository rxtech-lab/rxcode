#!/bin/bash
# Generate the macOS target's signing inputs for a browser-approved profile.
set -euo pipefail

output=${1:?Usage: browser-passkeys.sh OUTPUT_DIRECTORY}
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$output"
cp "$root/RxCode/RxCode.entitlements" "$root/RxCode/Info.plist" "$output/"
/usr/libexec/PlistBuddy -c 'Add :com.apple.developer.web-browser.public-key-credential bool true' "$output/RxCode.entitlements"
plutil -insert CFBundleURLTypes.0 -json '{
  "CFBundleTypeRole": "Viewer",
  "CFBundleURLName": "app.rxlab.flowcy.code.web",
  "CFBundleURLSchemes": ["http", "https"]
}' "$output/Info.plist"
