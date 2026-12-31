#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# build-dmg.sh — Packages dist/OUA.app into distributable dist/OUA-<version>.dmg
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$APP_ROOT/.." && pwd)"

VERSION="${1:-1.1.2}"
DIST_DIR="$REPO_ROOT/dist"
SRC_APP="$DIST_DIR/OUA.app"
OUT_DMG="$DIST_DIR/OUA-${VERSION}.dmg"

if [[ ! -d "$SRC_APP" ]]; then
  echo "Building OUA.app first..."
  "$SCRIPT_DIR/build-app.sh" --version "$VERSION"
fi

TMP_DMG_DIR="$(mktemp -d /tmp/oua-dmg.XXXXXX)"
cleanup() { rm -rf "$TMP_DMG_DIR"; }
trap cleanup EXIT

cp -R "$SRC_APP" "$TMP_DMG_DIR/OUA.app"
ln -s /Applications "$TMP_DMG_DIR/Applications"

rm -f "$OUT_DMG"
echo "Creating compressed DMG: $OUT_DMG..."
hdiutil create \
  -volname "OUA ${VERSION}" \
  -srcfolder "$TMP_DMG_DIR" \
  -ov \
  -format UDZO \
  "$OUT_DMG"

shasum -a 256 "$OUT_DMG" > "${OUT_DMG}.sha256"
echo "Done! DMG ready at: $OUT_DMG"
cat "${OUT_DMG}.sha256"
