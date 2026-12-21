package main

import "core:c/libc"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import "clay"
import "decode"
import "gfx"
import "library"
import "platform"
import "ui"
import SDL "vendor:sdl3"

// Image mode controls, laid out with Clay: a back button to the library on
// the left; on the right the JPEG | RAW switch, an adjust button for a RAW
// that opens a panel of develop settings, and an (i) button that slides in
// an info drawer over the image. The controls fade out when the mouse rests
// and come back when it moves; they stay while the drawer or panel is open.
//
// Sizes are points.

CHROME_INSET :: 16 // from the window edges
CHROME_H :: 36 // control height
CHROME_GAP :: 8 // between controls
CHROME_ICON :: 18
CHROME_TEXT :: 14
CHROME_IDLE :: 2 * time.Second // the mouse rests this long before the controls fade
CHROME_FADE_IN :: 0.12 // seconds
CHROME_FADE_OUT :: 0.4
DRAWER_W :: 320
DRAWER_PAD :: 20
DRAWER_SLIDE :: 0.22 // seconds
DRAWER_LABEL_W :: 104
COPIED_SHOWN :: 1500 * time.Millisecond // how long a copy button reads "Copied" or "Can't copy"
PANEL_W :: 280 // the adjust panel
PANEL_PAD :: 16
KNOB :: 16 // the exposure slider's knob
EXPOSURE_MAX :: 3 // EV either way

CHROME_BG :: clay.Color{0.08, 0.08, 0.09, 0.62}
CHROME_HOVER :: clay.Color{0.2, 0.2, 0.21, 0.8}
CHROME_EDGE :: clay.Color{1, 1, 1, 0.1}
CHROME_ON :: clay.Color{1, 1, 1, 0.2}
DRAWER_BG :: clay.Color{0.11, 0.11, 0.12, 0.94}

// What the pointer is over.
Chrome_Hit :: enum u8 {
	None,
	Back,
	Jpeg,
	Raw,
	Info,
	Close,
	Maps,
	Copy_Link,
	Copy_Image,
	Copy_Path,
	Adjust,
	Exposure,
	Wb_As_Shot,
	Wb_Auto,
	Wb_Daylight,
	Hl_Clip,
	Hl_Blend,
	Hl_Rebuild,
	Adjust_Reset,
	Control, // a control that does nothing when clicked, like the lone RAW tag
	Panel,
	Drawer,
}

// Elements by hit, in the order hits are tested: the drawer's own buttons
// before the drawer.
@(private = "file")
HIT_IDS := [Chrome_Hit]string {
	.None    = "",
	.Close   = "close",
	.Maps      = "maps",
	.Copy_Link  = "copy_link",
	.Copy_Image = "copy_image",
	.Copy_Path  = "copy_path",
	.Back    = "back",
	.Jpeg    = "jpeg",
	.Raw     = "raw",
	.Info    = "info",
	.Adjust       = "adjust",
	.Exposure     = "exposure",
	.Wb_As_Shot   = "wb_as_shot",
	.Wb_Auto      = "wb_auto",
	.Wb_Daylight  = "wb_daylight",
	.Hl_Clip      = "hl_clip",
	.Hl_Blend     = "hl_blend",
	.Hl_Rebuild   = "hl_rebuild",
	.Adjust_Reset = "adjust_reset",
	.Control = "status",
	.Panel   = "panel",
	.Drawer  = "drawer",
}

Chrome :: struct {
	layer:     ui.Layer,
	alpha:     f32, // 0..1, the controls' opacity
	drawer:    f32, // 0 closed .. 1 open, linear in time
	info_open: bool,
	adjust_open: bool, // the adjust panel, shown while the image is a RAW
	sliding:   bool, // dragging the exposure knob
	pointer:   [2]f32, // points
	inside:    bool, // pointer in the window
	moved_at:  time.Tick,
	hover:     Chrome_Hit,
	scroll:    [2]f32, // drawer scroll since the last layout, points
	copy_job:  ^Copy_Job, // Copy image running
	done_hit:  Chrome_Hit, // the copy button showing how its copy went
	done_ok:   bool,
	done_at:   time.Tick,
	// The shown file's size and date, read when it changes.
	stat_path: string,
	stat:      library.Stat,
	stat_ok:   bool,
}

chrome_init :: proc(v: ^Viewer) -> bool {
	v.chrome.inside = true
	v.chrome.moved_at = time.tick_now()
	return ui.layer_init(&v.chrome.layer, &v.text)
}

chrome_destroy :: proc(v: ^Viewer) {
	ui.layer_destroy(&v.chrome.layer)
	delete(v.chrome.stat_path)
}

@(private = "file")
chrome_target :: proc(v: ^Viewer) -> f32 {
	c := &v.chrome
	if v.mode != .Image || v.n == 0 do return 0
	if c.info_open || panel_shown(v) || c.hover != .None do return 1
	return 1 if c.inside && time.tick_since(c.moved_at) < CHROME_IDLE else 0
}

chrome_animating :: proc(v: ^Viewer) -> bool {
	c := &v.chrome
	return c.alpha != chrome_target(v) || c.drawer != (1 if c.info_open else 0)
}

