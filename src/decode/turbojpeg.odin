package decode

import "core:c"
import "core:os"

foreign import tj "system:turbojpeg"

@(private)
Scaling_Factor :: struct {
	num, denom: c.int,
}

@(private, default_calling_convention = "c")
foreign tj {
	tj3Init :: proc(init_type: c.int) -> rawptr ---
	tj3Destroy :: proc(h: rawptr) ---
	tj3Get :: proc(h: rawptr, param: c.int) -> c.int ---
	tj3DecompressHeader :: proc(h: rawptr, buf: [^]u8, size: c.size_t) -> c.int ---
	tj3SetScalingFactor :: proc(h: rawptr, f: Scaling_Factor) -> c.int ---
	tj3Decompress8 :: proc(h: rawptr, buf: [^]u8, size: c.size_t, dst: [^]u8, pitch: c.int, pf: c.int) -> c.int ---
	tj3GetErrorCode :: proc(h: rawptr) -> c.int ---
}

@(private) TJINIT_DECOMPRESS :: 1
@(private) TJPARAM_JPEGWIDTH :: 5
@(private) TJPARAM_JPEGHEIGHT :: 6
@(private) TJPF_RGBA :: 7
@(private) TJERR_WARNING :: 0

// Tightly packed RGBA8, sRGB. `src_w`/`src_h` are the dimensions before scaling.
Image :: struct {
	pixels:       []u8,
	w, h:         int,
	src_w, src_h: int,
}

Error :: enum {
	None,
	Read,
	Header,
	Decode,
}

image_destroy :: proc(img: ^Image) {
	delete(img.pixels)
	img^ = {}
}

// A JPEG with its header parsed and the output size chosen, ready to decode
// into a caller-provided buffer (e.g. a mapped GPU transfer buffer).
Jpeg :: struct {
	handle:       rawptr,
	data:         []u8,
	w, h:         int, // output size after DCT scaling
	src_w, src_h: int,
}

// Picks the smallest DCT scale (1/8, 1/4, 1/2) whose longer side is still at
// least `max_px`; `max_px` = 0 keeps full size. The output is not resampled
// further; the GPU does the rest.
jpeg_open :: proc(path: string, max_px: int) -> (j: Jpeg, err: Error) {
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return {}, .Read

	h := tj3Init(TJINIT_DECOMPRESS)
	if h == nil {
		delete(data)
		return {}, .Decode
	}
	j = Jpeg{handle = h, data = data}
	if tj3DecompressHeader(h, raw_data(data), c.size_t(len(data))) != 0 {
		jpeg_close(&j)
		return {}, .Header
	}
	j.src_w, j.src_h = int(tj3Get(h, TJPARAM_JPEGWIDTH)), int(tj3Get(h, TJPARAM_JPEGHEIGHT))

	denom := 1
	if max_px > 0 {
		for d in ([]int{8, 4, 2}) {
			if max(j.src_w, j.src_h) / d >= max_px {
				denom = d
				break
			}
		}
	}
	tj3SetScalingFactor(h, {1, c.int(denom)})
	j.w, j.h = (j.src_w + denom - 1) / denom, (j.src_h + denom - 1) / denom
	return j, .None
}

// Decodes RGBA8 into `dst`, which must hold at least w*h*4 bytes.
jpeg_decode :: proc(j: ^Jpeg, dst: []u8) -> Error {
	assert(len(dst) >= j.w * j.h * 4)
	// Warnings (e.g. truncated files) still produce a usable image.
	if tj3Decompress8(j.handle, raw_data(j.data), c.size_t(len(j.data)), raw_data(dst), c.int(j.w * 4), TJPF_RGBA) != 0 &&
	   tj3GetErrorCode(j.handle) != TJERR_WARNING {
		return .Decode
	}
	return .None
}

jpeg_close :: proc(j: ^Jpeg) {
	if j.handle != nil do tj3Destroy(j.handle)
	delete(j.data)
	j^ = {}
}

// Open, decode into a new heap buffer, close.
jpeg_load :: proc(path: string, max_px: int) -> (img: Image, err: Error) {
	j := jpeg_open(path, max_px) or_return
	defer jpeg_close(&j)
	pixels := make([]u8, j.w * j.h * 4)
	if e := jpeg_decode(&j, pixels); e != .None {
		delete(pixels)
		return {}, e
	}
	return Image{pixels = pixels, w = j.w, h = j.h, src_w = j.src_w, src_h = j.src_h}, .None
}
