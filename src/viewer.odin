package main

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:time"
import "core:math"
import "core:path/filepath"
import "anim"
import "cache"
import "color"
import "decode"
import "gfx"
import "library"
import "platform"
import "remote"
import "ui"
import SDL "vendor:sdl3"

// Image mode with the swipe strip. The momentum and spring logic is ported
// from Renderer+Navigation.swift and the gesture handling from
// InputHandler.handleImageScroll in the Swift app (on the main branch).
//
// Positions (cur, offsets in the strip) index the sorted view of the library;
// textures are kept by entry id, which survives the list being re-sorted when
// the scan finishes.

HEIC_WORKERS :: 2 // 1 opens a HEIC a little faster, more keep up better with a held key (#100)
KEEP_RADIUS :: 4 // textures kept on each side of the current image
PREFETCH_ORDER :: [?]int{0, 1, -1, 2, -2, 3, -3}
PLACEHOLDER_RADIUS :: 16 // cached thumbnails loaded on each side, to draw until the images are decoded
STRIP_SLOTS :: 3 // neighbors drawn on each side while swiping
CLEAR_COLOR :: [4]f32{0.08, 0.08, 0.08, 1}
SIDE_FADE_IN :: 0.08 // seconds
SIDE_FADE_OUT :: 0.25

SCAN_TITLE_INTERVAL :: 100 * time.Millisecond
SCAN_POLL_MS :: 33 // how often the loop wakes to check the scan and redraw its progress

Slot :: struct {
	tex:              gfx.Texture, // display size; nil handle when decoding failed
	full_tex:         gfx.Texture, // full size, once zooming asked for it; for a RAW, developed
	full:             Full_State,
	aspect:           f32, // upright, after EXIF orientation
	orientation:      int,
	full_aspect:      f32, // the same for full_tex: a developed RAW is already upright,
	full_orientation: int, // and its crop can differ from the preview's
	full_w, full_h:   int, // full size of full_tex's image, as stored
	transform:        ^color.Transform, // from the embedded profile; nil: sRGB
	src_w, src_h:     int, // as stored; for a RAW, its preview's
	raw:              bool, // shows the RAW file: its preview, then maybe developed
	developed:        bool, // full_tex is the developed RAW (sRGB), not a full-size JPEG
	developing:       bool, // the full-size request is a develop (status for the switch)
	adjust:           decode.Adjustments, // full_tex's, when developed
	err:              decode.Error,
	detail:           string, // owned
	exif:             decode.Exif, // camera details, of the file shown (the RAW's for a pair in RAW mode)
	has_exif:         bool,
}

// The texture to draw for a slot, how it is turned, and its color transform.
// A developed RAW is sRGB; `transform` is its preview's.
slot_texture :: proc(s: Slot) -> (tex: gfx.Texture, orientation: int, xf: ^color.Transform) {
	if s.full_tex.handle != nil do return s.full_tex, s.full_orientation, nil if s.developed else s.transform
	return s.tex, s.orientation, s.transform
}

// The longer side of the image slot_texture draws, at its full size.
slot_px :: proc(s: Slot) -> int {
	return max(s.full_w, s.full_h) if s.full_tex.handle != nil else max(s.src_w, s.src_h)
}

// Upright width over height of what slot_texture draws.
slot_aspect :: proc(s: Slot) -> f32 {
	return s.full_aspect if s.full_tex.handle != nil else s.aspect
}

@(private = "file")
slot_destroy :: proc(v: ^Viewer, s: ^Slot) {
	gfx.texture_destroy(&v.r, &s.tex)
	gfx.texture_destroy(&v.r, &s.full_tex)
	delete(s.detail)
	s.detail = ""
}

// The context menu or the trash dialog is open: it takes all input.
overlay_open :: proc(v: ^Viewer) -> bool {
	return v.menu.open || v.trash.open
}

// Drops what image mode loaded for an entry.
forget_slot :: proc(v: ^Viewer, id: int) {
	if s, ok := v.slots[id]; ok {
		delete_key(&v.slots, id)
		slot_destroy(v, &s)
	}
	delete_key(&v.requested, id)
}

// One image to draw this frame: its position in the list, center x in NDC.
@(private = "file")
Draw :: struct {
	pos:     int,
	x:       f32,
	opacity: f32,
}

// What a trackpad scroll gesture does, decided when it begins.
Scroll_Gesture :: enum {
	None,
	Swipe,
	Pan,
	Zoom,
}

Strip_State :: enum {
	Idle,
	Tracking, // fingers on the trackpad
	Momentum, // released with velocity, images flow past
	Settling, // spring back to the nearest image
}

Frame_Stats :: struct {
	frames:   int,
	slow:     int,
	worst_ms: f64,
	prev:     time.Tick,
}

Viewer :: struct {
	mode:          Mode,
	grid:          Grid,
	r:             gfx.Renderer,
	window:        ^SDL.Window,
	opts:          Options,
	text:          ui.Text,
	scan:          library.Scanner,
	scanning:      bool,
	list:          ^library.List, // set when the scan is done
	start_path:    string, // a single file argument, viewable before the scan ends
	n:             int, // images in view order
	cur:           int, // position of the current image
	sort_key:      library.Sort_Key,
	dates:         [dynamic]i64, // by entry id: date taken, or the fallback once a sort needed it; see sort.odin
	new_dates:     [dynamic]New_Date, // read by the header pass since the last sort by date taken, which puts them in dates
	resort:        bool, // sort again once the grid is shown and still
	slots:         map[int]Slot, // by entry id
	requested:     map[int]bool, // by entry id: whether the request is for the RAW file
	raw_mode:      bool, // the JPEG | RAW switch: show RAW+JPEG pairs by their RAW file
	adjust:        decode.Adjustments, // applied to every RAW developed, for this session
	warned:        map[int]bool, // entry ids whose decode warning was logged
	title_at:      time.Tick,
	loader:        Loader,
	thumb_loader:  Loader, // placeholders for image mode, which would wait behind the decodes in `loader`
	heic_loader:   Loader, // HEICs in image mode: they share one hardware decoder, so many at once delay the current one
	headers:       Headers,
	cache:         ^cache.Cache, // nil without the disk cache
	results:       [dynamic]Decode_Result,
	display_px:    int,
	refresh_hz:    f32,
	pix_w, pix_h:  f32,
	pts_w, pts_h:  f32,
	dirty:         bool,
	view:          View,
	gesture:       Scroll_Gesture,
	pinch_mode:    Mode, // the mode a pinch began in; it only applies there
	click_mode:    Mode, // the mode the last odd left click of a fast run was in
	watchdog:      Watchdog,
	chrome:        Chrome,
	palette:       Palette,
	menu:          Menu, // the context menu
	trash:         Trash_Dialog, // asks before Move to Trash
	quit:          bool, // set by the palette's Quit
	reselect:      string, // owned; the image to select again once a rescan is done, "" for none
	reopen:        bool, // and open it: the rescan started in image mode
	player:        ^Gif_Player, // the GIF playing: the current image, or the grid tile under the pointer
	gif_inbox:     Gif_Inbox, // remote GIF files for the player

	// Strip offset is the current image's center in NDC; neighbors are laid
	// out from it. Velocity is NDC per second.
	state:         Strip_State,
	strip_visible: bool,
	side_fade:     f32, // 0..1, opacity ramp for the neighbors around the current image
	offset:        f32,
	velocity:      f32,
	tracker:       anim.Velocity_Tracker,
	acc_x, acc_y:  f32,
	locked:        bool,
	horizontal:    bool,
	stats:         Frame_Stats,
}