chrome_step :: proc(v: ^Viewer, dt: f32) {
	c := &v.chrome
	want := chrome_target(v)
	alpha, drawer := c.alpha, c.drawer
	if c.alpha < want do c.alpha = min(want, c.alpha + dt / CHROME_FADE_IN)
	else if c.alpha > want do c.alpha = max(want, c.alpha - dt / CHROME_FADE_OUT)
	open: f32 = 1 if c.info_open else 0
	if c.drawer < open do c.drawer = min(open, c.drawer + dt / DRAWER_SLIDE)
	else if c.drawer > open do c.drawer = max(open, c.drawer - dt / DRAWER_SLIDE)
	if c.alpha != alpha || c.drawer != drawer do v.dirty = true
	copy_poll(v)
	trash_poll(v)
	// The idle loop wakes often enough for this to go back within 250 ms.
	if c.done_hit != .None && time.tick_since(c.done_at) >= COPIED_SHOWN {
		c.done_hit = .None
		v.dirty = true
	}
}

// Shows "Copied" (or "Can't copy") on a copy button for a moment.
chrome_copy_done :: proc(v: ^Viewer, hit: Chrome_Hit, ok: bool) {
	v.chrome.done_hit, v.chrome.done_ok, v.chrome.done_at = hit, ok, time.tick_now()
	v.dirty = true
}

// What the pointer is over in the last layout. Controls fading in or out
// count for hovering, which brings them back, but only take clicks once
// they are mostly visible, so a click on the image isn't lost to them.
@(private = "file")
hit_test :: proc(v: ^Viewer, down: bool) -> Chrome_Hit {
	c := &v.chrome
	if v.mode != .Image || !c.inside || max(c.alpha, c.drawer) <= (0.5 if down else 0.05) do return .None
	ui.layer_pointer(&c.layer, c.pointer, down)
	for id, hit in HIT_IDS {
		if hit == .None do continue
		if clay.PointerOver(clay.ID(id)) do return hit
	}
	return .None
}

// Mouse motion, in points.
chrome_motion :: proc(v: ^Viewer, x, y: f32) {
	c := &v.chrome
	c.pointer = {x, y}
	c.inside = true
	c.moved_at = time.tick_now()
	if c.sliding {
		exposure_at(v, x)
		return
	}
	hover := hit_test(v, false)
	if v.mode == .Image && (hover != c.hover || c.alpha < 1) do v.dirty = true
	c.hover = hover
}

// The left button went up.
chrome_release :: proc(v: ^Viewer) {
	v.chrome.sliding = false
}

chrome_leave :: proc(v: ^Viewer) {
	v.chrome.inside = false
	v.chrome.hover = .None
}

// A left click at x, y in points. Returns whether the controls took it.
chrome_click :: proc(v: ^Viewer, x, y: f32) -> bool {
	c := &v.chrome
	c.pointer = {x, y}
	c.inside = true
	hit := hit_test(v, true)
	switch hit {
	case .None:
		return false
	case .Back:
		if can_show_grid(v) do enter_grid(v)
	case .Jpeg, .Raw:
		if is_pair(v, id_at(v, v.cur)) do set_raw_mode(v, hit == .Raw)
	case .Info:
		chrome_toggle_info(v)
	case .Close:
		chrome_toggle_info(v)
	case .Maps, .Copy_Link:
		open_maps(v, copy = hit == .Copy_Link)
	case .Copy_Image:
		copy_image(v)
	case .Copy_Path:
		copy_path(v)
	case .Adjust:
		chrome_toggle_adjust(v)
	case .Exposure:
		c.sliding = true
		exposure_at(v, x)
	case .Wb_As_Shot, .Wb_Auto, .Wb_Daylight:
		a := v.adjust
		a.white_balance = .As_Shot if hit == .Wb_As_Shot else .Auto if hit == .Wb_Auto else .Daylight
		set_adjust(v, a)
	case .Hl_Clip, .Hl_Blend, .Hl_Rebuild:
		a := v.adjust
		a.highlights = .Clip if hit == .Hl_Clip else .Blend if hit == .Hl_Blend else .Reconstruct
		set_adjust(v, a)
	case .Adjust_Reset:
		set_adjust(v, {})
	case .Control, .Panel, .Drawer:
	}
	v.dirty = true
	return true
}

chrome_toggle_info :: proc(v: ^Viewer) {
	v.chrome.info_open = !v.chrome.info_open
	v.chrome.adjust_open = false
	v.chrome.moved_at = time.tick_now()
	v.dirty = true
}

chrome_toggle_adjust :: proc(v: ^Viewer) {
	v.chrome.adjust_open = !v.chrome.adjust_open
	v.chrome.info_open = false
	v.chrome.moved_at = time.tick_now()
	v.dirty = true
}

// Opens the current image's location in Google Maps, or copies the link.
open_maps :: proc(v: ^Viewer, copy: bool) {
	s, ok := &v.slots[id_at(v, v.cur)]
	if !ok || !s.exif.has_gps do return
	url := maps_url(s.exif.lat, s.exif.lon)
	if !copy {
		if !SDL.OpenURL(url) do log.warnf("can't open %s: %s", url, SDL.GetError())
		return
	}
	ok = SDL.SetClipboardText(url)
	if !ok do log.warnf("can't copy to the clipboard: %s", SDL.GetError())
	chrome_copy_done(v, .Copy_Link, ok)
}

// Closes the adjust panel if it is shown. Returns whether it was.
chrome_close_panel :: proc(v: ^Viewer) -> bool {
	if !panel_shown(v) do return false
	v.chrome.adjust_open = false
	v.dirty = true
	return true
}

// Leaving image mode: the drawer closes, and the controls start hidden
// next time unless the mouse moves.
chrome_reset :: proc(v: ^Viewer) {
	c := &v.chrome
	c.info_open = false
	c.adjust_open = false
	c.sliding = false
	c.drawer = 0
	c.alpha = 0
	c.hover = .None
	c.moved_at = {}
}

