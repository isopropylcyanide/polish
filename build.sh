#!/bin/bash
# Builds Polish.app, signs it with a stable local identity (so the Accessibility
# grant survives rebuilds) and installs it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

KC="$HOME/Library/Keychains/polish-signing.keychain-db"
KC_PW="polish-local-signing"
IDENTITY="Polish Local Signing"
APP_NAME="Polish"
OUT="build/$APP_NAME.app"
DEST="$HOME/Applications/$APP_NAME.app"

setup_identity() {
  if [ -f "$KC" ] && security find-certificate -c "$IDENTITY" "$KC" >/dev/null 2>&1; then return; fi
  echo "Creating local code signing identity in $KC"
  tmp=$(mktemp -d)
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$IDENTITY" \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "basicConstraints=critical,CA:false" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -out "$tmp/id.p12" -passout pass:"$KC_PW" -name "$IDENTITY"
  [ -f "$KC" ] || security create-keychain -p "$KC_PW" "$KC"
  security set-keychain-settings "$KC"
  security unlock-keychain -p "$KC_PW" "$KC"
  security import "$tmp/id.p12" -k "$KC" -P "$KC_PW" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PW" "$KC" >/dev/null
  /bin/rm -rf "$tmp"
}

echo "Compiling"
mkdir -p build
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -framework AppKit -framework SwiftUI -framework Carbon -framework ApplicationServices -framework ServiceManagement \
  Sources/*.swift -o "build/$APP_NAME"

echo "Bundling"
/bin/rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"
cp Info.plist "$OUT/Contents/Info.plist"
cp "build/$APP_NAME" "$OUT/Contents/MacOS/$APP_NAME"

echo "Signing"
setup_identity
security unlock-keychain -p "$KC_PW" "$KC"
# codesign only finds identities in the search list, so add ours for the duration of the call.
ORIG_KCS=$(security list-keychains -d user | tr -d '"' | xargs)
trap 'security list-keychains -d user -s $ORIG_KCS' EXIT
security list-keychains -d user -s $ORIG_KCS "$KC"
codesign --force --sign "$IDENTITY" --identifier com.local.polish "$OUT"
security list-keychains -d user -s $ORIG_KCS
trap - EXIT
codesign -dr - "$OUT" 2>&1 | grep designated || true

if [ "${1:-}" = "--install" ]; then
  echo "Installing to $DEST"
  pkill -x "$APP_NAME" 2>/dev/null || true
  # Quitting stops the Ollama server it started, which can take a few seconds.
  for _ in $(seq 50); do pgrep -x "$APP_NAME" >/dev/null || break; sleep 0.2; done
  mkdir -p "$HOME/Applications"
  /bin/rm -rf "$DEST"
  cp -R "$OUT" "$DEST"
  open "$DEST"
fi
echo "Done"
