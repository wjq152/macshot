#!/bin/bash
# Build a drag-to-install disk image from the verified NicShot bundle.
set -euo pipefail
cd "$(dirname "$0")/../.."
dir="$PWD/build/NicShot"
app="$dir/NicShot.app"
info="$app/Contents/Info.plist"
base="${DERIVED_DATA:-$PWD/build/NicShotDerived}"
export SPARKLE_BIN="${SPARKLE_BIN:-$base/SourcePackages/artifacts/sparkle/Sparkle/bin}"
account=com.wjq152.nicshot
read_info() { plutil -extract "$1" raw "$info"; }
[[ "$(read_info CFBundleIdentifier)" == "$account" ]]
[[ "$(read_info SUFeedURL)" == "https://github.com/wjq152/macshot/releases/latest/download/appcast.xml" ]]
[[ "$(read_info SUPublicEDKey)" == "$("$SPARKLE_BIN/generate_keys" --account "$account" -p)" ]] || {
    echo "Sparkle public key does not match this build" >&2
    exit 1
}
codesign --verify --deep --strict "$app"
stage="$(mktemp -d "$dir/dmg.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image"
ditto "$app" "$stage/image/NicShot.app"
ln -s /Applications "$stage/image/Applications"
cp LICENSE "$stage/image/LICENSE.txt"
hdiutil create -quiet -volname NicShot -fs HFS+ -format UDZO -srcfolder "$stage/image" "$stage/NicShot.dmg"
hdiutil verify -quiet "$stage/NicShot.dmg"
mv "$stage/NicShot.dmg" "$dir/NicShot.dmg"
scripts/local-ocr/release-nicshot.sh "$dir/NicShot.dmg" "$(read_info CFBundleShortVersionString)" "$(read_info CFBundleVersion)" "$@"
