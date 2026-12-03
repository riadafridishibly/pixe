package main

import "core:fmt"
import "core:log"
import "core:math"
import "core:strings"
import "clay"
import "feed"
import "library"
import "platform"
import "ui"
import SDL "vendor:sdl3"

// The context menu: a right click (or Control-click) opens a menu of what
// can be done with a photo, at the pointer. In the grid it is for the photo
// or folder tile under the pointer, which it selects; in image mode for the
// image shown. Up/Down and Enter pick an item, a click runs one, Esc or a
// click outside closes it. While open it takes all keyboard, pointer and
// scroll input, like the palette.
//
// Move to Trash asks first, then takes the photo out of the list in place:
// the grid keeps its scroll position and selects the photo after it, and
// image mode shows the next one.
//
// Sizes are points.

MENU_W :: 230
MENU_PAD :: 5
MENU_ROW_H :: 28
MENU_SEP_H :: 9
MENU_TEXT :: 14
MENU_KEYS_TEXT :: 13
MENU_SEL :: clay.Color{1, 1, 1, 0.1}

Menu_Item :: enum u8 {
	Open,
	Reveal,
	Copy_Image,
	Copy_Path,
	Trash,
}

Menu :: struct {
	layer:   ui.Layer,
	open:    bool,
	cell:    int, // the cell it is for; -1 for the image shown in image mode
	items:   [len(Menu_Item)]Menu_Item,
	count:   int, // of items
	at:      [2]f32, // top left
	sel:     int, // the highlighted item, -1 for none
	pointer: [2]f32,
}

menu_init :: proc(v: ^Viewer) -> bool {
	return ui.layer_init(&v.menu.layer, &v.text)
}

menu_destroy :: proc(v: ^Viewer) {
	ui.layer_destroy(&v.menu.layer)
}

// A right click at x, y in points: opens the menu for the tile under it, or
// for the image shown.
menu_open :: proc(v: ^Viewer, x, y: f32) {
	m := &v.menu
	g := &v.grid
	if v.scanning || v.n == 0 do return
	c, pos := -1, v.cur
	if v.mode == .Grid {
		if g.paths.hover != 0 || (browsing(v) && y < BAR_HEIGHT) || on_pinned(v, y) do return
		if g.dirty do grid_relayout(v)
		c = feed.hit(&g.feed, x, y + g.scroll)
		if c < 0 do return
		select(v, c, scroll = false)
		pos = cell_pos(v, c)
	} else if v.chrome.hover != .None {
		return // on the image's buttons
	}

	m.count = 0
	add :: proc(m: ^Menu, item: Menu_Item) {
		m.items[m.count] = item
		m.count += 1
	}
	if v.mode == .Grid do add(m, .Open)
	local := pos < 0 || !library.is_remote(v.list, id_at(v, pos))
	if local do add(m, .Reveal)
	if pos >= 0 do add(m, .Copy_Image)
	add(m, .Copy_Path)
	if pos >= 0 && local && platform.CAN_TRASH do add(m, .Trash)

	// Opens down and right of the pointer, or up and left where it wouldn't fit.
	w, h := f32(MENU_W), menu_height(m)
	m.at = {x, y}
	if x + w > v.pts_w do m.at.x = max(0, x - w)
	if y + h > v.pts_h do m.at.y = max(0, y - h)
	m.open, m.cell, m.sel, m.pointer = true, c, -1, {x, y}
	g.coasting = false // it would carry the tile away from the menu
	cancel_gestures(v)
	chrome_leave(v)
	grid_leave(v)
	v.dirty = true
}

menu_close :: proc(v: ^Viewer) {
	if !v.menu.open do return
	v.menu.open = false
	v.dirty = true
}

