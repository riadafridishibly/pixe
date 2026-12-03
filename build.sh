#!/usr/bin/env bash
# Builds pixe.
#
#   ./build.sh                release build -> build/pixe
#   ./build.sh debug          debug build with SDL_GPU validation
#   ./build.sh run ARGS       release build, then run it
#   ./build.sh test           run the package tests
#   ./build.sh install [DIR]  release build, then copy it to DIR (default ~/.local/bin)
#   ./build.sh uninstall [DIR]
#
# Needs odin, SDL3, libjpeg-turbo, libpng, libwebp and lcms2, Rust for flashraw, and
# zig for remote folders (optional). On macOS:
#   brew install odin sdl3 jpeg-turbo libpng webp little-cms2 zig
#   curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
# Set PIXE_PREFIX to use libraries from another prefix (e.g. a local build on Linux).
set -euo pipefail
cd "$(dirname "$0")"

mode=${1:-release}
[[ $# -gt 0 ]] && shift

if [[ $mode == install || $mode == uninstall ]]; then
	dir=${1:-$HOME/.local/bin}
	if [[ $mode == uninstall ]]; then
		rm -f "$dir/pixe"
		echo "removed $dir/pixe"
		exit
	fi
fi

prefix=${PIXE_PREFIX:-}
if [[ -z $prefix && $(uname) == Darwin ]]; then
	prefix=$(brew --prefix 2>/dev/null || echo /opt/homebrew)
fi

flags=(-vet -strict-style)
[[ -n $prefix ]] && flags+=("-extra-linker-flags:-L$prefix/lib -Wl,-rpath,$prefix/lib")
case $mode in
	debug | test) flags+=(-debug -o:none) ;;
	release | run | install) flags+=(-o:speed) ;;
	*) echo "unknown mode $mode" >&2; exit 2 ;;
esac

mkdir -p build
# flashraw, pinned in third_party/flashraw (Cargo.lock; see its Cargo.toml).
# --locked refuses to build if the lockfile would change. Run from that
# folder so rustup picks up its rust-toolchain.toml.
# rustup's installer puts cargo in ~/.cargo/bin, which a new shell may not
# have on PATH yet; Homebrew's rustup is keg-only.
if ! command -v cargo >/dev/null; then
	for d in "$HOME/.cargo/bin" "${prefix:+$prefix/opt/rustup/bin}"; do
		[[ -n $d && -x $d/cargo ]] && PATH=$d:$PATH && break
	done
fi
if ! command -v cargo >/dev/null; then
	echo "cargo not found: install Rust with rustup (https://rustup.rs) to build flashraw" >&2
	exit 1
fi
(cd third_party/flashraw && cargo build --release --locked --quiet --target-dir ../../build/cargo)

# Clay (UI layout), pinned as a copy of clay.h in third_party/clay and built
# here rather than linked from the prebuilt libraries its Odin bindings ship.
clay=build/clay/libclay.a
if [[ ! -f $clay || third_party/clay/clay.h -nt $clay || third_party/clay/clay.c -nt $clay ]]; then
	mkdir -p build/clay
	cc -O2 -c third_party/clay/clay.c -o build/clay/clay.o
	rm -f "$clay"
	ar rcs "$clay" build/clay/clay.o
fi

# pixe-remote, the helper that `pixe host:path` runs on the host (#57): the
# scanner and the thumbnail code built for Linux and linked statically
# against musl by zig, so it runs whatever libc the host has. Its C libraries
# are built by tools/remote-deps.sh (needs cmake), once. pixe embeds both
# builds. Without zig, pixe is built without them and can't open remote
# folders. Test runs leave the last builds alone.
[[ $mode == test ]] || rm -rf build/pixe-remote
if [[ $mode == test ]]; then
	:
elif command -v zig >/dev/null; then
	for arch in amd64:x86_64 arm64:aarch64; do
		deps=build/remote-deps/${arch##*:}
		if [[ ! -f $deps/libturbojpeg.a || tools/remote-deps.sh -nt $deps/libturbojpeg.a ]]; then
			tools/remote-deps.sh "${arch##*:}" "$deps"
		fi
		obj=build/pixe-remote/obj-${arch%%:*}
		mkdir -p "$obj"
		odin build src/helper -target:linux_${arch%%:*} -build-mode:obj -o:speed -vet -strict-style -out:"$obj"/helper.o
		zig cc -target "${arch##*:}"-linux-musl -static -s "$obj"/*.o "$deps"/*.a -o build/pixe-remote/linux-${arch%%:*}
	done
else
	echo "note: zig not found, so this build can't open remote folders (brew install zig)" >&2
fi

# stb_image_resize2 for the thumbnails, from the copy Odin ships (see
# src/cache/thumb.odin).
stb=build/stb/libstb_image_resize2.a
if [[ ! -f $stb ]]; then
	mkdir -p build/stb
	cc -O2 -c "$(odin root)/vendor/stb/src/stb_image_resize2.c" -o build/stb/stb_image_resize2.o
	ar rcs "$stb" build/stb/stb_image_resize2.o
fi

if [[ $mode == test ]]; then
	for pkg in src/cache src/color src/decode src/feed src/fuzzy src/library; do
		odin test "$pkg" "${flags[@]}" -out:build/test-"$(basename "$pkg")"
	done
	exit
fi
odin build src -out:build/pixe "${flags[@]}"
# Release builds carry no symbols: the symbol table (mostly mangled Rust names
# and debug-map entries for Rust's prebuilt std) is about a third of the file.
[[ $mode != debug ]] && strip build/pixe

case $mode in
	run) exec build/pixe "$@" ;;
	install)
		mkdir -p "$dir"
		install -m 755 build/pixe "$dir/pixe"
		echo "installed $dir/pixe"
		case ":$PATH:" in
			*":$dir:"*) ;;
			*) echo "note: $dir is not on your PATH" ;;
		esac
		;;
esac
