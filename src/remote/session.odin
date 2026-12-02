package remote

import "core:bufio"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "../cache"
import "../decode"
import "../library"

// Thumbnails and previews of a host's images, made there by `pixe-remote
// serve` (#57) with the same code as local ones. Thumbnails go into the local
// disk cache; previews, sized to the screen for image mode, are handed over
// as JPEG bytes and kept nowhere, as are originals (animated GIFs to play). One session per connection starts with the
// first request: a sender thread keeps up to WINDOW requests in flight,
// previews first, and drops the ones no longer wanted before they go out; the
// receiver thread stores or hands over each answer. Nothing here blocks a
// decode worker.

// Enough to keep a distant link and the host's cores busy, and few enough
// that a fast scroll leaves little stale work on the host.
WINDOW :: 32

// As the cache's thumbnails by default: at screen size the difference from
// 90 doesn't show, and 90 makes previews about a third larger to send.
PREVIEW_QUALITY :: 85

// A request is over: a thumbnail is in the disk cache (err .None), a preview
// or an original is in `data`, it failed, or it was `skipped` because it was
// no longer wanted when its turn came. id, pos, px and raw are as requested;
// seq is what request_original returned.
Result :: struct {
	seq:         int,
	id, pos, px: int,
	preview:     bool,
	original:    bool,
	raw:         bool,
	err:         decode.Error,
	detail:      string, // temporary
	skipped:     bool,
	data:        []u8, // a preview's JPEG or an original's bytes, which the callee takes over (context.allocator)
	meta:        cache.Meta, // a preview's original: size and orientation
}

// Called on a session thread.
Done :: proc(data: rawptr, r: ^Result)

@(private)
Session :: struct {
	cache:    ^cache.Cache, // nil: no thumbnails are asked for
	done:     Done,
	data:     rawptr,

	// Under Conn.mutex.
	cond:     sync.Cond,
	previews: [dynamic]Request, // and originals; not sent yet, oldest first; go before thumbs
	thumbs:   [dynamic]Request,
	sent:     map[int]Request, // by seq
	seq:      int, // the last request's
	lo, hi:   int, // wanted thumbnail positions
	center:   int, // previews further than radius from it (circularly, over count) aren't wanted
	count:    int,
	radius:   int,
	started:  bool,
	failed:   string, // the session couldn't start, or ended: requests fail with this

	serve:    Proc,
	in_w:     ^os.File, // the helper's stdin
	out:      library.Record_Writer, // over in_w, used by the sender only
	receiver: ^thread.Thread,
}

@(private)
Request :: struct {
	seq:         int, // on the wire: an entry can have a thumbnail and a preview out at once
	id, pos, px: int,
	kind:        library.Request_Kind,
	raw:         bool,
	path:        string, // on the host; owned
}

@(private = "file")
result_of :: proc(r: Request) -> Result {
	return {seq = r.seq, id = r.id, pos = r.pos, px = r.px, preview = r.kind == .Preview, original = r.kind == .Original, raw = r.raw}
}

// Where results go; before the first request. Without a cache there is
// nowhere to put thumbnails, and none are asked for.
session_init :: proc(c: ^Conn, ca: ^cache.Cache, done: Done, data: rawptr) {
	c.session.cache, c.session.done, c.session.data = ca, done, data
	c.session.lo, c.session.hi = 0, -1
}

// Asks for the thumbnail of entry `id` at view position `pos`; `path` is its
// list path ("host:/abs/name"). `px` is only echoed back.
request_thumb :: proc(c: ^Conn, id, pos, px: int, path: string) {
	request(c, {id = id, pos = pos, px = px}, path)
}

// Asks for a preview of entry `id` (its RAW file's embedded one with `raw`)
// at view position `pos`, `px` on its long side; `path` is as for
// request_thumb. A negative pos is never dropped.
request_preview :: proc(c: ^Conn, id, pos, px: int, raw: bool, path: string) {
	request(c, {id = id, pos = pos, px = px, kind = .Preview, raw = raw}, path)
}

// Asks for the file of entry `id` itself, at view position `pos`, as for
// request_preview. Returns the seq its Result will carry, to tell it from
// an earlier request's for the same entry.
request_original :: proc(c: ^Conn, id, pos: int, path: string) -> (seq: int) {
	return request(c, {id = id, pos = pos, kind = .Original}, path)
}

