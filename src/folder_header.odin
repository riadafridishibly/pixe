package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "feed"
import "library"
import "ui"

// Folder section headers in the grid. Each section opens with its folder's
// name as a title, the folders above it in small type over the title, and the
// image count on the right. Paths start at the opened folder, or with
// --full-path at the file system root; the home folder shows as an icon. While a section's
// own header is scrolled away, a compact copy stays pinned to the top of the
// view until the next section's header pushes it out.
//
// Sizes are points.

HEADER_HEIGHT :: 60
SECTION_GAP :: 28 // above each header but the first; the rule sits at the header's top
HEADER_TITLE :: 20
HEADER_CRUMB :: 12
HEADER_COUNT :: 12
HEADER_BASELINE :: 13 // from the title's baseline to the first row
HEADER_CRUMB_RISE :: 22 // from the title's baseline up to the crumbs' baseline
PINNED_HEIGHT :: 34
PINNED_TITLE :: 13
PINNED_CRUMB :: 12.5
PINNED_FADE :: 16 // points of scrolling over which the pinned header fades in
PINNED_BG :: ui.Color{0.08, 0.08, 0.08, 0.92}
CRUMB_SEPARATOR :: "  ›  "
HOME_CRUMB :: "~" // the home folder, drawn as an icon

// A folder given on the command line, which section paths start from.
Root :: struct {
	dir: string, // as the scanner stores it
	abs: string,
}

roots_init :: proc(v: ^Viewer) {
	g := &v.grid
	home := os.get_env("USERPROFILE" when ODIN_OS == .Windows else "HOME", context.temp_allocator)
	for len(home) > 1 && home[len(home) - 1] == filepath.SEPARATOR do home = home[:len(home) - 1]
	g.home = strings.clone(home)
	g.home_name = strings.clone(filepath.base(home)) if home != "" else ""
	for arg in v.opts.inputs {
		dir := arg
		if !os.is_directory(arg) do dir, _ = filepath.split(arg)
		dir = library.clean_dir(dir)
		abs, err := os.get_absolute_path(dir, context.temp_allocator)
		if err != nil do abs = dir
		append(&g.roots, Root{strings.clone(dir), strings.clone(abs)})
	}
}

roots_destroy :: proc(v: ^Viewer) {
	for r in v.grid.roots {
		delete(r.dir)
		delete(r.abs)
	}
	delete(v.grid.roots)
	delete(v.grid.home)
	delete(v.grid.home_name)
}

// The section's folder as path segments, the last one its own name. A path
// through the home folder starts with HOME_CRUMB in its place. Temp-allocated.
section_crumbs :: proc(v: ^Viewer, s: feed.Section) -> []string {
	g := &v.grid
	dir := v.list.dirs[v.list.entries[id_at(v, s.first)].dir]
	best := -1
	for r, i in g.roots {
		if !under(dir, r.dir) do continue
		if best < 0 || len(r.dir) > len(g.roots[best].dir) do best = i
	}
	out := make([dynamic]string, context.temp_allocator)
	split :: proc(out: ^[dynamic]string, path: string) {
		for part in strings.split(path, filepath.SEPARATOR_STRING, context.temp_allocator) {
			if part != "" && part != "." do append(out, part)
		}
	}
	if best < 0 {
		split(&out, dir)
	} else {
		root := g.roots[best]
		rest := dir[len(root.dir):]
		abs, _ := filepath.join({root.abs, rest}, context.temp_allocator)
		if g.home != "" && under(abs, g.home) && (v.opts.full_path || under(g.home, root.abs)) {
			append(&out, HOME_CRUMB)
			split(&out, abs[len(g.home):])
		} else if v.opts.full_path {
			split(&out, abs)
		} else {
			append(&out, filepath.base(root.abs))
			split(&out, rest)
		}
	}
	if len(out) == 0 do append(&out, dir)
	return out[:]
}

// Whether dir is root or inside it.
under :: proc(dir, root: string) -> bool {
	if !strings.has_prefix(dir, root) do return false
	return len(dir) == len(root) || root[len(root) - 1] == filepath.SEPARATOR || dir[len(root)] == filepath.SEPARATOR
}

@(private = "file")
photo_count :: proc(n: int) -> string {
	return fmt.tprintf("%d photo", n) if n == 1 else fmt.tprintf("%d photos", n)
}

