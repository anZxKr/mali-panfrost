#!/bin/sh
# Build Panfrost X11 (EGL + GLX DRI3 + Surfaceless) via Mali kbase for Android Termux
# (arm or aarch64) and package it as a Termux .deb installing into $PREFIX/lib with dpkg-divert.
#
# usage: TERMUX_ARCH=aarch64 ./build-termux.sh [path-to-android-ndk]
#   The NDK can also come from ANDROID_NDK_HOME or ANDROID_NDK_ROOT (or $HOME/Android/Sdk/ndk/*).
#
# Optional environment overrides:
#   TERMUX_ARCH      Target Termux architecture: aarch64 (default) or arm
#   BUILD_DIR        Build workspace directory (default: build-termux-<arch>)
#   DIST_DIR         Output directory (default: dist-termux-<arch>)
#   HOST_BUILD_DIR   Host precomp tools directory (default: build-host)
#   TERMUX_REPO_BASE Termux APT base URL (default: https://packages-cf.termux.dev/apt)
set -eu

cd "$(dirname "$0")"

ARCH="${TERMUX_ARCH:-aarch64}"
case "$ARCH" in
   aarch64)
      NDK_TRIPLE="aarch64-linux-android29"
      MESON_CPU_FAMILY="aarch64"
      MESON_CPU="aarch64"
      ARCH_CFLAGS="'-D_FILE_OFFSET_BITS=64'"
      TERMUX_BIN_ARCH="binary-aarch64"
      DEB_ARCH="aarch64"
      ;;
   arm)
      NDK_TRIPLE="armv7a-linux-androideabi29"
      MESON_CPU_FAMILY="arm"
      MESON_CPU="armv7a"
      ARCH_CFLAGS="'-D_FILE_OFFSET_BITS=64', '-mfloat-abi=softfp', '-mfpu=neon'"
      TERMUX_BIN_ARCH="binary-arm"
      DEB_ARCH="arm"
      ;;
   *)
      echo "error: unsupported TERMUX_ARCH '$ARCH' (use aarch64 or arm)" >&2
      exit 1
      ;;
esac

NDK="${1:-${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}}"
if [ -z "$NDK" ] && [ -d "$HOME/Android/Sdk/ndk" ]; then
   NDK="$(find "$HOME/Android/Sdk/ndk" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
fi
if [ -z "$NDK" ] || [ ! -d "$NDK" ]; then
   echo "error: pass the Android NDK path or set ANDROID_NDK_HOME" >&2
   exit 1
fi

case "$(uname -s)" in
   Linux*) HOST=linux-x86_64 ;;
   *) echo "error: build on Linux (or WSL); stage 1 needs LLVM" >&2; exit 1 ;;
esac

BIN="$NDK/toolchains/llvm/prebuilt/$HOST/bin"
if [ ! -x "$BIN/${NDK_TRIPLE}-clang" ]; then
   echo "error: compiler $BIN/${NDK_TRIPLE}-clang not found" >&2
   exit 1
fi

for tool in meson ninja python3 pkg-config flex bison dpkg-deb curl; do
   if ! command -v "$tool" >/dev/null 2>&1; then
      echo "error: $tool not found in PATH" >&2
      exit 1
   fi
done

HOSTB="${HOST_BUILD_DIR:-build-host}"
BUILD="${BUILD_DIR:-build-termux-$ARCH}"
DIST="${DIST_DIR:-dist-termux-$ARCH}"
REPO_BASE="${TERMUX_REPO_BASE:-https://packages-cf.termux.dev/apt}"
TPREFIX="/data/data/com.termux/files/usr"

