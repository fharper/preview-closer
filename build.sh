#!/bin/bash
# Builds Preview Closer.app into ./build and, with --install, moves it to /Applications.
# A test build gets its own bundle ID, so it never shares the installed app's
# menubar setting or permission. --release and --install build the real app.
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Preview Closer"
BUNDLE="build/${APP_NAME}.app"

# Sign with the first codesigning identity in the keychain, or ad-hoc if there
# is none. Set SIGN_ID to pick a specific one. Whatever it is, keep it stable:
# the Automation permission is tied to the signing identity, and changing it
# makes macOS ask again.
if [[ -z "${SIGN_ID:-}" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
             | sed -n 's/.*"\(.*\)"/\1/p' | head -1)"
  SIGN_ID="${SIGN_ID:--}"
fi

if [[ ! -f AppIcon.icns ]]; then
  echo "==> AppIcon.icns missing, generating it"
  ./make_icon.sh
fi

echo "==> Compiling"
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "==> Assembling ${BUNDLE}"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$BIN_DIR/PreviewCloser" "$BUNDLE/Contents/MacOS/PreviewCloser"
cp Info.plist "$BUNDLE/Contents/Info.plist"
if [[ "${1:-}" != "--release" && "${1:-}" != "--install" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.fred.previewcloser.dev" \
    -c "Set :CFBundleName Preview Closer Dev" \
    -c "Set :CFBundleDisplayName Preview Closer Dev" "$BUNDLE/Contents/Info.plist"
fi
cp AppIcon.icns "$BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> Signing as: ${SIGN_ID}"
codesign --force --options runtime \
  --entitlements PreviewCloser.entitlements \
  --sign "$SIGN_ID" "$BUNDLE"
codesign --verify --strict --verbose=2 "$BUNDLE"

if [[ "${1:-}" == "--install" ]]; then
  echo "==> Installing to /Applications"
  # Quit the running copy first, or the move lands under a live process.
  osascript -e 'tell application id "dev.fred.previewcloser" to quit' >/dev/null 2>&1 || true
  pkill -x PreviewCloser >/dev/null 2>&1 || true
  sleep 1
  rm -rf "/Applications/${APP_NAME}.app"
  mv "$BUNDLE" "/Applications/${APP_NAME}.app"
  echo "==> Launching"
  open "/Applications/${APP_NAME}.app"
fi

echo "==> Done"