@(private = "file")
request :: proc(c: ^Conn, r: Request, path: string) -> (seq: int) {
	s := &c.session
	r := r
	sync.mutex_lock(&c.mutex)
	s.seq += 1
	r.seq = s.seq
	if s.failed != "" || c.cancelled {
		res := result_of(r)
		res.err = .Read
		res.detail = strings.clone(s.failed, context.temp_allocator)
		sync.mutex_unlock(&c.mutex)
		s.done(s.data, &res)
		return r.seq
	}
	if !s.started {
		s.started = true
		s.receiver = thread.create_and_start_with_poly_data(c, receive)
	}
	r.path = strings.clone(path[len(c.host) + 1:])
	append(&s.thumbs if r.kind == .Thumb else &s.previews, r)
	sync.cond_signal(&s.cond)
	sync.mutex_unlock(&c.mutex)
	return r.seq
}

// The view positions still wanted in the grid; thumbnails outside them aren't
// sent.
set_thumb_range :: proc(c: ^Conn, lo, hi: int) {
	sync.guard(&c.mutex)
	c.session.lo, c.session.hi = lo, hi
	sync.cond_signal(&c.session.cond)
}

// The image shown, of `count`; previews further than `radius` from it aren't
// sent.
set_preview_center :: proc(c: ^Conn, center, count, radius: int) {
	sync.guard(&c.mutex)
	c.session.center, c.session.count, c.session.radius = center, count, radius
	sync.cond_signal(&c.session.cond)
}

// Ends the session and waits for its threads, so no more results arrive;
// before the loader and the cache go.
stop_session :: proc(c: ^Conn) {
	c.cancel(c)
	if c.session.receiver != nil {
		thread.join(c.session.receiver)
		thread.destroy(c.session.receiver)
		c.session.receiver = nil
	}
}

@(private)
session_destroy :: proc(c: ^Conn) {
	s := &c.session
	stop_session(c)
	for r in s.previews do delete(r.path)
	for r in s.thumbs do delete(r.path)
	for _, r in s.sent do delete(r.path)
	delete(s.previews)
	delete(s.thumbs)
	delete(s.sent)
	delete(s.failed)
}

// Starts the helper, then reads its answers until it ends.
@(private = "file")
receive :: proc(c: ^Conn) {
	s := &c.session
	if err := start_serve(c); err != "" {
		fail(c, err)
		return
	}

	bufio.writer_init(&s.out.w, os.to_writer(s.in_w), 4096)
	sender := thread.create_and_start_with_poly_data(c, send)
	br: bufio.Reader
	bufio.reader_init(&br, os.to_reader(s.serve.out), 64 * 1024)
	eof := false
	for {
		if _, perr := bufio.reader_peek(&br, 1); perr != nil {
			eof = true
			break
		}
		r, ok := library.read_thumb_result(&br)
		if !ok do break
		sync.mutex_lock(&c.mutex)
		req, found := s.sent[r.id]
		delete_key(&s.sent, r.id)
		sync.cond_signal(&s.cond) // room in the window
		sync.mutex_unlock(&c.mutex)
		if found {
			res := result_of(req)
			res.err, res.detail = decode.Error(r.err), r.detail
			if res.err == .None && req.kind != .Thumb {
				res.data = make([]u8, len(r.jpeg))
				copy(res.data, r.jpeg)
				res.meta = {i32(r.w), i32(r.h), u8(r.orientation)}
			} else if res.err == .None && !cache.thumb_store(s.cache, req.id, {i32(r.w), i32(r.h), u8(r.orientation)}, r.jpeg) {
				res.err, res.detail = .Read, "couldn't save the thumbnail"
			}
			s.done(s.data, &res)
			delete(req.path)
		}
		free_all(context.temp_allocator)
	}
	bufio.reader_destroy(&br)

	// The helper ended: pixe is quitting (cancelled), or the connection broke.
	// Or it sent something this version can't read, and is ended here: it
	// would wait on its stdin for good.
	sync.mutex_lock(&c.mutex)
	cancelled := c.cancelled
	sync.cond_broadcast(&s.cond)
	sync.mutex_unlock(&c.mutex)
	_, msg := finish(c, &s.serve, stop = !eof)
	if !eof do msg = "pixe-remote sent something this version can't read"
	fail(c, "" if cancelled else msg if msg != "" else "the connection to the host ended")
	thread.join(sender)
	thread.destroy(sender)
	bufio.writer_destroy(&s.out.w)
	os.close(s.in_w)
}

