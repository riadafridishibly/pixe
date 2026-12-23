package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "clay"
import "ui"

// Folder view: the grid shows one folder at a time, like a file browser. Its
// subfolders come first as square tiles, each showing the first photo in its
// subtree and how many photos the subtree holds, then the photos directly in
// the folder. A bar over the top shows the folder's path; clicking a segment
// goes to that folder. With several folders opened, the top level holds a
// tile for each.
//
// The feed lays out cells: the folder tiles, then the folder's own photos,
// which sit together in the view order. Outside the folder view there are no
// tiles and cell c is position c.
//
// Sizes are points.

BAR_HEIGHT :: 44
BAR_TEXT :: 14
BAR_BUTTON :: 28 // height of the up button and the path segments
BAR_BG :: clay.Color{0.08, 0.08, 0.08, 0.92}
TILE_CAPTION :: 50 // below a folder tile's cover: its name and photo count
TILE_CAPTION_PAD :: 10
TILE_NAME :: 14
TILE_COUNT :: 12
TILE_CAPTION_BG :: ui.Color{0.15, 0.15, 0.16, 1}
TILE_STACK :: 5 // height of each edge peeking out above a folder tile's cover, gap included
TILE_STACK_GAP :: 1.5
TILE_STACK_INSET :: 8 // how much narrower each edge is than the one in front
TILE_STACK_COLORS :: [2]ui.Color{{0.4, 0.4, 0.42, 1}, {0.26, 0.26, 0.28, 1}} // front, back
ALL_FOLDERS :: "All folders" // the top level when several folders were opened

Folder :: struct {
	dir:   string, // as the scanner stores it; a prefix of the paths of the folders inside
	name:  string, // HOME_CRUMB for the home folder
	first: int, // the first position in its subtree, whose photo is the cover
	count: int, // photos in its subtree
}

Browse :: struct {
	on:      bool,
	built:   bool, // folders, first and count are for level
	level:   string, // the folder shown; "" is the top over several opened folders
	folders: [dynamic]Folder,
	first:   int, // the level's own photos are positions first ..< first + count
	count:   int,
	sel:     int, // the selected folder tile; -1: the selection is the photo at v.cur
	fresh:   bool, // cells changed meaning since the last layout
}

browse_init :: proc(v: ^Viewer) -> bool {
	b := &v.grid.browse
	b.on = v.opts.folder_view
	b.sel = -1
	return paths_init(v)
}

browse_destroy :: proc(v: ^Viewer) {
	paths_destroy(v)
	delete(v.grid.browse.folders)
}

browsing :: proc(v: ^Viewer) -> bool {
	return v.grid.browse.on && v.list != nil
}

// ---- cells ----

cell_count :: proc(v: ^Viewer) -> int {
	b := &v.grid.browse
	return len(b.folders) + b.count if browsing(v) else v.n
}

// The position a cell shows, or -1 for a folder tile.
cell_pos :: proc(v: ^Viewer, c: int) -> int {
	b := &v.grid.browse
	if !browsing(v) do return c
	f := len(b.folders)
	return -1 if c < f else b.first + c - f
}

// The entry whose thumbnail a cell shows: its photo, or a folder's cover.
cell_id :: proc(v: ^Viewer, c: int) -> int {
	if p := cell_pos(v, c); p >= 0 do return id_at(v, p)
	return id_at(v, v.grid.browse.folders[c].first)
}

// The cell showing the photo at position p, or -1.
cell_of_pos :: proc(v: ^Viewer, p: int) -> int {
	b := &v.grid.browse
	if !browsing(v) do return p
	if p < b.first || p >= b.first + b.count do return -1
	return len(b.folders) + p - b.first
}

// A cell showing entry id's thumbnail, or -1.
cell_of_id :: proc(v: ^Viewer, id: int) -> int {
	p := pos_of(v, id)
	if c := cell_of_pos(v, p); c >= 0 || !browsing(v) do return c
	for f, i in v.grid.browse.folders do if f.first == p do return i
	return -1
}

// The selected cell.
cur_cell :: proc(v: ^Viewer) -> int {
	b := &v.grid.browse
	if browsing(v) && b.sel >= 0 do return b.sel
	return max(0, cell_of_pos(v, v.cur))
}

// A position near the cells on screen, for the header pass to read around.
cell_center_pos :: proc(v: ^Viewer, c: int) -> int {
	if p := cell_pos(v, c); p >= 0 do return p
	return v.grid.browse.folders[c].first
}

// ---- levels ----

// The folder the view starts at: the opened folder, or the top over several.
// An opened folder inside another one is part of it.
@(private = "file")
browse_top :: proc(v: ^Viewer) -> string {
	g := &v.grid
	top := ""
	for r in g.roots {
		outer := g.roots[root_of(v, r.dir, outer = true)].dir
		if top == "" do top = outer
		else if outer != top do return ""
	}
	return top
}

@(private = "file")
root_label :: proc(v: ^Viewer, r: int) -> string {
	g := &v.grid
	abs := g.roots[r].abs
	if g.home != "" && abs == g.home do return HOME_CRUMB
	return filepath.base(abs)
}

