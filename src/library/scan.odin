package library

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Walks the inputs on a few threads while the window is already up. Workers
// pull folders from a shared stack, read each one along with the size and
// modification time of its files (one bulk call per batch on macOS, a stat
// per image elsewhere), and add matching names to the list.
// When the walk is over, the coordinator thread sorts the list.

RECENT :: 8 // folders with images, newest last, shown on the progress screen

Scanner :: struct {
	list:        List, // read it only after scan_done
	start_id:    int, // entry for a single file argument, shown before the scan ends; -1 if none
	skip_name:   string, // that file's name, so the sibling scan doesn't add it twice
	// Arguments may overlap. A folder argument inside another is left out of
	// the outer walk, and an image argument the walk lists is left out.
	arg_dirs:    map[string]struct{}, // real paths of the folder arguments
	image_args:  [dynamic]Image_Arg, // added once the walk is over
	listed:      map[string]bool, // real path of each image argument -> the walk listed it

	mutex:       sync.Mutex,
	cond:        sync.Cond,
	queue:       [dynamic]Dir_Job,
	active:      int,
	dirs_read:   int,
	files:       int,
	errors:      int,
	current:     [dynamic]u8,
	recent:      [RECENT]Recent_Dir,
	nrecent:     int,

	threads:     int,
	coordinator: ^thread.Thread,
	started:     time.Tick,
	finished:    time.Tick,
	sort_ms:     f64,
	sorting:     bool, // atomic
	done:        bool, // atomic
	cancel:      bool, // atomic
}

@(private)
Dir_Job :: struct {
	path:       string, // owned
	real:       string, // owned; "" if unknown
	recursive:  bool,
	dir_id:     int, // already in the list, or -1 to add it on the first image
	skip_start: bool,
	found:      bool, // reached by the walk, not given as an argument
}

// An image found in a folder; the names are in the temp allocator.
@(private)
Found :: struct {
	name: string,
	twin: string, // see Entry
	stat: Stat,
}

@(private)
Image_Arg :: struct {
	path, real: string, // owned; real is "" if unknown
}

@(private)
Recent_Dir :: struct {
	dir:    u32,
	images: int,
}

Progress :: struct {
	dirs, files, images, errors: int,
	current:                     string,
	recent:                      [RECENT]struct {
		path:   string,
		images: int,
	},
	nrecent:                     int,
	sorting, done:               bool,
	seconds:                     f64,
	sort_ms:                     f64, // once done
}

// Starts walking `args`: folders (recursively unless told otherwise) and
// image files. A single image argument scans just its folder, and that image
// is available as `start_id` right away.
scan_start :: proc(s: ^Scanner, args: []string, recursive: bool, threads := 4) {
	list_init(&s.list)
	s.start_id = -1
	s.started = time.tick_now()
	s.threads = max(1, threads)

	if len(args) == 1 && !os.is_directory(args[0]) && is_supported(args[0]) {
		dir, name := filepath.split(args[0])
		id := list_add_dir(&s.list, clean_dir(dir))
		s.start_id = list_add(&s.list, id, name, stat_file(args[0]))
		s.skip_name = s.list.entries[s.start_id].name
		append(&s.queue, Dir_Job{strings.clone(s.list.dirs[id]), "", false, int(id), true, false})
	} else {
		real_dirs := make(map[string]string, allocator = context.temp_allocator) // image folder as given -> real
		for arg in args {
			if os.is_directory(arg) {
				real := real_path(arg)
				if real != "" {
					if real in s.arg_dirs {
						delete(real) // the same folder again
						continue
					}
					s.arg_dirs[strings.clone(real)] = {}
				}
				append(&s.queue, Dir_Job{strings.clone(clean_dir(arg)), real, recursive, -1, false, false})
			} else if is_supported(arg) {
				dir, name := filepath.split(arg)
				dir = clean_dir(dir)
				real_dir, ok := real_dirs[dir]
				if !ok {
					real_dir = real_path(dir, context.temp_allocator)
					real_dirs[dir] = real_dir
				}
				real := join(real_dir, name) if real_dir != "" else ""
				if real != "" {
					if real in s.listed {
						delete(real) // the same image again
						continue
					}
					s.listed[real] = false
				}
				append(&s.image_args, Image_Arg{strings.clone(arg), real})
			}
		}
	}
	s.coordinator = thread.create_and_start_with_poly_data(s, coordinate)
}

