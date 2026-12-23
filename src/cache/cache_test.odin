package cache

import "core:fmt"
import "core:os"
import "core:testing"
import "../library"

// Run with ./build.sh test.

@(private = "file")
temp_cache_dir :: proc(name: string) -> string {
	base, _ := os.temp_directory(context.temp_allocator)
	dir := fmt.tprintf("%s/pixe-cache-test-%s", base, name)
	_ = os.remove_all(dir)
	return dir
}

@(private = "file")
make_list :: proc(l: ^library.List, b_mtime: i64) {
	library.list_init(l)
	d0 := library.list_add_dir(l, "/photos/a")
	d1 := library.list_add_dir(l, "/photos/b")
	library.list_add(l, d1, "z.jpg", {100, 1})
	library.list_add(l, d0, "b.jpg", {200, 2})
	library.list_add(l, d0, "a.jpg", {300, b_mtime})
	library.list_add(l, d1, "c.jpg", {400, 4})
	library.list_sort(l)
}

@(private = "file")
test_options :: proc(dir: string) -> Options {
	return {dir = dir, thumb_px = 400, quality = 85, limit = 1 << 30}
}

@(test)
rows_survive_a_relaunch :: proc(t: ^testing.T) {
	dir := temp_cache_dir("relaunch")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	for k in c.known do testing.expect(t, !k)
	put_meta(c, 0, {4000, 3000, 6}, 1736623695) // z.jpg
	put_meta(c, 3, {}, 0) // c.jpg: header unreadable
	testing.expect(t, thumb_store(c, 1, {640, 480, 1}, {0xFF, 0xD8, 0xFF, 0xD9})) // b.jpg
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[0], true)
	testing.expect_value(t, c.meta[0], Meta{4000, 3000, 6})
	testing.expect_value(t, c.taken[0], 1736623695)
	testing.expect_value(t, c.taken[3], 0) // read, and has no date
	testing.expect_value(t, c.taken[1], NOT_READ) // only a thumbnail was stored
	testing.expect_value(t, c.known[3], true)
	testing.expect_value(t, c.meta[3], Meta{})
	testing.expect_value(t, c.known[2], false)
	path, m, ok := thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, m, Meta{640, 480, 1})
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil && len(data) == 4)
	_, _, ok = thumb_lookup(c, 0, context.temp_allocator)
	testing.expect(t, !ok) // only its header was stored
	close(c)
}

// A file whose time or size changed is read again, and its old thumbnail
// isn't used.
@(test)
changed_files_are_forgotten :: proc(t: ^testing.T) {
	dir := temp_cache_dir("changed")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect(t, thumb_store(c, 2, {10, 20, 1}, {1, 2, 3})) // a.jpg
	close(c)
	library.list_destroy(&l)

	changed: library.List
	make_list(&changed, 99)
	defer library.list_destroy(&changed)
	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &changed)
	testing.expect_value(t, c.known[2], false)
	_, _, ok := thumb_lookup(c, 2, context.temp_allocator)
	testing.expect(t, !ok)
	// The header pass finds it changed and records it again; that clears
	// the thumbnail until a new one is made.
	put_meta(c, 2, {10, 20, 1}, 0)
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &changed)
	testing.expect_value(t, c.known[2], true)
	_, _, ok = thumb_lookup(c, 2, context.temp_allocator)
	testing.expect(t, !ok)
	close(c)
}

// A thumbnail stored before the header pass gets to the same file keeps it.
@(test)
header_after_thumbnail_keeps_it :: proc(t: ^testing.T) {
	dir := temp_cache_dir("order")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect(t, thumb_store(c, 1, {640, 480, 1}, {1, 2, 3}))
	put_meta(c, 1, {640, 480, 1}, 0)
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	_, _, ok := thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	close(c)
}

@(test)
thumbnail_sizes :: proc(t: ^testing.T) {
	Case :: struct {
		w, h, tw, th: int,
	}
	for tc in ([]Case{
		{6000, 4000, 600, 400},
		{4000, 6000, 400, 600},
		{750, 500, 600, 400},
		{300, 200, 300, 200}, // never enlarged
		{20000, 1000, 4096, 205}, // panorama: long side capped
	}) {
		tw, th := thumb_size(tc.w, tc.h, 400)
		testing.expectf(t, tw == tc.tw && th == tc.th, "%dx%d: got %dx%d, want %dx%d", tc.w, tc.h, tw, th, tc.tw, tc.th)
	}
}

