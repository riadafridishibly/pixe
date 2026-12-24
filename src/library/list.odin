package library

import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// What a file is, going by its extension alone: the walk never opens files.
Kind :: enum u8 {
	Jpeg,
	Png,
	Gif,
	Webp,
	Heic,
	Jp2,
	Dng,
	Arw,
	Cr2,
	Nef,
	Nrw,
}
Kinds :: bit_set[Kind;u32]

// TIFF-based RAW formats whose embedded JPEG previews decode/raw.odin finds.
RAW_KINDS :: Kinds{.Dng, .Arw, .Cr2, .Nef, .Nrw}
// These decode through ImageIO, so only macOS lists them for now (#38).
// pixe-remote, built for Linux, leaves them out of remote folders.
IMAGEIO_KINDS :: Kinds{.Heic, .Jp2}

@(private = "file", rodata)
EXTENSIONS := [?]struct {
	ext:  string,
	kind: Kind,
} {
	{".jpg", .Jpeg},
	{".jpeg", .Jpeg},
	{".jpe", .Jpeg},
	{".png", .Png},
	{".gif", .Gif},
	{".webp", .Webp},
	{".heic", .Heic},
	{".heif", .Heic},
	{".jp2", .Jp2},
	{".dng", .Dng},
	{".arw", .Arw},
	{".cr2", .Cr2},
	{".nef", .Nef},
	{".nrw", .Nrw},
}

// False for files that aren't images this build can show.
kind_of :: proc(name: string) -> (kind: Kind, ok: bool) {
	ext := filepath.ext(name)
	for e in EXTENSIONS do if strings.equal_fold(ext, e.ext) {
		when ODIN_OS != .Darwin do if e.kind in IMAGEIO_KINDS do return
		return e.kind, true
	}
	return
}

is_supported :: proc(name: string) -> bool {
	_, ok := kind_of(name)
	return ok
}

is_gif :: proc(name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind == .Gif
}

is_webp :: proc(name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind == .Webp
}

is_imageio :: proc(name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind in IMAGEIO_KINDS
}

is_heic :: proc(name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind == .Heic
}

is_jpeg :: proc(name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind == .Jpeg
}

is_raw :: proc(name: string) -> bool {
	kind, ok := kind_of(name)
	return ok && kind in RAW_KINDS
}

// The kinds in a comma-separated list of extensions, such as "jpg,.CR2".
// "raw" is every RAW format, and any extension of a kind stands for all of
// them (jpg, jpeg). False if one isn't known. Kinds only macOS can show are
// known everywhere, so pixe can name them to pixe-remote.
parse_kinds :: proc(text: string) -> (kinds: Kinds, ok: bool) {
	rest := text
	for part in strings.split_iterator(&rest, ",") {
		name := strings.trim_prefix(part, ".")
		found: Kinds
		if strings.equal_fold(name, "raw") do found = RAW_KINDS
		for e in EXTENSIONS do if strings.equal_fold(name, e.ext[1:]) do found = {e.kind}
		if found == {} do return {}, false
		kinds += found
	}
	return kinds, kinds != {}
}

// A list parse_kinds reads back.
format_kinds :: proc(kinds: Kinds, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	left := kinds
	for e in EXTENSIONS do if e.kind in left {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, e.ext[1:])
		left -= {e.kind}
	}
	return strings.to_string(b)
}

// Image paths kept as a directory table plus file names, so each folder's
// path is stored once however many images it holds. Entry ids are insertion
// order and never change; `order` is the sorted view, filled in by list_sort
// and put in another order by list_arrange.
List :: struct {
	dirs:     [dynamic]string,
	remote:   [dynamic]^Remote, // per dir: the root on another machine it came from, or nil
	counts:   [dynamic]u32, // per dir: entries in it that aren't removed
	entries:  [dynamic]Entry,
	order:    []u32, // sorted position -> entry id
	pos:      []u32, // entry id -> sorted position
	sort:     Sort, // what `order` is sorted by
	rank:     []u32, // entry id -> place in the path order
	dir_rank: []u32, // dir -> place in the path order
	arena:    virtual.Arena, // the dir and name strings
}

Sort_Key :: enum u8 {
	Name, // by path: folders, then names within each
	Taken,
	Modified,
}

