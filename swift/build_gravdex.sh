#!/usr/bin/env bash
# Reproducible zero-dependency Pure Swift builder for /Applications/Gravdex.app (v4.0.0)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Gravdex"
BUNDLE_ID="com.fangliang.gravdex"
VERSION="4.0.0"
BUILD_DIR="$ROOT/swift/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
INSTALL_DEST="/Applications/${APP_NAME}.app"

echo "==> Generating Retina App Icon (.icns)..."
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/Gravdex.iconset"
PNG_1024="$ROOT/macos/assets/AppIcon-1024.png"
swift "$ROOT/macos/generate_icon.swift" "$PNG_1024"

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$PNG_1024" --out "$BUILD_DIR/Gravdex.iconset/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$PNG_1024" --out "$BUILD_DIR/Gravdex.iconset/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$BUILD_DIR/Gravdex.iconset" -o "$BUILD_DIR/Gravdex.icns"

echo "==> Compiling 100% Pure Swift single binary (${APP_NAME} v${VERSION})..."
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

swiftc -O -parse-as-library \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework SwiftUI \
  -framework UserNotifications \
  "$ROOT/swift/Sources/Gravdex/Models.swift" \
  "$ROOT/swift/Sources/Gravdex/Stores.swift" \
  "$ROOT/swift/Sources/Gravdex/CodexEngine.swift" \
  "$ROOT/swift/Sources/Gravdex/MCPServer.swift" \
  "$ROOT/swift/Sources/Gravdex/CLISubcommands.swift" \
  "$ROOT/swift/Sources/Gravdex/CanvasComponents.swift" \
  "$ROOT/swift/Sources/Gravdex/TopologyView.swift" \
  "$ROOT/swift/Sources/Gravdex/Views.swift" \
  "$ROOT/swift/Sources/Gravdex/AppMain.swift" \
  -o "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"

cp "$BUILD_DIR/Gravdex.icns" "$APP_BUNDLE/Contents/Resources/Gravdex.icns"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>Gravdex</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
  </dict>
</dict>
</plist>
EOF

echo "==> Ad-hoc code signing ${APP_NAME}.app..."
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null

if [[ "${1:-}" == "--install" ]]; then
  echo "==> Installing to ${INSTALL_DEST}..."
  rm -rf "$INSTALL_DEST"
  cp -R "$APP_BUNDLE" "$INSTALL_DEST"
  codesign --force --deep --sign - "$INSTALL_DEST" >/dev/null
  echo "==> Installed cleanly: ${INSTALL_DEST}"
fi

ls -lh "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"
du -sh "$APP_BUNDLE"
