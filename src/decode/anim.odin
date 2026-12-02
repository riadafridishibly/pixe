package decode

// An animated GIF or WebP, played frame by frame onto an RGBA canvas of
// w x h. GIF frames are composited here (gif.odin), WebP frames by libwebp.

Anim :: struct {
	w, h:  int,
	frame: int, // frames drawn since the start
	icc:   []u8, // embedded ICC profile, within the file's data; nil if there is none
	gif:   ^Gif,
	webp:  Webp_Anim,
}

Anim_Frame :: struct {
	dirty:    Gif_Rect, // the canvas area that changed; all of it for a WebP
	delay_ms: int, // as stored; 0 when there is none
}

// Opens `data`, which must outlive the Anim, if it holds an animation of at
// most MAX_PIXELS: false for a single frame or a file that can't be read.
// Free it with anim_destroy.
anim_open :: proc(data: []u8) -> (a: ^Anim, ok: bool) {
	#partial switch sniff(data[:min(len(data), SNIFF_LEN)]) {
	case .Gif:
		g := gif_open(data) or_return
		if !gif_animated(g) || g.w * g.h > MAX_PIXELS {
			gif_destroy(g)
			return nil, false
		}
		a = new(Anim)
		a^ = {w = g.w, h = g.h, gif = g}
	case .Webp:
		f, s := webp_features(data)
		if s != VP8_STATUS_OK || f.has_animation == 0 || int(f.width) * int(f.height) > MAX_PIXELS do return nil, false
		w := webp_anim_open(data, threads = true) or_return
		if w.frames < 2 {
			webp_anim_close(&w)
			return nil, false
		}
		a = new(Anim)
		a^ = {w = w.w, h = w.h, icc = webp_icc(data), webp = w}
	case:
		return nil, false
	}
	return a, true
}

anim_destroy :: proc(a: ^Anim) {
	if a == nil do return
	gif_destroy(a.gif)
	webp_anim_close(&a.webp)
	free(a)
}

// Draws the next frame onto `canvas` (w*h*4 bytes, RGBA8), which must hold
// what the previous call left there. False after the last frame, or when
// the next one is damaged.
anim_next :: proc(a: ^Anim, canvas: []u8) -> (f: Anim_Frame, ok: bool) {
	if a.gif != nil {
		g: Gif_Frame
		g, ok = gif_next(a.gif, canvas)
		f = {g.dirty, g.delay_cs * 10}
	} else {
		f.dirty = {0, 0, a.w, a.h}
		f.delay_ms, ok = webp_anim_next(&a.webp, canvas)
	}
	if ok do a.frame += 1
	return
}

// Goes back to the first frame, for the next loop.
anim_rewind :: proc(a: ^Anim) {
	if a.gif != nil do gif_rewind(a.gif)
	else do webp_anim_rewind(&a.webp)
	a.frame = 0
}
