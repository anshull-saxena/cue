#!/usr/bin/env bash
# Run once, so that macOS keeps Cue's permissions over every update.
# Usage: Scripts/keep-permissions.sh
#
# Without a certificate each build looks like another app to macOS, and it asks for everything again. This
#   1. makes a certificate of your own, "Cue Local Development", in your login keychain, trusted for signing code only
#   2. builds, signs and installs Cue with it
#   3. removes the permissions given to earlier builds, and opens Cue so that you can give them one last time
# macOS itself asks for your password or Touch ID, never this script. Only you can give an app its permissions.
# To undo it, delete "Cue Local Development" in Keychain Access.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
NAME="Cue Local Development"
BUNDLE_ID="io.github.anshull-saxena.cue"
APP="${HOME}/Applications/Cue.app"

# Into the folder $1: a key that never leaves this Mac, and its certificate, for signing code and nothing else.
make_certificate() {
  cat > "$1/cert.conf" <<CONF
[req]
distinguished_name = name
x509_extensions = use
prompt = no
[name]
CN = ${NAME}
[use]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONF
  /usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes -config "$1/cert.conf" -keyout "$1/key.pem" -out "$1/cert.pem" 2>/dev/null
}

# Imports it into the keychain $2. Only codesign may use the key without asking.
import_certificate() {
  local password
  password="$(/usr/bin/openssl rand -hex 24)"
  P12_PASSWORD="$password" /usr/bin/openssl pkcs12 -export -inkey "$1/key.pem" -in "$1/cert.pem" -name "$NAME" -out "$1/cue.p12" -passout env:P12_PASSWORD
  security import "$1/cue.p12" -k "$2" -P "$password" -T /usr/bin/codesign >/dev/null
}

# Not through a pipe: grep -q ends at the first match, and with pipefail the command it cuts off counts as failed.
has_certificate() { grep -qF "\"${NAME}\"" <<< "$(security find-identity -v -p codesigning)"; }

# For its test: only the functions.
[[ "${1:-}" == "--functions" ]] && return 0

if ! has_certificate; then
  if security find-certificate -c "$NAME" >/dev/null 2>&1; then
    echo "\"${NAME}\" is in your keychain, but macOS does not trust it for signing. Delete it in Keychain Access, then run this again." >&2
    exit 1
  fi
  KEYCHAIN="$(security login-keychain | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
  WORK="$(umask 077 && mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  echo "Making your certificate. macOS will ask for your password or Touch ID to trust it."
  make_certificate "$WORK"
  import_certificate "$WORK" "$KEYCHAIN"
  security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"
  has_certificate || { echo "The certificate was not accepted, so nothing else was changed." >&2; exit 1; }
fi

if pgrep -f "${APP}/Contents/MacOS/" >/dev/null; then
  echo "Closing Cue..."
  pkill -TERM -f "${APP}/Contents/MacOS/" || true
  for _ in {1..50}; do pgrep -f "${APP}/Contents/MacOS/" >/dev/null || break; sleep 0.1; done
fi

echo "Building. If macOS asks whether codesign may use the key, choose Always Allow."
unset CODESIGN_IDENTITY
Scripts/install.sh --no-open
if ! grep -qF "Authority=${NAME}" <<< "$(codesign -dvv "$APP" 2>&1)"; then
  echo "Cue was installed, but not signed with \"${NAME}\". Its permissions were left as they are. Run this again and choose Always Allow." >&2
  exit 1
fi

# Entries of earlier builds stay on in System Settings but count for nothing, and get in the way of the new ones.
for service in ScreenCapture Accessibility Microphone ListenEvent PostEvent; do
  tccutil reset "$service" "$BUNDLE_ID" >/dev/null 2>&1 || true
done
open "$APP"
echo
echo "Done. Allow Screen Recording, Accessibility and Microphone once more. Later updates keep them."
