#!/usr/bin/env bash
set -euo pipefail

apk="${1:?Expected the signed Android APK path}"
tools="${ANDROID_HOME:?}/build-tools/35.0.0"
version="$(cat "$(dirname "$0")/../VERSION")"
IFS=. read -r major minor patch <<< "$version"
code=$((major * 10000 + minor * 100 + patch))

certs="$("$tools/apksigner" verify --print-certs "$apk")"
digest="$(sed -n 's/^Signer #[0-9]* certificate SHA-256 digest: //p' <<< "$certs")"
if [[ "$digest" != "${ANDROID_SIGNER_SHA256:?Missing expected signing certificate SHA-256}" ]]; then
  echo "Unexpected Android signing certificate" >&2
  exit 1
fi
"$tools/zipalign" -c -P 16 4 "$apk"
badging="$("$tools/aapt" dump badging "$apk")"
grep -F "package: name='ren.onekb.openuu' versionCode='$code' versionName='$version'" <<< "$badging"
grep -Fx "native-code: 'arm64-v8a'" <<< "$badging"
grep -F "uses-permission: name='android.permission.REQUEST_INSTALL_PACKAGES'" <<< "$badging"
if grep -q '^application-debuggable' <<< "$badging"; then
  echo "Refusing to publish a debuggable APK" >&2
  exit 1
fi
