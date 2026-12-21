package main

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "clay"
import "gfx"
import "library"
import "platform"
import "remote"
import "ui"
import SDL "vendor:sdl3"

// Move to Trash and Delete Permanently ask first, in a dialog laid out with
// Clay: the photo as it is shown, its name and folder, and Cancel and Move
// to Trash (or Delete) buttons. Return or the red button goes ahead; Esc,
// Cancel or a click outside keeps it. While open it takes all input, like
// the palette. A RAW+JPEG pair goes together, since one tile stands for both.
//
// The files go on a thread of their own, one photo at a time: a photo on
// another machine goes to that host's freedesktop.org Trash, or is deleted
// there, through pixe-remote, which can take a while over a slow link. The
// photo leaves the list when the thread is done.
//
// Sizes are points.

TRASH_W :: 440
TRASH_PAD :: 20
TRASH_IMAGE_H :: 280 // at most; less in a short window
TRASH_BUTTON_H :: 32
TRASH_TEXT :: 14
TRASH_RED :: clay.Color{0.84, 0.26, 0.23, 1}
TRASH_RED_HOVER :: clay.Color{0.92, 0.33, 0.29, 1}
TRASH_BUTTON :: clay.Color{1, 1, 1, 0.1}
TRASH_BUTTON_HOVER :: clay.Color{1, 1, 1, 0.16}

Trash_Dialog :: struct {
	layer:     ui.Layer,
	open:      bool,
	pos:       int, // the photo it asks about
	id:        int,
	permanent: bool, // Delete Permanently rather than Move to Trash
	job:       ^Trash_Job, // running
	worker:    ^thread.Thread,
	pointer:   [2]f32,
	hover:     enum u8 {
		None,
		Cancel,
		Trash,
	},
}

trash_dialog_init :: proc(v: ^Viewer) -> bool {
	return ui.layer_init(&v.trash.layer, &v.text)
}

// After the remote sessions stop, which ends an ssh the job waits on.
trash_dialog_destroy :: proc(v: ^Viewer) {
	d := &v.trash
	if d.job != nil {
		thread.join(d.worker)
		thread.destroy(d.worker)
		job_free(d.job)
	}
	ui.layer_destroy(&d.layer)
}

Trash_Job :: struct {
	id:        int,
	permanent: bool,
	conn:      ^remote.Conn, // the photo's host, or nil for one on this machine
	paths:     [2]string, // the photo's file, then the other of a pair or ""; owned
	errs:      [2]string, // why each one stays; owned
	wake_type: u32,
	done:      bool, // atomic; the main thread takes over once set
}

// Asks whether to move the photo at position p to the trash, or with
// `permanent` to delete it.
trash_ask :: proc(v: ^Viewer, p: int, permanent := false) {
	d := &v.trash
	d.open, d.pos, d.id, d.permanent, d.hover = true, p, id_at(v, p), permanent, .None
	cancel_gestures(v)
	chrome_leave(v)
	grid_leave(v)
	v.dirty = true
}

@(private = "file")
close :: proc(v: ^Viewer) {
	v.trash.open = false
	v.dirty = true
}

// A key while the dialog is open.
trash_dialog_key :: proc(v: ^Viewer, key: SDL.KeyboardEvent) {
	#partial switch key.scancode {
	case .ESCAPE:
		close(v)
	case .RETURN, .KP_ENTER:
		if !key.repeat do confirm(v)
	}
	// Its repeats stay with it, as with the palette.
	if !v.trash.open do v.palette.closed_by = key.scancode
}

trash_dialog_motion :: proc(v: ^Viewer, x, y: f32) {
	d := &v.trash
	d.pointer = {x, y}
	if h := button_at(v, false); h != d.hover {
		d.hover = h
		v.dirty = true
	}
}

trash_dialog_click :: proc(v: ^Viewer, x, y: f32, button: u8) {
	d := &v.trash
	d.pointer = {x, y}
	if button != SDL.BUTTON_LEFT do return
	switch button_at(v, true) {
	case .Trash:
		confirm(v)
	case .Cancel:
		close(v)
	case .None:
		if !clay.PointerOver(clay.ID("trash")) do close(v)
	}
}