// Shows `level`. The selection stays on the photo at v.cur if it is in the
// level, else goes to the tile of the folder holding `from` (the level just
// left, when going up), else to the first cell.
browse_build :: proc(v: ^Viewer, level: string, from := "") {
	g := &v.grid
	b := &g.browse
	l := v.list
	b.level = level
	b.built = true
	b.fresh = true
	reset_thumb_range(v)
	clear(&b.folders)
	b.count = 0

	// What each folder of the list is to the level: -2 outside it, -1 the
	// level itself, else the index of the tile holding it.
	class := make([]int, len(l.dirs), context.temp_allocator)
	tiles := make(map[string]int, allocator = context.temp_allocator)
	for d, i in l.dirs {
		child, name: string
		switch {
		case level == "":
			r := root_of(v, d, outer = true)
			if r < 0 {
				class[i] = -2
				continue
			}
			child, name = g.roots[r].dir, root_label(v, r)
		case d == level:
			class[i] = -1
			continue
		case under(d, level):
			start := len(level)
			for start < len(d) && d[start] == filepath.SEPARATOR do start += 1
			end := strings.index_byte(d[start:], filepath.SEPARATOR)
			end = len(d) if end < 0 else start + end
			child, name = d[:end], d[start:end]
		case:
			class[i] = -2
			continue
		}
		k, ok := tiles[child]
		if !ok {
			k = len(b.folders)
			tiles[child] = k
			append(&b.folders, Folder{dir = child, name = name, first = -1})
		}
		class[i] = k
	}

	// The list is sorted by folder, so the level's own photos are together.
	b.first = -1
	for p in 0 ..< v.n {
		switch k := class[l.entries[id_at(v, p)].dir]; k {
		case -2:
		case -1:
			if b.first < 0 do b.first = p
			b.count += 1
		case:
			f := &b.folders[k]
			if f.first < 0 do f.first = p
			f.count += 1
		}
	}
	b.first = max(b.first, 0)
	// Folders the list holds no photos for (the opened folders' parents).
	for i := len(b.folders) - 1; i >= 0; i -= 1 do if b.folders[i].count == 0 do ordered_remove(&b.folders, i)
	slice.sort_by(b.folders[:], proc(a, b: Folder) -> bool {return a.first < b.first})

	b.sel = -1
	if cell_of_pos(v, v.cur) < 0 {
		b.sel = 0
		for f, i in b.folders {
			if from != "" && under(from, f.dir) {
				b.sel = i
				break
			}
		}
		if len(b.folders) == 0 {
			b.sel = -1
			if b.count > 0 do v.cur = b.first
		}
	}
	g.dirty = true
	g.has_desired = false
}

// The path segments from the top to the level shown.
browse_crumbs :: proc(v: ^Viewer) -> []Crumb {
	b := &v.grid.browse
	out := make([dynamic]Crumb, context.temp_allocator)
	if browse_top(v) == "" do append(&out, Crumb{label = ALL_FOLDERS, dir = "", go = true})
	if b.level != "" do append(&out, ..path_crumbs(v, b.level, outer = true))
	return out[:]
}

// The folder above the one shown, if the view can go there.
browse_parent :: proc(v: ^Viewer) -> (string, bool) {
	crumbs := browse_crumbs(v)
	for i := len(crumbs) - 2; i >= 0; i -= 1 {
		if crumbs[i].go do return crumbs[i].dir, true
	}
	return "", false
}

// Shows a folder in the folder view, turning it on if needed. Going up
// keeps the selection on the folder it came from.
browse_show :: proc(v: ^Viewer, level: string) {
	g := &v.grid
	b := &g.browse
	if v.list == nil do return
	if !b.on {
		b.on = true
		b.built = false
		apply_sort(v)
	}
	if b.built && level == b.level do return
	browse_build(v, level, b.level if b.built else "")
	grid_relayout(v) // from the top
	scroll_to_selection(v, animate = false)
	set_title(v)
	v.dirty = true
}

// One level up; returns false at the top.
browse_up :: proc(v: ^Viewer) -> bool {
	dir, ok := browse_parent(v)
	if ok do browse_show(v, dir)
	return ok
}

// Opens a folder tile.
browse_open :: proc(v: ^Viewer, tile: int) {
	browse_show(v, v.grid.browse.folders[tile].dir)
}

// Turns the folder view on or off. It opens at the folder holding the
// selected photo.
toggle_browse :: proc(v: ^Viewer) {
	b := &v.grid.browse
	b.on = !b.on
	apply_sort(v)
	if b.on && v.list != nil && v.n > 0 {
		browse_build(v, v.list.dirs[v.list.entries[id_at(v, v.cur)].dir])
	} else {
		b.sel = -1
		b.fresh = true
		reset_thumb_range(v)
	}
	grid_relayout(v)
	scroll_to_selection(v, animate = false)
	set_title(v)
}

