package cache

import "core:c"
import "core:strings"
import "../color"
import "../decode"

// stb_image_resize2, built by build.sh from the copy Odin ships, as Odin's
// own bindings look for prebuilt libraries in the compiler's folder, which
// has none for Linux: pixe-remote links a Linux build of it.
foreign import stbir "../../build/stb/libstb_image_resize2.a"

@(private = "file")
STBIR_RGBA :: 4

@(private = "file", default_calling_convention = "c")
foreign stbir {
	stbir_resize_uint8_srgb :: proc(input: [^]u8, input_w, input_h: c.int, input_stride: i64, output: [^]u8, output_w, output_h: c.int, output_stride: i64, layout: c.int) -> [^]u8 ---
}

THUMB_MAX_LONG :: 4096 // long side cap, for panoramas

// The stored size for an image of w x h: `short_px` on the short side,
// never larger than the image, and at most THUMB_MAX_LONG on the long side.
thumb_size :: proc(w, h, short_px: int) -> (tw, th: int) {
	scale := min(1, f64(short_px) / f64(min(w, h)), f64(THUMB_MAX_LONG) / f64(max(w, h)))
	return max(1, int(f64(w) * scale + 0.5)), max(1, int(f64(h) * scale + 0.5))
}

// A thumbnail made from an image file, as the disk cache stores it.
Made_Thumb :: struct {
	jpeg:    []u8, // the file to store; nil if compressing failed
	pixels:  []u8, // the shrunk image (sRGB RGBA8, w x h), or the decode when compressing failed
	w, h:    int,
	meta:    Meta, // the original's size and orientation
	warning: string, // a problem that didn't stop it, such as an unsupported color profile
}

// Decodes the image at `path` just large enough for `thumb_px` on the short
// side (no larger than `limit_px` on either side, if set), converts it to
// sRGB, shrinks it and compresses it at `quality`. The loader and pixe-remote
// both make thumbnails this way, so a folder on another machine gets the same
// cache files.
thumb_from_file :: proc(path: string, thumb_px, quality: int, limit_px := 0) -> (Made_Thumb, decode.Error, string) {
	return from_file(path, thumb_px, true, quality, limit_px)
}

// The same with `long_px` on the long side, never enlarged: what pixe-remote
// sends for image mode (#57), sized to pixe's screen.
preview_from_file :: proc(path: string, long_px, quality: int) -> (Made_Thumb, decode.Error, string) {
	return from_file(path, long_px, false, quality, 0)
}

@(private = "file")
from_file :: proc(path: string, px: int, by_short: bool, quality, limit_px: int) -> (t: Made_Thumb, err: decode.Error, detail: string) {
	j: decode.Image
	j, err, detail = decode.image_open(path, px, limit_px, by_short = by_short)
	if err != .None do return
	defer decode.image_close(&j)
	t.meta = {i32(j.src_w), i32(j.src_h), u8(j.orientation)}
	t.warning, j.warning = j.warning, ""
	profile := color.lookup(j.icc)
	if msg := color.warning(profile.status); msg != "" && t.warning == "" do t.warning = strings.clone(msg)

	full := make([]u8, j.w * j.h * 4)
	err, detail = decode.image_decode(&j, full)
	if err != .None {
		delete(full)
		delete(t.warning)
		return {}, err, detail
	}
	color.to_srgb(profile, full)
	if j.alpha do flatten(full)
	sw, sh := preview_size(j.w, j.h, px)
	if by_short do sw, sh = thumb_size(j.w, j.h, px)
	ok: bool
	t.pixels, t.jpeg, ok = shrink(full, j.w, j.h, sw, sh, quality)
	if !ok {
		t.pixels, t.w, t.h = full, j.w, j.h // show it anyway, just don't store it
	} else {
		t.w, t.h = sw, sh
		if raw_data(t.pixels) != raw_data(full) do delete(full)
	}
	return
}

// Stored thumbnails are JPEGs, without alpha, so transparent pixels take the
// color of the window's background (CLEAR_COLOR in viewer.odin), as they
// do when drawn without the disk cache.
@(private = "file")
MATTE :: 20

@(private = "file")
flatten :: proc(pixels: []u8) {
	for i := 0; i + 3 < len(pixels); i += 4 {
		a := u32(pixels[i + 3])
		for k in 0 ..< 3 do pixels[i + k] = u8((u32(pixels[i + k]) * a + MATTE * (255 - a) + 127) / 255)
		pixels[i + 3] = 255
	}
}

// `long_px` on the long side, never enlarged.
@(private = "file")
preview_size :: proc(w, h, long_px: int) -> (pw, ph: int) {
	scale := min(1, f64(long_px) / f64(max(w, h)))
	return max(1, int(f64(w) * scale + 0.5)), max(1, int(f64(h) * scale + 0.5))
}

made_thumb_destroy :: proc(t: ^Made_Thumb) {
	delete(t.jpeg)
	delete(t.pixels)
	delete(t.warning)
}

// Shrinks sRGB RGBA8 `pixels` (w x h) to sw x sh, filtering in linear
// light, and compresses the result. `small` is the shrunk image (the input
// itself when no shrinking was needed); both results are in `allocator`
// except in that case. On failure nothing is left to free.
@(private = "file")
shrink :: proc(pixels: []u8, w, h, sw, sh, quality: int, allocator := context.allocator) -> (small: []u8, jpeg: []u8, ok: bool) {
	small = pixels
	if sw != w || sh != h {
		small = make([]u8, sw * sh * 4, allocator)
		if stbir_resize_uint8_srgb(raw_data(pixels), c.int(w), c.int(h), 0, raw_data(small), c.int(sw), c.int(sh), 0, STBIR_RGBA) == nil {
			delete(small, allocator)
			return nil, nil, false
		}
	}
	jpeg, ok = decode.jpeg_encode(small, sw, sh, quality, allocator)
	if !ok {
		if raw_data(small) != raw_data(pixels) do delete(small, allocator)
		return nil, nil, false
	}
	return
}
