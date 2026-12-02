package main

import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "clay"
import "platform"
import "ui"
import SDL "vendor:sdl3"

// The command palette: Cmd+P (Ctrl+P) opens a list of what can be done
// right now, filtered by a fuzzy match on what is typed. Enter or a click
// runs the selected command, Esc or a click outside closes it. While open it
// takes all keyboard, pointer and scroll input.
//
// Sizes are points.

PALETTE_W :: 560
PALETTE_TOP :: 0.14 // of the window height, above the palette
PALETTE_PAD :: 6
PALETTE_INPUT_H :: 44
PALETTE_ROW_H :: 34
PALETTE_ROWS :: 10 // shown at once; more scroll
PALETTE_TEXT :: 15
PALETTE_KEYS_TEXT :: 13
PALETTE_SHADE :: clay.Color{0, 0, 0, 0.35} // over everything behind it
PALETTE_SEL :: clay.Color{1, 1, 1, 0.1}

Command :: struct {
	name: string,
	keys: string, // its shortcut, "" for none
	can:  proc(v: ^Viewer) -> bool, // whether it applies now; nil for always
	run:  proc(v: ^Viewer),
}

Palette :: struct {
	layer:   ui.Layer,
	open:    bool,
	query:   strings.Builder,
	matches: [dynamic]int, // into COMMANDS, best first
	sel:     int, // into matches
	top:     int, // first match shown
	shown:   int, // matches shown in the last layout, from top
	pointer: [2]f32,
	wheel:   f32, // scroll not yet turned into rows, points
}

@(private = "file")
grid_ready :: proc(v: ^Viewer) -> bool {return v.mode == .Grid && !v.scanning && v.n > 0}
@(private = "file")
image_ready :: proc(v: ^Viewer) -> bool {return v.mode == .Image && v.n > 0}
@(private = "file")
pair_shown :: proc(v: ^Viewer) -> bool {return image_ready(v) && is_pair(v, id_at(v, v.cur))}
@(private = "file")
raw_shown :: proc(v: ^Viewer) -> bool {return image_ready(v) && shows_raw(v)}
@(private = "file")
gps_shown :: proc(v: ^Viewer) -> bool {
	if !image_ready(v) do return false
	s, ok := v.slots[id_at(v, v.cur)]
	return ok && s.exif.has_gps
}

