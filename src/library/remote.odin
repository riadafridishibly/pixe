package library

import "core:bufio"
import "core:encoding/endian"
import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"
import "core:sync"

// A folder on another machine (#57). pixe-remote (src/helper) walks it there
// with this same scanner and streams back a record per folder with images;
// the root's reader thread adds them to the list as they arrive. src/remote
// supplies the connection.
Remote :: struct {
	host:   string, // list folders under the root are "host:/abs/path"
	// On the reader thread: starts the helper with `flags` after the folder
	// (from scan_flags) and returns its output, which begins after
	// REMOTE_MAGIC; or an error to show.
	open:   proc(r: ^Remote, flags: []string) -> (out: io.Reader, err: string),
	// After a successful open: waits for the helper to exit, ending it first
	// with `stop` (the stream wasn't read to the end); the error to show, or
	// "". Thumbnails and previews from the host carry on.
	close:  proc(r: ^Remote, stop: bool) -> (err: string),
	// From another thread, when pixe is quitting: stops the helper so a
	// blocked read returns, and everything else on the connection.
	cancel: proc(r: ^Remote),

	// Filled in by the scanner, under its mutex.
	root:   string, // the opened folder as the list stores it, "host:/abs/path"; "" if the host never said
	err:    string, // why the root couldn't be listed (to the end)
	last:   Remote_Counts, // the helper's latest counts
}

// The longest string a record may carry, such as an original file; a longer
// one ends the stream.
MAX_RECORD_STR :: 64 << 20

// The helper's first bytes. The number changes with the record format, and
// is part of the build hash that names the helper on the host anyway.
REMOTE_MAGIC :: "pixe-remote 5\n"

Remote_Counts :: struct {
	dirs, files, errors: int,
}

// Record tags. Integers are little-endian u64, strings a u32 length and the
// bytes.
@(private)
Record :: enum u8 {
	Root     = 'R', // the folder being walked, absolute; sent first
	Folder   = 'F', // path, count, then per image: name, twin, size, mtime
	Progress = 'P', // dirs, files, errors, current folder
	End      = 'E', // dirs, files, errors; the walk is over
	Thumb    = 'T', // pixe to helper: id, path, short side px, quality
	Preview  = 'V', // pixe to helper: id, path, long side px, quality
	Original = 'O', // pixe to helper: id, path, 0, 0
	Made     = 'M', // helper to pixe, for any of them: id, error, detail, w, h, orientation, jpeg
}

// What pixe asks the helper for: a thumbnail for the disk cache, a preview
// for image mode, or the file itself (an animated GIF to play).
Request_Kind :: enum u8 {
	Thumb,
	Preview,
	Original,
}

// A thumbnail or preview from pixe-remote: cache.thumb_from_file's or
// preview_from_file's result on the host; or an original file. `err` is a decode.Error, which this
// package doesn't know.
Thumb_Result :: struct {
	id:             int,
	err:            int,
	detail:         string,
	w, h:           int, // the original's, before orientation; 0 for an original
	orientation:    int,
	jpeg:           []u8, // the cache file, the preview, or the original's bytes; empty on error
}

@(private = "file")
REQUEST_RECORDS := [Request_Kind]Record {
	.Thumb    = .Thumb,
	.Preview  = .Preview,
	.Original = .Original,
}

// px and quality are 0 for an original.
write_thumb_request :: proc(rw: ^Record_Writer, id: int, path: string, px, quality: int, kind := Request_Kind.Thumb) {
	sync.guard(&rw.mutex)
	put_u8(rw, u8(REQUEST_RECORDS[kind]))
	put_int(rw, id)
	put_str(rw, path)
	put_int(rw, px)
	put_int(rw, quality)
	if err := bufio.writer_flush(&rw.w); err != nil && rw.err == nil do rw.err = err
}

write_thumb_result :: proc(rw: ^Record_Writer, t: Thumb_Result) {
	sync.guard(&rw.mutex)
	put_u8(rw, u8(Record.Made))
	put_int(rw, t.id)
	put_int(rw, t.err)
	put_str(rw, t.detail)
	put_int(rw, t.w)
	put_int(rw, t.h)
	put_int(rw, t.orientation)
	put_str(rw, string(t.jpeg))
	if err := bufio.writer_flush(&rw.w); err != nil && rw.err == nil do rw.err = err
}

// The next request; the path is in the temp allocator. ok is false at the
// end of the stream or on anything else.
read_thumb_request :: proc(br: ^bufio.Reader) -> (id: int, path: string, px, quality: int, kind: Request_Kind, ok: bool) {
	tag, err := bufio.reader_read_byte(br)
	if err != nil do return
	for r, k in REQUEST_RECORDS do if Record(tag) == r do kind, ok = k, true
	if !ok do return
	id = get_int(br, &ok)
	path = get_str(br, &ok)
	px = get_int(br, &ok)
	quality = get_int(br, &ok)
	return
}

