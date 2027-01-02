#!/bin/bash
set -euo pipefail
umask 077
spec=scripts/qingclaw/sengdesk-macos.json
release=$(jq -er '.draft | numbers' "$spec")
digest=$(jq -er '.sha256 | select(test("^[0-9a-f]{64}$"))' "$spec")
version=$(jq -er '.version | select(test("^[0-9]+[.][0-9]+[.][0-9]+$"))' "$spec")
cd "$RUNNER_TEMP"
app=SengDesk.app
guide=permission-guide
verify_draft() {
  gh api "repos/$GITHUB_REPOSITORY/releases/$release" |
    jq -er --arg digest "sha256:$digest" '
      select(.draft == true) | .assets[] |
      select(.name == "darwin-arm64.zip" and .digest == $digest) | .id'
}

case "$1" in
prepare)
  asset=$(verify_draft)
  gh api "repos/$GITHUB_REPOSITORY/releases/assets/$asset" -H 'Accept: application/octet-stream' > input.zip
  echo "$digest  input.zip" | shasum -a 256 -c -
  mkdir payload
  ditto -x -k input.zip payload
  cd payload
  diff -u <(printf '%s\n' "$app/Contents/Info.plist" "$app/Contents/MacOS/panel-core" \
    "$app/Contents/Resources/Luoluo.icns" "$app/Contents/_CodeSignature/CodeResources" "$guide" | LC_ALL=C sort) \
    <(find . ! -type d | sed 's@^./@@' | LC_ALL=C sort)
  test -z "$(find . ! -type d ! -type f)"
  plist=$app/Contents/Info.plist
  for key in CFBundleName CFBundleDisplayName; do
    test "$(plutil -extract "$key" raw "$plist")" = SengDesk
  done
  test "$(plutil -extract CFBundleExecutable raw "$plist")" = panel-core
  test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$version"
  codesign --verify --strict '-R=identifier "com.sengclaw.sengdesk.control"' "$app"
  codesign --verify --strict '-R=identifier "com.sengclaw.sengdesk.permission-guide"' "$guide"
  for exe in "$app/Contents/MacOS/panel-core" "$guide"; do
    test "$(lipo -archs "$exe")" = arm64
  done
  ;;
sign)
  cd payload
  kc="$RUNNER_TEMP/sengdesk.keychain-db"
  p12="$RUNNER_TEMP/identity.p12"
  pass=$(openssl rand -hex 32)
  trap 'rm -f "$p12"; security delete-keychain "$kc"' EXIT
  security create-keychain -p "$pass" "$kc"
  security set-keychain-settings -lut 1800 "$kc"
  security unlock-keychain -p "$pass" "$kc"
  security list-keychains -d user -s "$kc" "$HOME/Library/Keychains/login.keychain-db"
  printf '%s' "$CERTIFICATE_OSX_P12_DATA" | base64 -D > "$p12"
  security import "$p12" -k "$kc" -P "$CERTIFICATE_OSX_P12_PASSWORD" -T /usr/bin/codesign
  rm -f "$p12"
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pass" "$kc" >/dev/null
  id=$(security find-identity -v -p codesigning "$kc" | awk '/Developer ID Application:/{print $2}')
  [[ "$id" =~ ^[0-9A-Fa-f]{40}$ ]]
  sign_component() {
    local target=$1 bundle="com.sengclaw.sengdesk.$2"
    codesign --force --sign "$id" --keychain "$kc" --identifier "$bundle" --options runtime --timestamp "$target"
    codesign --verify --strict -R="identifier \"$bundle\" and anchor apple generic and certificate leaf[subject.OU] = \"$CERTIFICATE_OSX_TEAM_ID\"" "$target"
    codesign -dv --verbose=4 "$target" 2>&1 | grep -q '^Timestamp='
  }
  sign_component "$guide" permission-guide
  sign_component "$app" control
  zip -q -r ../submit.zip "$app" "$guide"
  xcrun notarytool submit ../submit.zip --apple-id "$CERTIFICATE_OSX_ID" --password "$CERTIFICATE_OSX_APP_PASSWORD" \
    --team-id "$CERTIFICATE_OSX_TEAM_ID" --wait --timeout 25m --output-format json > ../notary.json
  jq -er '.status' ../notary.json
  jq -e '.status == "Accepted"' ../notary.json > /dev/null
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  codesign --verify --strict "$app"
  spctl --assess --type execute "$app"
  zip -q -r ../signed-mac.zip "$app" "$guide"
  ;;
return)
  verify_draft > /dev/null
  shasum -a 256 signed-mac.zip
  gh api --method POST -H 'Content-Type: application/zip' --input signed-mac.zip \
    "https://uploads.github.com/repos/$GITHUB_REPOSITORY/releases/$release/assets?name=signed-mac.zip" --jq .digest
  ;;
*) exit 2 ;;
esac
