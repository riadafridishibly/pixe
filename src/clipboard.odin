package main

import "base:runtime"
import "core:log"
import "core:strings"
import "core:sync"
import "core:thread"
import "color"
import "decode"
import "gfx"
import SDL "vendor:sdl3"

// Copy image and Copy path. The image is decoded again at full size on its
// own thread (pixe keeps only GPU textures), turned upright and as the user
// turned it, and offered as an uncompressed TIFF with the photo's ICC
// profile: the image type every macOS app reads from the clipboard. SDL
// hands the data over only when another app pastes, so it must stay around
// until the clipboard changes, and pasting stops working once pixe quits.

Copy_Job :: struct {
	path:      string, // owned
	develop:   bool, // a RAW shown developed: develop it again rather than take its preview
	adjust:    decode.Adjustments, // as it was developed
	turns:     int, // the user's quarter turns
	wake_type: u32,
	done:      bool, // atomic; the main thread takes over once set
	tiff:      []u8,
	err:       string, // owned
}

@(private = "file")
Clip :: struct {
	tiff: []u8,
}

// Whether an image copy is running.
copying_image :: proc(v: ^Viewer) -> bool {
	return v.chrome.copy_job != nil
}

// Starts copying the current image. Reports through chrome_copy_done.
copy_image :: proc(v: ^Viewer) {
	if v.n == 0 || v.chrome.copy_job != nil do return
	id := id_at(v, v.cur)
	path, _ := source_of(v, id)
	s, ok := v.slots[id]
	job := new(Copy_Job)
	// As shown, or with the develop settings when its develop hasn't arrived.
	develop := ok && (s.developed || v.adjust != {} && shows_raw(v))
	adjust := s.adjust if s.developed else v.adjust
	job^ = {path = path, develop = develop, adjust = adjust, turns = v.view.turns, wake_type = v.loader.wake_type}
	v.chrome.copy_job = job
	v.dirty = true
	thread.create_and_start_with_poly_data(job, copy_worker, self_cleanup = true)
}

copy_path :: proc(v: ^Viewer) {
	if v.n == 0 do return
	path, _ := source_of(v, id_at(v, v.cur), context.temp_allocator)
	ok := SDL.SetClipboardText(strings.clone_to_cstring(path, context.temp_allocator))
	if !ok do log.warnf("can't copy to the clipboard: %s", SDL.GetError())
	chrome_copy_done(v, .Copy_Path, ok)
}

// Called each loop: hands a finished image to the clipboard.
copy_poll :: proc(v: ^Viewer) {
	job := v.chrome.copy_job
	if job == nil || !sync.atomic_load(&job.done) do return
	v.chrome.copy_job = nil
	defer {
		delete(job.path)
		delete(job.err)
		free(job)
	}
	if job.tiff == nil {
		log.warnf("%s: can't copy the image: %s", job.path, job.err)
		chrome_copy_done(v, .Copy_Image, false)
		return
	}
	clip := new(Clip)
	clip.tiff = job.tiff
	mime := [?]cstring{"image/tiff"}
	if !SDL.SetClipboardData(clip_data, clip_cleanup, clip, raw_data(mime[:]), len(mime)) {
		// SDL has either called clip_cleanup already or keeps it for the next
		// clipboard change, so `clip` is not ours to free.
		log.warnf("can't copy to the clipboard: %s", SDL.GetError())
		chrome_copy_done(v, .Copy_Image, false)
		return
	}
	chrome_copy_done(v, .Copy_Image, true)
}

@(private = "file")
clip_data :: proc "c" (userdata: rawptr, mime_type: cstring, size: ^uint) -> rawptr {
	clip := (^Clip)(userdata)
	size^ = uint(len(clip.tiff))
	return raw_data(clip.tiff)
}

@(private = "file")
clip_cleanup :: proc "c" (userdata: rawptr) {
	context = runtime.default_context()
	clip := (^Clip)(userdata)
	delete(clip.tiff)
	free(clip)
}

