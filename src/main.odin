package main

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "library"

USAGE :: `usage: pixe [options] <dir | image.jpg | images...>
       pixe --bench-thumbs [--size=512] [--threads=N] <dir...>

options:
  --strip-gap=PTS   gap between images while swiping (default 20)
  --stats           print decode and frame timing to stderr
`

Options :: struct {
	bench:     bool,
	stats:     bool,
	size:      int,
	threads:   int,
	strip_gap: f32,
	inputs:    [dynamic]string,
}

main :: proc() {
	context.logger = log.create_console_logger(.Info when !ODIN_DEBUG else .Debug)

	opts := Options{size = 512, strip_gap = 20}
	for arg in os.args[1:] {
		switch {
		case arg == "--bench-thumbs":
			opts.bench = true
		case arg == "--stats":
			opts.stats = true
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

	paths, start := library.collect(opts.inputs[:], recursive = opts.bench)
	if len(paths) == 0 {
		fmt.eprintln("no JPEG files found")
		os.exit(1)
	}

	if opts.bench {
		run_bench(paths[:], opts)
	} else if !run_viewer(paths[:], start, opts) {
		os.exit(1)
	}
}

bad_option :: proc(arg: string) -> ! {
	fmt.eprintfln("bad option %s\n", arg)
	fmt.eprint(USAGE)
	os.exit(2)
}
