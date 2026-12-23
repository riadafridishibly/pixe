package main

import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "clay"
import "fuzzy"
import "library"
import "platform"
import "ui"
import SDL "vendor:sdl3"

// The palette: Cmd+P (Ctrl+P) searches the photos and folders of the
// library, Cmd+Shift+P the commands that apply right now. Typing ">" into an
// empty search switches to commands, shown as a ">" chip before the text, and
// Backspace in an empty field switches back. Results are filtered and ranked
// by a fuzzy match on what is typed, scored like fzf (the fuzzy package):
// photos by name, folders by path. Enter or a click opens the photo or
// folder or runs the command, Esc or a click outside closes the palette.
// While open it takes all keyboard, pointer and scroll input.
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
PALETTE_CHIP :: clay.Color{1, 1, 1, 0.14}
PALETTE_MAX_FILES :: 200 // results kept from a file search

Command :: struct {
	name: string,
	keys: string, // its shortcut, "" for none
	can:  proc(v: ^Viewer) -> bool, // whether it applies now; nil for always
	run:  proc(v: ^Viewer),
}

Palette_Mode :: enum u8 {
	Files,
	Commands,
}

// A result: a command, a photo (by entry id) or a folder (by dir index).
Match :: struct {
	kind:  enum u8 {
		Command,
		Photo,
		Folder,
	},
	index: int,
}

Palette :: struct {
	layer:   ui.Layer,
	open:    bool,
	mode:    Palette_Mode,
	query:   strings.Builder,
	matches: [dynamic]Match, // best first
	matcher: fuzzy.Matcher,
	// The photos that matched `searched`. Typing on narrows these instead of
	// going through every photo again.
	hits:     [dynamic]u32, // entry ids
	searched: strings.Builder,
	hits_ok:  bool,
	sel:     int, // into matches
	top:     int, // first match shown
	shown:   int, // matches shown in the last layout, from top
	pointer: [2]f32,
	wheel:   f32, // scroll not yet turned into rows, points
	closed_by: SDL.Scancode, // the key that closed it, whose repeats it still takes
}

@(private = "file")
grid_ready :: proc(v: ^Viewer) -> bool {return v.mode == .Grid && !v.scanning && v.n > 0}
// The other sorts than the one on.
@(private = "file")
can_sort :: proc(v: ^Viewer, key: library.Sort_Key) -> bool {return grid_ready(v) && v.sort_key != key}
@(private = "file")
image_ready :: proc(v: ^Viewer) -> bool {return v.mode == .Image && v.n > 0}
// A photo is open, or selected in the grid (not a folder tile).
@(private = "file")
photo_selected :: proc(v: ^Viewer) -> bool {
	return image_ready(v) || grid_ready(v) && cell_pos(v, cur_cell(v)) >= 0
}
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
	{"Up a folder", "Esc", proc(v: ^Viewer) -> bool {_, up := browse_parent(v); return grid_ready(v) && browsing(v) && up}, proc(v: ^Viewer) {browse_up(v)}},
	{"Move to Trash…", "⌘⌫", can_trash, trash_selected},
	{"Delete Permanently…", "⌥⌘⌫", can_delete, delete_selected},
	{platform.REVEAL_LABEL, "", proc(v: ^Viewer) -> bool {return can_reveal(v)}, proc(v: ^Viewer) {reveal_selected(v)}},
	{"Sort by name", "S", proc(v: ^Viewer) -> bool {return can_sort(v, .Name)}, proc(v: ^Viewer) {set_sort(v, .Name)}},
	{"Sort by date taken", "S", proc(v: ^Viewer) -> bool {return can_sort(v, .Taken)}, proc(v: ^Viewer) {set_sort(v, .Taken)}},
	{"Sort by date modified", "S", proc(v: ^Viewer) -> bool {return can_sort(v, .Modified)}, proc(v: ^Viewer) {set_sort(v, .Modified)}},
	{"Toggle folder headers", "⇧F", proc(v: ^Viewer) -> bool {return grid_ready(v) && !browsing(v)}, toggle_folders},
	{"Toggle month headers", "M", proc(v: ^Viewer) -> bool {return grid_ready(v) && !browsing(v) && v.sort_key != .Name}, toggle_months},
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
	{"Copy image", "⌘C", photo_selected, copy_image},
	{"Copy path", "⌥⌘C", photo_selected, copy_path},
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
	{"Toggle fullscreen", "F", nil, toggle_fullscreen},
	{"Toggle hidden files", "", can_rescan, toggle_hidden},
	{"Rescan", "", can_rescan, rescan},
	{"Quit", "⌘Q", nil, proc(v: ^Viewer) {v.quit = true}},
}