// A key while the menu is open.
menu_key :: proc(v: ^Viewer, key: SDL.KeyboardEvent) {
	m := &v.menu
	#partial switch key.scancode {
	case .ESCAPE:
		menu_close(v)
	case .UP:
		m.sel = (m.sel - 1 + m.count) % m.count if m.sel >= 0 else m.count - 1
	case .DOWN:
		m.sel = (m.sel + 1) % m.count
	case .RETURN, .KP_ENTER:
		if m.sel >= 0 && !key.repeat do menu_run(v, m.items[m.sel])
	}
	v.dirty = true
	// Its repeats stay with the menu, as with the palette: a held Return
	// that opened a photo doesn't go on to close it.
	if !m.open do v.palette.closed_by = key.scancode
}

menu_motion :: proc(v: ^Viewer, x, y: f32) {
	m := &v.menu
	m.pointer = {x, y}
	if i := item_at(v, false); i != m.sel {
		m.sel = i
		v.dirty = true
	}
}

// A button press at x, y in points: a left click runs the item under it.
// Returns whether the press is used up; a right click outside the menu
// closes it and goes on to open one where it is.
menu_click :: proc(v: ^Viewer, x, y: f32, button: u8) -> bool {
	m := &v.menu
	m.pointer = {x, y}
	if i := item_at(v, true); i >= 0 {
		if button == SDL.BUTTON_LEFT do menu_run(v, m.items[i])
		return true
	}
	if clay.PointerOver(clay.ID("menu")) do return true
	menu_close(v)
	return button != SDL.BUTTON_RIGHT
}

@(private = "file")
menu_run :: proc(v: ^Viewer, item: Menu_Item) {
	c := v.menu.cell
	menu_close(v)
	if v.n == 0 || c >= cell_count(v) do return
	switch item {
	case .Open:
		grid_open(v, c)
	case .Reveal:
		platform.reveal(cell_path(v, c))
	case .Copy_Image:
		copy_image(v)
	case .Copy_Path:
		// Image mode's copy_path also says "Copied" on the info drawer.
		if c < 0 {
			copy_path(v)
			break
		}
		path := cell_path(v, c)
		if !SDL.SetClipboardText(strings.clone_to_cstring(path, context.temp_allocator)) {
			log.warnf("can't copy to the clipboard: %s", SDL.GetError())
		}
	case .Trash:
		trash_photo(v, v.cur if c < 0 else cell_pos(v, c))
	}
}

// The file a cell shows (as image mode would open it), a folder tile's
// folder, or for cell -1 the file image mode shows.
@(private = "file")
cell_path :: proc(v: ^Viewer, c: int) -> string {
	p := v.cur if c < 0 else cell_pos(v, c)
	if p >= 0 {
		path, _ := source_of(v, id_at(v, p), context.temp_allocator)
		return path
	}
	return v.grid.browse.folders[c].dir
}

// The item under the pointer in the last layout, or -1.
@(private = "file")
item_at :: proc(v: ^Viewer, down: bool) -> int {
	m := &v.menu
	ui.layer_pointer(&m.layer, m.pointer, down)
	for i in 0 ..< m.count {
		if clay.PointerOver(clay.ID("menu_item", u32(i))) do return i
	}
	return -1
}

@(private = "file")
menu_height :: proc(m: ^Menu) -> f32 {
	h := f32(2 * MENU_PAD + m.count * MENU_ROW_H)
	for item in m.items[:m.count] do if item == .Trash do h += MENU_SEP_H
	return h
}

@(private = "file")
item_label :: proc(item: Menu_Item, folder: bool) -> (name, keys: string) {
	switch item {
	case .Open:
		return "Open", "↩"
	case .Reveal:
		return platform.REVEAL_LABEL, ""
	case .Copy_Image:
		return "Copy Image", "⌘C"
	case .Copy_Path:
		return "Copy Folder Path" if folder else "Copy Path", "" if folder else "⌥⌘C"
	case .Trash:
		return "Move to Trash…", "⌘⌫"
	}
	return "", ""
}

