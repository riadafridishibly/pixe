package main

import "core:fmt"
import "core:log"
import "core:math"
import "core:slice"
import "core:time"
import "anim"
import "cache"
import "color"
import "decode"
import "feed"
import "gfx"
import "library"
import "platform"
import "remote"
import "ui"
import SDL "vendor:sdl3"

// Thumbnail mode: the feed laid out in points, scrolled vertically. The
// selection is v.cur, shared with image mode, so leaving an image selects it
// here. Thumbnails are decoded for the rows on screen and one screen above
// and below. Ones that scroll out of that range stay on the GPU until the
// total passes THUMB_BUDGET, then the least recently seen go first.
//
// Aspect ratios come from the background header pass (headers.odin), which
// reads the rows around the view first, or from any decode; until then
// cells are square. When they arrive the layout is rebuilt and the scroll
// offset moves so the selection, or the first visible image, stays where it
// was on screen.

ROW_HEIGHT_MIN :: 80
ROW_HEIGHT_MAX :: 480
ROW_ZOOM_STEP :: 1.15
GRID_GAP :: 4
GRID_PADDING :: 8
SELECTION_RING :: 3
// The tile under the pointer gets a light wash, and a light ring with a dark
// line inside it, which shows on bright photos where the wash doesn't.
HOVER_WASH :: ui.Color{1, 1, 1, 0.1}
HOVER_RING :: 2
HOVER_LIGHT :: ui.Color{1, 1, 1, 0.9}
HOVER_SHADE :: ui.Color{0, 0, 0, 0.45}
WHEEL_LINE :: 40 // points per line of a notched wheel
COAST_FRICTION :: 0.97 // velocity kept per 1/60 s after the fingers lift
COAST_MIN_SPEED :: 20 // points per second; slower releases don't coast
ROW_ZOOM_PER_POINT :: 0.005 // log row height per point of Cmd + trackpad scroll
THUMB_MARGIN :: 1.0 // view heights kept above and below the visible rows
THUMB_OVERSAMPLE :: 1.5 // decode size over the row height, for wide cells
THUMB_REDECODE :: 1.3 // decode again once cells are this much larger than the texture was made for
THUMB_BUDGET :: 512 << 20 // bytes of all thumbnail textures; wanted ones are never evicted, so it can go over
THUMB_BUDGET_IMAGE :: 128 << 20 // the same while an image is open
UPLOAD_BUDGET :: 12 // per frame: a thumbnail costs 1, a full image THUMB_COST_IMAGE
THUMB_COST_IMAGE :: 4
BADGE_TEXT :: 9 // points
BADGE_INSET :: 5
BADGE_BG :: ui.Color{0, 0, 0, 0.6}
TILE_GAP :: 12 // between the folder view's tiles and its photos
HEADER_BATCH :: 250 * time.Millisecond // header results away from the view wait this long, so they go in together

Mode :: enum u8 {
	Image,
	Grid,
}

Thumb :: struct {
	tex:         gfx.Texture, // nil handle when decoding failed
	orientation: int,
	transform:   ^color.Transform,
	aspect:      f32, // upright, of the file it was made from: a pair's other file can differ
	max_px:      int, // decode size it was asked for
	err:         decode.Error,
	seen:        u64, // Grid.tick when it was last in the wanted range
}

Grid :: struct {
	feed:        feed.Feed,
	dirty:       bool, // relayout before the next use
	folders:     bool, // a section per folder, with a header
	months:      bool, // a section per month, with a header; see by_month
	month_list:  [dynamic]library.Month, // while has_scrubber; by section, while by_month
	row_height:  f32, // target, points
	pinch_base:  f32,
	scroll:      f32, // content y at the top of the view, points
	target:      f32, // where a scroll animation is heading
	vel:         f32, // of the spring, or of the coast; points per second
	animating:   bool, // spring toward target
	coasting:    bool, // momentum after a trackpad flick
	tracking:    bool, // fingers on the trackpad
	tracker:     anim.Velocity_Tracker,
	desired_x:   f32, // kept across up/down moves, like a text editor's column
	has_desired: bool,
	aspects:     [dynamic]f32, // by entry id; 0 = not known yet
	headers:     [dynamic]Header_Result, // from the header pass, not applied yet
	headers_at:  time.Tick, // when they were last applied
	thumbs:      map[int]Thumb, // by entry id
	thumb_bytes: int, // GPU memory of all textures in thumbs
	tick:        u64, // bumped each time the wanted range moves
	requested:   map[int]int, // by entry id: max_px asked for
	lo, hi:      int, // positions wanted from the loader, never evicted
	refresh:     bool, // look for thumbnails to request
	logged:      map[int]bool, // entry ids whose thumbnail failure was logged
	roots:       [dynamic]Root, // where section paths start
	home:        string, // absolute; "" if unknown
	home_name:   string, // its own name, shown after its icon
	browse:      Browse, // the folder view
	paths:       Path_UI, // the bar over the grid and the paths in the section headers
	pointer_in:  bool, // the pointer is in the window; where it is is paths.pointer
	hover:       int, // the cell under the pointer, -1 for none
	bar_hover:   bool, // the pointer is on the bar, where a click scrolls to the top of the section
	scrubbing:   bool, // dragging in the date scrubber
	scrub_click: bool, // the last odd click of a fast run was in the scrubber
	scrub_y:     f32, // the pointer on the scrubber's track, -1 when it isn't there
	scrub_seen:  f32, // scroll at the last scrub_fast
	reading:     int, // percent of the dates read, for the bar; -1 when it doesn't show
}

