#!/bin/bash
# Cross-compile a self-contained clang for arm64 iOS (on-device compiler).
#
# Runs on an arm64 macOS host with Xcode + the iPhoneOS SDK installed.
# Uses the same LLVM release that llvmbox pins in config.sh.
#
# Steps:
#   1. download + verify llvm-project source
#   2. build host (macOS) llvm-tblgen / clang-tblgen  (needed when cross-compiling)
#   3. configure + build clang for arm64-apple-ios against iPhoneOS.sdk
#   4. strip, ad-hoc codesign with entitlements.plist, package
#
# Env overrides:
#   IOS_SYSROOT      path to iPhoneOS.sdk   (default: xcrun --sdk iphoneos --show-sdk-path)
#   IOS_MIN_VERSION  deployment target      (default: 17.0)
#   BUILD_ROOT       scratch dir            (default: ./build-ios)
#   NCPU             parallel jobs          (default: sysctl hw.ncpu)
set -euo pipefail

PROJECT=$(cd "$(dirname "$0")/.." && pwd)
BUILD_ROOT=${BUILD_ROOT:-$PROJECT/build-ios}
IOS_MIN_VERSION=${IOS_MIN_VERSION:-17.0}
IOS_TRIPLE=arm64-apple-ios$IOS_MIN_VERSION
IOS_SYSROOT=${IOS_SYSROOT:-$(xcrun --sdk iphoneos --show-sdk-path)}
NCPU=${NCPU:-$(sysctl -n hw.ncpu)}

# Pull the pinned LLVM version from llvmbox's config.sh (without sourcing it;
# config.sh requires the full llvmbox build environment).
LLVM_RELEASE=$(sed -nE 's/^LLVM_RELEASE=([^ ]+).*/\1/p' "$PROJECT/config.sh")
LLVM_SHA256=$(sed -nE 's/^LLVM_SHA256=([0-9a-f]+).*/\1/p' "$PROJECT/config.sh")
LLVM_SRC_URL=https://github.com/llvm/llvm-project/archive/llvmorg-${LLVM_RELEASE}.tar.gz

SRC=$BUILD_ROOT/llvm-project-$LLVM_RELEASE
HOST_BUILD=$BUILD_ROOT/host-tblgen
IOS_BUILD=$BUILD_ROOT/ios
OUT=$BUILD_ROOT/out

echo "LLVM_RELEASE = $LLVM_RELEASE"
echo "IOS_TRIPLE   = $IOS_TRIPLE"
echo "IOS_SYSROOT  = $IOS_SYSROOT"
[ -d "$IOS_SYSROOT" ] || { echo "iPhoneOS SDK not found at $IOS_SYSROOT" >&2; exit 1; }
mkdir -p "$BUILD_ROOT"

# ---------------------------------------------------------------- 1. source
if [ ! -f "$SRC/.ok" ]; then
  TARBALL=$BUILD_ROOT/llvm-$LLVM_RELEASE.tar.gz
  [ -f "$TARBALL" ] || curl -fL --retry 3 -o "$TARBALL" "$LLVM_SRC_URL"
  echo "$LLVM_SHA256  $TARBALL" | shasum -a 256 -c -
  rm -rf "$SRC"; mkdir -p "$SRC"
  tar -xzf "$TARBALL" -C "$SRC" --strip-components=1
  touch "$SRC/.ok"
fi

# LLVM 15's CMake decides "Apple linker (ld64)" by testing
# CMAKE_SYSTEM_NAME MATCHES "Darwin". With CMAKE_SYSTEM_NAME=iOS that test
# fails, so GNU-only flags like -Wl,--gc-sections reach ld64 and links fail.
# Treat iOS the same as Darwin in LLVM's and clang's CMake files. Idempotent.
find "$SRC/llvm/cmake" "$SRC/clang/cmake" "$SRC/llvm/CMakeLists.txt" \
     "$SRC/clang/CMakeLists.txt" "$SRC/llvm/tools" "$SRC/clang/tools" \
     "$SRC/llvm/lib" "$SRC/clang/lib" \
     \( -name '*.cmake' -o -name CMakeLists.txt \) -type f -print0 |
  { xargs -0 grep -lE 'MATCHES "Darwin"|STREQUAL "Darwin"' 2>/dev/null || true; } |
  while read -r f; do
    sed -i '' -E \
      -e 's/MATCHES "Darwin"/MATCHES "Darwin|iOS"/g' \
      -e 's/(\$\{CMAKE_SYSTEM_NAME\}|CMAKE_SYSTEM_NAME) STREQUAL "Darwin"/\1 MATCHES "^(Darwin|iOS)$"/g' \
      "$f"
    echo "patched for iOS: ${f#$SRC/}"
  done

