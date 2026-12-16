#!/bin/bash
# Builds whisper.cpp (on-device speech recognition for "Transcribe" on audio messages) as static
# libraries with Metal (GPU) support.
# Output: vendor/whisper/lib/*.a and vendor/whisper/include/*.h (skipped when already built).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor"
WHISPER_VERSION="v1.9.6"
OUT="$VENDOR/whisper"
STAMP="$OUT/version"

if [ -f "$OUT/lib/libwhisper.a" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$WHISPER_VERSION" ]; then
  echo "whisper.cpp is up to date ($WHISPER_VERSION)"
  exit 0
fi

echo "Building whisper.cpp $WHISPER_VERSION"
SRC="$VENDOR/whisper.cpp"
if [ ! -d "$SRC/.git" ]; then
  git clone -q --depth 1 --branch "$WHISPER_VERSION" https://github.com/ggml-org/whisper.cpp "$SRC"
else
  git -C "$SRC" fetch -q --depth 1 origin tag "$WHISPER_VERSION"
  git -C "$SRC" checkout -q "$WHISPER_VERSION"
fi

rm -rf "$SRC/build"
cmake -S "$SRC" -B "$SRC/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DBUILD_SHARED_LIBS=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF \
  -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF >/dev/null
cmake --build "$SRC/build" --config Release -j "$(sysctl -n hw.ncpu)" >/dev/null

rm -rf "$OUT"
mkdir -p "$OUT/lib" "$OUT/include"
find "$SRC/build" -name '*.a' -exec cp -f {} "$OUT/lib/" \;
cp -f "$SRC/include/whisper.h" "$SRC"/ggml/include/*.h "$OUT/include/"
echo "$WHISPER_VERSION" > "$STAMP"
echo "Built vendor/whisper ($(ls "$OUT/lib" | tr '\n' ' '))"
