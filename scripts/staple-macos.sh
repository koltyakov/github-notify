#!/bin/bash
# Run without credentials after Apple's acceptance and ticket checks.
set -euo pipefail
cd dist
image="github-notify_${GITHUB_REF_NAME#v}_macos_arm64.dmg"
[[ $SUBMISSION_SHA256 =~ ^[a-f0-9]{64}$ ]]
printf '%s  %s\n' "$SUBMISSION_SHA256" "$image" | shasum -a 256 -c -
xcrun stapler staple "$image"
xcrun stapler validate "$image"
codesign --verify --strict "$image"
mount=$(mktemp -d)
trap 'rmdir "$mount"' EXIT
hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$image"
trap 'hdiutil detach "$mount" && rmdir "$mount"' EXIT
app="$mount/GitHub Notify.app"
codesign --verify --strict --check-notarization "$app/Contents/Helpers/github-notify-credentials"
codesign --verify --strict --check-notarization "$app"
shasum -a 256 "$image" > "$image.sha256"
echo "sha256=$(cut -d ' ' -f 1 "$image.sha256")" >> "$GITHUB_OUTPUT"