run_viewer :: proc(opts: Options) -> bool {
	v := Viewer{opts = opts, sort_key = opts.sort}
	defer delete(v.dates)
	defer delete(v.new_dates)
	view_reset(&v)
	grid_init(&v)
	// The walk starts first and runs while the window and GPU come up.
	v.scan.hidden = opts.hidden
	v.scan.no_skip = opts.no_skip
	v.scan.min_size = opts.min_size
	v.scan.skip_kinds = opts.skip_kinds
	library.scan_start(&v.scan, opts.inputs[:], !opts.no_recursive, opts.scan_threads, opts.remotes[:])
	defer library.scan_destroy(&v.scan)
	defer delete(v.reselect)
	v.scanning = true
	// A single image opens in image mode; folders and lists in the grid.
	v.mode = .Grid
	if v.scan.start_id >= 0 {
		v.start_path = opts.inputs[0]
		v.n = 1
		v.mode = .Image
		// JPEG first, unless a RAW file was opened on its own.
		v.raw_mode = library.is_raw(v.start_path)
	}

	// Control-click is a right click on macOS, which opens the grid's menu.
	_ = SDL.SetHint(SDL.HINT_MAC_CTRL_CLICK_EMULATE_RIGHT_CLICK, "1")
	if !SDL.Init({.VIDEO}) {
		log.errorf("SDL_Init: %s", SDL.GetError())
		return false
	}
	defer SDL.Quit()

	// Like the Swift app: 75% of the focused screen's usable area, centered.
	// SDL on its own would always open on the primary display.
	area := SDL.Rect{0, 0, 1707, 1067}
	display := initial_display()
	_ = SDL.GetDisplayUsableBounds(display, &area)
	w, h := area.w * 3 / 4, area.h * 3 / 4
	v.window = SDL.CreateWindow("pixe", w, h, {.RESIZABLE, .HIGH_PIXEL_DENSITY, .HIDDEN})
	if v.window == nil {
		log.errorf("CreateWindow: %s", SDL.GetError())
		return false
	}
	defer SDL.DestroyWindow(v.window)
	set_app_icon(v.window)
	_ = SDL.SetWindowPosition(v.window, area.x + (area.w - w) / 2, area.y + (area.h - h) / 2)
	_ = SDL.ShowWindow(v.window)
	platform.activate_app()
	if !gfx.init(&v.r, v.window) do return false
	defer gfx.destroy(&v.r)
	if !ui.init(&v.text, &v.r) do return false
	defer ui.destroy(&v.text, &v.r)
	if !chrome_init(&v) do return false
	defer chrome_destroy(&v)
	if !palette_init(&v) do return false
	defer palette_destroy(&v)
	if !menu_init(&v) do return false
	defer menu_destroy(&v)
	if !trash_dialog_init(&v) do return false
	defer trash_dialog_destroy(&v)
	if !browse_init(&v) {
		grid_destroy(&v) // registered further down, after the GPU is up
		return false
	}

	shim := platform.scroll_install()
	if !shim do log.warn("no scroll phase source; trackpad swipe disabled")

	v.display_px = 2560
	v.refresh_hz = 60
	// From the chosen display, not the window: the move may not have landed yet.
	if dm := SDL.GetCurrentDisplayMode(display); dm != nil {
		v.display_px = int(f32(max(dm.w, dm.h)) * dm.pixel_density)
		if dm.refresh_rate > 0 do v.refresh_hz = dm.refresh_rate
	}

	if opts.cache {
		v.cache = cache.open({
			dir = opts.cache_dir,
			thumb_px = opts.cache_px,
			quality = opts.cache_q,
			limit = i64(opts.cache_gb * (1 << 30)),
			stats = opts.stats,
		})
	}
	defer cache.close(v.cache) // after the loader and header pass, which write to it
	if v.cache == nil && len(opts.remotes) > 0 {
		log.warn("folders on other machines show no thumbnails without the disk cache; images still open")
	}

	loader_init(&v.loader, max(2, os.get_processor_core_count() - 1), SDL.RegisterEvents(1), v.r.device)
	v.loader.cache = v.cache
	loader_init(&v.thumb_loader, 1, v.loader.wake_type, v.r.device)
	v.thumb_loader.cache = v.cache
	loader_init(&v.heic_loader, HEIC_WORKERS, v.loader.wake_type, v.r.device)
	v.heic_loader.nearest = true
	defer {
		gif_player_stop(&v) // a decode task still running frees it in loader_destroy
		loader_destroy(&v.loader)
		loader_destroy(&v.thumb_loader)
		loader_destroy(&v.heic_loader)
		gif_inbox_destroy(&v)
		grid_destroy(&v) // before gfx.destroy: thumbnails are GPU textures
		for _, &s in v.slots do slot_destroy(&v, &s)
		for &r in v.results do result_destroy(&v.loader, &r)
	}
	defer headers_stop(&v.headers) // before the scan's list is freed
	for r in opts.remotes do remote.session_init((^remote.Conn)(r), v.cache, remote_done, rawptr(&v))
	// Before the loader and the cache: the sessions hand results to both.
	defer for r in opts.remotes do remote.stop_session((^remote.Conn)(r))

	update_size(&v)
	if v.mode == .Image do refresh_neighbors(&v)
	set_title(&v)

	watchdog_start(&v.watchdog, &v, opts.stats)
	defer watchdog_stop(&v.watchdog)
	wd := &v.watchdog

	last := time.tick_now()
	running := true
	for running {
		free_all(context.temp_allocator)
		ev: SDL.Event
		watchdog_mark(wd, .Wait)
		if !is_animating(&v) && !v.dirty && len(v.results) == 0 {
			// The timeout lets SDL turn a pending SIGINT/SIGTERM into a quit
			// event; a plain wait on macOS sleeps through the signal. While
			// scanning, it also paces the progress screen, even when the
			// window is minimized and presenting doesn't block.
			// A date scrubber drag holding back thumbnails loads them once
			// the pointer rests. Until the next GIF frame is due, at most.
			wait: i32 = SCAN_POLL_MS if v.scanning else SCRUB_WAIT_MS if v.grid.scrubbing && v.grid.refresh else 250
			if SDL.WaitEventTimeout(&ev, gif_player_wait_ms(&v, wait)) do running = handle_event(&v, ev, shim)
			last = time.tick_now()
		}
		watchdog_mark(wd, .Events)
		for SDL.PollEvent(&ev) {
			if !handle_event(&v, ev, shim) do running = false
		}
		watchdog_mark(wd, .Scroll)
		for se in platform.scroll_drain() do if !palette_scroll(&v, se) && !overlay_open(&v) && !chrome_scroll(&v, se) do on_scroll(&v, se)
		for _ in 0 ..< platform.smart_zoom_drain() {
			watchdog_input(wd, {kind = .Smart_Zoom})
			if !v.palette.open && !overlay_open(&v) do smart_zoom(&v)
		}
		watchdog_mark(wd, .Scan)
		poll_scan(&v)
		watchdog_mark(wd, .Results)
		process_results(&v)
		apply_headers(&v)
		if v.resort && v.mode == .Grid && !grid_moving(&v) && !overlay_open(&v) do resort(&v)
		gif_player_sync(&v)
		gif_player_step(&v)
		watchdog_mark(wd, .Animate)

		now := time.tick_now()
		dt := f32(min(time.duration_seconds(time.tick_diff(last, now)), 1.0 / 30))
		last = now
		animating := is_animating(&v)
		strip_moving := v.state == .Momentum || v.state == .Settling
		update_strip(&v, dt)
		view_step(&v, dt)
		view_title_tick(&v)
		chrome_step(&v, dt)
		if v.mode == .Grid do grid_step(&v, dt)

		if v.dirty || animating {
			v.dirty = false
			watchdog_mark(wd, .Render)
			render(&v)
			track_frame(&v, strip_moving) // fades alone don't count
		}
	}
	return true
}

