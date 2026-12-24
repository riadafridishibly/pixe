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
# Flags go before the mode (./build.sh --parallel -v run ARGS):
#   --parallel     split codegen into one LLVM module per package, built on all
#                  cores: about 2 s instead of 11 s, but without inlining across
#                  packages. For iterating; install without it.
#   -v, --verbose  print each step's command, why a cached step runs or is
#                  skipped, and how long each took.
#
# Needs odin, SDL3, libjpeg-turbo, libpng, libwebp and lcms2, Rust for flashraw, and
# zig for remote folders (optional). On macOS:
#   brew install odin sdl3 jpeg-turbo libpng webp little-cms2 zig
#   curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
# On Linux also glslc (shaderc), SDL3 3.4 or newer and libjpeg-turbo 3 or newer,
# which stable distributions may not have yet; tools/linux/Dockerfile lists
# Debian's packages.
# Set PIXE_PREFIX to use libraries from another prefix (e.g. a local build on Linux).
set -euo pipefail
cd "$(dirname "$0")"

parallel=
verbose=
while [[ ${1:-} == -* ]]; do
	case $1 in
		--parallel) parallel=1 ;;
		-v | --verbose) verbose=1 ;;
		*) echo "unknown flag $1" >&2; exit 2 ;;
	esac
	shift
done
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
[[ -n $parallel ]] && flags+=(-use-separate-modules)

# EPOCHREALTIME needs bash 5; macOS's /bin/bash 3.2 falls back to whole seconds.
t0=${EPOCHREALTIME:-$SECONDS}
say() {
	if [[ -n $verbose ]]; then echo "build: $*" >&2; fi
}
since() {
	awk -v s="$1" -v e="${EPOCHREALTIME:-$SECONDS}" 'BEGIN { printf "%.2fs", e - s }'
}
# step NAME CMD...: runs CMD; with -v, prints it first and its time after.
step() {
	local name=$1 start=${EPOCHREALTIME:-$SECONDS}
	shift
	say "$name: $*"
	"$@"
	if [[ -n $verbose ]]; then say "$name took $(since "$start")"; fi
}
say "$mode build${parallel:+, parallel codegen}"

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
cargo_flags=(--release --locked --target-dir ../../build/cargo)
[[ -z $verbose ]] && cargo_flags+=(--quiet)
(cd third_party/flashraw && step flashraw cargo build "${cargo_flags[@]}")

# Clay (UI layout), pinned as a copy of clay.h in third_party/clay and built
# here rather than linked from the prebuilt libraries its Odin bindings ship.
clay=build/clay/libclay.a
if [[ ! -f $clay || third_party/clay/clay.h -nt $clay || third_party/clay/clay.c -nt $clay ]]; then
	mkdir -p build/clay
	step clay cc -O2 -c third_party/clay/clay.c -o build/clay/clay.o
	rm -f "$clay"
	step clay ar rcs "$clay" build/clay/clay.o
else
	say "clay: up to date"
fi

# pixe-remote, the helper that `pixe host:path` runs on the host (#57): the
# scanner and the thumbnail code built for Linux and linked statically
# against musl by zig, so it runs whatever libc the host has. Its C libraries
# are built by tools/remote-deps.sh (needs cmake), once. pixe embeds both
# builds. Without zig, pixe is built without them and can't open remote
# folders. The helper is rebuilt only when the packages it imports, its C
# libraries, build.sh, its flags or the compiler change; the stamp file
# records the last two. Test runs leave the last builds alone.
remote=build/pixe-remote
if [[ $mode == test ]]; then
	:
