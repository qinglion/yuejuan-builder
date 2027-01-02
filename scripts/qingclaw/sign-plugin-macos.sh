#!/bin/bash
# Called in three separate CI steps. GitHub and Apple credentials are never needed together.
set -euo pipefail
umask 077
script_dir=$(cd "$(dirname "$0")" && pwd)
profile=$1
spec="$script_dir/$profile-macos.json"
validator=$profile
case "$profile" in
  sengdesk)
    app=SengDesk.app
    bundle=com.sengclaw.sengdesk.control
    exe=panel-core
    input=darwin-arm64.zip
    components=("$app" permission-guide)
    if [[ -f "$spec" ]] && jq -e '.viewer == true' "$spec" >/dev/null; then
      validator=sengdesk-viewer
      bundle=com.sengclaw.sengdesk.viewer
      exe=SengDeskViewer
      input=viewer-mac.zip
      components=("$app")
    fi
    ;;
  clawpal)
    app=ClawPal.app
    bundle=com.qinglion.xiaoshimei
    exe=ClawPal
    input=clawpal-macos-universal.zip
    components=("$app")
    ;;
  *) echo 'Unrecognized application' >&2; exit 2 ;;
esac

if [[ "$2" == check ]]; then
  # Local, offline preflight. Never opens a keychain or calls GitHub.
  temp=$(mktemp -d)
  trap 'rm -rf "$temp"' EXIT
  python3 "$script_dir/verify-plugin-macos.py" "$validator" "$3" "$4" "$temp/payload"
  shasum -a 256 "$4"
  exit
fi

[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REPOSITORY:-}" == qinglion/yuejuan-builder ]]
[[ "$GITHUB_REF" == refs/heads/main || "$GITHUB_REF" == refs/heads/ci/"$profile"-sign-* ]]
release=$(jq -er '.draft | numbers | select(. > 0 and . == floor)' "$spec")
digest=$(jq -er '.sha256 | select(test("^[0-9a-f]{64}$"))' "$spec")
version=$(jq -er '.version | select(test("^[0-9]+[.][0-9]+[.][0-9]+$"))' "$spec")
cd "$RUNNER_TEMP"
verify_draft() {
  gh api "repos/$GITHUB_REPOSITORY/releases/$release" |
    jq -er --arg digest "sha256:$digest" --arg name "$input" '
      select(.draft == true and ([.assets[].name] | index("signed-mac.zip") == null)) |
      .assets[] | select(.name == $name and .digest == $digest) | .id | numbers'
}

case "$2" in
prepare)
  asset=$(verify_draft)
  gh api "repos/$GITHUB_REPOSITORY/releases/assets/$asset" -H 'Accept: application/octet-stream' > input.zip
  echo "$digest  input.zip" | shasum -a 256 -c -
  python3 "$script_dir/verify-plugin-macos.py" "$validator" "$version" input.zip payload
  ;;
sign)
  cd payload
  [[ "$CERTIFICATE_OSX_TEAM_ID" == 87WNRG9285 ]]
  kc="$RUNNER_TEMP/plugin.keychain-db"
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
    local target=$1 identifier=$2
    codesign --force --sign "$id" --keychain "$kc" --identifier "$identifier" --options runtime --timestamp "$target"
    codesign --verify --strict --all-architectures -R="identifier \"$identifier\" and anchor apple generic and certificate leaf[subject.OU] = \"$CERTIFICATE_OSX_TEAM_ID\"" "$target"
    codesign -dv --verbose=4 "$target" 2>&1 | grep '^Timestamp='
  }
  if [[ "$validator" == sengdesk-viewer ]]; then
    frameworks="$app/Contents/Frameworks"
    sign_component "$frameworks/liblibrustdesk.dylib" "$bundle.core"
    for framework in "$frameworks"/*.framework; do
      framework_id=$(plutil -extract CFBundleIdentifier raw -o - "$framework/Versions/A/Resources/Info.plist")
      sign_component "$framework" "$framework_id"
    done
  elif [[ "$profile" == sengdesk ]]; then
    sign_component permission-guide com.sengclaw.sengdesk.permission-guide
  fi
  sign_component "$app" "$bundle"
  if [[ "$validator" == sengdesk-viewer ]]; then
    codesign --verify --deep --strict --all-architectures "$app"
    ditto -c -k --norsrc --keepParent "$app" ../submit.zip
  else
    zip -q -r ../submit.zip "${components[@]}"
  fi
  xcrun notarytool submit ../submit.zip --apple-id "$CERTIFICATE_OSX_ID" --password "$CERTIFICATE_OSX_APP_PASSWORD" \
    --team-id "$CERTIFICATE_OSX_TEAM_ID" --wait --timeout 25m --output-format json > ../notary.json
  jq -er '.status' ../notary.json
  jq -e '.status == "Accepted"' ../notary.json > /dev/null
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  codesign --verify --strict --all-architectures "$app"
  spctl --assess --type execute "$app"
  if [[ "$validator" == sengdesk-viewer ]]; then
    ditto -c -k --norsrc --keepParent "$app" ../signed-mac.zip
  else
    zip -Xq -r ../signed-mac.zip "${components[@]}"
  fi
  shasum -a 256 "$app/Contents/MacOS/$exe"
  ;;
return)
  verify_draft > /dev/null
  digest_signed=$(shasum -a 256 signed-mac.zip | awk '{print $1}')
  remote=$(gh api --method POST -H 'Content-Type: application/zip' --input signed-mac.zip \
    "https://uploads.github.com/repos/$GITHUB_REPOSITORY/releases/$release/assets?name=signed-mac.zip" --jq .digest)
  [[ "$remote" == "sha256:$digest_signed" ]]
  echo "signed-mac.zip $remote"
  ;;
*) exit 2 ;;
esac
