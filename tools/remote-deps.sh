#!/usr/bin/env bash
# Static musl builds of the C libraries pixe-remote links (#57), for one
# architecture, made with zig:
#
#   tools/remote-deps.sh x86_64|aarch64 OUT
#
# OUT gets libturbojpeg.a, liblcms2.a, libpng16.a, libz.a, libwebpdecoder.a,
# libwebpdemux.a and libstb_image_resize2.a. The sources
# are pinned to the releases Homebrew ships, checked against their SHA-256,
# and downloaded once into build/remote-deps/dl. Updating one is a
# deliberate change: read what changed upstream first.
set -euo pipefail
cd "$(dirname "$0")/.."

arch=$1
out=$2

JPEG_TURBO=3.2.1
JPEG_TURBO_URL=https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$JPEG_TURBO/libjpeg-turbo-$JPEG_TURBO.tar.gz
JPEG_TURBO_SHA=c27ad72a68da151177929aa969ae773a2da5ac2af9ce946079314fdac8cece7f
LCMS2=2.20
LCMS2_URL=https://github.com/mm2/Little-CMS/releases/download/lcms$LCMS2/lcms2-$LCMS2.tar.gz
LCMS2_SHA=18ff5504fa9cc8a2b1f3591180d90ead16c8a2ea78e530523b46eab70e1ca6b9
LIBPNG=1.6.59
LIBPNG_URL=https://downloads.sourceforge.net/project/libpng/libpng16/$LIBPNG/libpng-$LIBPNG.tar.xz
LIBPNG_SHA=d80dd2a38a37f803cb9b6ac7b14bd6e74ddc3b654780a8380bdf93523fdb4389
# zlib.net keeps only the latest release at the top level; fossils has them all.
ZLIB=1.4
ZLIB_URL=https://zlib.net/fossils/zlib-$ZLIB.tar.gz
ZLIB_SHA=02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584
LIBWEBP=1.6.0
LIBWEBP_URL=https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-$LIBWEBP.tar.gz
LIBWEBP_SHA=e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564

dl=build/remote-deps/dl
work=build/remote-deps/work-$arch
mkdir -p "$dl" "$out"
rm -rf "$work"
mkdir -p "$work/bin"

fetch() { # url sha256 -> path of the checked tarball
	local file
	file=$dl/$(basename "$1")
	if [[ ! -f $file ]]; then
		curl -fsSL "$1" -o "$file.part"
		mv "$file.part" "$file"
	fi
	if [[ $(shasum -a 256 "$file" | cut -d' ' -f1) != "$2" ]]; then
		echo "$file doesn't match its pinned SHA-256; delete it to download it again" >&2
		exit 1
	fi
	echo "$file"
}

