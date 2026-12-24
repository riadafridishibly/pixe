package main

import "core:fmt"
import "core:math"
import "core:time"
import "anim"
import "gfx"
import "library"
import "platform"
import SDL "vendor:sdl3"

// Zoom, pan and rotation of the current image. Zoom is relative to fitting
// the window (1 = fit). Pan is the image center's offset from the window
// center in pixels, y down. Navigating to another image resets all of it.

ZOOM_MIN :: 0.1
ZOOM_MAX :: 50 // of fit; raised for an image whose actual size is further in
ZOOM_KEY_STEP :: 1.25
ZOOM_PER_WHEEL_LINE :: 0.1 // log zoom per line of a notched wheel
ZOOM_PER_POINT :: 0.01 // log zoom per point of trackpad scroll
ZOOM_SNAP :: 0.15 // a pinch ending below fit, or this far above it, lands on fit
PINCH_RUBBER :: 0.35 // below fit, a pinch moves zoom this much (in log zoom)
SMART_ZOOM_MIN :: 2 // smart zoom goes to actual pixels, or this much of fit if more
PAN_PER_WHEEL_LINE :: 0.15 // of the window height
PAN_KEY_STEP :: 0.1 // of the window size
FULL_RADIUS :: 0 // full-size textures kept on each side of the current one; each can be over 1 GB
TITLE_INTERVAL :: 100 * time.Millisecond // zoom percent in the title updates at most this often

View :: struct {
	zoom:      f32,
	pan:       [2]f32,
	turns:     int, // quarter turns clockwise, 0-3

	// Keyboard zoom eases toward `target`, keeping `anchor` (pixels from the
	// window center) fixed. `vel` is in log zoom per second.
	animating: bool,
	target:    f32,
	vel:       f32,
	anchor:    [2]f32,

	// During a pinch, `pinch` is the zoom the fingers ask for; below fit,
	// the shown zoom follows it with resistance and springs back on release.
	pinching:  bool,
	pinch:     f32,

	dragging:  bool,
	label:     int, // zoom percent for the window title
	label_due: bool, // label changed since the title was last set
	title_at:  time.Tick,
}

Full_State :: enum u8 {
	None,
	Requested,
	Done,
	Failed,
}

view_reset :: proc(v: ^Viewer) {
	v.view = {zoom = 1}
}

// Anything but the plain fitted image: the swipe strip is off while this holds.
view_transformed :: proc(v: ^Viewer) -> bool {
	return v.view.zoom != 1 || v.view.turns != 0 || v.view.animating
}

// The current image's slot, when it has a texture to transform.
@(private = "file")
current_image :: proc(v: ^Viewer) -> (^Slot, bool) {
	if v.n == 0 do return nil, false
	s, ok := &v.slots[id_at(v, v.cur)]
	if !ok || s.tex.handle == nil do return nil, false
	return s, true
}

// Width over height as drawn, after EXIF orientation and the user's turns.
shown_aspect :: proc(v: ^Viewer, s: Slot, pos: int) -> f32 {
	a := slot_aspect(s)
	return 1 / a if pos == v.cur && v.view.turns & 1 == 1 else a
}

// Size in pixels of an image with this aspect fitted to the window.
fit_size :: proc(v: ^Viewer, aspect: f32) -> [2]f32 {
	if aspect > v.pix_w / v.pix_h do return {v.pix_w, v.pix_w / aspect}
	return {v.pix_h * aspect, v.pix_h}
}

@(private = "file")
current_size :: proc(v: ^Viewer, s: Slot) -> [2]f32 {
	return fit_size(v, shown_aspect(v, s, v.cur)) * v.view.zoom
}

// The zoom at which one image pixel covers one screen pixel.
@(private = "file")
actual_zoom :: proc(v: ^Viewer, s: Slot) -> f32 {
	fit := fit_size(v, shown_aspect(v, s, v.cur))
	return f32(slot_px(s)) / max(fit.x, fit.y)
}

@(private = "file")
zoom_max :: proc(v: ^Viewer, s: Slot) -> f32 {
	return max(ZOOM_MAX, actual_zoom(v, s))
}