APP_ICON :: #load("../assets/icon/pixe.png")

// The window icon; on macOS SDL also makes it the Dock icon, which a bare
// binary otherwise shows as a generic executable.
@(private = "file")
set_app_icon :: proc(window: ^SDL.Window) {
	icon := SDL.LoadPNG_IO(SDL.IOFromConstMem(raw_data(APP_ICON), len(APP_ICON)), true)
	if icon == nil {
		log.warnf("app icon: %s", SDL.GetError())
		return
	}
	defer SDL.DestroySurface(icon)
	_ = SDL.SetWindowIcon(window, icon)
}

// The display with keyboard focus, else the one under the mouse, else the primary.
@(private = "file")
initial_display :: proc() -> SDL.DisplayID {
	x, y, ok := platform.focused_screen_center()
	if !ok do _ = SDL.GetGlobalMouseState(&x, &y)
	d := SDL.GetDisplayForPoint({i32(x), i32(y)})
	if d == 0 do d = SDL.GetPrimaryDisplay()
	log.debugf("opening on display %q (focused screen found: %v)", SDL.GetDisplayName(d), ok)
	return d
}

@(private = "file")
is_animating :: proc(v: ^Viewer) -> bool {
	return v.state == .Momentum || v.state == .Settling || v.side_fade != (1 if v.strip_visible else 0) || v.view.animating ||
		v.grid.animating || v.grid.coasting || chrome_animating(v)
}

// A remote thumbnail, preview or original is over (remote.Done). A
// thumbnail in the disk cache is read from there like any cached one; a
// preview is decoded from its bytes like a local image; an original goes to
// the GIF player.
remote_done :: proc(data: rawptr, r: ^remote.Result) {
	v := (^Viewer)(data)
	if r.original {
		gif_inbox_post(v, r.id, r.seq, r.data)
		return
	}
	if r.err == .None && !r.skipped {
		if r.preview {
			loader_request_data(&v.loader, r.data, r.meta, r.id, r.pos, r.px, r.raw)
		} else {
			loader_request(&v.loader, path_of(v, r.id), r.id, r.pos, r.px, thumb = true, disk = true, cache_only = .Fail)
		}
		return
	}
	loader_post(&v.loader, {
		id = r.id, err = r.err, detail = strings.clone(r.detail), max_px = r.px, raw = r.raw, skipped = r.skipped,
		thumb = !r.preview, disk = !r.preview,
	})
}

// Switches to the sorted list once the walk is over.
@(private = "file")
poll_scan :: proc(v: ^Viewer) {
	if !v.scanning {
		return
	} else if !library.scan_done(&v.scan) {
		if v.n == 0 do v.dirty = true // progress screen
		if v.n == 0 && time.tick_since(v.title_at) >= SCAN_TITLE_INTERVAL {
			v.title_at = time.tick_now()
			p := library.scan_progress(&v.scan)
			SDL.SetWindowTitle(v.window, fmt.ctprintf("pixe — scanning, %s images", thousands(p.images)))
		}
		return
	}
	library.scan_wait(&v.scan)
	for e in library.scan_progress(&v.scan).remote_errors do log.error(e)
	v.scanning = false
	v.list = &v.scan.list
	roots_add_remotes(v)
	v.n = library.list_len(v.list)
	resize(&v.grid.aspects, len(v.list.entries))
	clear(&v.dates)
	resize(&v.dates, len(v.list.entries))
	if c := v.cache; c != nil {
		// Before the first layout, so known images never show as squares, and
		// before another sort: it needs the list in path order.
		cache.load(c, v.list)
		for m, id in c.meta {
			if !c.known[id] do continue
			if c.taken[id] != cache.NOT_READ do v.dates[id] = c.taken[id]
			if m.w <= 0 || m.h <= 0 || known_aspect(v, id) != 0 do continue
			aspect := f32(m.w) / f32(m.h)
			if gfx.swaps_axes(int(m.orientation)) do aspect = 1 / aspect
			v.grid.aspects[id] = aspect
		}
	}
	v.cur = 0
	apply_sort(v)
	v.cur = pos_of(v, v.scan.start_id) if v.scan.start_id >= 0 else 0
	reopen, reselected := false, false
	if v.reselect != "" {
		name := filepath.base(v.reselect)
		for e, id in v.list.entries {
			if e.name == name && library.path(v.list, id, context.temp_allocator) == v.reselect {
				v.cur = pos_of(v, id)
				reopen, reselected = v.reopen, true
				// The folder view opens at its folder, not at the top.
				if browsing(v) do browse_build(v, v.list.dirs[e.dir])
				break
			}
		}
		delete(v.reselect)
		v.reselect = ""
	}
	v.grid.dirty = true
	v.dirty = true
	if v.opts.stats {
		p := library.scan_progress(&v.scan)
		fmt.eprintfln("scan %.0f ms (sort %.0f ms): %d folders, %d files, %d images, list %.1f MB",
			p.seconds * 1000, p.sort_ms, p.dirs, p.files, v.n, f64(library.list_memory(v.list)) / (1 << 20))
	}
	if v.mode == .Image do refresh_neighbors(v)
	set_title(v)
	palette_refresh(v)
	if v.n > 1 do headers_start(&v.headers, v.list, id_at(v, v.cur), v.loader.wake_type, v.cache, v.opts.stats)
	if reopen {
		enter_image(v, v.cur)
	} else if reselected && v.mode == .Grid {
		grid_relayout(v)
		scroll_to_selection(v, animate = false)
	}
}

// Not with folders on other machines: their listings come from helpers
// that were started with the flag. Nor while a photo is being trashed or
// deleted: its id would mean another photo in the new list.
can_rescan :: proc(v: ^Viewer) -> bool {
	return !v.scanning && len(v.opts.remotes) == 0 && v.trash.job == nil
}

// Includes or leaves out files and folders whose names start with ".".
toggle_hidden :: proc(v: ^Viewer) {
	v.opts.hidden = !v.opts.hidden
	rescan(v)
}

// Scans the inputs again. Ids mean other images in the new list, so
// whatever uses them on other threads stops first, then everything kept by
// id goes. The image selected now is selected again if the new list has it.
rescan :: proc(v: ^Viewer) {
	delete(v.reselect)
	v.reselect = path_of(v, id_at(v, v.cur)) if v.n > 0 else ""
	v.reopen = v.mode == .Image
	if v.mode == .Image do enter_grid(v)

	gif_player_stop(v)
	headers_stop(&v.headers)
	v.headers = {}
	for &r in v.results do result_destroy(&v.loader, &r)
	clear(&v.results)
	loader_restart(&v.loader)
	loader_restart(&v.thumb_loader)
	loader_restart(&v.heic_loader)
	cache.unload(v.cache)
	for _, &s in v.slots do slot_destroy(v, &s)
	clear(&v.slots)
	clear(&v.requested)
	clear(&v.warned)
	grid_forget(v)

	library.scan_destroy(&v.scan)
	v.scan = {hidden = v.opts.hidden, no_skip = v.opts.no_skip, min_size = v.opts.min_size, skip_kinds = v.opts.skip_kinds}
	library.scan_start(&v.scan, v.opts.inputs[:], !v.opts.no_recursive, v.opts.scan_threads)
	v.scanning = true
	v.list = nil
	v.n, v.cur = 0, 0
	clear(&v.new_dates)
	v.resort = false
	v.title_at = {}
	v.dirty = true
}

toggle_fullscreen :: proc(v: ^Viewer) {
	on := SDL.GetWindowFlags(v.window) & {.FULLSCREEN} != {}
	if !SDL.SetWindowFullscreen(v.window, !on) do log.errorf("SetWindowFullscreen: %s", SDL.GetError())
}

