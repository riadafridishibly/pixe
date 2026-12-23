package main

import "core:fmt"
import "clay"
import "library"
import "ui"

// Month headers in the grid: with a date sort on, a section for each month,
// newest first. Like the folder headers (folder_header.odin), which they
// share the sizes with, except that they name the month. Once a section's own
// header has scrolled away, the bar over the grid names it (grid_bar.odin).

// Whether the grid is split into months. The setting stays on under another
// view or sort, and applies again when that is over. Goes by what the list is
// sorted by now: v.sort_key is ahead of it until apply_sort.
by_month :: proc(v: ^Viewer) -> bool {
	return v.grid.months && v.list != nil && !browsing(v) && !v.grid.folders && v.list.sort.key != .Name
}

toggle_months :: proc(v: ^Viewer) {
	if browsing(v) || v.sort_key == .Name do return
	set_sections(v, folders = false, months = !by_month(v))
}

// The months of the list, for the month headers and the date scrubber.
months_build :: proc(v: ^Viewer) {
	by_taken := v.list.sort.key == .Taken
	library.list_months(v.list, v.dates[:] if by_taken else nil, library.month_span if by_taken else modified_month, &v.grid.month_list)
}

month_name :: proc(m: library.Month) -> string {
	return fmt.tprintf("%v %d", m.month, m.year)
}

// Section si's header, its top y points from the top of the view.
layout_month_header :: proc(v: ^Viewer, si: int, y: f32) {
	m := v.grid.month_list[si]
	if clay.UI()(header_box(v, y, GRID_PADDING)) {
		month_text(v, m, HEADER_TEXT, HEADER_ROW)
		header_count(m.count)
	}
}

// The name of a month in a row `height` tall, at `size` points.
month_text :: proc(v: ^Viewer, m: library.Month, size, height: f32) {
	if clay.UI()({layout = {sizing = {height = clay.SizingFixed(height)}, childAlignment = {y = .Center}}}) {
		clay.TextDynamic(month_name(m), path_text(size, ui.FG, .Semibold))
	}
}
