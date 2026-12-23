package main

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
// scroll input, like the palette. The same menu drops from the sort and view
// buttons of the bar over the grid, with the choice in effect checked.
//
// Move to Trash and Delete Permanently ask first (trash_dialog.odin), and
// work on photos on other machines too. Then the photo leaves the list in
// place: the grid keeps its scroll position and selects the
// photo after it, and image mode shows the next one.
//
// Sizes are points.

MENU_W :: 230
MENU_PAD :: 5
MENU_ROW_H :: 28
MENU_SEP_H :: 9
MENU_TEXT :: 14
MENU_KEYS_TEXT :: 13
MENU_CHECK_W :: 22 // left of the names in the bar's menus
MENU_SEL :: clay.Color{1, 1, 1, 0.1}

Menu_Item :: enum u8 {
	Open,
	Reveal,
	Copy_Image,
	Copy_Path,
	Trash,
	Delete,
	Sort_Name,
	Sort_Taken,
	Sort_Modified,
	View_Plain,
	View_Months,
	View_Headers,
	View_Folders,
}

Menu :: struct {
	layer:   ui.Layer,
	open:    bool,
	cell:    int, // the cell it is for; -1 for the image shown in image mode, or the bar's menus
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
		if g.paths.hover != 0 || y < BAR_HEIGHT do return
		if g.dirty do grid_relayout(v)
		c = feed.hit(&g.feed, x, y + g.scroll)
		if c < 0 do return
		select(v, c, scroll = false)
		pos = cell_pos(v, c)
	} else if v.chrome.hover != .None {
		return // on the image's buttons
	}

	m.count = 0
	add :: menu_add
	if v.mode == .Grid do add(m, .Open)
	remote := pos >= 0 && library.is_remote(v.list, id_at(v, pos))
	if !remote do add(m, .Reveal)
	if pos >= 0 do add(m, .Copy_Image)
	add(m, .Copy_Path)
	if pos >= 0 && (remote || platform.CAN_TRASH) do add(m, .Trash)
	if pos >= 0 do add(m, .Delete)

	// Opens down and right of the pointer, or up and left where it wouldn't fit.
	w, h := f32(MENU_W), menu_height(m)
	m.at = {x, y}
	if x + w > v.pts_w do m.at.x = max(0, x - w)
	if y + h > v.pts_h do m.at.y = max(0, y - h)
	m.pointer = {x, y}
	menu_show(v, c)
}

// Opens the bar's sort or view menu under its button, whose right edge is at
// `right`.
menu_drop :: proc(v: ^Viewer, kind: Path_Hit_Kind, right: f32) {
	m := &v.menu
	if v.scanning || v.n == 0 do return
	m.count = 0
	if kind == .Sort do for item in Menu_Item.Sort_Name ..= Menu_Item.Sort_Modified do menu_add(m, item)
	else do for item in Menu_Item.View_Plain ..= Menu_Item.View_Folders {
		if item == .View_Months && v.sort_key == .Name do continue
		menu_add(m, item)
	}
	m.at = {max(0, right - MENU_W), BAR_HEIGHT - 4}
	m.pointer = v.grid.paths.pointer
	menu_show(v, -1)
}

@(private = "file")
menu_add :: proc(m: ^Menu, item: Menu_Item) {
	m.items[m.count] = item
	m.count += 1
}

@(private = "file")
menu_show :: proc(v: ^Viewer, cell: int) {
	m := &v.menu
	m.open, m.cell, m.sel = true, cell, -1
	v.grid.coasting = false // it would carry the tile away from the menu
	// macOS sends right clicks to a window in the background without
	// bringing it forward, for example after Reveal in Finder. The menu is
	// part of the window, so it comes forward now: in the background it gets
	// no pointer motion, and the click that would bring it forward is
	// dropped, or reported where the pointer last moved over it.
	if SDL.GetKeyboardFocus() != v.window {
		_ = SDL.RaiseWindow(v.window)
		platform.activate_app()
	}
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
	case .Trash, .Delete:
		if v.trash.job == nil do trash_ask(v, v.cur if c < 0 else cell_pos(v, c), item == .Delete)
	case .Sort_Name:
		set_sort(v, .Name)
	case .Sort_Taken:
		set_sort(v, .Taken)
	case .Sort_Modified:
		set_sort(v, .Modified)
	case .View_Plain:
		set_view(v, .Plain)
	case .View_Months:
		set_view(v, .Months)
	case .View_Headers:
		set_view(v, .Headers)
	case .View_Folders:
		set_view(v, .Folders)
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
	for i in 0 ..< m.count do if separates(m, i) do h += MENU_SEP_H
	return h
}