@(private = "file")
handle_event :: proc(v: ^Viewer, ev: SDL.Event, shim: bool) -> bool {
	#partial switch ev.type {
	case .QUIT, .WINDOW_CLOSE_REQUESTED:
		return false
	case .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_RESIZED:
		old := current_fit_width(v)
		update_size(v)
		view_resized(v, old)
		v.grid.dirty = true
		v.dirty = true
		menu_close(v)
	case .WINDOW_EXPOSED:
		v.dirty = true
	case .WINDOW_FOCUS_LOST:
		cancel_gestures(v)
		menu_close(v)
	case .WINDOW_MOUSE_LEAVE:
		chrome_leave(v)
		grid_leave(v)
	case .KEY_DOWN:
		watchdog_input(&v.watchdog, {kind = .Key, x = f32(ev.key.scancode)})
		// Repeats of the key that closed the palette stay with it.
		if ev.key.repeat && ev.key.scancode == v.palette.closed_by do return true
		v.palette.closed_by = .UNKNOWN
		if v.palette.open {
			palette_key(v, ev.key)
			return !v.quit
		}
		if v.trash.open {
			trash_dialog_key(v, ev.key)
			return true
		}
		if v.menu.open {
			menu_key(v, ev.key)
			return true
		}
		if ev.key.scancode == .P && ev.key.mod & {.LGUI, .RGUI, .LCTRL, .RCTRL} != {} {
			if ev.key.repeat do return true
			palette_open(v, .Commands if ev.key.mod & {.LSHIFT, .RSHIFT} != {} else .Files)
			return true
		}
		shift := ev.key.mod & {.LSHIFT, .RSHIFT} != {}
		// Fullscreen in both modes, and while the scan runs. Shift+F belongs to the grid.
		if ev.key.scancode == .F && !shift {
			if !ev.key.repeat do toggle_fullscreen(v)
			return true
		}
		// Cmd+C copies the image; Cmd+Option+C the path, as in Finder.
		if ev.key.scancode == .C && ev.key.mod & {.LGUI, .RGUI} != {} {
			if v.n == 0 || v.scanning && v.mode == .Grid || ev.key.repeat do return true
			if v.mode == .Grid && cell_pos(v, cur_cell(v)) < 0 do return true // a folder tile
			if ev.key.mod & {.LALT, .RALT} != {} do copy_path(v)
			else do copy_image(v)
			return true
		}
		if v.mode == .Grid do return grid_key(v, ev.key.scancode, shift, ev.key.mod & {.LGUI, .RGUI} != {}, ev.key.mod & {.LALT, .RALT} != {})
		pan := can_pan(v)
		#partial switch ev.key.scancode {
		case .ESCAPE:
			// Back, never quit: the drawer or panel closes first, then the grid.
			if v.chrome.info_open do chrome_toggle_info(v)
			else if !chrome_close_panel(v) && can_show_grid(v) do enter_grid(v)
		case .Q:
			if !can_show_grid(v) do return false
			enter_grid(v)
		case .RETURN, .KP_ENTER:
			if can_show_grid(v) do enter_grid(v)
		case .SPACE:
			navigate(v, 1)
		case .BACKSPACE:
			// Cmd+Backspace moves the photo to the trash, and with Option
			// deletes it, as in Finder.
			if ev.key.mod & {.LGUI, .RGUI} == {} do navigate(v, -1)
			else if ev.key.mod & {.LALT, .RALT} != {} do delete_selected(v)
			else do trash_selected(v)
		case .RIGHT, .L:
			if pan.x do pan_step(v, {-1, 0})
			else do navigate(v, 1)
		case .LEFT, .H:
			if pan.x do pan_step(v, {1, 0})
			else do navigate(v, -1)
		case .UP, .K:
			if pan.y do pan_step(v, {0, 1})
		case .DOWN, .J:
			if pan.y do pan_step(v, {0, -1})
		case .EQUALS, .KP_PLUS:
			zoom_animated(v, ZOOM_KEY_STEP, relative = true)
		case .MINUS, .KP_MINUS:
			zoom_animated(v, 1 / ZOOM_KEY_STEP, relative = true)
		case ._0, .KP_0:
			zoom_to_fit(v)
		case ._1, .KP_1:
			zoom_to_actual(v)
		case .R:
			rotate(v, -1 if shift else 1)
		case .TAB:
			if is_pair(v, id_at(v, v.cur)) do set_raw_mode(v, !v.raw_mode)
		case .I:
			chrome_toggle_info(v)
		}
	case .TEXT_INPUT:
		if v.palette.open do palette_text(v, ev.text.text)
	case .MOUSE_BUTTON_DOWN:
		watchdog_input(&v.watchdog, {kind = .Mouse_Down, x = f32(ev.button.button), y = f32(ev.button.clicks)})
		if ev.button.clicks % 2 == 1 do v.grid.scrub_click = false // grid_click sets it, unless something else takes the click
		if v.palette.open {
			if ev.button.button == SDL.BUTTON_LEFT && ev.button.clicks % 2 == 1 {
				// The second click of a double click here isn't one on the image.
				v.click_mode = .Grid
				palette_click(v, ev.button.x, ev.button.y)
			}
			return !v.quit
		}
		if v.trash.open {
			trash_dialog_click(v, ev.button.x, ev.button.y, ev.button.button)
			return true
		}
		if v.menu.open && menu_click(v, ev.button.x, ev.button.y, ev.button.button) do return true
		// The mode each pair of fast left clicks began in.
		if ev.button.button == SDL.BUTTON_LEFT && ev.button.clicks % 2 == 1 do v.click_mode = v.mode
		if v.mode == .Grid {
			if ev.button.button == SDL.BUTTON_LEFT do grid_click(v, ev.button.x, ev.button.y, int(ev.button.clicks))
			else if ev.button.button == SDL.BUTTON_RIGHT do menu_open(v, ev.button.x, ev.button.y)
		} else if ev.button.button == SDL.BUTTON_RIGHT {
			menu_open(v, ev.button.x, ev.button.y)
		} else if ev.button.button == SDL.BUTTON_LEFT {
			if chrome_click(v, ev.button.x, ev.button.y) {
				// taken by the controls
			} else if ev.button.clicks % 2 == 0 && v.click_mode == .Image {
				// Every second click of a fast run, when the first of the
				// pair was in image mode too, not the click that opened it.
				v.view.dragging = false
				smart_zoom(v)
			} else if pan := can_pan(v); pan.x || pan.y {
				v.view.dragging = true
			}
		}
	case .MOUSE_BUTTON_UP:
		watchdog_input(&v.watchdog, {kind = .Mouse_Up, x = f32(ev.button.button)})
		if ev.button.button == SDL.BUTTON_LEFT {
			v.view.dragging = false
			chrome_release(v)
			scrub_release(v)
		}
	case .MOUSE_MOTION:
		if v.palette.open {
			palette_motion(v, ev.motion.x, ev.motion.y)
			break
		}
		if v.trash.open {
			trash_dialog_motion(v, ev.motion.x, ev.motion.y)
			break
		}
		if v.menu.open {
			menu_motion(v, ev.motion.x, ev.motion.y)
			break
		}
		chrome_motion(v, ev.motion.x, ev.motion.y)
		grid_motion(v, ev.motion.x, ev.motion.y)
		if v.view.dragging do pan_by(v, {ev.motion.xrel, ev.motion.yrel} * (v.pix_w / v.pts_w))
	case .PINCH_BEGIN:
		v.pinch_mode = v.mode
		if v.palette.open || overlay_open(v) do break
		if v.mode == .Grid do grid_pinch(v, 1, begin = true)
		else do pinch_begin(v)
	case .PINCH_UPDATE:
		watchdog_input(&v.watchdog, {kind = .Pinch, x = ev.pinch.scale})
		if v.palette.open || overlay_open(v) || v.mode != v.pinch_mode do break
		if v.mode == .Grid do grid_pinch(v, ev.pinch.scale)
		else do pinch_update(v, ev.pinch.scale)
	case .PINCH_END:
		if v.palette.open || overlay_open(v) do break
		if v.mode == .Image && v.pinch_mode == .Image do pinch_end(v)
	case .MOUSE_WHEEL:
		if !shim {
			m := SDL.GetModState()
			mods: bit_set[platform.Modifier; u8]
			if m & {.LSHIFT, .RSHIFT} != {} do mods += {.Shift}
			if m & {.LCTRL, .RCTRL} != {} do mods += {.Ctrl}
			if m & {.LGUI, .RGUI} != {} do mods += {.Cmd}
			// SDL's x is positive for scrolling right, which moves content left.
			se := platform.Scroll_Event{dx = -ev.wheel.x, dy = ev.wheel.y, mods = mods, inverted = ev.wheel.direction == .FLIPPED}
			if !palette_scroll(v, se) && !overlay_open(v) && !chrome_scroll(v, se) do on_scroll(v, se)
		}
	}
	return true
}

