package main

import "color"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import "decode"
import "gfx"
import "library"
import "remote"
import SDL "vendor:sdl3"

// Plays an animated GIF or WebP: the current image in image mode, or the
// tile under the pointer in the grid. The slot or thumbnail keeps showing the first
// frame; the player draws over it with its own texture at the canvas size,
// which mipmaps shrink for a tile. Frames are decoded one ahead, as tasks on the
// loader's pool: each composites the next frame onto the player's canvas and
// stages only the area that changed. The main thread copies that into the
// texture when the frame is due, and the main loop's wait ends then rather
// than redrawing every display refresh.
//
// A GIF on another machine plays in image mode only: the player asks the
// host for the file and starts once it is here, showing the preview until then.
// A WebP there doesn't play: most are still images, and only the whole file
// would tell.
//
// Frames of a file with an ICC profile are converted to sRGB here, as
// thumbnails are, and drawn without the slot's or thumbnail's transform.

// Delays of 10 ms or less show for 100 ms, as browsers do: many GIFs rely on it.
ANIM_MIN_DELAY_MS :: 11
ANIM_DEFAULT_DELAY_MS :: 100
// A frame this late (the window was hidden, a long stall) starts the timing
// over instead of catching up in a burst.
GIF_RESYNC :: 250 * time.Millisecond
// Larger animations on another machine don't play: the whole file comes over the
// link before the first frame.
GIF_REMOTE_MAX_BYTES :: 32 << 20

Gif_Player :: struct {
	// Main thread.
	id:        int, // entry id
	tex:       gfx.Texture, // nil until the first frame arrives
	due:       time.Tick, // when the staged frame shows; zero: as soon as it arrives
	device:    ^SDL.GPUDevice,
	wake_type: u32,
	fetching:  bool, // waiting for the file from another machine
	seq:       int, // its request's, to tell its answer from an earlier player's

	// Shared: the task sets these and clears `busy`; the main thread reads
	// them only once `busy` is false.
	mutex:     sync.Mutex,
	busy:      bool, // a decode task holds the player
	quit:      bool, // the main thread let go of it: the task frees it
	ready:     bool, // `frame` and `staging` hold the next frame
	done:      bool, // nothing more to play: one frame, or unreadable
	frame:     decode.Anim_Frame,
	staging:   gfx.Staging, // the frame's dirty area; empty when it is

	// The task's.
	path:      string, // owned
	data:      []u8, // read by the task, or from the host before it starts
	anim:      ^decode.Anim,
	canvas:    []u8,
	profile:   color.Profile,
	scratch:   [dynamic]u8, // a frame's dirty area, converted to sRGB
}

// Plays what target picks when it is a GIF or WebP. It starts once the strip or
// grid is at rest and the first frame is shown, so images
// passed on the way aren't read, and keeps playing while they move until
// the target changes. Opening the hovered tile keeps it playing.
gif_player_sync :: proc(v: ^Viewer) {
	take_originals(v)
	id, at_rest := target(v)
	if v.player != nil && v.player.id == id do return
	gif_player_stop(v)
	if id < 0 || !at_rest do return
	if v.mode == .Image {
		if s, ok := v.slots[id]; !ok || s.tex.handle == nil do return
	} else {
		if t, ok := v.grid.thumbs[id]; !ok || t.tex.handle == nil do return
	}
	on_host := !v.scanning && library.is_remote(v.list, id)
	if on_host && (v.mode != .Image || library.is_webp(v.list.entries[id].name) || v.list.entries[id].size > GIF_REMOTE_MAX_BYTES) do return
	path := path_of(v, id)
	if !library.is_gif(path) && !library.is_webp(path) {
		delete(path)
		return
	}
	p := new(Gif_Player)
	p^ = {id = id, device = v.r.device, wake_type = v.loader.wake_type, path = path, fetching = on_host}
	v.player = p
	if on_host do p.seq = remote.request_original((^remote.Conn)(library.remote_of(v.list, id)), id, v.cur, path)
}

// Files of GIFs on other machines, from the session threads (remote_done).
// nil data: it failed, or wasn't wanted any more.
Gif_Inbox :: struct {
	mutex: sync.Mutex,
	items: [dynamic]Gif_Original,
}