// Per axis, whether the current image is larger than the window, so the
// wheel, keys and drag have something to pan. Otherwise they navigate.
can_pan :: proc(v: ^Viewer) -> [2]bool {
	s, ok := current_image(v)
	if !ok do return {}
	size := current_size(v, s^)
	return {size.x > v.pix_w + 0.5, size.y > v.pix_h + 0.5}
}

// An image larger than the window can't be dragged past its edges; a
// smaller one stays centered on that axis.
@(private = "file")
clamp_pan :: proc(v: ^Viewer, s: Slot) {
	size := current_size(v, s)
	win := [2]f32{v.pix_w, v.pix_h}
	for i in 0 ..< 2 {
		limit := max(0, (size[i] - win[i]) / 2)
		v.view.pan[i] = clamp(v.view.pan[i], -limit, limit)
	}
}

// Settles the strip before the view leaves fit, so the image is centered.
@(private = "file")
begin_view_change :: proc(v: ^Viewer) {
	if v.state != .Idle do stop_strip(v)
}

// Sets the zoom, keeping the image point under `anchor` where it is.
@(private = "file")
apply_zoom :: proc(v: ^Viewer, s: ^Slot, anchor: [2]f32, zoom: f32) {
	z := clamp(zoom, ZOOM_MIN, zoom_max(v, s^))
	v.view.pan = anchor - (anchor - v.view.pan) * (z / v.view.zoom)
	v.view.zoom = z
	clamp_pan(v, s^)
	request_full_size(v)
	update_label(v, s^)
	v.dirty = true
}

// Recomputes the title's zoom percent, which depends on the fit size as well
// as the zoom. The title itself is set by view_title_tick.
@(private = "file")
update_label :: proc(v: ^Viewer, s: Slot) {
	if pct := zoom_percent(v, s); pct != v.view.label {
		v.view.label = pct
		v.view.label_due = true
	}
}

// Called once per loop: puts a changed zoom percent into the window title,
// at most every TITLE_INTERVAL, since a pinch or zoom animation changes it
// nearly every frame and each title change is an AppKit call.
view_title_tick :: proc(v: ^Viewer) {
	if !v.view.label_due || time.tick_since(v.view.title_at) < TITLE_INTERVAL do return
	v.view.label_due = false
	v.view.title_at = time.tick_now()
	set_title(v)
}

// Pinch, wheel and trackpad zoom: applied at once, anchored at the pointer.
zoom_at_pointer :: proc(v: ^Viewer, factor: f32) {
	s, ok := current_image(v)
	if !ok do return
	begin_view_change(v)
	v.view.animating = false
	apply_zoom(v, s, pointer(v), v.view.zoom * factor)
}

// Keyboard and smart zoom: eases toward `target`, keeping `anchor` (pixels
// from the window center) fixed. Repeated steps build on the target, so key
// repeat doesn't stall on the animation.
zoom_animated :: proc(v: ^Viewer, target: f32, relative := false, anchor := [2]f32{}) {
	s, ok := current_image(v)
	if !ok do return
	begin_view_change(v)
	base := v.view.target if v.view.animating else v.view.zoom
	t := clamp(base * target if relative else target, ZOOM_MIN, zoom_max(v, s^))
	if !v.view.animating do v.view.vel = 0
	v.view.animating = true
	v.view.target = t
	v.view.anchor = anchor
	v.dirty = true
}

zoom_to_fit :: proc(v: ^Viewer) {
	zoom_animated(v, 1)
}

zoom_to_actual :: proc(v: ^Viewer) {
	if s, ok := current_image(v); ok do zoom_animated(v, actual_zoom(v, s^))
}

// Below fit, the shown zoom follows the pinch with resistance: in log zoom,
// PINCH_RUBBER of the way.
@(private = "file")
rubber :: proc(pinch: f32) -> f32 {
	return pinch if pinch >= 1 else math.pow(pinch, PINCH_RUBBER)
}

pinch_begin :: proc(v: ^Viewer) {
	v.view.pinching = true
	// The inverse of rubber, so a pinch that starts below fit doesn't jump.
	z := v.view.target if v.view.animating else v.view.zoom
	v.view.pinch = z if z >= 1 else math.pow(z, 1 / PINCH_RUBBER)
}

pinch_update :: proc(v: ^Viewer, scale: f32) {
	if !v.view.pinching do pinch_begin(v) // in case the begin event was missed
	s, ok := current_image(v)
	if !ok do return
	v.view.pinch = clamp(v.view.pinch * scale, ZOOM_MIN, zoom_max(v, s^))
	begin_view_change(v)
	v.view.animating = false
	apply_zoom(v, s, pointer(v), rubber(v.view.pinch))
}