Group :: enum u8 {
	None, // one list
	Folder, // folders in path order, sorted within each
}

Sort :: struct {
	key:   Sort_Key,
	group: Group, // the path order keeps folders together either way
}

Entry :: struct {
	dir:     u32,
	removed: bool, // list_remove took it out
	name:    string,
	// The other file of a RAW+JPEG pair with the same name in the same
	// folder: the RAW when `name` is the JPEG, or the JPEG when `name` is a
	// RAW opened on its own. "" when there is none.
	twin:    string,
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
	delete(l.rank)
	delete(l.dir_rank)
	delete(l.counts)
	virtual.arena_destroy(&l.arena)
}

list_add_dir :: proc(l: ^List, dir: string, remote: ^Remote = nil) -> u32 {
	append(&l.dirs, strings.clone(dir, virtual.arena_allocator(&l.arena)))
	append(&l.remote, remote)
	append(&l.counts, 0)
	return u32(len(l.dirs) - 1)
}

list_add :: proc(l: ^List, dir: u32, name: string, stat: Stat, twin := "") -> int {
	a := virtual.arena_allocator(&l.arena)
	append(&l.entries, Entry{dir = dir, name = strings.clone(name, a), twin = strings.clone(twin, a) if twin != "" else "", stat = stat})
	l.counts[dir] += 1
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
	e := &l.entries[id]
	e.removed = true
	l.counts[e.dir] -= 1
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
		(len(l.order) + len(l.pos) + len(l.rank)) * size_of(u32)
}

// Sorts folders by path, compared one component at a time so a folder's
// subfolders stay together, then files by name within each folder. The other
// orders are made from this one by list_arrange.
list_sort :: proc(l: ^List) {
	dir_order := make([]u32, len(l.dirs))
	defer delete(dir_order)
	for &d, i in dir_order do d = u32(i)
	sort_dirs(l, dir_order)
	delete(l.dir_rank)
	l.dir_rank = make([]u32, len(l.dirs))
	for d, r in dir_order do l.dir_rank[d] = u32(r)

	live := 0
	for n in l.counts do live += int(n)
	delete(l.order)
	delete(l.pos)
	delete(l.rank)
	l.order = make([]u32, live)
	l.pos = make([]u32, len(l.entries))
	l.rank = make([]u32, len(l.entries))
	n := 0
	for e, id in l.entries {
		if e.removed do continue
		l.order[n] = u32(id)
		n += 1
	}
	slice.sort_by_cmp_with_data(l.order, proc(a, b: u32, data: rawptr) -> slice.Ordering {
		l := (^List)(data)
		ea, eb := &l.entries[a], &l.entries[b]
		ra, rb := l.dir_rank[ea.dir], l.dir_rank[eb.dir]
		if ra != rb do return .Less if ra < rb else .Greater
		return slice.Ordering(strings.compare(ea.name, eb.name))
	}, l)
	l.sort = {}
	place(l)
	copy(l.rank, l.pos)
}

// Puts a list that list_sort has sorted in another order. `dates` is by entry
// id, for the date sorts: the newest come first, and equal dates stay in the
// path order. Compares only integers.
list_arrange :: proc(l: ^List, s: Sort, dates: []i64 = nil) {
	l.sort = s
	defer place(l)
	if s.key == .Name {
		at := make([]u32, len(l.entries)) // by rank
		defer delete(at)
		slice.fill(at, REMOVED)
		for id in l.order do at[l.rank[id]] = id
		n := 0
		for id in at {
			if id == REMOVED do continue
			l.order[n] = id
			n += 1
		}
		return
	}
	Key :: struct {
		group, rank: u32,
		date:        i64,
		id:          u32,
	}
	keys := make([]Key, len(l.order))
	defer delete(keys)
	for &k, p in keys {
		id := l.order[p]
		k = {l.dir_rank[l.entries[id].dir] if s.group == .Folder else 0, l.rank[id], dates[id], id}
	}
	slice.sort_by(keys, proc(a, b: Key) -> bool {
		if a.group != b.group do return a.group < b.group
		if a.date != b.date do return a.date > b.date
		return a.rank < b.rank
	})
	for k, p in keys do l.order[p] = k.id
}

// Fills in `pos` from `order`.
@(private = "file")
place :: proc(l: ^List) {
	slice.fill(l.pos, REMOVED)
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