grid_init :: proc(v: ^Viewer) {
	v.grid.row_height = clamp(v.opts.thumb_size, ROW_HEIGHT_MIN, ROW_HEIGHT_MAX)
	v.grid.folders = v.opts.folders
	v.grid.months = v.opts.months
	v.grid.dirty = true
	v.grid.lo, v.grid.hi = 0, -1
	v.grid.hover = -1
	v.grid.scrub_y = -1
	roots_init(v)
}

grid_destroy :: proc(v: ^Viewer) {
	g := &v.grid
	for _, &t in g.thumbs do gfx.texture_destroy(&v.r, &t.tex)
	delete(g.thumbs)
	delete(g.requested)
	delete(g.logged)
	delete(g.aspects)
	delete(g.headers)
	delete(g.month_list)
	feed.destroy(&g.feed)
	roots_destroy(v)
	browse_destroy(v)
}

// Forgets everything kept for the old list, for a rescan.
grid_forget :: proc(v: ^Viewer) {
	g := &v.grid
	for _, &t in g.thumbs do gfx.texture_destroy(&v.r, &t.tex)
	clear(&g.thumbs)
	g.thumb_bytes = 0
	clear(&g.requested)
	clear(&g.logged)
	clear(&g.aspects)
	clear(&g.headers)
	clear(&g.paths.hits)
	feed.destroy(&g.feed)
	g.feed = {}
	g.scroll, g.target, g.vel = 0, 0, 0
	g.animating, g.coasting, g.tracking, g.scrubbing = false, false, false, false
	g.has_desired = false
	g.lo, g.hi = 0, -1
	g.hover = -1
	b := &g.browse
	b.built, b.level, b.first, b.count, b.sel = false, "", 0, 0, -1
	clear(&b.folders)
	g.dirty = true
}

// Records an image's upright aspect ratio, from any decode.
set_aspect :: proc(v: ^Viewer, id: int, aspect: f32) {
	g := &v.grid
	if id >= len(g.aspects) do resize(&g.aspects, id + 1)
	if abs(g.aspects[id] - aspect) > 0.001 {
		g.aspects[id] = aspect
		if v.mode == .Grid do g.dirty = true
	}
}

// Takes the aspects the header pass has read. Each change rebuilds the whole
// layout, so results away from the view are held and applied together every
// HEADER_BATCH, while ones near the view go in at once. A decode's aspect is
// never overwritten.
//
// The dates wait in v.new_dates: the list and its months go by the dates of
// the last sort. Once the pass is over, the date sort is done again if there
// were new ones; with a photo open, on the way back to the grid, so its
// neighbours don't change.
apply_headers :: proc(v: ^Viewer) {
	g := &v.grid
	finished := headers_drain(&v.headers, &g.headers)
	now := finished || v.mode != .Grid || time.tick_since(g.headers_at) >= HEADER_BATCH
	if !now {
		// The wanted thumbnail range, widened by its own size.
		span := g.hi - g.lo + 1
		for r in g.headers {
			c := cell_of_id(v, r.id)
			if span > 0 && c >= 0 && c >= g.lo - span && c <= g.hi + span {
				now = true
				break
			}
		}
	}
	if now && len(g.headers) > 0 {
		for r in g.headers {
			if known_aspect(v, r.id) == 0 do set_aspect(v, r.id, r.aspect)
			if r.taken != 0 do append(&v.new_dates, New_Date{r.id, r.taken})
		}
		clear(&g.headers)
		g.headers_at = time.tick_now()
	}
	if finished && len(v.new_dates) > 0 && v.sort_key == .Taken do v.resort = true
}

known_aspect :: proc(v: ^Viewer, id: int) -> f32 {
	return v.grid.aspects[id] if id < len(v.grid.aspects) else 0
}

// ---- modes ----

// Whether image mode can go back to the grid: always for a folder or a list,
// and for a single file argument once its folder turns out to hold others.
can_show_grid :: proc(v: ^Viewer) -> bool {
	return !v.scanning && (v.n > 1 || v.n == 1 && v.scan.start_id < 0)
}

enter_grid :: proc(v: ^Viewer) {
	v.mode = .Grid
	chrome_reset(v)
	stop_strip(v)
	view_reset(v)
	v.gesture = .None
	g := &v.grid
	g.dirty = true
	g.has_desired = false
	// Dates read while the photo was open. Not resort(), which may select
	// another photo at the top of the grid.
	if v.resort {
		v.resort = false
		if apply_sort(v) do g.browse.fresh = true
	}
	browse_follow(v)
	grid_relayout(v)
	scroll_to_selection(v, animate = false)
	set_title(v)
	v.dirty = true
}

