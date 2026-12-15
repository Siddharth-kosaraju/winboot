#!/bin/bash
# Builds dist/Winboot-<version>.dmg from source. Needs only Apple's Command
# Line Tools (xcode-select --install); no Xcode, Homebrew or network.
#
# Optional, for distribution without Gatekeeper warnings (needs a paid Apple
# Developer account):
#   SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"
#   NOTARY_PROFILE=<profile saved with: xcrun notarytool store-credentials>
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(cat "$ROOT/VERSION")"
BUILD="$ROOT/build"; DIST="$ROOT/dist"
# The version is in the name, so copies cannot be confused.
APP="$BUILD/Winboot $VERSION.app"; STAGE="$BUILD/dmg"
DMG="$DIST/Winboot-$VERSION.dmg"
MIN_MACOS=13.0
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
GUIDE="How to use Winboot.txt"

"$ROOT/scripts/build-wimlib.sh"

echo "app: compiling"
mkdir -p "$BUILD" "$DIST"
for ARCH in arm64 x86_64; do
  swiftc -swift-version 5 -O -parse-as-library -target "$ARCH-apple-macosx$MIN_MACOS" \
    "$ROOT"/Sources/Core/*.swift "$ROOT"/Sources/App/*.swift -o "$BUILD/Winboot-$ARCH" \
    2> "$BUILD/swift-$ARCH.log" || { cat "$BUILD/swift-$ARCH.log" >&2; exit 1; }
done

echo "app: assembling"
rm -rf "$BUILD"/Winboot*.app
mkdir -p "$APP/Contents/"{MacOS,Helpers,Resources/Licenses}
lipo -create "$BUILD/Winboot-arm64" "$BUILD/Winboot-x86_64" -output "$APP/Contents/MacOS/Winboot"
cp "$BUILD/wimlib/wimlib-imagex" "$APP/Contents/Helpers/"
sed "s/@VERSION@/$VERSION/g" "$ROOT/Resources/$GUIDE" > "$APP/Contents/Resources/$GUIDE"
sed -e "s/@VERSION@/$VERSION/g" -e "s/@MIN_MACOS@/$MIN_MACOS/g" "$ROOT/Resources/Info.plist" > "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"
# The GPL requires shipping wimlib's license and source along with the binary.
LIC="$APP/Contents/Resources/Licenses"
tar xzf "$ROOT/vendor/wimlib-1.14.5.tar.gz" -C "$LIC" --strip-components 1 \
  wimlib-1.14.5/COPYING wimlib-1.14.5/COPYING.GPLv3 wimlib-1.14.5/COPYING.LGPL
cp "$ROOT/vendor/wimlib-1.14.5.tar.gz" "$ROOT/scripts/build-wimlib.sh" "$LIC/"
swiftc -swift-version 5 "$ROOT/scripts/make-icon.swift" -o "$BUILD/make-icon"
"$BUILD/make-icon" "$BUILD/Winboot.iconset"
iconutil -c icns "$BUILD/Winboot.iconset" -o "$APP/Contents/Resources/Winboot.icns"

echo "app: checking privacy"
for BIN in "$APP/Contents/MacOS/Winboot" "$APP/Contents/Helpers/wimlib-imagex"; do
  if { nm -u "$BIN"; otool -L "$BIN"; } 2>/dev/null | grep -iE '_(socket|connect|getaddrinfo|gethostby.*|sendto|recvfrom|curl_.*)$|URLSession|URLConnection|CFSocket|CFHTTP|_nw_|CFNetwork|Network\.framework|WebKit'; then
    echo "error: $BIN uses a networking API" >&2; exit 1
  fi
  if strings -a "$BIN" | grep -F "$HOME"; then
    echo "error: $BIN contains a personal path" >&2; exit 1
  fi
done

echo "app: signing"
SIGN=(codesign --force --sign "$SIGN_IDENTITY")
[[ "$SIGN_IDENTITY" == "-" ]] || SIGN+=(--options runtime --timestamp)
xattr -cr "$APP"
"${SIGN[@]}" "$APP/Contents/Helpers/wimlib-imagex"
"${SIGN[@]}" "$APP"
codesign --verify --deep --strict "$APP"

echo "dmg: packing"
rm -rf "$STAGE" "$DMG"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
cp "$APP/Contents/Resources/$GUIDE" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Winboot $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  codesign --sign "$SIGN_IDENTITY" --timestamp "$DMG"
  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
  fi
fi
hdiutil verify -quiet "$DMG"
echo "done: $DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '))"