// Images inside the cache folder, opened on purpose, are shown but not stored.
@(test)
own_files_are_not_cached :: proc(t: ^testing.T) {
	dir := temp_cache_dir("own")
	defer os.remove_all(dir)

	// Made first so it's freed last: the writer reads it until close.
	l: library.List
	library.list_init(&l)
	defer library.list_destroy(&l)
	inside := library.list_add_dir(&l, fmt.tprintf("%s/thumbs/1", dir))
	outside := library.list_add_dir(&l, fmt.tprintf("%s-photos", dir)) // a sibling sharing the prefix
	library.list_add(&l, inside, "a.jpg", {1, 1})
	library.list_add(&l, outside, "b.jpg", {1, 1})
	library.list_sort(&l)

	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	defer close(c)
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, library.CACHE_TAG)))
	load(c, &l)
	testing.expect(t, !thumb_store(c, 0, {10, 10, 1}, {1, 2, 3}))
	testing.expect(t, thumb_store(c, 1, {10, 10, 1}, {1, 2, 3}))
}

@(private = "file")
count :: proc(c: ^Cache, sql: cstring) -> i64 {
	s := prepare(c.db, sql)
	defer sqlite3_finalize(s)
	return column_int(s, 0) if sqlite3_step(s) == SQLITE_ROW else -1
}

// Past the limit, folders unused for a day go, oldest first; ones used more
// recently stay, as they may be open in another pixe. Rows left without a
// folder are removed too.
@(test)
prune_drops_old_folders_only :: proc(t: ^testing.T) {
	dir := temp_cache_dir("prune")
	defer os.remove_all(dir)
	jpeg := make([]u8, 1000)
	defer delete(jpeg)

	l: library.List
	make_list(&l, 3) // folders a and b
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	for id in 0 ..< 4 do testing.expect(t, thumb_store(c, id, {10, 10, 1}, jpeg))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	now := c.session
	// a: two days unused; b: an hour ago, by another window. An orphan row
	// for a folder that's gone.
	exec(c.db, fmt.ctprintf("UPDATE dirs SET used = %d WHERE path = '/photos/a'", now - 2 * 86400))
	exec(c.db, fmt.ctprintf("UPDATE dirs SET used = %d WHERE path = '/photos/b'", now - 3600))
	exec(c.db, "INSERT INTO images VALUES (999, 'x.jpg', 1, 1, 1, 1, 1, 400, 1000)")
	close(c)

	other: library.List
	library.list_init(&other)
	defer library.list_destroy(&other)
	library.list_add(&other, library.list_add_dir(&other, "/photos/c"), "c.jpg", {1, 1})
	library.list_sort(&other)
	opts := test_options(dir)
	opts.limit = 1500 // the four thumbnails and the orphan take 5000
	c = open(opts)
	if !testing.expect(t, c != nil) do return
	load(c, &other)
	close(c) // waits for the writer, which prunes on start

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	defer close(c)
	testing.expect_value(t, count(c, "SELECT count(*) FROM dirs WHERE path = '/photos/a'"), 0)
	testing.expect_value(t, count(c, "SELECT count(*) FROM dirs WHERE path = '/photos/b'"), 1)
	testing.expect_value(t, count(c, "SELECT count(*) FROM images WHERE dir = 999"), 0)
	testing.expect_value(t, count(c, "SELECT total(thumb_bytes) FROM images"), 2000)
	testing.expect_value(t, count(c, "SELECT count(*) FROM dirs"), 2) // b and c
}

// A schema 1 cache keeps its rows and thumbnails, and its dates are read
// by the header pass, which leaves the thumbnails alone.
@(test)
schema_1_gets_dates :: proc(t: ^testing.T) {
	dir := temp_cache_dir("schema1")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect(t, thumb_store(c, 1, {640, 480, 1}, {1, 2, 3}))
	put_meta(c, 1, {640, 480, 1}, 0)
	close(c)
	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	testing.expect(t, exec(c.db, "ALTER TABLE images DROP COLUMN taken; PRAGMA user_version = 1;"))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[1], true)
	testing.expect_value(t, c.taken[1], NOT_READ)
	_, _, ok := thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	put_meta(c, 1, {640, 480, 1}, 1736623695)
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.taken[1], 1736623695)
	_, _, ok = thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	close(c)
}