enter_image :: proc(v: ^Viewer, pos: int) {
	g := &v.grid
	v.mode = .Image
	v.cur = pos
	g.animating, g.coasting, g.tracking, g.scrubbing = false, false, false, false
	// Queued thumbnails would hold up the image's own decode.
	g.lo, g.hi = 0, -1
	set_thumb_range(v, g.lo, g.hi)
	evict_thumbs(v) // makes room for full-size images
	view_reset(v)
	refresh_neighbors(v)
	set_title(v)
	v.dirty = true
}

// ---- layout and scrolling ----

grid_params :: proc(v: ^Viewer) -> feed.Params {
	return {
		width = grid_width(v),
		row_height = v.grid.row_height,
		max_row_height = v.pts_h * 0.7,
		gap = GRID_GAP,
		padding = GRID_PADDING,
		header_height = HEADER_HEIGHT if has_headers(grid_view(v)) else 0,
		section_gap = SECTION_GAP if !browsing(v) else TILE_GAP,
		top = BAR_HEIGHT,
	}
}

grid_relayout :: proc(v: ^Viewer) {
	g := &v.grid
	f := &g.feed
	browse_follow(v) // the first layout after the scan, or back from image mode
	g.dirty = false
	n := cell_count(v)
	// Cells mean something else after the folder view changes folder or is
	// turned on or off, or the list is sorted again; the new layout starts at
	// the top.
	fresh := g.browse.fresh
	g.browse.fresh = false
	// Otherwise cells don't move between layouts except when the scan
	// finishes, and then the old layout has a different length.
	anchor := -1
	anchor_y: f32
	if !fresh && len(f.rows) > 0 && len(f.cell_x) == n {
		first, end := feed.positions_in(f, g.scroll, g.scroll + v.pts_h)
		cur := cur_cell(v)
		anchor = cur if cur >= first && cur < end else first
		if end > first do anchor_y = feed.cell(f, anchor).y - g.scroll
		else do anchor = -1
	}

	if has_scrubber(v) do months_build(v)
	else do g.scrubbing = false
	clear(&f.sections)
	if browsing(v) {
		// The folder tiles, then the folder's own photos on rows of their own.
		b := &g.browse
		if len(b.folders) > 0 do append(&f.sections, feed.Section{first = 0, count = len(b.folders), footer = TILE_CAPTION})
		if b.count > 0 do append(&f.sections, feed.Section{first = len(b.folders), count = b.count})
	} else if by_month(v) {
		for m in g.month_list do append(&f.sections, feed.Section{first = m.first, count = m.count})
	} else if g.folders && v.list != nil {
		start := 0
		for p in 1 ..< v.n {
			if v.list.entries[id_at(v, p)].dir != v.list.entries[id_at(v, p - 1)].dir {
				append(&f.sections, feed.Section{first = start, count = p - start})
				start = p
			}
		}
		if v.n > 0 do append(&f.sections, feed.Section{first = start, count = v.n - start})
	} else {
		append(&f.sections, feed.Section{first = 0, count = v.n})
	}
	t0 := time.tick_now()
	aspects := make([]f32, n, context.temp_allocator)
	for &a, c in aspects {
		p := cell_pos(v, c)
		a = known_aspect(v, id_at(v, p)) if p >= 0 else 1
	}
	feed.layout(f, grid_params(v), aspects)
	if ms := time.duration_milliseconds(time.tick_since(t0)); v.opts.stats && ms > 2 {
		fmt.eprintfln("layout %5.1f ms  %d images, %d sections, %d rows", ms, v.n, len(f.sections), len(f.rows))
	}

	if fresh {
		g.scroll, g.target, g.vel = 0, 0, 0
		g.animating, g.coasting = false, false
	} else if anchor >= 0 {
		d := feed.cell(f, anchor).y - anchor_y - g.scroll
		g.scroll += d
		g.target += d
	}
	clamp_scroll(v)
	g.refresh = true
	v.dirty = true
}

// Whether the grid is scrolling, or held by fingers on the trackpad or by the
// date scrubber.
grid_moving :: proc(v: ^Viewer) -> bool {
	return v.grid.animating || v.grid.coasting || v.grid.tracking || v.grid.scrubbing
}

max_scroll :: proc(v: ^Viewer) -> f32 {
	return max(0, v.grid.feed.height - v.pts_h)
}

clamp_scroll :: proc(v: ^Viewer) {
	g := &v.grid
	g.scroll = clamp(g.scroll, 0, max_scroll(v))
	g.target = clamp(g.target, 0, max_scroll(v))
}

scroll_to_selection :: proc(v: ^Viewer, animate := true) {
	g := &v.grid
	f := &g.feed
	cur := cur_cell(v)
	if cur >= len(f.cell_x) || len(f.rows) == 0 do return
	r := feed.cell(f, cur)
	top, bottom := r.y - GRID_GAP, r.y + r.h + GRID_GAP
	// Show the section's header along with its first row, and the padding
	// above the first row of all. All rows stay clear of the bar.
	top -= BAR_HEIGHT
	if has_headers(grid_view(v)) && feed.in_first_row(f, cur) do top -= HEADER_HEIGHT
	if f.row_of[cur] == 0 do top = 0
	g.coasting = false
	from := g.target if g.animating else g.scroll
	to := from
	if top < from do to = top
	else if bottom > from + v.pts_h do to = bottom - v.pts_h
	to = clamp(to, 0, max_scroll(v))
	if to == from do return
	if animate {
		g.target = to
		g.animating = true
	} else {
		g.scroll, g.target = to, to
		g.animating = false
	}
	v.dirty = true
}

