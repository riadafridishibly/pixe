package library

import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Walks the inputs on one thread per core, up to MAX_SCAN_THREADS by
// default, while the window is already up.
// Workers pull folders from a shared stack, read each one with readdir (a
// stat per image for its size and modification time), and add matching
// names to the list.
// When the walk is over, the coordinator thread sorts the list.

// Default cap. Every worker takes the one lock twice per folder, and on an
// 8-core Mac 32 threads were no faster than 16.
MAX_SCAN_THREADS :: 16

RECENT :: 8 // folders with images, newest last, shown on the progress screen

Scanner :: struct {
	list:        List, // read it only after scan_done
	start_id:    int, // entry for a single file argument, shown before the scan ends; -1 if none
	skip_name:   string, // that file's name, so the sibling scan doesn't add it twice
	// Arguments may overlap. A folder argument inside another is left out of
	// the outer walk, and an image argument the walk lists is left out.
	args:        Arg_Node, // the root folder
	args_arena:  virtual.Arena, // the nodes, their maps and keys, and image_args paths
	image_args:  [dynamic]Image_Arg, // added once the walk is over
	remotes:     []^Remote, // the caller's; each is read on a thread of its own
	// pixe-remote's: when set, gets each folder with images instead of the
	// list. Called from the workers without the mutex held.
	on_folder:   proc(dir: string, names: []Found),
	hidden:      bool, // also walk names starting with "."; set before scan_start
	no_skip:     bool, // also walk the folders skip_dir leaves out; set before scan_start
	min_size:    i64, // bytes; the walk leaves out smaller images (a pair by its JPEG); set before scan_start
	skip_kinds:  Kinds, // the walk leaves these out, before pairing; set before scan_start
	recursive:   bool, // scan_start's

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
	recursive:  bool,
	dir_id:     int, // already in the list, or -1 to add it on the first image
	skip_start: bool,
	found:      bool, // reached by the walk, not given as an argument
	node:       ^Arg_Node, // this folder's, or nil if no argument is in it
}

// The arguments as a tree of real paths, one node per folder, so the walk
// can tell which of a folder's subfolders and images were given too. It is
// built before the walk and only read during it; a job whose folder has no
// argument in it carries nil and does no work for it.
@(private)
Arg_Node :: struct {
	children: map[string]^Arg_Node, // by name
	images:   map[string]int, // image arguments by name -> index in image_args
	arg:      bool, // a folder argument
}

// An image found in a folder; the names are in the temp allocator.
Found :: struct {
	name: string,
	twin: string, // see Entry
	stat: Stat,
}

@(private)
Image_Arg :: struct {
	path:   string,
	dir:    ^Arg_Node, // its folder's; one outside the tree if the folder can't be resolved
	listed: bool, // atomic; the walk listed it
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
	remote_errors:               [dynamic]string, // "host: why"
}

// Whether the walk leaves out a folder entry. "." and "..", and the "._" files
// macOS leaves on other filesystems, are always left out.
@(private)
skip_entry :: proc(s: ^Scanner, name: string) -> bool {
	if len(name) == 0 do return true
	if name[0] != '.' do return false
	return !s.hidden || name == "." || name == ".." || strings.has_prefix(name, "._")
}

// Folders that hold dependencies, build output or app resources rather than
// photos. The walk doesn't go into them unless --no-skip is given; a folder
// given as an argument is still walked. Names that are sometimes photo
// folders too (build, vendor, target) are not here.
SKIP_DIRS :: [?]string{"node_modules", "bower_components", "__pycache__", "site-packages", "Pods", "DerivedData"}
// App bundles and asset catalogs, where most icons on a Mac are.
SKIP_DIR_EXTS :: [?]string{".app", ".framework", ".bundle", ".xcassets"}

// Whether the walk lists a file of this name. Images given as arguments
// don't go through here.
@(private)
wanted :: proc(s: ^Scanner, name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind not_in s.skip_kinds
}

// Whether the walk leaves out subfolder `name` of folder `dir`.
@(private)
skip_dir :: proc(s: ^Scanner, dir, name: string) -> bool {
	if s.no_skip do return false
	for d in SKIP_DIRS do if name == d do return true
	ext := filepath.ext(name)
	if ext != "" do for e in SKIP_DIR_EXTS do if strings.equal_fold(ext, e) do return true
	// Go's module cache, $GOPATH/pkg/mod.
	return name == "mod" && filepath.base(dir) == "pkg"
}

