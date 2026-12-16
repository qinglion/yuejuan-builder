#!/usr/bin/env bash
# Validate the three electron-updater payloads before the first OSS write.
set -euo pipefail
root="${1:?expected artifact root}"
version="${QINGCLAW_VERSION:?missing version}"

check_update() {
  local directory="$1" manifest="$2" filename="$3"
  local feed="$root/$directory/$manifest" binary="$root/$directory/$filename"
  local digest size item
  for item in "$feed" "$binary" "$binary.blockmap"; do
    if [[ ! -s "$item" || -L "$item" ]]; then
      echo "Missing or invalid update file: $item" >&2
      return 1
    fi
  done
  digest="$(openssl dgst -sha512 -binary "$binary" | openssl base64 -A)"
  size="$(wc -c < "$binary" | tr -d '[:space:]')"
  if ! awk -v version="$version" -v file="$filename" -v digest="$digest" -v size="$size" '
    { sub(/\r$/, "") }
    /^version:/ { versions++; if ($0 != "version: " version) bad=1 }
    /^path:/ { paths++; if ($0 != "path: " file) bad=1 }
    /^  - url:/ { urls++; if ($0 != "  - url: " file) bad=1 }
    /^    size:/ { sizes++; if ($0 != "    size: " size) bad=1 }
    /^    sha512:/ { hashes++; if ($0 != "    sha512: " digest) bad=1 }
    /^sha512:/ { sums++; if ($0 != "sha512: " digest) bad=1 }
    END { exit (bad || versions!=1 || paths!=1 || urls!=1 || sizes!=1 || hashes!=1 || sums!=1) }
  ' "$feed"; then
    echo "Update metadata mismatch for $filename" >&2
    return 1
  fi
  echo "Verified $filename ($size bytes, SHA-512 $digest)"
}

for arch in arm64 x64; do
  dmg="$root/$arch/qingclaw-$version-mac-$arch.dmg"
  [[ -s "$dmg" && ! -L "$dmg" ]] || { echo "Missing disk image: $dmg" >&2; exit 1; }
  check_update "$arch" stable-mac.yml "qingclaw-$version-mac-$arch.zip"
done
check_update win-x64 stable.yml "qingclaw-$version-windows-x64.exe"
