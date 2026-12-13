#!/usr/bin/env bash
# Reproducible zero-dependency Pure Swift builder for Gravdex.app
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="${APP_NAME:-Gravdex}"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-com.fangliang.gravdex}"
VERSION="$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' "$ROOT/swift/Sources/GravdexCore/Models.swift" | head -n 1)"
VERSION="${VERSION:-4.2.0}"
BUILD_DIR="$ROOT/swift/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
INSTALL_DEST="${INSTALL_DEST:-/Applications/${APP_NAME}.app}"

if [[ -z "$APP_NAME" || "$APP_NAME" == */* || "$APP_NAME" == "." || "$APP_NAME" == ".." ]]; then
  echo "Invalid application name" >&2
  exit 1
fi
if [[ "${1:-}" == "--install" && ( -e "$INSTALL_DEST" || -L "$INSTALL_DEST" ) ]]; then
  if [[ -L "$INSTALL_DEST" || "$INSTALL_DEST" != *.app || ! -d "$INSTALL_DEST" ||
        ! -x "$INSTALL_DEST/Contents/MacOS/$APP_NAME" ||
        "$(plutil -extract CFBundleIdentifier raw -o - "$INSTALL_DEST/Contents/Info.plist" 2>/dev/null)" != "$BUNDLE_ID" ]]; then
    echo "Refusing to replace a destination that is not the expected application bundle." >&2
    exit 1
  fi
fi

echo "==> Generating Retina App Icon (.icns)..."
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/Gravdex.iconset"
PNG_1024="$BUILD_DIR/AppIcon-1024.png"
swift "$ROOT/macos/generate_icon.swift" "$PNG_1024"

for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$PNG_1024" --out "$BUILD_DIR/Gravdex.iconset/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$PNG_1024" --out "$BUILD_DIR/Gravdex.iconset/icon_${sz}x${sz}@2x.png" >/dev/null
done
iconutil -c icns "$BUILD_DIR/Gravdex.iconset" -o "$BUILD_DIR/Gravdex.icns"

echo "==> Compiling native Swift app and hook (${APP_NAME} v${VERSION})..."
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

swiftc -O -parse-as-library -emit-library -static -emit-module -module-name GravdexCore \
  -emit-module-path "$BUILD_DIR/GravdexCore.swiftmodule" "$ROOT"/swift/Sources/GravdexCore/*.swift \
  -target "$(uname -m)-apple-macos13.0" -o "$BUILD_DIR/libGravdexCore.a"
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos13.0" -I "$BUILD_DIR" -L "$BUILD_DIR" -lGravdexCore -lsqlite3 \
  "$ROOT/swift/Sources/Gravdex/AppMain.swift" \
  -o "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"

swiftc -O -parse-as-library -target "$(uname -m)-apple-macos13.0" \
  "$ROOT/swift/Sources/GravdexCore/RelaySocket.swift" "$ROOT/swift/GravdexHook.swift" \
  -o "$APP_BUNDLE/Contents/MacOS/GravdexHook"
codesign --force --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE/Contents/MacOS/GravdexHook"

cp "$BUILD_DIR/Gravdex.icns" "$APP_BUNDLE/Contents/Resources/Gravdex.icns"

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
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
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$APP_BUNDLE" >/dev/null

if [[ "${1:-}" == "--install" ]]; then
  echo "==> Installing to ${INSTALL_DEST}..."
  install_dir="$(dirname "$INSTALL_DEST")"
  staging="${install_dir}/.${APP_NAME}.app.staging.$$"
  mkdir "$staging"
  trap 'rm -rf "$staging"' EXIT
  ditto "$APP_BUNDLE" "$staging"
  codesign --force --deep --sign "$CODESIGN_IDENTITY" "$staging"
  codesign --verify --deep --strict "$staging"
  if [[ -e "$INSTALL_DEST" ]]; then
    # After the atomic exchange, staging holds the previous signed bundle.
    swift "$ROOT/swift/SwapBundles.swift" "$staging" "$INSTALL_DEST"
    if ! codesign --verify --deep --strict "$INSTALL_DEST"; then
      trap - EXIT
      swift "$ROOT/swift/SwapBundles.swift" "$staging" "$INSTALL_DEST"
      rm -rf "$staging"
      exit 1
    fi
    # Replacing the HTTP server bundle does not refresh the client's tool metadata.
    echo "==> If new Codex cards are missing, wait until the updated Gravdex is running and all calls have finished."
    echo "    In Antigravity choose Plugins → Installed → MCP Servers → codex → ⋮ → Restart. Keep your wires connected."
  else
    mv "$staging" "$INSTALL_DEST"
  fi
  echo "==> Installed cleanly: ${INSTALL_DEST}"
fi

ls -lh "$APP_BUNDLE/Contents/MacOS/${APP_NAME}"
du -sh "$APP_BUNDLE"