Gif_Original :: struct {
	id, seq: int,
	data:    []u8,
}

// Any thread; takes over data.
gif_inbox_post :: proc(v: ^Viewer, id, seq: int, data: []u8) {
	{
		sync.guard(&v.gif_inbox.mutex)
		append(&v.gif_inbox.items, Gif_Original{id, seq, data})
	}
	ev: SDL.Event
	ev.type = SDL.EventType(v.loader.wake_type)
	_ = SDL.PushEvent(&ev)
}

// After the remote sessions have stopped.
gif_inbox_destroy :: proc(v: ^Viewer) {
	for o in v.gif_inbox.items do delete(o.data)
	delete(v.gif_inbox.items)
}

// Hands the player its file if it was waiting for it; drops the rest.
@(private = "file")
take_originals :: proc(v: ^Viewer) {
	sync.guard(&v.gif_inbox.mutex)
	for o in v.gif_inbox.items {
		p := v.player
		if p != nil && p.fetching && p.id == o.id && p.seq == o.seq {
			p.fetching = false
			p.data = o.data
			p.done = o.data == nil
		} else {
			delete(o.data)
		}
	}
	clear(&v.gif_inbox.items)
}

// The entry to play: the current image, or the photo tile under the pointer.
// at_rest: the strip or grid isn't moving, so it may start.
@(private = "file")
target :: proc(v: ^Viewer) -> (id: int, at_rest: bool) {
	if v.n == 0 do return -1, false
	switch v.mode {
	case .Image:
		return id_at(v, v.cur), v.state == .Idle
	case .Grid:
		g := &v.grid
		// Folder tiles show a cover; they don't play.
		if v.scanning || g.hover < 0 || g.hover >= cell_count(v) || cell_pos(v, g.hover) < 0 do return -1, false
		return cell_id(v, g.hover), !(g.animating || g.coasting || g.tracking)
	}
	return -1, false
}

gif_player_stop :: proc(v: ^Viewer) {
	p := v.player
	if p == nil do return
	v.player = nil
	if p.tex.handle != nil do v.dirty = true // back to the slot's texture
	gfx.texture_destroy(&v.r, &p.tex)
	sync.lock(&p.mutex)
	if p.busy {
		p.quit = true
		sync.unlock(&p.mutex)
		return
	}
	sync.unlock(&p.mutex)
	player_free(p)
}

// Shows the staged frame once it is due, and asks for the next one. Before
// rendering, as the upload is its own copy pass.
gif_player_step :: proc(v: ^Viewer) {
	p := v.player
	if p == nil || p.fetching || player_busy(p) || p.done do return
	if !p.ready {
		player_decode(v, p) // the first frame
		return
	}
	if window_hidden(v) do return
	now := time.tick_now()
	if p.due != {} && time.tick_diff(p.due, now) < 0 do return

	if p.tex.handle == nil {
		ok: bool
		p.tex, ok = gfx.texture_create(&v.r, p.anim.w, p.anim.h, mips = true)
		if !ok {
			p.done = true
			gfx.staging_release(p.device, &p.staging)
			return
		}
	}
	if p.staging.buf != nil do gfx.texture_update(&v.r, p.tex, &p.staging, p.frame.dirty.x, p.frame.dirty.y)
	p.ready = false
	v.dirty = true

	// The next one is due this frame's delay after this one was, unless
	// this one is late.
	ms := p.frame.delay_ms if p.frame.delay_ms >= ANIM_MIN_DELAY_MS else ANIM_DEFAULT_DELAY_MS
	base := p.due
	if base == {} || time.tick_diff(base, now) > GIF_RESYNC do base = now
	p.due = time.tick_add(base, time.Duration(ms) * time.Millisecond)
	player_decode(v, p)
}

// The texture to draw for entry `id` instead of its slot's, if the player
// has one.
gif_player_texture :: proc(v: ^Viewer, id: int) -> (gfx.Texture, bool) {
	p := v.player
	if p == nil || p.id != id || p.tex.handle == nil do return {}, false
	return p.tex, true
}

