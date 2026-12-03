package library

import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

is_supported :: proc(name: string) -> bool {
	return is_jpeg(name) || is_raw(name) || strings.equal_fold(filepath.ext(name), ".png") || is_gif(name) || is_webp(name) || is_imageio(name)
}

is_gif :: proc(name: string) -> bool {
	return strings.equal_fold(filepath.ext(name), ".gif")
}

is_webp :: proc(name: string) -> bool {
	return strings.equal_fold(filepath.ext(name), ".webp")
}

// HEIC and JPEG 2000 decode through ImageIO, so only macOS lists them for
// now (#38). pixe-remote, built for Linux, leaves them out of remote folders.
IMAGEIO_EXTENSIONS :: [?]string{".heic", ".heif", ".jp2"}

is_imageio :: proc(name: string) -> bool {
	when ODIN_OS != .Darwin do return false
	ext := filepath.ext(name)
	for e in IMAGEIO_EXTENSIONS do if strings.equal_fold(ext, e) do return true
	return false
}

is_jpeg :: proc(name: string) -> bool {
	ext := filepath.ext(name)
	return strings.equal_fold(ext, ".jpg") || strings.equal_fold(ext, ".jpeg") || strings.equal_fold(ext, ".jpe")
}

// TIFF-based RAW formats whose embedded JPEG previews decode/raw.odin finds.
RAW_EXTENSIONS :: [?]string{".dng", ".arw", ".cr2", ".nef", ".nrw"}

is_raw :: proc(name: string) -> bool {
	ext := filepath.ext(name)
	for r in RAW_EXTENSIONS do if strings.equal_fold(ext, r) do return true
	return false
}

// Image paths kept as a directory table plus file names, so each folder's
// path is stored once however many images it holds. Entry ids are insertion
// order and never change; `order` is the sorted view, filled in by list_sort.
List :: struct {
	dirs:    [dynamic]string,
	remote:  [dynamic]^Remote, // per dir: the root on another machine it came from, or nil
	entries: [dynamic]Entry,
	order:   []u32, // sorted position -> entry id
	pos:     []u32, // entry id -> sorted position
	emptied: map[u32]bool, // dirs whose every entry list_remove took out
	arena:   virtual.Arena, // the dir and name strings
}

Entry :: struct {
	dir:   u32,
	name:  string,
	// The other file of a RAW+JPEG pair with the same name in the same
	// folder: the RAW when `name` is the JPEG, or the JPEG when `name` is a
	// RAW opened on its own. "" when there is none.
	twin:  string,
	using stat: Stat, // of `name`
}

// What the disk cache checks to tell whether a file changed since it was read.
Stat :: struct {
	size:  i64, // bytes
	mtime: i64, // nanoseconds since 1970
}

list_init :: proc(l: ^List) {
	_ = virtual.arena_init_growing(&l.arena)
}

list_destroy :: proc(l: ^List) {
	delete(l.dirs)
	delete(l.remote)
	delete(l.entries)
	delete(l.order)
	delete(l.pos)
	delete(l.emptied)
	virtual.arena_destroy(&l.arena)
}

list_add_dir :: proc(l: ^List, dir: string, remote: ^Remote = nil) -> u32 {
	append(&l.dirs, strings.clone(dir, virtual.arena_allocator(&l.arena)))
	append(&l.remote, remote)
	return u32(len(l.dirs) - 1)
}

list_add :: proc(l: ^List, dir: u32, name: string, stat: Stat, twin := "") -> int {
	a := virtual.arena_allocator(&l.arena)
	append(&l.entries, Entry{dir, strings.clone(name, a), strings.clone(twin, a) if twin != "" else "", stat})
	return len(l.entries) - 1
}

// Whether an entry is on another machine.
is_remote :: proc(l: ^List, id: int) -> bool {
	return l.remote[l.entries[id].dir] != nil
}

// The root on another machine an entry came from, or nil.
remote_of :: proc(l: ^List, id: int) -> ^Remote {
	return l.remote[l.entries[id].dir]
}

list_set_twin :: proc(l: ^List, id: int, twin: string) {
	l.entries[id].twin = strings.clone(twin, virtual.arena_allocator(&l.arena))
}