// Whether a line goes above item i: before the first of Trash and Delete.
@(private = "file")
separates :: proc(m: ^Menu, i: int) -> bool {
	DESTRUCTIVE :: bit_set[Menu_Item]{.Trash, .Delete}
	return m.items[i] in DESTRUCTIVE && (i == 0 || m.items[i - 1] not_in DESTRUCTIVE)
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
	case .Delete:
		return "Delete Permanently…", "⌥⌘⌫"
	case .Sort_Name:
		return "Name", ""
	case .Sort_Taken:
		return "Date Taken", ""
	case .Sort_Modified:
		return "Date Modified", ""
	case .View_Plain:
		return "All Photos", ""
	case .View_Months:
		return "Month Headers", "M"
	case .View_Headers:
		return "Folder Headers", "⇧F"
	case .View_Folders:
		return "Folder View", "B"
	}
	return "", ""
}

// Whether an item of the bar's menus is the choice in effect.
@(private = "file")
is_checked :: proc(v: ^Viewer, item: Menu_Item) -> bool {
	#partial switch item {
	case .Sort_Name:
		return v.sort_key == .Name
	case .Sort_Taken:
		return v.sort_key == .Taken
	case .Sort_Modified:
		return v.sort_key == .Modified
	case .View_Plain:
		return grid_view(v) == .Plain
	case .View_Months:
		return grid_view(v) == .Months
	case .View_Headers:
		return grid_view(v) == .Headers
	case .View_Folders:
		return grid_view(v) == .Folders
	}
	return false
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
				if separates(m, i) {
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
					if item >= .Sort_Name {
						if clay.UI()({layout = {sizing = {width = clay.SizingFixed(MENU_CHECK_W)}}}) {
							if is_checked(v, item) do path_icon(.Check, MENU_TEXT, ui.FG)
						}
					}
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

// Whether the selected photo can be deleted, when no other is going.
can_delete :: proc(v: ^Viewer) -> bool {
	return !v.scanning && v.n > 0 && v.trash.job == nil && selected_pos(v) >= 0
}

// Whether the selected photo can go to the trash: this machine's, or the
// host's for one on another machine.
can_trash :: proc(v: ^Viewer) -> bool {
	return can_delete(v) && (platform.CAN_TRASH || library.is_remote(v.list, id_at(v, selected_pos(v))))
}

trash_selected :: proc(v: ^Viewer) {
	if can_trash(v) do trash_ask(v, selected_pos(v))
}

delete_selected :: proc(v: ^Viewer) {
	if can_delete(v) do trash_ask(v, selected_pos(v), permanent = true)
}

// Takes the photo at position p out of the list and the grid, keeping what
// was loaded for the others. When it was the one selected, the selection
// moves to the cell that takes its place, and image mode shows the photo
// after it; else the selection and the view stay as they are (a delete
// finishes after the user has moved on).
remove_photo :: proc(v: ^Viewer, p: int) {
	g := &v.grid
	b := &g.browse
	id := id_at(v, p)
	cell := cell_of_pos(v, p)
	selected := selected_pos(v) == p
	if v.player != nil && v.player.id == id do gif_player_stop(v)
	library.list_remove(v.list, p)
	v.n -= 1
	if v.cur > p || v.cur == v.n do v.cur = max(0, v.cur - 1)
	forget_thumb(v, id)
	forget_slot(v, id)

	// Cells after it show other photos now.
	reset_thumb_range(v)
	if v.n == 0 {
		// The last one: the grid, which shows that there are none.
		if v.mode == .Image do enter_grid(v)
		if browsing(v) do browse_build(v, b.level)
		grid_relayout(v)
		set_title(v)
		v.dirty = true
		return
	}
	if v.mode == .Image {
		// The folder view's counts change: it is built again for the photo
		// shown, which is where going back to the grid takes it anyway.
		if browsing(v) do browse_build(v, v.list.dirs[v.list.entries[id_at(v, v.cur)].dir])
		g.dirty = true
		if selected {
			stop_strip(v)
			view_reset(v)
		}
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
	if n := cell_count(v); selected && n > 0 {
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
