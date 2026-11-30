package main

import "core:fmt"
import "core:log"
import "core:os"
import "core:time"
import "anim"
import "gfx"
import "platform"
import SDL "vendor:sdl3"

// Image mode with the swipe strip. This ports the momentum and spring logic
// from Renderer+Navigation.swift and the gesture handling from
// InputHandler.handleImageScroll so the two can be compared side by side.

KEEP_RADIUS :: 4 // textures kept on each side of the current image
PREFETCH_ORDER :: [?]int{0, 1, -1, 2, -2, 3, -3}
STRIP_SLOTS :: 3 // neighbors drawn on each side while swiping
UPLOADS_PER_FRAME :: 3
CLEAR_COLOR :: [4]f32{0.08, 0.08, 0.08, 1}
SIDE_FADE_IN :: 0.08 // seconds
SIDE_FADE_OUT :: 0.25

Slot :: struct {
	tex:    gfx.Texture, // nil handle when decoding failed
	aspect: f32,
}

Strip_State :: enum {
	Idle,
	Tracking, // fingers on the trackpad
	Momentum, // released with velocity, images flow past
	Settling, // spring back to the nearest image
}

Frame_Stats :: struct {
	frames:   int,
	slow:     int,
	worst_ms: f64,
	prev:     time.Tick,
}

Viewer :: struct {
	r:             gfx.Renderer,
	window:        ^SDL.Window,
	opts:          Options,
	paths:         []string,
	cur:           int,
	slots:         map[int]Slot,
	requested:     map[int]bool,
	loader:        Loader,
	results:       [dynamic]Decode_Result,
	display_px:    int,
	refresh_hz:    f32,
	pix_w, pix_h:  f32,
	pts_w, pts_h:  f32,
	dirty:         bool,

	// Strip offset is the current image's center in NDC; neighbors are laid
	// out from it. Velocity is NDC per second.
	state:         Strip_State,
	strip_visible: bool,
	side_fade:     f32, // 0..1, opacity ramp for the neighbors around the current image
	offset:        f32,
	velocity:      f32,
	tracker:       anim.Velocity_Tracker,
	acc_x, acc_y:  f32,
	locked:        bool,
	horizontal:    bool,
	stats:         Frame_Stats,
}

run_viewer :: proc(paths: []string, start: int, opts: Options) -> bool {
	if !SDL.Init({.VIDEO}) {
		log.errorf("SDL_Init: %s", SDL.GetError())
		return false
	}
	defer SDL.Quit()

	v := Viewer{opts = opts, paths = paths, cur = start}
	// Like the Swift app: 75% of the focused screen's usable area, centered.
	// SDL on its own would always open on the primary display.
	area := SDL.Rect{0, 0, 1707, 1067}
	display := initial_display()
	_ = SDL.GetDisplayUsableBounds(display, &area)
	w, h := area.w * 3 / 4, area.h * 3 / 4
	v.window = SDL.CreateWindow("pixe", w, h, {.RESIZABLE, .HIGH_PIXEL_DENSITY, .HIDDEN})
	if v.window == nil {
		log.errorf("CreateWindow: %s", SDL.GetError())
		return false
	}
	defer SDL.DestroyWindow(v.window)
	_ = SDL.SetWindowPosition(v.window, area.x + (area.w - w) / 2, area.y + (area.h - h) / 2)
	_ = SDL.ShowWindow(v.window)
	if !gfx.init(&v.r, v.window) do return false
	defer gfx.destroy(&v.r)

	shim := platform.scroll_install()
	if !shim do log.warn("no scroll phase source; trackpad swipe disabled")

	v.display_px = 2560
	v.refresh_hz = 60
	// From the chosen display, not the window: the move may not have landed yet.
	if dm := SDL.GetCurrentDisplayMode(display); dm != nil {
		v.display_px = int(f32(max(dm.w, dm.h)) * dm.pixel_density)
		if dm.refresh_rate > 0 do v.refresh_hz = dm.refresh_rate
	}

	loader_init(&v.loader, max(2, os.get_processor_core_count() - 1), SDL.RegisterEvents(1), v.r.device)
	defer {
		loader_destroy(&v.loader)
		for _, &s in v.slots do gfx.texture_destroy(&v.r, &s.tex)
		for &r in v.results do result_destroy(&v.loader, &r)
	}

	update_size(&v)
	refresh_neighbors(&v)
	set_title(&v)

	last := time.tick_now()
	running := true
	for running {
		free_all(context.temp_allocator)
		ev: SDL.Event
		if !is_animating(&v) && !v.dirty && len(v.results) == 0 {
			if SDL.WaitEvent(&ev) do running = handle_event(&v, ev, shim)
			last = time.tick_now()
		}
		for SDL.PollEvent(&ev) {
			if !handle_event(&v, ev, shim) do running = false
		}
		for se in platform.scroll_drain() do on_scroll(&v, se)
		process_results(&v)

		now := time.tick_now()
		dt := f32(min(time.duration_seconds(time.tick_diff(last, now)), 1.0 / 30))
		last = now
		animating := is_animating(&v)
		strip_moving := v.state == .Momentum || v.state == .Settling
		update_strip(&v, dt)

		if v.dirty || animating {
			v.dirty = false
			render(&v)
			track_frame(&v, strip_moving) // fades alone don't count
		}
	}
	return true
}