// A pinch that ends below fit, or just above it, springs back to fit: zooming
// out is how you get back to swiping between images.
pinch_end :: proc(v: ^Viewer) {
	v.view.pinching = false
	if v.view.zoom != 1 && v.view.zoom < 1 + ZOOM_SNAP do zoom_to_fit(v)
}

// Two-finger double-tap or double-click: from fit, zoom in on the pointer;
// from anywhere else, back to fit.
smart_zoom :: proc(v: ^Viewer) {
	s, ok := current_image(v)
	if !ok do return
	z := v.view.target if v.view.animating else v.view.zoom
	if z != 1 {
		zoom_to_fit(v)
	} else {
		zoom_animated(v, max(actual_zoom(v, s^), SMART_ZOOM_MIN), anchor = pointer(v))
	}
}

view_step :: proc(v: ^Viewer, dt: f32) {
	if !v.view.animating do return
	s, ok := current_image(v)
	if !ok {
		v.view.animating = false
		return
	}
	x := math.ln(v.view.zoom / v.view.target)
	anim.spring_step(&x, &v.view.vel, dt)
	if abs(x) < 0.001 && abs(v.view.vel) < 0.01 {
		v.view.animating = false
		apply_zoom(v, s, v.view.anchor, v.view.target)
	} else {
		apply_zoom(v, s, v.view.anchor, v.view.target * math.exp(x))
	}
}

pan_by :: proc(v: ^Viewer, d: [2]f32) {
	s, ok := current_image(v)
	if !ok do return
	v.view.pan += d
	clamp_pan(v, s^)
	v.dirty = true
}

// Arrow and hjkl keys: `dir` is the way the image moves.
pan_step :: proc(v: ^Viewer, dir: [2]f32) {
	pan_by(v, dir * [2]f32{v.pix_w, v.pix_h} * PAN_KEY_STEP)
}

// Notched wheel (lines) or a phase-less precise device (points).
pan_wheel :: proc(v: ^Viewer, se: platform.Scroll_Event) {
	d := [2]f32{se.dx, se.dy}
	if .Shift in se.mods && d.x == 0 do d = {d.y, 0} // macOS already does this for mice
	pan_by(v, d * (v.pix_w / v.pts_w if se.precise else PAN_PER_WHEEL_LINE * v.pix_h))
}

// Cmd + scroll.
zoom_scroll :: proc(v: ^Viewer, se: platform.Scroll_Event) {
	zoom_at_pointer(v, math.exp(zoom_dy(se) * (ZOOM_PER_POINT if se.precise else ZOOM_PER_WHEEL_LINE)))
}

// Scroll for zooming, positive to zoom in. A trackpad uses the device
// direction, so pushing two fingers up zooms in whether or not scrolling is
// "natural". A notched wheel zooms in when it scrolls up, as in browsers:
// tools such as Scroll Reverser flip a mouse's deltas without changing the
// event's natural-scrolling flag, so its device direction can't be trusted.
zoom_dy :: proc(se: platform.Scroll_Event) -> f32 {
	return -se.dy if se.precise && se.inverted else se.dy
}

// Quarter turns clockwise (negative: counter-clockwise), turning the
// offset with the image so the same part stays in view.
rotate :: proc(v: ^Viewer, dir: int) {
	s, ok := current_image(v)
	if !ok do return
	begin_view_change(v)
	if v.view.animating {
		// Finish the zoom around its anchor, so the pan matches it.
		v.view.animating = false
		apply_zoom(v, s, v.view.anchor, v.view.target)
	}
	p := v.view.pan
	v.view.pan = {-p.y, p.x} if dir > 0 else {p.y, -p.x}
	v.view.turns = (v.view.turns + (1 if dir > 0 else 3)) & 3
	clamp_pan(v, s^)
	request_full_size(v)
	update_label(v, s^)
	v.dirty = true
}

// Width in pixels of the current image fitted to the window; 0 without one.
current_fit_width :: proc(v: ^Viewer) -> f32 {
	s, ok := current_image(v)
	return fit_size(v, shown_aspect(v, s^, v.cur)).x if ok else 0
}