palette_init :: proc(v: ^Viewer) -> bool {
	return ui.layer_init(&v.palette.layer, &v.text)
}

palette_destroy :: proc(v: ^Viewer) {
	p := &v.palette
	ui.layer_destroy(&p.layer)
	strings.builder_destroy(&p.query)
	delete(p.matches)
	fuzzy.destroy(&p.matcher)
	delete(p.hits)
	strings.builder_destroy(&p.searched)
}

palette_open :: proc(v: ^Viewer, mode: Palette_Mode) {
	p := &v.palette
	p.open = true
	// It takes the pointer and gestures until it closes.
	cancel_gestures(v)
	chrome_leave(v)
	grid_leave(v)
	set_mode(v, mode)
	_ = SDL.StartTextInput(v.window)
}

palette_close :: proc(v: ^Viewer) {
	v.palette.open = false
	_ = SDL.StopTextInput(v.window)
	v.dirty = true
}

// The library changed under the open palette: match again.
palette_refresh :: proc(v: ^Viewer) {
	p := &v.palette
	if !p.open do return
	p.hits_ok = false
	rematch(v)
	v.dirty = true
}

@(private = "file")
set_mode :: proc(v: ^Viewer, mode: Palette_Mode) {
	p := &v.palette
	p.mode = mode
	p.hits_ok = false
	strings.builder_reset(&p.query)
	rematch(v)
	v.dirty = true
}

// A key while the palette is open.
palette_key :: proc(v: ^Viewer, key: SDL.KeyboardEvent) {
	p := &v.palette
	cmd := key.mod & {.LGUI, .RGUI} != {}
	ctrl := key.mod & {.LCTRL, .RCTRL} != {}
	shift := key.mod & {.LSHIFT, .RSHIFT} != {}
	#partial switch key.scancode {
	case .ESCAPE:
		palette_close(v)
	case .P:
		// Cmd+P or Cmd+Shift+P again closes; the other one switches.
		if cmd {
			if key.repeat do break
			want := Palette_Mode.Commands if shift else .Files
			if want == p.mode do palette_close(v)
			else do set_mode(v, want)
		} else if ctrl {
			move(v, -1)
		}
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
		if p.sel < len(p.matches) && !key.repeat do run(v, p.matches[p.sel])
	case .BACKSPACE:
		s := strings.to_string(p.query)
		if s == "" {
			if p.mode == .Commands do set_mode(v, .Files)
		} else if cmd {
			strings.builder_reset(&p.query)
			rematch(v)
		} else {
			_, n := utf8.decode_last_rune_in_string(s)
			resize(&p.query.buf, len(s) - n)
			rematch(v)
		}
	}
	v.dirty = true
	if !p.open do p.closed_by = key.scancode
}

palette_text :: proc(v: ^Viewer, cs: cstring) {
	p := &v.palette
	s := string(cs)
	if p.mode == .Files && len(p.query.buf) == 0 && strings.has_prefix(s, ">") {
		set_mode(v, .Commands)
		s = s[1:]
	}
	strings.write_string(&p.query, s)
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

// A left click at x, y in points: runs the result under it, or closes the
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
		p.sel = clamp(p.sel, p.top, p.top + PALETTE_ROWS - 1)
		v.dirty = true
	}
	return true
}

