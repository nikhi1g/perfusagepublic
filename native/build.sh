#!/bin/bash
# Build the native perf_usage app without installing or launching it.
# Requires full Xcode (not just Command Line Tools).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$SCRIPT_DIR"

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "ERROR: full Xcode is required."
  echo "Install Xcode from the App Store, then run:"
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  exit 1
fi

if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate
else
  echo "xcodegen not found; using the checked-in Xcode project."
  echo "Install it with 'brew install xcodegen' when project.yml changes."
fi

CONFIGURATION="${CONFIGURATION:-Release}"
DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$SCRIPT_DIR/build}"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT_DIR/dist}"
ARCHS="${ARCHS:-$(uname -m)}"
CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"
DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-}"
CODE_SIGN_INJECT_BASE_ENTITLEMENTS="${CODE_SIGN_INJECT_BASE_ENTITLEMENTS:-NO}"

rm -rf "$DERIVED_DATA_PATH"
mkdir -p "$OUTPUT_DIR"

xcodebuild \
  -project PerfUsage.xcodeproj \
  -scheme PerfUsage \
  -configuration "$CONFIGURATION" \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  ARCHS="$ARCHS" \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$CODE_SIGN_IDENTITY" \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS="$CODE_SIGN_INJECT_BASE_ENTITLEMENTS" \
  CODE_SIGNING_ALLOWED=YES \
  build

APP="$DERIVED_DATA_PATH/Build/Products/$CONFIGURATION/PerfUsage.app"
if [[ ! -d "$APP" ]]; then
  echo "ERROR: build did not produce $APP."
  exit 1
fi

DEST="$OUTPUT_DIR/PerfUsage.app"
rm -rf "$DEST"
ditto "$APP" "$DEST"

if [[ "$CONFIGURATION" == "Release" && "${STRIP_RELEASE_SYMBOLS:-1}" == "1" ]]; then
  /usr/bin/strip -S "$DEST/Contents/MacOS/PerfUsage"
  codesign --force --deep --sign "$CODE_SIGN_IDENTITY" \
    --options runtime \
    --entitlements "$SCRIPT_DIR/PerfUsage/PerfUsage.entitlements" \
    "$DEST"
fi

codesign --verify --deep --strict --verbose=2 "$DEST"

echo
echo "Built and verified: $DEST"
echo "Architecture setting: $ARCHS"
echo "No installation or launch was performed."