@(private = "file")
copy_worker :: proc(job: ^Copy_Job) {
	defer {
		sync.atomic_store(&job.done, true)
		if job.wake_type != 0 {
			ev: SDL.Event
			ev.type = SDL.EventType(job.wake_type)
			_ = SDL.PushEvent(&ev)
		}
	}
	rgba: []u8
	w, h, orientation: int
	icc: []u8
	if job.develop {
		d, err, detail := decode.raw_develop(job.path, adjust = job.adjust)
		defer delete(detail)
		if err != .None {
			job.err = strings.concatenate({decode.error_message(err), " ", detail})
			return
		}
		defer decode.developed_free(&d)
		rgba, w, h, orientation = d.pixels[:d.w * d.h * 4], d.w, d.h, 1 // sRGB, upright
		job.tiff = tiff_encode(rgba, w, h, orientation, job.turns, nil)
		return
	}
	j, err, detail := decode.image_open(job.path, 0)
	defer delete(detail)
	if err != .None {
		job.err = strings.concatenate({decode.error_message(err), " ", detail})
		return
	}
	defer decode.image_close(&j)
	pixels := make([]u8, j.w * j.h * 4)
	defer delete(pixels)
	derr, ddetail := decode.image_decode(&j, pixels)
	defer delete(ddetail)
	if derr != .None {
		job.err = strings.concatenate({decode.error_message(derr), " ", ddetail})
		return
	}
	icc = j.icc
	// The TIFF is RGB, so only an RGB profile can go with it. Anything else
	// (gray) is converted to sRGB here and the TIFF goes without one.
	if len(icc) > 0 && !(len(icc) >= 20 && string(icc[16:20]) == "RGB ") {
		color.to_srgb(color.lookup(icc), pixels)
		icc = nil
	}
	rgba, w, h, orientation = pixels, j.w, j.h, j.orientation
	job.tiff = tiff_encode(rgba, w, h, orientation, job.turns, icc, j.alpha)
}

// An uncompressed RGB TIFF of `rgba` (w x h as stored), shown upright for
// EXIF `orientation` and then turned `turns` quarter turns clockwise, with
// `icc` embedded when given. With `alpha`, RGBA (unassociated alpha).
tiff_encode :: proc(rgba: []u8, w, h, orientation, turns: int, icc: []u8, alpha := false) -> []u8 {
	ow, oh := w, h
	if gfx.swaps_axes(orientation) != (turns & 1 == 1) do ow, oh = h, w

	Entry :: struct {
		tag, type, count, value: int,
	}
	SHORT :: 3
	LONG :: 4
	UNDEFINED :: 7
	spp := 4 if alpha else 3 // samples per pixel
	n_entries := 10 + (1 if alpha else 0) + (1 if len(icc) > 0 else 0)
	ifd_size := 2 + 12 * n_entries + 4
	bits_at := 8 + ifd_size
	icc_at := bits_at + 2 * spp
	pixels_at := (icc_at + len(icc) + 1) &~ 1 // word aligned
	pixel_bytes := ow * oh * spp
	out := make([]u8, pixels_at + pixel_bytes)

	put16 :: proc(b: []u8, at, v: int) {b[at], b[at + 1] = u8(v), u8(v >> 8)}
	put32 :: proc(b: []u8, at, v: int) {put16(b, at, v & 0xFFFF); put16(b, at + 2, v >> 16)}
	copy(out, "II*\x00")
	put32(out, 4, 8)
	// In tag order, as TIFF requires.
	entries := make([dynamic]Entry, 0, n_entries, context.temp_allocator)
	append(
		&entries,
		Entry{256, LONG, 1, ow}, // ImageWidth
		Entry{257, LONG, 1, oh}, // ImageLength
		Entry{258, SHORT, spp, bits_at}, // BitsPerSample, 8 each
		Entry{259, SHORT, 1, 1}, // Compression: none
		Entry{262, SHORT, 1, 2}, // PhotometricInterpretation: RGB
		Entry{273, LONG, 1, pixels_at}, // StripOffsets
		Entry{277, SHORT, 1, spp}, // SamplesPerPixel
		Entry{278, LONG, 1, oh}, // RowsPerStrip: one strip
		Entry{279, LONG, 1, pixel_bytes}, // StripByteCounts
		Entry{284, SHORT, 1, 1}, // PlanarConfiguration: chunky
	)
	if alpha do append(&entries, Entry{338, SHORT, 1, 2}) // ExtraSamples: unassociated alpha
	if len(icc) > 0 do append(&entries, Entry{34675, UNDEFINED, len(icc), icc_at}) // ICC profile
	put16(out, 8, n_entries)
	for e, k in entries {
		at := 10 + 12 * k
		put16(out, at, e.tag)
		put16(out, at + 2, e.type)
		put32(out, at + 4, e.count)
		if e.type == SHORT && e.count == 1 do put16(out, at + 8, e.value)
		else do put32(out, at + 8, e.value)
	}
	put32(out, 10 + 12 * n_entries, 0) // no next IFD
	for k in 0 ..< spp do put16(out, bits_at + 2 * k, 8)
	copy(out[icc_at:], icc)

	// Each output pixel samples the stored pixel the quad shader would.
	uv := gfx.uv_oriented(orientation, turns)
	dst := out[pixels_at:]
	for y in 0 ..< oh {
		cy := (f32(y) + 0.5) / f32(oh)
		row := dst[y * ow * spp:]
		for x in 0 ..< ow {
			cx := (f32(x) + 0.5) / f32(ow)
			u := uv.origin + cx * uv.axis_x + cy * uv.axis_y
			sx := clamp(int(u.x * f32(w)), 0, w - 1)
			sy := clamp(int(u.y * f32(h)), 0, h - 1)
			src := rgba[(sy * w + sx) * 4:]
			copy(row[x * spp:][:spp], src[:spp])
		}
	}
	return out
}