@(private = "file")
update_size :: proc(v: ^Viewer) {
	pw, ph, w, h: i32
	SDL.GetWindowSizeInPixels(v.window, &pw, &ph)
	SDL.GetWindowSize(v.window, &w, &h)
	v.pix_w, v.pix_h = f32(max(pw, 1)), f32(max(ph, 1))
	v.pts_w, v.pts_h = f32(max(w, 1)), f32(max(h, 1))
}

set_title :: proc(v: ^Viewer) {
	if v.n == 0 {
		SDL.SetWindowTitle(v.window, "pixe — no images")
		return
	}
	// A folder tile selected in the folder view.
	if b := &v.grid.browse; v.mode == .Grid && browsing(v) && b.sel >= 0 {
		f := b.folders[b.sel]
		SDL.SetWindowTitle(v.window, fmt.ctprintf("pixe — %s — %d photo%s", f.dir, f.count, "" if f.count == 1 else "s"))
		return
	}
	path, _ := source_of(v, id_at(v, v.cur), context.temp_allocator)
	total := fmt.tprint(v.n) if !v.scanning else "…"
	SDL.SetWindowTitle(v.window, fmt.ctprintf("pixe — %d/%s%s — %s", v.cur + 1, total, zoom_label(v), path))
}

// ---- image list and texture window ----

// Until the scan is done, the only known image is the single file argument.
id_at :: proc(v: ^Viewer, pos: int) -> int {
	return v.scan.start_id if v.scanning else int(v.list.order[pos])
}

// -1 for a photo moved to the trash.
pos_of :: proc(v: ^Viewer, id: int) -> int {
	if v.scanning do return 0
	p := v.list.pos[id]
	return -1 if p == library.REMOVED else int(p)
}

path_of :: proc(v: ^Viewer, id: int, allocator := context.allocator) -> string {
	return strings.clone(v.start_path, allocator) if v.scanning else library.path(v.list, id, allocator)
}

// Whether an entry is a RAW+JPEG pair, which the switch applies to.
is_pair :: proc(v: ^Viewer, id: int) -> bool {
	return !v.scanning && v.list.entries[id].twin != ""
}

// Whether image mode shows an entry by its RAW file: a pair as the switch
// says, any other entry by what it is.
wants_raw :: proc(v: ^Viewer, id: int) -> bool {
	if v.scanning do return library.is_raw(v.start_path)
	e := v.list.entries[id]
	if e.twin != "" do return v.raw_mode
	return library.is_raw(e.name)
}

// The file image mode shows for an entry (see wants_raw).
source_of :: proc(v: ^Viewer, id: int, allocator := context.allocator) -> (path: string, raw: bool) {
	raw = wants_raw(v, id)
	return file_of(v, id, raw, allocator), raw
}

// An entry's RAW or JPEG file; its own file when it isn't a pair.
file_of :: proc(v: ^Viewer, id: int, raw: bool, allocator := context.allocator) -> string {
	if v.scanning do return strings.clone(v.start_path, allocator)
	e := v.list.entries[id]
	name := e.name
	if e.twin != "" && library.is_raw(e.name) != raw do name = e.twin
	return library.join(v.list.dirs[e.dir], name, allocator)
}

// Flips the JPEG | RAW switch. Slots showing the other file stay up until
// their replacements arrive.
set_raw_mode :: proc(v: ^Viewer, raw: bool) {
	if raw == v.raw_mode do return
	v.raw_mode = raw
	v.dirty = true
	set_title(v)
	refresh_neighbors(v)
	request_full_size(v) // a lone RAW develops in RAW mode
}

@(private = "file")
wrap :: proc(v: ^Viewer, i: int) -> int {
	return ((i % v.n) + v.n) % v.n
}

// Signed circular distance from the current position.
rel :: proc(v: ^Viewer, pos: int) -> int {
	d := wrap(v, pos - v.cur)
	return d - v.n if d > v.n / 2 else d
}

@(private = "file")
aspect_of :: proc(v: ^Viewer, pos: int) -> f32 {
	id := id_at(v, pos)
	if s, ok := v.slots[id]; ok do return slot_aspect(s)
	if t, ok := v.grid.thumbs[id]; ok && t.tex.handle != nil do return t.aspect // drawn in its place
	if a := known_aspect(v, id); a > 0 do return a
	return 1
}

@(private = "file")
go :: proc(v: ^Viewer, dir: int) {
	v.cur = wrap(v, v.cur + dir)
	watchdog_input(&v.watchdog, {kind = .Go, pos = v.cur})
	view_reset(v)
	// Opacity goes by slot (center opaque, sides faded), so finish the fade
	// when images change slots; otherwise they'd jump between the two.
	if v.strip_visible do v.side_fade = 1
	refresh_neighbors(v)
	set_title(v)
}

refresh_neighbors :: proc(v: ^Viewer) {
	if v.n == 0 do return
	loader_set_center(&v.loader, v.cur, v.n, KEEP_RADIUS)
	loader_set_center(&v.heic_loader, v.cur, v.n, KEEP_RADIUS)
	for r in v.opts.remotes do remote.set_preview_center((^remote.Conn)(r), v.cur, v.n, KEEP_RADIUS)
	headers_set_center(&v.headers, id_at(v, v.cur))
	request_placeholders(v)
	for d in PREFETCH_ORDER {
		pos := wrap(v, v.cur + d)
		id := id_at(v, pos)
		// A slot showing the other file of a pair stays until this arrives.
		want := wants_raw(v, id)
		if s, ok := v.slots[id]; ok && s.raw == want do continue
		if r, ok := v.requested[id]; ok && r == want do continue
		v.requested[id] = want
		// Before the scan ends, positions aren't final: the image's place in
		// the sorted list may be far from 0, and the job mustn't be dropped.
		path, raw := source_of(v, id)
		// While scanning there's no list yet (one local file is open).
		if r := library.remote_of(v.list, id) if !v.scanning else nil; r != nil {
			// Made on the host at screen size (#57).
			remote.request_preview((^remote.Conn)(r), id, pos, v.display_px, raw, path)
			delete(path)
			continue
		}
		loader_request(image_loader(v, path), path, id, -1 if v.scanning else pos, v.display_px, raw = raw)
	}
	far := make([dynamic]int, context.temp_allocator)
	for id in v.slots do if abs(rel(v, pos_of(v, id))) > KEEP_RADIUS do append(&far, id)
	for k in far {
		_, s := delete_key(&v.slots, k)
		slot_destroy(v, &s)
	}
	drop_far_full_size(v)
}