// In the order shown before anything is typed. Shortcuts as macOS menus
// write them.
@(private = "file")
COMMANDS := [?]Command {
	// Grid
	{"Open", "↩", grid_ready, proc(v: ^Viewer) {grid_open(v, cur_cell(v))}},
	{"Toggle folder view", "B", grid_ready, toggle_browse},
	{"Up a folder", "Esc", proc(v: ^Viewer) -> bool {return grid_ready(v) && browsing(v)}, proc(v: ^Viewer) {browse_up(v)}},
	{"Toggle folder headers", "⇧F", proc(v: ^Viewer) -> bool {return grid_ready(v) && !browsing(v)}, toggle_folders},
	{"Larger thumbnails", "+", grid_ready, proc(v: ^Viewer) {set_row_height(v, v.grid.row_height * ROW_ZOOM_STEP)}},
	{"Smaller thumbnails", "−", grid_ready, proc(v: ^Viewer) {set_row_height(v, v.grid.row_height / ROW_ZOOM_STEP)}},
	{"Default thumbnail size", "0", grid_ready, proc(v: ^Viewer) {set_row_height(v, v.opts.thumb_size)}},
	{"First image", "G", grid_ready, proc(v: ^Viewer) {select(v, 0)}},
	{"Last image", "⇧G", grid_ready, proc(v: ^Viewer) {select(v, cell_count(v) - 1)}},
	// Image
	{"Back to library", "Esc", proc(v: ^Viewer) -> bool {return v.mode == .Image && can_show_grid(v)}, enter_grid},
	{"Next image", "→", proc(v: ^Viewer) -> bool {return image_ready(v) && v.n > 1}, proc(v: ^Viewer) {navigate(v, 1)}},
	{"Previous image", "←", proc(v: ^Viewer) -> bool {return image_ready(v) && v.n > 1}, proc(v: ^Viewer) {navigate(v, -1)}},
	{"Zoom in", "+", image_ready, proc(v: ^Viewer) {zoom_animated(v, ZOOM_KEY_STEP, relative = true)}},
	{"Zoom out", "−", image_ready, proc(v: ^Viewer) {zoom_animated(v, 1 / ZOOM_KEY_STEP, relative = true)}},
	{"Fit to window", "0", image_ready, zoom_to_fit},
	{"Actual pixels", "1", image_ready, zoom_to_actual},
	{"Rotate clockwise", "R", image_ready, proc(v: ^Viewer) {rotate(v, 1)}},
	{"Rotate counter-clockwise", "⇧R", image_ready, proc(v: ^Viewer) {rotate(v, -1)}},
	{"Show RAW", "Tab", proc(v: ^Viewer) -> bool {return pair_shown(v) && !v.raw_mode}, proc(v: ^Viewer) {set_raw_mode(v, true)}},
	{"Show JPEG", "Tab", proc(v: ^Viewer) -> bool {return pair_shown(v) && v.raw_mode}, proc(v: ^Viewer) {set_raw_mode(v, false)}},
	{"Toggle info", "I", image_ready, chrome_toggle_info},
	{"Copy image", "⌘C", image_ready, copy_image},
	{"Copy path", "⌥⌘C", image_ready, copy_path},
	{"Open location in Google Maps", "", gps_shown, proc(v: ^Viewer) {open_maps(v, copy = false)}},
	{"Copy map link", "", gps_shown, proc(v: ^Viewer) {open_maps(v, copy = true)}},
	// RAW develop settings
	{"Toggle develop panel", "", raw_shown, chrome_toggle_adjust},
	{"White balance: As shot", "", raw_shown, proc(v: ^Viewer) {a := v.adjust; a.white_balance = .As_Shot; set_adjust(v, a)}},
	{"White balance: Auto", "", raw_shown, proc(v: ^Viewer) {a := v.adjust; a.white_balance = .Auto; set_adjust(v, a)}},
	{"White balance: Daylight", "", raw_shown, proc(v: ^Viewer) {a := v.adjust; a.white_balance = .Daylight; set_adjust(v, a)}},
	{"Highlights: Clip", "", raw_shown, proc(v: ^Viewer) {a := v.adjust; a.highlights = .Clip; set_adjust(v, a)}},
	{"Highlights: Blend", "", raw_shown, proc(v: ^Viewer) {a := v.adjust; a.highlights = .Blend; set_adjust(v, a)}},
	{"Highlights: Rebuild", "", raw_shown, proc(v: ^Viewer) {a := v.adjust; a.highlights = .Reconstruct; set_adjust(v, a)}},
	{"Reset develop settings", "", proc(v: ^Viewer) -> bool {return raw_shown(v) && v.adjust != {}}, proc(v: ^Viewer) {set_adjust(v, {})}},
	{"Quit", "Q", nil, proc(v: ^Viewer) {v.quit = true}},
}

palette_init :: proc(v: ^Viewer) -> bool {
	return ui.layer_init(&v.palette.layer, &v.text)
}

palette_destroy :: proc(v: ^Viewer) {
	p := &v.palette
	ui.layer_destroy(&p.layer)
	strings.builder_destroy(&p.query)
	delete(p.matches)
}

palette_open :: proc(v: ^Viewer) {
	p := &v.palette
	p.open = true
	strings.builder_reset(&p.query)
	rematch(v)
	_ = SDL.StartTextInput(v.window)
	v.dirty = true
}

palette_close :: proc(v: ^Viewer) {
	v.palette.open = false
	_ = SDL.StopTextInput(v.window)
	v.dirty = true
}

