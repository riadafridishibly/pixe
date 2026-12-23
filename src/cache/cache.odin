// Remembers what was learned about each image between launches: its size and
// EXIF orientation, from the header or a decode, its EXIF date taken, from
// the header, and a small JPEG thumbnail.
//
// Rows live in SQLite (metadata.sqlite3 in the cache folder), keyed by folder
// and file name, and are used only while the file's size and modification
// time still match what the scan found. Thumbnails are files,
// thumbs/<folder id>/<hash of the name>.jpg, in sRGB, `thumb_px` on the
// short side, in the original orientation (the row has the EXIF one).
//
// At launch, load() reads the rows of every folder in the list, so the grid
// has the shapes of known images before its first layout. Writes go to one
// writer thread, which batches them into transactions. Folders are the unit
// of eviction: each records when it was last shown, and once thumbnails take
// more than `limit` bytes, the folders unused the longest are dropped, rows
// and files, down to 90% of it. Only folders unused for PRUNE_GRACE go, and
// a running pixe marks its own as used every hour, so another window sharing
// the cache never drops them. One library larger than the limit can go over
// it.
//
// The cache folder holds a CACHEDIR.TAG, so a scan that walks into it (say,
// of the home folder) leaves it out, and backup tools can skip it. Opened on
// purpose, its images can be browsed, but nothing about them is stored.
package cache

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../library"

SCHEMA_VERSION :: 5
NOT_READ :: min(i64) // in Cache.taken: the header pass hasn't read the date yet
PRUNE_GRACE :: 24 * 60 * 60 // seconds a folder must be unused before it can be dropped
TOUCH_INTERVAL :: 60 * 60 // seconds between marking this launch's folders as used

Options :: struct {
	dir:      string, // the cache folder
	thumb_px: int, // short side of stored thumbnails
	quality:  int, // JPEG quality of stored thumbnails
	limit:    i64, // bytes of thumbnails before old folders are dropped
	stats:    bool,
}

Meta :: struct {
	w, h:        i32, // as stored, before orientation; 0 when the header couldn't be read
	orientation: u8, // EXIF, 1-8
}

Cache :: struct {
	opts:     Options,
	db:       Db,
	session:  i64, // unix seconds at launch
	list:     ^library.List,

	// By entry id, from load().
	known:    []bool, // a row matched the file at launch; read-only after load
	meta:     []Meta, // valid where known, or where thumb is set
	taken:    []i64, // EXIF date taken, see decode.exif_seconds: 0 when there is none, or NOT_READ
	thumb:    []u8, // atomic; 1 when a current thumbnail file exists
	// By list folder.
	dir_ids:  []i64, // row id in dirs
	dir_made: []u8, // atomic; 1 once its thumbnail folder exists

	writer:   ^thread.Thread,
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	queue:    [dynamic]Op,
	quitting: bool, // under mutex
	// Writer thread only.
	bytes:      i64, // thumbnail bytes on disk, counted up since the last recount
	next_prune: i64, // after a prune that couldn't get under the limit: wait for bytes to pass this
	touched:    i64, // unix seconds when this launch's folders were last marked used
}

@(private)
Op :: struct {
	kind:  enum u8 {
		Meta, // from the header pass
		Thumb, // a thumbnail was written
		Drop, // a thumbnail file turned out to be missing or damaged
	},
	id:    int,
	meta:  Meta,
	taken: i64,
	bytes: int,
}

// ~/Library/Caches/pixe on macOS, $XDG_CACHE_HOME/pixe or ~/.cache/pixe on
// Linux, %LOCALAPPDATA%\pixe on Windows.
default_dir :: proc(allocator := context.allocator) -> (string, bool) {
	base, err := os.user_cache_dir(context.temp_allocator)
	if err != nil do return "", false
	return sub(base, "pixe", allocator), true
}

// Deletes what the cache stores in `dir`, leaving anything else there.
clean :: proc(dir: string) -> bool {
	ok := true
	for name in ([]string{"metadata.sqlite3", "metadata.sqlite3-wal", "metadata.sqlite3-shm", library.CACHE_TAG}) {
		p := sub(dir, name, context.temp_allocator)
		if os.exists(p) && os.remove(p) != nil do ok = false
	}
	thumbs := sub(dir, "thumbs", context.temp_allocator)
	if os.exists(thumbs) && os.remove_all(thumbs) != nil do ok = false
	return ok
}

