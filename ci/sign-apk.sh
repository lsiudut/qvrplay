#!/usr/bin/env bash
set -euo pipefail
: "${ANDROID_KEYSTORE_BASE64:?Missing Android keystore}" "${ANDROID_KEY_ALIAS:?Missing alias}"
: "${ANDROID_KEYSTORE_PASSWORD:?Missing store password}" "${ANDROID_KEY_PASSWORD:?Missing key password}"
tools="$ANDROID_HOME/build-tools/35.0.0"
base="apk/QVRPlay-${QVRPLAY_VERSION}-arm64"
key=$(mktemp "$RUNNER_TEMP/qvrplay.XXXXXXXX")
trap 'rm -f "$key"' EXIT
printf '%s' "$ANDROID_KEYSTORE_BASE64" | base64 --decode > "$key"
unset ANDROID_KEYSTORE_BASE64
"$tools/apksigner" sign --ks "$key" --ks-key-alias "$ANDROID_KEY_ALIAS" \
    --ks-pass env:ANDROID_KEYSTORE_PASSWORD --key-pass env:ANDROID_KEY_PASSWORD \
    --out "$base.apk" "$base-unsigned.apk"
"$tools/apksigner" verify --print-certs "$base.apk"