// The display with keyboard focus, else the one under the mouse, else the primary.
@(private = "file")
initial_display :: proc() -> SDL.DisplayID {
	x, y, ok := platform.focused_screen_center()
	if !ok do _ = SDL.GetGlobalMouseState(&x, &y)
	d := SDL.GetDisplayForPoint({i32(x), i32(y)})
	if d == 0 do d = SDL.GetPrimaryDisplay()
	log.debugf("opening on display %q (focused screen found: %v)", SDL.GetDisplayName(d), ok)
	return d
}

@(private = "file")
is_animating :: proc(v: ^Viewer) -> bool {
	return v.state == .Momentum || v.state == .Settling || v.side_fade != (1 if v.strip_visible else 0)
}

@(private = "file")
handle_event :: proc(v: ^Viewer, ev: SDL.Event, shim: bool) -> bool {
	#partial switch ev.type {
	case .QUIT, .WINDOW_CLOSE_REQUESTED:
		return false
	case .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_RESIZED:
		update_size(v)
		v.dirty = true
	case .WINDOW_EXPOSED:
		v.dirty = true
	case .WINDOW_FOCUS_LOST:
		// The gesture's end event may never arrive once focus moves away.
		if v.state == .Tracking do cancel_swipe(v)
	case .KEY_DOWN:
		#partial switch ev.key.scancode {
		case .ESCAPE, .Q:
			return false
		case .RIGHT, .SPACE, .L:
			navigate(v, 1)
		case .LEFT, .BACKSPACE, .H:
			navigate(v, -1)
		}
	case .MOUSE_WHEEL:
		if !shim do on_scroll(v, {dx = ev.wheel.x, dy = ev.wheel.y})
	}
	return true
}

@(private = "file")
update_size :: proc(v: ^Viewer) {
	pw, ph, w, h: i32
	SDL.GetWindowSizeInPixels(v.window, &pw, &ph)
	SDL.GetWindowSize(v.window, &w, &h)
	v.pix_w, v.pix_h = f32(max(pw, 1)), f32(max(ph, 1))
	v.pts_w, v.pts_h = f32(max(w, 1)), f32(max(h, 1))
}

@(private = "file")
set_title :: proc(v: ^Viewer) {
	title := fmt.ctprintf("pixe — %d/%d — %s", v.cur + 1, len(v.paths), v.paths[v.cur])
	SDL.SetWindowTitle(v.window, title)
}

// ---- image list and texture window ----

@(private = "file")
wrap :: proc(v: ^Viewer, i: int) -> int {
	n := len(v.paths)
	return ((i % n) + n) % n
}

