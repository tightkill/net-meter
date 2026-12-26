#!/bin/bash
set -e
cd "$(dirname "$0")/.."

APP_NAME="NetMeter"
BUILD_DIR=".build/release"
APP_DIR="$PWD/.build/${APP_NAME}.app"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BUILD_DIR/NetMeter" "$APP_DIR/Contents/MacOS/${APP_NAME}"
cp Resources/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>NetMeter</string>
    <key>CFBundleIdentifier</key>
    <string>com.mac-utils.netmeter</string>
    <key>CFBundleName</key>
    <string>NetMeter</string>
    <key>CFBundleDisplayName</key>
    <string>NetMeter</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleVersion</key>
    <string>0.1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleSupportedPlatforms</key>
    <array><string>MacOSX</string></array>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

echo "Done: $APP_DIR"
ls -la "$APP_DIR/Contents/MacOS/"