elif command -v zig >/dev/null; then
	for deps in build/remote-deps/{x86_64,aarch64}; do
		if [[ ! -f $deps/libturbojpeg.a || tools/remote-deps.sh -nt $deps/libturbojpeg.a ]]; then
			step "remote-deps ${deps##*/}" tools/remote-deps.sh "${deps##*/}" "$deps"
		else
			say "remote-deps ${deps##*/}: up to date"
		fi
	done
	helper_flags=(-o:speed -vet -strict-style)
	[[ -n $parallel ]] && helper_flags+=(-use-separate-modules)
	stamp="$(odin version) ${helper_flags[*]}"
	why=
	if [[ ! -f $remote/stamp ]]; then
		why="no earlier build"
	elif [[ $(<"$remote/stamp") != "$stamp" ]]; then
		why="compiler or flags changed"
	elif [[ build.sh -nt $remote/stamp ]]; then
		why="build.sh changed"
	else
		changed=$(
			find src/helper src/cache src/decode src/library src/color -name '*.odin' ! -name '*_test.odin' -newer "$remote/stamp"
			find build/remote-deps/{x86_64,aarch64} -name '*.a' -newer "$remote/stamp"
		)
		if [[ -n $changed ]]; then why="${changed%%$'\n'*} changed"; fi
	fi
	if [[ -n $why ]]; then
		say "pixe-remote: rebuilding, $why"
		rm -rf "$remote"
		# Both architectures at once: without --parallel each is one thread.
		pids=()
		for arch in amd64:x86_64 arm64:aarch64; do
			(
				obj=$remote/obj-${arch%%:*}
				mkdir -p "$obj"
				step "pixe-remote ${arch%%:*}" odin build src/helper -target:linux_${arch%%:*} -build-mode:obj "${helper_flags[@]}" -out:"$obj"/helper.o
				step "pixe-remote ${arch%%:*} link" zig cc -target "${arch##*:}"-linux-musl -static -s "$obj"/*.o build/remote-deps/"${arch##*:}"/*.a -o $remote/linux-${arch%%:*}
			) &
			pids+=($!)
		done
		for pid in "${pids[@]}"; do wait "$pid"; done
		echo "$stamp" >"$remote/stamp"
	else
		say "pixe-remote: up to date"
	fi
else
	rm -rf "$remote"
	echo "note: zig not found, so this build can't open remote folders (brew install zig)" >&2
fi

# stb_image_resize2 for the thumbnails, from the copy Odin ships (see
# src/cache/thumb.odin).
stb=build/stb/libstb_image_resize2.a
stb_src=$(odin root)/vendor/stb/src/stb_image_resize2.c
if [[ ! -f $stb || $stb_src -nt $stb ]]; then
	mkdir -p build/stb
	step stb cc -O2 -c "$stb_src" -o build/stb/stb_image_resize2.o
	step stb ar rcs "$stb" build/stb/stb_image_resize2.o
else
	say "stb: up to date"
fi

if [[ $(uname) != Darwin ]]; then
	# Odin's vendor:stb, which draws the text, comes without its libraries on
	# Linux; Odin ships the script that builds them into its own folder.
	if [[ ! -f $(odin root)/vendor/stb/lib/stb_truetype.a ]]; then
		step "odin stb" sh "$(odin root)/vendor/stb/src/build_stb.sh" unix
	fi
	# The shaders, as SPIR-V for Vulkan. macOS uses quad.metal instead.
	mkdir -p build/shaders
	for entry in vs_main fs_main fs_color fs_round; do
		stage=fragment
		[[ $entry == vs_* ]] && stage=vertex
		spv=build/shaders/$entry.spv
		if [[ ! -f $spv || src/gfx/quad.hlsl -nt $spv ]]; then
			step "shader $entry" glslc -O -x hlsl -fshader-stage=$stage -fentry-point=$entry src/gfx/quad.hlsl -o "$spv"
		fi
	done
fi

if [[ $mode == test ]]; then
	for pkg in src/cache src/color src/decode src/feed src/fuzzy src/library; do
		step "test ${pkg#src/}" odin test "$pkg" "${flags[@]}" -out:build/test-"$(basename "$pkg")"
	done
	say "done in $(since "$t0")"
	exit
fi
step pixe odin build src -out:build/pixe "${flags[@]}"
# Release builds carry no symbols: the symbol table (mostly mangled Rust names
# and debug-map entries for Rust's prebuilt std) is about a third of the file.
[[ $mode != debug ]] && step strip strip build/pixe
say "done in $(since "$t0")"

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
