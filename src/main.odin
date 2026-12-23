package main

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "cache"
import "library"
import "remote"

USAGE :: `usage: pixe [options] <dir | image.jpg | images... | [user@]host:dir>
       pixe --bench-thumbs [--size=512] [--threads=N] <dir...>

Folders are scanned recursively; hidden files and folders are skipped unless
--hidden is given. "._" files from macOS are always skipped. So are folders
of dependencies and app resources (node_modules, Go's pkg/mod, .app bundles
and others) unless --no-skip is given; a folder named on the command line is
always scanned.
host:dir lists a folder on another machine over ssh (Linux hosts). Images are
shown at screen size: zooming in doesn't go past that yet.

options:
  --no-recursive    only read the top level of each folder
  --hidden          also scan files and folders whose names start with "."
  --no-skip         also scan node_modules, .app bundles and the like
  --min-size=SIZE   leave out images smaller than SIZE bytes (20k, 1m), such
                    as icons; images named on the command line still open
  --ext=LIST        only list these file types, by extension (jpg,png); raw is
                    every RAW format
  --no-ext=LIST     leave out these file types; with --ext, taken out of that
  -j N              threads that scan folders (default: one per core, up to 16)
  --strip-gap=PTS   gap between images while swiping (default 20)
  --thumb-size=PTS  thumbnail row height (default 200)
  --folders         group thumbnails by folder, with a header for each
  --months          group thumbnails by month, with a header for each, while
                    sorted by date (M)
  --folder-view     browse one folder at a time, its subfolders as tiles (B)
  --sort=KEY        name, taken or modified (S); dates sort newest first, and
                    within each folder with --folders or --folder-view
  --full-path       start folder paths at the root, not at the opened folder
  --stats           print scan, decode and frame timing to stderr

disk cache (image sizes and thumbnails, kept between launches):
  --no-cache            don't read or write it
  --cache-dir=PATH      where it lives (default: the user cache folder, then pixe)
  --cache-thumb-px=N    short side of stored thumbnails, in pixels (default 400)
  --cache-quality=N     JPEG quality of stored thumbnails, 50-95 (default 85)
  --cache-limit=GB      drop the folders unused longest beyond this (default 5)
  --clean-cache         delete the cache and exit
`

Options :: struct {
	bench:        bool,
	stats:        bool,
	no_recursive: bool,
	hidden:       bool,
	no_skip:      bool,
	min_size:     i64,
	skip_kinds:   library.Kinds, // from --ext and --no-ext
	size:         int,
	threads:      int,
	scan_threads: int,
	strip_gap:    f32,
	thumb_size:   f32,
	folders:      bool,
	months:       bool,
	folder_view:  bool,
	sort:         library.Sort_Key,
	full_path:    bool,
	inputs:       [dynamic]string, // local
	remotes:      [dynamic]^library.Remote, // host:path inputs
	cache:        bool,
	cache_dir:    string,
	cache_px:     int,
	cache_q:      int,
	cache_gb:     f64,
	clean_cache:  bool,
}

