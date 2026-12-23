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
// grid has every row's final shape before it scrolls into view, and the date
// sort has their dates. Positions are split into chunks; a worker always
// takes the unread chunk nearest `center` (the top of the view, or the open
// image), so the area being looked at fills first and the rest of the library
// follows. These threads are separate from the decode pool, so thumbnails
// never queue behind them.
//
// The pass keeps its own copy of the list's order, so the list can be sorted
// again or lose photos while it runs. headers_reorder gives it the new order;
// reads in flight go on, and no file is read twice.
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
HEADERS_QUIET :: 500 * time.Millisecond // a shorter pass shows no progress

Header_Result :: struct {
	id:     int,
	aspect: f32, // upright, after EXIF orientation
	taken:  i64, // see decode.exif_seconds; 0 when there is none
}

Headers :: struct {
	list:      ^library.List, // finished scan; the workers read only its entries and dirs
	threads:   [HEADER_THREADS]^thread.Thread,
	wake_type: u32, // SDL user event pushed after each chunk
	cache:     ^cache.Cache, // nil without the disk cache
	stats:     bool,
	center:    int, // atomic; an entry id
	quitting:  bool, // atomic

	// Under mutex.
	mutex:     sync.Mutex,
	order:     [dynamic]u32, // entry ids, in the list's order when last given
	place:     []u32, // entry id -> index in order
	taken:     [dynamic]bool, // by chunk of order
	claimed:   []bool, // by entry id: read, or being read
	nclaimed:  int,
	total:     int, // images the pass will have gone through at the end
	finished:  int, // images gone through
	failed:    int, // headers that couldn't be read
	skipped:   int, // known from the disk cache
	done:      [dynamic]Header_Result,
	started:   time.Tick,
}

// Starts reading the headers of every image in `list`, nearest the entry
// `center` first.
headers_start :: proc(h: ^Headers, list: ^library.List, center: int, wake_type: u32, c: ^cache.Cache, stats: bool) {
	n := library.list_len(list)
	if n == 0 do return
	h.list = list
	h.wake_type = wake_type
	h.cache = c
	h.stats = stats
	h.center = center
	h.claimed = make([]bool, len(list.entries))
	h.place = make([]u32, len(list.entries))
	set_order(h, list.order)
	h.started = time.tick_now()
	for &t in h.threads {
		t = thread.create_and_start_with_poly_data(h, header_worker)
	}
}

// Goes on in the list's new order. Doesn't wait for reads in flight.
headers_reorder :: proc(h: ^Headers, order: []u32) {
	sync.guard(&h.mutex)
	if h.nclaimed < h.total do set_order(h, order)
}

// Under mutex, or before the workers start.
@(private = "file")
set_order :: proc(h: ^Headers, order: []u32) {
	resize(&h.order, len(order))
	copy(h.order[:], order)
	h.total = h.nclaimed
	for id, p in order {
		h.place[id] = u32(p)
		if !h.claimed[id] do h.total += 1
	}
	clear(&h.taken)
	resize(&h.taken, (len(order) + HEADER_CHUNK - 1) / HEADER_CHUNK)
}

// Stops the pass.
headers_stop :: proc(h: ^Headers) {
	sync.atomic_store(&h.quitting, true)
	for t in h.threads {
		if t == nil do continue
		thread.join(t)
		thread.destroy(t)
	}
	h.threads = {}
	delete(h.order)
	delete(h.place)
	delete(h.taken)
	delete(h.claimed)
	delete(h.done)
}

headers_set_center :: proc(h: ^Headers, id: int) {
	sync.atomic_store(&h.center, id)
}

// Moves finished results into `out`. Returns whether these are the last.
headers_drain :: proc(h: ^Headers, out: ^[dynamic]Header_Result) -> (finished: bool) {
	sync.guard(&h.mutex)
	append(out, ..h.done[:])
	clear(&h.done)
	return h.finished == h.total
}

// How much of the pass is done, or -1 when it is over or has only just
// started: with the dates in the disk cache it takes a moment, not worth
// telling.
headers_percent :: proc(h: ^Headers) -> int {
	sync.guard(&h.mutex)
	if h.finished >= h.total || time.tick_since(h.started) < HEADERS_QUIET do return -1
	return h.finished * 100 / h.total
}

@(private = "file")
header_worker :: proc(h: ^Headers) {
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	batch := make([dynamic]Header_Result, 0, HEADER_CHUNK)
	defer delete(batch)
	ids: [HEADER_CHUNK]u32
	for !sync.atomic_load(&h.quitting) {
		n := take_chunk(h, &ids)
		if n == 0 do break
		clear(&batch)
		failed, skipped := 0, 0
		for i in ids[:n] {
			if sync.atomic_load(&h.quitting) do return
			id := int(i)
			// Remote images get no header reads yet (#57).
			if h.cache != nil && h.cache.known[id] && h.cache.taken[id] != cache.NOT_READ || library.is_remote(h.list, id) {
				skipped += 1
				continue
			}
			hdr, ok, io_error := decode.image_header(library.path(h.list, id, context.temp_allocator), buf)
			// A failed read may work next time, so only a file that was read
			// and isn't a JPEG (or a RAW with a preview) is recorded as unreadable.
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
			append(&batch, Header_Result{id, aspect, hdr.taken})
		}
		free_all(context.temp_allocator)

		last: bool
		{
			sync.guard(&h.mutex)
			append(&h.done, ..batch[:])
			h.finished += n
			last = h.finished == h.total
			h.failed += failed
			h.skipped += skipped
			if h.stats && last {
				fmt.eprintfln("headers %.0f ms: %d images, %d known from the cache, %d not read",
					time.duration_milliseconds(time.tick_since(h.started)), h.total, h.skipped, h.failed)
			}
		}
		if len(batch) == 0 && !last do continue // nothing for the main thread
		if h.wake_type != 0 {
			ev: SDL.Event
			ev.type = SDL.EventType(h.wake_type)
			_ = SDL.PushEvent(&ev)
		}
	}
}

// Claims the unread images of the chunk nearest the center, taking the one
// after before the one before. Returns how many; 0 when none are left.
@(private = "file")
take_chunk :: proc(h: ^Headers, ids: ^[HEADER_CHUNK]u32) -> (n: int) {
	sync.guard(&h.mutex)
	if h.nclaimed == h.total do return 0
	count := len(h.taken)
	at := clamp(int(h.place[sync.atomic_load(&h.center)]) / HEADER_CHUNK, 0, count - 1)
	for d in 0 ..< count {
		for c in ([2]int{at + d, at - d}) {
			if c < 0 || c >= count || h.taken[c] do continue
			h.taken[c] = true
			// After a reorder, some of a chunk may have been read already.
			for id in h.order[c * HEADER_CHUNK:min((c + 1) * HEADER_CHUNK, len(h.order))] {
				if h.claimed[id] do continue
				h.claimed[id] = true
				ids[n] = id
				n += 1
			}
			h.nclaimed += n
			if n > 0 do return n
		}
	}
	return 0
}