// Opens or creates the cache in opts.dir. Returns nil, after logging why,
// when it can't be used; the viewer then runs without it.
open :: proc(opts: Options) -> ^Cache {
	root, aerr := os.get_absolute_path(opts.dir, context.temp_allocator)
	if aerr != nil do root = opts.dir
	if err := os.make_directory_all(sub(root, "thumbs", context.temp_allocator)); err != nil && err != .Exist {
		log.warnf("cache: can't create %s: %v", root, err)
		return nil
	}
	tag := sub(root, library.CACHE_TAG, context.temp_allocator)
	if !os.exists(tag) {
		text := library.CACHE_TAG_SIGNATURE + "\n# This folder is pixe's thumbnail cache; pixe --clean-cache deletes it.\n# For information about cache directory tags, see https://bford.info/cachedir/\n"
		_ = os.write_entire_file(tag, transmute([]u8)string(text))
	}
	path := sub(root, "metadata.sqlite3", context.temp_allocator)
	db: Db
	if sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) != SQLITE_OK {
		log.warnf("cache: can't open %s: %s", path, errmsg(db))
		sqlite3_close_v2(db)
		return nil
	}
	// Another pixe may be writing too.
	sqlite3_busy_timeout(db, 2000)
	if !setup(db, root) {
		log.warnf("cache: can't set up %s: %s", path, errmsg(db))
		sqlite3_close_v2(db)
		return nil
	}
	c := new(Cache)
	c.opts = opts
	c.opts.dir = strings.clone(root)
	c.db = db
	c.session = time.to_unix_seconds(time.now())
	return c
}

@(private = "file")
sub :: proc(dir, name: string, allocator: runtime.Allocator) -> string {
	p, _ := filepath.join({dir, name}, allocator)
	return p
}

