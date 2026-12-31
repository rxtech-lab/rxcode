#!/bin/bash
set -e

# Pasted GitHub secrets can include line endings. Apple credentials are single
# line values; passing a trailing newline makes notarytool reject a valid secret.
for credential in APPLE_ID APPLE_TEAM_ID APPLE_ID_PWD; do
  value="${!credential}"
  value="${value//$'\r'/}"
  value="${value//$'\n'/}"
  if [ -z "$value" ]; then
    echo "Missing notarization credential: $credential"
    exit 1
  fi
  printf -v "$credential" '%s' "$value"
done

APP_NAME="./output/output.xcarchive/Products/Applications/RxCode.app"
DMG_NAME="RxCode.dmg"

# Remove existing DMG if it exists
if [ -f "$DMG_NAME" ]; then
  echo "Removing existing DMG file"
  rm "$DMG_NAME"
fi

# Isolate the intermediate image from other downloads and Sparkle's input.
stage=$(mktemp -d "${RUNNER_TEMP:-$PWD/output}/dmg.XXXXXX")
for attempt in 1 2 3; do
  if create-dmg --overwrite "$APP_NAME" "$stage"; then
    break
  fi
  echo "create-dmg failed (attempt $attempt)"
  if [ "$attempt" -lt 3 ]; then
    sleep 15
  fi
done

shopt -s nullglob
dmgs=("$stage"/*.dmg)
shopt -u nullglob
if [ ${#dmgs[@]} -ne 1 ]; then
  echo "Expected exactly one intermediate disk image"
  exit 1
fi
# Keep the drag-to-Applications layout. Sign the final LZMA image after conversion.
hdiutil convert "${dmgs[0]}" -format ULMO -o "$DMG_NAME"
codesign --force --timestamp --sign "${SIGNING_CERTIFICATE_NAME:?}" "$DMG_NAME"
codesign --verify --strict "$DMG_NAME"
hdiutil verify "$DMG_NAME"

echo "DMG created: $DMG_NAME"

# Notarize the app
xcrun notarytool submit ./$DMG_NAME --verbose --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_ID_PWD" --wait

# Staple the ticket
xcrun stapler staple "$DMG_NAME"
xcrun stapler validate "$DMG_NAME"

echo "All operations completed successfully!"