// Adds the image arguments the walk didn't list. They are grouped by folder
// so RAW+JPEG pairs among them fold together, as they do in a scanned folder.
@(private = "file")
add_image_args :: proc(s: ^Scanner) {
	Group :: struct {
		dir:   string, // as given by the first argument in it
		names: [dynamic]Found,
	}
	groups := make(map[string]Group, allocator = context.temp_allocator) // by real folder
	for a in s.image_args {
		if s.listed[a.real] do continue
		dir, name := filepath.split(a.path)
		dir = clean_dir(dir)
		real_dir, _ := filepath.split(a.real)
		key := clean_dir(real_dir) if a.real != "" else dir
		g, found := &groups[key]
		if !found {
			groups[key] = {dir, make([dynamic]Found, context.temp_allocator)}
			g = &groups[key]
		}
		append(&g.names, Found{name = name, stat = stat_file(a.path)})
	}
	for _, &g in groups do pair_twins(&g.names, "")

	// Only adding to the list needs the lock, which the progress screen takes.
	sync.guard(&s.mutex)
	for _, g in groups {
		id := list_add_dir(&s.list, g.dir)
		for n in g.names do list_add(&s.list, id, n.name, n.stat, n.twin)
	}
}

// Absolute, with links resolved where the platform does (not on Windows);
// "" if the path can't be resolved.
@(private = "file")
real_path :: proc(path: string, allocator := context.allocator) -> string {
	p, err := os.get_absolute_path(path, allocator)
	return clean_dir(p) if err == nil else ""
}

scan_done :: proc(s: ^Scanner) -> bool {
	return sync.atomic_load(&s.done)
}

// Blocks until the scan is over.
scan_wait :: proc(s: ^Scanner) {
	if s.coordinator != nil do thread.join(s.coordinator)
}

scan_destroy :: proc(s: ^Scanner) {
	sync.atomic_store(&s.cancel, true)
	if s.coordinator != nil {
		sync.mutex_lock(&s.mutex)
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
		thread.join(s.coordinator)
		thread.destroy(s.coordinator)
	}
	for j in s.queue {
		delete(j.path)
		delete(j.real)
	}
	delete(s.queue)
	for d in s.arg_dirs do delete(d)
	delete(s.arg_dirs)
	for a in s.image_args {
		delete(a.path)
		delete(a.real) // also the key in listed
	}
	delete(s.image_args)
	delete(s.listed)
	delete(s.current)
	list_destroy(&s.list)
}

// A snapshot for the progress screen; strings go in `allocator`.
scan_progress :: proc(s: ^Scanner, allocator := context.temp_allocator) -> (p: Progress) {
	sync.guard(&s.mutex)
	p.dirs, p.files, p.errors = s.dirs_read, s.files, s.errors
	p.images = len(s.list.entries)
	p.current = strings.clone(string(s.current[:]), allocator)
	p.nrecent = min(s.nrecent, RECENT)
	for i in 0 ..< p.nrecent {
		r := s.recent[(s.nrecent - p.nrecent + i) % RECENT]
		p.recent[i] = {strings.clone(s.list.dirs[r.dir], allocator), r.images}
	}
	p.sorting = sync.atomic_load(&s.sorting)
	p.done = sync.atomic_load(&s.done)
	if p.done do p.sort_ms = s.sort_ms
	end := s.finished if p.done else time.tick_now()
	p.seconds = time.duration_seconds(time.tick_diff(s.started, end))
	return
}

@(private = "file")
stat_file :: proc(path: string) -> Stat {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return {}
	return {fi.size, time.to_unix_nanoseconds(fi.modification_time)}
}

// Folds each RAW file into the JPEG of the same name (ignoring case and
// extension), which keeps it as its twin, so a photo shot as RAW+JPEG shows
// once. `start` names a file of this folder that is already in the list and
// so isn't in `names` (opened on its own); its twin is taken out of `names`
// and returned. A second RAW for the same JPEG stays an image of its own.
@(private)
pair_twins :: proc(names: ^[dynamic]Found, start: string) -> (start_twin: string) {
	stem :: proc(name: string) -> string {
		return strings.to_lower(strings.trim_suffix(name, filepath.ext(name)), context.temp_allocator)
	}
	START :: -1
	jpegs := make(map[string]int, context.temp_allocator) // stem -> index in names, or START
	for n, i in names^ do if is_jpeg(n.name) do jpegs[stem(n.name)] = i
	if start != "" && is_jpeg(start) do jpegs[stem(start)] = START
	start_raw := stem(start) if start != "" && is_raw(start) else ""
	// That JPEG goes to the start file, so no other RAW can fold into it.
	if start_raw != "" do delete_key(&jpegs, start_raw)

	// Twins are set by index first, then the folded RAWs are dropped.
	drop := make([]bool, len(names), context.temp_allocator)
	for n, i in names^ {
		s := stem(n.name)
		if start_twin == "" && start_raw != "" && s == start_raw && is_jpeg(n.name) {
			start_twin, drop[i] = n.name, true
		} else if j, ok := jpegs[s]; ok && is_raw(n.name) {
			if j == START && start_twin == "" {
				start_twin, drop[i] = n.name, true
			} else if j >= 0 && names[j].twin == "" {
				names[j].twin, drop[i] = n.name, true
			}
		}
	}
	keep := 0
	for n, i in names^ {
		if drop[i] do continue
		names[keep] = n
		keep += 1
	}
	resize(names, keep)
	return
}

