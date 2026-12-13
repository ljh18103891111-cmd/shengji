#!/usr/bin/env bash
# Reproducible build for the FoloToy AI Passport recorder.
# The project path must not contain spaces: ESP-IDF/CMake tools are happier on a
# space-free path, so this script copies the source to a fresh build directory.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_DIR="$(cd "$SRC_DIR/.." && pwd)"
BUILD_ROOT="${BUILD_DIR:-/tmp}"
DIST_DIR="${DIST_DIR:-$REPO_DIR/dist/esp32}"
case "$DIST_DIR" in
  /*) ;;
  *) DIST_DIR="$(pwd)/$DIST_DIR" ;;
esac
IDF_PATH="${IDF_PATH:-$HOME/esp/esp-idf-5.5.3}"

if ! git -C "$IDF_PATH" describe --tags --always 2>/dev/null | grep -qx 'v5.5.3'; then
  echo "ERROR: ESP-IDF at $IDF_PATH is not exactly v5.5.3" >&2
  exit 1
fi

mkdir -p "$BUILD_ROOT"
BUILD_ROOT="$(cd "$BUILD_ROOT" && pwd)"
BUILD_DIR="$(mktemp -d "$BUILD_ROOT/shengji-build.XXXXXXXX")"
echo "Build directory: $BUILD_DIR"
rsync -a \
  --exclude host/build --exclude host/out --exclude build --exclude managed_components \
  --exclude sdkconfig "$SRC_DIR/" "$BUILD_DIR/"

# shellcheck disable=SC1090
source "$IDF_PATH/export.sh" >/dev/null
cd "$BUILD_DIR"
idf.py set-target esp32c3 >"$BUILD_DIR/settarget.log" 2>&1 || { cat "$BUILD_DIR/settarget.log" >&2; exit 1; }
idf.py build | tee "$BUILD_DIR/build.log"
idf.py size > "$BUILD_DIR/build-size.txt" 2>&1 || true

mkdir -p "$DIST_DIR/firmware" "$DIST_DIR/config" "$DIST_DIR/tests"
cp "$BUILD_DIR/build/bootloader/bootloader.bin" "$DIST_DIR/firmware/"
cp "$BUILD_DIR/build/partition_table/partition-table.bin" "$DIST_DIR/firmware/"
cp "$BUILD_DIR/build/folotoy_passport_recorder.bin" "$DIST_DIR/firmware/"
cp "$BUILD_DIR/build/folotoy_passport_recorder.elf" "$DIST_DIR/firmware/"
cp "$BUILD_DIR/build/folotoy_passport_recorder.map" "$DIST_DIR/firmware/"
cat > "$DIST_DIR/firmware/flash_args.txt" <<'FLASHARGS'
--flash_mode dio --flash_freq 80m --flash_size 8MB
0x0 bootloader.bin
0x8000 partition-table.bin
0x10000 folotoy_passport_recorder.bin
FLASHARGS
cp "$BUILD_DIR/sdkconfig" "$DIST_DIR/config/sdkconfig"
cp "$BUILD_DIR/partitions.csv" "$DIST_DIR/config/partitions.csv"
cp "$BUILD_DIR/dependencies.lock" "$DIST_DIR/config/dependencies.lock"
cp "$BUILD_DIR/version.txt" "$DIST_DIR/config/version.txt"
cp "$BUILD_DIR/build-size.txt" "$DIST_DIR/tests/firmware_size.txt"

echo "Build complete. Artifacts copied to $DIST_DIR/firmware"
echo "Nothing was written to any device."
