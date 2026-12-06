#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
xcodebuild -version
xcodebuild -project OVHPanel.xcodeproj -scheme OVHPanel -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$work/DerivedData" build \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO

mkdir -p "$work/Payload" dist
app="$work/Payload/OVHPanel.app"
ditto "$work/DerivedData/Build/Products/Release-iphoneos/OVHPanel.app" "$app"
bin="$app/OVHPanel"
test "$(lipo -archs "$bin")" = arm64
platform="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleSupportedPlatforms:0' "$app/Info.plist")"
test "$platform" = iPhoneOS
display_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$app/Info.plist")"
test "$display_name" = '幻影狙击手'
/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$app/Info.plist" | grep -Fx AppIcon
test -s "$app/Assets.car"
xcrun vtool -show-build "$bin" | grep -Eq '^[[:space:]]+platform IOS[[:space:]]*$'
test ! -e "$app/embedded.mobileprovision"
test ! -e "$app/_CodeSignature"
load_commands="$(otool -l "$bin")"
if [[ "$load_commands" == *LC_CODE_SIGNATURE* ]]; then
  echo 'Unexpected code signature on the device executable' >&2
  exit 1
fi

ipa=OVHPanel-unsigned-arm64.ipa
ditto -c -k --keepParent "$work/Payload" "$work/$ipa"
cp "$work/$ipa" "dist/$ipa"
(cd dist && shasum -a 256 "$ipa" > "$ipa.sha256")
printf 'Verified unsigned %s arm64: %s\n' "$platform" "dist/$ipa"
