#!/bin/zsh
# Build 'DVD Stash.app' using only Command Line Tools (no Xcode required).
# ponytail: skips asset catalog compilation (actool needs full Xcode) — the app
# uses no bundled images, only an accent color placeholder, so nothing is lost.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/DVD Stash.app"
SDK=$(xcrun --show-sdk-path)

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -parse-as-library -swift-version 5 \
  -sdk "$SDK" -target arm64-apple-macos14.0 \
  DVDtoMP4/**/*.swift \
  -o "$APP/Contents/MacOS/DVD Stash"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>DVD Stash</string>
    <key>CFBundleIdentifier</key><string>com.dvd2mp4.DVDtoMP4</string>
    <key>CFBundleName</key><string>DVD Stash</string>
    <key>CFBundleDisplayName</key><string>DVD Stash</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSMultipleInstancesProhibited</key><true/>
    <!-- Without declared document types, LaunchServices only passes files at
         launch — a RUNNING app silently never receives open events. -->
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>DVD Source or Video</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.iso-image</string>
                <string>public.folder</string>
                <string>public.movie</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# HandBrake preset ships inside the app (same as the Xcode build).
cp ../handbrake/UserPresets.json "$APP/Contents/Resources/"

# Unsandboxed: personal-use app, full user file access, network OK.
# Prefer the stable local "DVDtoMP4 Dev" cert so TCC grants (Documents access
# for repo logs) survive rebuilds; fall back to ad-hoc if it isn't trusted yet.
if security find-identity -v -p codesigning 2>/dev/null | grep -q "DVDtoMP4 Dev"; then
  codesign --force --sign "DVDtoMP4 Dev" "$APP"
else
  codesign --force --sign - "$APP"
fi

# Standalone contactsheet tool (AppKit image gen; runs headless). Both the
# catalog script and the app pipeline invoke this one binary.
if [ -f ../tools/ContactSheet.swift ]; then
  swiftc -O -sdk "$SDK" -target arm64-apple-macos14.0 ../tools/ContactSheet.swift -o build/contactsheet
  echo "Built: $PWD/build/contactsheet"
fi

echo "Built: $PWD/$APP"
