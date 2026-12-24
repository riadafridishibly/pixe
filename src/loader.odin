package main

import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "cache"
import "color"
import "decode"
import "gfx"
import SDL "vendor:sdl3"

// Decodes on a worker pool and hands finished images to the main thread,
// which owns the GPU. With a device, workers decode straight into a GPU
// staging buffer; without one (the bench), into a heap buffer. The queue is
// FIFO, with requests issued nearest-first, unless `nearest` is set. Stale
// results are dropped on arrival.

Decode_Result :: struct {
	id:            int, // library entry id
	err:           decode.Error,
	detail:        string, // library message for err, owned
	w, h:          int,
	src_w, src_h:  int,
	orientation:   int, // EXIF, 1-8
	transform:     ^color.Transform, // from the embedded profile; nil: draw as sRGB
	exif:          decode.Exif, // display-size image requests only
	has_exif:      bool,
	warning:       string, // owned; a problem that didn't stop the decode
	full:          bool, // a full-size request (max_px 0), not a display-size one
	thumb:         bool, // a thumbnail for the grid
	disk:          bool, // at the stored thumbnail size, through the disk cache
	cache_hit:     bool, // read from the disk cache
	max_px:        int, // as requested
	raw:           bool, // as requested: read from the RAW file of a RAW+JPEG pair (or a lone RAW)
	develop:       bool, // as requested: developed from the sensor data, not the embedded preview
	adjust:        decode.Adjustments, // as requested, for a develop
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
	cache:     ^cache.Cache, // nil: no disk cache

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

	// Takes the waiting job nearest to `center` rather than the oldest one.
	// Set before the first request.
	nearest:   bool,
	back:      bool, // atomic: the last move was to the previous image, so that side goes first
	waiting:   [dynamic]^Job, // under mutex; only used with `nearest`
}

// Whether a disk thumbnail may be made from the original here. A thumbnail
// of another machine's image (#57) can only be read from the disk cache.
Cache_Only :: enum u8 {
	No,
	Retry, // found in the cache: if it's gone or unreadable, skip it, so the grid asks the host again and image mode does without
	Fail, // just stored from the host: if it can't be read back, fail
}

@(private = "file")
Job :: struct {
	loader:     ^Loader,
	path:       string, // owned
	id:         int,
	pos:        int,
	max_px:     int,
	thumb:      bool,
	disk:       bool,
	raw:        bool,
	develop:    bool,
	adjust:     decode.Adjustments,
	cache_only: Cache_Only,
	data:       []u8, // owned: a preview from another machine to decode instead of `path`
	meta:       cache.Meta, // its original's size and orientation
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
	if center != l.center do sync.atomic_store(&l.back, count > 0 && center == (l.center - 1 + count) % count)
	l.count, l.radius = count, radius
	sync.atomic_store(&l.center, center)
}

loader_destroy :: proc(l: ^Loader) {
	sync.atomic_store(&l.quitting, true)
	thread.pool_finish(&l.pool)
	thread.pool_destroy(&l.pool)
	for &r in l.done do result_destroy(l, &r)
	delete(l.done)
	delete(l.waiting)
}

// Drops every queued job and finished result, and waits for the ones
// running, for a new list whose ids mean other images.
loader_restart :: proc(l: ^Loader) {
	threads, wake_type, device, c, nearest := len(l.pool.threads), l.wake_type, l.device, l.cache, l.nearest
	loader_destroy(l)
	l^ = {}
	loader_init(l, threads, wake_type, device)
	l.cache = c
	l.nearest = nearest
}

// Queues a decode of entry `id`, which sits at `pos` in the view order; a
// negative pos is never skipped as out of range. max_px 0 decodes at full
// size (within the GPU's texture limit). The loader takes ownership of
// `path` (context.allocator). Thumbnail jobs are kept or skipped by the
// thumbnail range instead of the distance from the center. A `disk`
// thumbnail is read from the disk cache, or made at its stored size and
// saved there; max_px is then only echoed back in the result. `develop`
// develops a RAW file's sensor data at full size (max_px is ignored) with
// `adjust`; `raw` is only echoed back. `cache_only` is for a disk thumbnail of another
// machine's image.
loader_request :: proc(l: ^Loader, path: string, id, pos: int, max_px: int, thumb := false, disk := false, raw := false, develop := false, adjust := decode.Adjustments{}, cache_only := Cache_Only.No) {
	job := new(Job)
	job^ = {loader = l, path = path, id = id, pos = pos, max_px = max_px, thumb = thumb, disk = disk && l.cache != nil, raw = raw, develop = develop, adjust = adjust, cache_only = cache_only}
	if l.nearest {
		// One task per job, but the task picks its job when it runs.
		{
			sync.guard(&l.mutex)
			append(&l.waiting, job)
		}
		thread.pool_add_task(&l.pool, context.allocator, run_nearest, l, id)
		return
	}
	thread.pool_add_task(&l.pool, context.allocator, run_job, job, id)
}

