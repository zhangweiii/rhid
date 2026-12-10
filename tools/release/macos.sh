#!/usr/bin/env bash
set -euo pipefail

tag=${1:?需要版本标签，例如 v0.1.0}
source tools/release/version.sh
read_release_tag "$tag"
case "$(uname -m)" in
  arm64) other=x86_64 ;;
  x86_64) other=arm64 ;;
  *) echo "无法识别 Mac 架构" >&2; exit 1 ;;
esac

build=${RHID_BUILD_DIR:-.build}
out=${RHID_OUTPUT_DIR:-dist}
make BUILD="$build" app
mkdir -p "$build/release" "$out"
stage=$(mktemp -d "$build/release/mac.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/RHID.app"
ditto "$build/RHID.app" "$app"
minimum=$(plutil -extract LSMinimumSystemVersion raw -o - mac/Info.plist)
xcrun swiftc -O -target "$other-apple-macosx$minimum" -module-cache-path "$build/swift-cache" \
  -F "$app/Contents/Frameworks" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  shared/*.swift mac/*.swift -o "$stage/other"
xcrun lipo -create "$build/rhid-mac" "$stage/other" -output "$app/Contents/MacOS/RHID"
for arch in arm64 x86_64; do
  xcrun lipo "$app/Contents/MacOS/RHID" -verify_arch "$arch"
done
plutil -replace CFBundleShortVersionString -string "$release_version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build_version" "$app/Contents/Info.plist"
feed=${RHID_FEED_URL:-}
if [[ $release_channel == beta ]]; then
  feed="https://raw.githubusercontent.com/zhangweiii/rhid/beta-updates/appcast.xml"
  plutil -insert RHIDUpdateChannel -string beta "$app/Contents/Info.plist"
fi
if [[ -n $feed ]]; then
  [[ $feed == https://* ]] || { echo "更新清单需要 HTTPS 地址" >&2; exit 1; }
  plutil -replace SUFeedURL -string "$feed" "$app/Contents/Info.plist"
fi
cp LICENSE "$app/Contents/Resources/LICENSE.txt"
codesign --force --sign - "$app"
codesign --verify --deep --strict --all-architectures "$app"
ditto -c -k --keepParent "$app" "$stage/RHID-macOS.zip"
mv "$stage/RHID-macOS.zip" "$out/"