// Signed circular distance from the current image.
@(private = "file")
rel :: proc(v: ^Viewer, i: int) -> int {
	n := len(v.paths)
	d := wrap(v, i - v.cur)
	return d - n if d > n / 2 else d
}

@(private = "file")
aspect_of :: proc(v: ^Viewer, i: int) -> f32 {
	if s, ok := v.slots[i]; ok do return s.aspect
	return 1
}

@(private = "file")
go :: proc(v: ^Viewer, dir: int) {
	v.cur = wrap(v, v.cur + dir)
	// Opacity goes by slot (center opaque, sides faded), so finish the fade
	// when images change slots; otherwise they'd jump between the two.
	if v.strip_visible do v.side_fade = 1
	refresh_neighbors(v)
	set_title(v)
}

@(private = "file")
refresh_neighbors :: proc(v: ^Viewer) {
	loader_set_center(&v.loader, v.cur, len(v.paths), KEEP_RADIUS)
	for d in PREFETCH_ORDER {
		i := wrap(v, v.cur + d)
		if i in v.slots || i in v.requested do continue
		v.requested[i] = true
		loader_request(&v.loader, v.paths[i], i, v.display_px)
	}
	far := make([dynamic]int, context.temp_allocator)
	for k in v.slots do if abs(rel(v, k)) > KEEP_RADIUS do append(&far, k)
	for k in far {
		_, s := delete_key(&v.slots, k)
		gfx.texture_destroy(&v.r, &s.tex)
	}
}

@(private = "file")
process_results :: proc(v: ^Viewer) {
	loader_drain(&v.loader, &v.results)
	uploaded := 0
	skipped := false
	defer if skipped do refresh_neighbors(v) // re-request any we came back to
	for uploaded < UPLOADS_PER_FRAME && len(v.results) > 0 {
		r := pop_front(&v.results)
		delete_key(&v.requested, r.index)
		defer result_destroy(&v.loader, &r)

		if r.skipped do skipped = true
		if r.skipped || abs(rel(v, r.index)) > KEEP_RADIUS do continue
		if r.err != .None {
			log.warnf("%v: %s", r.err, v.paths[r.index])
			v.slots[r.index] = {aspect = 1}
			continue
		}
		t0 := time.tick_now()
		tex, ok := gfx.texture_from_staging(&v.r, &r.staging)
		if !ok {
			v.slots[r.index] = {aspect = f32(r.src_w) / f32(r.src_h)} // don't retry
			continue
		}
		v.slots[r.index] = {tex = tex, aspect = f32(r.src_w) / f32(r.src_h)}
		uploaded += 1
		v.dirty = true
		if v.opts.stats {
			fmt.eprintfln("decode %6.1f ms  upload %5.1f ms  %dx%d  [%+d] %s",
				r.decode_ms, time.duration_milliseconds(time.tick_since(t0)),
				r.w, r.h, rel(v, r.index), v.paths[r.index])
		}
	}
}

// ---- strip geometry (NDC) ----

@(private = "file")
ndc_width :: proc(v: ^Viewer, aspect: f32) -> f32 {
	va := v.pix_w / v.pix_h
	return 2 if aspect > va else 2 * aspect / va
}

@(private = "file")
ndc_height :: proc(v: ^Viewer, aspect: f32) -> f32 {
	va := v.pix_w / v.pix_h
	return 2 * va / aspect if aspect > va else 2
}

@(private = "file")
slot_distance :: proc(v: ^Viewer, left, right: f32) -> f32 {
	gap := v.opts.strip_gap * 2 / v.pts_w
	return ndc_width(v, left) / 2 + gap + ndc_width(v, right) / 2
}

// Moves the current index when the strip has scrolled past `threshold` of
// the distance to a neighbor, keeping the picture where it is on screen.
@(private = "file")
cross_boundaries :: proc(v: ^Viewer, threshold: f32) {
	if len(v.paths) < 2 do return
	for {
		if v.offset > 0 {
			d := slot_distance(v, aspect_of(v, wrap(v, v.cur - 1)), aspect_of(v, v.cur))
			if v.offset <= d * threshold do return
			go(v, -1)
			v.offset -= d
		} else if v.offset < 0 {
			d := slot_distance(v, aspect_of(v, v.cur), aspect_of(v, wrap(v, v.cur + 1)))
			if -v.offset <= d * threshold do return
			go(v, 1)
			v.offset += d
		} else {
			return
		}
	}
}