grid_step :: proc(v: ^Viewer, dt: f32) {
	g := &v.grid
	if g.dirty do grid_relayout(v)
	bar_step(v)
	if g.animating {
		x := g.scroll - g.target
		anim.spring_step(&x, &g.vel, dt)
		if abs(x) < 0.25 && abs(g.vel) < 5 {
			g.scroll = g.target
			g.vel = 0
			g.animating = false
		} else {
			g.scroll = g.target + x
		}
		g.refresh = true
		v.dirty = true
	} else if g.coasting {
		g.scroll += g.vel * dt
		g.vel = anim.friction(g.vel, dt, COAST_FRICTION)
		if g.scroll <= 0 || g.scroll >= max_scroll(v) || abs(g.vel) < COAST_MIN_SPEED {
			g.coasting = false
			g.vel = 0
		}
		g.scroll = clamp(g.scroll, 0, max_scroll(v))
		g.target = g.scroll
		g.refresh = true
		v.dirty = true
	}
	refresh_thumbs(v)
}

grid_scroll :: proc(v: ^Viewer, se: platform.Scroll_Event) {
	g := &v.grid
	if se.mods & {.Cmd, .Ctrl} != {} {
		if se.momentum != .None do return
		set_row_height(v, g.row_height * math.exp(zoom_dy(se) * (ROW_ZOOM_PER_POINT if se.precise else 0.1)))
		return
	}
	// Like the swipe strip, the grid runs its own momentum from the finger
	// velocity at lift-off rather than following the OS momentum events,
	// so it behaves the same wherever scroll phases are available.
	if se.momentum != .None do return
	switch se.phase {
	case .Began:
		g.tracking = true
		g.coasting, g.animating = false, false
		g.vel = 0
		anim.tracker_reset(&g.tracker)
	case .Ended:
		if g.tracking {
			g.tracking = false
			g.vel = anim.tracker_velocity(&g.tracker, se.time)
			g.coasting = abs(g.vel) >= COAST_MIN_SPEED
			v.dirty = true
		}
		return
	case .Cancelled:
		g.tracking = false
		return
	case .Changed, .None:
	}
	dy := se.dy if se.precise else se.dy * WHEEL_LINE
	if dy == 0 do return
	if g.tracking do anim.tracker_add(&g.tracker, se.time, -dy)
	g.animating, g.coasting = false, false
	g.vel = 0
	g.scroll = clamp(g.scroll - dy, 0, max_scroll(v))
	g.target = g.scroll
	g.refresh = true
	v.dirty = true
}

set_row_height :: proc(v: ^Viewer, want: f32) {
	g := &v.grid
	h := clamp(want, ROW_HEIGHT_MIN, ROW_HEIGHT_MAX)
	if h == g.row_height do return
	g.row_height = h
	grid_relayout(v)
	scroll_to_selection(v, animate = false)
}

toggle_folders :: proc(v: ^Viewer) {
	if browsing(v) do return
	set_sections(v, folders = !v.grid.folders, months = false)
}

// ---- selection ----

// Selects cell `want`, clamped to the cells there are, and scrolls it into
// view unless told not to.
select :: proc(v: ^Viewer, want: int, keep_column := false, scroll := true) {
	if !keep_column do v.grid.has_desired = false
	c := clamp(want, 0, cell_count(v) - 1)
	if c == cur_cell(v) do return
	if pos := cell_pos(v, c); pos >= 0 {
		v.grid.browse.sel = -1
		v.cur = pos
	} else {
		v.grid.browse.sel = c
	}
	watchdog_input(&v.watchdog, {kind = .Go, pos = v.cur})
	if scroll do scroll_to_selection(v)
	set_title(v)
	v.dirty = true
}

move_rows :: proc(v: ^Viewer, rows: int) {
	g := &v.grid
	cur := cur_cell(v)
	if !g.has_desired {
		g.desired_x = feed.center_x(&g.feed, cur)
		g.has_desired = true
	}
	select(v, feed.step_rows(&g.feed, cur, rows, g.desired_x), keep_column = true)
}

move_page :: proc(v: ^Viewer, dir: int) {
	f := &v.grid.feed
	cur := cur_cell(v)
	select(v, feed.page(f, cur, dir, v.pts_h - BAR_HEIGHT, feed.center_x(f, cur)))
}

