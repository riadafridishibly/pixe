package cache

import "../decode"
import stbir "vendor:stb/image"

THUMB_MAX_LONG :: 4096 // long side cap, for panoramas

// The stored size for an image of w x h: `short_px` on the short side,
// never larger than the image, and at most THUMB_MAX_LONG on the long side.
thumb_size :: proc(w, h, short_px: int) -> (tw, th: int) {
	scale := min(1, f64(short_px) / f64(min(w, h)), f64(THUMB_MAX_LONG) / f64(max(w, h)))
	return max(1, int(f64(w) * scale + 0.5)), max(1, int(f64(h) * scale + 0.5))
}

// Shrinks sRGB RGBA8 `pixels` (w x h) to the stored size, filtering in linear
// light, and compresses the result. `small` is the shrunk image (the input
// itself when no shrinking was needed); both results are in `allocator`
// except in that case. On failure nothing is left to free.
make_thumb :: proc(c: ^Cache, pixels: []u8, w, h: int, allocator := context.allocator) -> (small: []u8, sw, sh: int, jpeg: []u8, ok: bool) {
	sw, sh = thumb_size(w, h, c.opts.thumb_px)
	small = pixels
	if sw != w || sh != h {
		small = make([]u8, sw * sh * 4, allocator)
		if stbir.resize_uint8_srgb(raw_data(pixels), i64(w), i64(h), 0, raw_data(small), i64(sw), i64(sh), 0, .RGBA) == nil {
			delete(small, allocator)
			return nil, 0, 0, nil, false
		}
	}
	jpeg, ok = decode.jpeg_encode(small, sw, sh, c.opts.quality, allocator)
	if !ok {
		if raw_data(small) != raw_data(pixels) do delete(small, allocator)
		return nil, 0, 0, nil, false
	}
	return
}
