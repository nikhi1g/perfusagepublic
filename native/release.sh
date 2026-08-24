#!/bin/bash
# Build, sign, notarize, staple, and verify distributable artifacts.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/dist}"
ARCHS="${ARCHS:-arm64 x86_64}"

: "${DEVELOPMENT_TEAM:?DEVELOPMENT_TEAM is required for distribution signing}"
: "${CODE_SIGN_IDENTITY:?CODE_SIGN_IDENTITY is required for distribution signing}"
: "${NOTARY_KEY:?NOTARY_KEY must point to an App Store Connect .p8 key}"
: "${NOTARY_KEY_ID:?NOTARY_KEY_ID is required for notarization}"
: "${NOTARY_ISSUER:?NOTARY_ISSUER is required for notarization}"

export OUTPUT_DIR ARCHS DEVELOPMENT_TEAM CODE_SIGN_IDENTITY
export CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO

# First build an app and package it as a ZIP and DMG.
"$SCRIPT_DIR/package.sh"
APP="$OUTPUT_DIR/PerfUsage.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ARCHIVE="$OUTPUT_DIR/PerfUsage-${VERSION}-macos-universal.zip"
DMG="$OUTPUT_DIR/PerfUsage-${VERSION}-macos-universal.dmg"

# Notarize the app ZIP first so its app bundle can receive a stapled ticket.
xcrun notarytool submit "$ARCHIVE" \
  --key "$NOTARY_KEY" \
  --key-id "$NOTARY_KEY_ID" \
  --issuer "$NOTARY_ISSUER" \
  --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

# Recreate both containers so the ZIP contains the stapled app, then notarize
# and staple the DMG users will normally open.
SKIP_BUILD=1 OUTPUT_DIR="$OUTPUT_DIR" ARCHS="$ARCHS" "$SCRIPT_DIR/package.sh"
xcrun notarytool submit "$DMG" \
  --key "$NOTARY_KEY" \
  --key-id "$NOTARY_KEY_ID" \
  --issuer "$NOTARY_ISSUER" \
  --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

codesign --verify --deep --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=4 "$APP"

(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$(basename "$ARCHIVE")" "$(basename "$DMG")" > SHA256SUMS
)

printf '\nDistribution artifacts ready in %s\n' "$OUTPUT_DIR"