// Returns false to quit.
grid_key :: proc(v: ^Viewer, key: SDL.Scancode, shift, cmd, alt: bool) -> bool {
	if key == .Q do return false
	// Esc goes back, never quits: up a folder in the folder view.
	if key == .ESCAPE {
		if browsing(v) do browse_up(v)
		return true
	}
	// Nothing to move through while the scan runs or when it found nothing.
	if v.scanning || v.n == 0 do return true
	if v.grid.dirty do grid_relayout(v)
	cur := cur_cell(v)
	#partial switch key {
	case .RETURN, .KP_ENTER:
		grid_open(v, cur)
	case .BACKSPACE:
		// Cmd+Backspace moves the photo to the trash, and with Option
		// deletes it, as in Finder.
		if cmd && alt do delete_selected(v)
		else if cmd do trash_selected(v)
		else if browsing(v) do browse_up(v)
	case .B:
		toggle_browse(v)
	case .LEFT, .H:
		select(v, cur - 1)
	case .RIGHT, .L:
		select(v, cur + 1)
	case .UP, .K:
		if cmd && browsing(v) do browse_up(v)
		else do move_rows(v, -1)
	case .DOWN, .J:
		if cmd && browsing(v) do grid_open(v, cur)
		else do move_rows(v, 1)
	case .PAGEDOWN, .N:
		move_page(v, 1)
	case .PAGEUP, .P:
		move_page(v, -1)
	case .HOME:
		select(v, 0)
	case .END:
		select(v, cell_count(v) - 1)
	case .G:
		select(v, cell_count(v) - 1 if shift else 0)
	case .F:
		if shift do toggle_folders(v)
	case .S:
		set_sort(v, library.Sort_Key((int(v.sort_key) + 1) % len(library.Sort_Key)))
	case .EQUALS, .KP_PLUS:
		set_row_height(v, v.grid.row_height * ROW_ZOOM_STEP)
	case .MINUS, .KP_MINUS:
		set_row_height(v, v.grid.row_height / ROW_ZOOM_STEP)
	case ._0, .KP_0:
		set_row_height(v, v.opts.thumb_size)
	}
	return true
}

// Opens a cell: a folder tile goes into the folder, a photo into image mode.
grid_open :: proc(v: ^Viewer, c: int) {
	if pos := cell_pos(v, c); pos >= 0 do enter_image(v, pos)
	else do browse_open(v, c)
}

// A click opens the folder or photo under it. Fast clicks come in pairs:
// the second of each is the rest of a double click, which the first already
// handled. In the date scrubber both count, but not a second click whose
// first picked something in a menu over it. x, y in points from the window's
// top left.
grid_click :: proc(v: ^Viewer, x, y: f32, clicks: int) {
	g := &v.grid
	if clicks % 2 == 1 || g.scrub_click {
		g.scrub_click = scrub_press(v, x, y)
		if g.scrub_click do return
	}
	if clicks % 2 == 0 do return
	if path_click(v, x, y) || bar_click(v, y) do return
	c := feed.hit(&g.feed, x, y + g.scroll)
	if c < 0 do return
	select(v, c)
	grid_open(v, c)
}

grid_motion :: proc(v: ^Viewer, x, y: f32) {
	v.grid.pointer_in = true
	path_motion(v, x, y)
	if v.grid.scrubbing do scrub_to(v, y)
	grid_hover(v)
}

grid_leave :: proc(v: ^Viewer) {
	v.grid.pointer_in = false
	path_leave(v)
	grid_hover(v)
}

// Follows the pointer to the tile, section or date a click would go to. Path
// segments and buttons keep their own hover. Also run each frame, as the grid
// scrolls under a still pointer.
@(private = "file")
grid_hover :: proc(v: ^Viewer) {
	g := &v.grid
	x, y := g.paths.pointer.x, g.paths.pointer.y
	cell, bar := -1, false
	if g.pointer_in && v.mode == .Grid && g.paths.hover == 0 && !g.scrubbing {
		if y < BAR_HEIGHT do bar = bar_section(v) >= 0
		else do cell = feed.hit(&g.feed, x, y + g.scroll)
	}
	scrub := scrub_pointer(v)
	if cell != g.hover || bar != g.bar_hover || scrub != g.scrub_y do v.dirty = true
	g.hover, g.bar_hover, g.scrub_y = cell, bar, scrub
}

grid_pinch :: proc(v: ^Viewer, scale: f32, begin := false) {
	if begin {
		v.grid.pinch_base = v.grid.row_height
		return
	}
	set_row_height(v, v.grid.pinch_base * scale)
}

// ---- thumbnails ----

thumb_px :: proc(v: ^Viewer) -> int {
	return int(math.ceil(v.grid.row_height * (v.pix_w / v.pts_w) * THUMB_OVERSAMPLE))
}

// Thumbnails outside cells lo ..= hi are no longer wanted, locally or from
// another machine.
set_thumb_range :: proc(v: ^Viewer, lo, hi: int) {
	loader_set_thumb_range(&v.loader, lo, hi)
	for r in v.opts.remotes do remote.set_thumb_range((^remote.Conn)(r), lo, hi)
}

// Forgets the wanted range and drops queued thumbnails, for when cells
// start showing other images.
reset_thumb_range :: proc(v: ^Viewer) {
	g := &v.grid
	g.lo, g.hi = 0, -1
	set_thumb_range(v, g.lo, g.hi)
	g.refresh = true
}

