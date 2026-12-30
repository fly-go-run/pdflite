#!/bin/zsh
# Build a universal release, sign it with Developer ID, notarize it and package it as a DMG.
#
#   ASC_KEY_PATH=... ASC_KEY_ID=... ASC_ISSUER_ID=... scripts/release-dmg.sh
#
# Output: build/release/PDFLite-<version>.dmg and its .sha256
set -euo pipefail
cd "$(dirname "$0")/.."
: "${ASC_KEY_PATH:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}"
IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
OUT="$PWD/build/release"
mkdir -p "$OUT"

xcodegen generate --quiet
xcodebuild -project PDFLite.xcodeproj -scheme PDFLite -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$OUT/derived" \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  -quiet build

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
APP="$STAGING/PDFLite.app"
ditto "$OUT/derived/Build/Products/Release/PDFLite.app" "$APP"
# The project signs ad hoc for local builds; replace that with a notarizable signature.
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
DMG="$OUT/PDFLite-$VERSION.dmg"
ln -s /Applications "$STAGING/Applications"
hdiutil create -volname "PDFLite $VERSION" -srcfolder "$STAGING" -ov -format UDZO "$DMG" >/dev/null
codesign --force --timestamp --sign "$IDENTITY" "$DMG"

xcrun notarytool submit "$DMG" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
xcrun stapler staple "$DMG"
(cd "$OUT" && shasum -a 256 "PDFLite-$VERSION.dmg" | tee "PDFLite-$VERSION.dmg.sha256")
