package main

import "core:math"
import "core:path/filepath"
import "core:strings"
import "core:unicode/utf8"
import "clay"
import "feed"
import "ui"

// Folder paths in the grid, laid out with Clay: in the bar over it
// (grid_bar.odin) and in the section headers. A segment naming a folder in the
// list highlights under the pointer, and clicking it shows that folder in
// the folder view.
//
// The layout is rebuilt every frame. Pointer events are tested against the
// hits the last one recorded.
//
// Sizes are points.

PATH_SEPARATOR :: "›"
PATH_PAD :: 8 // inside a segment, around its label
PATH_HOVER :: clay.Color{1, 1, 1, 0.1}

// A path segment and the folder it goes to.
Crumb :: struct {
	label: string, // HOME_CRUMB for the home folder
	dir:   string, // as the scanner stores it; outlives the frame
	go:    bool, // false above the opened folder, which the list doesn't hold
}

Path_Hit_Kind :: enum u8 {
	Folder, // a path segment
	Up, // the folder view's up button
	Sort, // the bar's menus
	View,
}

Path_Hit :: struct {
	id:   clay.ElementId,
	kind: Path_Hit_Kind,
	dir:  string, // the segment's folder
}

Path_UI :: struct {
	layer:   ui.Layer,
	pointer: [2]f32, // points
	hits:    [dynamic]Path_Hit, // from the last layout
	hover:   u32, // the element under the pointer, 0 for none
}

paths_init :: proc(v: ^Viewer) -> bool {
	return ui.layer_init(&v.grid.paths.layer, &v.text)
}

paths_destroy :: proc(v: ^Viewer) {
	ui.layer_destroy(&v.grid.paths.layer)
	delete(v.grid.paths.hits)
}

// The path of a folder of the list as segments, the last one its own name.
// Paths start at the opened folder (the outermost one with `outer`, when
// opened folders nest), or with --full-path at the root; a path through the
// home folder starts with HOME_CRUMB in its place. Labels are
// temp-allocated, dirs are slices of `dir` or of the opened folders.
path_crumbs :: proc(v: ^Viewer, dir: string, outer := false) -> []Crumb {
	g := &v.grid
	out := make([dynamic]Crumb, context.temp_allocator)
	split :: proc(out: ^[dynamic]Crumb, path: string) {
		for part in strings.split(path, filepath.SEPARATOR_STRING, context.temp_allocator) {
			if part != "" && part != "." do append(out, Crumb{label = part})
		}
	}
	best := root_of(v, dir, outer)
	if best < 0 {
		split(&out, dir)
		if len(out) == 0 do append(&out, Crumb{label = dir})
		return out[:]
	}
	root := g.roots[best]
	rest := dir[len(root.dir):]
	abs, _ := filepath.join({root.abs, rest}, context.temp_allocator)
	if g.home != "" && under(abs, g.home) && (v.opts.full_path || under(g.home, root.abs)) {
		append(&out, Crumb{label = HOME_CRUMB})
		split(&out, abs[len(g.home):])
	} else if v.opts.full_path {
		split(&out, abs)
	} else {
		append(&out, Crumb{label = root.label})
		split(&out, rest)
	}
	if len(out) == 0 do append(&out, Crumb{label = dir})

	// From the end, segments name the folders below the opened one, then
	// the opened one itself. Those above it go nowhere.
	ends := make([dynamic]int, context.temp_allocator)
	for i := len(root.dir); i < len(dir); {
		for i < len(dir) && dir[i] == filepath.SEPARATOR do i += 1
		if i >= len(dir) do break
		e := strings.index_byte(dir[i:], filepath.SEPARATOR)
		e = len(dir) if e < 0 else i + e
		if dir[i:e] != "." do append(&ends, e)
		i = e
	}
	k := len(out) - 1
	for j := len(ends) - 1; j >= 0 && k >= 0; j -= 1 {
		out[k].dir, out[k].go = dir[:ends[j]], true
		k -= 1
	}
	if k >= 0 do out[k].dir, out[k].go = root.dir, true
	return out[:]
}

path_text :: proc(size: f32, color: ui.Color, font := ui.Font.Medium) -> ^clay.TextElementConfig {
	return clay.TextConfig({textColor = color, fontId = u16(font), fontSize = u16(size), wrapMode = .None})
}

path_icon :: proc(i: ui.Icon, size: f32, color: ui.Color) {
	buf, n := utf8.encode_rune(rune(i))
	clay.TextDynamic(strings.clone(string(buf[:n]), context.temp_allocator), path_text(size, color, .Icons))
}

// Text width in points.
path_width :: proc(v: ^Viewer, s: string, size: f32, font: ui.Font) -> f32 {
	scale := v.pix_w / v.pts_w
	return ui.width(&v.text, s, math.round(size * scale), font) / scale
}

