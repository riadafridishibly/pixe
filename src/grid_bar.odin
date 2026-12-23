package main

import "core:fmt"
import "core:strings"
import "clay"
import "feed"
import "ui"

// The bar over the top of the grid. On the left, where the view is: the
// opened folder, the folder shown in the folder view, or with folder or month
// headers on, the folder or month whose photos are at the top of the view, once
// its own header has scrolled under the bar. On the right, how many photos
// that holds, how the photos are sorted and which view is on; the last two
// open a menu to change them (context_menu.odin).
//
// Sizes are points.

BAR_HEIGHT :: 44
BAR_TEXT :: 14
BAR_SMALL_TEXT :: 12 // the counts and the sort
BAR_BUTTON :: 28 // height of the buttons and the path segments
BAR_PATH_MIN :: 160 // the counts give way to a path with less room than this
BAR_BG :: clay.Color{0.08, 0.08, 0.08, 0.92}
BAR_HOVER :: clay.Color{0.13, 0.13, 0.13, 0.94} // where a click scrolls to the top of the section

Grid_View :: enum u8 {
	Plain, // all photos as one list
	Months, // a section per month, only with a date sort
	Headers, // a section per folder
	Folders, // the folder view
}

grid_view :: proc(v: ^Viewer) -> Grid_View {
	if browsing(v) do return .Folders
	if v.grid.folders do return .Headers
	return .Months if by_month(v) else .Plain
}

// Whether the view's sections have headers.
has_headers :: proc(view: Grid_View) -> bool {
	return view == .Headers || view == .Months
}

set_view :: proc(v: ^Viewer, want: Grid_View) {
	if browsing(v) != (want == .Folders) do toggle_browse(v)
	if want != .Folders do set_sections(v, folders = want == .Headers, months = want == .Months)
}

// Folder headers, month headers or neither.
set_sections :: proc(v: ^Viewer, folders, months: bool) {
	g := &v.grid
	if g.folders == folders && g.months == months do return
	g.folders, g.months = folders, months
	if apply_sort(v) do g.browse.fresh = true
	grid_relayout(v)
	scroll_to_selection(v, animate = false)
}

// The section the bar names, or -1: the last one whose header is under the
// bar or above it.
bar_section :: proc(v: ^Viewer) -> int {
	g := &v.grid
	f := &g.feed
	if !has_headers(grid_view(v)) || len(f.blocks) == 0 || v.list == nil do return -1
	y := g.scroll + BAR_HEIGHT
	b := f.blocks[min(feed.block_at(f, y), len(f.blocks) - 1)]
	si := b.index if b.kind == .Header else f.rows[b.index].section
	return si if section_top(f, si) + HEADER_HEIGHT <= y else si - 1
}

// The top of a section's header in the content.
@(private = "file")
section_top :: proc(f: ^feed.Feed, si: int) -> f32 {
	return f.rows[f.row_of[f.sections[si].first]].y - GRID_GAP - HEADER_HEIGHT
}

// A click on the bar outside its path and buttons scrolls back to the top of
// the section it names. Returns whether y, in view points, is on the bar.
bar_click :: proc(v: ^Viewer, y: f32) -> bool {
	if y >= BAR_HEIGHT do return false
	si := bar_section(v)
	if si < 0 do return true
	g := &v.grid
	g.target = clamp(section_top(&g.feed, si) - BAR_HEIGHT - (SECTION_GAP / 2 if si > 0 else GRID_PADDING), 0, max_scroll(v))
	g.animating, g.coasting = true, false
	v.dirty = true
	return true
}

// Follows the header pass, for the note that the order by date taken isn't
// final yet.
bar_step :: proc(v: ^Viewer) {
	reading := headers_percent(&v.headers) if v.sort_key == .Taken else -1
	if reading == v.grid.reading do return
	v.grid.reading = reading
	v.dirty = true
}

@(private = "file")
sort_label :: proc(v: ^Viewer) -> string {
	switch v.sort_key {
	case .Name:
		return "Name ↑"
	case .Taken:
		if v.grid.reading >= 0 do return fmt.tprintf("Date taken ↓  ·  reading %d%%", v.grid.reading)
		return "Date taken ↓"
	case .Modified:
		return "Date modified ↓"
	}
	return ""
}