// A key while the palette is open.
palette_key :: proc(v: ^Viewer, key: SDL.KeyboardEvent) {
	p := &v.palette
	cmd := key.mod & {.LGUI, .RGUI} != {}
	ctrl := key.mod & {.LCTRL, .RCTRL} != {}
	#partial switch key.scancode {
	case .ESCAPE:
		palette_close(v)
	case .P:
		if cmd do palette_close(v)
		else if ctrl do move(v, -1)
	case .N:
		if ctrl do move(v, 1)
	case .UP:
		move(v, -1)
	case .DOWN:
		move(v, 1)
	case .PAGEUP:
		move(v, -PALETTE_ROWS)
	case .PAGEDOWN:
		move(v, PALETTE_ROWS)
	case .RETURN, .KP_ENTER:
		if p.sel < len(p.matches) do run(v, p.matches[p.sel])
	case .BACKSPACE:
		if cmd {
			strings.builder_reset(&p.query)
		} else {
			s := strings.to_string(p.query)
			_, n := utf8.decode_last_rune_in_string(s)
			resize(&p.query.buf, len(s) - n)
		}
		rematch(v)
	}
	v.dirty = true
}

palette_text :: proc(v: ^Viewer, s: cstring) {
	strings.write_string(&v.palette.query, string(s))
	rematch(v)
	v.dirty = true
}

palette_motion :: proc(v: ^Viewer, x, y: f32) {
	p := &v.palette
	p.pointer = {x, y}
	if i, ok := row_at(v, false); ok && i != p.sel {
		p.sel = i
		v.dirty = true
	}
}

// A left click at x, y in points: runs the command under it, or closes the
// palette when outside it.
palette_click :: proc(v: ^Viewer, x, y: f32) {
	p := &v.palette
	p.pointer = {x, y}
	if i, ok := row_at(v, true); ok {
		run(v, p.matches[i])
		return
	}
	ui.layer_pointer(&p.layer, p.pointer, true)
	if !clay.PointerOver(clay.ID("palette")) do palette_close(v)
}

// Takes all scroll while open, moving the list by whole rows. Returns
// whether it took it.
palette_scroll :: proc(v: ^Viewer, se: platform.Scroll_Event) -> bool {
	p := &v.palette
	if !p.open do return false
	p.wheel += se.dy if se.precise else se.dy * WHEEL_LINE
	rows := int(p.wheel / PALETTE_ROW_H)
	if rows != 0 {
		p.wheel -= f32(rows) * PALETTE_ROW_H
		p.top = clamp(p.top - rows, 0, max(0, len(p.matches) - PALETTE_ROWS))
		v.dirty = true
	}
	return true
}

@(private = "file")
run :: proc(v: ^Viewer, c: int) {
	palette_close(v)
	if v.mode == .Grid && v.grid.dirty do grid_relayout(v)
	COMMANDS[c].run(v)
	v.dirty = true
}

@(private = "file")
move :: proc(v: ^Viewer, by: int) {
	p := &v.palette
	n := len(p.matches)
	if n == 0 do return
	// Single steps wrap around; pages stop at the ends.
	if abs(by) == 1 do p.sel = (p.sel + by + n) % n
	else do p.sel = clamp(p.sel + by, 0, n - 1)
	if p.sel < p.top do p.top = p.sel
	if p.sel >= p.top + PALETTE_ROWS do p.top = p.sel - PALETTE_ROWS + 1
}

// The match under the pointer in the last layout.
@(private = "file")
row_at :: proc(v: ^Viewer, down: bool) -> (int, bool) {
	p := &v.palette
	ui.layer_pointer(&p.layer, p.pointer, down)
	for i in p.top ..< p.top + p.shown {
		if clay.PointerOver(clay.ID("palette_row", u32(i))) do return i, true
	}
	return 0, false
}

@(private = "file")
rematch :: proc(v: ^Viewer) {
	p := &v.palette
	Scored :: struct {
		cmd, score: int,
	}
	q := strings.to_lower(strings.to_string(p.query), context.temp_allocator)
	found := make([dynamic]Scored, context.temp_allocator)
	for c, i in COMMANDS {
		if c.can != nil && !c.can(v) do continue
		if score, ok := fuzzy(c.name, q); ok do append(&found, Scored{i, score})
	}
	slice.stable_sort_by(found[:], proc(a, b: Scored) -> bool {return a.score > b.score})
	clear(&p.matches)
	for f in found do append(&p.matches, f.cmd)
	p.sel, p.top, p.wheel = 0, 0, 0
}