case "$BUILD" in
   /*) BUILD_ABS="$BUILD" ;;
   *) BUILD_ABS="$PWD/$BUILD" ;;
esac

# --- stage 1: host precomp tools ---------------------------------------------------------------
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

# --- stage 2: Termux X11/GLVND sysroot ---------------------------------------------------------
SYSROOT="$BUILD_ABS/sysroot"
SYS_USR="$SYSROOT$TPREFIX"
mkdir -p "$BUILD_ABS/debs" "$SYSROOT" "$DIST"

if [ ! -f "$SYS_USR/lib/pkgconfig/x11.pc" ]; then
   echo "Staging Termux $DEB_ARCH X11 + libglvnd sysroot..."
   python3 - "$REPO_BASE" "$BUILD_ABS/debs" "$SYSROOT" "$TPREFIX" "$TERMUX_BIN_ARCH" <<'PY'
import gzip, os, pathlib, subprocess, sys

repo_base, deb_dir, sysroot, tprefix, bin_arch = sys.argv[1:6]
wanted = {
    "libandroid-shmem", "libglvnd", "libglvnd-dev",
    "libx11", "libxau", "libxcb", "libxdmcp",
    "libxext", "libxfixes", "libxshmfence", "libxxf86vm", "xorgproto",
}
feeds = [
    ("termux-main", f"dists/stable/main/{bin_arch}/Packages.gz"),
    ("termux-x11", f"dists/x11/main/{bin_arch}/Packages.gz"),
]
pkg_urls = {}
for name, rel in feeds:
    url = f"{repo_base}/{name}/{rel}"
    raw = subprocess.check_output(["curl", "-fsSL", "--max-time", "30", url])
    data = gzip.decompress(raw).decode("utf-8", errors="replace")
    cur = {}
    for line in data.splitlines() + [""]:
        if not line.strip():
            pkg = cur.get("Package")
            if pkg in wanted and pkg not in pkg_urls and "Filename" in cur:
                pkg_urls[pkg] = f"{repo_base}/{name}/{cur['Filename']}"
            cur = {}
        elif ":" in line and not line[0].isspace():
            k, v = line.split(":", 1)
            cur[k.strip()] = v.strip()

missing = sorted(wanted - pkg_urls.keys())
if missing:
    raise SystemExit(f"Missing Termux packages in index: {missing}")

for pkg in sorted(wanted):
    url = pkg_urls[pkg]
    dest = os.path.join(deb_dir, os.path.basename(url))
    if not os.path.exists(dest):
        subprocess.run(["curl", "-fsSL", "--max-time", "60", "-o", dest, url], check=True)
    subprocess.run(["dpkg-deb", "-x", dest, sysroot], check=True)

pc_root = pathlib.Path(sysroot + tprefix + "/lib/pkgconfig")
for pc in pc_root.glob("*.pc"):
    txt = pc.read_text()
    new = txt.replace(tprefix, sysroot + tprefix)
    if new != txt:
        pc.write_text(new)
PY
fi

# --- stage 3: cross-compile Mesa (X11 EGL + GLX DRI3 + Surfaceless) ----------------------------
CC_PREFIX=""
if command -v ccache >/dev/null 2>&1; then
   CC_PREFIX="'ccache', "
fi

cat > "$BUILD_ABS/android-termux-${ARCH}.ini" <<EOF
[binaries]
ar = '$BIN/llvm-ar'
c = [${CC_PREFIX}'$BIN/${NDK_TRIPLE}-clang']
cpp = [${CC_PREFIX}'$BIN/${NDK_TRIPLE}-clang++']
c_ld = 'lld'
cpp_ld = 'lld'
strip = '$BIN/llvm-strip'
pkg-config = '/usr/bin/pkg-config'

[built-in options]
c_args = [$ARCH_CFLAGS]
cpp_args = [$ARCH_CFLAGS]
c_link_args = ['-L$SYS_USR/lib', '-Wl,-rpath,\$ORIGIN:$TPREFIX/lib', '-Wl,--undefined-version', '-llog', '-lsync', '-landroid-shmem']
cpp_link_args = ['-static-libstdc++', '-L$SYS_USR/lib', '-Wl,-rpath,\$ORIGIN:$TPREFIX/lib', '-Wl,--undefined-version', '-llog', '-lsync', '-landroid-shmem']

[properties]
pkg_config_libdir = '$SYS_USR/lib/pkgconfig'
needs_exe_wrapper = true

[host_machine]
system = 'android'
cpu_family = '$MESON_CPU_FAMILY'
cpu = '$MESON_CPU'
endian = 'little'
EOF

if [ ! -f "$BUILD_ABS/mesa-build/build.ninja" ]; then
   meson setup "$BUILD_ABS/mesa-build" \
      --cross-file "$BUILD_ABS/android-termux-${ARCH}.ini" \
      --prefix="$TPREFIX/opt/panfrost-kbase" \
      --buildtype=release \
      -Dplatforms=x11 \
      -Degl=enabled \
      -Dglvnd=enabled \
      -Dgles2=enabled \
      -Dopengl=true \
      -Dgles1=disabled \
      -Dglx=dri \
      -Dgbm=disabled \
      -Dxlib-lease=disabled \
      -Dgallium-drivers=panfrost \
      -Dvulkan-drivers= \
      -Dmesa-clc=system \
      -Dprecomp-compiler=system \
      -Dllvm=disabled \
      -Dzstd=disabled \
      -Dlmsensors=disabled \
      -Dperfetto=false \
      -Dandroid-libbacktrace=disabled \
      -Dallow-fallback-for=libdrm \
      --force-fallback-for=expat,libdrm \
      -Dlibdrm:default_library=static \
      -Dexpat:default_library=static \
      -Dglvnd-vendor-name=mesa
fi

ninja -C "$BUILD_ABS/mesa-build"

# --- stage 4: strip & package Termux .deb ------------------------------------------------------
rm -rf "$BUILD_ABS/install" "$BUILD_ABS/pkgroot"
DESTDIR="$BUILD_ABS/install" meson install -C "$BUILD_ABS/mesa-build" --no-rebuild >/dev/null

SRC_LIB="$BUILD_ABS/install$TPREFIX/opt/panfrost-kbase/lib"
PKG_ROOT="$BUILD_ABS/pkgroot"
GALLIUM_SO="$(basename "$SRC_LIB"/libgallium-*.so)"
VER="$(tr -d '[:space:]' < VERSION | sed 's/-devel$//')"
OUT_DEB="$DIST/panfrost-kbase-mesa_${VER}-1_${DEB_ARCH}.deb"

mkdir -p \
   "$PKG_ROOT/DEBIAN" \
   "$PKG_ROOT$TPREFIX/lib" \
   "$PKG_ROOT$TPREFIX/share/glvnd/egl_vendor.d"

for f in libEGL_mesa.so libGLX_mesa.so "$GALLIUM_SO"; do
   cp -a "$SRC_LIB/$f" "$PKG_ROOT$TPREFIX/lib/$f"
   chmod 0755 "$PKG_ROOT$TPREFIX/lib/$f"
   "$BIN/llvm-strip" --strip-unneeded "$PKG_ROOT$TPREFIX/lib/$f"
done

ln -s libEGL_mesa.so "$PKG_ROOT$TPREFIX/lib/libEGL_mesa.so.0"
ln -s libGLX_mesa.so "$PKG_ROOT$TPREFIX/lib/libGLX_mesa.so.0"

cat > "$PKG_ROOT$TPREFIX/share/glvnd/egl_vendor.d/00_panfrost_mesa.json" <<EOF
{
    "file_format_version" : "1.0.0",
    "ICD" : {
        "library_path" : "$TPREFIX/lib/libEGL_mesa.so.0"
    }
}
EOF
chmod 0644 "$PKG_ROOT$TPREFIX/share/glvnd/egl_vendor.d/00_panfrost_mesa.json"

INSTALLED_KB="$(du -sk "$PKG_ROOT/data" | awk '{print $1}')"
cat > "$PKG_ROOT/DEBIAN/control" <<EOF
Package: panfrost-kbase-mesa
Architecture: ${DEB_ARCH}
Installed-Size: ${INSTALLED_KB}
Maintainer: panfrost-kbase
Version: ${VER}-1
Depends: libglvnd, libandroid-shmem, libx11, libxcb, libxext, libxshmfence, libxxf86vm
Description: Panfrost Gallium3D (EGL + GLX DRI3 + Surfaceless) via Mali kbase for Termux ${DEB_ARCH} X11
EOF
chmod 0644 "$PKG_ROOT/DEBIAN/control"

cat > "$PKG_ROOT/DEBIAN/preinst" <<'EOF'
#!/data/data/com.termux/files/usr/bin/sh
set -e
TPREFIX="/data/data/com.termux/files/usr"
case "$1" in
  install|upgrade)
    for f in libEGL_mesa.so libEGL_mesa.so.0 libGLX_mesa.so libGLX_mesa.so.0; do
      p="$TPREFIX/lib/$f"
      owner="$(dpkg-divert --listpackage "$p" 2>/dev/null || true)"
      if [ "$owner" != "panfrost-kbase-mesa" ]; then
        dpkg-divert --package panfrost-kbase-mesa --add --rename \
          --divert "$p.stock" "$p"
      fi
    done
    ;;
esac
EOF
chmod 0755 "$PKG_ROOT/DEBIAN/preinst"

cat > "$PKG_ROOT/DEBIAN/postrm" <<'EOF'
#!/data/data/com.termux/files/usr/bin/sh
set -e
TPREFIX="/data/data/com.termux/files/usr"
case "$1" in
  remove|abort-install|disappear)
    for f in libEGL_mesa.so libEGL_mesa.so.0 libGLX_mesa.so libGLX_mesa.so.0; do
      p="$TPREFIX/lib/$f"
      owner="$(dpkg-divert --listpackage "$p" 2>/dev/null || true)"
      if [ "$owner" = "panfrost-kbase-mesa" ]; then
        dpkg-divert --package panfrost-kbase-mesa --remove --rename \
          --divert "$p.stock" "$p"
      fi
    done
    ;;
esac
EOF
chmod 0755 "$PKG_ROOT/DEBIAN/postrm"

find "$PKG_ROOT" -type d -exec chmod 0755 {} +
dpkg-deb -Zxz --root-owner-group --build "$PKG_ROOT" "$OUT_DEB"

echo "Packaged: $OUT_DEB"
ls -lh "$OUT_DEB"