// Window resized: keep the zoom relative to fit and the image point at the
// window center in place. `old_fit` is current_fit_width before the resize.
view_resized :: proc(v: ^Viewer, old_fit: f32) {
	s, ok := current_image(v)
	if !ok || old_fit <= 0 do return
	v.view.pan *= current_fit_width(v) / old_fit
	clamp_pan(v, s^)
	request_full_size(v)
	update_label(v, s^)
}

// The mouse position, in pixels from the window center.
@(private = "file")
pointer :: proc(v: ^Viewer) -> [2]f32 {
	x, y: f32
	_ = SDL.GetMouseState(&x, &y)
	scale := v.pix_w / v.pts_w
	return {x * scale - v.pix_w / 2, y * scale - v.pix_h / 2}
}

// Rect (NDC) and texture mapping for the image at `pos`, drawn centered at
// `x` (NDC). Only the current image carries the view transform.
image_quad :: proc(v: ^Viewer, s: Slot, pos: int, x: f32) -> (rect: gfx.Rect, uv: gfx.UV_Basis) {
	size := fit_size(v, shown_aspect(v, s, pos))
	turns := 0
	center := [2]f32{x, 0}
	if pos == v.cur {
		size *= v.view.zoom
		turns = v.view.turns
		center += {v.view.pan.x * 2 / v.pix_w, -v.view.pan.y * 2 / v.pix_h}
	}
	_, orientation, _ := slot_texture(s)
	return {center.x, center.y, size.x / v.pix_w, size.y / v.pix_h}, gfx.uv_oriented(orientation, turns)
}

// Asks for the current image at full size once its texels are drawn larger
// than screen pixels. A RAW file is developed instead: always with the switch
// on RAW or adjustments set, otherwise once it is drawn larger than its
// preview (a full-size preview is decoded at full size first); again when it
// was developed with other adjustments. One develop at a time: the next one
// is asked for when it arrives. Only once the strip has come to rest, so
// images passed on the way aren't developed.
request_full_size :: proc(v: ^Viewer) {
	if v.state != .Idle do return
	s, ok := current_image(v)
	if !ok || s.full == .Requested || s.full == .Failed do return
	if s.full == .Done && (!s.raw || s.developed && s.adjust == v.adjust) do return
	size := current_size(v, s^)
	drawn := max(size.x, size.y)
	develop := s.raw && (v.raw_mode || s.developed || v.adjust != {} || drawn > f32(max(s.src_w, s.src_h)))
	if !develop {
		if s.full == .Done do return
		have := max(s.tex.w, s.tex.h)
		if have >= max(s.src_w, s.src_h) || drawn <= f32(have) do return
	}
	id := id_at(v, v.cur)
	if !v.scanning && library.is_remote(v.list, id) do return // no originals from other machines yet (#57)
	s.full = .Requested
	s.developing = develop
	// The file the slot shows, which the switch may have just moved away from.
	path := file_of(v, id, s.raw)
	loader_request(image_loader(v, path), path, id, -1 if v.scanning else v.cur, 0, raw = s.raw, develop = develop, adjust = v.adjust)
}

// The current image's shape or full size changed (developed, or the other
// file of a pair): keep the pan in range and the zoom label right.
view_content_changed :: proc(v: ^Viewer) {
	s, ok := current_image(v)
	if !ok do return
	clamp_pan(v, s^)
	update_label(v, s^)
}

// Frees full-size textures of images that are now more than FULL_RADIUS away.
drop_far_full_size :: proc(v: ^Viewer) {
	for id, &s in v.slots {
		if s.full == .None || abs(rel(v, pos_of(v, id))) <= FULL_RADIUS do continue
		gfx.texture_destroy(&v.r, &s.full_tex)
		s.full = .None
		s.developed, s.developing = false, false
	}
}

// Zoom relative to the image's actual size, in percent; 0 at fit.
@(private = "file")
zoom_percent :: proc(v: ^Viewer, s: Slot) -> int {
	return 0 if v.view.zoom == 1 else int(math.round(100 * v.view.zoom / actual_zoom(v, s)))
}

// " — 150%" while zoomed.
zoom_label :: proc(v: ^Viewer) -> string {
	return fmt.tprintf(" — %d%%", v.view.label) if v.view.label != 0 else ""
}