// The next result; detail and jpeg are in the temp allocator.
read_thumb_result :: proc(br: ^bufio.Reader) -> (t: Thumb_Result, ok: bool) {
	tag, err := bufio.reader_read_byte(br)
	if err != nil || Record(tag) != .Made do return
	ok = true
	t.id = get_int(br, &ok)
	t.err = get_int(br, &ok)
	t.detail = get_str(br, &ok)
	t.w = get_int(br, &ok)
	t.h = get_int(br, &ok)
	t.orientation = get_int(br, &ok)
	t.jpeg = transmute([]u8)get_str(br, &ok)
	return
}

// Helper side: the writer is shared by the workers, so each record goes out
// whole under the mutex.
Record_Writer :: struct {
	mutex: sync.Mutex,
	w:     bufio.Writer,
	err:   io.Error,
}

write_root :: proc(rw: ^Record_Writer, dir: string) {
	sync.guard(&rw.mutex)
	put_u8(rw, u8(Record.Root))
	put_str(rw, clean_dir(dir))
}

write_folder :: proc(rw: ^Record_Writer, dir: string, names: []Found) {
	sync.guard(&rw.mutex)
	put_u8(rw, u8(Record.Folder))
	put_str(rw, dir)
	put_int(rw, len(names))
	for n in names {
		put_str(rw, n.name)
		put_str(rw, n.twin)
		put_int(rw, int(n.stat.size))
		put_int(rw, int(n.stat.mtime))
	}
}

write_progress :: proc(rw: ^Record_Writer, p: Progress, end: bool) {
	sync.guard(&rw.mutex)
	put_u8(rw, u8(Record.End if end else Record.Progress))
	put_int(rw, p.dirs)
	put_int(rw, p.files)
	put_int(rw, p.errors)
	if !end do put_str(rw, p.current)
	if err := bufio.writer_flush(&rw.w); err != nil && rw.err == nil do rw.err = err
}

@(private = "file")
put_u8 :: proc(rw: ^Record_Writer, b: u8) {
	if err := bufio.writer_write_byte(&rw.w, b); err != nil && rw.err == nil do rw.err = err
}

@(private = "file")
put_int :: proc(rw: ^Record_Writer, v: int) {
	buf: [8]u8
	endian.unchecked_put_u64le(buf[:], u64(v))
	if _, err := bufio.writer_write(&rw.w, buf[:]); err != nil && rw.err == nil do rw.err = err
}

@(private = "file")
put_str :: proc(rw: ^Record_Writer, s: string) {
	buf: [4]u8
	endian.unchecked_put_u32le(buf[:], u32(len(s)))
	if _, err := bufio.writer_write(&rw.w, buf[:]); err != nil && rw.err == nil do rw.err = err
	if _, err := bufio.writer_write_string(&rw.w, s); err != nil && rw.err == nil do rw.err = err
}

// The scan's options as `pixe-remote scan` flags, which parse_scan_flag reads
// back on the host. ssh hands them to the host's shell, so they stay plain
// words.
scan_flags :: proc(s: ^Scanner, allocator := context.temp_allocator) -> []string {
	flags := make([dynamic]string, allocator)
	if s.hidden do append(&flags, "--hidden")
	if s.no_skip do append(&flags, "--no-skip")
	if !s.recursive do append(&flags, "--no-recursive")
	if s.min_size > 0 do append(&flags, fmt.aprintf("--min-size=%d", s.min_size, allocator = allocator))
	if s.skip_kinds != {} do append(&flags, strings.concatenate({"--no-ext=", format_kinds(s.skip_kinds)}, allocator))
	return flags[:]
}

// Sets in `s` what one of scan_flags' flags says; false for one it doesn't
// know.
parse_scan_flag :: proc(flag: string, s: ^Scanner) -> bool {
	if strings.has_prefix(flag, "--min-size=") {
		n, ok := parse_size(flag[len("--min-size="):])
		if ok do s.min_size = n
		return ok
	}
	if strings.has_prefix(flag, "--no-ext=") {
		kinds, ok := parse_kinds(flag[len("--no-ext="):])
		if ok do s.skip_kinds = kinds
		return ok
	}
	switch flag {
	case "--hidden":
		s.hidden = true
	case "--no-skip":
		s.no_skip = true
	case "--no-recursive":
		s.recursive = false
	case:
		return false
	}
	return true
}