// ---- gestures ----

@(private = "file")
on_scroll :: proc(v: ^Viewer, se: platform.Scroll_Event) {
	if se.phase == .None && se.momentum == .None {
		// Notched wheel. Zoom comes in phase 1; for now it steps images.
		if !se.precise && se.dy != 0 do navigate(v, 1 if se.dy < 0 else -1)
		return
	}
	// The OS momentum stream is ignored: we run our own after release.
	if se.momentum != .None do return

	if se.phase == .Began && len(v.paths) > 1 do begin_swipe(v)
	if v.state != .Tracking do return

	switch se.phase {
	case .Ended, .Cancelled:
		if se.phase == .Ended && v.locked && v.horizontal {
			end_swipe(v, anim.tracker_velocity(&v.tracker, se.time))
		} else {
			cancel_swipe(v)
		}
	case .Began, .Changed:
		dx := se.dx / v.pts_w * 2
		dy := se.dy / v.pts_h * 2
		if !v.locked {
			v.acc_x += abs(dx)
			v.acc_y += abs(dy)
			if v.acc_x + v.acc_y > 0.005 {
				v.locked = true
				v.horizontal = v.acc_x > v.acc_y * 1.2
				if !v.horizontal {
					cancel_swipe(v)
					return
				}
			}
		}
		if v.locked && v.horizontal {
			anim.tracker_add(&v.tracker, se.time, dx)
			v.offset += dx
			cross_boundaries(v, 0.5)
			v.dirty = true
		}
	case .None:
	}
}

@(private = "file")
begin_swipe :: proc(v: ^Viewer) {
	// A settle in flight keeps its offset, so the strip can be caught mid-flight.
	v.state = .Tracking
	v.velocity = 0
	v.strip_visible = true
	v.acc_x, v.acc_y = 0, 0
	v.locked, v.horizontal = false, false
	anim.tracker_reset(&v.tracker)
}

@(private = "file")
end_swipe :: proc(v: ^Viewer, velocity: f32) {
	if abs(v.offset) < 0.001 && abs(velocity) < 0.1 {
		stop_strip(v)
		return
	}
	// Fast flicks carry through several images; slow releases snap to the nearest.
	v.velocity = velocity
	v.state = .Momentum
}

@(private = "file")
cancel_swipe :: proc(v: ^Viewer) {
	v.velocity = 0
	if abs(v.offset) > 0.0005 do v.state = .Settling
	else do stop_strip(v)
}

@(private = "file")
stop_strip :: proc(v: ^Viewer) {
	v.state = .Idle
	v.offset, v.velocity = 0, 0
	v.strip_visible = false
	v.dirty = true
}

// Keyboard and wheel steps: switch now, then let the spring slide the new
// image in from where it sat in the strip.
@(private = "file")
navigate :: proc(v: ^Viewer, dir: int) {
	if len(v.paths) < 2 || v.state == .Tracking do return
	if v.state == .Momentum do v.velocity = 0
	v.strip_visible = true // before go(), so the image we leave stays opaque
	// Offset is capped at one slot so key repeat can't outrun the drawn slots.
	if dir > 0 {
		d := slot_distance(v, aspect_of(v, v.cur), aspect_of(v, wrap(v, v.cur + 1)))
		go(v, 1)
		v.offset = min(v.offset + d, d)
	} else {
		d := slot_distance(v, aspect_of(v, wrap(v, v.cur - 1)), aspect_of(v, v.cur))
		go(v, -1)
		v.offset = max(v.offset - d, -d)
	}
	v.state = .Settling
}