// Requests missing thumbnails, visible rows first, and marks the ones in the
// wanted range as seen now. evict_thumbs frees the old ones.
refresh_thumbs :: proc(v: ^Viewer) {
	g := &v.grid
	if !g.refresh || v.mode != .Grid || len(g.feed.cell_x) != cell_count(v) do return
	if scrub_fast(v) do return // still to do once the drag slows
	g.refresh = false
	margin := v.pts_h * THUMB_MARGIN
	vis_lo, vis_end := feed.positions_in(&g.feed, g.scroll, g.scroll + v.pts_h)
	if vis_end > vis_lo do headers_set_center(&v.headers, id_at(v, cell_center_pos(v, vis_lo)))
	lo, end := feed.positions_in(&g.feed, g.scroll - margin, g.scroll + v.pts_h + margin)
	hi := end - 1
	if lo != g.lo || hi != g.hi {
		g.lo, g.hi = lo, hi
		set_thumb_range(v, lo, hi)
		g.tick += 1
		for c in lo ..= hi {
			if t, ok := &g.thumbs[cell_id(v, c)]; ok do t.seen = g.tick
		}
	}

	// Rows the stored thumbnails cover come from the disk cache; taller ones
	// decode the original, showing the stored thumbnail until it arrives.
	px := thumb_px(v)
	disk := false
	if v.cache != nil {
		cover := int(f32(v.cache.opts.thumb_px) * THUMB_OVERSAMPLE)
		if f32(px) <= f32(cover) * THUMB_REDECODE do px, disk = cover, true
	}
	// The loader's thumbnail range is in cells.
	want :: proc(v: ^Viewer, c, px: int, disk: bool) {
		g := &v.grid
		id := cell_id(v, c)
		if asked, ok := g.requested[id]; ok && f32(px) <= f32(asked) * THUMB_REDECODE do return
		if t, ok := g.thumbs[id]; ok && (t.err != .None || f32(px) <= f32(t.max_px) * THUMB_REDECODE) do return
		px, disk := px, disk
		cache_only := Cache_Only.No
		if r := library.remote_of(v.list, id); r != nil {
			// Only at the stored size, through the disk cache: a miss is
			// made on the host, then read from the cache like a hit.
			if v.cache == nil {
				// Nowhere to put them; said once at launch.
				g.thumbs[id] = {err = .Read, max_px = px}
				v.dirty = true
				return
			}
			px, disk, cache_only = int(f32(v.cache.opts.thumb_px) * THUMB_OVERSAMPLE), true, .Retry
			if asked, ok := g.requested[id]; ok && asked == px do return
			if t, ok := g.thumbs[id]; ok && (t.err != .None || t.max_px >= px) do return
			if _, _, cached := cache.thumb_lookup(v.cache, id, context.temp_allocator); !cached {
				g.requested[id] = px
				remote.request_thumb((^remote.Conn)(r), id, c, px, path_of(v, id, context.temp_allocator))
				return
			}
		}
		g.requested[id] = px
		loader_request(&v.loader, path_of(v, id), id, c, px, thumb = true, disk = disk, cache_only = cache_only)
	}
	for p in vis_lo ..< vis_end do want(v, p, px, disk)
	for p in vis_end ..= hi do want(v, p, px, disk)
	for p := vis_lo - 1; p >= lo; p -= 1 do want(v, p, px, disk)
}

// Takes a finished thumbnail decode, for the grid or as a placeholder in
// image mode. Returns true when it uploaded a texture.
add_thumb :: proc(v: ^Viewer, r: ^Decode_Result) -> bool {
	g := &v.grid
	if asked, ok := g.requested[r.id]; ok && asked == r.max_px do delete_key(&g.requested, r.id)
	if r.skipped {
		g.refresh = true
		return false
	}
	aspect := f32(r.src_w) / f32(r.src_h) if r.src_w > 0 && r.src_h > 0 else 1
	if r.err == .None || r.src_w > 0 {
		if gfx.swaps_axes(r.orientation) do aspect = 1 / aspect
		set_aspect(v, r.id, aspect)
	}
	lo, hi := wanted_cells(v)
	if !thumb_wanted(v, r.id, lo, hi) do return false
	// A placeholder can arrive after the grid's larger decode: they come from
	// different loaders.
	if old, had := g.thumbs[r.id]; had && old.tex.handle != nil && old.max_px > r.max_px do return false
	if r.err != .None {
		if !(r.id in g.logged) {
			g.logged[r.id] = true
			log.warnf("%s: %s %s", path_of(v, r.id, context.temp_allocator), decode.error_message(r.err), r.detail)
		}
		if old, had := &g.thumbs[r.id]; had && old.tex.handle != nil {
			// A larger decode failed: keep showing the smaller one, and
			// don't ask again.
			old.err = r.err
		} else {
			g.thumbs[r.id] = {err = r.err, max_px = r.max_px}
		}
		v.dirty = true
		return false
	}
	t0 := time.tick_now()
	tex, ok := gfx.texture_from_staging(&v.r, &r.staging)
	if !ok do return false
	if old, had := &g.thumbs[r.id]; had do drop_texture(v, &old.tex)
	g.thumbs[r.id] = {tex = tex, orientation = r.orientation, transform = r.transform, aspect = aspect, max_px = r.max_px, seen = g.tick}
	g.thumb_bytes += texture_bytes(tex)
	evict_thumbs(v)
	v.dirty = true
	if v.opts.stats {
		from := "cached" if r.cache_hit else "made" if r.disk else "original"
		fmt.eprintfln("thumb  %6.1f ms  upload %5.1f ms  %dx%d %-8s kept %d MB  %s",
			r.decode_ms, time.duration_milliseconds(time.tick_since(t0)), r.w, r.h, from,
			g.thumb_bytes >> 20, path_of(v, r.id, context.temp_allocator))
	}
	return true
}

