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
// segment shows that folder in the folder view. Once a section's own header
// has scrolled away, the bar over the grid names it (grid_bar.odin).
//
// Sizes are points.

HEADER_HEIGHT :: 40
HEADER_TEXT :: 15
HEADER_ROW :: 28 // the path's height, at the bottom of the header
SECTION_GAP :: 28 // above each header but the first; the rule sits at the header's top
HEADER_COUNT :: 12
HOME_CRUMB :: "~" // the home folder, drawn as an icon

// A folder given on the command line, which section paths start from.
Root :: struct {
	dir:   string, // as the scanner stores it
	abs:   string, // the same as dir for a remote folder
	label: string, // its own name, after "host:" for a remote folder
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
		if has_root(v, dir) do continue // many files of one folder
		abs, err := os.get_absolute_path(dir, context.temp_allocator)
		if err != nil do abs = dir
		append(&g.roots, Root{strings.clone(dir), strings.clone(abs), strings.clone(filepath.base(abs))})
	}
}

// Adds the remote folders, whose paths the hosts have sent by the end of the scan.
roots_add_remotes :: proc(v: ^Viewer) {
	for r in v.opts.remotes {
		if r.root == "" || has_root(v, r.root) do continue
		label := strings.concatenate({r.host, ":", filepath.base(r.root[len(r.host) + 1:])})
		append(&v.grid.roots, Root{strings.clone(r.root), strings.clone(r.root), label})
	}
}

@(private = "file")
has_root :: proc(v: ^Viewer, dir: string) -> bool {
	for r in v.grid.roots do if r.dir == dir do return true
	return false
}

roots_destroy :: proc(v: ^Viewer) {
	for r in v.grid.roots {
		delete(r.dir)
		delete(r.abs)
		delete(r.label)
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

photo_count :: proc(n: int) -> string {
	return fmt.tprintf("%s photo%s", thousands(n), "" if n == 1 else "s")
}

section_dir :: proc(v: ^Viewer, s: feed.Section) -> string {
	return v.list.dirs[v.list.entries[id_at(v, s.first)].dir]
}

// The rule above section si's header, whose block starts at y0 in pixels.
header_rule :: proc(v: ^Viewer, si: int, y0: f32) {
	if si == 0 do return
	scale := v.pix_w / v.pts_w
	pad := math.round(GRID_PADDING * scale)
	ui.rect(&v.text, pad, y0, math.round(grid_width(v) * scale) - pad, y0 + max(1, math.round(scale / 2)), ui.RULE)
}

// Section si's header, its top y points from the top of the view.
layout_header :: proc(v: ^Viewer, si: int, y: f32) {
	s := v.grid.feed.sections[si]
	if v.list == nil || s.count == 0 do return
	avail := v.pts_w - 2 * GRID_PADDING - path_width(v, photo_count(s.count), HEADER_COUNT, .Regular) - 24
	// Segments line up with the thumbnails' left edge.
	if clay.UI()(header_box(v, y, GRID_PADDING - PATH_PAD)) {
		layout_path(v, fmt.tprintf("header%d", si), path_crumbs(v, section_dir(v, s)), HEADER_TEXT, avail, HEADER_ROW, live_last = true)
		header_count(s.count)
	}
}

// The box of a section header, its top y points from the top of the view.
header_box :: proc(v: ^Viewer, y: f32, left: u16) -> clay.ElementDeclaration {
	return {
		floating = {attachTo = .Root, offset = {0, y}, zIndex = 1},
		layout = {
			sizing = {clay.SizingFixed(grid_width(v)), clay.SizingFixed(HEADER_HEIGHT)},
			padding = {left = left, right = GRID_PADDING, bottom = 2},
			childAlignment = {y = .Bottom},
		},
	}
}

// The photo count at the right end of a section header.
header_count :: proc(n: int) {
	if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
	if clay.UI()({layout = {sizing = {height = clay.SizingFixed(HEADER_ROW)}, childAlignment = {y = .Center}}}) {
		clay.TextDynamic(photo_count(n), path_text(HEADER_COUNT, ui.DIM, .Regular))
	}
}
