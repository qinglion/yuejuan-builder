#!/usr/bin/env bash
# Exercise the actual patches and branding on a read-only client revision, without release credentials.
# Usage: bash tests/test_qingclaw_client_packaging.sh ../qingclaw-dsh origin/release
set -euo pipefail
builder="$(cd "$(dirname "$0")/.." && pwd)"
repo="${1:?client repository required}"
commit="$(git -C "$repo" rev-parse --verify "${2:-HEAD}^{commit}")"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
group=experimental
if git -C "$repo" cat-file -e "$commit:packages/computer-use/cua-macos" 2>/dev/null; then
  group=computer-use
fi
git -C "$repo" archive --output="$scratch/source.tar" "$commit" -- apps/desktop apps/desktop-publisher assets/branding \
  scripts/cua-helper scripts/qingclaw "packages/$group/cua-macos" distribution
for platform in macos windows; do
  (
    mkdir "$scratch/$platform"
    cd "$scratch/$platform"
    tar -xf "$scratch/source.tar"
    bash "$builder/scripts/qingclaw/apply-packaging-patches.sh" "$platform"
    if [[ "$platform" == windows ]]; then
      git apply "$builder/scripts/qingclaw/patches/dsh-windows-cloud-signing.patch"
      git apply "$builder/scripts/qingclaw/patches/dsh-installer-ui.patch"
    fi
    node scripts/qingclaw/brand-assets.mjs
    node scripts/qingclaw/brand-assets.mjs --check
    grep -Fq 'com.qinglion.qingclaw.computer-use' "packages/$group/cua-macos/native/Info.plist"
    grep -Fq 'DOWNLOAD_(?:TEST_(?:ORIGIN|RELEASE_ID)|PROD_ORIGIN)' apps/desktop/scripts/desktop-package-environment.mjs
    if [[ "$group" == computer-use ]]; then
      grep -Fq "join(application, executable), '-verify_arch'" scripts/cua-helper/package.ts
      grep -F 'const PUBLIC_SETTING' apps/desktop/scripts/desktop-package-environment.mjs | grep -Fq UPDATE_ROOT
    fi
    echo "$platform $commit ($group) passed"
  )
done
