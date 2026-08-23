#!/bin/bash
# Install an already-built app. This script never launches or stops it.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP="${APP:-$ROOT_DIR/dist/PerfUsage.app}"
DESTINATION="${DESTINATION:-/Applications/PerfUsage.app}"

if [[ ! -d "$APP" ]]; then
  echo "ERROR: app not found at $APP"
  echo "Run ./native/build.sh first."
  exit 1
fi

if pgrep -x PerfUsage >/dev/null 2>&1; then
  echo "ERROR: PerfUsage is running. Quit it before installing."
  exit 1
fi

mkdir -p "$(dirname "$DESTINATION")"
rm -rf "$DESTINATION"
ditto "$APP" "$DESTINATION"
codesign --verify --deep --strict --verbose=2 "$DESTINATION"

echo "Installed and verified: $DESTINATION"
echo "Launch it with: open '$DESTINATION'"