# ---------------------------------------------------------------- 2. host tblgen
# Cross builds can't run the target's own tablegen, so build macOS-native ones.
if [ ! -x "$HOST_BUILD/bin/clang-tblgen" ]; then
  cmake -G Ninja -S "$SRC/llvm" -B "$HOST_BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DLLVM_ENABLE_PROJECTS=clang \
    -DLLVM_TARGETS_TO_BUILD=AArch64 \
    -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_TERMINFO=OFF
  ninja -C "$HOST_BUILD" -j"$NCPU" llvm-tblgen clang-tblgen
fi

[ "${1:-}" = host-only ] && { echo "host tblgen ready"; exit 0; }

# ---------------------------------------------------------------- 3. iOS clang
# Notes on flags vs. the original plan:
#  - LLVM_BUILD_STATIC / -static / -static-libgcc are not usable on Apple
#    platforms (no static libSystem/crt0; no libgcc). The binary links all LLVM
#    and clang code statically (BUILD_SHARED_LIBS=OFF, no libLLVM dylib); the
#    only dylibs left are the ones iOS ships in its shared cache
#    (libSystem, libc++).
#  - There is no LLVM_ENABLE_JIT CMake option. clang itself never links the
#    ORC/MCJIT libraries, so no JIT code ends up in the binary anyway.
#  - zlib/zstd/libxml2/terminfo/libedit are disabled so they don't add dylib deps.
CC=$(xcrun --sdk macosx -f clang)
CXX=$(xcrun --sdk macosx -f clang++)

cmake -G Ninja -S "$SRC/llvm" -B "$IOS_BUILD" \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_C_COMPILER="$CC" \
  -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_MACOSX_BUNDLE=OFF \
  -DCMAKE_OSX_SYSROOT="$IOS_SYSROOT" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_MIN_VERSION" \
  -DCMAKE_INSTALL_PREFIX="$OUT" \
  -DLLVM_HOST_TRIPLE="$IOS_TRIPLE" \
  -DLLVM_DEFAULT_TARGET_TRIPLE="$IOS_TRIPLE" \
  -DLLVM_TARGET_ARCH=AArch64 \
  -DLLVM_TARGETS_TO_BUILD=AArch64 \
  -DLLVM_ENABLE_PROJECTS=clang \
  -DLLVM_TABLEGEN="$HOST_BUILD/bin/llvm-tblgen" \
  -DCLANG_TABLEGEN="$HOST_BUILD/bin/clang-tblgen" \
  -DBUILD_SHARED_LIBS=OFF \
  -DLLVM_BUILD_LLVM_DYLIB=OFF \
  -DLLVM_LINK_LLVM_DYLIB=OFF \
  -DCLANG_LINK_CLANG_DYLIB=OFF \
  -DLLVM_ENABLE_LIBCXX=ON \
  -DLLVM_ENABLE_PLUGINS=OFF \
  -DCLANG_PLUGIN_SUPPORT=OFF \
  -DLLVM_BUILD_TOOLS=OFF \
  -DCLANG_BUILD_TOOLS=OFF \
  -DLLVM_BUILD_UTILS=OFF \
  -DLLVM_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF \
  -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
  -DLLVM_INCLUDE_DOCS=OFF -DCLANG_INCLUDE_DOCS=OFF \
  -DCLANG_ENABLE_ARCMT=OFF \
  -DCLANG_ENABLE_STATIC_ANALYZER=OFF \
  -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_LIBEDIT=OFF \
  -DLLVM_ENABLE_BINDINGS=OFF -DLLVM_ENABLE_OCAMLDOC=OFF

# Build only the clang driver (clang++ is a symlink) and its builtin headers.
ninja -C "$IOS_BUILD" -j"$NCPU" clang clang-resource-headers

# ---------------------------------------------------------------- 4. package
CLANG=$IOS_BUILD/bin/clang
ls -l "$CLANG"
xcrun strip -S -x "$CLANG" -o "$CLANG.stripped"   # local symbols + debug info
xcrun strip "$CLANG.stripped" 2>/dev/null || true # full strip where allowed
mv "$CLANG.stripped" "$CLANG"
ls -l "$CLANG"

codesign -f -s - --entitlements "$PROJECT/entitlements.plist" "$CLANG"
codesign -d --entitlements - "$CLANG" || true

rm -rf "$OUT"; mkdir -p "$OUT/bin" "$OUT/lib/clang"
cp "$CLANG" "$OUT/bin/clang"
ln -sf clang "$OUT/bin/clang++"
cp -R "$IOS_BUILD/lib/clang/" "$OUT/lib/clang/"
tar -C "$OUT" -czf "$BUILD_ROOT/clang-$LLVM_RELEASE-arm64-ios.tar.gz" bin lib
echo "packaged: $BUILD_ROOT/clang-$LLVM_RELEASE-arm64-ios.tar.gz"
