#!/bin/bash
# Build and archive a reproducible macOS release package.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/dist}"
ARCHS="${ARCHS:-arm64 x86_64}"

ARCHS="$ARCHS" OUTPUT_DIR="$OUTPUT_DIR" "$SCRIPT_DIR/build.sh"
APP="$OUTPUT_DIR/PerfUsage.app"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
if [[ "$ARCHS" == *" "* || "$ARCHS" == *,* ]]; then
  ARCH_LABEL="universal"
else
  ARCH_LABEL="$ARCHS"
fi

ARCHIVE="$OUTPUT_DIR/PerfUsage-${VERSION}-macos-${ARCH_LABEL}.zip"
rm -f "$ARCHIVE" "$OUTPUT_DIR/SHA256SUMS"
ditto -c -k --keepParent --norsrc --noextattr --noqtn --noacl "$APP" "$ARCHIVE"
(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$(basename "$ARCHIVE")" > SHA256SUMS
)

printf '\nPackaged: %s\n' "$ARCHIVE"
printf 'Checksums: %s\n' "$OUTPUT_DIR/SHA256SUMS"
