#!/usr/bin/env bash
# Run in the checked-out client. Older production tags still use the experimental CUA tree.
set -euo pipefail
patches="$(cd "$(dirname "$0")/patches" && pwd)"
platform="${1:?expected macos or windows}"
case "$platform" in macos|windows) ;; *) echo 'expected macos or windows' >&2; exit 1 ;; esac

cua=packages/experimental/cua-macos
if [[ -d packages/computer-use/cua-macos ]]; then
  cua=packages/computer-use/cua-macos
fi
client_patch() {
  sed "s|packages/experimental/cua-macos/|$cua/|g" "$patches/$1"
}

if [[ "$cua" == packages/computer-use/cua-macos ]]; then
  # RC2 split public preset settings out of the loader and added the App Cast executable.
  exclusions=(
    --exclude=apps/desktop/scripts/desktop-package-environment.mjs
    --exclude=scripts/cua-helper/package.ts
  )
  # 0.4 moved the isolated AX read into pointerPosition. Patch that exact call or fail.
  worker="$cua/native/Sources/CuaNative/AXWorker.swift"
  if grep -Fq 'private func pointerPosition(_ target: PointerDestination,' "$worker"; then
    git apply "$patches/dsh-ax-pointer-position.patch"
    exclusions+=("--exclude=$worker")
  fi
  client_patch dsh-packaging.patch | git apply "${exclusions[@]}" -
  git apply "$patches/dsh-packaging-rc2.patch"
else
  git apply "$patches/dsh-packaging.patch"
fi
if [[ "$platform" == macos && -f "$cua/native/Sources/CuaNative/WindowShow.swift" ]]; then
  client_patch dsh-macos-window-cleanup.patch | git apply -
fi
# The cloud-stage patch now anchors on the signing preflight. Keep its old native-build
# prerequisite explicit, since older Windows tags omit this step entirely.
if [[ "$platform" == windows ]] && ! grep -Fq "await execute(['run', 'build:native', '--arch', target.arch], buildEnv)" apps/desktop/scripts/package-target.ts; then
  echo 'Windows cloud signing requires the target-specific build:native step' >&2
  exit 1
fi
