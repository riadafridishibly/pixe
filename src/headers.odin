package main

import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"
import "cache"
import "decode"
import "gfx"
import "library"
import SDL "vendor:sdl3"

// Reads each image's size from its JPEG header in the background, so the
// grid has every row's final shape before it scrolls into view. Positions
// are split into chunks; a worker always takes the unread chunk nearest
// `center` (the top of the view, or the open image), so the area being
// looked at fills first and the rest of the library follows. These threads
// are separate from the decode pool, so thumbnails never queue behind them.
//
// Images the disk cache already knows, date taken included, are skipped, and
// what the pass reads (size, orientation, date taken) is written back to it,
// so a library is read once until its files change.
//
// The workers spend nearly all their time waiting on reads, so there are
// several, at normal priority. On a USB disk busy with thumbnail decodes a
// cold header read takes ~20 ms; more reads in flight keep the pass ahead of
// a fast scroll.

HEADER_THREADS :: 4
HEADER_CHUNK :: 32 // positions per chunk; results go out after each

Header_Result :: struct {
	id:     int,
	aspect: f32, // upright, after EXIF orientation
}

Headers :: struct {
	list:      ^library.List, // finished scan; read-only from here on
	threads:   [HEADER_THREADS]^thread.Thread,
	wake_type: u32, // SDL user event pushed after each chunk
	cache:     ^cache.Cache, // nil without the disk cache
	stats:     bool,
	center:    int, // atomic; a position
	quitting:  bool, // atomic

	// Under mutex.
	mutex:     sync.Mutex,
	taken:     []bool, // by chunk
	chunks:    int, // finished
	failed:    int, // headers that couldn't be read
	skipped:   int, // known from the disk cache
	done:      [dynamic]Header_Result,
	started:   time.Tick,
}

// Starts reading the headers of every image in `list`, nearest `center` first.
headers_start :: proc(h: ^Headers, list: ^library.List, center: int, wake_type: u32, c: ^cache.Cache, stats: bool) {
	n := library.list_len(list)
	if n == 0 do return
	h.list = list
	h.wake_type = wake_type
	h.cache = c
	h.stats = stats
	h.center = center
	h.taken = make([]bool, (n + HEADER_CHUNK - 1) / HEADER_CHUNK)
	h.started = time.tick_now()
	for &t in h.threads {
		t = thread.create_and_start_with_poly_data(h, header_worker)
	}
}

// Stops the pass. With `out`, results not taken yet go there. Returns
// whether it had chunks left to read.
headers_stop :: proc(h: ^Headers, out: ^[dynamic]Header_Result = nil) -> (unfinished: bool) {
	sync.atomic_store(&h.quitting, true)
	for t in h.threads {
		if t == nil do continue
		thread.join(t)
		thread.destroy(t)
	}
	h.threads = {}
	if out != nil do append(out, ..h.done[:])
	unfinished = h.list != nil && h.chunks < len(h.taken)
	delete(h.taken)
	delete(h.done)
	return
}

headers_set_center :: proc(h: ^Headers, pos: int) {
	sync.atomic_store(&h.center, pos)
}

// Moves finished results into `out`.
headers_drain :: proc(h: ^Headers, out: ^[dynamic]Header_Result) {
	sync.guard(&h.mutex)
	append(out, ..h.done[:])
	clear(&h.done)
}

@(private = "file")
header_worker :: proc(h: ^Headers) {
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	batch := make([dynamic]Header_Result, 0, HEADER_CHUNK)
	defer delete(batch)
	n := library.list_len(h.list)
	for !sync.atomic_load(&h.quitting) {
		c := take_chunk(h)
		if c < 0 do break
		clear(&batch)
		failed, skipped := 0, 0
		for p in c * HEADER_CHUNK ..< min((c + 1) * HEADER_CHUNK, n) {
			if sync.atomic_load(&h.quitting) do return
			id := int(h.list.order[p])
			// Remote images get no header reads yet (#57).
			if h.cache != nil && h.cache.known[id] && h.cache.taken[id] != cache.NOT_READ || library.is_remote(h.list, id) {
				skipped += 1
				continue
			}
			hdr, ok, io_error := decode.image_header(library.path(h.list, id, context.temp_allocator), buf)
			// A failed read may work next time, so only a file that was read
			// and isn't a JPEG (or a RAW with a preview) is recorded as unreadable.
			// WebP dates aren't read yet, so they're stored as 0, no date; the
			// change that reads them (#64) must set those rows' `taken` back to
			// NULL, as schema 3 did for HEIC, or the pass never reads them again.
			if h.cache != nil && !io_error {
				m := cache.Meta{i32(hdr.w), i32(hdr.h), u8(hdr.orientation)} if ok else {}
				cache.put_meta(h.cache, id, m, hdr.taken if ok else 0)
			}
			if !ok {
				failed += 1
				continue
			}
			aspect := f32(hdr.w) / f32(hdr.h)
			if gfx.swaps_axes(hdr.orientation) do aspect = 1 / aspect
			append(&batch, Header_Result{id, aspect})
		}
		free_all(context.temp_allocator)

		{
			sync.guard(&h.mutex)
			append(&h.done, ..batch[:])
			h.chunks += 1
			h.failed += failed
			h.skipped += skipped
			if h.stats && h.chunks == len(h.taken) {
				fmt.eprintfln("headers %.0f ms: %d images, %d known from the cache, %d not read",
					time.duration_milliseconds(time.tick_since(h.started)), n, h.skipped, h.failed)
			}
		}
		if len(batch) == 0 do continue // nothing for the main thread
		if h.wake_type != 0 {
			ev: SDL.Event
			ev.type = SDL.EventType(h.wake_type)
			_ = SDL.PushEvent(&ev)
		}
	}
}

// The unread chunk nearest the center, taking the one after before the one
// before; -1 when all are taken.
@(private = "file")
take_chunk :: proc(h: ^Headers) -> int {
	sync.guard(&h.mutex)
	count := len(h.taken)
	at := clamp(sync.atomic_load(&h.center) / HEADER_CHUNK, 0, count - 1)
	for d in 0 ..< count {
		for c in ([2]int{at + d, at - d}) {
			if c >= 0 && c < count && !h.taken[c] {
				h.taken[c] = true
				return c
			}
		}
	}
	return -1
}