// Drops an entry's thumbnail and forgets asking for it.
forget_thumb :: proc(v: ^Viewer, id: int) {
	g := &v.grid
	if t, ok := g.thumbs[id]; ok {
		delete_key(&g.thumbs, id)
		drop_texture(v, &t.tex)
	}
	delete_key(&g.requested, id)
}

// RGBA8 with the full mip chain gfx.texture_from_staging builds, which adds
// about a third.
@(private = "file")
texture_bytes :: proc(t: gfx.Texture) -> int {
	return t.w * t.h * 4 * 4 / 3
}

@(private = "file")
drop_texture :: proc(v: ^Viewer, t: ^gfx.Texture) {
	v.grid.thumb_bytes -= texture_bytes(t^)
	gfx.texture_destroy(&v.r, t)
}

// The cells whose thumbnails are wanted: the range the loader works on, or
// while an image is open the rows on screen, since the grid comes back to
// them unless another image is selected meanwhile.
@(private = "file")
wanted_cells :: proc(v: ^Viewer) -> (lo, hi: int) {
	g := &v.grid
	if v.mode == .Grid do return g.lo, g.hi
	if len(g.feed.cell_x) != cell_count(v) do return 0, -1
	first, end := feed.positions_in(&g.feed, g.scroll, g.scroll + v.pts_h)
	return first, end - 1
}

// Whether an entry's thumbnail is loaded and kept: it is in wanted_cells, or
// a placeholder near the open image.
@(private = "file")
thumb_wanted :: proc(v: ^Viewer, id: int, lo, hi: int) -> bool {
	if v.mode == .Image && abs(rel(v, pos_of(v, id))) <= PLACEHOLDER_RADIUS do return true
	c := cell_of_id(v, id)
	return c >= 0 && c >= lo && c <= hi
}

// Once thumbnails take more than the mode's budget, destroys the least
// recently seen ones that aren't wanted, down to 7/8 of the budget so that
// steady scrolling doesn't evict on every upload. Among thumbnails seen at
// the same time, the ones farthest from the selection go first. Failed
// entries hold no texture and are kept, so they aren't retried.
@(private = "file")
evict_thumbs :: proc(v: ^Viewer) {
	g := &v.grid
	budget := THUMB_BUDGET if v.mode == .Grid else THUMB_BUDGET_IMAGE
	if g.thumb_bytes <= budget do return
	lo, hi := wanted_cells(v)
	Old :: struct {
		id:   int,
		seen: u64,
		dist: int,
	}
	old := make([dynamic]Old, context.temp_allocator)
	for id, t in g.thumbs {
		if t.tex.handle == nil || thumb_wanted(v, id, lo, hi) do continue
		c := cell_of_id(v, id)
		append(&old, Old{id, t.seen, abs(c - cur_cell(v)) if c >= 0 else max(int)})
	}
	slice.sort_by(old[:], proc(a, b: Old) -> bool {
		return a.seen < b.seen if a.seen != b.seen else a.dist > b.dist
	})
	for o in old {
		if g.thumb_bytes <= budget / 8 * 7 do break
		_, t := delete_key(&g.thumbs, o.id)
		drop_texture(v, &t.tex)
	}
}

// ---- drawing ----

@(private = "file")
Thumb_Draw :: struct {
	tex:  gfx.Texture,
	rect: gfx.Rect,
	uv:   gfx.UV_Basis,
	xf:   ^color.Transform,
}

