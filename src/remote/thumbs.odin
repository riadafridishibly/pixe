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

// Thumbnails of a host's images, made there by `pixe-remote serve` (#57)
// with the same code as local ones, and stored in the local disk cache. One
// session per connection starts with the first request: a sender thread
// keeps up to THUMB_WINDOW requests in flight, oldest first, and drops the
// ones that left the wanted range before they went out; the receiver thread
// stores each answer and reports it. Nothing here blocks a decode worker.

// Enough to keep a distant link and the host's cores busy, and few enough
// that a fast scroll leaves little stale work on the host.
THUMB_WINDOW :: 32

// Called on a session thread when a request is over: its thumbnail is in the
// disk cache (err .None), it failed, or it was `skipped` for leaving the
// wanted range before it was sent. `pos` and `px` are as requested.
Thumb_Done :: proc(data: rawptr, id, pos, px: int, err: decode.Error, detail: string, skipped: bool)

@(private)
Thumbs :: struct {
	cache:     ^cache.Cache,
	done:      Thumb_Done,
	data:      rawptr,

	// Under Conn.mutex.
	cond:      sync.Cond,
	queue:     [dynamic]Thumb_Request, // not sent yet, oldest first
	sent:      map[int]Thumb_Request, // by id
	lo, hi:    int, // wanted positions
	started:   bool,
	failed:    string, // the session couldn't start, or ended: requests fail with this

	serve:     Proc,
	in_w:      ^os.File, // the helper's stdin
	out:       library.Record_Writer, // over in_w, used by the sender only
	receiver:  ^thread.Thread,
}

@(private)
Thumb_Request :: struct {
	id, pos, px: int,
	path:        string, // on the host; owned
}

// Where finished thumbnails go; before the first request. Without a cache
// there is nowhere to put them, and none are requested.
thumbs_init :: proc(c: ^Conn, ca: ^cache.Cache, done: Thumb_Done, data: rawptr) {
	c.thumbs.cache, c.thumbs.done, c.thumbs.data = ca, done, data
	c.thumbs.lo, c.thumbs.hi = 0, -1
}

// Asks for the thumbnail of entry `id` at view position `pos`; `path` is its
// list path ("host:/abs/name"). `px` is only echoed back.
request_thumb :: proc(c: ^Conn, id, pos, px: int, path: string) {
	t := &c.thumbs
	sync.mutex_lock(&c.mutex)
	if t.failed != "" || c.cancelled {
		failed := strings.clone(t.failed, context.temp_allocator)
		sync.mutex_unlock(&c.mutex)
		t.done(t.data, id, pos, px, .Read, failed, false)
		return
	}
	if !t.started {
		t.started = true
		t.receiver = thread.create_and_start_with_poly_data(c, receive)
	}
	append(&t.queue, Thumb_Request{id, pos, px, strings.clone(path[len(c.host) + 1:])})
	sync.cond_signal(&t.cond)
	sync.mutex_unlock(&c.mutex)
}

// The view positions still wanted; requests outside them aren't sent.
set_thumb_range :: proc(c: ^Conn, lo, hi: int) {
	sync.guard(&c.mutex)
	c.thumbs.lo, c.thumbs.hi = lo, hi
	sync.cond_signal(&c.thumbs.cond)
}

// Ends the session and waits for its threads, so no more results arrive;
// before the loader and the cache go.
stop_thumbs :: proc(c: ^Conn) {
	c.cancel(c)
	if c.thumbs.receiver != nil {
		thread.join(c.thumbs.receiver)
		thread.destroy(c.thumbs.receiver)
		c.thumbs.receiver = nil
	}
}

@(private)
thumbs_destroy :: proc(c: ^Conn) {
	stop_thumbs(c)
	for r in c.thumbs.queue do delete(r.path)
	for _, r in c.thumbs.sent do delete(r.path)
	delete(c.thumbs.queue)
	delete(c.thumbs.sent)
	delete(c.thumbs.failed)
}