@(private = "file")
update_strip :: proc(v: ^Viewer, dt: f32) {
	#partial switch v.state {
	case .Momentum:
		v.offset += v.velocity * dt
		v.velocity = anim.friction(v.velocity, dt)
		cross_boundaries(v, 0.5)
		if abs(v.velocity) < 0.5 {
			v.state = .Settling // one way: never back to momentum
			cross_boundaries(v, 0.4)
		}
	case .Settling:
		anim.spring_step(&v.offset, &v.velocity, dt)
		if abs(v.offset) < 0.0005 && abs(v.velocity) < 0.05 do stop_strip(v)
	}
	// Neighbors peeking in beside a narrow image fade instead of popping.
	if v.strip_visible {
		v.side_fade = min(1, v.side_fade + dt / SIDE_FADE_IN)
	} else {
		v.side_fade = max(0, v.side_fade - dt / SIDE_FADE_OUT)
	}
}

// ---- drawing ----

@(private = "file")
render :: proc(v: ^Viewer) {
	defer gfx.frame_end(&v.r)
	if !gfx.frame_begin(&v.r, CLEAR_COLOR) do return

	if (!v.strip_visible && v.side_fade == 0) || len(v.paths) < 2 {
		draw_image(v, v.cur, 0)
		return
	}

	N :: STRIP_SLOTS
	widths, centers: [2 * N + 1]f32
	for r in -N ..= N do widths[r + N] = ndc_width(v, aspect_of(v, wrap(v, v.cur + r)))
	gap := v.opts.strip_gap * 2 / v.pts_w
	centers[N] = v.offset
	for r in 1 ..= N {
		centers[N + r] = centers[N + r - 1] + widths[N + r - 1] / 2 + gap + widths[N + r] / 2
		centers[N - r] = centers[N - r + 1] - widths[N - r + 1] / 2 - gap - widths[N - r] / 2
	}
	// With few images the same index lands on both sides. Draw each index
	// once, at its visible slot nearest the center, preferring the side the
	// strip is moving to reveal.
	drawn: [2 * N + 1]int
	ndrawn := 0
	t := v.side_fade
	fade := t * t * (3 - 2 * t) // smoothstep
	side := -1 if v.offset > 0 else 1
	order: [2 * N + 1]int
	for k in 1 ..= N do order[2 * k - 1], order[2 * k] = side * k, -side * k
	outer: for r in order {
		c, w := centers[r + N], widths[r + N]
		if c + w / 2 < -1 || c - w / 2 > 1 do continue
		i := wrap(v, v.cur + r)
		for d in drawn[:ndrawn] do if d == i do continue outer
		drawn[ndrawn] = i
		ndrawn += 1
		draw_image(v, i, c, 1 if r == 0 else fade)
	}
}

@(private = "file")
draw_image :: proc(v: ^Viewer, i: int, center_x: f32, opacity: f32 = 1) {
	s, ok := v.slots[i]
	if !ok || s.tex.handle == nil || opacity <= 0 do return
	gfx.draw_quad(&v.r, s.tex, {center_x, 0, ndc_width(v, s.aspect) / 2, ndc_height(v, s.aspect) / 2}, opacity)
}

// With --stats, reports frame pacing for each animation: frames that took
// longer than 1.5 refresh intervals count as slow.
@(private = "file")
track_frame :: proc(v: ^Viewer, animating: bool) {
	if !v.opts.stats do return
	now := time.tick_now()
	if animating {
		if v.stats.frames > 0 {
			ms := time.duration_milliseconds(time.tick_diff(v.stats.prev, now))
			v.stats.worst_ms = max(v.stats.worst_ms, ms)
			if ms > 1500 / f64(v.refresh_hz) do v.stats.slow += 1
		}
		v.stats.frames += 1
		v.stats.prev = now
	} else if v.stats.frames > 0 {
		fmt.eprintfln("animation: %d frames, %d slow, worst %.1f ms (%.0f Hz)",
			v.stats.frames, v.stats.slow, v.stats.worst_ms, v.refresh_hz)
		v.stats = {}
	}
}
