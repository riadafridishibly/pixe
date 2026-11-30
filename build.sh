#!/usr/bin/env bash
# Builds the Odin rewrite (v2). The Swift app still builds with `swift build`.
#
#   ./build.sh            release build -> build/pixe
#   ./build.sh debug      debug build with SDL_GPU validation
#   ./build.sh run ARGS   release build, then run it
#   ./build.sh test       run the package tests
#
# Needs odin, SDL3, libjpeg-turbo and lcms2. On macOS:
#   brew install odin sdl3 jpeg-turbo little-cms2
# Set PIXE_PREFIX to use libraries from another prefix (e.g. a local build on Linux).
set -euo pipefail
cd "$(dirname "$0")"

mode=${1:-release}
[[ $# -gt 0 ]] && shift

prefix=${PIXE_PREFIX:-}
if [[ -z $prefix && $(uname) == Darwin ]]; then
	prefix=$(brew --prefix 2>/dev/null || echo /opt/homebrew)
fi

flags=(-vet -strict-style)
[[ -n $prefix ]] && flags+=("-extra-linker-flags:-L$prefix/lib -Wl,-rpath,$prefix/lib")
case $mode in
	debug | test) flags+=(-debug -o:none) ;;
	release | run) flags+=(-o:speed) ;;
	*) echo "unknown mode $mode" >&2; exit 2 ;;
esac

mkdir -p build
if [[ $mode == test ]]; then
	for pkg in src/cache src/color src/decode src/feed src/library; do
		odin test "$pkg" "${flags[@]}" -out:build/test-"$(basename "$pkg")"
	done
	exit
fi
odin build src -out:build/pixe "${flags[@]}"

if [[ $mode == run ]]; then
	exec build/pixe "$@"
fi