// The button under the pointer in the last layout.
@(private = "file")
button_at :: proc(v: ^Viewer, down: bool) -> type_of(v.trash.hover) {
	d := &v.trash
	ui.layer_pointer(&d.layer, d.pointer, down)
	if clay.PointerOver(clay.ID("trash_yes")) do return .Trash
	if clay.PointerOver(clay.ID("trash_no")) do return .Cancel
	return .None
}

// Starts moving the photo, and then the other file of a pair, to the trash.
@(private = "file")
confirm :: proc(v: ^Viewer) {
	d := &v.trash
	close(v)
	if d.job != nil || d.pos >= v.n || id_at(v, d.pos) != d.id do return
	e := v.list.entries[d.id]
	dir := v.list.dirs[e.dir]
	job := new(Trash_Job)
	job^ = {id = d.id, permanent = d.permanent, conn = (^remote.Conn)(library.remote_of(v.list, d.id)), wake_type = v.loader.wake_type}
	for name, i in ([2]string{e.name, e.twin}) do if name != "" do job.paths[i] = library.join(dir, name)
	d.job = job
	d.worker = thread.create_and_start_with_poly_data(job, trash_worker)
}

// The photo leaves the list once its own file is gone, whatever happens to
// the other; if its own file stays, so does the other.
@(private = "file")
trash_worker :: proc(job: ^Trash_Job) {
	defer {
		sync.atomic_store(&job.done, true)
		if job.wake_type != 0 {
			ev: SDL.Event
			ev.type = SDL.EventType(job.wake_type)
			_ = SDL.PushEvent(&ev)
		}
	}
	for path, i in job.paths {
		if path == "" do continue
		switch {
		case job.conn != nil:
			job.errs[i] = strings.clone(remote.remove(job.conn, path, job.permanent))
		case job.permanent:
			if err := os.remove(path); err != nil do job.errs[i] = strings.clone(os.error_string(err))
		case:
			job.errs[i] = platform.trash(path)
		}
		if job.errs[i] != "" do break
	}
}

// Called each loop: takes the photo out once the job is done.
trash_poll :: proc(v: ^Viewer) {
	d := &v.trash
	job := d.job
	if job == nil || !sync.atomic_load(&job.done) do return
	thread.join(d.worker)
	thread.destroy(d.worker)
	d.job, d.worker = nil, nil
	defer job_free(job)
	if job.errs[0] == "" {
		if p := pos_of(v, job.id); p >= 0 {
			// The menu's cell would be another photo's once this one is gone.
			menu_close(v)
			remove_photo(v, p)
		}
	}
	for err, i in job.errs {
		if err == "" do continue
		name := v.list.entries[job.id].name if i == 0 else v.list.entries[job.id].twin
		log.errorf("%s: can't %s: %s", job.paths[i], "delete" if job.permanent else "move to the trash", err)
		title: cstring = "Can't delete" if job.permanent else "Can't move to Trash"
		what := "deleted" if job.permanent else "moved to the Trash"
		msg := fmt.tprintf("“%s” wasn't %s: %s", name, what, err)
		_ = SDL.ShowSimpleMessageBox({.ERROR}, title, strings.clone_to_cstring(msg, context.temp_allocator), v.window)
		break
	}
}

@(private = "file")
job_free :: proc(job: ^Trash_Job) {
	for p in job.paths do delete(p)
	for e in job.errs do delete(e)
	free(job)
}

// What the photo shows now: image mode's texture, else its thumbnail, as
// turned in image mode. Its aspect is upright.
@(private = "file")
shown_image :: proc(v: ^Viewer, id: int) -> (img: ui.Image, aspect: f32, ok: bool) {
	tex: gfx.Texture
	orientation := 0
	turns := v.view.turns if v.mode == .Image && id == id_at(v, v.cur) else 0
	if s, has := v.slots[id]; has {
		tex, orientation, img.xf = slot_texture(s)
	}
	if tex.handle == nil {
		t, has := v.grid.thumbs[id]
		if !has || t.tex.handle == nil do return {}, 0, false
		tex, orientation, img.xf = t.tex, t.orientation, t.transform
	}
	img.tex = tex
	img.uv = gfx.uv_oriented(orientation, turns)
	w, h := f32(tex.w), f32(tex.h)
	if gfx.swaps_axes(orientation) do w, h = h, w
	if turns & 1 == 1 do w, h = h, w
	return img, w / h, true
}