// Lays out the menu and queues its drawing. Call after the grid's own
// layers, before the palette's.
layout_menu :: proc(v: ^Viewer) {
	m := &v.menu
	if !m.open do return
	scale := v.pix_w / v.pts_w
	folder := m.cell >= 0 && cell_pos(v, m.cell) < 0
	ui.layer_begin(&m.layer, v.pts_w, v.pts_h, scale, m.pointer, false)
	if clay.UI()({
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingGrow({})},
			padding = {left = u16(math.round(m.at.x)), top = u16(math.round(m.at.y))},
		},
	}) {
		if clay.UI()({
			id = clay.ID("menu"),
			layout = {
				sizing = {width = clay.SizingFixed(MENU_W)},
				layoutDirection = .TopToBottom,
				padding = clay.PaddingAll(MENU_PAD),
			},
			backgroundColor = DRAWER_BG,
			cornerRadius = clay.CornerRadiusAll(9),
			border = {color = CHROME_EDGE, width = clay.BorderOutside(1)},
		}) {
			for item, i in m.items[:m.count] {
				if item == .Trash {
					if clay.UI()({layout = {sizing = {clay.SizingGrow({}), clay.SizingFixed(MENU_SEP_H)}, padding = {left = 8, right = 8}, childAlignment = {y = .Center}}}) {
						if clay.UI()({layout = {sizing = {clay.SizingGrow({}), clay.SizingFixed(1)}}, backgroundColor = CHROME_EDGE}) {}
					}
				}
				name, keys := item_label(item, folder)
				if clay.UI()({
					id = clay.ID("menu_item", u32(i)),
					layout = {
						sizing = {clay.SizingGrow({}), clay.SizingFixed(MENU_ROW_H)},
						padding = {left = 10, right = 10},
						childAlignment = {y = .Center},
					},
					backgroundColor = MENU_SEL if i == m.sel else {},
					cornerRadius = clay.CornerRadiusAll(5),
				}) {
					clay.TextDynamic(name, path_text(MENU_TEXT, ui.FG))
					if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
					if keys != "" do clay.TextDynamic(keys, path_text(MENU_KEYS_TEXT, ui.DIM))
				}
			}
		}
	}
	ui.layer_end(&m.layer)
}

// Whether the photo or folder selected, in the grid or open in image mode,
// is on this machine for the file manager to show.
can_reveal :: proc(v: ^Viewer) -> bool {
	if v.scanning || v.n == 0 do return false
	p := cell_pos(v, cur_cell(v)) if v.mode == .Grid else v.cur
	return p < 0 || !library.is_remote(v.list, id_at(v, p))
}

reveal_selected :: proc(v: ^Viewer) {
	if can_reveal(v) do platform.reveal(cell_path(v, cur_cell(v) if v.mode == .Grid else -1))
}

// ---- trash ----

// The photo selected in the grid (-1 for a folder tile), or shown in image mode.
@(private = "file")
selected_pos :: proc(v: ^Viewer) -> int {
	return cell_pos(v, cur_cell(v)) if v.mode == .Grid else v.cur
}

// Whether the selected photo can go to the trash.
can_trash :: proc(v: ^Viewer) -> bool {
	if !platform.CAN_TRASH || v.scanning || v.n == 0 do return false
	p := selected_pos(v)
	return p >= 0 && !library.is_remote(v.list, id_at(v, p))
}

trash_selected :: proc(v: ^Viewer) {
	if can_trash(v) do trash_photo(v, selected_pos(v))
}