// The loader for decoding a file to show in image mode.
image_loader :: proc(v: ^Viewer, path: string) -> ^Loader {
	return &v.heic_loader if library.is_heic(path) else &v.loader
}

// Loads the disk cache's thumbnails around the current image, which
// draw_image shows until the images are decoded. They take a few ms each, so
// they reach further than the decodes do. An image without one isn't given
// one here: that takes as long as the decode it would stand in for.
@(private = "file")
request_placeholders :: proc(v: ^Viewer) {
	if v.cache == nil || v.scanning do return
	g := &v.grid
	g.tick += 1
	px := int(f32(v.cache.opts.thumb_px) * THUMB_OVERSAMPLE)
	for i in 0 ..= 2 * PLACEHOLDER_RADIUS {
		d := (i + 1) / 2 if i % 2 == 1 else -i / 2 // nearest first
		id := id_at(v, wrap(v, v.cur + d))
		if t, ok := &g.thumbs[id]; ok {
			t.seen = g.tick
			continue
		}
		if id in g.requested do continue
		if _, _, cached := cache.thumb_lookup(v.cache, id, context.temp_allocator); !cached do continue
		g.requested[id] = px
		loader_request(&v.thumb_loader, path_of(v, id), id, -1, px, thumb = true, disk = true, cache_only = .Retry)
	}
}

@(private = "file")
process_results :: proc(v: ^Viewer) {
	loader_drain(&v.loader, &v.results)
	loader_drain(&v.thumb_loader, &v.results)
	loader_drain(&v.heic_loader, &v.results)
	budget := UPLOAD_BUDGET
	skipped := false
	defer if skipped && v.mode == .Image do refresh_neighbors(v) // re-request any we came back to
	for budget > 0 && len(v.results) > 0 {
		r := pop_front(&v.results)
		defer result_destroy(&v.loader, &r)
		// Asked for before its photo went to the trash.
		if pos_of(v, r.id) < 0 do continue
		if r.thumb {
			if r.skipped do skipped = true // asked for by the grid, now wanted as a placeholder
			if add_thumb(v, &r) do budget -= 1
			continue
		}
		if r.full {
			if add_full_size(v, &r) do budget -= THUMB_COST_IMAGE
			continue
		}
		if req, ok := v.requested[r.id]; ok && req == r.raw do delete_key(&v.requested, r.id)

		if r.skipped do skipped = true
		if r.skipped || abs(rel(v, pos_of(v, r.id))) > KEEP_RADIUS do continue
		// The switch moved since it was asked for; the other file is on its way.
		if r.raw != wants_raw(v, r.id) do continue
		// Known sizes keep their shape in the strip; failed slots aren't retried.
		aspect := f32(r.src_w) / f32(r.src_h) if r.src_w > 0 && r.src_h > 0 else 1
		if gfx.swaps_axes(r.orientation) do aspect = 1 / aspect
		if r.src_w > 0 do set_aspect(v, r.id, aspect)
		// Once per image, though its slot may be dropped and decoded again.
		if r.warning != "" && !(r.id in v.warned) {
			v.warned[r.id] = true
			log.warnf("%s: %s", file_of(v, r.id, r.raw, context.temp_allocator), r.warning)
		}
		// Replaces a slot showing the other file of a pair.
		if old, ok := &v.slots[r.id]; ok do slot_destroy(v, old)
		if r.err != .None {
			log.warnf("%s: %s %s", file_of(v, r.id, r.raw, context.temp_allocator), decode.error_message(r.err), r.detail)
			v.slots[r.id] = {aspect = aspect, raw = r.raw, err = r.err, detail = r.detail, exif = r.exif, has_exif = r.has_exif}
			r.detail = ""
			v.dirty = true
			continue
		}
		t0 := time.tick_now()
		tex, ok := gfx.texture_from_staging(&v.r, &r.staging)
		if !ok {
			v.slots[r.id] = {aspect = aspect, raw = r.raw, err = .Gpu_Memory, exif = r.exif, has_exif = r.has_exif}
			v.dirty = true
			continue
		}
		v.slots[r.id] = {tex = tex, aspect = aspect, orientation = r.orientation, transform = r.transform, src_w = r.src_w, src_h = r.src_h, raw = r.raw, exif = r.exif, has_exif = r.has_exif}
		budget -= THUMB_COST_IMAGE
		if r.id == id_at(v, v.cur) {
			view_content_changed(v) // the other file of a pair may differ in shape
			request_full_size(v) // zoomed in before it arrived, or a RAW to develop
		}
		v.dirty = true
		if v.opts.stats {
			fmt.eprintfln("decode %6.1f ms  upload %5.1f ms  %dx%d  [%+d] %s",
				r.decode_ms, time.duration_milliseconds(time.tick_since(t0)),
				r.w, r.h, rel(v, pos_of(v, r.id)), file_of(v, r.id, r.raw, context.temp_allocator))
		}
	}
}

// Swaps in a full-size texture asked for by request_full_size. Returns true
// when it uploaded one.
@(private = "file")
add_full_size :: proc(v: ^Viewer, r: ^Decode_Result) -> bool {
	s, ok := &v.slots[r.id]
	// The slot may have been dropped and made again since the request, or
	// replaced by the other file of its pair.
	// Requests are always for the file the slot shows (request_full_size).
	if !ok || s.full != .Requested || s.raw != r.raw || s.developing != r.develop do return false
	// A RAW's full-size preview stays up while it is developed.
	had := s.full_tex.handle != nil
	if r.skipped || abs(rel(v, pos_of(v, r.id))) > FULL_RADIUS {
		s.full = .Done if had else .None
		s.developing = false
		return false
	}
	what := "developing" if r.develop else "at full size"
	if r.err != .None {
		log.warnf("%s %s: %s %s", file_of(v, r.id, r.raw, context.temp_allocator), what, decode.error_message(r.err), r.detail)
		s.full = .Failed
		v.dirty = true
		return false
	}
	t0 := time.tick_now()
	tex, tok := gfx.texture_from_staging(&v.r, &r.staging)
	if !tok {
		s.full = .Failed
		v.dirty = true
		return false
	}
	gfx.texture_destroy(&v.r, &s.full_tex)
	s.full_tex = tex
	s.full = .Done
	s.developed, s.developing = r.develop, false
	if r.develop {
		s.adjust = r.adjust
		s.full_orientation = r.orientation
		s.full_aspect = f32(r.w) / f32(r.h)
		s.full_w, s.full_h = r.w, r.h
	} else {
		s.full_orientation, s.full_aspect = s.orientation, s.aspect
		s.full_w, s.full_h = r.src_w, r.src_h
	}
	if r.id == id_at(v, v.cur) {
		view_content_changed(v)
		request_full_size(v) // the adjustments changed while it was developed
	}
	v.dirty = true
	if v.opts.stats {
		fmt.eprintfln("decode %6.1f ms  upload %5.1f ms  %dx%d  [%+d] %s %s",
			r.decode_ms, time.duration_milliseconds(time.tick_since(t0)),
			r.w, r.h, rel(v, pos_of(v, r.id)), what, file_of(v, r.id, r.raw, context.temp_allocator))
	}
	return true
}

// ---- strip geometry (NDC) ----

@(private = "file")
ndc_width :: proc(v: ^Viewer, aspect: f32) -> f32 {
	va := v.pix_w / v.pix_h
	return 2 if aspect > va else 2 * aspect / va
}

@(private = "file")
slot_distance :: proc(v: ^Viewer, left, right: f32) -> f32 {
	gap := v.opts.strip_gap * 2 / v.pts_w
	return ndc_width(v, left) / 2 + gap + ndc_width(v, right) / 2
}

