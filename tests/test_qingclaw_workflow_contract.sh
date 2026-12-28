#!/usr/bin/env bash
set -euo pipefail

workflow='.github/workflows/build-qingclaw-macos.yml'
config='scripts/qingclaw/write-packaging-config.mjs'
uploader='scripts/qingclaw/upload-desktop.sh'
patch_file='scripts/qingclaw/patches/dsh-packaging.patch'

grep -Fq 'repository: qinglion/qingclaw-dsh' "${workflow}"
for platform in macos windows; do
  build=".github/workflows/build-qingclaw-${platform}.yml"
  grep -Fq "node-version: '24.22.3'" "$build"
  grep -Fq "scripts/qingclaw/apply-packaging-patches.sh\" $platform" "$build"
done
grep -Fq 'packages/computer-use/cua-macos' "$workflow"
grep -Fq 'packages/computer-use/cua-windows' '.github/workflows/build-qingclaw-windows.yml'
grep -Fq 'pnpm@11.28.5' "${workflow}"
grep -Fq 'package:desktop:mac:' "${workflow}"
grep -Fq 'scripts/qingclaw/upload-desktop.sh' "${workflow}"
grep -Fq 'QINGCLAW_QUALITY' "${workflow}"
grep -Fq 'persist-credentials: false' "${workflow}"
grep -Fq 'git merge-base --is-ancestor HEAD "origin/${trusted_ref}"' "${workflow}"
grep -Fq 'Production releases must use the stable updater channel' "${workflow}"
grep -Fq "trusted_ref='release'" "${workflow}"
grep -Fq 'Production releases must build the release branch or a dsh-v* tag' "${workflow}"
grep -Fq 'qingclaw-build-${{ inputs.version }}-${{ matrix.target }}' "${workflow}"
grep -Fq "vars.QINGCLAW_TEST_RELEASE_ID" "${workflow}"
grep -Fq 'https://d.qinglion.com' "${config}"
# The production preset carries DOWNLOAD_PROD_ORIGIN; the patched preset reader
# must accept that key or packaging stops at the first environment load.
grep -Fq 'DOWNLOAD_(?:TEST_(?:ORIGIN|RELEASE_ID)|PROD_ORIGIN)' "${patch_file}"
if [[ "$(grep -Fc 'upload-desktop.sh' "${workflow}")" -ne 1 ]]; then
  echo 'the package job must upload each architecture exactly once' >&2
  exit 1
fi
if grep -Fq 'publish:desktop:builder:release' "${workflow}"; then
  echo 'the Linux aggregate publisher must not be part of the macOS workflow' >&2
  exit 1
fi
if grep -Fq "printf '%s' '\${{ inputs.version }}'" "${workflow}"; then
  echo 'workflow_dispatch version input must not be embedded in shell source' >&2
  exit 1
fi
if grep -Fq 'download.qingclaw.com' "${workflow}" "${config}" "${uploader}"; then
  echo 'legacy QingClaw download origin is not allowed' >&2
  exit 1
fi
if grep -Fq 'OSS_ACCESS_KEY_SECRET=${OSS_ACCESS_KEY_SECRET:0:' upload_to_oss.sh; then
  echo 'legacy uploader still logs an OSS secret prefix' >&2
  exit 1
fi

config_root="$(mktemp -d)"
trap 'rm -rf -- "${config_root}"' EXIT
QINGCLAW_CONFIG_DIR="${config_root}" \
QINGCLAW_DEPLOYMENT=test \
QINGCLAW_TEST_RELEASE_ID=0123456789abcdef0123456789abcdef \
QINGCLAW_PUBLISH_ONLY=1 \
node "${config}" >/dev/null
test -f "${config_root}/presets/test.env"
test ! -e "${config_root}/secrets"
test ! -e "${config_root}/certificates"
node --input-type=module -e '
  import { readFile } from "node:fs/promises"
  import { parseEnv } from "node:util"
  const values = parseEnv(await readFile(process.argv[1], "utf8"))
  if (values.DSH_DESKTOP_UPDATE_ROOT !== "qingclaw/beta/desktop") {
    throw new Error("test preset did not set the shared update root")
  }
  const policy = JSON.parse(values.DSH_DESKTOP_MANDATORY_UPDATE_CONFIG)
  if (policy.allowedAuthOrigins?.[0] !== "https://beta.qingclaw.com") {
    throw new Error("test policy did not round-trip through node:util.parseEnv")
  }
' "${config_root}/presets/test.env"

