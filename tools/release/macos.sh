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
keychain=""
cleanup() {
  if [[ -n $keychain ]]; then
    security delete-keychain "$keychain" 2>/dev/null || true
  fi
  rm -rf -- "$stage"
}
trap cleanup EXIT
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

identity=${RHID_SIGN_IDENTITY:--}
if [[ -n ${RHID_SIGN_CERT_P12:-} ]]; then
  : "${RHID_SIGN_CERT_PASSWORD:?需要配置证书密码 RHID_SIGN_CERT_PASSWORD}"
  : "${RHID_SIGN_IDENTITY:?需要配置签名身份 RHID_SIGN_IDENTITY}"
  keychain="$stage/signing.keychain-db"
  keychain_pass=$(openssl rand -hex 24)
  printf '%s' "$RHID_SIGN_CERT_P12" | base64 --decode > "$stage/cert.p12"
  security create-keychain -p "$keychain_pass" "$keychain"
  security set-keychain-settings -lut 21600 "$keychain"
  security unlock-keychain -p "$keychain_pass" "$keychain"
  security import "$stage/cert.p12" -P "$RHID_SIGN_CERT_PASSWORD" -A -t cert -f pkcs12 -k "$keychain"
  security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_pass" "$keychain" >/dev/null
  existing_keychains=()
  while IFS= read -r line; do
    existing_keychains+=("${line//\"/}")
  done < <(security list-keychains -d user | sed 's/^[[:space:]]*//')
  security list-keychains -d user -s "$keychain" "${existing_keychains[@]}"
fi

if [[ $identity == - ]]; then
  codesign --force --sign - "$app"
else
  sign_item() {
    codesign --force --options runtime --timestamp --sign "$identity" "$@"
  }
  for helper in "$app"/Contents/Helpers/esptool-*; do
    [[ -f $helper ]] && sign_item "$helper"
  done
  sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
  [[ -d $sparkle/XPCServices/Installer.xpc ]] && sign_item "$sparkle/XPCServices/Installer.xpc"
  [[ -d $sparkle/XPCServices/Downloader.xpc ]] && sign_item --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
  [[ -f $sparkle/Autoupdate ]] && sign_item "$sparkle/Autoupdate"
  [[ -d $sparkle/Updater.app ]] && sign_item "$sparkle/Updater.app"
  sign_item "$app/Contents/Frameworks/Sparkle.framework"
  sign_item "$app"
fi

codesign --verify --deep --strict --all-architectures "$app"
ditto -c -k --keepParent "$app" "$stage/RHID-macOS.zip"

if [[ $identity != - && -n ${RHID_NOTARY_KEY_P8:-} && -n ${RHID_NOTARY_KEY_ID:-} && -n ${RHID_NOTARY_ISSUER_ID:-} ]]; then
  printf '%s' "$RHID_NOTARY_KEY_P8" | base64 --decode > "$stage/notary.p8"
  xcrun notarytool submit "$stage/RHID-macOS.zip" \
    --key "$stage/notary.p8" --key-id "$RHID_NOTARY_KEY_ID" --issuer "$RHID_NOTARY_ISSUER_ID" --wait
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  rm -f "$stage/RHID-macOS.zip"
  ditto -c -k --keepParent "$app" "$stage/RHID-macOS.zip"
fi

mv "$stage/RHID-macOS.zip" "$out/"