// Starts `pixe-remote serve` with s.in_w as its stdin, uploading the helper
// first if the host doesn't have this build, as open does for the scan (a
// pixe of another version may have replaced it since).
@(private = "file")
start_serve :: proc(c: ^Conn) -> string {
	s := &c.session
	for attempt in 0 ..< 2 {
		stdin_r, stdin_w, perr := os.pipe()
		if perr != nil do return "can't make a pipe"
		err := start(c, &s.serve, stdin_r, "serve", "-")
		os.close(stdin_r)
		if err != "" {
			os.close(stdin_w)
			return err
		}
		magic: [len(library.REMOTE_MAGIC)]u8
		n, _ := io.read_full(os.to_reader(s.serve.out), magic[:])
		if string(magic[:n]) == library.REMOTE_MAGIC {
			s.in_w = stdin_w
			return ""
		}
		os.close(stdin_w)
		code, msg := finish(c, &s.serve)
		if code == EXIT_UPLOAD && attempt == 0 {
			if err = upload(c, &s.serve, strings.trim_space(string(magic[:n]))); err != "" do return err
			continue
		}
		return msg if msg != "" else "pixe-remote didn't start"
	}
	return "pixe-remote didn't start after it was uploaded"
}

// Fails every waiting request, and the ones to come, with `msg`; when
// quitting ("" and cancelled), just drops them.
@(private = "file")
fail :: proc(c: ^Conn, msg: string) {
	s := &c.session
	sync.mutex_lock(&c.mutex)
	if s.failed == "" do s.failed = strings.clone(msg if msg != "" else "pixe is quitting")
	reqs := make([dynamic]Request, context.temp_allocator)
	append(&reqs, ..s.previews[:])
	append(&reqs, ..s.thumbs[:])
	for _, r in s.sent do append(&reqs, r)
	clear(&s.previews)
	clear(&s.thumbs)
	clear(&s.sent)
	cancelled := c.cancelled
	sync.cond_broadcast(&s.cond)
	sync.mutex_unlock(&c.mutex)
	for r in reqs {
		if !cancelled {
			res := result_of(r)
			res.err, res.detail = .Read, msg
			s.done(s.data, &res)
		}
		delete(r.path)
	}
}

// Sends queued requests while the window has room, previews first, dropping
// the ones no longer wanted.
@(private = "file")
send :: proc(c: ^Conn) {
	s := &c.session
	dropped := make([dynamic]Request)
	defer delete(dropped)
	for {
		sync.mutex_lock(&c.mutex)
		for !c.cancelled && s.failed == "" && (len(s.previews) + len(s.thumbs) == 0 || len(s.sent) >= WINDOW) {
			sync.cond_wait(&s.cond, &c.mutex)
		}
		if c.cancelled || s.failed != "" {
			sync.mutex_unlock(&c.mutex)
			return
		}
		next: Request
		found := false
		for !found && len(s.previews) + len(s.thumbs) > 0 {
			q := &s.previews if len(s.previews) > 0 else &s.thumbs
			r := q[0]
			ordered_remove(q, 0)
			if wanted(s, r) {
				s.sent[r.seq] = r
				next, found = r, true
			} else {
				append(&dropped, r)
			}
		}
		sync.mutex_unlock(&c.mutex)

		for r in dropped {
			res := result_of(r)
			res.skipped = true
			s.done(s.data, &res)
			delete(r.path)
		}
		clear(&dropped)
		if found {
			// The cache's settings make a thumbnail its file; a preview's
			// size is pixe's screen.
			px, quality: int
			switch next.kind {
			case .Thumb:
				px, quality = s.cache.opts.thumb_px, s.cache.opts.quality
			case .Preview:
				px, quality = next.px, PREVIEW_QUALITY
			case .Original:
			}
			// A failed write means the helper is gone; the receiver sees
			// the end of its output and fails what's left.
			library.write_thumb_request(&s.out, next.seq, next.path, px, quality, next.kind)
			if s.out.err != nil do return
		}
	}
}

// Under Conn.mutex.
@(private = "file")
wanted :: proc(s: ^Session, r: Request) -> bool {
	if r.kind == .Thumb do return r.pos >= s.lo && r.pos <= s.hi
	if r.pos < 0 || s.radius <= 0 || s.count == 0 do return true
	d := ((r.pos - s.center) % s.count + s.count) % s.count
	return min(d, s.count - d) <= s.radius
}
