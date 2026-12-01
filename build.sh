#!/bin/zsh
# Builds a universal (Apple silicon + Intel) "Mac Activity.app" into ./build.
#   ./build.sh            build the app
#   ./build.sh --install  also copy it to /Applications and open it
#   ./build.sh --dmg      also produce build/MacActivity-<version>.dmg
set -e
cd "${0:A:h}"
APP="build/Mac Activity.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" resources/Info.plist)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/obj
for ARCH in arm64 x86_64; do
  swiftc -O -target "$ARCH-apple-macos12.0" src/MacActivity.swift -o "build/obj/MacActivity-$ARCH"
done
lipo -create build/obj/MacActivity-arm64 build/obj/MacActivity-x86_64 -output "$APP/Contents/MacOS/MacActivity"
cp src/mac-activity.py "$APP/Contents/Resources/mac-activity.py"
cp resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/MacActivity"))"

if [[ " $* " == *" --dmg "* ]]; then
  DMG="build/MacActivity-$VERSION.dmg"
  STAGE=$(mktemp -d)
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  rm -f "$DMG"
  hdiutil create -volname "Mac Activity" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
  echo "Built $DMG"
fi

if [[ " $* " == *" --install "* ]]; then
  pkill -x MacActivity 2>/dev/null || true
  rm -rf "/Applications/Mac Activity.app"
  cp -R "$APP" "/Applications/Mac Activity.app"
  xattr -dr com.apple.quarantine "/Applications/Mac Activity.app" 2>/dev/null || true
  open "/Applications/Mac Activity.app"
fi
