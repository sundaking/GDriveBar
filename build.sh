#!/bin/zsh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
APP_LOCAL="$DIR/GDriveBar.app"
APP_INSTALL="/Applications/GDriveBar.app"
XCODE="/Applications/Xcode.app/Contents/Developer"

if [[ -d "$XCODE" ]]; then
  export DEVELOPER_DIR="$XCODE"
  SWIFTC=(xcrun swiftc)
else
  SWIFTC=(/usr/bin/swiftc)
fi

rm -rf "$APP_LOCAL"
mkdir -p "$APP_LOCAL/Contents/MacOS" "$APP_LOCAL/Contents/Resources"
cp "$DIR/Info.plist" "$APP_LOCAL/Contents/Info.plist"
if [[ -f "$DIR/AppIcon.icns" ]]; then
  cp "$DIR/AppIcon.icns" "$APP_LOCAL/Contents/Resources/AppIcon.icns"
fi

"${SWIFTC[@]}" -framework AppKit \
  -o "$APP_LOCAL/Contents/MacOS/GDriveBar" \
  "$DIR/GDriveBar.swift"

rm -rf "$APP_INSTALL"
cp -R "$APP_LOCAL" "$APP_INSTALL"

/usr/bin/codesign -s - -f --identifier com.user.gdrivebar \
  "$APP_INSTALL/Contents/MacOS/GDriveBar"
/usr/bin/codesign -s - -f --identifier com.user.gdrivebar "$APP_INSTALL"

echo "Built and installed $APP_INSTALL (toolchain: ${DEVELOPER_DIR:-Command Line Tools})"