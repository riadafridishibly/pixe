#!/usr/bin/env bash
# Static musl builds of the C libraries pixe-remote links (#57), for one
# architecture, made with zig:
#
#   tools/remote-deps.sh x86_64|aarch64 OUT
#
# OUT gets libturbojpeg.a, liblcms2.a and libstb_image_resize2.a. The sources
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
	"${simd[@]}" >/dev/null
cmake --build "$work/jpeg" --target turbojpeg-static -j "$(getconf _NPROCESSORS_ONLN)" >/dev/null
cp "$work/jpeg/libturbojpeg.a" "$out/"

mkdir -p "$work/lcms2"
pids=()
for f in "$work/lcms2-$LCMS2"/src/*.c; do
	"$cc" -O2 -c "$f" -I"$work/lcms2-$LCMS2/include" -o "$work/lcms2/$(basename "$f" .c).o" &
	pids+=($!)
done
# A bare `wait` returns 0 whatever the jobs did.
for pid in "${pids[@]}"; do wait "$pid"; done
rm -f "$out/liblcms2.a"
zig ar rcs "$out/liblcms2.a" "$work"/lcms2/*.o

"$cc" -O2 -c "$(odin root)/vendor/stb/src/stb_image_resize2.c" -o "$work/stb_image_resize2.o"
rm -f "$out/libstb_image_resize2.a"
zig ar rcs "$out/libstb_image_resize2.a" "$work/stb_image_resize2.o"

rm -rf "$work"