// Shows the folder holding the photo at v.cur when the folder shown doesn't
// hold it, after moving through photos in image mode. The first time, once
// the scan is done, it starts at the top instead, unless a single photo was
// opened.
browse_follow :: proc(v: ^Viewer) {
	b := &v.grid.browse
	if !browsing(v) || v.n == 0 do return
	if !b.built && v.scan.start_id < 0 {
		browse_build(v, browse_top(v))
		return
	}
	if b.built && (b.sel >= 0 || cell_of_pos(v, v.cur) >= 0) do return
	browse_build(v, v.list.dirs[v.list.entries[id_at(v, v.cur)].dir])
}

// ---- drawing ----

// The bar over the top of the folder view: an up button, the path, and what
// the folder holds. Part of layout_paths.
layout_bar :: proc(v: ^Viewer) {
	g := &v.grid
	b := &g.browse
	p := &g.paths
	crumbs := browse_crumbs(v)
	_, has_up := browse_parent(v)

	summary: string
	{
		n := len(b.folders)
		parts := make([dynamic]string, context.temp_allocator)
		if n > 0 do append(&parts, fmt.tprintf("%d folder%s", n, "" if n == 1 else "s"))
		if b.count > 0 do append(&parts, fmt.tprintf("%d photo%s", b.count, "" if b.count == 1 else "s"))
		summary = strings.join(parts[:], "  ·  ", context.temp_allocator)
	}
	avail := v.pts_w - 2 * GRID_PADDING - 8 - path_width(v, summary, 12, .Regular) - 24
	if has_up do avail -= BAR_BUTTON + 8

	if clay.UI()({
		floating = {attachTo = .Root, zIndex = 3},
		layout = {
			sizing = {clay.SizingFixed(v.pts_w), clay.SizingFixed(BAR_HEIGHT)},
			padding = {left = GRID_PADDING, right = GRID_PADDING + 4},
			childGap = 4,
			childAlignment = {y = .Center},
		},
		backgroundColor = BAR_BG,
		border = {color = CHROME_EDGE, width = {bottom = 1}},
	}) {
		if has_up {
			id := clay.ID("up")
			if clay.UI()({
				id = id,
				layout = {sizing = {clay.SizingFixed(BAR_BUTTON), clay.SizingFixed(BAR_BUTTON)}, childAlignment = {.Center, .Center}},
				backgroundColor = PATH_HOVER if p.hover == id.id else {},
				cornerRadius = clay.CornerRadiusAll(BAR_BUTTON / 2),
			}) {
				path_icon(.Chevron_Left, 18, ui.FG)
			}
			append(&p.hits, Path_Hit{id = id, up = true})
		}
		layout_path(v, "bar", crumbs, BAR_TEXT, avail, BAR_BUTTON, live_last = false)
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
		clay.TextDynamic(summary, path_text(12, ui.DIM, .Regular))
	}
}

// Two edges peeking out above a folder tile's cover, each narrower and
// fainter than the one in front, so the tile reads as a stack of photos.
// Returns the cover's top.
folder_stack :: proc(v: ^Viewer, x0, y0, x1, scale: f32) -> f32 {
	t := &v.text
	pt :: proc(x, scale: f32) -> f32 {return math.round(x * scale)}
	step, inset := pt(TILE_STACK, scale), pt(TILE_STACK_INSET, scale)
	gap := max(1, pt(TILE_STACK_GAP, scale))
	r := pt(3, scale)
	colors := TILE_STACK_COLORS
	for i in 0 ..< 2 {
		// The back edge is at the top.
		bottom := y0 + f32(2 - i) * step - gap
		in_x := f32(i + 1) * inset
		ui.round_rect(t, x0 + in_x, bottom - step + gap, x1 - in_x, bottom, colors[i], {radii = {r, r, 0, 0}})
	}
	return y0 + 2 * step
}

// The caption under a folder tile's cover, y0 ..< y1: the folder icon and
// name, and the photo count under them.
folder_caption :: proc(v: ^Viewer, f: Folder, x0, y0, x1, y1, scale: f32) {
	t := &v.text
	pt :: proc(x, scale: f32) -> f32 {return math.round(x * scale)}
	ui.rect(t, x0, y0, x1, y1, TILE_CAPTION_BG)
	pad := pt(TILE_CAPTION_PAD, scale)
	name_size, count_size := pt(TILE_NAME, scale), pt(TILE_COUNT, scale)
	room := x1 - x0 - 2 * pad
	if room <= 0 do return
	name_base := y0 + pad + ui.cap_height(t, name_size, .Semibold)
	count_base := y1 - pad
	x := x0 + pad
	name := f.name
	icon := ui.Icon.Folder
	if name == HOME_CRUMB {
		icon = .Home
		name = v.grid.home_name
	}
	x += ui.icon(t, x, name_base - ui.cap_height(t, name_size, .Semibold) / 2, icon, name_size, ui.DIM) + pt(6, scale)
	name = ui.fit_right(t, name, name_size, room - (x - x0 - pad), .Semibold)
	ui.text(t, x, name_base - ui.ascender(t, name_size, .Semibold), name, name_size, ui.FG, font = .Semibold)
	count := fmt.tprintf("%d photo%s", f.count, "" if f.count == 1 else "s")
	ui.text(t, x0 + pad, count_base - ui.ascender(t, count_size, .Regular), count, count_size, ui.DIM, font = .Regular)
}