@(private = "file")
setup :: proc(db: Db, dir: string) -> bool {
	// WAL without a sync per commit: a crash can lose the last writes, which
	// are only a cache, but never corrupts the file.
	if !exec(db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;") do return false
	// Holds the write lock from the version check to the new tables, so two
	// pixes starting together can't both rebuild them.
	if !exec(db, "BEGIN IMMEDIATE") do return false
	version: i64 = -1
	if s := prepare(db, "PRAGMA user_version"); s != nil {
		if sqlite3_step(s) == SQLITE_ROW do version = column_int(s, 0)
		sqlite3_finalize(s)
	}
	if version == SCHEMA_VERSION do return exec(db, "COMMIT")
	// Keeps the thumbnails; the header pass reads the dates of these rows
	// again. Up to schema 4, dates were in UTC where the camera recorded its
	// offset. Before that, all rows are read again: schema 1 had no dates, and
	// 2 and 3 didn't read a HEIC's (2) or a WebP's. WebPs were also stored
	// without their orientation, which a header read doesn't correct, so an
	// mtime no file has makes their rows out of date. If any of that fails,
	// the cache starts over like any other version.
	upgrade := ""
	switch version {
	case 1: upgrade = "ALTER TABLE images ADD COLUMN taken INTEGER; UPDATE images SET mtime = -1 WHERE name LIKE '%.webp'"
	case 2, 3: upgrade = "UPDATE images SET taken = NULL; UPDATE images SET mtime = -1 WHERE name LIKE '%.webp'"
	case 4: upgrade = "UPDATE images SET taken = NULL WHERE taken != 0"
	}
	if upgrade != "" && exec(db, fmt.ctprintf("%s; PRAGMA user_version = %d;", upgrade, SCHEMA_VERSION)) {
		return exec(db, "COMMIT")
	}
	// New, or made by another version: start over.
	if version != 0 {
		log.infof("cache: schema %d is not %d, clearing it", version, SCHEMA_VERSION)
		_ = os.remove_all(sub(dir, "thumbs", context.temp_allocator))
		_ = os.make_directory_all(sub(dir, "thumbs", context.temp_allocator))
	}
	if exec(db, fmt.ctprintf(`
		DROP TABLE IF EXISTS images;
		DROP TABLE IF EXISTS dirs;
		CREATE TABLE dirs (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			path TEXT NOT NULL UNIQUE,
			used INTEGER NOT NULL -- unix seconds, the last launch that showed it
		);
		CREATE TABLE images (
			dir INTEGER NOT NULL,
			name TEXT NOT NULL,
			size INTEGER NOT NULL,
			mtime INTEGER NOT NULL, -- nanoseconds
			width INTEGER NOT NULL, -- as stored; 0 when the header couldn't be read
			height INTEGER NOT NULL,
			orientation INTEGER NOT NULL,
			thumb_px INTEGER NOT NULL DEFAULT 0, -- short side of the thumbnail file; 0 when there is none
			thumb_bytes INTEGER NOT NULL DEFAULT 0,
			taken INTEGER, -- EXIF date taken, see decode.exif_seconds: 0 when there is none, NULL until read
			PRIMARY KEY (dir, name)
		) WITHOUT ROWID;
		PRAGMA user_version = %d;`, SCHEMA_VERSION)) {
		return exec(db, "COMMIT")
	}
	exec(db, "ROLLBACK")
	return false
}

// Matches the rows for every folder in `list` against its entries and starts
// the writer. Call after the scan, and again after unload(). The writer
// reads `list` until close() or unload(), so it must outlive them. `list`
// must be in list_sort's order, before any list_arrange.
load :: proc(c: ^Cache, list: ^library.List) {
	t0 := time.tick_now()
	c.list = list
	n := len(list.entries)
	c.known = make([]bool, n)
	c.meta = make([]Meta, n)
	c.taken = make([]i64, n)
	for &t in c.taken do t = NOT_READ
	c.thumb = make([]u8, n)
	c.dir_ids = make([]i64, len(list.dirs))
	c.dir_made = make([]u8, len(list.dirs))

	exec(c.db, "BEGIN")
	if s := prepare(c.db, "INSERT INTO dirs (path, used) VALUES (?1, ?2) ON CONFLICT (path) DO UPDATE SET used = excluded.used RETURNING id"); s != nil {
		for dir, d in list.dirs {
			abs, err := os.get_absolute_path(dir, context.temp_allocator)
			if err != nil do abs = dir
			// The cache's own files get no rows: a folder with id 0 is never written.
			if is_inside(abs, c.opts.dir) do continue
			bind(s, abs, c.session)
			if sqlite3_step(s) == SQLITE_ROW do c.dir_ids[d] = column_int(s, 0)
			for sqlite3_step(s) == SQLITE_ROW {}
		}
		sqlite3_finalize(s)
	}
	exec(c.db, "COMMIT")

	// Positions are sorted by folder, then by name in byte order, which is
	// the order SQLite's default collation returns the rows in, so each
	// folder is one merge of two sorted lists.
	matched, thumbs := 0, 0
	if s := prepare(c.db, "SELECT name, size, mtime, width, height, orientation, thumb_px, taken, taken IS NULL FROM images WHERE dir = ?1 ORDER BY name"); s != nil {
		count := len(list.order)
		for p := 0; p < count; {
			d := list.entries[list.order[p]].dir
			end := p
			for end < count && list.entries[list.order[end]].dir == d do end += 1
			if c.dir_ids[d] != 0 {
				bind(s, c.dir_ids[d])
				i := p
				rows: for sqlite3_step(s) == SQLITE_ROW {
					name := column_text(s, 0)
					for list.entries[list.order[i]].name < name {
						i += 1
						if i == end do break rows
					}
					id := int(list.order[i])
					e := list.entries[id]
					if e.name != name do continue
					i += 1
					if column_int(s, 1) == e.size && column_int(s, 2) == e.mtime {
						c.known[id] = true
						c.meta[id] = {i32(column_int(s, 3)), i32(column_int(s, 4)), u8(column_int(s, 5))}
						if column_int(s, 8) == 0 do c.taken[id] = column_int(s, 7)
						matched += 1
						if column_int(s, 6) == i64(c.opts.thumb_px) {
							c.thumb[id] = 1
							thumbs += 1
						}
					}
					if i == end do break
				}
			}
			p = end
		}
		sqlite3_finalize(s)
	}
	if c.opts.stats {
		fmt.eprintfln("cache load %.1f ms: %d of %d images known, %d thumbnails",
			time.duration_milliseconds(time.tick_since(t0)), matched, n, thumbs)
	}
	c.touched = c.session
	c.writer = thread.create_and_start_with_poly_data(c, write_loop)
}

// Finishes the queued writes and lets go of the list, so load() can take
// another one: the same inputs scanned again, whose ids mean other images.
// Nothing may use the cache by id until then.
unload :: proc(c: ^Cache) {
	if c == nil do return
	if c.writer != nil {
		sync.mutex_lock(&c.mutex)
		c.quitting = true
		sync.cond_broadcast(&c.cond)
		sync.mutex_unlock(&c.mutex)
		thread.join(c.writer)
		thread.destroy(c.writer)
		c.writer = nil
		c.quitting = false
	}
	delete(c.known)
	delete(c.meta)
	delete(c.taken)
	delete(c.thumb)
	delete(c.dir_ids)
	delete(c.dir_made)
	c.known, c.meta, c.taken, c.thumb, c.dir_ids, c.dir_made = nil, nil, nil, nil, nil, nil
	c.list = nil
}

// Whether `path` is `dir` or under it; both absolute.
@(private = "file")
is_inside :: proc(path, dir: string) -> bool {
	if !strings.has_prefix(path, dir) do return false
	return len(path) == len(dir) || path[len(dir)] == filepath.SEPARATOR || strings.has_suffix(dir, filepath.SEPARATOR_STRING)
}

// Finishes the queued writes and closes the database.
close :: proc(c: ^Cache) {
	if c == nil do return
	unload(c)
	sqlite3_close_v2(c.db)
	delete(c.queue)
	delete(c.opts.dir)
	free(c)
}

// Records a header read by the header pass, with the date taken (0 for
// none); w = h = 0 records that it couldn't be read, so it isn't tried again
// until the file changes. Thread-safe.
put_meta :: proc(c: ^Cache, id: int, m: Meta, taken: i64) {
	if c.dir_ids[c.list.entries[id].dir] == 0 do return
	push(c, {kind = .Meta, id = id, meta = m, taken = taken})
}

// The stored thumbnail of entry `id`, if there is a current one: its path
// (in `allocator`) and the original's size and orientation. Thread-safe.
thumb_lookup :: proc(c: ^Cache, id: int, allocator := context.allocator) -> (path: string, m: Meta, ok: bool) {
	if sync.atomic_load_explicit(&c.thumb[id], .Acquire) == 0 do return
	return thumb_path(c, id, allocator), c.meta[id], true
}

// Stores `jpeg` as the thumbnail of entry `id`, whose original is described
// by `m`. Thread-safe; called from the decode workers, which write the file
// themselves so that writes run in parallel.
thumb_store :: proc(c: ^Cache, id: int, m: Meta, jpeg: []u8) -> bool {
	d := c.list.entries[id].dir
	if c.dir_ids[d] == 0 do return false // its folder has no row
	if sync.atomic_load(&c.dir_made[d]) == 0 {
		dir := fmt.tprintf("%s/thumbs/%d", c.opts.dir, c.dir_ids[d])
		if err := os.make_directory_all(dir); err != nil && err != .Exist {
			log.warnf("cache: can't create %s: %v", dir, err)
			return false
		}
		sync.atomic_store(&c.dir_made[d], 1)
	}
	path := thumb_path(c, id, context.temp_allocator)
	// Written whole under another name first, so a reader never sees half a file.
	tmp := fmt.tprintf("%s.%d.tmp", path, sync.current_thread_id())
	if err := os.write_entire_file(tmp, jpeg); err != nil {
		log.warnf("cache: can't write %s: %v", tmp, err)
		_ = os.remove(tmp)
		return false
	}
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return false
	}
	c.meta[id] = m
	sync.atomic_store_explicit(&c.thumb[id], 1, .Release)
	push(c, {kind = .Thumb, id = id, meta = m, bytes = len(jpeg)})
	return true
}