// Whether every character of `q` (lowercase) appears in `name` in order,
// and how well: matches at the start of words and runs of matches score
// higher. Empty `q` matches everything equally.
@(private = "file")
fuzzy :: proc(name, q: string) -> (score: int, ok: bool) {
	j, prev := 0, -2
	for i := 0; i < len(name) && j < len(q); i += 1 {
		c := name[i]
		if 'A' <= c && c <= 'Z' do c += 'a' - 'A'
		if c != q[j] do continue
		score += 1
		if i == 0 || name[i - 1] == ' ' || name[i - 1] == ':' || name[i - 1] == '-' do score += 8
		if prev == i - 1 do score += 4
		prev = i
		j += 1
	}
	return score, j == len(q)
}

// Lays out the palette and queues its drawing, over everything else. Call
// last before ui.flush.
layout_palette :: proc(v: ^Viewer) {
	p := &v.palette
	if !p.open do return
	scale := v.pix_w / v.pts_w
	ui.layer_begin(&p.layer, v.pts_w, v.pts_h, scale, p.pointer, false)
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingGrow({})},
			padding = {top = u16(math.round(v.pts_h * PALETTE_TOP))},
			childAlignment = {x = .Center},
		},
		backgroundColor = PALETTE_SHADE,
	}) {
		if clay.UI()({
			id = clay.ID("palette"),
			layout = {
				sizing = {width = clay.SizingFixed(min(PALETTE_W, v.pts_w - 32))},
				layoutDirection = .TopToBottom,
				padding = clay.PaddingAll(PALETTE_PAD),
			},
			backgroundColor = DRAWER_BG,
			cornerRadius = clay.CornerRadiusAll(12),
			border = {color = CHROME_EDGE, width = clay.BorderOutside(1)},
		}) {
			layout_input(v)
			if clay.UI()({
				layout = {sizing = {clay.SizingGrow({}), clay.SizingFixed(1)}},
				backgroundColor = CHROME_EDGE,
			}) {}
			p.top = clamp(p.top, 0, max(0, len(p.matches) - PALETTE_ROWS))
			p.shown = min(PALETTE_ROWS, len(p.matches) - p.top)
			if clay.UI()({layout = {layoutDirection = .TopToBottom, sizing = {width = clay.SizingGrow({})}, padding = {top = PALETTE_PAD}}}) {
				for i in p.top ..< p.top + p.shown do layout_row(v, i)
				if len(p.matches) == 0 {
					if clay.UI()({layout = {sizing = {height = clay.SizingFixed(PALETTE_ROW_H)}, padding = {left = 12}, childAlignment = {y = .Center}}}) {
						clay.Text("No matching commands", path_text(PALETTE_TEXT, ui.FAINT))
					}
				}
			}
		}
	}
	ui.layer_end(&p.layer)
}

@(private = "file")
layout_input :: proc(v: ^Viewer) {
	q := strings.to_string(v.palette.query)
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingFixed(PALETTE_INPUT_H)},
			padding = {left = 12, right = 12},
			childAlignment = {y = .Center},
		},
	}) {
		if q != "" do clay.TextDynamic(q, path_text(PALETTE_TEXT + 1, ui.FG))
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(2), clay.SizingFixed(20)}},
			backgroundColor = ui.ACCENT,
		}) {}
		if q == "" do clay.Text(" Type a command", path_text(PALETTE_TEXT + 1, ui.FAINT))
	}
}

@(private = "file")
layout_row :: proc(v: ^Viewer, i: int) {
	p := &v.palette
	c := COMMANDS[p.matches[i]]
	if clay.UI()({
		id = clay.ID("palette_row", u32(i)),
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingFixed(PALETTE_ROW_H)},
			padding = {left = 12, right = 12},
			childAlignment = {y = .Center},
		},
		backgroundColor = PALETTE_SEL if i == p.sel else {},
		cornerRadius = clay.CornerRadiusAll(7),
	}) {
		clay.TextDynamic(c.name, path_text(PALETTE_TEXT, ui.FG))
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
		if c.keys != "" do clay.TextDynamic(c.keys, path_text(PALETTE_KEYS_TEXT, ui.DIM))
	}
}
