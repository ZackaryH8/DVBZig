#!/bin/sh
# Make the key that signs every published APK, once. Android only updates an
# app with one signed by the same key, so keep a backup: if it is lost, everyone
# has to remove the app and install it again.
set -eu

out=${1:-"$HOME/.config/dvbzig/android-release.jks"}
[ ! -e "$out" ] || { echo "$out already exists; not replacing it." >&2; exit 1; }

keytool=$(command -v keytool || true)
if [ -z "$keytool" ]; then
  for jdk in "${JAVA_HOME:-}" "$HOME"/.local/android/jdk* /usr/lib/jvm/*; do
    if [ -n "$jdk" ] && [ -x "$jdk/bin/keytool" ]; then keytool=$jdk/bin/keytool; break; fi
  done
fi
[ -n "$keytool" ] || { echo "keytool not found; set JAVA_HOME to a JDK." >&2; exit 1; }

umask 077
mkdir -p "$(dirname "$out")"
DVBZIG_KEYSTORE_PASSWORD=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
export DVBZIG_KEYSTORE_PASSWORD
"$keytool" -genkeypair -keystore "$out" -storetype PKCS12 -alias dvbzig-tv \
  -keyalg RSA -keysize 4096 -validity 20000 -dname "CN=DVBZig TV" \
  -storepass:env DVBZIG_KEYSTORE_PASSWORD
printf '%s' "$DVBZIG_KEYSTORE_PASSWORD" > "$out.password"

cat <<EOF

Key:      $out
Password: $out.password
Back up both. Then give them to GitHub Actions:

  base64 -w0 "$out" | gh secret set ANDROID_KEYSTORE_BASE64
  gh secret set ANDROID_KEYSTORE_PASSWORD < "$out.password"
EOF