// Lays out section si's header, whose block spans y0 ..< y1 in pixels.
layout_header :: proc(v: ^Viewer, si: int, y0, y1: f32) {
	s := v.grid.feed.sections[si]
	if v.list == nil || s.count == 0 do return
	t := &v.text
	scale := v.pix_w / v.pts_w
	pt :: proc(x, scale: f32) -> f32 {return math.round(x * scale)}
	pad := pt(GRID_PADDING, scale)
	if si > 0 do ui.rect(t, pad, y0, v.pix_w - pad, y0 + max(1, math.round(scale / 2)), ui.RULE)

	crumbs := section_crumbs(v, s)
	title_size, crumb_size, count_size := pt(HEADER_TITLE, scale), pt(HEADER_CRUMB, scale), pt(HEADER_COUNT, scale)
	baseline := y1 - pt(HEADER_BASELINE, scale)

	count := photo_count(s.count)
	ui.text(t, v.pix_w - pad, baseline - ui.ascender(t, count_size, .Regular), count, count_size, ui.DIM, .Right, .Regular)
	room := v.pix_w - 2 * pad - ui.width(t, count, count_size, .Regular) - pt(24, scale)

	layout_title(v, pad, baseline, crumbs[len(crumbs) - 1], title_size, room, ui.FG)
	if len(crumbs) > 1 {
		layout_crumbs(t, pad, baseline - pt(HEADER_CRUMB_RISE, scale), crumbs[:len(crumbs) - 1], crumb_size, room, ui.DIM, trailing = false)
	}
}

// Lays out a folder name in the title font on a baseline, cut to max_w;
// the home folder gets the icon before its name. Returns the advance.
@(private = "file")
layout_title :: proc(v: ^Viewer, x, baseline: f32, name: string, size, max_w: f32, color: ui.Color) -> f32 {
	t := &v.text
	cx := x
	label := name
	if name == HOME_CRUMB {
		cx += layout_segment(t, cx, baseline, HOME_CRUMB, size, .Semibold, color)
		cx += math.round(size * 0.3)
		label = v.grid.home_name
	}
	label = ui.fit_right(t, label, size, max_w - (cx - x), .Semibold)
	cx += ui.text(t, cx, baseline - ui.ascender(t, size, .Semibold), label, size, color, font = .Semibold)
	return cx - x
}

// One path segment, or the home icon, on a baseline. Returns the advance.
@(private = "file")
layout_segment :: proc(t: ^ui.Text, x, baseline: f32, s: string, size: f32, font: ui.Font, color: ui.Color) -> f32 {
	if s == HOME_CRUMB do return ui.icon(t, x, baseline - ui.cap_height(t, size, font) / 2, .Home, size, color)
	return ui.text(t, x, baseline - ui.ascender(t, size, font), s, size, color, font = font)
}

@(private = "file")
segment_width :: proc(t: ^ui.Text, s: string, size: f32) -> f32 {
	return ui.icon_width(t, .Home, size) if s == HOME_CRUMB else ui.width(t, s, size, .Medium)
}

// Lays out path segments on a baseline, joined by separators from x,
// dropping leading ones (shown as …) until they fit in max_w. With
// `trailing`, a separator follows the last one. Returns the x where the next
// text goes.
@(private = "file")
layout_crumbs :: proc(t: ^ui.Text, x, baseline: f32, crumbs: []string, size, max_w: f32, color: ui.Color, trailing: bool, alpha: f32 = 1) -> f32 {
	sep_w := ui.width(t, CRUMB_SEPARATOR, size, .Medium)
	total :: proc(t: ^ui.Text, crumbs: []string, size, sep_w: f32, trailing: bool) -> f32 {
		w: f32
		for c, i in crumbs {
			w += segment_width(t, c, size)
			if i < len(crumbs) - 1 || trailing do w += sep_w
		}
		return w
	}
	shown := crumbs
	ellipsis := false
	for len(shown) > 1 && total(t, shown, size, sep_w, trailing) + (ui.width(t, "…", size, .Medium) + sep_w if ellipsis else 0) > max_w {
		shown = shown[1:]
		ellipsis = true
	}
	faint := ui.FAINT
	faint.a *= alpha
	c := color
	c.a *= alpha
	cx := x
	if ellipsis {
		cx += layout_segment(t, cx, baseline, "…", size, .Medium, faint)
		cx += layout_segment(t, cx, baseline, CRUMB_SEPARATOR, size, .Medium, faint)
	}
	for s, i in shown {
		last := i == len(shown) - 1
		name := ui.fit_right(t, s, size, max_w - (cx - x) - (sep_w if trailing else 0), .Medium) if last && s != HOME_CRUMB else s
		cx += layout_segment(t, cx, baseline, name, size, .Medium, c)
		if !last || trailing do cx += layout_segment(t, cx, baseline, CRUMB_SEPARATOR, size, .Medium, faint)
	}
	return cx
}

