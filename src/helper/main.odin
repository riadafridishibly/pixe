// pixe-remote: what `pixe host:path` runs on the host over ssh (#57). Built
// for Linux and linked statically against musl (build.sh), so it runs
// whatever libc the host has. src/remote uploads it and starts it.
//
//   pixe-remote scan <folder, hex-encoded> [--hidden] [--no-skip] [--no-recursive] [--min-size=N] [--no-ext=LIST]
//
// writes REMOTE_MAGIC, then the scan records in src/library/remote.odin. The
// folder is hex-encoded so no shell between here and pixe has to quote it.
// Exits with 3 when the folder can't be listed.
//
//   pixe-remote serve -
//
// writes REMOTE_MAGIC, then reads thumbnail, preview and original requests
// from stdin and answers each as soon as one of its workers has made it,
// until stdin ends. Previews and originals go first: they are for the image
// on pixe's screen.
//
//   pixe-remote trash|delete <file, hex-encoded>
//
// writes REMOTE_MAGIC, then moves the file to the freedesktop.org Trash
// (trash.odin), or deletes it. Exits with 1, saying why on stderr, when it
// can't.
package helper

import "core:bufio"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../cache"
import "../decode"
import "../library"

PROGRESS_INTERVAL :: 250 * time.Millisecond
MAX_WORKERS :: 16

out: library.Record_Writer

main :: proc() {
	if len(os.args) >= 3 && os.args[1] == "scan" do scan(os.args[2], os.args[3:])
	if len(os.args) == 3 && os.args[1] == "serve" do serve()
	if len(os.args) == 3 && (os.args[1] == "trash" || os.args[1] == "delete") do remove(os.args[1], os.args[2])
	usage()
}

usage :: proc() -> ! {
	fmt.eprintln("usage: pixe-remote scan <folder, hex-encoded> [--hidden] [--no-skip] [--no-recursive] [--min-size=N] [--no-ext=LIST] | serve - | trash|delete <file, hex-encoded>")
	os.exit(2)
}

scan :: proc(arg: string, flags: []string) -> ! {
	s := library.Scanner{recursive = true}
	for f in flags do if !library.parse_scan_flag(f, &s) do usage()
	raw, herr := hex.decode(transmute([]u8)arg)
	if herr != nil {
		fmt.eprintln("pixe-remote: bad folder argument")
		os.exit(2)
	}
	root := string(raw)
	// The shell that would expand ~ never sees the path.
	if root == "~" || strings.has_prefix(root, "~/") {
		root = strings.concatenate({os.get_env("HOME", context.allocator), root[1:]})
	}
	abs, err := os.get_absolute_path(root, context.allocator)
	if err != nil || !os.is_directory(abs) {
		fmt.eprintfln("%s: %s", root, "not a folder" if os.exists(abs) else "no such folder")
		os.exit(3)
	}

	bufio.writer_init(&out.w, os.to_writer(os.stdout), 64 * 1024)
	bufio.writer_write_string(&out.w, library.REMOTE_MAGIC)
	library.write_root(&out, abs)

	s.on_folder = proc(dir: string, names: []library.Found) {library.write_folder(&out, dir, names)}
	library.scan_start(&s, {abs}, s.recursive)
	for !library.scan_done(&s) && out.err == nil {
		time.sleep(PROGRESS_INTERVAL)
		library.write_progress(&out, library.scan_progress(&s), false)
		free_all(context.temp_allocator)
	}
	if out.err != nil do os.exit(1) // pixe went away
	library.scan_wait(&s)
	library.write_progress(&out, library.scan_progress(&s), true)
	os.exit(0 if out.err == nil else 1)
}

remove :: proc(mode, arg: string) -> ! {
	raw, herr := hex.decode(transmute([]u8)arg)
	if herr != nil {
		fmt.eprintln("pixe-remote: bad file argument")
		os.exit(2)
	}
	path := string(raw)
	os.write_string(os.stdout, library.REMOTE_MAGIC)
	err: string
	if mode == "trash" {
		err = trash(path)
	} else if rerr := os.remove(path); rerr != nil {
		err = os.error_string(rerr)
	}
	if err == "" do os.exit(0)
	fmt.eprintln(err)
	os.exit(1)
}

Request :: struct {
	id:          int,
	path:        string, // owned
	px, quality: int,
	kind:        library.Request_Kind,
}

// Requests not started yet, oldest first: pixe sends the ones nearest the
// view first and only a window of them at a time.
queue: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	previews: [dynamic]Request,
	thumbs:   [dynamic]Request,
	closed:   bool, // stdin ended: pixe is gone or done
}

serve :: proc() -> ! {
	bufio.writer_init(&out.w, os.to_writer(os.stdout), 64 * 1024)
	bufio.writer_write_string(&out.w, library.REMOTE_MAGIC)
	bufio.writer_flush(&out.w)

	workers := make([]^thread.Thread, clamp(os.get_processor_core_count(), 1, MAX_WORKERS))
	for &w in workers do w = thread.create_and_start(make_thumbs)

	br: bufio.Reader
	bufio.reader_init(&br, os.to_reader(os.stdin), 64 * 1024)
	for {
		id, path, px, quality, kind, ok := library.read_thumb_request(&br)
		if !ok do break
		sync.guard(&queue.mutex)
		append(&queue.thumbs if kind == .Thumb else &queue.previews, Request{id, strings.clone(path), px, quality, kind})
		sync.cond_signal(&queue.cond)
		free_all(context.temp_allocator)
	}
	// What's left isn't wanted any more.
	sync.mutex_lock(&queue.mutex)
	queue.closed = true
	sync.cond_broadcast(&queue.cond)
	sync.mutex_unlock(&queue.mutex)
	for w in workers do thread.join(w)
	os.exit(0)
}

make_thumbs :: proc() {
	for {
		sync.mutex_lock(&queue.mutex)
		for len(queue.previews) == 0 && len(queue.thumbs) == 0 && !queue.closed do sync.cond_wait(&queue.cond, &queue.mutex)
		if queue.closed {
			sync.mutex_unlock(&queue.mutex)
			return
		}
		items := &queue.previews if len(queue.previews) > 0 else &queue.thumbs
		req := items[0]
		ordered_remove(items, 0)
		sync.mutex_unlock(&queue.mutex)

		t: cache.Made_Thumb
		err: decode.Error
		detail: string
		switch req.kind {
		case .Thumb:
			t, err, detail = cache.thumb_from_file(req.path, req.px, req.quality)
		case .Preview:
			t, err, detail = cache.preview_from_file(req.path, req.px, req.quality)
		case .Original:
			rerr: os.Error
			t.jpeg, rerr = os.read_entire_file(req.path, context.allocator)
			if rerr != nil {
				err, detail = .Read, strings.clone(os.error_string(rerr))
			} else if len(t.jpeg) > library.MAX_RECORD_STR {
				err = .Too_Large // pixe would refuse the record and the session with it
			}
		}
		if err == .None && t.jpeg == nil do err, detail = .Decode, strings.clone("couldn't compress the image")
		library.write_thumb_result(&out, {
			id = req.id,
			err = int(err),
			detail = detail,
			w = int(t.meta.w),
			h = int(t.meta.h),
			orientation = int(t.meta.orientation),
			jpeg = t.jpeg if err == .None else nil,
		})
		cache.made_thumb_destroy(&t)
		delete(detail)
		delete(req.path)
		free_all(context.temp_allocator)
		if out.err != nil do os.exit(1) // pixe went away
	}
}
