#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
export CONFIGURATION=Release
./Scripts/build.sh
app="$root/build/Xcode/Build/Products/Release/FujiSync.app"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")"
output="$root/build/FujiSync-$version-universal.dmg"
stage="$(mktemp -d "$root/build/dmg.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

cli_dir="$(swift build --configuration release --arch arm64 --arch x86_64 --scratch-path "$root/build/SwiftPM" --show-bin-path)"
ditto "$app" "$stage/FujiSync.app"
ditto "$cli_dir/fuji-diagnostics" "$stage/fuji-diagnostics"
ditto "$root/THIRD_PARTY_LICENSES.md" "$stage/Third-Party Licenses.md"
mkdir -p "$stage/Licenses"
ditto "$root/LICENSE" "$stage/Licenses/FujiSync-MIT.txt"
ditto "$root/Sources/CFuji/vendor/libfuji/LICENSE" "$stage/Licenses/libfuji-MIT.txt"
ditto "$root/Sources/CFuji/vendor/libpict/LICENSE" "$stage/Licenses/libpict-Apache-2.0.txt"
ln -s /Applications "$stage/Applications"

hdiutil create -quiet -ov -volname "FujiSync $version" -srcfolder "$stage" -fs HFS+ -format UDZO "$output"
if [[ -n "${FUJISYNC_SIGN_IDENTITY:-}" ]]; then
  codesign --force --timestamp --sign "$FUJISYNC_SIGN_IDENTITY" "$output"
fi
if [[ -n "${FUJISYNC_NOTARY_PROFILE:-}" ]]; then
  if [[ -z "${FUJISYNC_SIGN_IDENTITY:-}" ]]; then
    echo "Notarization requires FUJISYNC_SIGN_IDENTITY." >&2
    exit 2
  fi
  xcrun notarytool submit "$output" --keychain-profile "$FUJISYNC_NOTARY_PROFILE" --wait
  xcrun stapler staple "$output"
  xcrun stapler validate "$output"
fi
hdiutil verify -quiet "$output"
(
  cd "$root/build"
  shasum -a 256 "${output##*/}" > "${output##*/}.sha256"
)
echo "DMG: $output"
