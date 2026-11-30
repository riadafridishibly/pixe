package library

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// Run with ./build.sh test.

@(private = "file")
names_found :: proc(args: []string) -> []string {
	// The scan's threads free what scan_start allocates with their own
	// context, which is the plain heap, not the test runner's allocator.
	context.allocator = runtime.heap_allocator()
	s: Scanner
	scan_start(&s, args, true)
	scan_wait(&s)
	out := make([dynamic]string, context.temp_allocator)
	for e in s.list.entries do append(&out, fmt.tprint(e.name))
	scan_destroy(&s)
	slice.sort(out[:])
	return out[:]
}

// A folder with a cache tag is left out of a walk, with its subfolders, but
// opens when asked for by name.
@(test)
walk_skips_cache_folders :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-scan-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	cache := fmt.tprintf("%s/cache", root)
	for d in ([]string{fmt.tprintf("%s/photos", root), fmt.tprintf("%s/thumbs/1", cache)}) {
		testing.expect(t, os.make_directory_all(d) == nil)
	}
	for f in ([]string{"photos/a.jpg", "b.jpg", "cache/c.jpg", "cache/thumbs/1/d.jpg"}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", root, f), []u8{}) == nil)
	}
	tag := fmt.tprintf("%s/%s", cache, CACHE_TAG)
	testing.expect(t, os.write_entire_file(tag, transmute([]u8)string(CACHE_TAG_SIGNATURE + "\n")) == nil)

	testing.expect(t, slice.equal(names_found({root}), []string{"a.jpg", "b.jpg"}))
	testing.expect(t, slice.equal(names_found({cache}), []string{"c.jpg", "d.jpg"}))

	// Without the signature it's just a file.
	testing.expect(t, os.write_entire_file(tag, transmute([]u8)string("not a tag\n")) == nil)
	testing.expect(t, slice.equal(names_found({root}), []string{"a.jpg", "b.jpg", "c.jpg", "d.jpg"}))
}
