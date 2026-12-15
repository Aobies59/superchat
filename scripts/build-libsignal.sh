#!/bin/bash
# Builds libsignal_ffi.a at the exact libsignal commit that the pinned mautrix-signal version uses.
# Output: vendor/lib/libsignal_ffi.a (skipped when already built for that commit).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor"
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"

# mautrix-signal version from core/go.mod -> commit hash (last 12 chars of the pseudo-version).
SIGNAL_VERSION="$(cd "$ROOT/core" && go list -m -f '{{.Version}}' go.mau.fi/mautrix-signal)"
SIGNAL_REF="${SIGNAL_VERSION##*-}"

# Find which libsignal commit that mautrix-signal version points its submodule at.
mkdir -p "$VENDOR"
if [ ! -d "$VENDOR/mautrix-signal.git" ]; then
  git clone -q --bare --filter=blob:none https://github.com/mautrix/signal "$VENDOR/mautrix-signal.git"
fi
git -C "$VENDOR/mautrix-signal.git" fetch -q origin '+refs/heads/*:refs/heads/*'
LIBSIGNAL_COMMIT="$(git -C "$VENDOR/mautrix-signal.git" ls-tree "$SIGNAL_REF" pkg/libsignalgo/libsignal | awk '{print $3}')"
[ -n "$LIBSIGNAL_COMMIT" ] || { echo "could not resolve libsignal commit for mautrix-signal $SIGNAL_VERSION" >&2; exit 1; }

STAMP="$VENDOR/lib/libsignal_ffi.commit"
if [ -f "$VENDOR/lib/libsignal_ffi.a" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$LIBSIGNAL_COMMIT" ]; then
  echo "libsignal_ffi.a is up to date ($LIBSIGNAL_COMMIT)"
  exit 0
fi

echo "Building libsignal $LIBSIGNAL_COMMIT for mautrix-signal $SIGNAL_VERSION"
if [ ! -d "$VENDOR/libsignal/.git" ]; then
  git clone -q https://github.com/signalapp/libsignal "$VENDOR/libsignal"
fi
git -C "$VENDOR/libsignal" fetch -q origin
git -C "$VENDOR/libsignal" checkout -q "$LIBSIGNAL_COMMIT"

# Same flags as mautrix-signal's own build-rust.sh.
(cd "$VENDOR/libsignal" && RUSTFLAGS="-Ctarget-feature=-crt-static" RUSTC_WRAPPER="" \
  MACOSX_DEPLOYMENT_TARGET=14.0 cargo build -p libsignal-ffi --profile=release)

mkdir -p "$VENDOR/lib"
cp -f "$VENDOR/libsignal/target/release/libsignal_ffi.a" "$VENDOR/lib/"
echo "$LIBSIGNAL_COMMIT" > "$STAMP"
echo "Built vendor/lib/libsignal_ffi.a"
