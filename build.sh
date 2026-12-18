#!/bin/sh
# Builds "build/Agentic Context.app".
#
#   ./build.sh            build and sign
#   ./build.sh run        the same, then quit the running copy and start this one
#
# The app is signed with a certificate from the keychain, not ad hoc: macOS ties the
# Microphone and System Audio Recording permissions to the signature, and an ad hoc one
# changes with every build, so every build would ask again. SIGN_ID picks the certificate
# (default: the first "Apple Development" one); SIGN_ID=- signs ad hoc. A copy for other
# Macs is made by release.sh.
set -eu
cd "$(dirname "$0")"
VERSION=${VERSION:-0.1.1}
APP="build/Agentic Context.app"

swift build -c release
BIN=$(swift build -c release --show-bin-path)/AgenticContext

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Agentic Context"
sed "s/__VERSION__/$VERSION/g" Resources/Info.plist > "$APP/Contents/Info.plist"
# the icon (drawn in Resources/AppIcon.svg), and the browser extension, which Settings copies
# out for the browser to load
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
rsync -a --exclude '.*' Extension/ "$APP/Contents/Resources/Extension/"

if [ -z "${SIGN_ID:-}" ]; then
	SIGN_ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
	[ -n "$SIGN_ID" ] || SIGN_ID=-
fi
# a Developer ID signature (release.sh) carries a secure timestamp, which notarization asks for
case "$SIGN_ID" in "Developer ID"*) TIMESTAMP=--timestamp ;; *) TIMESTAMP=--timestamp=none ;; esac
codesign --force --options runtime $TIMESTAMP --entitlements Resources/AgenticContext.entitlements --sign "$SIGN_ID" "$APP"
codesign --verify --strict "$APP"
echo "built $APP ($VERSION, signed: $SIGN_ID)"

if [ "${1:-}" = run ]; then
	osascript -e 'tell application id "dev.kcrz.agentic-context" to quit' >/dev/null 2>&1 || true
	sleep 1
	open "$APP"
fi
