#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(tr -d '[:space:]' < VERSION)"
ARCH="$(uname -m)"
APP_DIR="$ROOT/dist/NyaRemoteControl.app"
OUT_DIR="$ROOT/release"
DMG_NAME="NyaRemoteControl_${VERSION}_macos-${ARCH}.dmg"

if [ ! -d "$APP_DIR" ]; then
    "$ROOT/scripts/build-app.sh"
fi

mkdir -p "$OUT_DIR"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R "$APP_DIR" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT_DIR/$DMG_NAME" "$OUT_DIR/$DMG_NAME.sha256"
hdiutil create -volname "NyaRemoteControl" -srcfolder "$STAGE" -ov -format UDZO "$OUT_DIR/$DMG_NAME"
(cd "$OUT_DIR" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256")
echo "==> Packaged: $OUT_DIR/$DMG_NAME"
