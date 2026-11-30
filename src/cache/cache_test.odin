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
	put_meta(c, 0, {4000, 3000, 6}) // z.jpg
	put_meta(c, 3, {}) // c.jpg: header unreadable
	testing.expect(t, thumb_store(c, 1, {640, 480, 1}, {0xFF, 0xD8, 0xFF, 0xD9})) // b.jpg
	close(c)

	c = open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	load(c, &l)
	testing.expect_value(t, c.known[0], true)
	testing.expect_value(t, c.meta[0], Meta{4000, 3000, 6})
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
	put_meta(c, 2, {10, 20, 1})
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
	put_meta(c, 1, {640, 480, 1})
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
	c := open(test_options(dir))
	if !testing.expect(t, c != nil) do return
	defer close(c)
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", dir, library.CACHE_TAG)))

	l: library.List
	library.list_init(&l)
	defer library.list_destroy(&l)
	inside := library.list_add_dir(&l, fmt.tprintf("%s/thumbs/1", dir))
	outside := library.list_add_dir(&l, fmt.tprintf("%s-photos", dir)) // a sibling sharing the prefix
	library.list_add(&l, inside, "a.jpg", {1, 1})
	library.list_add(&l, outside, "b.jpg", {1, 1})
	library.list_sort(&l)
	load(c, &l)
	testing.expect(t, !thumb_store(c, 0, {10, 10, 1}, {1, 2, 3}))
	testing.expect(t, thumb_store(c, 1, {10, 10, 1}, {1, 2, 3}))
}
