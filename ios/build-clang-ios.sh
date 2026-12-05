#!/bin/bash
# Cross-compile a self-contained clang + lld for arm64 iOS (on-device
# compiler and linker).
#
# Runs on an arm64 macOS host with Xcode + the iPhoneOS SDK installed.
# Uses the same LLVM release that llvmbox pins in config.sh.
#
# Steps:
#   1. download + verify llvm-project source
#   2. build host (macOS) llvm-tblgen / clang-tblgen  (needed when cross-compiling)
#   3. configure + build clang and lld for arm64-apple-ios against iPhoneOS.sdk
#   4. strip, ad-hoc codesign with entitlements.plist, package
#
# Runtime environment variables understood by the patched clang
# (patches/ios-llvm-15.0.7-wrapper.patch). All optional:
#   LLVMBOX_CLANG    full path of the clang binary. Used instead of argv[0] to
#                    find itself (re-running itself for -cc1, resource dir,
#                    finding ld64.lld next to it).
#   LLVMBOX_WRAPPER  full path of a wrapper program. Every child process clang
#                    starts (clang -cc1, -cc1as, the linker) is started as
#                    "$LLVMBOX_WRAPPER <tool path> <args...>".
#   LLVMBOX_LD       full path of the linker. Default: ld64.lld next to clang.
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
     "$SRC/llvm/lib" "$SRC/clang/lib" "$SRC/lld" \
     \( -name '*.cmake' -o -name CMakeLists.txt \) -type f -print0 |
  { xargs -0 grep -lE 'MATCHES "Darwin"|STREQUAL "Darwin"' 2>/dev/null || true; } |
  while read -r f; do
    sed -i '' -E \
      -e 's/MATCHES "Darwin"/MATCHES "Darwin|iOS"/g' \
      -e 's/(\$\{CMAKE_SYSTEM_NAME\}|CMAKE_SYSTEM_NAME) STREQUAL "Darwin"/\1 MATCHES "^(Darwin|iOS)$"/g' \
      "$f"
    echo "patched for iOS: ${f#$SRC/}"
  done

# llvmbox-ios patch: wrapper / self-path / linker-path environment variables
# (see header). Idempotent: skipped if already applied.
PATCH=$PROJECT/patches/ios-llvm-$LLVM_RELEASE-wrapper.patch
if patch -p1 -R --dry-run -s -f -d "$SRC" < "$PATCH" >/dev/null 2>&1; then
  echo "already applied: ${PATCH#$PROJECT/}"
else
  patch -p1 -N -d "$SRC" < "$PATCH"
fi

# llvmbox-ios patch: recognise arm64e.x1-ios (and similar) target triples from
# iOS 27+ TBD files. Idempotent: skipped if already applied.
PATCH=$PROJECT/patches/ios-llvm-$LLVM_RELEASE-tbd-arm64e-x1-target.patch
if patch -p1 -R --dry-run -s -f -d "$SRC" < "$PATCH" >/dev/null 2>&1; then
  echo "already applied: ${PATCH#$PROJECT/}"
else
  patch -p1 -N -d "$SRC" < "$PATCH"
fi

# llvmbox-ios patch: accept arm64e TBD targets as compatible with arm64 link
# targets (iOS 27+ SDKs only advertise arm64e in their stubs). Idempotent.
PATCH=$PROJECT/patches/ios-llvm-$LLVM_RELEASE-tbd-arm64e-compat.patch
if patch -p1 -R --dry-run -s -f -d "$SRC" < "$PATCH" >/dev/null 2>&1; then
  echo "already applied: ${PATCH#$PROJECT/}"
else
  patch -p1 -N -d "$SRC" < "$PATCH"
fi

# llvmbox-ios patch: set SG_READ_ONLY on the __DATA_CONST segment, as ld64
# does (needed by loaders that dlopen unsigned binaries). Idempotent.
PATCH=$PROJECT/patches/ios-llvm-$LLVM_RELEASE-data-const-sg-read-only.patch
if patch -p1 -R --dry-run -s -f -d "$SRC" < "$PATCH" >/dev/null 2>&1; then
  echo "already applied: ${PATCH#$PROJECT/}"
else
  patch -p1 -N -d "$SRC" < "$PATCH"
fi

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
  -DLLVM_ENABLE_PROJECTS="clang;lld" \
  -DCLANG_DEFAULT_LINKER=lld \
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
  -DLLVM_HAVE_LIBXAR=OFF \
  -DLLVM_ENABLE_BINDINGS=OFF -DLLVM_ENABLE_OCAMLDOC=OFF

# Build the clang driver (clang++ is a symlink), its builtin headers, lld
# (ld64.lld is a symlink to it), and the binary inspection tools llvm-objdump
# (also otool / objdump via symlinks) and llvm-nm.
ninja -C "$IOS_BUILD" -j"$NCPU" clang clang-resource-headers lld \
  llvm-objdump llvm-nm

# ---------------------------------------------------------------- 4. package
for BIN in "$IOS_BUILD/bin/clang" "$IOS_BUILD/bin/lld" \
           "$IOS_BUILD/bin/llvm-objdump" "$IOS_BUILD/bin/llvm-nm"; do
  BIN=$(cd "$(dirname "$BIN")" && pwd -P)/$(readlink "$BIN" || basename "$BIN")
  ls -l "$BIN"
  xcrun strip -S -x "$BIN" -o "$BIN.stripped"   # local symbols + debug info
  xcrun strip "$BIN.stripped" 2>/dev/null || true # full strip where allowed
  mv "$BIN.stripped" "$BIN"
  ls -l "$BIN"
  codesign -f -s - --entitlements "$PROJECT/entitlements.plist" "$BIN"
  codesign -d --entitlements - "$BIN" || true
done

rm -rf "$OUT"; mkdir -p "$OUT/bin" "$OUT/lib/clang"
cp -L "$IOS_BUILD/bin/clang" "$OUT/bin/clang"
cp -L "$IOS_BUILD/bin/lld" "$OUT/bin/lld"
ln -sf clang "$OUT/bin/clang++"
ln -sf lld "$OUT/bin/ld64.lld"
cp -L "$IOS_BUILD/bin/llvm-objdump" "$OUT/bin/llvm-objdump"
cp -L "$IOS_BUILD/bin/llvm-nm" "$OUT/bin/llvm-nm"
# llvm-objdump switches to otool-style options when its name ends in "otool".
ln -sf llvm-objdump "$OUT/bin/llvm-otool"
ln -sf llvm-objdump "$OUT/bin/otool"
ln -sf llvm-objdump "$OUT/bin/objdump"
ln -sf llvm-nm "$OUT/bin/nm"
cp -R "$IOS_BUILD/lib/clang/" "$OUT/lib/clang/"
tar -C "$OUT" -czf "$BUILD_ROOT/clang-$LLVM_RELEASE-arm64-ios.tar.gz" bin lib
echo "packaged: $BUILD_ROOT/clang-$LLVM_RELEASE-arm64-ios.tar.gz"
