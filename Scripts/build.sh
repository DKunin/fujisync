#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
configuration="${CONFIGURATION:-Release}"
case "$configuration" in
  Debug|Release) ;;
  *) echo "CONFIGURATION must be Debug or Release." >&2; exit 2 ;;
esac
out="$root/build"
mkdir -p "$out"

xcodebuild -project FujiSync.xcodeproj -scheme FujiSync -configuration "$configuration" \
  -destination 'generic/platform=macOS' -derivedDataPath "$out/Xcode" \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO -quiet build
app="$out/Xcode/Build/Products/$configuration/FujiSync.app"
if [[ -n "${FUJISYNC_SIGN_IDENTITY:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$FUJISYNC_SIGN_IDENTITY" "$app"
fi
codesign --verify --strict "$app"
lipo "$app/Contents/MacOS/FujiSync" -verify_arch arm64
lipo "$app/Contents/MacOS/FujiSync" -verify_arch x86_64

swift build --configuration release --arch arm64 --arch x86_64 --scratch-path "$out/SwiftPM" --product fuji-diagnostics -q
cli_dir="$(swift build --configuration release --arch arm64 --arch x86_64 --scratch-path "$out/SwiftPM" --show-bin-path)"
cli="$cli_dir/fuji-diagnostics"
lipo "$cli" -verify_arch arm64
lipo "$cli" -verify_arch x86_64
if [[ -n "${FUJISYNC_SIGN_IDENTITY:-}" ]]; then
  codesign --force --options runtime --timestamp --sign "$FUJISYNC_SIGN_IDENTITY" "$cli"
else
  codesign --force --sign - "$cli"
fi
codesign --verify --strict "$cli"

echo "App: $app"
echo "CLI: $cli"