// A schema 2 cache reads every date again: some were in UTC, and HEICs had
// none.
@(test)
schema_2_rereads_dates :: proc(t: ^testing.T) {
	dir := temp_cache_dir("schema2")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	put_meta(c, 0, {4000, 3000, 6}, 1736623695)
	testing.expect(t, thumb_store(c, 1, {640, 480, 1}, {1, 2, 3}))
	put_meta(c, 1, {640, 480, 1}, 0)
	close(c)
	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	testing.expect(t, exec(c.db, "PRAGMA user_version = 2;"))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[0], true)
	testing.expect_value(t, c.taken[0], NOT_READ)
	testing.expect_value(t, c.known[1], true)
	testing.expect_value(t, c.taken[1], NOT_READ)
	_, _, ok := thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	close(c)
}

// A schema 4 cache may hold dates in UTC, so those are read again. Files
// known to have none aren't, and thumbnails stay.
@(test)
schema_4_rereads_dates :: proc(t: ^testing.T) {
	dir := temp_cache_dir("schema4")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect(t, thumb_store(c, 0, {640, 480, 1}, {1, 2, 3}))
	put_meta(c, 0, {640, 480, 1}, 1736623695)
	put_meta(c, 1, {640, 480, 1}, 0)
	close(c)
	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	testing.expect(t, exec(c.db, "PRAGMA user_version = 4;"))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[0], true)
	testing.expect_value(t, c.taken[0], NOT_READ)
	testing.expect_value(t, c.taken[1], 0)
	_, _, ok := thumb_lookup(c, 0, context.temp_allocator)
	testing.expect(t, ok)
	close(c)
}

// A schema 3 cache stored WebPs without their orientation, so their rows are
// out of date, thumbnails included. Other files keep theirs.
@(test)
schema_3_rereads_webps :: proc(t: ^testing.T) {
	dir := temp_cache_dir("schema3")
	defer os.remove_all(dir)

	l: library.List
	library.list_init(&l)
	defer library.list_destroy(&l)
	d := library.list_add_dir(&l, "/photos")
	library.list_add(&l, d, "a.WebP", {100, 1})
	library.list_add(&l, d, "b.jpg", {200, 2})
	library.list_sort(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	for id in 0 ..< 2 {
		testing.expect(t, thumb_store(c, id, {640, 480, 1}, {1, 2, 3}))
		put_meta(c, id, {640, 480, 1}, 0)
	}
	close(c)
	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	testing.expect(t, exec(c.db, "PRAGMA user_version = 3;"))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[0], false)
	testing.expect_value(t, c.known[1], true)
	testing.expect_value(t, c.taken[1], NOT_READ)
	_, _, ok := thumb_lookup(c, 0, context.temp_allocator)
	testing.expect(t, !ok)
	_, _, ok = thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	put_meta(c, 0, {640, 480, 6}, 1736623695)
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.meta[0], Meta{640, 480, 6})
	testing.expect_value(t, c.taken[0], 1736623695)
	close(c)
}

// A header that can't be read doesn't overwrite what a decode stored for
// the same file; only the date is filled in.
@(test)
unreadable_header_keeps_decode_meta :: proc(t: ^testing.T) {
	dir := temp_cache_dir("keep-meta")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect(t, thumb_store(c, 1, {640, 480, 6}, {1, 2, 3}))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.taken[1], NOT_READ)
	put_meta(c, 1, {}, 0)
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.meta[1], Meta{640, 480, 6})
	testing.expect_value(t, c.taken[1], 0)
	_, _, ok := thumb_lookup(c, 1, context.temp_allocator)
	testing.expect(t, ok)
	close(c)
}

// A schema 1 cache that can't be upgraded starts over instead of staying off.
@(test)
failed_upgrade_starts_over :: proc(t: ^testing.T) {
	dir := temp_cache_dir("bad-upgrade")
	defer os.remove_all(dir)

	l: library.List
	make_list(&l, 3)
	defer library.list_destroy(&l)
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	put_meta(c, 0, {4000, 3000, 6}, 0)
	close(c)
	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	// `taken` is already there, so adding it fails.
	testing.expect(t, exec(c.db, "PRAGMA user_version = 1;"))
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[0], false)
	close(c)
	c = open(test_options(dir))
	testing.expect(t, c != nil)
	close(c)
}