// How long the main loop may wait for events before the next frame is due;
// `limit` when nothing is due sooner.
gif_player_wait_ms :: proc(v: ^Viewer, limit: i32) -> i32 {
	p := v.player
	if p == nil || player_busy(p) || !p.ready || p.done || window_hidden(v) do return limit
	if p.due == {} do return 0
	ms := time.duration_milliseconds(time.tick_diff(time.tick_now(), p.due))
	return clamp(i32(ms + 1), 0, limit)
}

@(private = "file")
window_hidden :: proc(v: ^Viewer) -> bool {
	return SDL.GetWindowFlags(v.window) & {.HIDDEN, .MINIMIZED, .OCCLUDED} != {}
}

@(private = "file")
player_busy :: proc(p: ^Gif_Player) -> bool {
	sync.guard(&p.mutex)
	return p.busy
}

@(private = "file")
player_decode :: proc(v: ^Viewer, p: ^Gif_Player) {
	sync.lock(&p.mutex)
	p.busy = true
	sync.unlock(&p.mutex)
	thread.pool_add_task(&v.loader.pool, context.allocator, decode_task, p)
}

// Decodes the next frame and stages its dirty area: the first time, opens
// the file (unless it came from the host) and gives up if it holds one
// frame. Runs on the loader's pool.
@(private = "file")
decode_task :: proc(task: thread.Task) {
	p := (^Gif_Player)(task.data)
	done := false
	f: decode.Anim_Frame
	staging: gfx.Staging
	if !quitting(p) {
		f, staging, done = next_frame(p)
	}
	sync.lock(&p.mutex)
	p.frame, p.staging = f, staging
	p.ready, p.done = !done, done
	p.busy = false
	quit := p.quit
	sync.unlock(&p.mutex)
	if quit {
		player_free(p)
		return
	}
	ev: SDL.Event
	ev.type = SDL.EventType(p.wake_type)
	_ = SDL.PushEvent(&ev)
}

@(private = "file")
quitting :: proc(p: ^Gif_Player) -> bool {
	sync.guard(&p.mutex)
	return p.quit
}

@(private = "file")
next_frame :: proc(p: ^Gif_Player) -> (f: decode.Anim_Frame, s: gfx.Staging, done: bool) {
	if p.anim == nil {
		if p.data == nil {
			// Most WebPs are still: don't read the whole file to find out.
			if library.is_webp(p.path) && !decode.webp_file_animated(p.path) do return {}, {}, true
			err: os.Error
			p.data, err = os.read_entire_file(p.path, context.allocator)
			if err != nil do return {}, {}, true
		}
		ok: bool
		p.anim, ok = decode.anim_open(p.data)
		if !ok || max(p.anim.w, p.anim.h) > gfx.MAX_TEXTURE_PX do return {}, {}, true
		p.canvas = make([]u8, p.anim.w * p.anim.h * 4)
		p.profile = color.lookup(p.anim.icc)
	}
	ok: bool
	f, ok = decode.anim_next(p.anim, p.canvas)
	if !ok && p.anim.frame > 1 {
		decode.anim_rewind(p.anim)
		f, ok = decode.anim_next(p.anim, p.canvas)
	}
	if !ok do return {}, {}, true
	r := f.dirty
	if r.w == 0 || r.h == 0 do return f, {}, false
	mapped: []u8
	s, mapped, ok = gfx.staging_create(p.device, r.w, r.h)
	if !ok do return {}, {}, true
	// Converted in a copy: the canvas keeps the file's colors for the next
	// frame, and `mapped` is upload memory, slow to read back.
	out := mapped
	if p.profile.status == .Gpu || p.profile.status == .Cpu {
		resize(&p.scratch, r.w * r.h * 4)
		out = p.scratch[:]
	}
	w := p.anim.w
	for y in 0 ..< r.h do copy(out[y * r.w * 4:][:r.w * 4], p.canvas[((r.y + y) * w + r.x) * 4:][:r.w * 4])
	if raw_data(out) != raw_data(mapped) {
		color.to_srgb(p.profile, out)
		copy(mapped, out)
	}
	gfx.staging_unmap(p.device, s)
	return f, s, false
}

@(private = "file")
player_free :: proc(p: ^Gif_Player) {
	gfx.staging_release(p.device, &p.staging)
	decode.anim_destroy(p.anim)
	delete(p.canvas)
	delete(p.scratch)
	delete(p.data)
	delete(p.path)
	free(p)
}