// The section pinned to the top of the view, if any: its index, the bar's top
// (points, 0 or above the view while the next header pushes it out) and its
// opacity.
pinned_header :: proc(v: ^Viewer) -> (si: int, y, alpha: f32, ok: bool) {
	g := &v.grid
	f := &g.feed
	if !g.folders || browsing(v) || len(f.blocks) == 0 || v.list == nil do return
	b := f.blocks[feed.block_at(f, g.scroll)]
	si = b.index if b.kind == .Header else f.rows[b.index].section
	// In the gap above a header, block_at already gives that header; the
	// section above is still the one being read.
	if b.kind == .Header && b.y > g.scroll do si -= 1
	if si < 0 do return
	// The bottom of the section's own header, in view points.
	header_end := f.rows[f.row_of[f.sections[si].first]].y - g.scroll
	if header_end >= 0 do return
	alpha = clamp(-header_end / PINNED_FADE, 0, 1)
	if si + 1 < len(f.sections) {
		next := f.rows[f.row_of[f.sections[si + 1].first]].y - HEADER_HEIGHT - g.scroll
		y = min(0, next - PINNED_HEIGHT)
	}
	return si, y, alpha, y > -PINNED_HEIGHT
}

layout_pinned :: proc(v: ^Viewer) {
	si, y, alpha, ok := pinned_header(v)
	if !ok do return
	t := &v.text
	scale := v.pix_w / v.pts_w
	pt :: proc(x, scale: f32) -> f32 {return math.round(x * scale)}
	y0, y1 := pt(y, scale), pt(y + PINNED_HEIGHT, scale)
	bg := PINNED_BG
	bg.a *= alpha
	ui.rect(t, 0, y0, v.pix_w, y1, bg)
	rule := ui.RULE
	rule.a *= alpha
	ui.rect(t, 0, y1 - max(1, math.round(scale / 2)), v.pix_w, y1, rule)

	s := v.grid.feed.sections[si]
	crumbs := section_crumbs(v, s)
	pad := pt(GRID_PADDING, scale) + pt(4, scale)
	title_size, crumb_size, count_size := pt(PINNED_TITLE, scale), pt(PINNED_CRUMB, scale), pt(HEADER_COUNT, scale)
	baseline := math.round((y0 + y1) / 2 + title_size * 0.35) // centers the capitals

	count := photo_count(s.count)
	dim, fg := ui.DIM, ui.FG
	dim.a *= alpha
	fg.a *= alpha
	ui.text(t, v.pix_w - pad, baseline - ui.ascender(t, count_size, .Regular), count, count_size, dim, .Right, .Regular)
	room := v.pix_w - 2 * pad - ui.width(t, count, count_size, .Regular) - pt(24, scale)

	title := crumbs[len(crumbs) - 1]
	title_w := ui.width(t, v.grid.home_name if title == HOME_CRUMB else title, title_size, .Semibold)
	if title == HOME_CRUMB do title_w += ui.icon_width(t, .Home, title_size) + math.round(title_size * 0.3)
	x := pad
	if len(crumbs) > 1 {
		x = layout_crumbs(t, x, baseline, crumbs[:len(crumbs) - 1], crumb_size, room - min(title_w, room * 0.6), ui.DIM, trailing = true, alpha = alpha)
	}
	layout_title(v, x, baseline, title, title_size, room - (x - pad), fg)
}

// Clicking the pinned header scrolls back to the top of its section.
click_pinned :: proc(v: ^Viewer, y: f32) -> bool {
	si, top, _, ok := pinned_header(v)
	if !ok || y < top || y >= top + PINNED_HEIGHT do return false
	g := &v.grid
	f := &g.feed
	g.target = clamp(f.rows[f.row_of[f.sections[si].first]].y - HEADER_HEIGHT - (SECTION_GAP / 2 if si > 0 else GRID_PADDING), 0, max_scroll(v))
	g.animating, g.coasting = true, false
	v.dirty = true
	return true
}
