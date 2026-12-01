package decode

import "core:c"

// stb_image_resize2, built by build.sh from the copy Odin ships, as Odin's
// own bindings look for prebuilt libraries in the compiler's folder, which
// has none for Linux: pixe-remote links a Linux build of it.
foreign import stbir "../../build/stb/libstb_image_resize2.a"

@(private = "file")
STBIR_RGBA :: 4 // alpha not premultiplied; color is weighted by it while filtering

@(private = "file", default_calling_convention = "c")
foreign stbir {
	stbir_resize_uint8_srgb :: proc(input: [^]u8, input_w, input_h: c.int, input_stride: i64, output: [^]u8, output_w, output_h: c.int, output_stride: i64, layout: c.int) -> [^]u8 ---
}

// Resizes RGBA8 `src` (w x h) into `dst` (dw x dh), filtering in linear
// light as for sRGB. False if stb_image_resize2 failed.
resize_srgb :: proc(src: []u8, w, h: int, dst: []u8, dw, dh: int) -> bool {
	assert(len(src) >= w * h * 4 && len(dst) >= dw * dh * 4)
	return stbir_resize_uint8_srgb(raw_data(src), c.int(w), c.int(h), 0, raw_data(dst), c.int(dw), c.int(dh), 0, STBIR_RGBA) != nil
}
