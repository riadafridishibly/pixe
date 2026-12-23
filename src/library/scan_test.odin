package library

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// Run with ./build.sh test.

@(private = "file")
names_found :: proc(args: []string, recursive := true, hidden := false, no_skip := false, min_size: i64 = 0, skip_kinds := Kinds{}) -> []string {
	// The scan's threads free what scan_start allocates with their own
	// context, which is the plain heap, not the test runner's allocator.
	context.allocator = runtime.heap_allocator()
	s := Scanner{hidden = hidden, no_skip = no_skip, min_size = min_size, skip_kinds = skip_kinds}
	scan_start(&s, args, recursive)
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

// Dependency and app folders are left out of a walk unless --no-skip, but
// open when asked for by name.
@(test)
walk_skips_dependency_folders :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-skip-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	DIRS :: []string{"web/node_modules/pkg", "go/pkg/mod/x", "go/mod", "Foo.App/Contents", "photos"}
	for d in DIRS do testing.expect(t, os.make_directory_all(fmt.tprintf("%s/%s", root, d)) == nil)
	FILES :: []string{"web/node_modules/pkg/a.png", "go/pkg/mod/x/b.png", "go/mod/c.jpg", "Foo.App/Contents/d.png", "photos/e.jpg"}
	for f in FILES do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", root, f), []u8{}) == nil)

	testing.expect(t, slice.equal(names_found({root}), []string{"c.jpg", "e.jpg"}))
	testing.expect(t, slice.equal(names_found({root}, no_skip = true), []string{"a.png", "b.png", "c.jpg", "d.png", "e.jpg"}))
	nm := fmt.tprintf("%s/web/node_modules", root)
	testing.expect(t, slice.equal(names_found({nm}), []string{"a.png"}))
	testing.expect(t, slice.equal(names_found({root, nm}), []string{"a.png", "c.jpg", "e.jpg"}))
}

// --min-size leaves small images out of a walk, but not image arguments.
@(test)
walk_skips_small_images :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-min-size-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	testing.expect(t, os.make_directory_all(root) == nil)
	for f in ([]struct {
			name: string,
			size: int,
		}{{"icon.png", 99}, {"edge.jpg", 100}, {"photo.jpg", 5000}, {"small.jpg", 50}, {"small.dng", 5000}, {"shot.jpg", 5000}, {"shot.dng", 50}}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", root, f.name), make([]u8, f.size, context.temp_allocator)) == nil)
	}
	// RAW+JPEG pairs list as their JPEG, and go or stay by its size, so
	// small.dng doesn't show on its own.
	ALL :: []string{"edge.jpg", "icon.png", "photo.jpg", "shot.jpg", "small.jpg"}
	BIG :: []string{"edge.jpg", "photo.jpg", "shot.jpg"}
	testing.expect(t, slice.equal(names_found({root}), ALL))
	testing.expect(t, slice.equal(names_found({root}, min_size = 100), BIG))
	icon := fmt.tprintf("%s/icon.png", root)
	testing.expect(t, slice.equal(names_found({root, icon}, min_size = 100), []string{"edge.jpg", "icon.png", "photo.jpg", "shot.jpg"}))
	small := fmt.tprintf("%s/small.jpg", root)
	testing.expect(t, slice.equal(names_found({root, small}, min_size = 100), []string{"edge.jpg", "photo.jpg", "shot.jpg", "small.jpg"}))
	// One image opens with its folder behind it; the folder is filtered.
	testing.expect(t, slice.equal(names_found({icon}, min_size = 1000), []string{"icon.png", "photo.jpg", "shot.jpg"}))
}

// --ext and --no-ext leave kinds out of a walk before RAW+JPEG pairing, so
// one half of a pair can show alone. Image arguments still open.
@(test)
walk_skips_kinds :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-ext-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	testing.expect(t, os.make_directory_all(root) == nil)
	for f in ([]string{"a.JPEG", "b.gif", "c.png", "shot.jpg", "shot.dng"}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", root, f), []u8{}) == nil)
	}
	testing.expect(t, slice.equal(names_found({root}), []string{"a.JPEG", "b.gif", "c.png", "shot.jpg"}))
	testing.expect(t, slice.equal(names_found({root}, skip_kinds = {.Gif, .Png}), []string{"a.JPEG", "shot.jpg"}))
	testing.expect(t, slice.equal(names_found({root}, skip_kinds = {.Jpeg}), []string{"b.gif", "c.png", "shot.dng"}))
	testing.expect(t, slice.equal(names_found({root}, skip_kinds = ~RAW_KINDS), []string{"shot.dng"}))
	gif := fmt.tprintf("%s/b.gif", root)
	testing.expect(t, slice.equal(names_found({root, gif}, skip_kinds = ~RAW_KINDS), []string{"b.gif", "shot.dng"}))
	testing.expect(t, slice.equal(names_found({gif}, skip_kinds = ~RAW_KINDS), []string{"b.gif", "shot.dng"}))
}