@(private = "file")
run :: proc(v: ^Viewer, m: Match) {
	palette_close(v)
	switch m.kind {
	case .Command:
		c := COMMANDS[m.index]
		if c.can != nil && !c.can(v) do break
		if v.mode == .Grid && v.grid.dirty do grid_relayout(v)
		c.run(v)
	case .Photo:
		// From image mode, the strip may still be sliding to the last image.
		if v.mode == .Image do stop_strip(v)
		v.grid.browse.sel = -1 // the photo is the selection now, not a folder tile
		enter_image(v, int(v.list.pos[m.index]))
	case .Folder:
		if v.mode == .Image do enter_grid(v)
		browse_show(v, v.list.dirs[m.index])
	}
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

// The result under the pointer in the last layout.
@(private = "file")
row_at :: proc(v: ^Viewer, down: bool) -> (int, bool) {
	p := &v.palette
	ui.layer_pointer(&p.layer, p.pointer, down)
	for i in p.top ..< min(p.top + p.shown, len(p.matches)) {
		if clay.PointerOver(clay.ID("palette_row", u32(i))) do return i, true
	}
	return 0, false
}

@(private = "file")
Scored :: struct {
	using m: Match,
	score:   int,
	length:  int,
}

@(private = "file")
rematch :: proc(v: ^Viewer) {
	p := &v.palette
	q := strings.to_string(p.query)
	fm := &p.matcher
	fuzzy.set_query(fm, q)
	found := make([dynamic]Scored, context.temp_allocator)
	switch p.mode {
	case .Commands:
		for c, i in COMMANDS {
			if c.can != nil && !c.can(v) do continue
			if score, ok := fuzzy.score(fm, c.name); ok do append(&found, Scored{{.Command, i}, score, len(c.name)})
		}
	case .Files:
		if v.list == nil do break
		for d, i in v.list.dirs {
			if v.list.counts[i] == 0 do continue // its photos went to the trash
			if score, ok := fuzzy.score(fm, d); ok do append(&found, Scored{{.Folder, i}, score, len(d)})
		}
		// Before anything is typed, only folders: listing every photo says nothing.
		if q == "" {
			p.hits_ok = false
			break
		}
		// What matches the query also matches any start of it.
		if p.hits_ok && strings.has_prefix(q, strings.to_string(p.searched)) {
			kept := 0
			for id in p.hits {
				e := v.list.entries[id]
				if score, ok := fuzzy.score(fm, e.name); ok {
					append(&found, Scored{{.Photo, int(id)}, score, len(e.name)})
					p.hits[kept] = id
					kept += 1
				}
			}
			resize(&p.hits, kept)
		} else {
			clear(&p.hits)
			for e, i in v.list.entries {
				if v.list.pos[i] == library.REMOVED do continue // moved to the trash
				if score, ok := fuzzy.score(fm, e.name); ok {
					append(&found, Scored{{.Photo, i}, score, len(e.name)})
					append(&p.hits, u32(i))
				}
			}
		}
		p.hits_ok = true
		strings.builder_reset(&p.searched)
		strings.write_string(&p.searched, q)
	}
	if q == "" {
		// Commands in table order, folders in list order.
		slice.stable_sort_by(found[:], proc(a, b: Scored) -> bool {return a.score > b.score})
	} else {
		// Shorter names first among equal scores: closer to what was typed.
		slice.sort_by(found[:], proc(a, b: Scored) -> bool {
			if a.score != b.score do return a.score > b.score
			if a.length != b.length do return a.length < b.length
			return a.index < b.index
		})
	}
	clear(&p.matches)
	for f, i in found {
		if p.mode == .Files && i == PALETTE_MAX_FILES do break
		append(&p.matches, f.m)
	}
	p.sel, p.top, p.wheel = 0, 0, 0
	p.shown = 0 // the last layout's rows are other results now
}

// Lays out the palette and queues its drawing, over everything else. Call
// last before ui.flush.
layout_palette :: proc(v: ^Viewer) {
	p := &v.palette
	if !p.open do return
	scale := v.pix_w / v.pts_w
	width := min(PALETTE_W, v.pts_w - 32)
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
				sizing = {width = clay.SizingFixed(width)},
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
				// Inside the panel's and the row's padding.
				room := width - 2 * PALETTE_PAD - 24
				for i in p.top ..< p.top + p.shown do layout_row(v, i, room)
				if len(p.matches) == 0 {
					empty: string
					switch {
					case p.mode == .Commands:
						empty = "No matching commands"
					case v.list == nil:
						empty = "Still reading folders…"
					case:
						empty = "No matching photos or folders"
					}
					if clay.UI()({layout = {sizing = {height = clay.SizingFixed(PALETTE_ROW_H)}, padding = {left = 12}, childAlignment = {y = .Center}}}) {
						clay.TextDynamic(empty, path_text(PALETTE_TEXT, ui.FAINT))
					}
				}
			}
		}
	}
	ui.layer_end(&p.layer)
}

