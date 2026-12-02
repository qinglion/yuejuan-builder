#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "${fixture}"' EXIT
mkdir -p "${fixture}/scripts/qingclaw" "${fixture}/bin" "${fixture}/artifacts"
cp "${repo_root}/scripts/qingclaw/upload-desktop-windows.sh" "${fixture}/scripts/qingclaw/"
cat > "${fixture}/utils.sh" <<'MOCK'
oss_upload_file() {
  local file="$1" key="$2"
  if [[ "${key}" == "${FAIL_KEY:-}" ]]; then return 1; fi
  mkdir -p "${STORE}/$(dirname "${key}")"
  cp "${file}" "${STORE}/${key}"
  printf '%s\n' "${key}" >> "${STORE}/uploads"
  printf '%s\n' "$4" > "${STORE}/${key}.cache"
}
MOCK
cat > "${fixture}/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
url="${!#}"
key="${url#https://downloads.test/}"
[[ -f "${STORE}/${key}" ]]
if [[ " $* " == *' -D - '* ]]; then
  printf 'HTTP/1.1 200 OK\r\nCache-Control: %s\r\n\r\n' "$(cat "${STORE}/${key}.cache")"
elif [[ "${key}" == "${CORRUPT_KEY:-}" ]]; then
  # Same version but different bytes, as can happen with a stale cached release.
  cat "${STORE}/${key}"
  echo 'stale: true'
else
  cat "${STORE}/${key}"
fi
MOCK
chmod +x "${fixture}/bin/curl"
export PATH="${fixture}/bin:${PATH}" PUBLIC_DOWNLOAD_DOMAIN=downloads.test
export QINGCLAW_VERSION=0.2.3-alpha.2.4 QINGCLAW_ARTIFACTS_DIR="${fixture}/artifacts"
exe="qingclaw-${QINGCLAW_VERSION}-windows-x64.exe"
echo binary > "${QINGCLAW_ARTIFACTS_DIR}/${exe}"
echo blockmap > "${QINGCLAW_ARTIFACTS_DIR}/${exe}.blockmap"
for channel in nightly stable; do
  cat > "${QINGCLAW_ARTIFACTS_DIR}/${channel}.yml" <<YML
version: ${QINGCLAW_VERSION}
files:
  - url: ${exe}
path: ${exe}
YML
done

publish() {
  export STORE="${fixture}/$1"
  mkdir "${STORE}"
  QINGCLAW_QUALITY="$2" QINGCLAW_CHANNEL="$3" bash "${fixture}/scripts/qingclaw/upload-desktop-windows.sh"
}

root=qingclaw/stable/desktop
publish production stable stable
diff -u <(printf '%s\n' "${root}/${exe}" "${root}/${exe}.blockmap" "${root}/win-x64/stable.yml" "${root}/win-x64/nightly.yml") "${STORE}/uploads"
cmp "${STORE}/${root}/win-x64/stable.yml" "${STORE}/${root}/win-x64/nightly.yml"
grep -Fx "  - url: https://downloads.test/${root}/${exe}" "${STORE}/${root}/win-x64/nightly.yml" >/dev/null

for channel in nightly stable; do
  publish "beta-${channel}" beta "${channel}"
  beta_root=qingclaw/beta/desktop
  diff -u <(printf '%s\n' "${beta_root}/${exe}" "${beta_root}/${exe}.blockmap" "${beta_root}/win-x64/${channel}.yml") "${STORE}/uploads"
done

if publish invalid stable nightly; then exit 1; fi
[[ ! -e "${STORE}/uploads" ]]
if FAIL_KEY="${root}/win-x64/stable.yml" publish failed-stable stable stable; then exit 1; fi
[[ ! -e "${STORE}/${root}/win-x64/nightly.yml" ]]
if FAIL_KEY="${root}/win-x64/nightly.yml" publish failed-alias stable stable; then exit 1; fi
if CORRUPT_KEY="${root}/win-x64/nightly.yml" publish stale-alias stable stable; then exit 1; fi
echo 'PASS: Windows production compatibility feed and beta isolation'