# cmake wants one program per tool.
cc=$work/bin/cc
printf '#!/bin/sh\nexec zig cc -target %s-linux-musl "$@"\n' "$arch" > "$cc"
printf '#!/bin/sh\nexec zig ar "$@"\n' > "$work/bin/ar"
printf '#!/bin/sh\nexec zig ranlib "$@"\n' > "$work/bin/ranlib"
chmod +x "$work"/bin/*

tar -xzf "$(fetch "$JPEG_TURBO_URL" "$JPEG_TURBO_SHA")" -C "$work"
tar -xzf "$(fetch "$LCMS2_URL" "$LCMS2_SHA")" -C "$work"
tar -xJf "$(fetch "$LIBPNG_URL" "$LIBPNG_SHA")" -C "$work"
tar -xzf "$(fetch "$ZLIB_URL" "$ZLIB_SHA")" -C "$work"
tar -xzf "$(fetch "$LIBWEBP_URL" "$LIBWEBP_SHA")" -C "$work"

# Compiles C files in parallel into OUT/NAME.a: archive NAME DIR [CFLAGS...] -- FILES...
archive() {
	local name=$1 dir=$2 flags=() pids=()
	shift 2
	while [[ $1 != -- ]]; do flags+=("$1"); shift; done
	shift
	mkdir -p "$dir"
	for f in "$@"; do
		"$cc" -O2 -c "$f" "${flags[@]}" -o "$dir/$(basename "$(dirname "$f")")-$(basename "$f" .c).o" &
		pids+=($!)
	done
	# A bare `wait` returns 0 whatever the jobs did.
	for pid in "${pids[@]}"; do wait "$pid"; done
	rm -f "$out/$name.a"
	zig ar rcs "$out/$name.a" "$dir"/*.o
}

# zlib without gzip file I/O, for libpng and libjpeg-turbo (which otherwise
# bundles its own, for its PNG support, and the two would clash).
z=$work/zlib-$ZLIB
archive libz "$work/zlib" -DHAVE_UNISTD_H -- "$z"/{adler32,compress,crc32,deflate,infback,inffast,inflate,inftrees,trees,uncompr,zutil}.c

# libjpeg-turbo's x86 SIMD is assembly and needs nasm; ARM's NEON is C.
simd=()
if [[ $arch == x86_64 ]]; then
	if command -v nasm >/dev/null; then
		simd=(-DCMAKE_ASM_NASM_COMPILER="$(command -v nasm)")
	else
		echo "note: nasm not found, so pixe-remote for x86_64 decodes without SIMD (brew install nasm)" >&2
		simd=(-DWITH_SIMD=0)
	fi
fi
cmake -S "$work/libjpeg-turbo-$JPEG_TURBO" -B "$work/jpeg" -G "Unix Makefiles" \
	-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR="$arch" \
	-DCMAKE_C_COMPILER="$PWD/$cc" -DCMAKE_AR="$PWD/$work/bin/ar" -DCMAKE_RANLIB="$PWD/$work/bin/ranlib" \
	-DCMAKE_BUILD_TYPE=Release -DENABLE_SHARED=0 -DENABLE_STATIC=1 -DWITH_TOOLS=0 -DWITH_TESTS=0 \
	-DWITH_SYSTEM_ZLIB=1 -DZLIB_INCLUDE_DIR="$PWD/$z" -DZLIB_LIBRARY="$PWD/$out/libz.a" -DCMAKE_C_FLAGS="-I$PWD/$z" \
	"${simd[@]}" >/dev/null
cmake --build "$work/jpeg" --target turbojpeg-static -j "$(getconf _NPROCESSORS_ONLN)" >/dev/null
cp "$work/jpeg/libturbojpeg.a" "$out/"

archive liblcms2 "$work/lcms2" -I"$work/lcms2-$LCMS2/include" -- "$work/lcms2-$LCMS2"/src/*.c

# libpng with the default configuration and its SIMD filters, as its CMake
# build makes it.
png=$work/libpng-$LIBPNG
cp "$png/scripts/pnglibconf.h.prebuilt" "$png/pnglibconf.h"
png_simd=()
case $arch in
	x86_64) png_simd=("$png"/intel/*.c) ;;
	aarch64) png_simd=("$png"/arm/*.c) ;;
esac
png_flags=(-I"$png" -I"$z")
[[ $arch == x86_64 ]] && png_flags+=(-DPNG_INTEL_SSE)
archive libpng16 "$work/png" "${png_flags[@]}" -- \
	"$png"/{png,pngerror,pngget,pngmem,pngpread,pngread,pngrio,pngrtran,pngrutil,pngset,pngtrans,pngwio,pngwrite,pngwtran,pngwutil}.c \
	"${png_simd[@]}"

# libwebp's decoder and demuxer (for animations), through its CMake build,
# which compiles the SSE4.1 and AVX2 files with their flags and picks them at
# run time.
cmake -S "$work/libwebp-$LIBWEBP" -B "$work/webp" -G "Unix Makefiles" \
	-DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR="$arch" \
	-DCMAKE_C_COMPILER="$PWD/$cc" -DCMAKE_AR="$PWD/$work/bin/ar" -DCMAKE_RANLIB="$PWD/$work/bin/ranlib" \
	-DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=0 \
	-DWEBP_BUILD_ANIM_UTILS=0 -DWEBP_BUILD_CWEBP=0 -DWEBP_BUILD_DWEBP=0 -DWEBP_BUILD_GIF2WEBP=0 \
	-DWEBP_BUILD_IMG2WEBP=0 -DWEBP_BUILD_VWEBP=0 -DWEBP_BUILD_WEBPINFO=0 -DWEBP_BUILD_LIBWEBPMUX=0 \
	-DWEBP_BUILD_WEBPMUX=0 -DWEBP_BUILD_EXTRAS=0 >/dev/null
cmake --build "$work/webp" --target webpdecoder webpdemux -j "$(getconf _NPROCESSORS_ONLN)" >/dev/null
cp "$work/webp/libwebpdecoder.a" "$work/webp/libwebpdemux.a" "$out/"

"$cc" -O2 -c "$(odin root)/vendor/stb/src/stb_image_resize2.c" -o "$work/stb_image_resize2.o"
rm -f "$out/libstb_image_resize2.a"
zig ar rcs "$out/libstb_image_resize2.a" "$work/stb_image_resize2.o"

rm -rf "$work"
