package decode

import "core:c"
import "core:os"
import "core:strings"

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
	tj3GetErrorStr :: proc(h: rawptr) -> cstring ---
	tj3GetICCProfile :: proc(h: rawptr, buf: ^[^]u8, size: ^c.size_t) -> c.int ---
	tj3Free :: proc(p: rawptr) ---
	tj3Set :: proc(h: rawptr, param: c.int, value: c.int) -> c.int ---
	tj3Compress8 :: proc(h: rawptr, src: [^]u8, width, pitch, height: c.int, pf: c.int, out: ^[^]u8, size: ^c.size_t) -> c.int ---
}

@(private) TJINIT_COMPRESS :: 0
@(private) TJINIT_DECOMPRESS :: 1
@(private) TJPARAM_QUALITY :: 3
@(private) TJPARAM_SUBSAMP :: 4
@(private) TJSAMP_420 :: 2
@(private) TJPARAM_JPEGWIDTH :: 5
@(private) TJPARAM_JPEGHEIGHT :: 6
@(private) TJPF_RGBA :: 7
@(private) TJERR_WARNING :: 0

Error :: enum {
	None,
	Read,
	Empty,
	Header,
	Decode,
	Too_Large,
	No_Preview, // a RAW file without an embedded JPEG we can show
	Gpu_Memory, // set by callers that decode into GPU buffers
}

// A sentence for the user; the library's own message, if any, comes separately.
error_message :: proc(e: Error) -> string {
	switch e {
	case .None:
	case .Read:
		return "Can't read the file"
	case .Empty:
		return "The file is empty"
	case .Header:
		return "Not a JPEG or RAW file, or its header is damaged"
	case .Decode:
		return "The image data is damaged"
	case .Too_Large:
		return "The image is too large to show"
	case .No_Preview:
		return "This RAW file has no preview that can be shown"
	case .Gpu_Memory:
		return "Not enough GPU memory for this image"
	}
	return ""
}

// A JPEG with its header parsed and the output size chosen, ready to decode
// into a caller-provided buffer (e.g. a mapped GPU transfer buffer).
Jpeg :: struct {
	handle:       rawptr,
	data:         []u8,
	w, h:         int, // output size after DCT scaling
	src_w, src_h: int,
	orientation:  int, // EXIF, 1-8; w, h and src_w, src_h are as stored, before it
	icc:          []u8, // embedded ICC profile, owned; nil if there is none
	warning:      string, // owned; a problem that didn't stop the image from opening
	exif:         Exif, // camera details, when image_open was asked for them
	has_exif:     bool,
}

// Picks the smallest DCT scale (1/8, 1/4, 1/2) whose longer side (or shorter
// side, with `by_short`) is still at least `max_px`; `max_px` = 0 keeps full
// size. The output is then scaled
// down further if needed so its longer side fits in `limit_px` (0 = no
// limit), e.g. the GPU's largest texture. It is not resampled beyond that;
// the GPU does the rest. On failure, `detail` holds the OS or libjpeg
// message (allocated, may be empty).
jpeg_open :: proc(path: string, max_px: int, limit_px := 0, by_short := false) -> (j: Jpeg, err: Error, detail: string) {
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return {}, .Read, strings.clone(os.error_string(rerr))
	return jpeg_open_data(data, max_px, limit_px, by_short)
}

