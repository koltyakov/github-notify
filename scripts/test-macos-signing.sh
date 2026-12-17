#!/bin/bash
# Offline exercise of the actual signer. No keychain, credentials or Apple calls.
set -euo pipefail
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
mkdir "$temp/bin" "$temp/scripts" "$temp/work"
cp scripts/sign-macos.sh scripts/staple-macos.sh "$temp/scripts/"
# Route the local signing script's absolute tool paths to the offline fixtures.
sed -e 's|/usr/bin/codesign|codesign|g' -e 's|/usr/bin/security|security|g' \
  scripts/sign-app.sh > "$temp/scripts/sign-app.sh"
cd "$temp"
app="dist/GitHub Notify.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
touch "$app/Contents/MacOS/github-notify" "$app/Contents/Helpers/github-notify-credentials"
chmod +x "$app/Contents/MacOS/github-notify" "$app/Contents/Helpers/github-notify-credentials"
image=dist/github-notify_1.2.3_macos_arm64.dmg
cat > "$temp/bin/mock" <<'MOCK'
#!/bin/bash
set -eu
case "${0##*/}" in
  uname) echo Darwin ;;
  base64) cat ;;
  curl) exit 1 ;;
  ditto) cp -R "$1" "$2" ;;
  lipo) echo arm64 ;;
  hdiutil) if [[ $1 == create ]]; then printf image > "${!#}"; fi ;;
  security)
    case "$1" in
      list-keychains)
        if [[ $# == 3 ]]; then echo '  "/fixture keychain"'
        elif [[ $5 == "/fixture keychain" && $# == 5 ]]; then echo restored >> "$events"
        else [[ -f $6 ]]; fi ;;
      create-keychain) touch "$4" ;;
      import) [[ $fault != password ]] ;;
      find-identity) echo "1) ABCD \"$APPLE_SIGNING_IDENTITY\"" ;;
      find-certificate) echo f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a ;;
      delete-keychain) echo cleanup >> "$events" ;;
    esac ;;
  codesign)
    file=${!#}
    case "$file" in
      *.app) id=com.koltyakov.github-notify ;;
      *-credentials) id=com.koltyakov.github-notify.credentials ;;
      *.dmg) id=com.koltyakov.github-notify.dmg ;;
      *) exit 1 ;;
    esac
    case "$1" in
      --force)
        [[ $* == *"--sign $APPLE_SIGNING_IDENTITY"* && $* == *--timestamp* ]]
        echo "${id##*.}" >> "$events" ;;
      -d)
        echo "Identifier=$id"
        echo "Authority=$APPLE_SIGNING_IDENTITY"
        echo "TeamIdentifier=$APPLE_TEAM_ID"
        echo 'CodeDirectory v=20500 flags=0x10000(runtime)'
        echo 'Timestamp=now'
        if [[ $file == *.app ]]; then printf 'CDHash=%040d\n' 1
        else printf 'CDHash=%040d\n' 2; fi ;;
      --verify)
        if [[ $* == *--check-notarization* ]]; then echo "${id##*.}" >> "$events"; fi ;;
    esac ;;
  xcrun)
    if [[ $1 == stapler ]]; then
      echo "$2" >> "$events"
      case "$2" in
        staple) printf stapled >> "$3" ;;
        validate) [[ $fault != invalid-staple && $(cat "$3") == imagestapled ]] ;;
      esac
      exit 0
    fi
    [[ $1 == notarytool ]]
    echo "$2" >> "$events"
    case "$2" in
      history) [[ $fault != auth ]] ;;
      submit) [[ -s $3 && $fault != failed-submit ]]; echo '{"id":"11111111-1111-1111-1111-111111111111"}' ;;
      *) exit 1 ;;
    esac ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$temp/bin/mock"
for tool in uname base64 curl ditto lipo hdiutil security codesign xcrun; do ln -s mock "$temp/bin/$tool"; done
export PATH="$temp/bin:$PATH" RUNNER_TEMP="$temp/work" GITHUB_OUTPUT="$temp/output" events="$temp/events"
export APPLE_SIGNING_IDENTITY='Developer ID Application: Fixture (AAAAAAAAAA)' APPLE_TEAM_ID=AAAAAAAAAA
export APPLE_CERTIFICATE_P12_BASE64=fixture APPLE_CERTIFICATE_PASSWORD=fixture
export APPLE_API_KEY_P8_BASE64=fixture APPLE_API_KEY_ID=fixture APPLE_API_ISSUER_ID=fixture
for fault in password auth check failed-submit submitted; do
  export fault
  mode=submit
  if [[ $fault == check || $fault == auth ]]; then mode=check; fi
  : > "$events"
  : > "$GITHUB_OUTPUT"
  status=0
  bash scripts/sign-macos.sh "$mode" 1.2.3 > "$temp/log" 2>&1 || status=$?
  if [[ $fault == submitted || $fault == check ]]; then
    [[ $status == 0 ]] || { cat "$temp/log"; exit 1; }
  else
    [[ $status != 0 ]]
  fi
  [[ $(tail -2 "$events") == $'restored\ncleanup' && -z $(ls -A "$RUNNER_TEMP") ]]
  if [[ $mode == check ]]; then
    [[ $(cat "$events") == $'credentials\ngithub-notify\ndmg\nhistory\nrestored\ncleanup' ]]
  fi
  if [[ $fault == submitted ]]; then
    [[ $(cat "$events") == $'credentials\ngithub-notify\ndmg\nsubmit\nrestored\ncleanup' ]]
    [[ -s $image && ! -e $image.sha256 ]]
    grep -Eq '^code_hashes=[0-9a-f]{40},[0-9a-f]{40}$' "$GITHUB_OUTPUT"
  else
    [[ ! -s $GITHUB_OUTPUT && ! -e $image && ! -e $image.sha256 ]]
  fi
  echo "PASS: $fault"
done

export SUBMISSION_SHA256=$(sed -n 's/^archive_sha256=//p' "$GITHUB_OUTPUT")
export GITHUB_REF_NAME=v1.2.3
cp "$image" "$temp/original"
for fault in tampered invalid-staple accepted; do
  cp "$temp/original" "$image"
  : > "$events"
  : > "$GITHUB_OUTPUT"
  if [[ $fault == tampered ]]; then printf changed >> "$image"; fi
  status=0
  bash scripts/staple-macos.sh > "$temp/log" 2>&1 || status=$?
  if [[ $fault == accepted ]]; then
    [[ $status == 0 && $(cat "$events") == $'staple\nvalidate\ncredentials\ngithub-notify' ]]
    (cd dist && shasum -a 256 -c "${image##*/}.sha256")
    grep -Fxq "sha256=$(shasum -a 256 "$image" | cut -d ' ' -f 1)" "$GITHUB_OUTPUT"
  else
    [[ $status != 0 && ! -s $GITHUB_OUTPUT && ! -e $image.sha256 ]]
  fi
  echo "PASS: $fault"
done
