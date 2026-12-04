#!/bin/bash
set -e

if [ -d "/Library/Developer/CommandLineTools" ]; then
    export DEVELOPER_DIR="/Library/Developer/CommandLineTools"
fi

echo "🔨 Building SiriEdge (Release configuration)..."
swift build -c release --target SiriEdge

APP_NAME="SiriEdge"
BUNDLE_NAME="Magic Animations"
BUILD_DIR=".build/release"
APP_BUNDLE="${BUNDLE_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "📦 Creating macOS App Bundle: ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}"
mkdir -p "${RESOURCES_DIR}"

cp "${BUILD_DIR}/${APP_NAME}" "${MACOS_DIR}/${APP_NAME}"
cp "SiriEdge/Resources/Shaders/EdgeGlow.metal" "${RESOURCES_DIR}/EdgeGlow.metal"
cp "SiriEdge/Resources/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
cp SiriEdge/Resources/*.png "${RESOURCES_DIR}/" 2>/dev/null || true

# Copy SPM resource bundle if present
find .build -name "SiriEdge_SiriEdge.bundle" -exec cp -R {} "${RESOURCES_DIR}/" \; 2>/dev/null || true

cat > "${CONTENTS_DIR}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>SiriEdge</string>
    <key>CFBundleIdentifier</key>
    <string>com.antigravity.SiriEdge</string>
    <key>CFBundleName</key>
    <string>Magic Animations</string>
    <key>CFBundleDisplayName</key>
    <string>Magic Animations</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Magic Animations analyzes system audio locally to animate the screen edge glow to music and beats.</string>
</dict>
</plist>
EOF

codesign --force --deep --sign - "${APP_BUNDLE}"

echo "✅ Successfully generated ${APP_BUNDLE}!"
echo "🚀 You can now launch Magic Animations with: open \"${APP_BUNDLE}\""
