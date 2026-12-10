#!/usr/bin/env bash
# 构建时取得官方独立工具，成品 App 在断网时也能刷写。
set -euo pipefail
app=${1:?需要 App 路径}
firmware=${2:?需要固件压缩包}
cache=${3:?需要工具缓存目录}
version=4.9.0
resources="$app/Contents/Resources"
helpers="$app/Contents/Helpers"
mkdir -p "$cache" "$helpers" "$resources/Firmware"
unzip -oq "$firmware" -d "$resources/Firmware"
for file in revision.txt flash_args bootloader.bin partitions.bin boot_app0.bin firmware.bin; do
  test -s "$resources/Firmware/$file"
done
for arch in arm64 amd64; do
  case "$arch" in
    arm64) digest=1ff3da628cf701e97e5e4fa36c9ef682b1c83b8ef10e29c8ebf5c4d283d200da; target=arm64 ;;
    amd64) digest=99e692d0cebd971abd32df492210f9e776832ef4c696fa76e7d7a232ab4f2247; target=x86_64 ;;
  esac
  archive="$cache/$arch.tar.gz"
  verify() { echo "$digest  $1" | shasum -a 256 -c - >/dev/null; }
  if ! test -f "$archive" || ! verify "$archive"; then
    tmp=$(mktemp "$cache/$arch.XXXXXX")
    trap 'rm -f -- "$tmp"' EXIT
    curl -fLsS --retry 2 --connect-timeout 15 --max-time 240 \
      "https://github.com/espressif/esptool/releases/download/v$version/esptool-v$version-macos-$arch.tar.gz" -o "$tmp"
    verify "$tmp"
    mv "$tmp" "$archive"
    trap - EXIT
  fi
  helper="$helpers/esptool-$target"
  tar -xzOf "$archive" "esptool-macos-$arch/esptool" > "$helper"
  chmod 755 "$helper"
  xcrun lipo -verify_arch "$target" "$helper"
  codesign --verify "$helper" 2>/dev/null || codesign --force --sign - "$helper"
done
tar -xzOf "$archive" "esptool-macos-$arch/LICENSE" > "$resources/Firmware/licenses/esptool.txt"
echo "esptool v$version · https://github.com/espressif/esptool/tree/v$version" > "$resources/Firmware/licenses/esptool-source.txt"
"$helpers/esptool-$(uname -m)" version