signing_root="$(mktemp -d)"
trap 'rm -rf -- "${config_root}" "${signing_root}"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes \
  -subj '/CN=Developer ID Application: Example Co., Ltd. (ABCDEFGHIJ)' \
  -keyout "${signing_root}/key.pem" -out "${signing_root}/cert.pem" -days 1 >/dev/null 2>&1
openssl pkcs12 -export -out "${signing_root}/developer-id.p12" \
  -inkey "${signing_root}/key.pem" -in "${signing_root}/cert.pem" \
  -passout 'pass:test-pass#1' >/dev/null 2>&1
certificate_data="$(base64 < "${signing_root}/developer-id.p12" | tr -d '\n')"
QINGCLAW_CONFIG_DIR="${signing_root}/config" \
QINGCLAW_DEPLOYMENT=production \
CERTIFICATE_OSX_P12_DATA="${certificate_data}" \
CERTIFICATE_OSX_P12_PASSWORD='test-pass#1' \
CERTIFICATE_OSX_ID='builder@example.com' \
CERTIFICATE_OSX_APP_PASSWORD='app-password' \
CERTIFICATE_OSX_TEAM_ID=ABCDEFGHIJ \
node "${config}" >/dev/null
node --input-type=module -e '
  import { readFile } from "node:fs/promises"
  import { parseEnv } from "node:util"
  const preset = parseEnv(await readFile(process.argv[1], "utf8"))
  if (preset.DSH_DESKTOP_UPDATE_ROOT !== "qingclaw/stable/desktop") {
    throw new Error("production preset did not set the shared update root")
  }
  const secrets = parseEnv(await readFile(process.argv[2], "utf8"))
  if (secrets.DSH_DESKTOP_MACOS_SIGNING_IDENTITY !== "Example Co., Ltd. (ABCDEFGHIJ)") {
    throw new Error("Developer ID common name punctuation did not round-trip")
  }
  if (secrets.CSC_KEY_PASSWORD !== "test-pass#1") {
    throw new Error("signing password punctuation did not round-trip")
  }
' "${signing_root}/config/presets/production.env" "${signing_root}/config/secrets/macos-signing.env"

# Computer Use helpers must be built from the QingClaw checkout and staged before
# the desktop package build, using the private QingClaw signing configuration.
grep -Fq 'scripts/cua-helper/package.ts --out dist/cua-helper' "${workflow}"
grep -Fq 'scripts/cua-helper/stage.ts --from dist/cua-helper/extracted' "${workflow}"
if ! awk '/name: Build and stage notarized Computer Use helpers/,/name: Package, sign, and notarize/' "${workflow}" | grep -Fq 'DSH_PACKAGING_CONFIG_DIR'; then
  echo 'the helper build must use the private QingClaw packaging configuration' >&2
  exit 1
fi
helper_line="$(grep -n 'stage.ts --from' "${workflow}" | head -1 | cut -d: -f1)"
package_line="$(grep -n 'package:desktop:mac:' "${workflow}" | head -1 | cut -d: -f1)"
if [[ "${helper_line}" -ge "${package_line}" ]]; then
  echo 'the notarized helper must be staged before the signed macOS package build' >&2
  exit 1
fi
patch='scripts/qingclaw/patches/dsh-packaging.patch'
if ! grep -Fq '+    <string>com.qinglion.qingclaw.computer-use</string>' "${patch}"; then
  echo 'the packaging patch must rebrand the Computer Use helper bundle identifier' >&2
  exit 1
fi
if ! grep -Fq 'access: AXAccess, element: AXUIElement' "${patch}"; then
  echo 'the packaging patch must carry the Swift 6.1/6.2 actor-closure compile fix' >&2
  exit 1
fi
if ! grep -Fq "join(application, 'Contents/MacOS/dsh-cua-native'), '-verify_arch'" "${patch}"; then
  echo 'the packaging patch must use the input-first lipo argument order' >&2
  exit 1
fi
if grep -Fq 'select-artifact.ts' "${workflow}"; then
  echo 'the QingClaw workflow must not reuse official DeepSeek helper artifacts' >&2
  exit 1