// Starts walking `args`: folders (recursively unless told otherwise) and
// image files. A single image argument scans just its folder, and that image
// is available as `start_id` right away. `threads` 0 means one per core, up
// to MAX_SCAN_THREADS. `remotes` are folders on other machines; they must
// outlive the scanner.
scan_start :: proc(s: ^Scanner, args: []string, recursive: bool, threads := 0, remotes: []^Remote = nil) {
	list_init(&s.list)
	s.remotes = remotes
	s.recursive = recursive
	s.start_id = -1
	s.started = time.tick_now()
	s.threads = threads if threads > 0 else clamp(os.get_processor_core_count(), 1, MAX_SCAN_THREADS)

	if len(args) == 1 && !os.is_directory(args[0]) && is_supported(args[0]) {
		dir, name := filepath.split(args[0])
		id := list_add_dir(&s.list, clean_dir(dir))
		s.start_id = list_add(&s.list, id, name, stat_file(args[0]))
		s.skip_name = s.list.entries[s.start_id].name
		append(&s.queue, Dir_Job{strings.clone(s.list.dirs[id]), false, int(id), true, false, nil})
	} else {
		_ = virtual.arena_init_growing(&s.args_arena)
		arena := virtual.arena_allocator(&s.args_arena)
		image_dirs := make(map[string]^Arg_Node, allocator = context.temp_allocator) // image folder as given
		for arg in args {
			if os.is_directory(arg) {
				node := arg_node(s, real_path(arg, context.temp_allocator))
				if node != nil {
					if node.arg do continue // the same folder again
					node.arg = true
				}
				append(&s.queue, Dir_Job{strings.clone(clean_dir(arg)), recursive, -1, false, false, node})
			} else if is_supported(arg) {
				dir, name := filepath.split(arg)
				dir = clean_dir(dir)
				node, ok := image_dirs[dir]
				if !ok {
					node = arg_node(s, real_path(dir, context.temp_allocator))
					if node == nil do node = new(Arg_Node, arena) // the walk won't reach it
					if node.images == nil do node.images = make(map[string]int, arena)
					image_dirs[dir] = node
				}
				if name in node.images do continue // the same image again
				path := strings.clone(arg, arena)
				node.images[filepath.base(path)] = len(s.image_args)
				append(&s.image_args, Image_Arg{path = path, dir = node})
			}
		}
	}
	s.coordinator = thread.create_and_start_with_poly_data(s, coordinate)
}

// The node for a real path, added with the ones above it if need be; nil for "".
@(private = "file")
arg_node :: proc(s: ^Scanner, real: string) -> ^Arg_Node {
	if real == "" do return nil
	arena := virtual.arena_allocator(&s.args_arena)
	node := &s.args
	rest := real
	for part in strings.split_iterator(&rest, filepath.SEPARATOR_STRING) {
		if part == "" do continue
		child := node.children[part]
		if child == nil {
			if node.children == nil do node.children = make(map[string]^Arg_Node, arena)
			child = new(Arg_Node, arena)
			node.children[strings.clone(part, arena)] = child
		}
		node = child
	}
	return node
}

// Adds the image arguments the walk didn't list. They are grouped by folder
// so RAW+JPEG pairs among them fold together, as they do in a scanned folder.
@(private = "file")
add_image_args :: proc(s: ^Scanner) {
	Group :: struct {
		dir:   string, // as given by the first argument in it
		names: [dynamic]Found,
	}
	groups := make(map[^Arg_Node]Group, allocator = context.temp_allocator) // by real folder
	for a in s.image_args {
		if a.listed do continue // the workers are done
		dir, name := filepath.split(a.path)
		g, found := &groups[a.dir]
		if !found {
			groups[a.dir] = {clean_dir(dir), make([dynamic]Found, context.temp_allocator)}
			g = &groups[a.dir]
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
	for r in s.remotes do r.cancel(r)
	if s.coordinator != nil {
		sync.mutex_lock(&s.mutex)
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
		thread.join(s.coordinator)
		thread.destroy(s.coordinator)
	}
	for j in s.queue do delete(j.path)
	delete(s.queue)
	virtual.arena_destroy(&s.args_arena)
	delete(s.image_args)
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
	for r in s.remotes {
		if r.err == "" do continue
		if p.remote_errors == nil do p.remote_errors = make([dynamic]string, allocator)
		append(&p.remote_errors, strings.concatenate({r.host, ": ", r.err}, allocator))
	}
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
	workers := make([]^thread.Thread, s.threads + len(s.remotes))
	defer delete(workers)
	for &w in workers[:s.threads] do w = thread.create_and_start_with_poly_data(s, work)
	for r, i in s.remotes do workers[s.threads + i] = thread.create_and_start_with_poly_data2(s, r, read_remote)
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
	jobs: [dynamic]Dir_Job
	defer delete(names)
	defer delete(subdirs)
	defer delete(jobs)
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
		clear(&jobs)
		files, ok := read_dir(s, job, &names, &subdirs)
		start_twin := pair_twins(&names, s.skip_name if job.skip_start else "")
		// After pairing, so a RAW+JPEG pair goes or stays as one, by the
		// JPEG's size.
		if s.min_size > 0 {
			keep := 0
			for n in names do if n.stat.size >= s.min_size {
				names[keep] = n
				keep += 1
			}
			resize(&names, keep)
		}
		for sd in subdirs {
			child: ^Arg_Node
			if job.node != nil && len(job.node.children) > 0 {
				child = job.node.children[filepath.base(sd)]
				if child != nil && child.arg {
					delete(sd) // walked as an argument of its own
					continue
				}
			}
			append(&jobs, Dir_Job{sd, true, -1, false, true, child})
		}
		if job.node != nil && len(job.node.images) > 0 {
			for n in names {
				mark_listed(s, job.node, n.name)
				if n.twin != "" do mark_listed(s, job.node, n.twin)
			}
		}
		if s.on_folder != nil && len(names) > 0 {
			s.on_folder(job.path, names[:])
			clear(&names)
		}

		sync.mutex_lock(&s.mutex)
		s.dirs_read += 1
		s.files += files
		if !ok do s.errors += 1
		append(&s.queue, ..jobs[:])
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
		free_all(context.temp_allocator)
	}
}

@(private = "file")
mark_listed :: proc(s: ^Scanner, dir: ^Arg_Node, name: string) {
	if i, ok := dir.images[name]; ok do sync.atomic_store(&s.image_args[i].listed, true)
}
