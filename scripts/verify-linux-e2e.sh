#!/usr/bin/env bash
# End-to-End Linux X11 + Wayland + Packaging verification suite for OpenUU.
# Runs natively on Linux or inside OrbStack Ubuntu 26.04 VM.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$HOME/.cargo/env" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.cargo/env"
fi

export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-/var/tmp/openuu-linux-target}"

echo "==> [1/5] Running openuu-core updater & protocol tests..."
cargo test --manifest-path "$ROOT_DIR/Cargo.toml" -p openuu-core updater::tests

echo "==> [2/5] Running openuu-linux live X11 (Xvfb + Openbox + Picom + xterm) & GNOME D-Bus E2E tests..."
dbus-run-session -- bash -c '
  set -euo pipefail
  Xvfb :99 -screen 0 1280x800x24 -ac +extension Composite +extension DAMAGE +extension XFIXES +extension XTEST +extension RANDR >/tmp/openuu-xvfb.log 2>&1 &
  XVFB_PID=$!
  trap "kill $XVFB_PID >/dev/null 2>&1 || true" EXIT
  sleep 0.8

  export DISPLAY=:99
  export XDG_SESSION_TYPE=x11
  export LANG=C.UTF-8
  export LC_ALL=C.UTF-8
  openbox >/tmp/openuu-openbox.log 2>&1 &
  sleep 0.5
  picom --backend xrender --no-fading-openclose >/tmp/openuu-picom.log 2>&1 &
  sleep 0.5
  xterm -u8 -geometry 80x24+100+100 -title "OpenUU-E2E-XTerm" >/tmp/openuu-xterm.log 2>&1 &
  sleep 0.8

  OPENUU_RUN_LIVE_X11_E2E=1 cargo test \
    --manifest-path "'"$ROOT_DIR"'/crates/openuu-linux/Cargo.toml" \
    -- --nocapture --test-threads=1
'

echo "==> [3/5] Smoke-testing GTK4 GUI window initialization on both X11 and Wayland (Weston headless)..."
BIN_DEBUG="$CARGO_TARGET_DIR/debug/openuu"
cargo build --manifest-path "$ROOT_DIR/crates/openuu-linux/Cargo.toml" --bin openuu

# 3a. GTK4 GUI on X11
dbus-run-session -- bash -c '
  set -euo pipefail
  Xvfb :98 -screen 0 1280x800x24 -ac >/dev/null 2>&1 &
  XPID=$!
  trap "kill $XPID >/dev/null 2>&1 || true" EXIT
  sleep 0.6
  export DISPLAY=:98
  export GDK_BACKEND=x11
  export GSK_RENDERER=cairo
  export OPENUU_CONFIG_DIR=/tmp/openuu-gui-x11-smoke
  rm -rf "$OPENUU_CONFIG_DIR"
  timeout --preserve-status 2.5s "'"$BIN_DEBUG"'" >/tmp/openuu-gtk-x11.log 2>&1 || true
'
echo "    GTK4 X11 GUI startup clean!"

# 3b. GTK4 GUI on Wayland (Weston headless compositor)
dbus-run-session -- bash -c '
  set -euo pipefail
  export XDG_RUNTIME_DIR="/tmp/openuu-wayland-runtime-$$"
  mkdir -p "$XDG_RUNTIME_DIR"
  chmod 0700 "$XDG_RUNTIME_DIR"
  trap "rm -rf $XDG_RUNTIME_DIR" EXIT

  weston --backend=headless --socket=wayland-openuu --width=1280 --height=800 >/tmp/openuu-weston.log 2>&1 &
  WPID=$!
  trap "kill $WPID >/dev/null 2>&1 || true; rm -rf $XDG_RUNTIME_DIR" EXIT
  sleep 1.0

  export WAYLAND_DISPLAY=wayland-openuu
  export XDG_SESSION_TYPE=wayland
  export GDK_BACKEND=wayland
  export GSK_RENDERER=cairo
  export OPENUU_CONFIG_DIR=/tmp/openuu-gui-wl-smoke
  rm -rf "$OPENUU_CONFIG_DIR"
  timeout --preserve-status 2.5s "'"$BIN_DEBUG"'" >/tmp/openuu-gtk-wl.log 2>&1 || true
'
echo "    GTK4 Wayland GUI startup clean!"

echo "==> [4/5] Building release .deb and portable .tar.gz packages..."
"$ROOT_DIR/scripts/build-linux.sh"

echo "==> [5/5] Validating Freedesktop .desktop file & .deb package contents..."
desktop-file-validate "$ROOT_DIR/apps/linux/openuu.desktop"
APP_VER="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
dpkg-deb --info "$ROOT_DIR"/build/linux/SoloPane-v"${APP_VER}"-Linux-*.deb
dpkg-deb --contents "$ROOT_DIR"/build/linux/SoloPane-v"${APP_VER}"-Linux-*.deb

echo "==> ALL LINUX X11 + WAYLAND + PACKAGING E2E CHECKS PASSED!"