// The same for JPEG bytes already in memory, which the Jpeg takes over
// (context.allocator).
jpeg_open_data :: proc(data: []u8, max_px: int, limit_px := 0, by_short := false) -> (j: Jpeg, err: Error, detail: string) {
	if len(data) == 0 {
		delete(data)
		return {}, .Empty, ""
	}

	h := tj3Init(TJINIT_DECOMPRESS)
	if h == nil {
		delete(data)
		return {}, .Decode, ""
	}
	j = Jpeg{handle = h, data = data}
	if tj3DecompressHeader(h, raw_data(data), c.size_t(len(data))) != 0 {
		// It also fails on libjpeg warnings, such as stray bytes before a
		// marker or a damaged set of ICC markers (no profile is extracted
		// then, so the image shows as sRGB). Those still read the whole
		// header, so carry on, as jpeg_decode does. tj3GetErrorCode says
		// "warning" if any warning came up, even when a fatal error followed,
		// but the size is only set once the header has been read in full (a
		// new handle starts at -1), so check that too.
		if tj3GetErrorCode(h) != TJERR_WARNING || tj3Get(h, TJPARAM_JPEGWIDTH) < 1 {
			detail = strings.clone_from_cstring(tj3GetErrorStr(h))
			jpeg_close(&j)
			return {}, .Header, detail
		}
		j.warning = strings.clone_from_cstring(tj3GetErrorStr(h))
	}
	j.src_w, j.src_h = int(tj3Get(h, TJPARAM_JPEGWIDTH)), int(tj3Get(h, TJPARAM_JPEGHEIGHT))
	if j.src_w <= 0 || j.src_h <= 0 {
		// A start-of-image marker with no frame header after it.
		jpeg_close(&j)
		return {}, .Header, strings.clone("No image size in the header")
	}

	denom := 1
	if max_px > 0 {
		side := min(j.src_w, j.src_h) if by_short else max(j.src_w, j.src_h)
		for d in ([]int{8, 4, 2}) {
			if side / d >= max_px {
				denom = d
				break
			}
		}
	}
	scaled :: proc(n, d: int) -> int {return (n + d - 1) / d}
	if limit_px > 0 {
		for denom < 8 && scaled(max(j.src_w, j.src_h), denom) > limit_px do denom *= 2
		if scaled(max(j.src_w, j.src_h), denom) > limit_px {
			jpeg_close(&j)
			return {}, .Too_Large, ""
		}
	}
	j.orientation = jpeg_orientation(data)
	j.icc = jpeg_icc(h)
	tj3SetScalingFactor(h, {1, c.int(denom)})
	j.w, j.h = scaled(j.src_w, denom), scaled(j.src_h, denom)
	return j, .None, ""
}

// Decodes RGBA8 into `dst`, which must hold at least w*h*4 bytes. `detail`
// is as for jpeg_open.
jpeg_decode :: proc(j: ^Jpeg, dst: []u8) -> (err: Error, detail: string) {
	assert(len(dst) >= j.w * j.h * 4)
	// Warnings (e.g. truncated files) still produce a usable image.
	if tj3Decompress8(j.handle, raw_data(j.data), c.size_t(len(j.data)), raw_data(dst), c.int(j.w * 4), TJPF_RGBA) != 0 &&
	   tj3GetErrorCode(j.handle) != TJERR_WARNING {
		return .Decode, strings.clone_from_cstring(tj3GetErrorStr(j.handle))
	}
	return .None, ""
}

jpeg_close :: proc(j: ^Jpeg) {
	if j.handle != nil do tj3Destroy(j.handle)
	delete(j.data)
	delete(j.icc)
	delete(j.warning)
	j^ = {}
}

// Compresses RGBA8 pixels (alpha is dropped) at `quality` (1-100) with 4:2:0
// chroma. The result is allocated with `allocator`.
jpeg_encode :: proc(pixels: []u8, w, h, quality: int, allocator := context.allocator) -> (out: []u8, ok: bool) {
	assert(len(pixels) >= w * h * 4)
	handle := tj3Init(TJINIT_COMPRESS)
	if handle == nil do return
	defer tj3Destroy(handle)
	tj3Set(handle, TJPARAM_QUALITY, c.int(quality))
	tj3Set(handle, TJPARAM_SUBSAMP, TJSAMP_420)
	buf: [^]u8
	size: c.size_t
	if tj3Compress8(handle, raw_data(pixels), c.int(w), c.int(w * 4), c.int(h), TJPF_RGBA, &buf, &size) != 0 {
		tj3Free(buf)
		return
	}
	defer tj3Free(buf)
	out = make([]u8, int(size), allocator)
	copy(out, buf[:size])
	return out, true
}

// Copies the ICC profile that tj3DecompressHeader extracted from the APP2
// markers (TJPARAM_SAVEMARKERS defaults to 2). Returns nil when there is none.
@(private)
jpeg_icc :: proc(h: rawptr) -> []u8 {
	buf: [^]u8
	size: c.size_t
	if tj3GetICCProfile(h, &buf, &size) != 0 || buf == nil do return nil
	defer tj3Free(buf)
	if size == 0 do return nil
	icc := make([]u8, int(size))
	copy(icc, buf[:size])
	return icc
}