// Takes scroll events over the open drawer or adjust panel. Returns whether
// it did.
chrome_scroll :: proc(v: ^Viewer, se: platform.Scroll_Event) -> bool {
	c := &v.chrome
	if v.mode != .Image || v.gesture != .None || v.state == .Tracking do return false
	// Over the adjust panel: taken, so the image behind it doesn't zoom or move.
	if panel_shown(v) && (c.hover == .Panel || c.hover >= .Exposure && c.hover <= .Adjust_Reset) do return true
	if c.drawer == 0 || c.hover != .Drawer && c.hover != .Close do return false
	if se.mods & {.Cmd, .Ctrl} != {} do return true
	// Clay scrolls 10 points per unit.
	d := [2]f32{se.dx, se.dy} if se.precise else [2]f32{se.dx, se.dy} * WHEEL_LINE
	c.scroll += d / 10
	v.dirty = true
	return true
}

// ---- layout ----

@(private = "file")
icon_text :: proc(i: ui.Icon) -> string {
	buf, n := utf8.encode_rune(rune(i))
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
text_cfg :: proc(size: u16, color: ui.Color, font := ui.Font.Medium) -> ^clay.TextElementConfig {
	return clay.TextConfig({textColor = color, fontId = u16(font), fontSize = size, wrapMode = .None})
}

@(private = "file")
icon :: proc(i: ui.Icon, size: u16 = CHROME_ICON, color := ui.FG) {
	clay.TextDynamic(icon_text(i), text_cfg(size, color, .Icons))
}

@(private = "file")
pill :: proc(hover: bool) -> clay.Color {
	return CHROME_HOVER if hover else CHROME_BG
}

// Lays out the controls and queues their drawing. Call between the image
// drawing's layout and ui.flush.
layout_chrome :: proc(v: ^Viewer) {
	c := &v.chrome
	if c.alpha <= 0 && c.drawer <= 0 {
		c.scroll = {}
		c.hover = .None
		return
	}
	scale := v.pix_w / v.pts_w
	ui.layer_begin(&c.layer, v.pts_w, v.pts_h, scale, c.pointer, false, c.scroll, 1.0 / 60)
	c.scroll = {}
	slide := ease_out(c.drawer)

	if clay.UI()({
		id = clay.ID("root"),
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingGrow({})},
			padding = clay.PaddingAll(CHROME_INSET),
		},
	}) {
		if clay.UI()({
			id = clay.ID("bar"),
			layout = {
				sizing = {width = clay.SizingGrow({})},
				padding = {right = u16(math.round(slide * (DRAWER_W + CHROME_GAP)))},
				childGap = CHROME_GAP,
				childAlignment = {y = .Center},
			},
		}) {
			if can_show_grid(v) do layout_back(v)
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
			layout_switch(v)
			if shows_raw(v) do layout_adjust_button(v)
			layout_info_button(v)
		}
		if c.drawer > 0 do layout_drawer(v, slide)
		if panel_shown(v) do layout_panel(v)
	}
	ui.layer_end(&c.layer)
	// The layout moved under a still pointer (the drawer sliding in, a
	// control appearing): hover follows without waiting for motion.
	if hover := hit_test(v, false); hover != c.hover {
		c.hover = hover
		v.dirty = true
	}
}

@(private = "file")
ease_out :: proc(t: f32) -> f32 {
	u := 1 - t
	return 1 - u * u * u
}

@(private = "file")
fade :: proc(col: clay.Color, a: f32) -> clay.Color {
	return {col.r, col.g, col.b, col.a * a}
}

@(private = "file")
layout_back :: proc(v: ^Viewer) {
	a := v.chrome.alpha
	if clay.UI()({
		id = clay.ID("back"),
		layout = {
			sizing = {height = clay.SizingFixed(CHROME_H)},
			padding = {left = 10, right = 16},
			childGap = 4,
			childAlignment = {y = .Center},
		},
		backgroundColor = fade(pill(v.chrome.hover == .Back), a),
		cornerRadius = clay.CornerRadiusAll(CHROME_H / 2),
		border = {color = fade(CHROME_EDGE, a), width = clay.BorderOutside(1)},
	}) {
		icon(.Chevron_Left, color = fade(ui.FG, a))
		clay.Text("Library", text_cfg(CHROME_TEXT, fade(ui.FG, a)))
	}
}

// The JPEG | RAW switch for RAW+JPEG pairs, a RAW tag for a lone RAW file,
// and whether the RAW is being developed.
@(private = "file")
layout_switch :: proc(v: ^Viewer) {
	if v.n == 0 || v.state == .Tracking || v.state == .Momentum do return
	id := id_at(v, v.cur)
	if v.scanning || !(id in v.slots) do return
	pair := is_pair(v, id)
	if !pair && !wants_raw(v, id) do return
	a := v.chrome.alpha
	raw := v.raw_mode || !pair

	s := v.slots[id]
	status: string
	color := ui.DIM
	if s.raw && s.developing {
		#partial switch s.full {
		case .Requested:
			status = "developing…"
		case .Failed:
			status, color = "can't develop", ui.WARN
		}
	}
	if status != "" {
		if clay.UI()({
			layout = {sizing = {height = clay.SizingFixed(CHROME_H)}, padding = {left = 14, right = 14}, childAlignment = {y = .Center}},
			backgroundColor = fade(CHROME_BG, a),
			cornerRadius = clay.CornerRadiusAll(CHROME_H / 2),
		}) {
			clay.TextDynamic(status, text_cfg(13, fade(color, a), .Medium))
		}
	}

	if clay.UI()({
		id = clay.ID("status"),
		layout = {sizing = {height = clay.SizingFixed(CHROME_H)}, padding = clay.PaddingAll(3), childAlignment = {y = .Center}},
		backgroundColor = fade(CHROME_BG, a),
		cornerRadius = clay.CornerRadiusAll(CHROME_H / 2),
		border = {color = fade(CHROME_EDGE, a), width = clay.BorderOutside(1)},
	}) {
		segment :: proc(v: ^Viewer, name: string, label: string, hit: Chrome_Hit, on, interactive: bool) {
			a := v.chrome.alpha
			bg: clay.Color
			if on do bg = CHROME_ON
			else if interactive && v.chrome.hover == hit do bg = {1, 1, 1, 0.08}
			if clay.UI()({
				id = clay.ID(name),
				layout = {sizing = {height = clay.SizingGrow({})}, padding = {left = 14, right = 14}, childAlignment = {y = .Center}},
				backgroundColor = fade(bg, a),
				cornerRadius = clay.CornerRadiusAll((CHROME_H - 6) / 2),
			}) {
				clay.TextDynamic(label, text_cfg(13, fade(ui.FG if on || !interactive else ui.DIM, a), .Semibold))
			}
		}
		if pair do segment(v, "jpeg", "JPEG", .Jpeg, !raw, true)
		// A lone RAW's tag isn't a switch: its id isn't one hit_test knows.
		segment(v, "raw" if pair else "raw_tag", "RAW", .Raw, raw && pair, pair)
	}
}