// A byte count, with an optional k or m suffix (1024, 1024²): "500", "20k",
// "1m". False for anything else, or a negative count.
parse_size :: proc(text: string) -> (n: i64, ok: bool) {
	digits, unit := text, i64(1)
	if len(text) > 0 {
		switch text[len(text) - 1] {
		case 'k', 'K':
			digits, unit = text[:len(text) - 1], 1 << 10
		case 'm', 'M':
			digits, unit = text[:len(text) - 1], 1 << 20
		}
	}
	n, ok = strconv.parse_i64_of_base(digits, 10)
	if !ok || n < 0 || n > max(i64) / unit do return 0, false
	return n * unit, true
}

// Client side, on the root's own thread: reads the helper's records into the
// list until the stream ends.
@(private)
read_remote :: proc(s: ^Scanner, r: ^Remote) {
	out, err := r.open(r, scan_flags(s))
	opened, ended, eof := err == "", false, false
	if opened {
		br: bufio.Reader
		bufio.reader_init(&br, out, 64 * 1024)
		defer bufio.reader_destroy(&br)
		names: [dynamic]Found
		defer delete(names)
		for !sync.atomic_load(&s.cancel) && !ended {
			tag, rerr := bufio.reader_read_byte(&br)
			if rerr != nil {
				eof = true
				break
			}
			ok := true
			#partial switch Record(tag) {
			case .Root:
				dir := get_str(&br, &ok)
				if !ok do break
				sync.guard(&s.mutex)
				delete(r.root)
				r.root = strings.concatenate({r.host, ":", dir})
			case .Folder:
				dir := get_str(&br, &ok)
				clear(&names)
				count := get_int(&br, &ok)
				for _ in 0 ..< count {
					if !ok do break
					n := Found{name = get_str(&br, &ok), twin = get_str(&br, &ok)}
					n.stat = {i64(get_int(&br, &ok)), i64(get_int(&br, &ok))}
					append(&names, n)
				}
				if !ok do break
				sync.guard(&s.mutex)
				id := list_add_dir(&s.list, strings.concatenate({r.host, ":", dir}, context.temp_allocator), r)
				for n in names do list_add(&s.list, id, n.name, n.stat, n.twin)
				s.recent[s.nrecent % RECENT] = {id, len(names)}
				s.nrecent += 1
			case .Progress, .End:
				c := Remote_Counts{get_int(&br, &ok), get_int(&br, &ok), get_int(&br, &ok)}
				current := get_str(&br, &ok) if Record(tag) == .Progress else ""
				if !ok do break
				sync.guard(&s.mutex)
				s.dirs_read += c.dirs - r.last.dirs
				s.files += c.files - r.last.files
				s.errors += c.errors - r.last.errors
				r.last = c
				if current != "" {
					cur := strings.concatenate({r.host, ":", current}, context.temp_allocator)
					resize(&s.current, len(cur))
					copy(s.current[:], cur)
				}
				ended = Record(tag) == .End
			case:
				err = "pixe-remote sent something this version can't read"
			}
			free_all(context.temp_allocator)
			if !ok || err != "" do break
		}
	}
	if opened {
		// Stopped reading before the end of the stream: the helper may still
		// be writing, and wouldn't exit while its output isn't read. Ending
		// it makes ssh's own message meaningless.
		stop := !ended && !eof
		cerr := r.close(r, stop)
		if err == "" && !ended do err = cerr if cerr != "" && !stop else "the connection ended before the walk was over"
	}
	if sync.atomic_load(&s.cancel) do return
	if err != "" {
		sync.guard(&s.mutex)
		r.err = strings.clone(err)
	}
}

// Reads past the end leave `ok` false and give zeros.
@(private = "file")
get_int :: proc(br: ^bufio.Reader, ok: ^bool) -> int {
	buf: [8]u8
	if !ok^ do return 0
	if _, err := io.read_full(bufio.reader_to_stream(br), buf[:]); err != nil {
		ok^ = false
		return 0
	}
	return int(endian.unchecked_get_u64le(buf[:]))
}

// In the temp allocator.
@(private = "file")
get_str :: proc(br: ^bufio.Reader, ok: ^bool) -> string {
	buf: [4]u8
	if !ok^ do return ""
	if _, err := io.read_full(bufio.reader_to_stream(br), buf[:]); err != nil {
		ok^ = false
		return ""
	}
	n := int(endian.unchecked_get_u32le(buf[:]))
	if n > MAX_RECORD_STR {
		ok^ = false
		return ""
	}
	s := make([]u8, n, context.temp_allocator)
	if _, err := io.read_full(bufio.reader_to_stream(br), s); err != nil {
		ok^ = false
		return ""
	}
	return string(s)
}
