package library

import "base:runtime"
import "core:bufio"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private = "file")
test_out: Record_Writer

@(private = "file")
test_buf: bytes.Buffer

@(private = "file")
test_in: bytes.Reader

// What pixe-remote sends reads back as the list a local scan makes, with the
// folders under host: (#57). A stream cut short is an error.
@(test)
remote_records_round_trip :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator() // see names_found
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-remote-test", base)
	_ = os.remove_all(root)
	defer os.remove_all(root)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/a/b", root)) == nil)
	for f in ([]string{"x.jpg", "a/y.JPG", "a/y.dng", "a/b/z.jpeg", "a/notes.txt"}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", root, f), []u8{1, 2, 3}) == nil)
	}

	// The helper's side.
	buf := &test_buf
	defer bytes.buffer_destroy(buf)
	bufio.writer_init(&test_out.w, bytes.buffer_to_stream(buf))
	defer bufio.writer_destroy(&test_out.w)
	write_root(&test_out, root)
	h: Scanner
	h.on_folder = proc(dir: string, names: []Found) {write_folder(&test_out, dir, names)}
	scan_start(&h, {root}, true)
	scan_wait(&h)
	hp := scan_progress(&h)
	write_progress(&test_out, hp, true)
	testing.expect_value(t, len(h.list.entries), 0) // all of it went out
	scan_destroy(&h)

	read :: proc(data: []u8) -> (paths: []string, opened: string, p: Progress) {
		bytes.reader_init(&test_in, data)
		r := Remote{host = "host"}
		r.open = proc(r: ^Remote, flags: []string) -> (io.Reader, string) {return bytes.reader_to_stream(&test_in), ""}
		r.close = proc(r: ^Remote, stop: bool) -> string {return ""}
		r.cancel = proc(r: ^Remote) {}
		s: Scanner
		scan_start(&s, nil, true, remotes = []^Remote{&r})
		scan_wait(&s)
		p = scan_progress(&s, context.temp_allocator)
		out := make([dynamic]string, context.temp_allocator)
		for e, id in s.list.entries {
			if !is_remote(&s.list, id) do continue
			append(&out, fmt.tprintf("%s/%s|%s|%d", s.list.dirs[e.dir], e.name, e.twin, e.size))
		}
		opened = strings.clone(r.root, context.temp_allocator)
		delete(r.root)
		delete(r.err)
		scan_destroy(&s)
		slice.sort(out[:])
		return out[:], opened, p
	}

	paths, opened, p := read(bytes.buffer_to_bytes(buf))
	want := []string {
		fmt.tprintf("host:%s/a/b/z.jpeg||3", root),
		fmt.tprintf("host:%s/a/y.JPG|y.dng|3", root),
		fmt.tprintf("host:%s/x.jpg||3", root),
	}
	testing.expectf(t, slice.equal(paths, want), "got %v", paths)
	testing.expect_value(t, opened, fmt.tprintf("host:%s", root))
	testing.expect_value(t, p.dirs, hp.dirs)
	testing.expect_value(t, p.files, hp.files)
	testing.expect_value(t, len(p.remote_errors), 0)

	_, _, p = read(bytes.buffer_to_bytes(buf)[:bytes.buffer_length(buf) / 2])
	testing.expect_value(t, len(p.remote_errors), 1)
}

// Thumbnail, preview and original requests read back as sent, each as its own kind.
@(test)
thumb_requests_round_trip :: proc(t: ^testing.T) {
	// Its own buffers: tests run at the same time.
	buf: bytes.Buffer
	defer bytes.buffer_destroy(&buf)
	out: Record_Writer
	bufio.writer_init(&out.w, bytes.buffer_to_stream(&buf))
	defer bufio.writer_destroy(&out.w)
	write_thumb_request(&out, 7, "/a/x.jpg", 400, 85)
	write_thumb_request(&out, 8, "/a/y.dng", 3024, 90, .Preview)
	write_thumb_request(&out, 9, "/a/z.gif", 0, 0, .Original)

	in_: bytes.Reader
	bytes.reader_init(&in_, bytes.buffer_to_bytes(&buf))
	br: bufio.Reader
	bufio.reader_init(&br, bytes.reader_to_stream(&in_))
	defer bufio.reader_destroy(&br)
	id, path, px, quality, kind, ok := read_thumb_request(&br)
	testing.expect(t, ok && id == 7 && path == "/a/x.jpg" && px == 400 && quality == 85 && kind == .Thumb)
	id, path, px, quality, kind, ok = read_thumb_request(&br)
	testing.expect(t, ok && id == 8 && path == "/a/y.dng" && px == 3024 && quality == 90 && kind == .Preview)
	id, path, px, quality, kind, ok = read_thumb_request(&br)
	testing.expect(t, ok && id == 9 && path == "/a/z.gif" && kind == .Original)
	_, _, _, _, _, ok = read_thumb_request(&br)
	testing.expect(t, !ok)
}

// The helper's scanner reads back the options pixe's scanner was given.
@(test)
scan_flags_round_trip :: proc(t: ^testing.T) {
	for i in 0 ..< 32 {
		s := Scanner{hidden = i & 1 != 0, no_skip = i & 2 != 0, recursive = i & 4 != 0, min_size = 20 << 10 if i & 8 != 0 else 0, skip_kinds = ~Kinds{.Jpeg} if i & 16 != 0 else {}}
		got := Scanner{recursive = true}
		for f in scan_flags(&s) do testing.expect(t, parse_scan_flag(f, &got))
		testing.expect(t, got.hidden == s.hidden && got.no_skip == s.no_skip && got.recursive == s.recursive && got.min_size == s.min_size && got.skip_kinds == s.skip_kinds)
	}
	got: Scanner
	testing.expect(t, !parse_scan_flag("--bogus", &got))
	testing.expect(t, !parse_scan_flag("--min-size=x", &got))
	testing.expect(t, !parse_scan_flag("--no-ext=mp4", &got))
}

@(test)
parse_size_units :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		n:    i64,
		ok:   bool,
	}
	for c in ([]Case{{"0", 0, true}, {"500", 500, true}, {"20k", 20 << 10, true}, {"2M", 2 << 20, true},
		{"", 0, false}, {"k", 0, false}, {"-1", 0, false}, {"1g", 0, false}, {"1.5k", 0, false}, {"9000000000000000m", 0, false}}) {
		n, ok := parse_size(c.text)
		testing.expectf(t, ok == c.ok && (!ok || n == c.n), "%q: got %d %v", c.text, n, ok)
	}
}