// Forgets a stored thumbnail that couldn't be read. Thread-safe.
thumb_forget :: proc(c: ^Cache, id: int) {
	sync.atomic_store(&c.thumb[id], 0)
	push(c, {kind = .Drop, id = id})
}

@(private = "file")
thumb_path :: proc(c: ^Cache, id: int, allocator := context.allocator) -> string {
	e := c.list.entries[id]
	return fmt.aprintf("%s/thumbs/%d/%016x.jpg", c.opts.dir, c.dir_ids[e.dir], hash.fnv64a(transmute([]u8)e.name), allocator = allocator)
}

@(private = "file")
push :: proc(c: ^Cache, op: Op) {
	sync.guard(&c.mutex)
	append(&c.queue, op)
	sync.cond_signal(&c.cond)
}

@(private = "file")
write_loop :: proc(c: ^Cache) {
	// For the same file, only a date not read yet is filled in: the size and
	// orientation may come from a decode the header couldn't match, and a
	// thumbnail stays.
	put_meta := prepare(c.db, `
		INSERT INTO images (dir, name, size, mtime, width, height, orientation, taken) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
		ON CONFLICT (dir, name) DO UPDATE SET
			width = CASE WHEN size = excluded.size AND mtime = excluded.mtime THEN width ELSE excluded.width END,
			height = CASE WHEN size = excluded.size AND mtime = excluded.mtime THEN height ELSE excluded.height END,
			orientation = CASE WHEN size = excluded.size AND mtime = excluded.mtime THEN orientation ELSE excluded.orientation END,
			thumb_px = CASE WHEN size = excluded.size AND mtime = excluded.mtime THEN thumb_px ELSE 0 END,
			thumb_bytes = CASE WHEN size = excluded.size AND mtime = excluded.mtime THEN thumb_bytes ELSE 0 END,
			size = excluded.size, mtime = excluded.mtime, taken = excluded.taken
		WHERE size != excluded.size OR mtime != excluded.mtime OR taken IS NULL`)
	put_thumb := prepare(c.db, `
		INSERT INTO images (dir, name, size, mtime, width, height, orientation, thumb_px, thumb_bytes)
		VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
		ON CONFLICT (dir, name) DO UPDATE SET
			size = excluded.size, mtime = excluded.mtime, width = excluded.width, height = excluded.height,
			orientation = excluded.orientation, thumb_px = excluded.thumb_px, thumb_bytes = excluded.thumb_bytes,
			taken = CASE WHEN size = excluded.size AND mtime = excluded.mtime THEN taken ELSE NULL END`)
	drop := prepare(c.db, "UPDATE images SET thumb_px = 0, thumb_bytes = 0 WHERE dir = ?1 AND name = ?2")
	defer {
		sqlite3_finalize(put_meta)
		sqlite3_finalize(put_thumb)
		sqlite3_finalize(drop)
	}
	count_bytes(c)
	prune(c)

	batch: [dynamic]Op
	defer delete(batch)
	for {
		sync.mutex_lock(&c.mutex)
		for len(c.queue) == 0 && !c.quitting do sync.cond_wait(&c.cond, &c.mutex)
		batch, c.queue = c.queue, batch
		quit := c.quitting
		sync.mutex_unlock(&c.mutex)
		if len(batch) > 0 {
			exec(c.db, "BEGIN")
			for op in batch {
				e := c.list.entries[op.id]
				dir := c.dir_ids[e.dir]
				m := op.meta
				switch op.kind {
				case .Meta:
					run(put_meta, dir, e.name, e.size, e.mtime, int(m.w), int(m.h), int(m.orientation), op.taken)
				case .Thumb:
					run(put_thumb, dir, e.name, e.size, e.mtime, int(m.w), int(m.h), int(m.orientation), c.opts.thumb_px, op.bytes)
					c.bytes += i64(op.bytes)
				case .Drop:
					run(drop, dir, e.name)
				}
			}
			if !exec(c.db, "COMMIT") {
				log.warnf("cache: write failed: %s", errmsg(c.db))
				exec(c.db, "ROLLBACK")
			}
			clear(&batch)
			touch(c)
			prune(c)
		}
		if quit do break
	}
}

