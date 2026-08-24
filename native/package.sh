#!/bin/bash
# Build and archive a macOS app as ZIP and drag-to-Applications DMG.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/dist}"
ARCHS="${ARCHS:-arm64 x86_64}"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  ARCHS="$ARCHS" OUTPUT_DIR="$OUTPUT_DIR" "$SCRIPT_DIR/build.sh"
fi

APP="$OUTPUT_DIR/PerfUsage.app"
if [[ ! -d "$APP" ]]; then
  echo "ERROR: app not found at $APP. Run the build first."
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
if [[ "$ARCHS" == *" "* || "$ARCHS" == *,* ]]; then
  ARCH_LABEL="universal"
else
  ARCH_LABEL="$ARCHS"
fi

ARCHIVE="$OUTPUT_DIR/PerfUsage-${VERSION}-macos-${ARCH_LABEL}.zip"
DMG="$OUTPUT_DIR/PerfUsage-${VERSION}-macos-${ARCH_LABEL}.dmg"
rm -f "$ARCHIVE" "$DMG" "$OUTPUT_DIR/SHA256SUMS"

ditto -c -k --keepParent --norsrc --noextattr --noqtn --noacl "$APP" "$ARCHIVE"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/perfusage-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto --norsrc --noextattr --noqtn --noacl "$APP" "$STAGE/PerfUsage.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "PerfUsage" -srcfolder "$STAGE" \
  -ov -format UDZO "$DMG" >/dev/null

(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$(basename "$ARCHIVE")" "$(basename "$DMG")" > SHA256SUMS
)

printf '\nPackaged ZIP: %s\n' "$ARCHIVE"
printf 'Packaged DMG: %s\n' "$DMG"
printf 'Checksums: %s\n' "$OUTPUT_DIR/SHA256SUMS"
