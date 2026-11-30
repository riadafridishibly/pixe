package library

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Walks the inputs on a few threads while the window is already up. Workers
// pull folders from a shared stack, read each one without stat-ing files
// (the entry type comes from readdir), and add matching names to the list.
// When the walk is over, the coordinator thread sorts the list.

RECENT :: 8 // folders with images, newest last, shown on the progress screen

Scanner :: struct {
	list:        List, // read it only after scan_done
	start_id:    int, // entry for a single file argument, shown before the scan ends; -1 if none
	skip_name:   string, // that file's name, so the sibling scan doesn't add it twice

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
		s.start_id = list_add(&s.list, id, name)
		s.skip_name = s.list.entries[s.start_id].name
		append(&s.queue, Dir_Job{strings.clone(s.list.dirs[id]), false, int(id), true})
	} else {
		file_dirs := make(map[string]u32, allocator = context.temp_allocator)
		for arg in args {
			if os.is_directory(arg) {
				append(&s.queue, Dir_Job{strings.clone(clean_dir(arg)), recursive, -1, false})
			} else if is_supported(arg) {
				dir, name := filepath.split(arg)
				dir = clean_dir(dir)
				id, found := file_dirs[dir]
				if !found {
					id = list_add_dir(&s.list, dir)
					file_dirs[dir] = id
				}
				list_add(&s.list, id, name)
			}
		}
	}
	s.coordinator = thread.create_and_start_with_poly_data(s, coordinate)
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
	for j in s.queue do delete(j.path)
	delete(s.queue)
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

// "" -> ".", and no trailing separator except for a root ("/", `C:\`).
@(private = "file")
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
	names, subdirs: [dynamic]string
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

		sync.mutex_lock(&s.mutex)
		s.dirs_read += 1
		s.files += files
		if !ok do s.errors += 1
		for sd in subdirs do append(&s.queue, Dir_Job{sd, true, -1, false})
		if len(names) > 0 {
			dir := u32(job.dir_id) if job.dir_id >= 0 else list_add_dir(&s.list, job.path)
			for n in names do list_add(&s.list, dir, n)
			s.recent[s.nrecent % RECENT] = {dir, len(names)}
			s.nrecent += 1
		}
		s.active -= 1
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)

		delete(job.path)
		free_all(context.temp_allocator)
	}
}