@(test)
parse_kinds_lists :: proc(t: ^testing.T) {
	Case :: struct {
		text:  string,
		kinds: Kinds,
		ok:    bool,
	}
	for c in ([]Case {
			{"jpg", {.Jpeg}, true},
			{"JPEG,.png", {.Jpeg, .Png}, true},
			{"raw,gif", RAW_KINDS + {.Gif}, true},
			{"heif", {.Heic}, true},
			{"", {}, false},
			{"jpg,", {.Jpeg}, true},
			{"jpg,mp4", {}, false},
		}) {
		kinds, ok := parse_kinds(c.text)
		testing.expectf(t, kinds == c.kinds && ok == c.ok, "%q: %v %v", c.text, kinds, ok)
	}
}

// Overlapping arguments list each image once (#53).
@(test)
overlapping_arguments :: proc(t: ^testing.T) {
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-overlap-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	lib := fmt.tprintf("%s/lib", root)
	for d in ([]string{"2023", ".hidden", "cache"}) {
		testing.expect(t, os.make_directory_all(fmt.tprintf("%s/%s", lib, d)) == nil)
	}
	for f in ([]string{"a.jpg", "2023/b.jpg", ".hidden/c.jpg", "cache/d.jpg"}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", lib, f), []u8{}) == nil)
	}
	tag := fmt.tprintf("%s/cache/%s", lib, CACHE_TAG)
	testing.expect(t, os.write_entire_file(tag, transmute([]u8)string(CACHE_TAG_SIGNATURE)) == nil)
	y := fmt.tprintf("%s/2023", lib)
	b := fmt.tprintf("%s/b.jpg", y)
	AB :: []string{"a.jpg", "b.jpg"}

	testing.expect(t, slice.equal(names_found({lib, y}), AB))
	testing.expect(t, slice.equal(names_found({y, lib}), AB))
	testing.expect(t, slice.equal(names_found({lib, lib}), AB))
	testing.expect(t, slice.equal(names_found({lib, fmt.tprintf("%s/2023/../", lib)}), AB))
	testing.expect(t, slice.equal(names_found({lib, b}), AB))
	testing.expect(t, slice.equal(names_found({b, lib}), AB))
	testing.expect(t, slice.equal(names_found({b, fmt.tprintf("%s/./b.jpg", y), y}), []string{"b.jpg"}))
	// "lib" doesn't cover "libx".
	libx := fmt.tprintf("%sx", lib)
	testing.expect(t, os.make_directory_all(libx) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/e.jpg", libx), []u8{}) == nil)
	testing.expect(t, slice.equal(names_found({lib, libx}), []string{"a.jpg", "b.jpg", "e.jpg"}))

	// The walk leaves these out, so as arguments they still count.
	hidden := fmt.tprintf("%s/.hidden", lib)
	testing.expect(t, slice.equal(names_found({lib, hidden}), []string{"a.jpg", "b.jpg", "c.jpg"}))
	testing.expect(t, slice.equal(names_found({lib, fmt.tprintf("%s/c.jpg", hidden)}), []string{"a.jpg", "b.jpg", "c.jpg"}))
	cache := fmt.tprintf("%s/cache", lib)
	testing.expect(t, slice.equal(names_found({lib, cache}), []string{"a.jpg", "b.jpg", "d.jpg"}))
	testing.expect(t, slice.equal(names_found({lib, fmt.tprintf("%s/d.jpg", cache)}), []string{"a.jpg", "b.jpg", "d.jpg"}))

	// --hidden walks into it, still once per image.
	testing.expect(t, slice.equal(names_found({lib}, hidden = true), []string{"a.jpg", "b.jpg", "c.jpg"}))
	testing.expect(t, slice.equal(names_found({lib, hidden}, hidden = true), []string{"a.jpg", "b.jpg", "c.jpg"}))

	// Without recursion a folder covers only its own files.
	testing.expect(t, slice.equal(names_found({lib, y}, false), AB))
	testing.expect(t, slice.equal(names_found({lib, lib}, false), []string{"a.jpg"}))
	testing.expect(t, slice.equal(names_found({lib, b}, false), AB))

	when ODIN_OS != .Windows {
		link := fmt.tprintf("%s/link", root)
		testing.expect(t, os.symlink(lib, link) == nil)
		testing.expect(t, slice.equal(names_found({lib, link}), AB))
		testing.expect(t, slice.equal(names_found({link, b}), AB))
		// The walk lists a link under its own name, wherever it points, and
		// counts a cache tag only if it is a file, not a link.
		links := fmt.tprintf("%s/links", root)
		for d in ([]string{"in", "tagged"}) {
			testing.expect(t, os.make_directory_all(fmt.tprintf("%s/%s", links, d)) == nil)
		}
		fav := fmt.tprintf("%s/in/fav.jpg", links)
		testing.expect(t, os.symlink(fmt.tprintf("%s/e.jpg", libx), fav) == nil)
		p := fmt.tprintf("%s/tagged/p.jpg", links)
		testing.expect(t, os.write_entire_file(p, []u8{}) == nil)
		testing.expect(t, os.symlink(tag, fmt.tprintf("%s/tagged/%s", links, CACHE_TAG)) == nil)
		testing.expect(t, slice.equal(names_found({links, fav, p}), []string{"fav.jpg", "p.jpg"}))

		// A folder the walk can pass through but not list: its image
		// argument stays. (As root, the walk lists it anyway.)
		private := fmt.tprintf("%s/private", lib)
		testing.expect(t, os.make_directory(private) == nil)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/x.jpg", private), []u8{}) == nil)
		testing.expect(t, os.chmod(private, os.perm_number(0o311)) == nil)
		defer os.chmod(private, os.perm_number(0o755))
		testing.expect(t, slice.equal(names_found({lib, fmt.tprintf("%s/x.jpg", private)}), []string{"a.jpg", "b.jpg", "x.jpg"}))
	}
}

@(private = "file")
pair :: proc(start: string, files: ..string) -> (out: []string, start_twin: string) {
	names := make([dynamic]Found, context.temp_allocator)
	for f in files do append(&names, Found{name = f})
	start_twin = pair_twins(&names, start)
	list := make([dynamic]string, context.temp_allocator)
	for n in names do append(&list, fmt.tprintf("%s+%s", n.name, n.twin) if n.twin != "" else n.name)
	slice.sort(list[:])
	return list[:], start_twin
}

// RAW+JPEG pairs fold into the JPEG, whatever the case of the names.
@(test)
pairs_raw_with_jpeg :: proc(t: ^testing.T) {
	out, _ := pair("", "DSC1.ARW", "DSC1.JPG", "DSC2.ARW", "img.jpeg", "IMG.dng", "solo.jpg", "x.dng", "x.nef", "x.jpg")
	// x.jpg takes one RAW; the second stays on its own.
	testing.expect(t, slice.equal(out, []string{"DSC1.JPG+DSC1.ARW", "DSC2.ARW", "img.jpeg+IMG.dng", "solo.jpg", "x.jpg+x.dng", "x.nef"}))
}

// A file opened on its own is already in the list: its twin leaves the
// folder's names and comes back to be set on it.
@(test)
pairs_with_start_file :: proc(t: ^testing.T) {
	out, twin := pair("a.jpg", "a.dng", "b.jpg")
	testing.expect(t, slice.equal(out, []string{"b.jpg"}))
	testing.expect_value(t, twin, "a.dng")
	out, twin = pair("a.dng", "a.jpg", "b.jpg")
	testing.expect(t, slice.equal(out, []string{"b.jpg"}))
	testing.expect_value(t, twin, "a.jpg")
	// A second RAW of the same name stays an image of its own, in either order.
	out, twin = pair("a.cr2", "a.jpg", "a.dng")
	testing.expect(t, slice.equal(out, []string{"a.dng"}))
	testing.expect_value(t, twin, "a.jpg")
	out, twin = pair("a.cr2", "a.dng", "a.jpg")
	testing.expect(t, slice.equal(out, []string{"a.dng"}))
	testing.expect_value(t, twin, "a.jpg")
}

// Image arguments in the same folder pair up as a scanned folder does.
@(test)
pairs_file_arguments :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-pair-args-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	testing.expect(t, os.make_directory_all(root) == nil)
	args := make([dynamic]string, context.temp_allocator)
	for f in ([]string{"a.jpg", "a.dng", "b.jpg"}) {
		path := fmt.tprintf("%s/%s", root, f)
		testing.expect(t, os.write_entire_file(path, []u8{}) == nil)
		append(&args, path)
	}
	s: Scanner
	scan_start(&s, args[:], true)
	scan_wait(&s)
	got := make([dynamic]string, context.temp_allocator)
	for e in s.list.entries do append(&got, fmt.tprintf("%s+%s", e.name, e.twin) if e.twin != "" else fmt.tprint(e.name))
	scan_destroy(&s)
	slice.sort(got[:])
	testing.expect(t, slice.equal(got[:], []string{"a.jpg+a.dng", "b.jpg"}))
}