@(private = "file")
view_icon :: proc(v: ^Viewer) -> ui.Icon {
	switch grid_view(v) {
	case .Plain:
		return .Layout_Grid
	case .Months:
		return .Calendar
	case .Headers:
		return .Layout_List
	case .Folders:
		return .Folder
	}
	return .Layout_Grid
}

// Part of layout_paths.
layout_bar :: proc(v: ^Viewer) {
	g := &v.grid
	b := &g.browse

	crumbs: []Crumb
	month := -1 // shown instead of a path
	count: string
	has_up := false
	si := bar_section(v)
	switch {
	case browsing(v):
		crumbs = level_crumbs(v, b.level)
		_, has_up = browse_parent(v)
		parts := make([dynamic]string, context.temp_allocator)
		if n := len(b.folders); n > 0 do append(&parts, fmt.tprintf("%s folder%s", thousands(n), "" if n == 1 else "s"))
		if b.count > 0 do append(&parts, photo_count(b.count))
		count = strings.join(parts[:], "  ·  ", context.temp_allocator)
	case si >= 0 && grid_view(v) == .Months:
		month = si
		count = photo_count(g.month_list[si].count)
	case si >= 0:
		s := g.feed.sections[si]
		crumbs = path_crumbs(v, section_dir(v, s))
		count = photo_count(s.count)
	case:
		crumbs = level_crumbs(v, browse_top(v))
		count = photo_count(v.n)
	}

	GAP :: 4
	BUTTON_PAD :: 10
	sort := sort_label(v)
	avail := v.pts_w - 2 * GRID_PADDING - path_width(v, sort, BAR_SMALL_TEXT, .Medium) - 2 * BUTTON_PAD - BAR_BUTTON - 4 * GAP
	if has_up do avail -= BAR_BUTTON + GAP
	if w := path_width(v, count, BAR_SMALL_TEXT, .Regular) + 24; avail - w >= BAR_PATH_MIN do avail -= w
	else do count = ""

	// Without the up button, segments line up with the thumbnails' left edge.
	left := GRID_PADDING if has_up || month >= 0 else GRID_PADDING - PATH_PAD
	if clay.UI()({
		floating = {attachTo = .Root, zIndex = 3},
		layout = {
			sizing = {clay.SizingFixed(v.pts_w), clay.SizingFixed(BAR_HEIGHT)},
			padding = {left = u16(left), right = GRID_PADDING},
			childGap = GAP,
			childAlignment = {y = .Center},
		},
		backgroundColor = BAR_HOVER if g.bar_hover else BAR_BG,
		border = {color = CHROME_EDGE, width = {bottom = 1}},
	}) {
		if has_up {
			if clay.UI()(bar_button(v, "up", .Up, BAR_BUTTON / 2)) do path_icon(.Chevron_Left, 18, ui.FG)
		}
		if month >= 0 do month_text(v, g.month_list[month], BAR_TEXT, BAR_BUTTON)
		else do layout_path(v, "bar", crumbs, BAR_TEXT, avail, BAR_BUTTON, live_last = !browsing(v))
		if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
		if count != "" {
			if clay.UI()({layout = {padding = {right = BUTTON_PAD - GAP}}}) {
				clay.TextDynamic(count, path_text(BAR_SMALL_TEXT, ui.DIM, .Regular))
			}
		}
		sort_button := bar_button(v, "sort", .Sort, 6)
		sort_button.layout.sizing.width = clay.SizingFit({})
		sort_button.layout.padding = {left = BUTTON_PAD, right = BUTTON_PAD}
		if clay.UI()(sort_button) do clay.TextDynamic(sort, path_text(BAR_SMALL_TEXT, ui.FG))
		if clay.UI()(bar_button(v, "view", .View, 6)) do path_icon(view_icon(v), 16, ui.FG)
	}
}

// A square button that lights up under the pointer. Records its hit.
@(private = "file")
bar_button :: proc(v: ^Viewer, name: string, kind: Path_Hit_Kind, radius: f32) -> clay.ElementDeclaration {
	p := &v.grid.paths
	id := clay.ID(name)
	append(&p.hits, Path_Hit{id = id, kind = kind})
	return {
		id = id,
		layout = {sizing = {clay.SizingFixed(BAR_BUTTON), clay.SizingFixed(BAR_BUTTON)}, childAlignment = {.Center, .Center}},
		backgroundColor = PATH_HOVER if p.hover == id.id else {},
		cornerRadius = clay.CornerRadiusAll(radius),
	}
}
