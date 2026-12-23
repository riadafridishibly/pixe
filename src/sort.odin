package main

import "core:fmt"
import "core:time"
import "feed"
import "library"
import SDL "vendor:sdl3"

// Sorting the list: by name, date taken or date modified. The order always
// follows from v.sort_key and whether folders are kept together, so it can be
// made again at any time. A date is seconds since 1970 on the local clock:
// the camera's for a date taken (decode.exif_seconds), this machine's for the
// file's modification time, which stands in for a photo without one.

// Changes the sort key.
set_sort :: proc(v: ^Viewer, key: library.Sort_Key) {
	if key == v.sort_key do return
	v.sort_key = key
	resort(v)
}

// Puts the list in the order the settings ask for. The selected photo stays
// selected. Returns whether positions changed meaning; the caller lays the
// grid out again.
apply_sort :: proc(v: ^Viewer) -> bool {
	if v.list == nil || v.n == 0 do return false
	want := library.Sort{key = v.sort_key}
	if want.key != .Name && (v.grid.browse.on || v.grid.folders) do want.group = .Folder
	stale := want.key == .Taken && v.new_dates
	if want == v.list.sort && !stale do return false

	t0 := time.tick_now()
	dates: []i64
	switch want.key {
	case .Name:
	case .Taken:
		for &d, id in v.dates do if d == 0 do d = local_seconds(v.list.entries[id].mtime)
		dates = v.dates[:]
		v.new_dates = false
	case .Modified:
		dates = make([]i64, len(v.list.entries), context.temp_allocator)
		for &d, id in dates do d = v.list.entries[id].mtime
	}
	cur := id_at(v, v.cur)
	library.list_arrange(v.list, want, dates)
	v.cur = pos_of(v, cur)
	headers_reorder(&v.headers, v.list.order)
	reset_thumb_range(v)
	v.grid.has_desired = false
	if v.opts.stats {
		fmt.eprintfln("sort %.1f ms: %d images, %v, group %v", time.duration_milliseconds(time.tick_since(t0)), v.n, want.key, want.group)
	}
	return true
}

// Sorts again and shows the result. In the grid, the selected photo stays
// where it is on screen, or the first one shown if the selection isn't on
// screen. At the top with the first photo selected, the view stays at the top.
resort :: proc(v: ^Viewer) {
	g := &v.grid
	f := &g.feed
	v.resort = false
	if v.list == nil || v.n == 0 do return
	if v.mode == .Image {
		if !apply_sort(v) do return
		g.browse.fresh = true
		g.dirty = true
		refresh_neighbors(v)
		set_title(v)
		return
	}

	if g.dirty do grid_relayout(v)
	cur := cur_cell(v)
	first, end := feed.positions_in(f, g.scroll, g.scroll + v.pts_h)
	hold := cur if cur >= first && cur < end else first
	top := cur == 0 && g.scroll == 0
	scroll := g.scroll
	id, y := -1, f32(0)
	if end > first && cell_pos(v, hold) >= 0 do id, y = cell_id(v, hold), feed.cell(f, hold).y - scroll
	if !apply_sort(v) do return

	if p := cell_pos(v, 0); top && p >= 0 do v.cur = p
	g.browse.fresh = true
	grid_relayout(v)
	if !top {
		// Folder tiles don't move.
		g.scroll = feed.cell(f, cell_of_id(v, id)).y - y if id >= 0 else scroll
		g.target = g.scroll
		clamp_scroll(v)
		if hold == cur do scroll_to_selection(v, animate = false)
	}
	set_title(v)
}

// A file's modification time (nanoseconds since 1970) on this machine's
// clock, in seconds.
@(private = "file")
local_seconds :: proc(mtime: i64) -> i64 {
	dt: SDL.DateTime
	_ = SDL.TimeToDateTime(SDL.Time(mtime), &dt, true)
	return mtime / 1e9 + i64(dt.utc_offset)
}