@(private = "file")
layout_info_button :: proc(v: ^Viewer) {
	a := max(v.chrome.alpha, v.chrome.drawer)
	on := v.chrome.info_open
	bg := CHROME_ON if on else pill(v.chrome.hover == .Info)
	if on && v.chrome.hover == .Info do bg = {1, 1, 1, 0.28}
	if clay.UI()({
		id = clay.ID("info"),
		layout = {
			sizing = {clay.SizingFixed(CHROME_H), clay.SizingFixed(CHROME_H)},
			childAlignment = {.Center, .Center},
		},
		backgroundColor = fade(bg, a),
		cornerRadius = clay.CornerRadiusAll(CHROME_H / 2),
		border = {color = fade(CHROME_EDGE, a), width = clay.BorderOutside(1)},
	}) {
		icon(.Info, color = fade(ui.FG, a))
	}
}

// Whether the current image is shown from a RAW file that can be developed
// here (not one on another machine, #57).
shows_raw :: proc(v: ^Viewer) -> bool {
	if v.n == 0 do return false
	id := id_at(v, v.cur)
	s, ok := v.slots[id]
	return ok && s.raw && (v.scanning || !library.is_remote(v.list, id))
}

@(private = "file")
panel_shown :: proc(v: ^Viewer) -> bool {
	return v.chrome.adjust_open && shows_raw(v)
}

// Develops the current RAW (and any RAW after it) with `a`.
set_adjust :: proc(v: ^Viewer, a: decode.Adjustments) {
	if a == v.adjust do return
	v.adjust = a
	// A develop that failed gets one more try with the new settings.
	if s, ok := &v.slots[id_at(v, v.cur)]; ok && s.full == .Failed do s.full = .Done if s.full_tex.handle != nil else .None
	request_full_size(v)
	v.dirty = true
}

// Sets the exposure from the pointer's x over the slider, in 0.1 EV steps.
@(private = "file")
exposure_at :: proc(v: ^Viewer, x: f32) {
	clay.SetCurrentContext(v.chrome.layer.ctx)
	e := clay.GetElementData(clay.ID("exposure"))
	if !e.found do return
	b := e.boundingBox
	t := clamp((x - b.x - KNOB / 2) / max(b.width - KNOB, 1), 0, 1)
	a := v.adjust
	a.exposure = math.round((2 * t - 1) * EXPOSURE_MAX * 10) / 10
	set_adjust(v, a)
}

@(private = "file")
layout_adjust_button :: proc(v: ^Viewer) {
	a := v.chrome.alpha
	on := v.chrome.adjust_open
	bg := CHROME_ON if on else pill(v.chrome.hover == .Adjust)
	if on && v.chrome.hover == .Adjust do bg = {1, 1, 1, 0.28}
	if clay.UI()({
		id = clay.ID("adjust"),
		layout = {
			sizing = {clay.SizingFixed(CHROME_H), clay.SizingFixed(CHROME_H)},
			childAlignment = {.Center, .Center},
		},
		backgroundColor = fade(bg, a),
		cornerRadius = clay.CornerRadiusAll(CHROME_H / 2),
		border = {color = fade(CHROME_EDGE, a), width = clay.BorderOutside(1)},
	}) {
		icon(.Sliders, color = fade(ui.FG, a))
	}
}