render_grid :: proc(v: ^Viewer) {
	g := &v.grid
	f := &g.feed
	grid_hover(v)
	scale := v.pix_w / v.pts_w
	px :: proc(x, scale: f32) -> f32 {return math.round(x * scale)}
	draws := make([dynamic]Thumb_Draw, context.temp_allocator)

	for bi := feed.block_at(f, g.scroll); bi < len(f.blocks) && f.blocks[bi].y <= g.scroll + v.pts_h; bi += 1 {
		b := f.blocks[bi]
		y0, y1 := px(b.y - g.scroll, scale), px(b.y + b.h - g.scroll, scale)
		if b.kind == .Header {
			header_rule(v, b.index, y0)
			continue
		}
		row := f.rows[b.index]
		cur := cur_cell(v)
		for c in row.first ..< row.first + row.count {
			x0, x1 := px(f.cell_x[c], scale), px(f.cell_x[c] + f.cell_w[c], scale)
			id := cell_id(v, c)
			folder := cell_pos(v, c) < 0
			// A folder tile's cover sits between the edges of its stack and
			// its caption.
			top, bottom := y0, y1
			if folder {
				top = folder_stack(v, x0, y0, x1, scale)
				bottom = y1 - px(TILE_CAPTION, scale)
			}
			t, ok := g.thumbs[id]
			if ok && t.tex.handle != nil {
				rect := gfx.Rect{(x0 + x1) / v.pix_w - 1, 1 - (top + bottom) / v.pix_h, (x1 - x0) / v.pix_w, (bottom - top) / v.pix_h}
				// A GIF under the pointer plays (gif_player.odin).
				if pt, playing := gif_player_texture(v, id); playing && !folder do t.tex, t.transform = pt, nil // frames are sRGB
				append(&draws, Thumb_Draw{t.tex, rect, crop_uv(t, (x1 - x0) / (bottom - top)), t.transform})
			} else {
				ui.rect(&v.text, x0, top, x1, bottom, ui.Color{1, 0.45, 0.35, 0.18} if ok && t.err != .None else ui.TRACK)
			}
			if folder {
				folder_caption(v, g.browse.folders[c], x0, bottom, x1, y1, scale)
			} else if library.has_raw(v.list, id) {
				badge(v, "RAW", x0, y0, x1, y1, scale)
			} else if library.is_gif(v.list.entries[id].name) {
				badge(v, "GIF", x0, y0, x1, y1, scale)
			}
			if c == g.hover do ui.rect(&v.text, x0, top, x1, y1, HOVER_WASH)
			if c == cur {
				ring(v, x0, top, x1, y1, px(SELECTION_RING, scale), ui.ACCENT)
			} else if c == g.hover {
				w := px(HOVER_RING, scale)
				ring(v, x0, top, x1, y1, w, HOVER_LIGHT)
				ring(v, x0 + w, top + w, x1 - w, y1 - w, max(1, px(1, scale)), HOVER_SHADE)
			}
		}
	}
	layout_paths(v)
	draw_scrubber(v)
	layout_menu(v)
	layout_trash_dialog(v)
	layout_palette(v)

	ui.flush(&v.text, &v.r)
	defer gfx.frame_end(&v.r)
	if !gfx.frame_begin(&v.r, CLEAR_COLOR) {
		ui.discard(&v.text)
		return
	}
	for d in draws do gfx.draw_quad(&v.r, d.tex, d.rect, 1, d.uv, d.xf)
	ui.render(&v.text, &v.r, v.pix_w, v.pix_h)
}

// Fills a cell of aspect `cell` with the upright image, cropping the overflow
// evenly from both sides.
@(private = "file")
crop_uv :: proc(t: Thumb, cell: f32) -> gfx.UV_Basis {
	w, h := f32(t.tex.w), f32(t.tex.h)
	if gfx.swaps_axes(t.orientation) do w, h = h, w
	img := w / h
	uv := gfx.uv_oriented(t.orientation, 0)
	sx, sy := f32(1), f32(1)
	if img > cell do sx = cell / img
	else do sy = img / cell
	off := [2]f32{(1 - sx) / 2, (1 - sy) / 2}
	return {uv.origin + off.x * uv.axis_x + off.y * uv.axis_y, uv.axis_x * sx, uv.axis_y * sy}
}

// A label in the bottom left corner of a cell: "RAW" for images with RAW
// data, "GIF" for GIFs. Left out of cells too small to hold it.
@(private = "file")
badge :: proc(v: ^Viewer, label: string, x0, y0, x1, y1, scale: f32) {
	size := BADGE_TEXT * scale
	pad_x, pad_y, inset := math.round(4 * scale), math.round(2 * scale), math.round(BADGE_INSET * scale)
	w := math.round(ui.width(&v.text, label, size, .Semibold)) + 2 * pad_x
	h := math.round(ui.cap_height(&v.text, size, .Semibold)) + 2 * pad_y + 2 * scale
	if w + 2 * inset > x1 - x0 || h + 2 * inset > (y1 - y0) / 2 do return
	bx, by := x0 + inset, y1 - inset - h
	ui.rect(&v.text, bx, by, bx + w, by + h, BADGE_BG)
	// Center the capitals in the box.
	top := by + math.round((h - ui.cap_height(&v.text, size, .Semibold)) / 2) - (ui.ascender(&v.text, size, .Semibold) - ui.cap_height(&v.text, size, .Semibold))
	ui.text(&v.text, bx + pad_x, math.round(top), label, size, ui.FG, font = .Semibold)
}

@(private = "file")
ring :: proc(v: ^Viewer, x0, y0, x1, y1, w: f32, c: ui.Color) {
	ui.rect(&v.text, x0, y0, x1, y0 + w, c)
	ui.rect(&v.text, x0, y1 - w, x1, y1, c)
	ui.rect(&v.text, x0, y0 + w, x0 + w, y1 - w, c)
	ui.rect(&v.text, x1 - w, y0 + w, x1, y1 - w, c)
}