fi
windows_workflow='.github/workflows/build-qingclaw-windows.yml'
ruby -ryaml - "${workflow}" "${windows_workflow}" <<'RUBY'
ARGV.each do |path|
  config = YAML.load_file(path)
  # Psych reads an unquoted GitHub Actions "on" key as YAML 1.1 true.
  events = config['on'] || config.fetch(true)
  abort "#{path}: builds must be explicitly dispatched" unless events.keys == ['workflow_dispatch']
  inputs = events.fetch('workflow_dispatch').fetch('inputs')
  abort "#{path}: publish must be a boolean input" unless inputs.fetch('publish').fetch('type') == 'boolean'
  steps = config.fetch('jobs').fetch('package').fetch('steps')
  uploads = steps.select { |step| step['run'].to_s.include?('scripts/qingclaw/upload-desktop') }
  unless uploads.length == 1 && uploads.first['if'] == "${{ inputs.publish && !inputs.develop_preview && github.ref != 'refs/heads/ci/qingclaw-develop-1228' }}"
    abort "#{path}: OSS upload must be guarded by the publish input"
  end
  { 'deployment' => 'production', 'channel' => 'stable', 'dsh_ref' => 'release' }.each do |name, expected|
    actual = inputs.fetch(name).fetch('default')
    abort "#{path}: expected #{name} to default to #{expected}, got #{actual.inspect}" unless actual == expected
  end
end
RUBY
grep -Fq 'dotnet publish' "${windows_workflow}"
grep -Fq '$destination = "$native/bin/win-x64"' "${windows_workflow}"
win_helper_line="$(grep -n '$destination = "$native/bin/win-x64"' "${windows_workflow}" | head -1 | cut -d: -f1)"
win_package_line="$(grep -n 'package:win:x64:dir' "${windows_workflow}" | head -1 | cut -d: -f1)"
if [[ "${win_helper_line}" -ge "${win_package_line}" ]]; then
  echo 'the Windows helper must be staged before the unsigned win-unpacked build' >&2
  exit 1
fi

# The installer paints its own controls, so its palette is a patch over upstream sources.
installer_patch='scripts/qingclaw/patches/dsh-installer-ui.patch'
test -f "${installer_patch}"
grep -Fq 'dsh-installer-ui.patch' "${windows_workflow}"
if ! grep -Fq 'git apply --check "${patch}"' "${windows_workflow}"; then
  echo 'the installer theme patch must be checked before it is applied' >&2
  exit 1
fi
installer_line="$(grep -n 'name: Apply QingClaw installer theme' "${windows_workflow}" | head -1 | cut -d: -f1)"
if [[ -z "${installer_line}" || "${installer_line}" -ge "${win_package_line}" ]]; then
  echo 'the installer theme patch must be applied before the Windows package build' >&2
  exit 1
fi
if ! grep -Fq '0xFF48707A' "${installer_patch}"; then
  echo 'the installer theme patch must carry the QingClaw palette' >&2
  exit 1
fi

ruby -ryaml - "$workflow" "$windows_workflow" .github/workflows/upload-qingclaw-artifacts.yml <<'RUBY'
ARGV.each do |path|
  config = YAML.load_file(path)
  inputs = (config['on'] || config.fetch(true)).fetch('workflow_dispatch').fetch('inputs')
  abort "#{path}: explicit publication required" unless inputs.fetch('publish').fetch('default') == false
  abort path unless inputs.fetch('dsh_sha').fetch('type') == 'string'
  jobs = config.fetch('jobs')
  if jobs.key?('package')
    abort path unless config.fetch('env')['QINGCLAW_DSH_SHA'] == '${{ inputs.dsh_sha }}'
    abort path unless config.fetch('run-name').include?('inputs.dsh_sha')
    checks = jobs.values.flat_map { |job| job['steps'] }.select { |step| step['run'].to_s.include?('check-preview.sh') }
    abort path unless checks.size == jobs.size && checks.all? { |s| s.fetch('env')['QINGCLAW_DSH_REF'] == '${{ inputs.dsh_ref }}' }
    abort path unless inputs.fetch('develop_preview').fetch('default') == false
    steps = jobs.fetch('package').fetch('steps')
    capture = steps.find { |s| s['name'] == 'Retain verified preview' }
    abort path unless capture && capture['if'] == '${{ inputs.develop_preview }}' &&
      !capture['continue-on-error'] && capture['with']['if-no-files-found'] == 'error' &&
      capture['with']['name'].start_with?('qingclaw-develop-')
  else
    abort path unless inputs.fetch('channel').fetch('options').include?('develop')
    abort path unless jobs.fetch('upload')['if'] == "${{ inputs.channel != 'develop' && github.ref != 'refs/heads/ci/qingclaw-develop-1228' }}"
    steps = jobs.fetch('develop').fetch('steps')
    writes = steps.select { |s| s['env']&.key?('OSS_ACCESS_KEY_ID') || s['run'].to_s.include?('--publish') }
    abort path unless writes.size == 1 && writes[0]['if'] == "${{ inputs.publish && inputs.channel == 'develop' && github.ref == 'refs/heads/ci/qingclaw-develop-1228' }}"
    abort path unless steps.count { |s| s['uses'] == 'actions/download-artifact@v4' } == 3
  end
end
RUBY
