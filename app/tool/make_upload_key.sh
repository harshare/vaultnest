#!/usr/bin/env bash
# Makes the upload key for Google Play, once: docs/release/checklist.md.
#
#   tool/make_upload_key.sh
#
# The key goes to ~/vaultberry-upload.jks and its password, a random one, to
# android/key.properties, which Git ignores. The password is never shown.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."

key="$HOME/vaultberry-upload.jks"
properties=android/key.properties

for file in "$key" "$properties"; do
  if [[ -e $file ]]; then
    echo "$file exists already. Nothing was changed." >&2
    exit 1
  fi
done

# macOS has a keytool that only says that Java is missing, so try each one.
keytool=
for candidate in \
  "${JAVA_HOME:+$JAVA_HOME/bin/keytool}" \
  "$(command -v keytool || true)" \
  "/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/keytool"; do
  if [[ -n $candidate ]] && "$candidate" -help >/dev/null 2>&1; then
    keytool=$candidate
    break
  fi
done
if [[ -z $keytool ]]; then
  echo "keytool wasn't found. It comes with Java and with Android Studio." >&2
  exit 1
fi

UPLOAD_PASSWORD=$(openssl rand -hex 24)
export UPLOAD_PASSWORD
"$keytool" -genkeypair -keystore "$key" -storetype PKCS12 -alias upload \
  -keyalg RSA -keysize 4096 -validity 10000 \
  -dname "CN=Akshainie Limited, C=GB" \
  -storepass:env UPLOAD_PASSWORD -keypass:env UPLOAD_PASSWORD
cat > "$properties" <<EOF
storeFile=$key
storePassword=$UPLOAD_PASSWORD
keyAlias=upload
keyPassword=$UPLOAD_PASSWORD
EOF

echo
echo "SHA-1, for the upload key's client in Google Cloud:"
"$keytool" -list -v -keystore "$key" -alias upload \
  -storepass:env UPLOAD_PASSWORD | sed -n 's/^.*SHA1: //p'
echo
echo "Keep a copy of both files in a password manager, and never in a chat:"
echo "  $key"
echo "  $PWD/$properties"
