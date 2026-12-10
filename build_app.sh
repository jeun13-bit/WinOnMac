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
strip -x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

if [ -f "Sources/Bridge/WinOnMacBridge.m" ]; then
    echo "Compiling universal native Cocoa bridge (libWinOnMacBridge.dylib)..."
    clang -dynamiclib -arch arm64 -arch x86_64 -O3 -flto -Wl,-dead_strip -Wl,-x \
        -framework Cocoa "Sources/Bridge/WinOnMacBridge.m" \
        -o "${APP_BUNDLE}/Contents/Resources/libWinOnMacBridge.dylib"
    codesign --force --sign - "${APP_BUNDLE}/Contents/Resources/libWinOnMacBridge.dylib"
cp Icon/VMIcon.png "${APP_BUNDLE}/Contents/Resources/VMIcon.png"
fi

# SwiftUI Text and String(localized:) look strings up in Bundle.main, so the compiled
# String Catalog (.lproj folders in the SwiftPM resource bundle) must sit in Contents/Resources
RESOURCE_BUNDLE="${BUILD_DIR}/${APP_NAME}_${APP_NAME}.bundle"
LPROJ_FOUND=0
for lproj in "${RESOURCE_BUNDLE}"/Contents/Resources/*.lproj "${RESOURCE_BUNDLE}"/*.lproj; do
    [ -d "$lproj" ] || continue
    cp -R "$lproj" "${APP_BUNDLE}/Contents/Resources/"
    LPROJ_FOUND=1
done
# Korean is the source language, so the catalog compiles no ko table; an (empty) ko.lproj
# still has to exist for macOS to treat Korean as a supported localization
if [ ! -d "${APP_BUNDLE}/Contents/Resources/ko.lproj" ]; then
    mkdir -p "${APP_BUNDLE}/Contents/Resources/ko.lproj"
    printf '/* Korean is the source language: keys are the Korean strings */\n' > "${APP_BUNDLE}/Contents/Resources/ko.lproj/Localizable.strings"
fi
if [ "$LPROJ_FOUND" -eq 0 ]; then
    echo "error: no compiled .lproj found in ${RESOURCE_BUNDLE}" >&2
    exit 1
fi

# App icon from the asset catalog: macOS 26+ draws full-bleed catalog icons with its own mask,
# while a plain .icns gets shrunk into a grey frame. actool also emits a matching .icns fallback.
xcrun actool Icon/Assets.xcassets --compile "${APP_BUNDLE}/Contents/Resources" \
    --platform macosx --minimum-deployment-target 14.0 --app-icon WinOnMacIcon \
    --output-partial-info-plist "$(mktemp -d)/partial.plist" >/dev/null

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>ko</string>
        <string>en</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>com.jjshim.WinOnMac</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>WinOnMac</string>
    <key>CFBundleIconFile</key>
    <string>WinOnMacIcon</string>
    <key>CFBundleIconName</key>
    <string>WinOnMacIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.4.0</string>
    <key>CFBundleVersion</key>
    <string>5</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

# Bundle QEMU + its dylibs so the app runs without Homebrew (BUNDLE_QEMU=0 to skip).
# Built from the local Homebrew install: `brew install qemu` on the build machine only.
if [ "${BUNDLE_QEMU:-1}" = "1" ]; then
    "$(dirname "$0")/scripts/bundle_qemu.sh" "${APP_BUNDLE}"
fi

# Sign the app itself last. No --deep: it would re-sign Resources/bin/qemu-system-aarch64 without
# its hypervisor entitlement; nested code is already signed inside-out by bundle_qemu.sh.
codesign --force --sign - "${APP_BUNDLE}"
codesign --verify --strict "${APP_BUNDLE}"

# SKIP_INSTALL=1 builds without replacing /Applications/WinOnMac.app (e.g. while a VM is running)
if [ "${SKIP_INSTALL:-0}" != "1" ]; then
    rm -rf "/Applications/${APP_BUNDLE}"
    cp -R "${APP_BUNDLE}" "/Applications/${APP_BUNDLE}"
fi

echo "Packaging ${APP_NAME}.dmg installer..."
rm -rf dmg_staging "${APP_NAME}.dmg"
mkdir -p dmg_staging
cp -R "${APP_BUNDLE}" dmg_staging/
ln -s /Applications dmg_staging/Applications
hdiutil create -volname "${APP_NAME}" -srcfolder dmg_staging -ov -format UDZO "${APP_NAME}.dmg" >/dev/null
rm -rf dmg_staging

echo "Done! Created ${APP_BUNDLE} and ${APP_NAME}.dmg"
