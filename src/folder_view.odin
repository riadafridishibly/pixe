package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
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
BAR_HOVER :: clay.Color{1, 1, 1, 0.1}
BAR_SEPARATOR :: "›"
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

// What the pointer is over in the bar, besides a path segment's index.
BAR_NONE :: -1
BAR_UP :: -2

Folder :: struct {
	dir:   string, // as the scanner stores it; a prefix of the paths of the folders inside
	name:  string, // HOME_CRUMB for the home folder
	first: int, // the first position in its subtree, whose photo is the cover
	count: int, // photos in its subtree
}

// A path segment in the bar and the folder it goes to.
Crumb :: struct {
	dir:   string,
	label: string, // HOME_CRUMB for the home folder
}

Browse :: struct {
	on:      bool,
	built:   bool, // folders, first and count are for level
	level:   string, // the folder shown; "" is the top over several opened folders
	folders: [dynamic]Folder,
	first:   int, // the level's own photos are positions first ..< first + count
	count:   int,
	sel:     int, // the selected folder tile; -1: the selection is the photo at v.cur
	layer:   ui.Layer,
	pointer: [2]f32, // points
	hover:   int, // a segment's index, or BAR_UP or BAR_NONE
}

browse_init :: proc(v: ^Viewer) -> bool {
	b := &v.grid.browse
	b.on = v.opts.folder_view
	b.sel, b.hover = -1, BAR_NONE
	return ui.layer_init(&b.layer, &v.text)
}

browse_destroy :: proc(v: ^Viewer) {
	ui.layer_destroy(&v.grid.browse.layer)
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
@(private = "file")
browse_top :: proc(v: ^Viewer) -> string {
	g := &v.grid
	if len(g.roots) == 0 do return ""
	for r in g.roots[1:] do if r.dir != g.roots[0].dir do return ""
	return g.roots[0].dir
}

// The opened folder that dir is in, the innermost if they nest; -1 if none.
@(private = "file")
root_of :: proc(v: ^Viewer, dir: string) -> int {
	g := &v.grid
	best := -1
	for r, i in g.roots {
		if !under(dir, r.dir) do continue
		if best < 0 || len(r.dir) > len(g.roots[best].dir) do best = i
	}
	return best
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
			r := root_of(v, d)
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
		if len(b.folders) == 0 && b.count > 0 {
			b.sel = -1
			v.cur = b.first
		}
	}
	g.dirty = true
	g.has_desired = false
}

// The path segments from the top to the level shown.
browse_crumbs :: proc(v: ^Viewer) -> []Crumb {
	g := &v.grid
	b := &g.browse
	out := make([dynamic]Crumb, context.temp_allocator)
	if browse_top(v) == "" do append(&out, Crumb{"", ALL_FOLDERS})
	if b.level == "" do return out[:]
	r := root_of(v, b.level)
	if r < 0 {
		append(&out, Crumb{b.level, b.level})
		return out[:]
	}
	append(&out, Crumb{g.roots[r].dir, root_label(v, r)})
	level := b.level
	i := len(g.roots[r].dir)
	for i < len(level) {
		for i < len(level) && level[i] == filepath.SEPARATOR do i += 1
		if i >= len(level) do break
		end := strings.index_byte(level[i:], filepath.SEPARATOR)
		end = len(level) if end < 0 else i + end
		append(&out, Crumb{level[:end], level[i:end]})
		i = end
	}
	return out[:]
}

// Goes to another folder, keeping the selection on the folder it came from
// when going up.
browse_go :: proc(v: ^Viewer, level: string) {
	g := &v.grid
	b := &g.browse
	if level == b.level do return
	from := b.level
	browse_build(v, level, from)
	grid_relayout(v)
	g.scroll, g.target, g.animating, g.coasting = 0, 0, false, false
	scroll_to_selection(v, animate = false)
	g.refresh = true
	set_title(v)
	v.dirty = true
}

// One level up; returns false at the top.
browse_up :: proc(v: ^Viewer) -> bool {
	crumbs := browse_crumbs(v)
	if len(crumbs) < 2 do return false
	browse_go(v, crumbs[len(crumbs) - 2].dir)
	return true
}

// Opens a folder tile.
browse_open :: proc(v: ^Viewer, tile: int) {
	browse_go(v, v.grid.browse.folders[tile].dir)
}