// Moves the current index while the strip has scrolled past the midpoint
// to a neighbor, keeping the picture where it is on screen. The midpoint is
// the same point seen from either side, so this can't flip back and forth;
// the step cap is a backstop so a bad offset can't freeze the app.
@(private = "file")
cross_boundaries :: proc(v: ^Viewer) {
	if v.n < 2 do return
	for _ in 0 ..< 64 {
		if v.offset > 0 {
			d := slot_distance(v, aspect_of(v, wrap(v, v.cur - 1)), aspect_of(v, v.cur))
			if v.offset <= d / 2 do return
			go(v, -1)
			v.offset -= d
		} else if v.offset < 0 {
			d := slot_distance(v, aspect_of(v, v.cur), aspect_of(v, wrap(v, v.cur + 1)))
			if -v.offset <= d / 2 do return
			go(v, 1)
			v.offset += d
		} else {
			return
		}
	}
}

// When momentum runs out, a neighbor more than 40% of the way in wins, so a
// slow flick that nearly made it doesn't spring back. One step at most, as
// in Renderer.snapToNearestIfClose: a loop would bounce between the two
// images, since 40% from one side is 60% from the other.
@(private = "file")
snap_to_nearest :: proc(v: ^Viewer) {
	if v.n < 2 do return
	if v.offset > 0 {
		d := slot_distance(v, aspect_of(v, wrap(v, v.cur - 1)), aspect_of(v, v.cur))
		if v.offset > d * 0.4 {
			go(v, -1)
			v.offset -= d
		}
	} else if v.offset < 0 {
		d := slot_distance(v, aspect_of(v, v.cur), aspect_of(v, wrap(v, v.cur + 1)))
		if -v.offset > d * 0.4 {
			go(v, 1)
			v.offset += d
		}
	}
}

// ---- gestures ----

// The wheel scrolls the content: the image itself when it is larger than the
// window, otherwise the list of images. Cmd (or Ctrl) + scroll zooms.
@(private = "file")
on_scroll :: proc(v: ^Viewer, se: platform.Scroll_Event) {
	watchdog_input(&v.watchdog, {kind = .Scroll, x = se.dx, y = se.dy, phase = se.phase, momentum = se.momentum, mods = se.mods, precise = se.precise})
	if v.mode == .Grid {
		grid_scroll(v, se)
		return
	}
	zoom_mod := se.mods & {.Cmd, .Ctrl} != {}
	if se.phase == .None && se.momentum == .None {
		// Notched wheel, or a precise device that reports no phases.
		pan := can_pan(v)
		if zoom_mod {
			zoom_scroll(v, se)
		} else if pan.x || pan.y {
			pan_wheel(v, se)
		} else if !se.precise && se.dy != 0 {
			navigate(v, 1 if se.dy < 0 else -1)
		}
		return
	}
	// The OS momentum stream carries a pan on; the swipe runs its own momentum.
	if se.momentum != .None {
		if v.gesture == .Pan do pan_by(v, {se.dx, se.dy} * (v.pix_w / v.pts_w))
		return
	}

	if se.phase == .Began {
		switch {
		case zoom_mod:
			v.gesture = .Zoom
		case can_pan(v) != {false, false}:
			v.gesture = .Pan
		case v.n > 1:
			// Rotated, or zoomed out below fit: nothing to pan, so swipe as
			// at fit. Navigating would reset the view anyway.
			if view_transformed(v) {
				view_reset(v)
				set_title(v)
			}
			v.gesture = .Swipe
			begin_swipe(v)
		case:
			v.gesture = .None
		}
	}
	switch v.gesture {
	case .None:
		return
	case .Zoom:
		if se.phase == .Began || se.phase == .Changed do zoom_scroll(v, se)
		return
	case .Pan:
		pan_by(v, {se.dx, se.dy} * (v.pix_w / v.pts_w))
		return
	case .Swipe:
	}
	if v.state != .Tracking do return

	switch se.phase {
	case .Ended, .Cancelled:
		if se.phase == .Ended && v.locked && v.horizontal {
			end_swipe(v, anim.tracker_velocity(&v.tracker, se.time))
		} else {
			cancel_swipe(v)
		}
	case .Began, .Changed:
		dx := se.dx / v.pts_w * 2
		dy := se.dy / v.pts_h * 2
		if !v.locked {
			v.acc_x += abs(dx)
			v.acc_y += abs(dy)
			if v.acc_x + v.acc_y > 0.005 {
				v.locked = true
				v.horizontal = v.acc_x > v.acc_y * 1.2
				if !v.horizontal {
					cancel_swipe(v)
					return
				}
			}
		}
		if v.locked && v.horizontal {
			anim.tracker_add(&v.tracker, se.time, dx)
			v.offset += dx
			cross_boundaries(v)
			v.dirty = true
		}
	case .None:
	}
}

@(private = "file")
begin_swipe :: proc(v: ^Viewer) {
	// A settle in flight keeps its offset, so the strip can be caught mid-flight.
	v.state = .Tracking
	v.velocity = 0
	v.strip_visible = true
	v.acc_x, v.acc_y = 0, 0
	v.locked, v.horizontal = false, false
	anim.tracker_reset(&v.tracker)
}

@(private = "file")
end_swipe :: proc(v: ^Viewer, velocity: f32) {
	if abs(v.offset) < 0.001 && abs(velocity) < 0.1 {
		stop_strip(v)
		return
	}
	// Fast flicks carry through several images; slow releases snap to the nearest.
	v.velocity = velocity
	v.state = .Momentum
}

// Ends the gestures in progress, whose end events won't come here: focus
// moved away, or the palette takes the input.
cancel_gestures :: proc(v: ^Viewer) {
	if v.state == .Tracking do cancel_swipe(v)
	v.gesture = .None
	if v.view.pinching do pinch_end(v)
	v.view.dragging = false
	v.grid.tracking = false
	chrome_release(v)
	scrub_release(v)
}

@(private = "file")
cancel_swipe :: proc(v: ^Viewer) {
	v.velocity = 0
	if abs(v.offset) > 0.0005 do v.state = .Settling
	else do stop_strip(v)
}

stop_strip :: proc(v: ^Viewer) {
	v.state = .Idle
	v.offset, v.velocity = 0, 0
	v.strip_visible = false
	v.dirty = true
	request_full_size(v)
}

// Keyboard and wheel steps: switch now, then let the spring slide the new
// image in from where it sat in the strip.
navigate :: proc(v: ^Viewer, dir: int) {
	if v.n < 2 || v.state == .Tracking do return
	if v.state == .Momentum do v.velocity = 0
	v.strip_visible = true // before go(), so the image we leave stays opaque
	// Offset is capped at one slot so key repeat can't outrun the drawn slots.
	if dir > 0 {
		d := slot_distance(v, aspect_of(v, v.cur), aspect_of(v, wrap(v, v.cur + 1)))
		go(v, 1)
		v.offset = min(v.offset + d, d)
	} else {
		d := slot_distance(v, aspect_of(v, wrap(v, v.cur - 1)), aspect_of(v, v.cur))
		go(v, -1)
		v.offset = max(v.offset - d, -d)
	}
	v.state = .Settling
}

@(private = "file")
update_strip :: proc(v: ^Viewer, dt: f32) {
	#partial switch v.state {
	case .Momentum:
		v.offset += v.velocity * dt
		v.velocity = anim.friction(v.velocity, dt)
		cross_boundaries(v)
		if abs(v.velocity) < 0.5 {
			v.state = .Settling // one way: never back to momentum
			snap_to_nearest(v)
		}
	case .Settling:
		anim.spring_step(&v.offset, &v.velocity, dt)
		if abs(v.offset) < 0.0005 && abs(v.velocity) < 0.05 do stop_strip(v)
	}
	// Neighbors peeking in beside a narrow image fade instead of popping.
	if v.strip_visible {
		v.side_fade = min(1, v.side_fade + dt / SIDE_FADE_IN)
	} else {
		v.side_fade = max(0, v.side_fade - dt / SIDE_FADE_OUT)
	}
}