main :: proc() {
	context.logger = log.create_console_logger(.Info when !ODIN_DEBUG else .Debug)

	opts := Options{size = 512, strip_gap = 20, thumb_size = 200, cache = true, cache_px = 400, cache_q = 85, cache_gb = 5}
	ext, no_ext: library.Kinds
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch {
		case strings.has_prefix(arg, "-j"):
			n := arg[2:]
			if n == "" && i + 1 < len(args) {
				i += 1
				n = args[i]
			}
			ok: bool
			if opts.scan_threads, ok = strconv.parse_int(n); !ok || opts.scan_threads < 1 do bad_option(fmt.tprintf("-j %s", n))
		case arg == "--bench-thumbs":
			opts.bench = true
		case arg == "--stats":
			opts.stats = true
		case arg == "--no-recursive":
			opts.no_recursive = true
		case arg == "--hidden":
			opts.hidden = true
		case arg == "--no-skip":
			opts.no_skip = true
		case arg == "--folders":
			opts.folders = true
		case arg == "--months":
			opts.months = true
		case arg == "--folder-view":
			opts.folder_view = true
		case strings.has_prefix(arg, "--sort="):
			switch arg[len("--sort="):] {
			case "name": opts.sort = .Name
			case "taken": opts.sort = .Taken
			case "modified": opts.sort = .Modified
			case: bad_option(arg)
			}
		case arg == "--full-path":
			opts.full_path = true
		case arg == "--no-cache":
			opts.cache = false
		case arg == "--clean-cache":
			opts.clean_cache = true
		case strings.has_prefix(arg, "--min-size="):
			ok: bool
			if opts.min_size, ok = library.parse_size(arg[len("--min-size="):]); !ok do bad_option(arg)
		case strings.has_prefix(arg, "--ext="):
			kinds, ok := library.parse_kinds(arg[len("--ext="):])
			if !ok do bad_option(arg)
			ext += kinds
		case strings.has_prefix(arg, "--no-ext="):
			kinds, ok := library.parse_kinds(arg[len("--no-ext="):])
			if !ok do bad_option(arg)
			no_ext += kinds
		case strings.has_prefix(arg, "--cache-dir="):
			opts.cache_dir = arg[len("--cache-dir="):]
			if opts.cache_dir == "" do bad_option(arg)
		case strings.has_prefix(arg, "--cache-thumb-px="):
			ok: bool
			if opts.cache_px, ok = strconv.parse_int(arg[len("--cache-thumb-px="):]); !ok || opts.cache_px < 64 || opts.cache_px > 2048 do bad_option(arg)
		case strings.has_prefix(arg, "--cache-quality="):
			ok: bool
			if opts.cache_q, ok = strconv.parse_int(arg[len("--cache-quality="):]); !ok || opts.cache_q < 50 || opts.cache_q > 95 do bad_option(arg)
		case strings.has_prefix(arg, "--cache-limit="):
			ok: bool
			if opts.cache_gb, ok = strconv.parse_f64(arg[len("--cache-limit="):]); !ok || opts.cache_gb <= 0 do bad_option(arg)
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
	opts.skip_kinds = no_ext
	if ext != {} do opts.skip_kinds += ~ext
	if opts.cache_dir == "" {
		ok: bool
		if opts.cache_dir, ok = cache.default_dir(); !ok {
			if opts.clean_cache {
				fmt.eprintln("can't find the user cache folder; pass --cache-dir")
				os.exit(1)
			}
			opts.cache = false
		}
	}
	if opts.clean_cache {
		if !cache.clean(opts.cache_dir) {
			fmt.eprintfln("couldn't delete everything in %s", opts.cache_dir)
			os.exit(1)
		}
		fmt.printfln("deleted the cache in %s", opts.cache_dir)
		return
	}
	if len(opts.inputs) == 0 {
		fmt.eprint(USAGE)
		os.exit(2)
	}

	local := make([dynamic]string)
	for arg in opts.inputs {
		if host, path, is_remote := remote.parse(arg); is_remote && !opts.bench {
			if !remote.available() {
				fmt.eprintfln("%s: this build can't open remote folders; install zig and build again", arg)
				os.exit(1)
			}
			append(&opts.remotes, remote.make_conn(host, path, opts.cache_dir))
		} else if !os.exists(arg) {
			fmt.eprintfln("%s: no such file or folder", arg)
			os.exit(1)
		} else {
			append(&local, arg)
		}
	}
	delete(opts.inputs)
	opts.inputs = local

	ok := run_bench(opts) if opts.bench else run_viewer(opts)
	for r in opts.remotes do remote.destroy_conn((^remote.Conn)(r))
	if !ok do os.exit(1)
}

bad_option :: proc(arg: string) -> ! {
	fmt.eprintfln("bad option %s\n", arg)
	fmt.eprint(USAGE)
	os.exit(2)
}