// Cache folders (pixe's own thumbnails among them) carry this file, from
// https://bford.info/cachedir/. The walk leaves out a folder that has one,
// with everything under it, unless the folder was given as an argument.
CACHE_TAG :: "CACHEDIR.TAG"
CACHE_TAG_SIGNATURE :: "Signature: 8a477f597d28d172789f06886806bc55"

// Whether a regular file `name` in the job's folder marks it as a cache that
// the walk should leave out.
@(private)
is_cache_tag :: proc(job: Dir_Job, name: string) -> bool {
	if !job.found || name != CACHE_TAG do return false
	f, err := os.open(join(job.path, name, context.temp_allocator))
	if err != nil do return false
	defer os.close(f)
	buf: [len(CACHE_TAG_SIGNATURE)]u8
	n, _ := os.read(f, buf[:])
	return string(buf[:n]) == CACHE_TAG_SIGNATURE
}

// Drops what read_dir collected for a folder that turned out to be a cache.
@(private)
drop_folder :: proc(names: ^[dynamic]Found, subdirs: ^[dynamic]string) {
	clear(names)
	for sd in subdirs do delete(sd)
	clear(subdirs)
}

// "" -> ".", and no trailing separator except for a root ("/", `C:\`).
clean_dir :: proc(dir: string) -> string {
	d := dir
	for len(d) > 1 && d[len(d) - 1] == filepath.SEPARATOR && !is_volume_root(d) do d = d[:len(d) - 1]
	return d if d != "" else "."
}

// `C:\`; without the separator, `C:` means the current folder on drive C.
@(private = "file")
is_volume_root :: proc(d: string) -> bool {
	return ODIN_OS == .Windows && len(d) == 3 && d[1] == ':'
}

@(private = "file")
coordinate :: proc(s: ^Scanner) {
	workers := make([]^thread.Thread, s.threads)
	defer delete(workers)
	for &w in workers do w = thread.create_and_start_with_poly_data(s, work)
	for w in workers {
		thread.join(w)
		thread.destroy(w)
	}
	if !sync.atomic_load(&s.cancel) {
		add_image_args(s)
		free_all(context.temp_allocator)
		sync.atomic_store(&s.sorting, true)
		t0 := time.tick_now()
		list_sort(&s.list)
		s.sort_ms = time.duration_milliseconds(time.tick_since(t0))
	}
	s.finished = time.tick_now()
	sync.atomic_store(&s.done, true)
}

@(private = "file")
work :: proc(s: ^Scanner) {
	names: [dynamic]Found
	subdirs: [dynamic]string
	defer delete(names)
	defer delete(subdirs)
	for {
		sync.mutex_lock(&s.mutex)
		for len(s.queue) == 0 && s.active > 0 && !sync.atomic_load(&s.cancel) {
			sync.cond_wait(&s.cond, &s.mutex)
		}
		if len(s.queue) == 0 || sync.atomic_load(&s.cancel) {
			sync.cond_broadcast(&s.cond) // let the others see the walk is over
			sync.mutex_unlock(&s.mutex)
			return
		}
		job := pop(&s.queue)
		s.active += 1
		resize(&s.current, len(job.path))
		copy(s.current[:], job.path)
		sync.mutex_unlock(&s.mutex)

		clear(&names)
		clear(&subdirs)
		files, ok := read_dir(s, job, &names, &subdirs)
		start_twin := pair_twins(&names, s.skip_name if job.skip_start else "")

		sync.mutex_lock(&s.mutex)
		s.dirs_read += 1
		s.files += files
		if !ok do s.errors += 1
		for sd in subdirs {
			real := join(job.real, filepath.base(sd)) if job.real != "" else ""
			if real in s.arg_dirs {
				// Walked as an argument of its own.
				delete(sd)
				delete(real)
				continue
			}
			append(&s.queue, Dir_Job{sd, real, true, -1, false, true})
		}
		if job.real != "" && len(s.listed) > 0 {
			for n in names do for name in ([]string{n.name, n.twin}) {
				if listed, found := &s.listed[join(job.real, name, context.temp_allocator)]; found do listed^ = true
			}
		}
		if len(names) > 0 {
			dir := u32(job.dir_id) if job.dir_id >= 0 else list_add_dir(&s.list, job.path)
			for n in names do list_add(&s.list, dir, n.name, n.stat, n.twin)
			s.recent[s.nrecent % RECENT] = {dir, len(names)}
			s.nrecent += 1
		}
		// The main thread may show the start file while the scan runs, but
		// reads its twin only once the scan is over.
		if start_twin != "" do list_set_twin(&s.list, s.start_id, start_twin)
		s.active -= 1
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)

		delete(job.path)
		delete(job.real)
		free_all(context.temp_allocator)
	}
}