// The develop settings, under the buttons on the right.
@(private = "file")
layout_panel :: proc(v: ^Viewer) {
	c := &v.chrome
	a := c.alpha
	adj := v.adjust
	if clay.UI()({
		id = clay.ID("panel"),
		floating = {
			attachTo = .Parent,
			attachment = {element = .RightTop, parent = .RightTop},
			offset = {-CHROME_INSET, CHROME_INSET + CHROME_H + CHROME_GAP},
			zIndex = 1,
		},
		layout = {
			sizing = {width = clay.SizingFixed(PANEL_W)},
			padding = {left = PANEL_PAD, right = 10, top = 10, bottom = PANEL_PAD},
			childGap = 10,
			layoutDirection = .TopToBottom,
		},
		backgroundColor = fade(DRAWER_BG, a),
		cornerRadius = clay.CornerRadiusAll(14),
		border = {color = fade(CHROME_EDGE, a), width = clay.BorderOutside(1)},
	}) {
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}, childAlignment = {y = .Center}}}) {
			clay.Text("Develop", text_cfg(16, fade(ui.FG, a), .Semibold))
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
			changed := adj != {}
			if clay.UI()({
				id = clay.ID("adjust_reset"),
				layout = {sizing = {clay.SizingFixed(32), clay.SizingFixed(32)}, childAlignment = {.Center, .Center}},
				backgroundColor = fade({1, 1, 1, 0.1} if changed && c.hover == .Adjust_Reset else {}, a),
				cornerRadius = clay.CornerRadiusAll(16),
			}) {
				icon(.Reset, 16, fade(ui.FG if changed && c.hover == .Adjust_Reset else ui.DIM if changed else ui.FAINT, a))
			}
		}
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}, padding = {right = 6}, childGap = 6, layoutDirection = .TopToBottom}}) {
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {
				clay.Text("Exposure", text_cfg(13, fade(ui.DIM, a)))
				if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
				ev := adj.exposure
				label := "0.0 EV" if ev == 0 else fmt.tprintf("%s%.1f EV", "+" if ev > 0 else "−", abs(ev))
				clay.TextDynamic(label, text_cfg(13, fade(ui.FG, a)))
			}
			layout_slider(v, adj.exposure / EXPOSURE_MAX * 0.5 + 0.5, a)
		}
		choices(v, "White balance", {{"As shot", "wb_as_shot", .Wb_As_Shot}, {"Auto", "wb_auto", .Wb_Auto}, {"Daylight", "wb_daylight", .Wb_Daylight}},
			Chrome_Hit.Wb_As_Shot + Chrome_Hit(adj.white_balance), a)
		hl := Chrome_Hit.Hl_Clip
		#partial switch adj.highlights {
		case .Blend:
			hl = .Hl_Blend
		case .Reconstruct:
			hl = .Hl_Rebuild
		}
		choices(v, "Highlights", {{"Clip", "hl_clip", .Hl_Clip}, {"Blend", "hl_blend", .Hl_Blend}, {"Rebuild", "hl_rebuild", .Hl_Rebuild}}, hl, a)
	}
}

// A slider at t (0..1): a thin track with a round knob, in a row tall
// enough to grab.
@(private = "file")
layout_slider :: proc(v: ^Viewer, t: f32, a: f32) {
	track :: PANEL_W - PANEL_PAD - 10 - 6 - KNOB // the panel's inner width, less the knob
	hover := v.chrome.hover == .Exposure || v.chrome.sliding
	bar :: proc(w: clay.SizingAxis, col: clay.Color) {
		if clay.UI()({layout = {sizing = {w, clay.SizingFixed(4)}}, backgroundColor = col, cornerRadius = clay.CornerRadiusAll(2)}) {}
	}
	if clay.UI()({
		id = clay.ID("exposure"),
		layout = {sizing = {clay.SizingGrow({}), clay.SizingFixed(24)}, childAlignment = {y = .Center}},
	}) {
		bar(clay.SizingFixed(math.round(t * track)), fade(ui.TRACK, a))
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(KNOB), clay.SizingFixed(KNOB)}},
			backgroundColor = fade(ui.FG if hover else ui.DIM, a),
			cornerRadius = clay.CornerRadiusAll(KNOB / 2),
		}) {}
		bar(clay.SizingGrow({}), fade(ui.TRACK, a))
	}
}

@(private = "file")
Choice :: struct {
	label, id: string,
	hit:       Chrome_Hit,
}

// A labeled row of segments, one of them on.
@(private = "file")
choices :: proc(v: ^Viewer, title: string, items: []Choice, on: Chrome_Hit, a: f32) {
	if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}, padding = {right = 6}, childGap = 6, layoutDirection = .TopToBottom}}) {
		clay.TextDynamic(title, text_cfg(13, fade(ui.DIM, a)))
		if clay.UI()({
			layout = {sizing = {clay.SizingGrow({}), clay.SizingFixed(32)}, padding = clay.PaddingAll(3)},
			backgroundColor = fade({1, 1, 1, 0.06}, a),
			cornerRadius = clay.CornerRadiusAll(16),
		}) {
			for it in items {
				bg: clay.Color
				if it.hit == on do bg = CHROME_ON
				else if v.chrome.hover == it.hit do bg = {1, 1, 1, 0.08}
				if clay.UI()({
					id = clay.ID(it.id),
					layout = {sizing = {clay.SizingGrow({}), clay.SizingGrow({})}, childAlignment = {.Center, .Center}},
					backgroundColor = fade(bg, a),
					cornerRadius = clay.CornerRadiusAll(13),
				}) {
					clay.TextDynamic(it.label, text_cfg(13, fade(ui.FG if it.hit == on else ui.DIM, a), .Semibold if it.hit == on else .Medium))
				}
			}
		}
	}
}

@(private = "file")
Info_Row :: struct {
	label, value: string,
}

