#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# build-app.sh — Compiles standalone OUA.app (Offload Unused Apps for macOS)
# Usage: ./build-app.sh [--install] [--version 1.0.0]
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$APP_ROOT/.." && pwd)"

INSTALL_TO_APPS=false
VERSION="1.3.1"
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install)
      INSTALL_TO_APPS=true
      shift
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

SRC="$APP_ROOT/src/OUA.swift"
ICON_MAKER_SRC="$APP_ROOT/src/oua-icon-maker.swift"
ENGINE="$APP_ROOT/src/oua-engine.sh"
ICON_SOURCE="$APP_ROOT/assets/oua-icon-source.png"
CLOUD_OVERLAY="$APP_ROOT/assets/oua-cloud-overlay.png"
DIST_DIR="$REPO_ROOT/dist"
OUT_APP="$DIST_DIR/OUA.app"

mkdir -p "$DIST_DIR"

TMP_BUILD="$(mktemp -d /tmp/oua-build.XXXXXX)"
cleanup() { rm -rf "$TMP_BUILD"; }
trap cleanup EXIT

STAGING_APP="$TMP_BUILD/OUA.app"
mkdir -p "$STAGING_APP/Contents/MacOS" "$STAGING_APP/Contents/Resources"

echo "Compiling OUA.swift (arm64, macOS 14+)..."
swiftc -O \
  -target arm64-apple-macosx14.0 \
  -framework Cocoa \
  -framework SwiftUI \
  -framework UniformTypeIdentifiers \
  "$SRC" \
  -o "$STAGING_APP/Contents/MacOS/OUA"

echo "Compiling oua-icon-maker.swift (arm64, macOS 14+)..."
swiftc -O \
  -target arm64-apple-macosx14.0 \
  -framework Cocoa \
  "$ICON_MAKER_SRC" \
  -o "$STAGING_APP/Contents/Resources/oua-icon-maker"
chmod +x "$STAGING_APP/Contents/Resources/oua-icon-maker"

echo "Embedding oua-engine.sh & oua-cloud-overlay.png inside OUA.app/Contents/Resources/..."
cp "$ENGINE" "$STAGING_APP/Contents/Resources/oua-engine.sh"
chmod +x "$STAGING_APP/Contents/Resources/oua-engine.sh"
cp "$CLOUD_OVERLAY" "$STAGING_APP/Contents/Resources/oua-cloud-overlay.png"

echo "Building macOS AppIcon.icns..."
ICONSET="$TMP_BUILD/AppIcon.iconset"
mkdir -p "$ICONSET"

swift - "$ICONSET" "$ICON_SOURCE" <<'SWIFT_ICON'
import Cocoa

let outDir = CommandLine.arguments[1]
let sourcePath = CommandLine.arguments[2]
let sourceImg = NSImage(contentsOfFile: sourcePath)

let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let size = NSSize(width: px, height: px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx

    let rect = NSRect(origin: .zero, size: size)
    let inset = CGFloat(px) * 0.085
    let cardRect = rect.insetBy(dx: inset, dy: inset)
    let radius = cardRect.width * 0.2237
    let path = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
    shadow.shadowOffset = NSSize(width: 0, height: -CGFloat(px) * 0.02)
    shadow.shadowBlurRadius = CGFloat(px) * 0.035
    shadow.set()
    NSColor.white.setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    if let img = sourceImg {
        img.draw(in: cardRect, from: NSRect(origin: .zero, size: img.size), operation: .sourceOver, fraction: 1.0)
    } else {
        NSColor.white.setFill()
        cardRect.fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    NSColor.black.withAlphaComponent(0.09).setStroke()
    path.lineWidth = max(1.0, CGFloat(px) * 0.008)
    path.stroke()

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: "\(outDir)/\(filename)"))
    }
}
SWIFT_ICON

iconutil -c icns "$ICONSET" -o "$STAGING_APP/Contents/Resources/AppIcon.icns"

cat > "$STAGING_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>OUA</string>
  <key>CFBundleExecutable</key>
  <string>OUA</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.fonsecajr.oua</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>OUA</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

echo "Signing OUA.app (identity: $SIGN_IDENTITY)..."
codesign --force --deep --sign "$SIGN_IDENTITY" "$STAGING_APP"
codesign --verify --deep --strict "$STAGING_APP"

rm -rf "$OUT_APP"
mv "$STAGING_APP" "$OUT_APP"
echo "Built standalone bundle: $OUT_APP"

if [[ "$INSTALL_TO_APPS" == true ]]; then
  echo "Installing to /Applications/OUA.app..."
  rm -rf "/Applications/OUA.app"
  cp -R "$OUT_APP" "/Applications/OUA.app"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/OUA.app" >/dev/null 2>&1 || true
  echo "Installed: /Applications/OUA.app"
fi