// Queues a display-size decode of a preview made on another machine (#57):
// sRGB JPEG bytes, which the loader takes over (context.allocator), for an
// original of meta's size and orientation. `raw` is only echoed back.
loader_request_data :: proc(l: ^Loader, data: []u8, meta: cache.Meta, id, pos: int, max_px: int, raw := false) {
	job := new(Job)
	job^ = {loader = l, id = id, pos = pos, max_px = max_px, raw = raw, data = data, meta = meta}
	thread.pool_add_task(&l.pool, context.allocator, run_job, job, id)
}

// Hands over a result made elsewhere (a remote thumbnail or preview that
// failed or was skipped), as if a worker had finished it. Any thread.
loader_post :: proc(l: ^Loader, res: Decode_Result) {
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

// Moves finished results into `out`. The caller owns their pixels. Also
// empties the pool's list of finished tasks, which it keeps until they are
// popped: one per image decoded, and one per GIF frame played.
loader_drain :: proc(l: ^Loader, out: ^[dynamic]Decode_Result) {
	for {
		if _, ok := thread.pool_pop_done(&l.pool); !ok do break
	}
	sync.guard(&l.mutex)
	append(out, ..l.done[:])
	clear(&l.done)
}

@(private = "file")
run_nearest :: proc(task: thread.Task) {
	l := (^Loader)(task.data)
	task := task
	{
		sync.guard(&l.mutex)
		// Of two equally near, the one ahead.
		rank :: proc(l: ^Loader, job: ^Job) -> int {
			o := offset(l, job)
			return 2 * abs(o) + int((o < 0) != sync.atomic_load(&l.back))
		}
		best := 0
		for job, i in l.waiting do if rank(l, job) < rank(l, l.waiting[best]) do best = i
		task.data = l.waiting[best]
		ordered_remove(&l.waiting, best)
	}
	run_job(task)
}

@(private = "file")
run_job :: proc(task: thread.Task) {
	job := (^Job)(task.data)
	defer {
		delete(job.path, task.allocator)
		delete(job.data, task.allocator)
		free(job, task.allocator)
	}
	l := job.loader

	res: Decode_Result
	if is_stale(l, job) {
		res = {id = job.id, skipped = true, full = is_full(job), thumb = job.thumb, disk = job.disk, max_px = job.max_px, raw = job.raw, develop = job.develop, adjust = job.adjust}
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
	if job.pos < 0 do return false
	if job.thumb do return job.pos < sync.atomic_load(&l.thumb_lo) || job.pos > sync.atomic_load(&l.thumb_hi)
	return l.radius > 0 && abs(offset(l, job)) > l.radius
}

// Signed circular distance of the job's image from the center; 0 for a job
// without a position.
@(private = "file")
offset :: proc(l: ^Loader, job: ^Job) -> int {
	if job.pos < 0 || l.count == 0 do return 0
	d := ((job.pos - sync.atomic_load(&l.center)) % l.count + l.count) % l.count
	return d - l.count if d > l.count / 2 else d
}

@(private = "file")
is_full :: proc(job: ^Job) -> bool {
	return job.develop || (job.max_px == 0 && !job.thumb)
}

@(private = "file")
decode_job :: proc(l: ^Loader, job: ^Job) -> (res: Decode_Result) {
	res.id = job.id
	res.full = is_full(job)
	res.thumb = job.thumb
	res.disk = job.disk
	res.max_px = job.max_px
	res.raw = job.raw
	res.develop = job.develop
	res.adjust = job.adjust
	if job.develop {
		develop_job(l, job, &res)
		return
	}
	if job.disk {
		if path, m, ok := cache.thumb_lookup(l.cache, job.id, context.temp_allocator); ok {
			if decode_cached(l, job, path, m, &res) do return
			cache.thumb_forget(l.cache, job.id)
		}
		switch job.cache_only {
		case .No:
			decode_for_cache(l, job, &res)
		case .Retry:
			res.skipped = true
		case .Fail:
			res.err, res.detail = .Read, strings.clone("couldn't read the thumbnail back from the disk cache")
		}
		return
	}
	// Camera details for the info drawer, once per image: not for
	// thumbnails or the full-size decode that may follow.
	j: decode.Image
	limit := gfx.MAX_TEXTURE_PX if l.device != nil else 0
	if job.data != nil {
		j, res.err, res.detail = decode.jpeg_open_data(job.data, job.max_px, limit)
		job.data = nil // the Image has it, even on failure
	} else {
		j, res.err, res.detail = decode.image_open(job.path, job.max_px, limit, exif = !job.thumb && !res.full)
	}
	if res.err != .None do return
	defer decode.image_close(&j)
	res.exif, res.has_exif = j.exif, j.has_exif
	res.w, res.h, res.src_w, res.src_h = j.w, j.h, j.src_w, j.src_h
	res.orientation = j.orientation
	if job.meta.w > 0 do res.src_w, res.src_h, res.orientation = int(job.meta.w), int(job.meta.h), int(job.meta.orientation)
	res.warning, j.warning = j.warning, ""
	profile := color.lookup(j.icc)
	res.transform = profile.gpu
	if msg := color.warning(profile.status); msg != "" && res.warning == "" do res.warning = strings.clone(msg)

	dst := pixels_create(l, &res, j.w, j.h)
	if dst == nil do return
	if profile.status == .Cpu {
		// LUT-based profile: lcms2 converts the pixels here. Upload buffers
		// are write-combined, so slow to read back; decode to the heap and
		// let lcms2 only write into `dst`.
		tmp := make([]u8, j.w * j.h * 4)
		defer delete(tmp)
		res.err, res.detail = decode.image_decode(&j, tmp)
		if res.err == .None do color.convert(profile, tmp, dst)
	} else {
		res.err, res.detail = decode.image_decode(&j, dst)
	}
	pixels_done(l, &res)
	return
}

// Develops the sensor data with flashraw: sRGB, already upright.
@(private = "file")
develop_job :: proc(l: ^Loader, job: ^Job, res: ^Decode_Result) {
	d: decode.Developed
	d, res.err, res.detail = decode.raw_develop(job.path, gfx.MAX_TEXTURE_PX if l.device != nil else 0, job.adjust)
	if res.err != .None do return
	defer decode.developed_free(&d)
	res.w, res.h, res.src_w, res.src_h = d.w, d.h, d.w, d.h
	res.orientation = 1
	dst := pixels_create(l, res, d.w, d.h)
	if dst == nil do return
	copy(dst, d.pixels[:d.w * d.h * 4])
	pixels_done(l, res)
}

// Where the result's pixels go: a mapped GPU upload buffer, or the heap
// without a device. Sets res.err and returns nil on failure.
@(private = "file")
pixels_create :: proc(l: ^Loader, res: ^Decode_Result, w, h: int) -> []u8 {
	if l.device == nil {
		res.pixels = make([]u8, w * h * 4)
		return res.pixels
	}
	dst: []u8
	ok: bool
	res.staging, dst, ok = gfx.staging_create(l.device, w, h)
	if !ok do res.err = .Gpu_Memory
	return dst
}

// Unmaps the upload buffer once written, and frees it if the decode failed.
@(private = "file")
pixels_done :: proc(l: ^Loader, res: ^Decode_Result) {
	if l.device != nil && res.staging.buf != nil do gfx.staging_unmap(l.device, res.staging)
	if res.err != .None do release_pixels(l, res)
}

// A thumbnail from the disk cache: already in sRGB, with the original's size
// and orientation from its row. Returns false if the file can't be read.
@(private = "file")
decode_cached :: proc(l: ^Loader, job: ^Job, path: string, m: cache.Meta, res: ^Decode_Result) -> bool {
	j, err, detail := decode.jpeg_open(path, 0)
	delete(detail)
	if err != .None do return false
	defer decode.image_close(&j)
	dst := pixels_create(l, res, j.w, j.h)
	if dst == nil do return true // out of GPU memory, not a cache problem
	res.err, res.detail = decode.image_decode(&j, dst)
	pixels_done(l, res)
	if res.err != .None {
		delete(res.detail)
		res.err, res.detail = .None, ""
		return false
	}
	res.w, res.h = j.w, j.h
	res.src_w, res.src_h = int(m.w), int(m.h)
	res.orientation = int(m.orientation)
	res.cache_hit = true
	return true
}

// Decodes the original just large enough for the stored size, converts it to
// sRGB and shrinks it, saves it to the disk cache, and returns the shrunk
// image.
@(private = "file")
decode_for_cache :: proc(l: ^Loader, job: ^Job, res: ^Decode_Result) {
	c := l.cache
	t: cache.Made_Thumb
	t, res.err, res.detail = cache.thumb_from_file(job.path, c.opts.thumb_px, c.opts.quality, gfx.MAX_TEXTURE_PX if l.device != nil else 0)
	if res.err != .None do return
	defer cache.made_thumb_destroy(&t)
	res.src_w, res.src_h, res.orientation = int(t.meta.w), int(t.meta.h), int(t.meta.orientation)
	res.warning, t.warning = t.warning, ""
	if t.jpeg != nil do _ = cache.thumb_store(c, job.id, t.meta, t.jpeg)
	dst := pixels_create(l, res, t.w, t.h)
	if dst == nil do return
	copy(dst, t.pixels[:t.w * t.h * 4])
	pixels_done(l, res)
	res.w, res.h = t.w, t.h
}
