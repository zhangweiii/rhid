#!/usr/bin/env bash
set -euo pipefail
sdk=${1:?需要构建缓存目录}
version=2.10.1
digest=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
mkdir -p "$sdk"
archive="$sdk/Sparkle.tar.xz"
verify() { echo "$digest  $1" | shasum -a 256 -c - >/dev/null; }
if ! test -f "$archive" || ! verify "$archive"; then
  tmp=$(mktemp "$sdk/download.XXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  curl -fLsS --retry 2 --connect-timeout 15 --max-time 240 \
    "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$tmp"
  verify "$tmp"
  mv "$tmp" "$archive"
fi
tar -xf "$archive" -C "$sdk" ./Sparkle.framework ./bin ./LICENSE
touch "$sdk/.ready"