@(private = "file")
layout_input :: proc(v: ^Viewer) {
	p := &v.palette
	q := strings.to_string(p.query)
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingFixed(PALETTE_INPUT_H)},
			padding = {left = 12, right = 12},
			childAlignment = {y = .Center},
		},
	}) {
		if p.mode == .Commands {
			if clay.UI()({
				layout = {sizing = {clay.SizingFixed(28), clay.SizingFixed(24)}, childAlignment = {x = .Center, y = .Center}},
				backgroundColor = PALETTE_CHIP,
				cornerRadius = clay.CornerRadiusAll(6),
			}) {
				path_icon(.Chevron_Right, 18, ui.FG)
			}
			if clay.UI()({layout = {sizing = {width = clay.SizingFixed(8)}}}) {}
		}
		if q != "" do clay.TextDynamic(q, path_text(PALETTE_TEXT + 1, ui.FG))
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(2), clay.SizingFixed(20)}},
			backgroundColor = ui.ACCENT,
		}) {}
		if q == "" {
			hint := " Type a command" if p.mode == .Commands else " Search photos and folders, or > for commands"
			clay.TextDynamic(hint, path_text(PALETTE_TEXT + 1, ui.FAINT))
		}
	}
}

// Row i of the results, its contents in `room` points.
@(private = "file")
layout_row :: proc(v: ^Viewer, i: int, room: f32) {
	p := &v.palette
	m := p.matches[i]
	if clay.UI()({
		id = clay.ID("palette_row", u32(i)),
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingFixed(PALETTE_ROW_H)},
			padding = {left = 12, right = 12},
			childGap = 8,
			childAlignment = {y = .Center},
		},
		backgroundColor = PALETTE_SEL if i == p.sel else {},
		cornerRadius = clay.CornerRadiusAll(7),
	}) {
		name, detail: string
		switch m.kind {
		case .Command:
			c := COMMANDS[m.index]
			clay.TextDynamic(c.name, path_text(PALETTE_TEXT, ui.FG))
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
			if c.keys != "" do clay.TextDynamic(c.keys, path_text(PALETTE_KEYS_TEXT, ui.DIM))
			return
		case .Photo:
			e := v.list.entries[m.index]
			name, detail = e.name, v.list.dirs[e.dir]
		case .Folder:
			d := v.list.dirs[m.index]
			name, detail = filepath.base(d), filepath.dir(d)
		}
		// The name, then where it is, cut at the left to fit.
		scale := v.pix_w / v.pts_w
		icon_w :: 16
		if clay.UI()({layout = {sizing = {width = clay.SizingFixed(icon_w)}, childAlignment = {x = .Center}}}) {
			if m.kind == .Folder do path_icon(.Folder, 15, ui.DIM)
		}
		avail := room - icon_w - 8
		name_w := min(path_width(v, name, PALETTE_TEXT, .Medium), avail * 0.6)
		name = ui.fit_right(&v.text, name, math.round(PALETTE_TEXT * scale), name_w * scale, .Medium)
		clay.TextDynamic(name, path_text(PALETTE_TEXT, ui.FG))
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
		detail = ui.fit_left(&v.text, detail, math.round(PALETTE_KEYS_TEXT * scale), (avail - name_w - 16) * scale, .Medium)
		clay.TextDynamic(detail, path_text(PALETTE_KEYS_TEXT, ui.DIM))
	}
}
