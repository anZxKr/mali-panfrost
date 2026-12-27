#!/bin/sh
# Build Panfrost with X11 (EGL/GLX DRI3), Wayland EGL, and Surfaceless support for aarch64 glibc Linux.
#
# usage: ./build-glibc.sh
#
# Optional environment overrides:
#   BUILD_DIR          Build directory (default: build-glibc-linux)
#   DIST_DIR           Output directory (default: dist-glibc)
#   HOST_BUILD_DIR     Host precomp tools build directory (default: build-host)
#   CROSS_PREFIX       Cross-toolchain triplet when host != aarch64 (default: aarch64-linux-gnu)
#   PKG_CONFIG_LIBDIR  Comma-separated meson pkg_config_libdir list for cross builds
#                      (default: '/usr/lib/aarch64-linux-gnu/pkgconfig', '/usr/share/pkgconfig')
#
# Cross-building from x86_64 Ubuntu/Debian requires:
#   gcc-aarch64-linux-gnu g++-aarch64-linux-gnu pkg-config meson ninja-build flex bison
#   Host LLVM/CLC (stage 1): llvm-dev libclang-dev libclc-XX-dev libllvmspirvlib-XX-dev clang
#   Target arm64 headers/libs: libglvnd-dev:arm64 libx11-dev:arm64 libx11-xcb-dev:arm64
#     libxcb-dri3-dev:arm64 libxcb-present-dev:arm64 libxcb-randr0-dev:arm64
#     libxcb-shm0-dev:arm64 libxcb-sync-dev:arm64 libxcb-xfixes0-dev:arm64
#     libxshmfence-dev:arm64 libxcb-glx0-dev:arm64 libxxf86vm-dev:arm64
#     libxext-dev:arm64 libxdamage-dev:arm64 x11proto-gl-dev
#     libwayland-dev:arm64 libwayland-egl-backend-dev:arm64 wayland-protocols wayland-scanner++
set -eu

cd "$(dirname "$0")"

for tool in meson ninja python3 pkg-config flex bison zip; do
   if ! command -v "$tool" >/dev/null 2>&1; then
      echo "error: $tool not found in PATH" >&2
      exit 1
   fi
done

ARCH="$(uname -m)"
HOSTB="${HOST_BUILD_DIR:-build-host}"
BUILD="${BUILD_DIR:-build-glibc-linux}"
DIST="${DIST_DIR:-dist-glibc}"
CROSS_PREFIX="${CROSS_PREFIX:-aarch64-linux-gnu}"
ARCHIVE="$DIST/mali-panfrost-glibc-aarch64.zip"

# --- stage 1: host precomp tools (needed so stage 2 stays LLVM-free) --------------------------
if [ ! -f "$HOSTB/build.ninja" ]; then
   meson setup "$HOSTB" \
      -Dbuildtype=debugoptimized \
      -Dmesa-clc=enabled -Dprecomp-compiler=enabled \
      -Dgallium-drivers=panfrost -Dvulkan-drivers= -Dplatforms= -Dllvm=enabled \
      -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dglx=disabled -Dgbm=disabled \
      -Dtools= -Dvideo-codecs= \
      -Dallow-fallback-for=libdrm --force-fallback-for=libdrm,expat,zlib \
      -Dlibdrm:default_library=static
fi
ninja -C "$HOSTB" src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 \
   src/panfrost/clc/panfrost_compile
mkdir -p "$HOSTB/bin"
for bin in src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 src/panfrost/clc/panfrost_compile; do
   dst="$HOSTB/bin/$(basename "$bin")"
   if [ ! -f "$dst" ] || [ "$HOSTB/$bin" -nt "$dst" ]; then
      cp "$HOSTB/$bin" "$dst"
   fi
done
PATH="$PWD/$HOSTB/bin:$PATH"
export PATH

# --- stage 2: aarch64 glibc driver (EGL + GLX + X11 DRI3 + Wayland + Surfaceless) -----------------
mkdir -p "$BUILD" "$DIST"
MESON_CROSS_ARGS=""

if [ "$ARCH" != "aarch64" ]; then
   CC_BIN="${CROSS_PREFIX}-gcc"
   CXX_BIN="${CROSS_PREFIX}-g++"
   AR_BIN="${CROSS_PREFIX}-ar"
   STRIP_BIN="${CROSS_PREFIX}-strip"
   for tool in "$CC_BIN" "$CXX_BIN" "$AR_BIN" "$STRIP_BIN"; do
      if ! command -v "$tool" >/dev/null 2>&1; then
         echo "error: $tool not found in PATH" >&2
         exit 1
      fi
   done

   PC_LIST="${PKG_CONFIG_LIBDIR:-'/usr/lib/aarch64-linux-gnu/pkgconfig', '/usr/share/pkgconfig'}"
   cat > "$BUILD/cross.ini" <<EOF
