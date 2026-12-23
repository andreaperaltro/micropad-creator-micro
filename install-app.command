#!/bin/bash
# Builds the MicroPad app and installs it in /Applications.
cd "$(dirname "$0")"
HERE="$(pwd)"
# Everything printed in the Terminal is also saved here:
exec > >(tee "$HERE/log-app.txt") 2>&1
trap 'RC=$?; if [ $RC -ne 0 ]; then echo; echo "Something went wrong (see above). Press Return to close."; read -r _; else echo; echo "Done: you can close this window."; fi' EXIT
set -e

[ -x /opt/homebrew/bin/brew ] && eval "$(/opt/homebrew/bin/brew shellenv)"
[ -x /usr/local/bin/brew ] && eval "$(/usr/local/bin/brew shellenv)"

echo "== MicroPad · app =="

if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Apple Command Line Tools are required."
  echo "The installer will open: finish it, then run this script again."
  xcode-select --install || true
  exit 1
fi

# Build outside the project folder so cloud-synced folders don't sync thousands of temp files.
BUILD="$HOME/Library/Caches/MicroPad-build"
echo "Building…"
swift build -c release --package-path "$HERE/app" --scratch-path "$BUILD"

APP="/Applications/MicroPad.app"

# Back up your configuration before updating: one dated folder per install, the last 10 are kept.
CONF="$HOME/Library/Application Support/MicroPad"
if ls "$CONF"/*.json >/dev/null 2>&1; then
  DEST="$HERE/config-backup/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$DEST"
  cp "$CONF"/*.json "$DEST/"
  ls -d "$HERE"/config-backup/2*/ | sort -r | tail -n +11 | while IFS= read -r old; do rm -rf "$old"; done
  echo "Configuration backed up to config-backup/"
fi

# macOS ties permissions to the app's signature. An ad-hoc signature changes with every build, so a
# certificate made once on this Mac (it never leaves your login keychain) is used instead.
CERT="MicroPad Local Signing"
KEYCHAIN="${MICROPAD_KEYCHAIN:-$(security default-keychain -d user | sed 's/^ *"//; s/"$//')}"
have_cert() { security find-identity -p codesigning "$KEYCHAIN" | grep -q "\"$CERT\""; }
make_cert() (
  set -e
  T="$(mktemp -d)"
  trap 'rm -rf "$T"' EXIT
  printf '%s\n' '[req]' 'distinguished_name=dn' 'x509_extensions=ext' 'prompt=no' '[dn]' "CN=$CERT" \
    '[ext]' 'basicConstraints=critical,CA:false' 'keyUsage=critical,digitalSignature' \
    'extendedKeyUsage=critical,codeSigning' > "$T/c.cnf"
  P="$(uuidgen)"
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$T/c.cnf" -keyout "$T/k.pem" -out "$T/c.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$T/k.pem" -in "$T/c.pem" -name "$CERT" -out "$T/c.p12" -passout "pass:$P"
  security import "$T/c.p12" -k "$KEYCHAIN" -P "$P" -T /usr/bin/codesign >/dev/null
)
requirement() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^.*designated => //p'; }
if ! have_cert; then
  echo "Creating a signing certificate for this Mac (once)…"
  make_cert || true
fi
OLD_REQ="$(requirement "$APP" || true)"

pkill -x MicroPad 2>/dev/null || true
sleep 0.5
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/release/MicroPad" "$APP/Contents/MacOS/MicroPad"
cp "$HERE/app/Info.plist" "$APP/Contents/Info.plist"
echo "Signing… (if macOS asks to use the key \"$CERT\", type your Mac password and choose Always Allow)"
if ! { have_cert && codesign --force --keychain "$KEYCHAIN" --sign "$CERT" "$APP"; }; then
  echo "Certificate not usable: signing ad hoc (macOS will ask for the permissions at every update)."
  codesign --force --sign - "$APP"
fi

# Same signature as before: permissions stay. Different one: reset them so macOS asks cleanly.
NEW_REQ="$(requirement "$APP" || true)"
if [ -n "$NEW_REQ" ] && [ "$NEW_REQ" = "$OLD_REQ" ]; then SAME=1; else SAME=0; fi
if [ "$SAME" = 0 ]; then
  tccutil reset Accessibility io.github.micropad >/dev/null 2>&1 || true
  tccutil reset SystemPolicyAllFiles io.github.micropad >/dev/null 2>&1 || true
fi

echo
echo "Installed in $APP. Launching it."
if [ "$SAME" = 1 ]; then
  echo "Same signature as the previous version: the permissions should still be on."
else
  echo "macOS will ask for Accessibility permission: turn on the switch next to MicroPad."
  echo "(macOS 27: Privacy & Security → the list of apps that can bypass system and app protections.)"
  echo "For notification alerts, also turn MicroPad on in Privacy & Security → Full Disk Access."
fi
open "$APP"