// Turns the folder view on or off. It opens at the folder holding the
// selected photo.
toggle_browse :: proc(v: ^Viewer) {
	b := &v.grid.browse
	b.on = !b.on
	b.hover = BAR_NONE
	if b.on && v.list != nil && v.n > 0 {
		browse_build(v, v.list.dirs[v.list.entries[id_at(v, v.cur)].dir])
	} else {
		b.sel = -1
		v.grid.dirty = true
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

// ---- input ----

// What the pointer is over in the bar's last layout.
@(private = "file")
bar_hit :: proc(v: ^Viewer, down: bool) -> int {
	b := &v.grid.browse
	if !browsing(v) || v.mode != .Grid do return BAR_NONE
	ui.layer_pointer(&b.layer, b.pointer, down)
	if clay.PointerOver(clay.ID("up")) do return BAR_UP
	for i in 0 ..< len(browse_crumbs(v)) {
		if clay.PointerOver(clay.ID("crumb", u32(i))) do return i
	}
	return BAR_NONE
}

browse_motion :: proc(v: ^Viewer, x, y: f32) {
	b := &v.grid.browse
	b.pointer = {x, y}
	if h := bar_hit(v, false); h != b.hover {
		b.hover = h
		v.dirty = true
	}
}

browse_leave :: proc(v: ^Viewer) {
	if v.grid.browse.hover != BAR_NONE do v.dirty = true
	v.grid.browse.hover = BAR_NONE
}

// A click at y in points. Returns whether the bar took it.
browse_click :: proc(v: ^Viewer, x, y: f32) -> bool {
	b := &v.grid.browse
	if !browsing(v) || y >= BAR_HEIGHT do return false
	b.pointer = {x, y}
	switch hit := bar_hit(v, true); hit {
	case BAR_NONE:
	case BAR_UP:
		browse_up(v)
	case:
		crumbs := browse_crumbs(v)
		if hit < len(crumbs) do browse_go(v, crumbs[hit].dir)
	}
	return true
}

// ---- drawing ----

@(private = "file")
bar_text :: proc(size: u16, color: ui.Color, font := ui.Font.Medium) -> ^clay.TextElementConfig {
	return clay.TextConfig({textColor = color, fontId = u16(font), fontSize = size, wrapMode = .None})
}

@(private = "file")
bar_icon :: proc(i: ui.Icon, size: u16, color: ui.Color) {
	buf, n := utf8.encode_rune(rune(i))
	clay.TextDynamic(strings.clone(string(buf[:n]), context.temp_allocator), bar_text(size, color, .Icons))
}

// The bar over the top of the folder view: an up button, the path, and what
// the folder holds.
layout_bar :: proc(v: ^Viewer) {
	g := &v.grid
	b := &g.browse
	t := &v.text
	scale := v.pix_w / v.pts_w
	crumbs := browse_crumbs(v)

	summary: string
	{
		n := len(b.folders)
		parts := make([dynamic]string, context.temp_allocator)
		if n > 0 do append(&parts, fmt.tprintf("%d folder%s", n, "" if n == 1 else "s"))
		if b.count > 0 do append(&parts, fmt.tprintf("%d photo%s", b.count, "" if b.count == 1 else "s"))
		summary = strings.join(parts[:], "  ·  ", context.temp_allocator)
	}

	// Leading segments that don't fit give way to "…".
	measure :: proc(t: ^ui.Text, s: string, font: ui.Font, scale: f32) -> f32 {
		return ui.width(t, s, BAR_TEXT * scale, font) / scale
	}
	seg_w :: proc(v: ^Viewer, c: Crumb, last: bool, scale: f32) -> f32 {
		t := &v.text
		label := v.grid.home_name if c.label == HOME_CRUMB else c.label
		w := measure(t, label, .Semibold if last else .Medium, scale) + 20
		if c.label == HOME_CRUMB do w += ui.icon_width(t, .Home, BAR_TEXT * scale) / scale + 6
		return w + measure(t, BAR_SEPARATOR, .Medium, scale) + 4
	}
	avail := v.pts_w - 2 * GRID_PADDING - 8 - measure(t, summary, .Regular, scale) - 24
	if len(crumbs) > 1 do avail -= BAR_BUTTON + 6
	shown := 0
	total: f32
	for i := len(crumbs) - 1; i >= 0; i -= 1 {
		w := seg_w(v, crumbs[i], i == len(crumbs) - 1, scale)
		if i < len(crumbs) - 1 && total + w + 30 > avail do break
		total += w
		shown += 1
	}
	skip := len(crumbs) - shown

	ui.layer_begin(&b.layer, v.pts_w, v.pts_h, scale, b.pointer, false)
	if clay.UI()({
		id = clay.ID("bar"),
		layout = {
			sizing = {clay.SizingGrow({}), clay.SizingFixed(BAR_HEIGHT)},
			padding = {left = GRID_PADDING, right = GRID_PADDING + 4},
			childGap = 2,
			childAlignment = {y = .Center},
		},
		backgroundColor = BAR_BG,
		border = {color = CHROME_EDGE, width = {bottom = 1}},
	}) {
		if len(crumbs) > 1 {
			if clay.UI()({
				id = clay.ID("up"),
				layout = {sizing = {clay.SizingFixed(BAR_BUTTON), clay.SizingFixed(BAR_BUTTON)}, childAlignment = {.Center, .Center}},
				backgroundColor = BAR_HOVER if b.hover == BAR_UP else {},
				cornerRadius = clay.CornerRadiusAll(BAR_BUTTON / 2),
			}) {
				bar_icon(.Chevron_Left, 18, ui.FG)
			}
			if clay.UI()({layout = {sizing = {width = clay.SizingFixed(6)}}}) {}
		}
		if skip > 0 {
			clay.Text("…", bar_text(BAR_TEXT, ui.FAINT))
			clay.Text("  " + BAR_SEPARATOR + "  ", bar_text(BAR_TEXT, ui.FAINT))
		}
		for i in skip ..< len(crumbs) {
			c := crumbs[i]
			last := i == len(crumbs) - 1
			if clay.UI()({
				id = clay.ID("crumb", u32(i)),
				layout = {sizing = {height = clay.SizingFixed(BAR_BUTTON)}, padding = {left = 10, right = 10}, childGap = 6, childAlignment = {y = .Center}},
				backgroundColor = BAR_HOVER if b.hover == i && !last else {},
				cornerRadius = clay.CornerRadiusAll(6),
			}) {
				color := ui.FG if last || b.hover == i else ui.DIM
				label := c.label
				if label == HOME_CRUMB {
					bar_icon(.Home, BAR_TEXT, color)
					label = g.home_name
				}
				clay.TextDynamic(label, bar_text(BAR_TEXT, color, .Semibold if last else .Medium))
			}
			if !last do clay.Text(BAR_SEPARATOR, bar_text(BAR_TEXT, ui.FAINT))
		}
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
		clay.TextDynamic(summary, bar_text(12, ui.DIM, .Regular))
	}
	ui.layer_end(&b.layer)
	// The layout moved under a still pointer: hover follows it.
	if h := bar_hit(v, false); h != b.hover {
		b.hover = h
		v.dirty = true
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
