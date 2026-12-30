#!/usr/bin/env bash
# Build the standalone native helper. Package only its digest and optional URL
# inside the app so an untrusted file or mirror cannot supply a different binary.
set -euo pipefail
cd "$(dirname "$0")/.."
arch="${MACOS_ARCH:-$(uname -m)}"
case "$arch" in
  arm64) goarch=arm64 ;;
  x86_64) goarch=amd64 ;;
  *) echo "Expected MACOS_ARCH=arm64 or x86_64" >&2; exit 1 ;;
esac
out="$PWD/build/plugins"
mkdir -p "$out"
file="$out/OpenUU-Tailscale-$arch"
(
  cd crates/openuu-core/tsnet
  export MACOSX_DEPLOYMENT_TARGET=14.0
  export GOOS=darwin GOARCH="$goarch" CGO_ENABLED=1
  export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
  export CC=/usr/bin/clang
  export CGO_CFLAGS="-O2 -g -arch $arch -mmacosx-version-min=14.0"
  export CGO_LDFLAGS="-arch $arch -mmacosx-version-min=14.0"
  python3 ../../../scripts/tailscale-notices.py > "$out/tailscale-$arch-notices.txt"
  go build -mod=readonly -tags=ts_omit_logtail -trimpath -ldflags='-s -w' -o "$file" ./cmd/openuu-tailscale
)
lipo "$file" -verify_arch "$arch"
codesign --force --sign "${OPENUU_CODESIGN_IDENTITY:--}" --options runtime "$file"
codesign --verify --strict "$file"
python3 - "$file" "$out/tailscale-$arch.json" <<'PY'
import hashlib, json, os, pathlib, sys
file, manifest = map(pathlib.Path, sys.argv[1:])
url = os.environ.get("OPENUU_TS_PLUGIN_URL", "")
tag = "v" + pathlib.Path("VERSION").read_text().strip()
asset = file.name.replace("OpenUU-", f"SoloPane-{tag}-")
if url and url != f"https://github.com/appdev/SoloPane/releases/download/{tag}/{asset}":
    sys.exit("OPENUU_TS_PLUGIN_URL must match the SoloPane GitHub release asset")
manifest.write_text(json.dumps(dict(sha256=hashlib.sha256(file.read_bytes()).hexdigest(),url=url)) + "\n")
print(file)
PY