// A row of path segments `height` tall, at `size` points, in at most
// `avail` points: leading segments that don't fit give way to "…", and the
// last is cut short if it alone doesn't. Segments that go somewhere record a
// hit under ids `key`, 0.. . The last one goes somewhere only with
// `live_last`: in the folder view, the bar ends at the folder it shows.
layout_path :: proc(v: ^Viewer, key: string, crumbs: []Crumb, size, avail, height: f32, live_last: bool) {
	if len(crumbs) == 0 do return
	p := &v.grid.paths
	n := len(crumbs)
	label_of :: proc(v: ^Viewer, c: Crumb, last: bool) -> string {
		if c.label != HOME_CRUMB do return c.label
		return v.grid.home_name if last else ""
	}
	font_of :: proc(last: bool) -> ui.Font {return .Semibold if last else .Medium}
	seg_w :: proc(v: ^Viewer, c: Crumb, last: bool, size: f32) -> f32 {
		w := path_width(v, label_of(v, c, last), size, font_of(last)) + 2 * PATH_PAD
		if c.label == HOME_CRUMB {
			scale := v.pix_w / v.pts_w
			w += ui.icon_width(&v.text, .Home, math.round(size * scale)) / scale
			if last do w += 5
		}
		return w
	}
	sep_w := path_width(v, PATH_SEPARATOR, size, .Medium) + 4 // with the row's gaps
	ellipsis_w := path_width(v, "…", size, .Medium) + 2 * PATH_PAD + sep_w

	total := seg_w(v, crumbs[n - 1], true, size)
	skip := n - 1
	for skip > 0 {
		w := seg_w(v, crumbs[skip - 1], false, size) + sep_w
		if total + w + (ellipsis_w if skip > 1 else 0) > avail do break
		total += w
		skip -= 1
	}
	last_room := avail - (total - seg_w(v, crumbs[n - 1], true, size)) - (ellipsis_w if skip > 0 else 0)

	if clay.UI()({layout = {sizing = {height = clay.SizingFixed(height)}, childGap = 2, childAlignment = {y = .Center}}}) {
		faint := ui.FAINT
		if skip > 0 {
			// Padded like a segment, so it lines up where the first one would.
			if clay.UI()({layout = {padding = {left = PATH_PAD, right = PATH_PAD}}}) {
				clay.Text("…", path_text(size, faint))
			}
			clay.Text(PATH_SEPARATOR, path_text(size, faint))
		}
		for i in skip ..< n {
			c := crumbs[i]
			last := i == n - 1
			live := c.go && (!last || live_last)
			id := clay.ID(key, u32(i))
			hovered := live && p.hover == id.id
			color := ui.FG if last || hovered else ui.DIM
			label := label_of(v, c, last)
			if last && seg_w(v, c, true, size) > last_room {
				scale := v.pix_w / v.pts_w
				label = ui.fit_right(&v.text, label, math.round(size * scale), max(0, last_room - 2 * PATH_PAD) * scale, font_of(true))
			}
			if clay.UI()({
				id = id,
				layout = {sizing = {height = clay.SizingFixed(height)}, padding = {left = PATH_PAD, right = PATH_PAD}, childGap = 5, childAlignment = {y = .Center}},
				backgroundColor = PATH_HOVER if hovered else {},
				cornerRadius = clay.CornerRadiusAll(6),
			}) {
				if c.label == HOME_CRUMB do path_icon(.Home, size, color)
				if label != "" do clay.TextDynamic(label, path_text(size, color, font_of(last)))
			}
			if live do append(&p.hits, Path_Hit{id = id, dir = c.dir})
			if !last do clay.Text(PATH_SEPARATOR, path_text(size, faint))
		}
	}
}

// Lays out the paths over the grid and queues their drawing: the section
// headers on screen, and the bar over them.
layout_paths :: proc(v: ^Viewer) {
	g := &v.grid
	p := &g.paths
	clear(&p.hits)
	scale := v.pix_w / v.pts_w
	ui.layer_begin(&p.layer, v.pts_w, v.pts_h, scale, p.pointer, false)
	if clay.UI()({layout = {sizing = {clay.SizingGrow({}), clay.SizingGrow({})}}}) {
		if view := grid_view(v); has_headers(view) && v.list != nil {
			f := &g.feed
			for bi := feed.block_at(f, g.scroll); bi < len(f.blocks) && f.blocks[bi].y <= g.scroll + v.pts_h; bi += 1 {
				b := f.blocks[bi]
				if b.kind != .Header do continue
				if view == .Months do layout_month_header(v, b.index, b.y - g.scroll)
				else do layout_header(v, b.index, b.y - g.scroll)
			}
		}
		if v.list != nil do layout_bar(v)
	}
	ui.layer_end(&p.layer)
	// The layout moved under a still pointer: hover follows it.
	path_hover(v)
}

// What the pointer is over in the last layout.
@(private = "file")
path_hit :: proc(v: ^Viewer, down: bool) -> (Path_Hit, bool) {
	p := &v.grid.paths
	if v.mode != .Grid || len(p.hits) == 0 do return {}, false
	ui.layer_pointer(&p.layer, p.pointer, down)
	for h in p.hits do if clay.PointerOver(h.id) do return h, true
	return {}, false
}

@(private = "file")
path_hover :: proc(v: ^Viewer) {
	p := &v.grid.paths
	h, ok := path_hit(v, false)
	id := h.id.id if ok else 0
	if id != p.hover {
		p.hover = id
		v.dirty = true
	}
}

path_motion :: proc(v: ^Viewer, x, y: f32) {
	v.grid.paths.pointer = {x, y}
	path_hover(v)
}

path_leave :: proc(v: ^Viewer) {
	if v.grid.paths.hover != 0 do v.dirty = true
	v.grid.paths.hover = 0
}

// A click at x, y in points. Returns whether a path segment or a button of
// the bar took it.
path_click :: proc(v: ^Viewer, x, y: f32) -> bool {
	v.grid.paths.pointer = {x, y}
	h, ok := path_hit(v, true)
	if !ok do return false
	switch h.kind {
	case .Folder:
		browse_show(v, h.dir)
	case .Up:
		browse_up(v)
	case .Sort, .View:
		// path_hit left the layer's Clay context current.
		b := clay.GetElementData(h.id).boundingBox
		menu_drop(v, h.kind, b.x + b.width)
	}
	return true
}
