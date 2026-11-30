package main

import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "color"
import "decode"
import "gfx"
import SDL "vendor:sdl3"

// Decodes on a worker pool and hands finished images to the main thread,
// which owns the GPU. With a device, workers decode straight into a GPU
// staging buffer; without one (the bench), into a heap buffer. Phase 0 keeps
// it simple: FIFO queue, requests issued nearest-first, stale results dropped
// on arrival.

Decode_Result :: struct {
	id:            int, // library entry id
	err:           decode.Error,
	detail:        string, // library message for err, owned
	w, h:          int,
	src_w, src_h:  int,
	orientation:   int, // EXIF, 1-8
	transform:     ^color.Transform, // from the embedded profile; nil: draw as sRGB
	warning:       string, // owned; a problem that didn't stop the decode
	full:          bool, // a full-size request (max_px 0), not a display-size one
	thumb:         bool, // a thumbnail for the grid
	max_px:        int, // as requested
	staging:       gfx.Staging, // set when the loader has a device
	pixels:        []u8, // set otherwise
	decode_ms:     f64,
	skipped:       bool, // dropped before decoding: out of range or shutting down
}

result_destroy :: proc(l: ^Loader, r: ^Decode_Result) {
	release_pixels(l, r)
	delete(r.detail)
	r.detail = ""
	delete(r.warning)
	r.warning = ""
}

@(private = "file")
release_pixels :: proc(l: ^Loader, r: ^Decode_Result) {
	if r.staging.buf != nil do gfx.staging_release(l.device, &r.staging)
	delete(r.pixels)
	r.pixels = nil
}

Loader :: struct {
	pool:      thread.Pool,
	mutex:     sync.Mutex,
	done:      [dynamic]Decode_Result,
	wake_type: u32, // SDL user event pushed when a result is ready; 0 = don't wake
	device:    ^SDL.GPUDevice,

	// Jobs whose position is further than `radius` (circularly, over `count`
	// images) from `center` are skipped when a worker picks them up. radius 0
	// disables it.
	center:    int, // atomic
	count:     int,
	radius:    int,
	quitting:  bool, // atomic

	// Thumbnail jobs outside thumb_lo ..= thumb_hi (view positions) are
	// skipped. Both atomic.
	thumb_lo:  int,
	thumb_hi:  int,
}

@(private = "file")
Job :: struct {
	loader: ^Loader,
	path:   string, // owned
	id:     int,
	pos:    int,
	max_px: int,
	thumb:  bool,
}

loader_init :: proc(l: ^Loader, threads: int, wake_type: u32 = 0, device: ^SDL.GPUDevice = nil) {
	l.wake_type = wake_type
	l.device = device
	thread.pool_init(&l.pool, context.allocator, threads)
	thread.pool_start(&l.pool)
}

// Lets queued thumbnail jobs outside lo ..= hi be skipped; lo > hi skips them all.
loader_set_thumb_range :: proc(l: ^Loader, lo, hi: int) {
	sync.atomic_store(&l.thumb_lo, lo)
	sync.atomic_store(&l.thumb_hi, hi)
}

// Lets queued jobs that are no longer near `center` be skipped.
loader_set_center :: proc(l: ^Loader, center, count, radius: int) {
	l.count, l.radius = count, radius
	sync.atomic_store(&l.center, center)
}

loader_destroy :: proc(l: ^Loader) {
	sync.atomic_store(&l.quitting, true)
	thread.pool_finish(&l.pool)
	thread.pool_destroy(&l.pool)
	for &r in l.done do result_destroy(l, &r)
	delete(l.done)
}

// Queues a decode of entry `id`, which sits at `pos` in the view order; a
// negative pos is never skipped as out of range. max_px 0 decodes at full
// size (within the GPU's texture limit). The loader takes ownership of
// `path` (context.allocator). Thumbnail jobs are kept or skipped by the
// thumbnail range instead of the distance from the center.
loader_request :: proc(l: ^Loader, path: string, id, pos: int, max_px: int, thumb := false) {
	job := new(Job)
	job^ = {l, path, id, pos, max_px, thumb}
	thread.pool_add_task(&l.pool, context.allocator, run_job, job, id)
}

// Moves finished results into `out`. The caller owns their pixels.
loader_drain :: proc(l: ^Loader, out: ^[dynamic]Decode_Result) {
	sync.guard(&l.mutex)
	append(out, ..l.done[:])
	clear(&l.done)
}

@(private = "file")
run_job :: proc(task: thread.Task) {
	job := (^Job)(task.data)
	defer {
		delete(job.path, task.allocator)
		free(job, task.allocator)
	}
	l := job.loader

	res: Decode_Result
	if is_stale(l, job) {
		res = {id = job.id, skipped = true, full = job.max_px == 0 && !job.thumb, thumb = job.thumb, max_px = job.max_px}
	} else {
		t0 := time.tick_now()
		res = decode_job(l, job)
		res.decode_ms = time.duration_milliseconds(time.tick_since(t0))
	}

	{
		sync.guard(&l.mutex)
		append(&l.done, res)
	}
	if l.wake_type != 0 {
		ev: SDL.Event
		ev.type = SDL.EventType(l.wake_type)
		_ = SDL.PushEvent(&ev)
	}
}

@(private = "file")
is_stale :: proc(l: ^Loader, job: ^Job) -> bool {
	if sync.atomic_load(&l.quitting) do return true
	if job.thumb do return job.pos < sync.atomic_load(&l.thumb_lo) || job.pos > sync.atomic_load(&l.thumb_hi)
	pos := job.pos
	if pos < 0 || l.radius <= 0 || l.count == 0 do return false
	d := ((pos - sync.atomic_load(&l.center)) % l.count + l.count) % l.count
	return min(d, l.count - d) > l.radius
}

@(private = "file")
decode_job :: proc(l: ^Loader, job: ^Job) -> (res: Decode_Result) {
	res.id = job.id
	res.full = job.max_px == 0 && !job.thumb
	res.thumb = job.thumb
	res.max_px = job.max_px
	j: decode.Jpeg
	j, res.err, res.detail = decode.jpeg_open(job.path, job.max_px, gfx.MAX_TEXTURE_PX if l.device != nil else 0)
	if res.err != .None do return
	defer decode.jpeg_close(&j)
	res.w, res.h, res.src_w, res.src_h = j.w, j.h, j.src_w, j.src_h
	res.orientation = j.orientation
	res.warning, j.warning = j.warning, ""
	profile := color.lookup(j.icc)
	res.transform = profile.gpu
	if msg := color.warning(profile.status); msg != "" && res.warning == "" do res.warning = strings.clone(msg)

	dst: []u8
	if l.device != nil {
		ok: bool
		res.staging, dst, ok = gfx.staging_create(l.device, j.w, j.h)
		if !ok {
			res.err = .Gpu_Memory
			return
		}
	} else {
		res.pixels = make([]u8, j.w * j.h * 4)
		dst = res.pixels
	}
	if profile.status == .Cpu {
		// LUT-based profile: lcms2 converts the pixels here. Upload buffers
		// are write-combined, so slow to read back; decode to the heap and
		// let lcms2 only write into `dst`.
		tmp := make([]u8, j.w * j.h * 4)
		defer delete(tmp)
		res.err, res.detail = decode.jpeg_decode(&j, tmp)
		if res.err == .None do color.convert(profile, tmp, dst)
	} else {
		res.err, res.detail = decode.jpeg_decode(&j, dst)
	}
	if l.device != nil do gfx.staging_unmap(l.device, res.staging)
	if res.err != .None do release_pixels(l, &res)
	return
}
