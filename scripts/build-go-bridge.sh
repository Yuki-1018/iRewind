#!/bin/sh
# Build the embedded ipatool engine for iOS arm64 (Linux + Theos, or
# macOS + Xcode as in GitHub Actions):
#   1. Unicorn 2.1.4 (TCI interpreter, AArch64 guest) via the pinned patches in
#      ThirdParty/ipatool/tools/prepare-unicorn-tci.sh
#   2. ipatool (PancakeStore-LE fork) as a Go c-archive (bridge/ios)
# Output: GoBridge/libunicorn.a, GoBridge/libPancakeIPATool.{a,h}
#
# Requirements: go (>=1.26), cmake, pkg-config, curl, patch, python3, shasum.
# Debian/Ubuntu: sudo apt-get install cmake pkg-config curl patch python3
# Go: https://go.dev/dl/
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
THEOS_DIR=${THEOS:-$HOME/theos}
if [ "$(uname)" = Darwin ]; then
  SDK=$(xcrun --sdk iphoneos --show-sdk-path)
  CLANG=$(xcrun --find clang)
  CLANGXX=$(xcrun --find clang++)
  JOBS=$(sysctl -n hw.ncpu)
else
  SDK="$THEOS_DIR/sdks/iPhoneOS16.5.sdk"
  CLANG="$THEOS_DIR/toolchain/linux/iphone/bin/clang"
  CLANGXX="$THEOS_DIR/toolchain/linux/iphone/bin/clang++"
  JOBS=$(nproc)
fi
IPATOOL_SRC="$ROOT/ThirdParty/ipatool"
OUT="$ROOT/GoBridge"

for f in "$CLANG" "$SDK"; do
  [ -e "$f" ] || { echo "missing Theos piece: $f" >&2; exit 1; }
done
[ -d "$IPATOOL_SRC/bridge/ios" ] || { echo "missing vendored ipatool: $IPATOOL_SRC" >&2; exit 1; }

GO_BIN=$(command -v go || true)
[ -n "$GO_BIN" ] || { echo "go toolchain not found (install Go >= 1.26, see https://go.dev/dl/)" >&2; exit 1; }
for TOOL in cmake pkg-config curl patch python3 shasum; do
  command -v "$TOOL" >/dev/null 2>&1 || { echo "$TOOL is required (sudo apt-get install cmake pkg-config curl patch python3)" >&2; exit 1; }
done

BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/irewind-gobridge.XXXXXX")
trap 'rm -rf "$BUILD_DIR"' EXIT HUP INT TERM
mkdir -p "$OUT"

# Compiler wrapper: the Linux Theos clang defaults to a Linux target; always
# pin the iOS target + SDK so CMake's compiler probes and QEMU's configure
# (which only receives --cc=<compiler>) detect an AArch64 iOS toolchain.
cat > "$BUILD_DIR/ios-clang" <<EOF
#!/bin/sh
exec "$CLANG" -target arm64-apple-ios15.0 -isysroot "$SDK" "\$@"
EOF
cat > "$BUILD_DIR/ios-clang++" <<EOF
#!/bin/sh
exec "$CLANGXX" -target arm64-apple-ios15.0 -isysroot "$SDK" "\$@"
EOF
chmod +x "$BUILD_DIR/ios-clang" "$BUILD_DIR/ios-clang++"

echo "[*] Preparing Unicorn 2.1.4 TCI sources…"
sh "$IPATOOL_SRC/tools/prepare-unicorn-tci.sh" "$BUILD_DIR"

echo "[*] Configuring Unicorn for iOS arm64 (TCI interpreter)…"
cmake -S "$BUILD_DIR/unicorn-2.1.4" -B "$BUILD_DIR/ubuild" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_SYSTEM_PROCESSOR=arm64 \
  -DCMAKE_C_COMPILER="$BUILD_DIR/ios-clang" \
  -DCMAKE_CXX_COMPILER="$BUILD_DIR/ios-clang++" \
  -DCMAKE_OSX_SYSROOT="$SDK" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DUNICORN_LEGACY_STATIC_ARCHIVE=ON \
  -DUNICORN_ARCH=aarch64 \
  -DUNICORN_INTERPRETER=ON \
  -DUNICORN_BUILD_TESTS=OFF \
  -DUNICORN_INSTALL=OFF

# Fail closed: cross-configure must report native __int128 and the TCI backend,
# otherwise the archive silently lacks the AArch64 translator/interpreter.
grep -q "CONFIG_INT128 1" "$BUILD_DIR/ubuild/config-host.h" || { echo "Unicorn configure did not enable CONFIG_INT128 (see $BUILD_DIR/ubuild/config.log)" >&2; exit 1; }
grep -q "CONFIG_TCG_INTERPRETER 1" "$BUILD_DIR/ubuild/config-host.h" || { echo "Unicorn configure did not enable CONFIG_TCG_INTERPRETER" >&2; exit 1; }
grep -q "^UNICORN_ARCH:STRING=aarch64$" "$BUILD_DIR/ubuild/CMakeCache.txt" || { echo "Unicorn was not configured with the AArch64 guest backend." >&2; exit 1; }

echo "[*] Building Unicorn…"
cmake --build "$BUILD_DIR/ubuild" --parallel "$JOBS"
test -s "$BUILD_DIR/ubuild/libunicorn.a" || { echo "libunicorn.a missing" >&2; exit 1; }
ar t "$BUILD_DIR/ubuild/libunicorn.a" | grep -q "tci" || { echo "libunicorn.a is missing TCI objects" >&2; exit 1; }
if [ "$(uname)" = Darwin ]; then
  cp "$BUILD_DIR/ubuild/libunicorn.a" "$OUT/libunicorn.a"
else
  # CMake/Linux writes GNU ar; Apple's ld refuses it. Repack as Darwin ar.
  LLVM_AR="$THEOS_DIR/toolchain/linux/iphone/bin/llvm-ar"
  [ -x "$LLVM_AR" ] || LLVM_AR=$(command -v llvm-ar)
  [ -n "$LLVM_AR" ] || { echo "llvm-ar not found (Theos toolchain)" >&2; exit 1; }
  python3 "$ROOT/scripts/repack-darwin-ar.py" "$BUILD_DIR/ubuild/libunicorn.a" "$OUT/libunicorn.a" "$LLVM_AR"
fi

echo "[*] Building ipatool c-archive for iOS arm64…"
export PATH="$(dirname "$GO_BIN"):$PATH"
export CC="$BUILD_DIR/ios-clang"
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
export IPHONEOS_DEPLOYMENT_TARGET=15.0
export CGO_CFLAGS="-target arm64-apple-ios15.0 -isysroot $SDK"
export CGO_LDFLAGS="-target arm64-apple-ios15.0 -isysroot $SDK"
export GOFLAGS="-buildvcs=false"
cd "$IPATOOL_SRC"
"$GO_BIN" build -trimpath -buildmode=c-archive -o "$OUT/libPancakeIPATool.a" ./bridge/ios

test -s "$OUT/libPancakeIPATool.a" && test -s "$OUT/libPancakeIPATool.h" || { echo "Go c-archive output missing" >&2; exit 1; }
echo "[*] Built $OUT/libPancakeIPATool.a and $OUT/libunicorn.a — now run: make"