[binaries]
c = '$CC_BIN'
cpp = '$CXX_BIN'
ar = '$AR_BIN'
strip = '$STRIP_BIN'
pkg-config = 'pkg-config'

[properties]
pkg_config_libdir = [$PC_LIST]

[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF
   MESON_CROSS_ARGS="--cross-file $PWD/$BUILD/cross.ini"
else
   STRIP_BIN="${STRIP:-strip}"
fi

if [ ! -f "$BUILD/build.ninja" ]; then
   # shellcheck disable=SC2086
   meson setup "$BUILD" $MESON_CROSS_ARGS \
      --prefix=/usr \
      --buildtype=release \
      -Dplatforms=x11,wayland \
      -Degl=enabled \
      -Dglvnd=enabled \
      -Dgles2=enabled \
      -Dopengl=true \
      -Dgles1=disabled \
      -Dglx=dri \
      -Dgbm=enabled \
      -Dlibgbm-external=false \
      -Dgbm-backends-path=/opt/panfrost-kbase/gbm \
      -Dgallium-drivers=panfrost \
      -Dvulkan-drivers= \
      -Dxlib-lease=disabled \
      -Dmesa-clc=system \
      -Dprecomp-compiler=system \
      -Dllvm=disabled \
      -Dzstd=disabled \
      -Dlmsensors=disabled \
      -Dperfetto=false \
      -Dallow-fallback-for=libdrm,perfetto \
      --force-fallback-for=expat,libdrm,zlib \
      -Dlibdrm:default_library=static \
      -Dexpat:default_library=static \
      -Dzlib:default_library=static
fi

ninja -C "$BUILD"

# --- stage 3: stage install, strip, and package -----------------------------------------------
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

DESTDIR="$STAGE" meson install -C "$BUILD" --no-rebuild >/dev/null

GALLIUM_SO="$(basename "$STAGE"/usr/lib/libgallium-*.so)"
mkdir -p "$DIST/gbm"
cp "$STAGE/usr/lib/libEGL_mesa.so.0.0.0" "$DIST/"
cp "$STAGE/usr/lib/libGLX_mesa.so.0.0.0" "$DIST/"
cp "$STAGE/usr/lib/libgbm.so.1.0.0" "$DIST/"
cp "$STAGE/usr/lib/gbm/dri_gbm.so" "$DIST/gbm/"
cp "$STAGE/usr/lib/$GALLIUM_SO" "$DIST/"
cp "$STAGE/usr/share/glvnd/egl_vendor.d/50_mesa.json" "$DIST/"
if [ -f android/NOTICE.txt ]; then
   cp android/NOTICE.txt "$DIST/NOTICE.txt"
fi

"$STRIP_BIN" --strip-unneeded \
   "$DIST/libEGL_mesa.so.0.0.0" \
   "$DIST/libGLX_mesa.so.0.0.0" \
   "$DIST/libgbm.so.1.0.0" \
   "$DIST/gbm/dri_gbm.so" \
   "$DIST/$GALLIUM_SO"

ln -sfn libEGL_mesa.so.0.0.0 "$DIST/libEGL_mesa.so.0"
ln -sfn libEGL_mesa.so.0 "$DIST/libEGL_mesa.so"
ln -sfn libGLX_mesa.so.0.0.0 "$DIST/libGLX_mesa.so.0"
ln -sfn libGLX_mesa.so.0 "$DIST/libGLX_mesa.so"
ln -sfn libgbm.so.1.0.0 "$DIST/libgbm.so.1"
ln -sfn libgbm.so.1 "$DIST/libgbm.so"

PACK_FILES="libEGL_mesa.so.0.0.0 libEGL_mesa.so.0 libEGL_mesa.so libGLX_mesa.so.0.0.0 libGLX_mesa.so.0 libGLX_mesa.so libgbm.so.1.0.0 libgbm.so.1 libgbm.so gbm/dri_gbm.so $GALLIUM_SO 50_mesa.json"
if [ -f "$DIST/NOTICE.txt" ]; then
   PACK_FILES="$PACK_FILES NOTICE.txt"
fi
rm -f "$ARCHIVE"
# shellcheck disable=SC2086
(cd "$DIST" && zip -y -9 -q -r "$(basename "$ARCHIVE")" $PACK_FILES)
if [ -f install-glibc.sh ]; then
   cp install-glibc.sh "$DIST/install-glibc.sh"
   chmod +x "$DIST/install-glibc.sh"
fi

echo "Packaged: $ARCHIVE"
ls -lh "$DIST"