// Recounts the thumbnail bytes from the rows. Between recounts, c.bytes only
// adds new thumbnails, so it can run ahead of the real total.
@(private = "file")
count_bytes :: proc(c: ^Cache) {
	if s := prepare(c.db, "SELECT total(thumb_bytes) FROM images"); s != nil {
		if sqlite3_step(s) == SQLITE_ROW do c.bytes = column_int(s, 0)
		sqlite3_finalize(s)
	}
}

// Marks this launch's folders as used, every TOUCH_INTERVAL, so another
// pixe sharing the cache doesn't drop them while this one is still open.
@(private = "file")
touch :: proc(c: ^Cache) {
	now := time.to_unix_seconds(time.now())
	if now - c.touched < TOUCH_INTERVAL do return
	c.touched = now
	s := prepare(c.db, "UPDATE dirs SET used = ?1 WHERE id = ?2")
	if s == nil do return
	defer sqlite3_finalize(s)
	exec(c.db, "BEGIN")
	for id in c.dir_ids do if id != 0 do run(s, now, id)
	exec(c.db, "COMMIT")
}

// Drops the folders unused the longest until thumbnails fit in 90% of the
// limit. Only folders unused for PRUNE_GRACE count, which leaves out this
// launch's and those of any other pixe open on the same cache.
@(private = "file")
prune :: proc(c: ^Cache) {
	if c.bytes <= max(c.opts.limit, c.next_prune) do return
	count_bytes(c)
	if c.bytes <= c.opts.limit do return
	t0 := time.tick_now()
	target := c.opts.limit / 10 * 9
	// Rows left behind for a folder another pixe dropped while still writing to it.
	exec(c.db, "DELETE FROM images WHERE dir NOT IN (SELECT id FROM dirs)")
	Old :: struct {
		id:    i64,
		bytes: i64,
	}
	old := make([dynamic]Old, context.temp_allocator)
	left := c.bytes
	if s := prepare(c.db, `
		SELECT d.id, total(i.thumb_bytes) FROM dirs d LEFT JOIN images i ON i.dir = d.id
		WHERE d.used < ?1 GROUP BY d.id ORDER BY d.used`); s != nil {
		bind(s, time.to_unix_seconds(time.now()) - PRUNE_GRACE)
		for left > target && sqlite3_step(s) == SQLITE_ROW {
			o := Old{column_int(s, 0), column_int(s, 1)}
			append(&old, o)
			left -= o.bytes
		}
		sqlite3_finalize(s)
	}
	// Nothing more can go until it grows by another 5% of the limit; until
	// then, don't run the query after every batch.
	c.next_prune = left + c.opts.limit / 20 if left > target else 0
	if len(old) == 0 do return
	del_images := prepare(c.db, "DELETE FROM images WHERE dir = ?1")
	del_dir := prepare(c.db, "DELETE FROM dirs WHERE id = ?1")
	defer {
		sqlite3_finalize(del_images)
		sqlite3_finalize(del_dir)
	}
	exec(c.db, "BEGIN")
	for o in old {
		run(del_images, o.id)
		run(del_dir, o.id)
	}
	if !exec(c.db, "COMMIT") {
		log.warnf("cache: prune failed: %s", errmsg(c.db))
		exec(c.db, "ROLLBACK")
		return
	}
	// Files go after the rows, so a row never points at a deleted file.
	freed: i64
	for o in old {
		_ = os.remove_all(fmt.tprintf("%s/thumbs/%d", c.opts.dir, o.id))
		freed += o.bytes
	}
	c.bytes -= freed
	if c.opts.stats {
		fmt.eprintfln("cache prune %.0f ms: %d folders, %.1f MB freed, %.1f MB left",
			time.duration_milliseconds(time.tick_since(t0)), len(old), f64(freed) / (1 << 20), f64(c.bytes) / (1 << 20))
	}
}