// ---- drawing ----

@(private = "file")
render :: proc(v: ^Viewer) {
	if v.n == 0 {
		render_scan_screen(v)
		return
	}
	if v.mode == .Grid {
		render_grid(v)
		return
	}
	draws: [2 * STRIP_SLOTS + 1]Draw
	nd := strip_layout(v, &draws)
	// Card text goes into the atlas before the pass starts.
	for d in draws[:nd] do layout_failure(v, d)
	layout_chrome(v)
	layout_menu(v)
	layout_trash_dialog(v)
	layout_palette(v)
	ui.flush(&v.text, &v.r)

	defer gfx.frame_end(&v.r)
	if !gfx.frame_begin(&v.r, CLEAR_COLOR) {
		ui.discard(&v.text)
		return
	}
	for d in draws[:nd] do draw_image(v, d)
	ui.render(&v.text, &v.r, v.pix_w, v.pix_h)
}

// Which images are on screen, and where.
@(private = "file")
strip_layout :: proc(v: ^Viewer, out: ^[2 * STRIP_SLOTS + 1]Draw) -> int {
	if (!v.strip_visible && v.side_fade == 0) || v.n < 2 || view_transformed(v) {
		out[0] = {v.cur, 0, 1}
		return 1
	}

	N :: STRIP_SLOTS
	widths, centers: [2 * N + 1]f32
	for r in -N ..= N do widths[r + N] = ndc_width(v, aspect_of(v, wrap(v, v.cur + r)))
	gap := v.opts.strip_gap * 2 / v.pts_w
	centers[N] = v.offset
	for r in 1 ..= N {
		centers[N + r] = centers[N + r - 1] + widths[N + r - 1] / 2 + gap + widths[N + r] / 2
		centers[N - r] = centers[N - r + 1] - widths[N - r + 1] / 2 - gap - widths[N - r] / 2
	}
	// With few images the same index lands on both sides. Draw each index
	// once, at its visible slot nearest the center, preferring the side the
	// strip is moving to reveal.
	drawn: [2 * N + 1]int
	ndrawn := 0
	t := v.side_fade
	fade := t * t * (3 - 2 * t) // smoothstep
	side := -1 if v.offset > 0 else 1
	order: [2 * N + 1]int
	for k in 1 ..= N do order[2 * k - 1], order[2 * k] = side * k, -side * k
	outer: for r in order {
		c, w := centers[r + N], widths[r + N]
		if c + w / 2 < -1 || c - w / 2 > 1 do continue
		i := wrap(v, v.cur + r)
		for d in drawn[:ndrawn] do if d == i do continue outer
		drawn[ndrawn] = i
		out[ndrawn] = {i, c, 1 if r == 0 else fade}
		ndrawn += 1
	}
	return ndrawn
}

@(private = "file")
render_scan_screen :: proc(v: ^Viewer) {
	p := library.scan_progress(&v.scan)
	if p.done || p.seconds >= SCAN_SCREEN_DELAY {
		layout_scan_screen(&v.text, p, v.pix_w, v.pix_h, v.pix_w / v.pts_w)
	}
	layout_palette(v)
	ui.flush(&v.text, &v.r)
	defer gfx.frame_end(&v.r)
	if !gfx.frame_begin(&v.r, CLEAR_COLOR) {
		ui.discard(&v.text)
		return
	}
	ui.render(&v.text, &v.r, v.pix_w, v.pix_h)
}

@(private = "file")
draw_image :: proc(v: ^Viewer, d: Draw) {
	s, ok := v.slots[id_at(v, d.pos)]
	if !ok {
		// Not decoded yet: its thumbnail, if there is one.
		t := v.grid.thumbs[id_at(v, d.pos)]
		s = {tex = t.tex, orientation = t.orientation, transform = t.transform, aspect = t.aspect}
	}
	if s.tex.handle == nil || d.opacity <= 0 do return
	rect, uv := image_quad(v, s, d.pos, d.x)
	tex, _, xf := slot_texture(s)
	if t, playing := gif_player_texture(v, id_at(v, d.pos)); playing do tex, xf = t, nil // frames are sRGB
	gfx.draw_quad(&v.r, tex, rect, d.opacity, uv, xf)
}

// A card in place of an image that couldn't be shown: what went wrong, the
// decoder's own message, and the file name.
@(private = "file")
layout_failure :: proc(v: ^Viewer, d: Draw) {
	s, ok := v.slots[id_at(v, d.pos)]
	if !ok || s.err == .None || d.opacity <= 0 do return
	scale := v.pix_w / v.pts_w
	pt :: proc(x, scale: f32) -> f32 {return math.round(x * scale)}
	fade :: proc(c: ui.Color, o: f32) -> ui.Color {return {c.r, c.g, c.b, c.a * o}}

	cx := (d.x + 1) / 2 * v.pix_w
	slot_w := ndc_width(v, s.aspect) / 2 * v.pix_w
	// At least wide enough to read, even for a sliver of a panorama; the
	// card may then reach into the gaps beside its slot.
	w := clamp(slot_w, pt(320, scale), pt(560, scale))
	pad := pt(24, scale)
	inner := w - 2 * pad
	name := filepath.base(file_of(v, id_at(v, d.pos), s.raw, context.temp_allocator))

	lines: [4]struct {
		s:     string,
		size:  f32,
		color: ui.Color,
	}
	n := 0
	title, reason := pt(20, scale), pt(16, scale)
	lines[n] = {ui.fit_right(&v.text, "Can't show this image", title, inner), title, ui.FG}; n += 1
	lines[n] = {ui.fit_right(&v.text, decode.error_message(s.err), reason, inner), reason, ui.DIM}; n += 1
	if s.detail != "" {
		sz := pt(14, scale)
		lines[n] = {ui.fit_right(&v.text, s.detail, sz, inner), sz, ui.DIM}; n += 1
	}
	sz := pt(14, scale)
	lines[n] = {ui.fit_left(&v.text, name, sz, inner), sz, ui.DIM}; n += 1

	gap := pt(8, scale)
	h := 2 * pad + gap * f32(n - 1)
	for l in lines[:n] do h += ui.line_height(&v.text, l.size)
	y := math.round(v.pix_h / 2 - h / 2)
	ui.rect(&v.text, cx - w / 2, y, cx + w / 2, y + h, fade(ui.TRACK, d.opacity))
	y += pad
	for l in lines[:n] {
		ui.text(&v.text, math.round(cx), y, l.s, l.size, fade(l.color, d.opacity), .Center)
		y += ui.line_height(&v.text, l.size) + gap
	}
}

// With --stats, reports frame pacing for each animation: frames that took
// longer than 1.5 refresh intervals count as slow.
@(private = "file")
track_frame :: proc(v: ^Viewer, animating: bool) {
	if !v.opts.stats do return
	now := time.tick_now()
	if animating {
		if v.stats.frames > 0 {
			ms := time.duration_milliseconds(time.tick_diff(v.stats.prev, now))
			v.stats.worst_ms = max(v.stats.worst_ms, ms)
			if ms > 1500 / f64(v.refresh_hz) do v.stats.slow += 1
		}
		v.stats.frames += 1
		v.stats.prev = now
	} else if v.stats.frames > 0 {
		fmt.eprintfln("animation: %d frames, %d slow, worst %.1f ms (%.0f Hz)",
			v.stats.frames, v.stats.slow, v.stats.worst_ms, v.refresh_hz)
		v.stats = {}
	}
}