@(private = "file")
layout_drawer :: proc(v: ^Viewer, slide: f32) {
	c := &v.chrome
	a := min(1, c.drawer * 3) // fades in over the first third of the slide
	if clay.UI()({
		id = clay.ID("drawer"),
		floating = {
			attachTo = .Parent,
			attachment = {element = .RightTop, parent = .RightTop},
			offset = {(1 - slide) * (DRAWER_W + CHROME_INSET + 8) - CHROME_INSET, CHROME_INSET},
			zIndex = 1,
		},
		layout = {
			sizing = {clay.SizingFixed(DRAWER_W), clay.SizingFixed(max(v.pts_h - 2 * CHROME_INSET, 0))},
			layoutDirection = .TopToBottom,
		},
		backgroundColor = fade(DRAWER_BG, a),
		cornerRadius = clay.CornerRadiusAll(14),
		border = {color = fade(CHROME_EDGE, a), width = clay.BorderOutside(1)},
	}) {
		// Header
		if clay.UI()({
			layout = {
				sizing = {width = clay.SizingGrow({})},
				padding = {left = DRAWER_PAD, right = 12, top = 12, bottom = 4},
				childAlignment = {y = .Center},
			},
		}) {
			clay.Text("Info", text_cfg(16, fade(ui.FG, a), .Semibold))
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
			if clay.UI()({
				id = clay.ID("close"),
				layout = {sizing = {clay.SizingFixed(32), clay.SizingFixed(32)}, childAlignment = {.Center, .Center}},
				backgroundColor = fade({1, 1, 1, 0.1} if c.hover == .Close else {}, a),
				cornerRadius = clay.CornerRadiusAll(16),
			}) {
				icon(.Close, 16, fade(ui.DIM if c.hover != .Close else ui.FG, a))
			}
		}
		// Body, scrolling
		if clay.UI()({
			id = clay.ID("drawer_body"),
			layout = {
				sizing = {clay.SizingGrow({}), clay.SizingGrow({})},
				padding = {left = DRAWER_PAD, right = DRAWER_PAD, top = 8, bottom = DRAWER_PAD},
				childGap = 6,
				layoutDirection = .TopToBottom,
			},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			layout_info(v, a)
		}
	}
}

@(private = "file")
layout_info :: proc(v: ^Viewer, a: f32) {
	if v.n == 0 do return
	t := &v.text
	scale := v.pix_w / v.pts_w
	inner :: DRAWER_W - 2 * DRAWER_PAD
	// Clay wraps at spaces only, so long names and paths are cut to fit here.
	fit :: proc(t: ^ui.Text, s: string, size: f32, font: ui.Font, scale: f32, left: bool) -> string {
		w := f32(inner) * scale
		return ui.fit_left(t, s, size * scale, w, font) if left else ui.fit_right(t, s, size * scale, w, font)
	}

	id := id_at(v, v.cur)
	path, raw := source_of(v, id, context.temp_allocator)
	name := filepath.base(path)
	dir := filepath.dir(path)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	if home != "" && under(dir, home) {
		dir = strings.concatenate({"~", dir[len(home):]}, context.temp_allocator)
	}

	clay.TextDynamic(fit(t, name, 16, .Semibold, scale, false), text_cfg(16, fade(ui.FG, a), .Semibold))
	clay.TextDynamic(fit(t, dir, 13, .Regular, scale, true), text_cfg(13, fade(ui.DIM, a), .Regular))
	if clay.UI()({layout = {padding = {top = 10}, childGap = 8}}) {
		copy_button(v, "copy_image", .Copy_Image, "Copy image", a)
		copy_button(v, "copy_path", .Copy_Path, "Copy path", a)
	}
	rule(a)

	rows: [dynamic]Info_Row
	rows.allocator = context.temp_allocator
	s, loaded := v.slots[id]
	if loaded && s.err == .None && s.tex.handle != nil {
		w, h := s.src_w, s.src_h
		turned := gfx.swaps_axes(s.orientation)
		if s.full_tex.handle != nil {
			w, h = s.full_w, s.full_h
			turned = gfx.swaps_axes(s.full_orientation)
		}
		if turned do w, h = h, w
		dims := fmt.tprintf("%d × %d", w, h)
		mp := f64(w) * f64(h) / 1e6
		if s.raw && !s.developed do dims = fmt.tprintf("%s (preview)", dims)
		append(&rows, Info_Row{"Size", dims})
		append(&rows, Info_Row{"Megapixels", fmt.tprintf("%.1f MP", mp)})
	}
	if st, ok := stat_of(v, path); ok {
		append(&rows, Info_Row{"File size", file_size(st.size)})
		append(&rows, Info_Row{"Modified", local_date(st.mtime)})
	}
	append(&rows, Info_Row{"Type", file_type(v, id)})
	if loaded && s.raw {
		append(&rows, Info_Row{"Showing", "Developed RAW" if s.developed else "Embedded preview"})
	} else if raw {
		append(&rows, Info_Row{"Showing", "RAW"})
	}
	if loaded && s.err == .None {
		append(&rows, Info_Row{"Color", "sRGB" if s.transform == nil || s.developed else "Embedded profile"})
		if o := s.orientation; o > 1 && !s.developed do append(&rows, Info_Row{"Orientation", orientation_name(o)})
	}
	total := fmt.tprint(v.n) if !v.scanning else "…"
	append(&rows, Info_Row{"Position", fmt.tprintf("%d of %s", v.cur + 1, total)})

	layout_rows(rows[:], a)
	if loaded && s.has_exif do layout_camera(v, &s.exif, a)
}

// A label column and a value column, which wraps at spaces.
@(private = "file")
layout_rows :: proc(rows: []Info_Row, a: f32) {
	for r in rows {
		if clay.UI()({
			layout = {sizing = {width = clay.SizingGrow({})}, padding = {top = 5, bottom = 5}, childGap = 8},
		}) {
			if clay.UI()({layout = {sizing = {width = clay.SizingFixed(DRAWER_LABEL_W)}}}) {
				clay.TextDynamic(r.label, text_cfg(13, fade(ui.DIM, a), .Regular))
			}
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {
				clay.TextDynamic(r.value, clay.TextConfig({textColor = fade(ui.FG, a), fontId = u16(ui.Font.Medium), fontSize = 13}))
			}
		}
	}
}

@(private = "file")
rule :: proc(a: f32) {
	if clay.UI()({layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(12)}}}) {}
	if clay.UI()({layout = {sizing = {clay.SizingGrow({}), clay.SizingFixed(1)}}, backgroundColor = fade(ui.RULE, a)}) {}
	if clay.UI()({layout = {sizing = {width = clay.SizingGrow({}), height = clay.SizingFixed(8)}}}) {}
}

