#!/bin/bash
set -e

APP_NAME="WinOnMac"
APP_BUNDLE="${APP_NAME}.app"
BUILD_DIR=".build/release"

echo "Building ${APP_NAME}..."
swift build -c release

echo "Creating ${APP_BUNDLE} bundle..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${BUILD_DIR}/${APP_NAME}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

if [ -f "Sources/Bridge/WinOnMacBridge.m" ]; then
    echo "Compiling native Cocoa bridge (libWinOnMacBridge.dylib)..."
    clang -dynamiclib -O2 -framework Cocoa "Sources/Bridge/WinOnMacBridge.m" -o "${APP_BUNDLE}/Contents/Resources/libWinOnMacBridge.dylib"
    codesign --force --sign - "${APP_BUNDLE}/Contents/Resources/libWinOnMacBridge.dylib"
fi

if [ -f "AppIcon.icns" ]; then
    cp "AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>com.jjshim.WinOnMac</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>WinOnMac</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>WinOnMac이 Windows 가상머신 창 크기 및 전체화면 전환을 제어하기 위해 권한이 필요합니다.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

# Ad-hoc code sign the bundle so Gatekeeper / macOS treats it cleanly
codesign --force --deep --sign - "${APP_BUNDLE}"

# Also install into /Applications so launching never triggers ~/Documents TCC prompts
rm -rf "/Applications/${APP_BUNDLE}"
cp -R "${APP_BUNDLE}" "/Applications/${APP_BUNDLE}"

echo "Packaging ${APP_NAME}.dmg installer..."
rm -rf dmg_staging "${APP_NAME}.dmg"
mkdir -p dmg_staging
cp -R "${APP_BUNDLE}" dmg_staging/
ln -s /Applications dmg_staging/Applications
hdiutil create -volname "${APP_NAME}" -srcfolder dmg_staging -ov -format UDZO "${APP_NAME}.dmg" >/dev/null
rm -rf dmg_staging

echo "Done! Created ${APP_BUNDLE} and ${APP_NAME}.dmg"
