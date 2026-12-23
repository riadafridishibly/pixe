package main

import "core:fmt"
import "core:math"
import "feed"
import "gfx"
import "library"
import "ui"

// The date scrubber: with a date sort on, a gutter at the right edge of the
// grid with the years, a dot for each month, and a thumb where the view is.
// Clicking or dragging in it scrolls there, with the month shown next to the
// pointer. It runs from the first scroll position to the last, so what it
// names is the month at the top of the view, as in the bar.
//
// Sizes are points.

SCRUB_WIDTH :: 40
SCRUB_INSET :: 14 // above and below the track
SCRUB_TEXT :: 11
SCRUB_LABEL_STEP :: 18 // years closer than this to the one above are left out
SCRUB_DOT :: 3
SCRUB_DOT_STEP :: 6 // the same for the dots
SCRUB_DOT_CLEAR :: 10 // and for dots this close to a year
SCRUB_THUMB_W :: 3
SCRUB_THUMB_H :: 24
SCRUB_TIP_TEXT :: 13
SCRUB_TIP_H :: 28
SCRUB_TIP_BG :: ui.Color{0.08, 0.08, 0.08, 0.92}
SCRUB_WAIT_MS :: 50 // how long the pointer rests before a fast drag loads thumbnails

// Whether the grid is one list in date order, with or without month headers.
// Goes by what the list is sorted by now, like by_month.
has_scrubber :: proc(v: ^Viewer) -> bool {
	return v.list != nil && !browsing(v) && !v.grid.folders && v.list.sort.key != .Name
}

// The width the photos and section headers have.
grid_width :: proc(v: ^Viewer) -> f32 {
	return v.pts_w - (SCRUB_WIDTH if has_scrubber(v) else 0)
}

@(private = "file")
track :: proc(v: ^Viewer) -> (top, bottom: f32) {
	top = BAR_HEIGHT + SCRUB_INSET
	return top, max(top + 1, v.pts_h - SCRUB_INSET)
}

@(private = "file")
scroll_at :: proc(v: ^Viewer, y: f32) -> f32 {
	top, bottom := track(v)
	return clamp((y - top) / (bottom - top), 0, 1) * max_scroll(v)
}

@(private = "file")
y_at :: proc(v: ^Viewer, scroll: f32) -> f32 {
	top, bottom := track(v)
	return top + clamp(scroll / max_scroll(v), 0, 1) * (bottom - top)
}

// Where the pointer is on the track, or -1 when it isn't in the gutter. A
// drag holds on to it anywhere.
scrub_pointer :: proc(v: ^Viewer) -> f32 {
	g := &v.grid
	p := g.paths.pointer
	over := g.pointer_in && p.x >= grid_width(v) && p.y >= BAR_HEIGHT
	if v.mode != .Grid || !has_scrubber(v) || max_scroll(v) <= 0 || !(over || g.scrubbing) do return -1
	top, bottom := track(v)
	return clamp(p.y, top, bottom)
}

// A press at x, y starts a drag if it is in the gutter. Returns whether it is.
scrub_press :: proc(v: ^Viewer, x, y: f32) -> bool {
	g := &v.grid
	if !has_scrubber(v) || y < BAR_HEIGHT || x < grid_width(v) do return false
	if g.dirty do grid_relayout(v)
	if max_scroll(v) <= 0 do return true
	g.scrubbing = true
	scrub_to(v, y)
	g.scrub_seen = g.scroll // load what a click jumps to at once
	return true
}

scrub_to :: proc(v: ^Viewer, y: f32) {
	g := &v.grid
	g.animating, g.coasting, g.tracking = false, false, false
	g.vel = 0
	g.scroll = scroll_at(v, y)
	g.target = g.scroll
	g.refresh = true
	v.dirty = true
}

scrub_release :: proc(v: ^Viewer) {
	if v.grid.scrubbing do v.dirty = true
	v.grid.scrubbing = false
}

// Whether a drag has moved more than a view height since the last call: too
// fast for thumbnails to be worth loading.
scrub_fast :: proc(v: ^Viewer) -> bool {
	g := &v.grid
	moved := abs(g.scroll - g.scrub_seen)
	g.scrub_seen = g.scroll
	return g.scrubbing && moved > v.pts_h
}