// Camera, lens and exposure from the EXIF, then where it was taken. Fields
// the file doesn't record are left out. Values are copied to the temp
// allocator: Clay keeps them until the frame is drawn, after `e` is gone.
@(private = "file")
layout_camera :: proc(v: ^Viewer, e: ^decode.Exif, a: f32) {
	rows: [dynamic]Info_Row
	rows.allocator = context.temp_allocator
	tmp :: proc(s: string) -> string {return strings.clone(s, context.temp_allocator)}

	if cam := camera_name(decode.exif_text(&e.make), decode.exif_text(&e.model)); cam != "" do append(&rows, Info_Row{"Camera", cam})
	if e.lens.len > 0 do append(&rows, Info_Row{"Lens", tmp(decode.exif_text(&e.lens))})
	parts: [dynamic]string
	parts.allocator = context.temp_allocator
	if e.f_number > 0 do append(&parts, fmt.tprintf("f/%s", f_number(e.f_number)))
	if e.exposure > 0 do append(&parts, shutter(e.exposure))
	if e.iso > 0 do append(&parts, fmt.tprintf("ISO %d", e.iso))
	if len(parts) > 0 do append(&rows, Info_Row{"Exposure", strings.join(parts[:], " · ", context.temp_allocator)})
	if e.focal > 0 {
		focal := fmt.tprintf("%s mm", short_num(e.focal))
		if e.focal_35 > 0 && f32(e.focal_35) != math.round(e.focal) do focal = fmt.tprintf("%s (%d mm equiv.)", focal, e.focal_35)
		append(&rows, Info_Row{"Focal length", focal})
	}
	if e.has_bias && abs(e.bias) >= 0.05 {
		append(&rows, Info_Row{"Compensation", fmt.tprintf("%s%.1f EV", "+" if e.bias > 0 else "−", abs(e.bias))})
	}
	if name := program_name(e.program); name != "" do append(&rows, Info_Row{"Mode", name})
	if name := metering_name(e.metering); name != "" do append(&rows, Info_Row{"Metering", name})
	if e.flash >= 0 do append(&rows, Info_Row{"Flash", "Fired" if e.flash & 1 != 0 else "Off"})
	if taken := taken_date(decode.exif_text(&e.taken), decode.exif_text(&e.offset)); taken != "" do append(&rows, Info_Row{"Taken", taken})
	if e.software.len > 0 do append(&rows, Info_Row{"Software", tmp(decode.exif_text(&e.software))})
	if len(rows) == 0 && !e.has_gps do return

	rule(a)
	layout_rows(rows[:], a)
	if !e.has_gps do return
	coords := fmt.tprintf("%.5f° %s, %.5f° %s", abs(e.lat), "N" if e.lat >= 0 else "S", abs(e.lon), "E" if e.lon >= 0 else "W")
	layout_rows([]Info_Row{{"Location", coords}}, a)
	if clay.UI()({layout = {padding = {top = 6}, childGap = 8}}) {
		link_button(v, "maps", .Maps, .Map_Pin, "Google Maps", a)
		copy_button(v, "copy_link", .Copy_Link, "Copy link", a)
	}
}

// A copy button: "Copying…" while an image copy runs, then "Copied" or
// "Can't copy" for a moment.
@(private = "file")
copy_button :: proc(v: ^Viewer, id: string, hit: Chrome_Hit, label: string, a: f32) {
	c := &v.chrome
	switch {
	case hit == .Copy_Image && c.copy_job != nil:
		link_button(v, id, hit, .Copy, "Copying…", a)
	case c.done_hit == hit && c.done_ok:
		link_button(v, id, hit, .Check, "Copied", a)
	case c.done_hit == hit:
		link_button(v, id, hit, .Close, "Can't copy", a)
	case:
		link_button(v, id, hit, .Copy, label, a)
	}
}

@(private = "file")
link_button :: proc(v: ^Viewer, id: string, hit: Chrome_Hit, which: ui.Icon, label: string, a: f32) {
	hover := v.chrome.hover == hit
	if clay.UI()({
		id = clay.ID(id),
		layout = {
			sizing = {height = clay.SizingFixed(32)},
			padding = {left = 10, right = 14},
			childGap = 6,
			childAlignment = {y = .Center},
		},
		backgroundColor = fade({1, 1, 1, 0.16} if hover else {1, 1, 1, 0.08}, a),
		cornerRadius = clay.CornerRadiusAll(16),
	}) {
		icon(which, 15, fade(ui.FG, a))
		clay.TextDynamic(label, text_cfg(13, fade(ui.FG, a)))
	}
}

// A Google Maps link to a point, which works in any browser.
@(private = "file")
maps_url :: proc(lat, lon: f64) -> cstring {
	return fmt.ctprintf("https://www.google.com/maps/search/?api=1&query=%.6f,%.6f", lat, lon)
}