// Starts the helper, then reads its answers until it ends.
@(private = "file")
receive :: proc(c: ^Conn) {
	t := &c.thumbs
	err := ""
	sender: ^thread.Thread
	stdin_r, stdin_w, perr := os.pipe()
	if perr != nil {
		err = "can't make a pipe"
	} else {
		err = start(c, &t.serve, stdin_r, "serve", "-")
		os.close(stdin_r)
		if err != "" do os.close(stdin_w)
	}
	if err == "" {
		t.in_w = stdin_w
		magic: [len(library.REMOTE_MAGIC)]u8
		n, _ := io.read_full(os.to_reader(t.serve.out), magic[:])
		if string(magic[:n]) != library.REMOTE_MAGIC {
			os.close(t.in_w)
			_, err = finish(c, &t.serve)
			if err == "" do err = "pixe-remote didn't start"
		}
	}
	if err != "" {
		fail(c, err)
		return
	}

	bufio.writer_init(&t.out.w, os.to_writer(t.in_w), 4096)
	sender = thread.create_and_start_with_poly_data(c, send)
	br: bufio.Reader
	bufio.reader_init(&br, os.to_reader(t.serve.out), 64 * 1024)
	for {
		r, ok := library.read_thumb_result(&br)
		if !ok do break
		sync.mutex_lock(&c.mutex)
		req, found := t.sent[r.id]
		delete_key(&t.sent, r.id)
		sync.cond_signal(&t.cond) // room in the window
		sync.mutex_unlock(&c.mutex)
		if found {
			derr := decode.Error(r.err)
			detail := r.detail
			if derr == .None && !cache.thumb_store(t.cache, req.id, {i32(r.w), i32(r.h), u8(r.orientation)}, r.jpeg) {
				derr, detail = .Read, "couldn't save the thumbnail"
			}
			t.done(t.data, req.id, req.pos, req.px, derr, detail, false)
			delete(req.path)
		}
		free_all(context.temp_allocator)
	}
	bufio.reader_destroy(&br)

	// The helper ended: pixe is quitting (cancelled), or the connection broke.
	sync.mutex_lock(&c.mutex)
	cancelled := c.cancelled
	sync.cond_broadcast(&t.cond)
	sync.mutex_unlock(&c.mutex)
	_, msg := finish(c, &t.serve)
	fail(c, "" if cancelled else msg if msg != "" else "the connection to the host ended")
	thread.join(sender)
	thread.destroy(sender)
	bufio.writer_destroy(&t.out.w)
	os.close(t.in_w)
}

// Fails every waiting request, and the ones to come, with `msg`; when
// quitting ("" and cancelled), just drops them.
@(private = "file")
fail :: proc(c: ^Conn, msg: string) {
	t := &c.thumbs
	sync.mutex_lock(&c.mutex)
	if t.failed == "" do t.failed = strings.clone(msg if msg != "" else "pixe is quitting")
	reqs := make([dynamic]Thumb_Request, context.temp_allocator)
	append(&reqs, ..t.queue[:])
	for _, r in t.sent do append(&reqs, r)
	clear(&t.queue)
	clear(&t.sent)
	cancelled := c.cancelled
	sync.cond_broadcast(&t.cond)
	sync.mutex_unlock(&c.mutex)
	for r in reqs {
		if !cancelled do t.done(t.data, r.id, r.pos, r.px, .Read, msg, false)
		delete(r.path)
	}
}

// Sends queued requests while the window has room, dropping the ones that
// left the wanted range.
@(private = "file")
send :: proc(c: ^Conn) {
	t := &c.thumbs
	quality := t.cache.opts.quality
	thumb_px := t.cache.opts.thumb_px
	dropped := make([dynamic]Thumb_Request)
	defer delete(dropped)
	for {
		sync.mutex_lock(&c.mutex)
		for !c.cancelled && t.failed == "" && (len(t.queue) == 0 || len(t.sent) >= THUMB_WINDOW) {
			sync.cond_wait(&t.cond, &c.mutex)
		}
		if c.cancelled || t.failed != "" {
			sync.mutex_unlock(&c.mutex)
			return
		}
		next: Thumb_Request
		found := false
		for len(t.queue) > 0 && !found {
			r := t.queue[0]
			ordered_remove(&t.queue, 0)
			if r.pos >= t.lo && r.pos <= t.hi {
				t.sent[r.id] = r
				next, found = r, true
			} else {
				append(&dropped, r)
			}
		}
		sync.mutex_unlock(&c.mutex)

		for r in dropped {
			t.done(t.data, r.id, r.pos, r.px, .None, "", true)
			delete(r.path)
		}
		clear(&dropped)
		if found {
			// A failed write means the helper is gone; the receiver sees
			// the end of its output and fails what's left.
			library.write_thumb_request(&t.out, next.id, next.path, thumb_px, quality)
			if t.out.err != nil do return
		}
	}
}