// Asks, then moves the photo at position p to the trash, with the other
// file of a RAW+JPEG pair, which the tile stands for too.
@(private = "file")
trash_photo :: proc(v: ^Viewer, p: int) {
	id := id_at(v, p)
	e := v.list.entries[id]
	msg: cstring
	if e.twin != "" {
		kind := "RAW" if library.is_raw(e.twin) else "JPEG"
		msg = fmt.ctprintf("“%s” and its %s file “%s” will be moved to the Trash.", e.name, kind, e.twin)
	} else {
		msg = fmt.ctprintf("“%s” will be moved to the Trash.", e.name)
	}
	buttons := [2]SDL.MessageBoxButtonData {
		{flags = {.RETURNKEY_DEFAULT}, buttonID = 1, text = "Move to Trash"},
		{flags = {.ESCAPEKEY_DEFAULT}, buttonID = 0, text = "Cancel"},
	}
	data := SDL.MessageBoxData {
		flags      = {.WARNING},
		window     = v.window,
		title      = "Move to Trash?",
		message    = msg,
		numbuttons = len(buttons),
		buttons    = &buttons[0],
	}
	answer: i32
	if !SDL.ShowMessageBox(data, &answer) {
		log.errorf("ShowMessageBox: %s", SDL.GetError())
		return
	}
	if answer != 1 do return

	// The photo leaves the grid once its own file is gone, whatever
	// happens to the other file of a pair.
	dir := v.list.dirs[e.dir]
	failed: string
	trashed := false
	for name, i in ([2]string{e.name, e.twin}) {
		if name == "" do continue
		path := library.join(dir, name, context.temp_allocator)
		if err := platform.trash(path, context.temp_allocator); err != "" {
			log.errorf("%s: can't move to the trash: %s", path, err)
			if failed == "" do failed = fmt.tprintf("“%s” wasn't moved to the Trash: %s", name, err)
		} else if i == 0 {
			trashed = true
		}
	}
	if trashed do remove_photo(v, p)
	if failed != "" {
		_ = SDL.ShowSimpleMessageBox({.ERROR}, "Can't move to Trash", strings.clone_to_cstring(failed, context.temp_allocator), v.window)
	}
}

// Takes the photo at position p out of the list and the grid, keeping what
// was loaded for the others. The selection moves to the cell that takes its
// place; image mode shows the photo after it.
@(private = "file")
remove_photo :: proc(v: ^Viewer, p: int) {
	g := &v.grid
	b := &g.browse
	id := id_at(v, p)
	cell := cell_of_pos(v, p)
	gif_player_stop(v)
	// The header pass reads positions on its own threads: it stops, and
	// starts again if it wasn't done.
	// Results not taken yet are by id, so still good; a chunk that finishes
	// after this is read again by the new pass.
	headers_drain(&v.headers, &g.headers)
	unfinished := headers_running(&v.headers)
	headers_stop(&v.headers)
	v.headers = {}

	library.list_remove(v.list, p)
	v.n -= 1
	if v.cur > p || v.cur == v.n do v.cur = max(0, v.cur - 1)
	forget_thumb(v, id)
	forget_slot(v, id)
	if v.n > 1 && unfinished do headers_start(&v.headers, v.list, v.cur, v.loader.wake_type, v.cache, v.opts.stats)

	// Cells after it show other photos now.
	reset_thumb_range(v)
	if v.mode == .Image {
		// The folder view's counts change: it is built again for the photo
		// shown, which is where going back to the grid takes it anyway.
		if browsing(v) && v.n > 0 do browse_build(v, v.list.dirs[v.list.entries[id_at(v, v.cur)].dir])
		g.dirty = true
		stop_strip(v)
		view_reset(v)
		refresh_neighbors(v)
		set_title(v)
		return
	}
	if browsing(v) {
		browse_build(v, b.level)
		b.fresh = false // keeps the scroll position
		if cell_count(v) == 0 {
			// The folder held only this photo.
			browse_up(v)
			return
		}
	}
	grid_relayout(v)
	if n := cell_count(v); n > 0 {
		c := min(cell, n - 1) if cell >= 0 else 0
		if q := cell_pos(v, c); q >= 0 {
			b.sel = -1
			v.cur = q
		} else {
			b.sel = c
		}
	}
	set_title(v)
	v.dirty = true
}
