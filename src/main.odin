package main

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"

USAGE :: `usage: pixe [options] <dir | image.jpg | images...>
       pixe --bench-thumbs [--size=512] [--threads=N] <dir...>

Folders are scanned recursively; hidden files and folders are skipped.

options:
  --no-recursive    only read the top level of each folder
  --strip-gap=PTS   gap between images while swiping (default 20)
  --thumb-size=PTS  thumbnail row height (default 200)
  --folders         group thumbnails by folder, with a header for each
  --full-path       start folder paths at the root, not at the opened folder
  --stats           print scan, decode and frame timing to stderr
`

Options :: struct {
	bench:        bool,
	stats:        bool,
	no_recursive: bool,
	size:         int,
	threads:      int,
	strip_gap:    f32,
	thumb_size:   f32,
	folders:      bool,
	full_path:    bool,
	inputs:       [dynamic]string,
}

main :: proc() {
	context.logger = log.create_console_logger(.Info when !ODIN_DEBUG else .Debug)

	opts := Options{size = 512, strip_gap = 20, thumb_size = 200}
	for arg in os.args[1:] {
		switch {
		case arg == "--bench-thumbs":
			opts.bench = true
		case arg == "--stats":
			opts.stats = true
		case arg == "--no-recursive":
			opts.no_recursive = true
		case arg == "--folders":
			opts.folders = true
		case arg == "--full-path":
			opts.full_path = true
		case strings.has_prefix(arg, "--thumb-size="):
			ok: bool
			if opts.thumb_size, ok = strconv.parse_f32(arg[len("--thumb-size="):]); !ok || opts.thumb_size <= 0 do bad_option(arg)
		case strings.has_prefix(arg, "--size="):
			ok: bool
			if opts.size, ok = strconv.parse_int(arg[len("--size="):]); !ok || opts.size < 0 do bad_option(arg)
		case strings.has_prefix(arg, "--threads="):
			ok: bool
			if opts.threads, ok = strconv.parse_int(arg[len("--threads="):]); !ok || opts.threads < 0 do bad_option(arg)
		case strings.has_prefix(arg, "--strip-gap="):
			ok: bool
			if opts.strip_gap, ok = strconv.parse_f32(arg[len("--strip-gap="):]); !ok || opts.strip_gap < 0 do bad_option(arg)
		case arg == "-h" || arg == "--help":
			fmt.print(USAGE)
			return
		case strings.has_prefix(arg, "--"):
			bad_option(arg)
		case:
			append(&opts.inputs, arg)
		}
	}
	if len(opts.inputs) == 0 {
		fmt.eprint(USAGE)
		os.exit(2)
	}

	for arg in opts.inputs {
		if !os.exists(arg) {
			fmt.eprintfln("%s: no such file or folder", arg)
			os.exit(1)
		}
	}

	ok := run_bench(opts) if opts.bench else run_viewer(opts)
	if !ok do os.exit(1)
}

bad_option :: proc(arg: string) -> ! {
	fmt.eprintfln("bad option %s\n", arg)
	fmt.eprint(USAGE)
	os.exit(2)
}