// The month at the top of the view, under the bar, when scrolled to `scroll`.
@(private = "file")
month_at :: proc(v: ^Viewer, scroll: f32) -> (m: library.Month, ok: bool) {
	g := &v.grid
	f := &g.feed
	if len(f.blocks) == 0 do return
	b := f.blocks[min(feed.block_at(f, scroll + BAR_HEIGHT), len(f.blocks) - 1)]
	first := f.sections[b.index].first if b.kind == .Header else f.rows[b.index].first
	#reverse for month in g.month_list do if month.first <= first do return month, true
	return
}

// Draws the scrubber. The marks come from the months, not the photos, so
// there are at most a few hundred to place.
draw_scrubber :: proc(v: ^Viewer) {
	g := &v.grid
	f := &g.feed
	if !has_scrubber(v) || max_scroll(v) <= 0 do return
	t := &v.text
	scale := v.pix_w / v.pts_w
	cx := (v.pts_w - SCRUB_WIDTH / 2 - SCRUB_THUMB_W) * scale // clear of the thumb

	// Text centered vertically on y, in pixels.
	centered :: proc(t: ^ui.Text, x, y: f32, s: string, size: f32, c: ui.Color, align: ui.Align) {
		top := math.round(y + ui.cap_height(t, size, .Semibold) / 2 - ui.ascender(t, size, .Semibold))
		ui.text(t, math.round(x), top, s, size, c, align, .Semibold)
	}
	box :: proc(t: ^ui.Text, x0, y0, w, h: f32, c: ui.Color, radius: f32) {
		x, y := math.round(x0), math.round(y0)
		ui.round_rect(t, x, y, x + math.round(w), y + math.round(h), c, gfx.Round{radii = radius})
	}

	ys := make([]f32, len(g.month_list), context.temp_allocator)
	header := f32(HEADER_HEIGHT + GRID_GAP if by_month(v) else 0)
	for m, i in g.month_list do ys[i] = y_at(v, f.rows[f.row_of[m.first]].y - header - BAR_HEIGHT)

	years := make([dynamic]f32, context.temp_allocator)
	for m, i in g.month_list {
		if i > 0 && m.year == g.month_list[i - 1].year do continue
		if n := len(years); n > 0 && ys[i] - years[n - 1] < SCRUB_LABEL_STEP do continue
		append(&years, ys[i])
		centered(t, cx, ys[i] * scale, fmt.tprint(m.year), SCRUB_TEXT * scale, ui.DIM, .Center)
	}
	next, last := 0, min(f32)
	for y in ys {
		for next < len(years) && years[next] < y - SCRUB_DOT_CLEAR do next += 1
		if next < len(years) && years[next] <= y + SCRUB_DOT_CLEAR do continue
		if y - last < SCRUB_DOT_STEP do continue
		last = y
		d := f32(SCRUB_DOT) * scale
		box(t, cx - d / 2, y * scale - d / 2, d, d, ui.FAINT, d / 2)
	}

	thumb_w := f32(SCRUB_THUMB_W) * scale
	box(t, v.pix_w - 2 * thumb_w, (y_at(v, g.scroll) - SCRUB_THUMB_H / 2) * scale, thumb_w, SCRUB_THUMB_H * scale,
		ui.FG if g.scrub_y >= 0 else ui.DIM, thumb_w / 2)

	if g.scrub_y < 0 do return
	m, ok := month_at(v, scroll_at(v, g.scrub_y))
	if !ok do return
	name, size := month_name(m), SCRUB_TIP_TEXT * scale
	pad := 12 * scale
	w := ui.width(t, name, size, .Semibold) + 2 * pad
	x1 := (v.pts_w - SCRUB_WIDTH - 4) * scale
	box(t, x1 - w, (g.scrub_y - SCRUB_TIP_H / 2) * scale, w, SCRUB_TIP_H * scale, SCRUB_TIP_BG, SCRUB_TIP_H / 2 * scale)
	centered(t, x1 - w + pad, g.scrub_y * scale, name, size, ui.FG, .Left)
}