// "Sony ILCE-6400" from "SONY" and "ILCE-6400"; "Canon EOS R5" from "Canon"
// and "Canon EOS R5". The make is cut to its first word and loses its
// shouting or all-lowercase spelling ("NIKON CORPORATION" -> "Nikon").
@(private = "file")
camera_name :: proc(make, model: string) -> string {
	brand := strings.trim_space(make)
	if i := strings.index_byte(brand, ' '); i > 0 do brand = brand[:i]
	if len(brand) > 2 && (strings.to_upper(brand, context.temp_allocator) == brand || strings.to_lower(brand, context.temp_allocator) == brand) {
		brand = strings.concatenate({strings.to_upper(brand[:1], context.temp_allocator), strings.to_lower(brand[1:], context.temp_allocator)}, context.temp_allocator)
	}
	name := strings.trim_space(model)
	if brand != "" && len(name) >= len(brand) && strings.equal_fold(name[:len(brand)], brand) && (len(name) == len(brand) || name[len(brand)] == ' ') {
		name = strings.trim_space(name[len(brand):])
	}
	switch {
	case brand == "":
		return strings.clone(name, context.temp_allocator)
	case name == "":
		return strings.clone(brand, context.temp_allocator)
	}
	return strings.concatenate({brand, " ", name}, context.temp_allocator)
}

// 1.8 -> "1.8", 4.0 -> "4", 85 -> "85".
@(private = "file")
short_num :: proc(x: f32) -> string {
	r := math.round(x * 10) / 10
	return fmt.tprintf("%.0f", r) if r == math.round(r) else fmt.tprintf("%.1f", r)
}

// 1/160 s and 1/2.5 s below half a second, 0.5 s and up as decimals.
@(private = "file")
shutter :: proc(t: f32) -> string {
	if t >= 0.5 do return fmt.tprintf("%s s", short_num(t))
	d := 1 / t
	if abs(d - math.round(d)) < 0.05 do return fmt.tprintf("1/%.0f s", d)
	return fmt.tprintf("1/%.1f s", d)
}

// 1.8 -> "1.8", 4.0 -> "4"; below 1 with two decimals, as lenses are named
// (f/0.95).
@(private = "file")
f_number :: proc(f: f32) -> string {
	if f >= 1 do return short_num(f)
	s := fmt.tprintf("%.2f", f)
	return strings.trim_right(strings.trim_right(s, "0"), ".")
}

@(private = "file")
program_name :: proc(p: int) -> string {
	switch p {
	case 1: return "Manual"
	case 2: return "Program"
	case 3: return "Aperture priority"
	case 4: return "Shutter priority"
	case 5: return "Creative"
	case 6: return "Action"
	case 7: return "Portrait"
	case 8: return "Landscape"
	}
	return ""
}

@(private = "file")
metering_name :: proc(m: int) -> string {
	switch m {
	case 1: return "Average"
	case 2: return "Center-weighted"
	case 3: return "Spot"
	case 4: return "Multi-spot"
	case 5: return "Multi-segment"
	case 6: return "Partial"
	}
	return ""
}

// "11 Jan 2025, 19:28 (+06:00)" from "2025:01:11 19:28:15" and "+06:00",
// as the camera's clock read it.
@(private = "file")
taken_date :: proc(taken, offset: string) -> string {
	if len(taken) < 16 || taken[4] != ':' || taken[7] != ':' || taken[10] != ' ' do return ""
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	month, ok := strconv.parse_int(taken[5:7])
	day, dok := strconv.parse_int(taken[8:10])
	if !ok || !dok || month < 1 || month > 12 do return ""
	s := fmt.tprintf("%d %s %s, %s", day, MONTHS[month - 1], taken[:4], taken[11:16])
	if offset != "" do s = fmt.tprintf("%s (%s)", s, offset)
	return s
}

// Size and modification time of the shown file, read once per file.
@(private = "file")
stat_of :: proc(v: ^Viewer, path: string) -> (library.Stat, bool) {
	c := &v.chrome
	if path == c.stat_path do return c.stat, c.stat_ok
	delete(c.stat_path)
	c.stat_path = strings.clone(path)
	info, err := os.stat(path, context.temp_allocator)
	c.stat_ok = err == nil
	c.stat = {info.size, time.to_unix_nanoseconds(info.modification_time)}
	return c.stat, c.stat_ok
}

@(private = "file")
file_size :: proc(n: i64) -> string {
	switch {
	case n >= 1e9:
		return fmt.tprintf("%.2f GB", f64(n) / 1e9)
	case n >= 1e6:
		return fmt.tprintf("%.1f MB", f64(n) / 1e6)
	case n >= 1e3:
		return fmt.tprintf("%.0f KB", f64(n) / 1e3)
	}
	return fmt.tprintf("%d bytes", n)
}

@(private = "file")
local_date :: proc(ns: i64) -> string {
	secs := libc.time_t(ns / 1e9)
	tm := libc.localtime(&secs)
	if tm == nil do return "?"
	buf: [64]u8
	n := libc.strftime(raw_data(buf[:]), len(buf), "%e %b %Y, %H:%M", tm)
	return strings.trim_space(strings.clone(string(buf[:n]), context.temp_allocator))
}

@(private = "file")
file_type :: proc(v: ^Viewer, id: int) -> string {
	ext :: proc(name: string) -> string {
		return strings.to_upper(strings.trim_prefix(filepath.ext(name), "."), context.temp_allocator)
	}
	if v.scanning do return ext(v.start_path)
	e := v.list.entries[id]
	if e.twin == "" do return ext(e.name)
	raw, jpeg := e.name, e.twin
	if !library.is_raw(raw) do raw, jpeg = jpeg, raw
	return fmt.tprintf("%s + %s pair", ext(raw), ext(jpeg))
}

@(private = "file")
orientation_name :: proc(o: int) -> string {
	switch o {
	case 2: return "Mirrored"
	case 3: return "Rotated 180°"
	case 4: return "Mirrored vertically"
	case 5: return "Mirrored, turned 90° left"
	case 6: return "Turned 90° right"
	case 7: return "Mirrored, turned 90° right"
	case 8: return "Turned 90° left"
	}
	return "Upright"
}