// Whether an entry has RAW data: it is a RAW file, or a JPEG with a RAW twin.
has_raw :: proc(l: ^List, id: int) -> bool {
	e := l.entries[id]
	return e.twin != "" || is_raw(e.name)
}

list_len :: proc(l: ^List) -> int {
	return len(l.order)
}

// The position of an entry taken out with list_remove.
REMOVED :: max(u32)

// Takes the entry at sorted position p out of the view, for a file moved to
// the trash. Its id stays, so whatever is kept by id stays valid, but it has
// no position any more. Positions after p move down by one.
list_remove :: proc(l: ^List, p: int) {
	id := l.order[p]
	copy(l.order[p:], l.order[p + 1:])
	l.order = l.order[:len(l.order) - 1]
	for q in p ..< len(l.order) do l.pos[l.order[q]] = u32(q)
	l.pos[id] = REMOVED
	// The order is by folder, so the folder's other entries are next to it.
	d := l.entries[id].dir
	same :: proc(l: ^List, q: int, d: u32) -> bool {return q >= 0 && q < len(l.order) && l.entries[l.order[q]].dir == d}
	if !same(l, p - 1, d) && !same(l, p, d) do l.emptied[d] = true
}

// Full path of an entry, allocated with `allocator`.
path :: proc(l: ^List, id: int, allocator := context.allocator) -> string {
	e := l.entries[id]
	return join(l.dirs[e.dir], e.name, allocator)
}

join :: proc(dir, name: string, allocator := context.allocator) -> string {
	if dir == "" do return strings.clone(name, allocator)
	if strings.has_suffix(dir, filepath.SEPARATOR_STRING) do return strings.concatenate({dir, name}, allocator)
	return strings.concatenate({dir, filepath.SEPARATOR_STRING, name}, allocator)
}

// Bytes held by the list, for --stats.
list_memory :: proc(l: ^List) -> int {
	return int(l.arena.total_used) + cap(l.dirs) * size_of(string) + cap(l.entries) * size_of(Entry) +
		(len(l.order) + len(l.pos)) * size_of(u32)
}

// Sorts folders by path, compared one component at a time so a folder's
// subfolders stay together, then files by name within each folder.
list_sort :: proc(l: ^List) {
	dir_order := make([]u32, len(l.dirs))
	defer delete(dir_order)
	for &d, i in dir_order do d = u32(i)
	sort_dirs(l, dir_order)
	rank := make([]u32, len(l.dirs))
	defer delete(rank)
	for d, r in dir_order do rank[d] = u32(r)

	delete(l.order)
	delete(l.pos)
	l.order = make([]u32, len(l.entries))
	l.pos = make([]u32, len(l.entries))
	for &o, i in l.order do o = u32(i)
	Ctx :: struct {
		l:    ^List,
		rank: []u32,
	}
	ctx := Ctx{l, rank}
	slice.sort_by_cmp_with_data(l.order, proc(a, b: u32, data: rawptr) -> slice.Ordering {
		c := (^Ctx)(data)
		ea, eb := c.l.entries[a], c.l.entries[b]
		ra, rb := c.rank[ea.dir], c.rank[eb.dir]
		if ra != rb do return .Less if ra < rb else .Greater
		return slice.Ordering(strings.compare(ea.name, eb.name))
	}, &ctx)
	for id, p in l.order do l.pos[id] = u32(p)
}

@(private = "file")
sort_dirs :: proc(l: ^List, dir_order: []u32) {
	slice.sort_by_cmp_with_data(dir_order, proc(a, b: u32, data: rawptr) -> slice.Ordering {
		dirs := (^[dynamic]string)(data)
		return path_compare(dirs[a], dirs[b])
	}, &l.dirs)
}

// Byte order, except the separator sorts before every other character:
// "a/b" < "a-c", so "a" and "a/b" end up next to each other.
@(private = "file")
path_compare :: proc(a, b: string) -> slice.Ordering {
	for i in 0 ..< min(len(a), len(b)) {
		ca, cb := a[i], b[i]
		if ca == cb do continue
		if ca == filepath.SEPARATOR do return .Less
		if cb == filepath.SEPARATOR do return .Greater
		return .Less if ca < cb else .Greater
	}
	if len(a) == len(b) do return .Equal
	return .Less if len(a) < len(b) else .Greater
}
