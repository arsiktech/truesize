#!/bin/zsh
# Builds dist/Truesize.app (release, ad-hoc signed). Usage: scripts/build-app.sh
set -eu
cd "${0:A:h}/.."
swift build -c release --product Truesize
APP=dist/Truesize.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Truesize "$APP/Contents/MacOS/Truesize"
if [[ ! -f assets/Truesize.icns ]]; then swift scripts/make-icon.swift assets; fi
cp assets/Truesize.icns "$APP/Contents/Resources/Truesize.icns"
VERSION=$(git describe --tags --always 2>/dev/null || echo dev)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Truesize</string>
  <key>CFBundleDisplayName</key><string>Truesize</string>
  <key>CFBundleIdentifier</key><string>tech.arsik.truesize</string>
  <key>CFBundleExecutable</key><string>Truesize</string>
  <key>CFBundleIconFile</key><string>Truesize</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
</dict>
</plist>
PLIST
# A stable signing identity keeps the Full Disk Access grant across rebuilds
# (an ad-hoc signature changes every build, so macOS forgets the grant).
SIGN_ID=${SIGN_ID:-"Hermes Local Signing"}
if security find-identity -v -p codesigning | grep -q "$SIGN_ID"; then
  codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"
else
  echo "signing identity '$SIGN_ID' not found; using ad-hoc (Full Disk Access must be re-granted after each build)"
  codesign --force --sign - --timestamp=none "$APP"
fi
echo "built $APP ($VERSION)"
