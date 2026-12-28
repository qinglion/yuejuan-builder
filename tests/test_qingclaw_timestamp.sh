#!/bin/bash
set -euo pipefail
wrapper=scripts/qingclaw/macos-signing/codesign
test -x "$wrapper"
grep -Fq '/scripts/qingclaw/macos-signing:$PATH' .github/workflows/build-qingclaw-macos.yml
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export TMPDIR="$tmp" TEST_PATH="$tmp" PATH="$tmp:$PATH"
# Keep the real command absolute in production. Simulate failures in a private copy.
sed 's|/usr/bin/codesign|"$TEST_PATH/fake-sign"|g' "$wrapper" >"$tmp/codesign"
cat >"$tmp/fake-sign" <<'STUB'
#!/bin/bash
printf '%s\n' call >>"$TEST_PATH/calls"
printf '%s\0' "$@" >>"$TEST_PATH/args"
if (( $(wc -l <"$TEST_PATH/calls") <= FAILURES )); then
  echo "example: $ERROR" >&2
  exit "$STATUS"
fi
echo 'signed'
STUB
printf '%s\n' '#!/bin/bash' 'echo "$1" >>"$TEST_PATH/delays"' >"$tmp/sleep"
chmod +x "$tmp/codesign" "$tmp/fake-sign" "$tmp/sleep"
missing='A timestamp was expected but was not found.'
check() {
  local expected=$1 attempts=$2
  export FAILURES=$3 STATUS=$4 ERROR="$5"
  shift 5
  : >"$tmp/calls"; : >"$tmp/args"; : >"$tmp/expected"
  local result=0
  codesign "$@" >"$tmp/out" 2>"$tmp/err" || result=$?
  [[ $result == "$expected" && $(wc -l <"$tmp/calls") -eq $attempts ]]
  for ((i=0;i<attempts;i++)); do printf '%s\0' "$@" >>"$tmp/expected"; done
  cmp "$tmp/expected" "$tmp/args"
  if [[ "$result" == 0 ]]; then grep -qx signed "$tmp/out"; else grep -Fq "$ERROR" "$tmp/err"; fi
  [[ -z $(find "$tmp" -name 'qingclaw-sign.*' -print) ]]
}
check 0 1 0 1 "$missing" --sign test --timestamp 'file with spaces'
check 0 2 1 1 "$missing" --sign 'Developer ID: Example' --force --timestamp --options runtime --entitlements 'a b.plist' '应用.app/Helpers/app_shim_loader'
check 0 3 2 1 "$missing" --sign identifier --keychain test '应用.dmg'
check 1 5 5 1 "$missing" --sign identifier 'application.dmg'
check 1 1 1 1 "$missing" --verify --deep --strict application.app
check 1 1 1 1 'certificate invalid' --sign identifier --timestamp app
check 2 1 1 2 "$missing" --sign identifier --timestamp app
[[ $(paste -sd, "$tmp/delays") == 3,3,12,3,12,30,60 ]]
echo 'Timestamp retry checks passed. Original signing arguments preserved.'
