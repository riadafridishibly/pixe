#!/usr/bin/env bash
# Runs a command in a Linux container, with the repo read-only at /w:
#
#   tools/linux/run.sh ./build.sh test
#   tools/linux/run.sh ./build.sh
#   tools/linux/run.sh xvfb-run -a build/pixe assets/icon
#
# build/ is a volume of its own (pixe-linux-build), so Linux and macOS objects
# don't mix. $PIXE_OUT, if set, is a folder to mount at /out, for screenshots.
set -euo pipefail
cd "$(dirname "$0")/../.."

mkdir -p build # the volume's mount point
docker build -q -t pixe-linux tools/linux >/dev/null
args=(--rm --init -v "$PWD:/w:ro" -v pixe-linux-build:/w/build)
[[ -n ${PIXE_OUT:-} ]] && args+=(-v "$PIXE_OUT:/out")
exec docker run "${args[@]}" pixe-linux "$@"
