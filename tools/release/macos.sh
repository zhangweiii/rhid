#!/usr/bin/env bash
set -euo pipefail

tag=${1:?需要版本标签，例如 v0.1.0}
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "需要 v主版本.次版本.修订号" >&2; exit 1; }
case "$(uname -m)" in
  arm64) other=x86_64 ;;
  x86_64) other=arm64 ;;
  *) echo "无法识别 Mac 架构" >&2; exit 1 ;;
esac

make app
mkdir -p .build/release dist
stage=$(mktemp -d .build/release/mac.XXXXXX)
trap 'rm -rf -- "$stage"' EXIT
app="$stage/RHID.app"
ditto .build/RHID.app "$app"
minimum=$(plutil -extract LSMinimumSystemVersion raw -o - mac/Info.plist)
xcrun swiftc -O -target "$other-apple-macosx$minimum" -module-cache-path .build/swift-cache \
  shared/*.swift mac/*.swift -o "$stage/other"
xcrun lipo -create .build/rhid-mac "$stage/other" -output "$app/Contents/MacOS/RHID"
for arch in arm64 x86_64; do
  xcrun lipo "$app/Contents/MacOS/RHID" -verify_arch "$arch"
done
plutil -replace CFBundleShortVersionString -string "${tag#v}" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${tag#v}" "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE.txt"
codesign --force --sign - "$app"
codesign --verify --strict --all-architectures "$app"
ditto -c -k --keepParent "$app" "$stage/RHID-macOS.zip"
mv "$stage/RHID-macOS.zip" dist/
