package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "clay"
import "feed"
import "library"
import "ui"

// Folder section headers in the grid. Each section opens with its folder's
// path on one line, the folder's own name last and brighter, and the image
// count on the right. Paths start at the opened folder, or with --full-path
// at the file system root; the home folder shows as an icon. Clicking a
// segment shows that folder in the folder view. While a section's own
// header is scrolled away, a compact copy stays pinned to the top of the
// view until the next section's header pushes it out.
//
// Sizes are points.

HEADER_HEIGHT :: 40
HEADER_TEXT :: 15
HEADER_ROW :: 28 // the path's height, at the bottom of the header
SECTION_GAP :: 28 // above each header but the first; the rule sits at the header's top
PINNED_HEIGHT :: 34
PINNED_TEXT :: 13
PINNED_ROW :: 24
PINNED_FADE :: 16 // points of scrolling over which the pinned header fades in
PINNED_BG :: ui.Color{0.08, 0.08, 0.08, 0.92}
PINNED_HOVER :: ui.Color{0.13, 0.13, 0.13, 0.94} // off its path, where a click scrolls back
HEADER_COUNT :: 12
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

// The opened folder that dir is in, the innermost if they nest (the
// outermost with `outer`); -1 if none.
root_of :: proc(v: ^Viewer, dir: string, outer := false) -> int {
	g := &v.grid
	best := -1
	for r, i in g.roots {
		if !under(dir, r.dir) do continue
		if best < 0 || (len(r.dir) < len(g.roots[best].dir) if outer else len(r.dir) > len(g.roots[best].dir)) do best = i
	}
	return best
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

@(private = "file")
section_dir :: proc(v: ^Viewer, s: feed.Section) -> string {
	return v.list.dirs[v.list.entries[id_at(v, s.first)].dir]
}

// The rule above section si's header, whose block starts at y0 in pixels.
header_rule :: proc(v: ^Viewer, si: int, y0: f32) {
	if si == 0 do return
	scale := v.pix_w / v.pts_w
	pad := math.round(GRID_PADDING * scale)
	ui.rect(&v.text, pad, y0, v.pix_w - pad, y0 + max(1, math.round(scale / 2)), ui.RULE)
}

// A header's path and count, `row` tall, with `pad` points on each side.
@(private = "file")
header_contents :: proc(v: ^Viewer, key: string, si: int, size, row, pad: f32, alpha: f32 = 1) {
	s := v.grid.feed.sections[si]
	count := photo_count(s.count)
	count_w := path_width(v, count, HEADER_COUNT, .Regular)
	avail := v.pts_w - 2 * pad - count_w - 24
	layout_path(v, key, path_crumbs(v, section_dir(v, s)), size, avail, row, live_last = true, alpha = alpha)
	if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
	if clay.UI()({layout = {sizing = {height = clay.SizingFixed(row)}, childAlignment = {y = .Center}}}) {
		clay.TextDynamic(count, path_text(HEADER_COUNT, path_fade(ui.DIM, alpha), .Regular))
	}
}

// Section si's header, its top y points from the top of the view.
layout_header :: proc(v: ^Viewer, si: int, y: f32) {
	if v.list == nil || v.grid.feed.sections[si].count == 0 do return
	// Segments line up with the thumbnails' left edge.
	if clay.UI()({
		floating = {attachTo = .Root, offset = {0, y}, zIndex = 1},
		layout = {
			sizing = {clay.SizingFixed(v.pts_w), clay.SizingFixed(HEADER_HEIGHT)},
			padding = {left = GRID_PADDING - PATH_PAD, right = GRID_PADDING, bottom = 2},
			childAlignment = {y = .Bottom},
		},
	}) {
		header_contents(v, fmt.tprintf("header%d", si), si, HEADER_TEXT, HEADER_ROW, GRID_PADDING)
	}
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
	pad: f32 = GRID_PADDING + 4
	if clay.UI()({
		floating = {attachTo = .Root, offset = {0, y}, zIndex = 2},
		layout = {
			sizing = {clay.SizingFixed(v.pts_w), clay.SizingFixed(PINNED_HEIGHT)},
			padding = {left = u16(pad - PATH_PAD), right = u16(pad)},
			childAlignment = {y = .Center},
		},
		backgroundColor = path_fade(PINNED_HOVER if v.grid.pin_hover else PINNED_BG, alpha),
		border = {color = path_fade(ui.RULE, alpha), width = {bottom = 1}},
	}) {
		header_contents(v, "pinned", si, PINNED_TEXT, PINNED_ROW, pad, alpha)
	}
}

// Whether y, in view points, is on the pinned header.
on_pinned :: proc(v: ^Viewer, y: f32) -> bool {
	_, top, _, ok := pinned_header(v)
	return ok && y >= top && y < top + PINNED_HEIGHT
}

// Clicking the pinned header outside its path scrolls back to the top of
// its section.
click_pinned :: proc(v: ^Viewer, y: f32) -> bool {
	if !on_pinned(v, y) do return false
	si, _, _, _ := pinned_header(v)
	g := &v.grid
	f := &g.feed
	g.target = clamp(f.rows[f.row_of[f.sections[si].first]].y - HEADER_HEIGHT - (SECTION_GAP / 2 if si > 0 else GRID_PADDING), 0, max_scroll(v))
	g.animating, g.coasting = true, false
	v.dirty = true
	return true
}
