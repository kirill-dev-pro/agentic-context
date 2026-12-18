#!/bin/sh
# Builds what a GitHub release of Agentic Context holds, in build/release/:
#
#   Agentic-Context-macOS.dmg       the app for Apple silicon, signed with a Developer ID,
#                                   and a link to Applications to drag it into; the app
#                                   carries the extension too (Settings › Install…)
#   Agentic-Context-Extension.zip   the browser extension, a folder to load unpacked
#   SHA256SUMS
#
# The names carry no version, so the page links to releases/latest/download/<name> and
# needs no change for a new release; the version is in the app and the dmg's volume name.
# The app updates itself from the latest release's Agentic-Context-macOS.dmg (Updater.swift),
# found by that name: renamed, every copy out there stops updating.
#
#   ./release.sh                                    VERSION=0.1.2 by default
#   NOTARY_PROFILE=agentic-context ./release.sh     also notarize the app and the dmg, and staple
#
# The notary profile is made once, and kept in the login keychain:
#   xcrun notarytool store-credentials agentic-context \
#     --apple-id <Apple ID> --team-id <team id> --password <app-specific password>
# Without one, the dmg is signed but not notarized: on the first launch macOS says it cannot
# check the app, and System Settings › Privacy & Security › Open Anyway lets it run.
#
# Publish: gh release create v$VERSION build/release/* --title "Agentic Context $VERSION"
set -eu
cd "$(dirname "$0")"
export VERSION=${VERSION:-0.1.2}
if [ -z "${SIGN_ID:-}" ]; then
	SIGN_ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
	[ -n "$SIGN_ID" ] || { echo "release.sh: no Developer ID Application certificate in the keychain" >&2; exit 1; }
fi
export SIGN_ID
./build.sh

APP="build/Agentic Context.app"
OUT=build/release
DMG="$OUT/Agentic-Context-macOS.dmg"
EXT="$OUT/Agentic-Context-Extension.zip"
rm -rf "$OUT"
mkdir -p "$OUT"

notarize() {
	xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
}

# the app first, so the copy dragged out of the dmg carries its own ticket
if [ -n "${NOTARY_PROFILE:-}" ]; then
	ditto -c -k --keepParent "$APP" "$OUT/app.zip"
	notarize "$OUT/app.zip"
	xcrun stapler staple "$APP"
	rm "$OUT/app.zip"
fi

STAGE=$(mktemp -d)
ditto "$APP" "$STAGE/Agentic Context.app"
ln -s /Applications "$STAGE/Applications"
# the window it opens in: 560 by 380, 128-point icons, the app left of Applications
# (Resources/dmg.DS_Store, written with Python's ds_store, so no Finder window opens here),
# and the volume's icon, the app's
cp Resources/dmg.DS_Store "$STAGE/.DS_Store"
cp Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns"
RW="$OUT/rw.dmg"
hdiutil create -quiet -volname "Agentic Context $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$RW"
rm -rf "$STAGE"
# the volume icon shows once its root has the custom-icon flag: set on the image, mounted
# out of Finder's sight
MOUNT=$(mktemp -d)
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" "$RW"
SetFile -a C "$MOUNT"
hdiutil detach -quiet "$MOUNT"
rmdir "$MOUNT" 2>/dev/null || true
hdiutil convert -quiet "$RW" -format UDZO -ov -o "$DMG"
rm -f "$RW"
codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
if [ -n "${NOTARY_PROFILE:-}" ]; then
	notarize "$DMG"
	xcrun stapler staple "$DMG"
fi

# the extension as one folder, which Load unpacked takes as it is
STAGE=$(mktemp -d)
ditto Extension "$STAGE/Agentic Context Extension"
find "$STAGE" -name '.*' -type f -delete
(cd "$STAGE" && zip -qrX extension.zip "Agentic Context Extension")
mv "$STAGE/extension.zip" "$EXT"
rm -rf "$STAGE"

(cd "$OUT" && shasum -a 256 Agentic-Context-macOS.dmg Agentic-Context-Extension.zip > SHA256SUMS)
echo "release $VERSION in $OUT:"
ls -l "$OUT"
