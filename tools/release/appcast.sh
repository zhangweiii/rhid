#!/usr/bin/env bash
set -euo pipefail
tag=${1:?需要版本标签}
out=${2:-dist}
source tools/release/version.sh
read_release_tag "$tag"
prefix=${RHID_DOWNLOAD_URL_PREFIX:-https://github.com/zhangweiii/rhid/releases/download/$tag/}
feed_args=(--maximum-deltas 0)
if [[ $release_channel == beta ]]; then
  prefix="https://github.com/zhangweiii/rhid/releases/download/$tag/"
  feed_args+=(--channel beta)
fi
[[ $prefix == https://* ]] || { echo "更新下载需要 HTTPS 地址" >&2; exit 1; }
stage=$(mktemp -d "$out/feed.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
# 仅把 Mac 包交给 Sparkle，独立固件包不是 App 更新。
cp "$out/RHID-macOS.zip" "$stage/"
with_key() {
  local tool=".build/sparkle-2.10.1/bin/$1"
  shift
  if [[ -n ${GITHUB_ACTIONS:-} || -n ${SPARKLE_PRIVATE_KEY:-} ]]; then
    : "${SPARKLE_PRIVATE_KEY:?请配置 RHID 的更新签名 Secret}"
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$tool" --ed-key-file - "$@"
  else
    "$tool" --account org.rhid.desktop "$@"
  fi
}
with_key generate_appcast "${feed_args[@]}" --download-url-prefix "${prefix%/}/" "$stage"
with_key sign_update --verify "$stage/appcast.xml"
unzip -p "$stage/RHID-macOS.zip" RHID.app/Contents/Info.plist > "$stage/Info.plist"
xcrun swift tools/release/verify-update.swift "$stage" "$stage/Info.plist" "$build_version" "${prefix%/}/RHID-macOS.zip" "$release_channel" "$release_version"
mv "$stage/appcast.xml" "$out/appcast.xml"