// Lays out the dialog over everything but the palette.
layout_trash_dialog :: proc(v: ^Viewer) {
	d := &v.trash
	if !d.open do return
	scale := v.pix_w / v.pts_w
	width := min(TRASH_W, v.pts_w - 32)
	room := width - 2 * TRASH_PAD
	e := v.list.entries[d.id]

	// The photo, fitted into the room there is.
	img, aspect, has_image := shown_image(v, d.id)
	if !has_image do aspect = 4.0 / 3
	max_h := min(TRASH_IMAGE_H, v.pts_h * 0.4)
	img_w := min(room, max_h * aspect)
	img_h := img_w / aspect
	shown := new_clone(img, context.temp_allocator)

	ui.layer_begin(&d.layer, v.pts_w, v.pts_h, scale, d.pointer, false)
	if clay.UI()({
		layout = {sizing = {clay.SizingGrow({}), clay.SizingGrow({})}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = PALETTE_SHADE,
	}) {
		if clay.UI()({
			id = clay.ID("trash"),
			layout = {
				sizing = {width = clay.SizingFixed(width)},
				layoutDirection = .TopToBottom,
				padding = clay.PaddingAll(TRASH_PAD),
				childGap = 12,
			},
			backgroundColor = DRAWER_BG,
			cornerRadius = clay.CornerRadiusAll(12),
			border = {color = CHROME_EDGE, width = clay.BorderOutside(1)},
		}) {
			clay.TextDynamic("Delete Permanently?" if d.permanent else "Move to Trash?", path_text(16, ui.FG, .Semibold))
			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}, childAlignment = {x = .Center}, padding = {top = 4, bottom = 4}}}) {
				if clay.UI()({
					layout = {sizing = {clay.SizingFixed(img_w), clay.SizingFixed(img_h)}},
					backgroundColor = ui.TRACK,
				}) {
					if has_image {
						if clay.UI()({layout = {sizing = {clay.SizingGrow({}), clay.SizingGrow({})}}, image = {imageData = shown}}) {}
					}
				}
			}
			// The name, and the other file of a pair, cut short to fit.
			px :: proc(pt, scale: f32) -> f32 {return math.round(pt * scale)}
			name := ui.fit_right(&v.text, e.name, px(TRASH_TEXT, scale), room * scale, .Medium)
			clay.TextDynamic(name, path_text(TRASH_TEXT, ui.FG))
			if e.twin != "" {
				kind := "RAW" if library.is_raw(e.twin) else "JPEG"
				also := fmt.tprintf("and its %s file %s", kind, e.twin)
				also = ui.fit_right(&v.text, also, px(TRASH_TEXT - 1, scale), room * scale, .Medium)
				clay.TextDynamic(also, path_text(TRASH_TEXT - 1, ui.DIM))
			}
			folder := ui.fit_left(&v.text, v.list.dirs[e.dir], px(TRASH_TEXT - 2, scale), room * scale, .Medium)
			clay.TextDynamic(folder, path_text(TRASH_TEXT - 2, ui.DIM))
			if d.permanent do clay.TextDynamic("This can't be undone.", path_text(TRASH_TEXT - 1, ui.FG))

			if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}, childGap = 8, padding = {top = 8}}}) {
				if clay.UI()({layout = {sizing = {width = clay.SizingGrow({})}}}) {}
				button(v, "trash_no", "Cancel", TRASH_BUTTON_HOVER if d.hover == .Cancel else TRASH_BUTTON)
				button(v, "trash_yes", "Delete" if d.permanent else "Move to Trash", TRASH_RED_HOVER if d.hover == .Trash else TRASH_RED)
			}
		}
	}
	ui.layer_end(&d.layer)
}

@(private = "file")
button :: proc(v: ^Viewer, id, label: string, bg: clay.Color) {
	if clay.UI()({
		id = clay.ID(id),
		layout = {
			sizing = {height = clay.SizingFixed(TRASH_BUTTON_H)},
			padding = {left = 16, right = 16},
			childAlignment = {y = .Center},
		},
		backgroundColor = bg,
		cornerRadius = clay.CornerRadiusAll(7),
	}) {
		clay.TextDynamic(label, path_text(TRASH_TEXT, ui.FG))
	}
}
