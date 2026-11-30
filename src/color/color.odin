// Converts images with an embedded ICC profile to sRGB, the space the
// swapchain is tagged with (macOS converts from there to the display).
//
// Matrix/TRC profiles (Display P3, Adobe RGB, camera and display profiles)
// become a Transform that the quad shader applies: decode the tone curve,
// apply a 3x3 matrix to linear sRGB, encode sRGB. The rare LUT-based
// profiles are converted by lcms2 on the CPU instead, in the decoded pixels.
// Profiles are parsed with lcms2 on the decode workers and cached by a hash
// of their bytes, since most photos in a library share a handful of them.
package color

import "base:runtime"
import "core:c"
import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:sync"

foreign import lcms "system:lcms2"

// What the shader needs, laid out as its uniform buffer (std140: float4s).
Transform :: struct {
	// Linear source RGB to linear sRGB, one row per output channel; w unused.
	rows: [3][4]f32,
	// The source tone curve decoded for each 8-bit level, per channel (rgb);
	// w unused. Source pixels are 8-bit, so this is exact for any curve,
	// parametric or tabulated; the shader interpolates for filtered samples.
	lut:  [256][4]f32,
}

Status :: enum {
	None, // no profile, or one that matches sRGB: draw as is
	Gpu, // matrix/TRC: the shader converts with `gpu`
	Cpu, // LUT-based: convert() converts the pixels with lcms2
	Unsupported, // not RGB or gray (CMYK, Lab), or a gray LUT profile
	Damaged,
}

// How to show an image with a given embedded profile.
Profile :: struct {
	status: Status,
	gpu:    ^Transform, // set for .Gpu
	cpu:    rawptr, // cmsHTRANSFORM, RGBA8 to RGBA8 in place; set for .Cpu
}

// A message for the log when the image is shown without its profile.
warning :: proc(s: Status) -> string {
	#partial switch s {
	case .Unsupported:
		return "color profile isn't supported, showing it as sRGB"
	case .Damaged:
		return "color profile is damaged, showing it as sRGB"
	}
	return ""
}

// The cached Profile for embedded profile bytes. Thread-safe. Transforms
// live for the rest of the program.
lookup :: proc(icc: []u8) -> Profile {
	if len(icc) == 0 do return {}
	key := hash.fnv64a(icc) ~ u64(len(icc))

	{
		sync.guard(&cache_mutex)
		if p, ok := cache[key]; ok do return p
	}
	// Built outside the lock so other workers don't wait: a matrix/TRC
	// profile takes under a millisecond, a LUT profile about 25 ms. Two
	// workers may build the same one; the first stored wins.
	p := build(icc, runtime.heap_allocator())
	sync.guard(&cache_mutex)
	if cache == nil do cache = make(map[u64]Profile, runtime.heap_allocator())
	if q, ok := cache[key]; ok {
		destroy(&p, runtime.heap_allocator())
		return q
	}
	cache[key] = p
	return p
}

@(private) cache: map[u64]Profile
@(private) cache_mutex: sync.Mutex

// Converts decoded RGBA8 pixels from `src` to sRGB in `dst`, which may be
// the same memory, for a profile that needs the CPU; alpha is copied. Safe
// to call from several threads at once with the same profile.
convert :: proc(p: Profile, src, dst: []u8) {
	assert(p.status == .Cpu && len(dst) >= len(src))
	cmsDoTransform(p.cpu, raw_data(src), raw_data(dst), u32(len(src) / 4))
}

// Converts decoded RGBA8 pixels to sRGB in place on the CPU, for any profile
// lookup() returned: lcms2 for .Cpu, the shader's math for .Gpu, nothing
// otherwise. Used for thumbnails stored on disk, which are kept in sRGB.
to_srgb :: proc(p: Profile, pixels: []u8) {
	#partial switch p.status {
	case .Cpu:
		convert(p, pixels, pixels)
	case .Gpu:
		t := p.gpu
		for i := 0; i + 4 <= len(pixels); i += 4 {
			lin := [3]f32{t.lut[pixels[i]].r, t.lut[pixels[i + 1]].g, t.lut[pixels[i + 2]].b}
			for row in 0 ..< 3 {
				o := clamp(linalg.dot(t.rows[row].xyz, lin), 0, 1)
				pixels[i + row] = encode_table[int(o * (ENCODE_STEPS - 1) + 0.5)]
			}
		}
	}
}

// srgb_encode for linear values in 0..1, in ENCODE_STEPS even steps. 4096
// steps keep results within a level of the exact curve, except near black,
// where the curve is steepest and a step is 0.8 levels.
@(private = "file") ENCODE_STEPS :: 4096
@(private = "file") encode_table: [ENCODE_STEPS]u8

@(private = "file", init)
init_encode_table :: proc "contextless" () {
	context = runtime.default_context()
	for &v, i in encode_table {
		v = u8(srgb_encode(f32(i) / (ENCODE_STEPS - 1)) * 255 + 0.5)
	}
}

// Frees what build() made with a plain allocator; for tests and tools.
// Profiles from lookup() are shared and never freed.
destroy :: proc(p: ^Profile, allocator := context.allocator) {
	free(p.gpu, allocator)
	if p.cpu != nil do cmsDeleteTransform(p.cpu)
	p^ = {}
}

// Parses `icc` with lcms2, relative colorimetric. For matrix/TRC profiles
// both sides' colorants are already adapted to the D50 PCS, so the matrix is
// sRGB's colorants inverted times the source's, as lcms2 builds it.
build :: proc(icc: []u8, allocator := context.allocator) -> Profile {
	h := cmsOpenProfileFromMem(raw_data(icc), u32(len(icc)))
	if h == nil do return {status = .Damaged}
	defer cmsCloseProfile(h)

	space := cmsGetColorSpace(h)
	if space != SIG_RGB && space != SIG_GRAY do return {status = .Unsupported}
	switch cmsGetDeviceClass(h) {
	case SIG_LINK_CLASS, SIG_ABSTRACT_CLASS, SIG_NAMED_COLOR_CLASS:
		return {status = .Unsupported}
	}
	// A LUT takes precedence over the matrix/TRC tags. These are the tags
	// lcms2 reads for relative colorimetric input: D2B1, else A2B1, else A2B0.
	// (cmsIsCLUT checks only A2B1.)
	if cmsIsTag(h, SIG_D2B1) != 0 || cmsIsTag(h, SIG_A2B1) != 0 || cmsIsTag(h, SIG_A2B0) != 0 {
		// Gray JPEGs decode to RGBA, which a gray LUT transform can't take.
		if space != SIG_RGB do return {status = .Unsupported}
		srgb := cmsCreate_sRGBProfile()
		defer cmsCloseProfile(srgb)
		// For 8-bit data lcms2 precomputes the whole conversion into a grid and
		// interpolates in it, which strays most near black, where sRGB is
		// steep. HIGHRESPRECALC (49 points instead of 33) takes 23 ms to build
		// and 0.7 MB; on a coarse test profile it keeps 99.6% of values within
		// 2 levels of lcms2's float path, against 99.1%. Larger grids gain
		// little: 129 points takes 390 ms and 13 MB for 99.9%. Converting runs
		// about 150 ms per 12 MP on an M3 at any grid size. NOCACHE lets
		// workers share the transform; COPY_ALPHA carries alpha across when
		// converting into another buffer.
		flags: u32 = cmsFLAGS_NOCACHE | cmsFLAGS_HIGHRESPRECALC | cmsFLAGS_COPY_ALPHA
		xf := cmsCreateTransform(h, TYPE_RGBA_8, srgb, TYPE_RGBA_8, INTENT_RELATIVE_COLORIMETRIC, flags)
		if xf == nil do return {status = .Damaged}
		return {status = .Cpu, cpu = xf}
	}
	if cmsIsMatrixShaper(h) == 0 do return {status = .Damaged}

	t: Transform
	m := matrix[3, 3]f64{1, 0, 0, 0, 1, 0, 0, 0, 1}
	if space == SIG_RGB {
		src, ok := read_colorants(h)
		if !ok do return {status = .Damaged}
		m = linalg.inverse(srgb_colorants()) * src
		for curve, ch in ([3]u32{SIG_RED_TRC, SIG_GREEN_TRC, SIG_BLUE_TRC}) {
			if !read_curve(h, curve, &t, ch) do return {status = .Damaged}
		}
	} else {
		// Gray: Y relative to the white is linear sRGB with R = G = B.
		for ch in 0 ..< 3 {
			if !read_curve(h, SIG_GRAY_TRC, &t, ch) do return {status = .Damaged}
		}
	}
	for row in 0 ..< 3 {
		for col in 0 ..< 3 {
			v := m[row, col]
			if math.is_nan(v) || math.is_inf(v) do return {status = .Damaged}
			t.rows[row][col] = f32(v)
		}
	}
	if is_identity(&t) do return {}

	xf := new(Transform, allocator)
	xf^ = t
	return {status = .Gpu, gpu = xf}
}

// The shader's math on the CPU, for tests and the identity check. `rgb` is
// 8-bit; the result is sRGB-encoded in 0..255, before rounding.
apply :: proc(t: ^Transform, rgb: [3]u8) -> [3]f32 {
	lin := [3]f32{t.lut[rgb.r].r, t.lut[rgb.g].g, t.lut[rgb.b].b}
	out: [3]f32
	for row in 0 ..< 3 {
		o := linalg.dot(t.rows[row].xyz, lin)
		out[row] = srgb_encode(clamp(o, 0, 1)) * 255
	}
	return out
}

srgb_encode :: proc(x: f32) -> f32 {
	return x * 12.92 if x <= 0.0031308 else 1.055 * math.pow(x, 1 / 2.4) - 0.055
}

// True for sRGB in its many variants, which then keep the plain shader path
// and render exactly as images without a profile: the curves are within half
// a level of sRGB's, and the matrix is within 5e-4 of identity. Colorants are
// stored to 1/65536 and vendors derive sRGB's slightly differently (Apple's
// differ from lcms2's by about 1.5e-4), so exact equality is too strict. A
// 5e-4 difference moves a channel near black that sits next to a full one by
// at most about 1.6 levels, as the sRGB curve is steep there.
@(private)
is_identity :: proc(t: ^Transform) -> bool {
	for row in 0 ..< 3 {
		for col in 0 ..< 3 {
			if abs(t.rows[row][col] - (1 if row == col else 0)) > 5e-4 do return false
		}
	}
	for v in 0 ..< 256 {
		for ch in 0 ..< 3 {
			if abs(srgb_encode(t.lut[v][ch]) * 255 - f32(v)) >= 0.5 do return false
		}
	}
	return true
}

// Columns are the red, green and blue colorants in PCS XYZ (D50).
@(private)
read_colorants :: proc(h: rawptr) -> (m: matrix[3, 3]f64, ok: bool) {
	for sig, col in ([3]u32{SIG_RED_COLORANT, SIG_GREEN_COLORANT, SIG_BLUE_COLORANT}) {
		xyz := (^CIE_XYZ)(cmsReadTag(h, sig))
		if xyz == nil do return {}, false
		m[0, col], m[1, col], m[2, col] = xyz.X, xyz.Y, xyz.Z
	}
	return m, true
}

@(private)
read_curve :: proc(h: rawptr, sig: u32, t: ^Transform, ch: int) -> bool {
	curve := cmsReadTag(h, sig)
	if curve == nil do return false
	for v in 0 ..< 256 {
		y := cmsEvalToneCurveFloat(curve, f32(v) / 255)
		if math.is_nan(y) do return false
		t.lut[v][ch] = clamp(y, 0, 1)
	}
	return true
}

@(private) srgb_matrix: matrix[3, 3]f64
@(private) srgb_once: sync.Once

@(private)
srgb_colorants :: proc() -> matrix[3, 3]f64 {
	sync.once_do(&srgb_once, proc() {
		h := cmsCreate_sRGBProfile()
		defer cmsCloseProfile(h)
		ok: bool
		srgb_matrix, ok = read_colorants(h)
		assert(ok)
	})
	return srgb_matrix
}

@(private)
CIE_XYZ :: struct {
	X, Y, Z: f64,
}

@(private) INTENT_RELATIVE_COLORIMETRIC :: 1
@(private) TYPE_RGBA_8 :: 0x40099
@(private) cmsFLAGS_NOCACHE :: 0x40
@(private) cmsFLAGS_HIGHRESPRECALC :: 0x400
@(private) cmsFLAGS_COPY_ALPHA :: 0x04000000
@(private) SIG_A2B0 :: 0x41324230
@(private) SIG_A2B1 :: 0x41324231
@(private) SIG_D2B1 :: 0x44324231
@(private) SIG_RGB :: 0x52474220
@(private) SIG_GRAY :: 0x47524159
@(private) SIG_LINK_CLASS :: 0x6C696E6B
@(private) SIG_ABSTRACT_CLASS :: 0x61627374
@(private) SIG_NAMED_COLOR_CLASS :: 0x6E6D636C
@(private) SIG_RED_COLORANT :: 0x7258595A
@(private) SIG_GREEN_COLORANT :: 0x6758595A
@(private) SIG_BLUE_COLORANT :: 0x6258595A
@(private) SIG_RED_TRC :: 0x72545243
@(private) SIG_GREEN_TRC :: 0x67545243
@(private) SIG_BLUE_TRC :: 0x62545243
@(private) SIG_GRAY_TRC :: 0x6B545243

@(private, default_calling_convention = "c")
foreign lcms {
	cmsOpenProfileFromMem :: proc(mem: rawptr, size: u32) -> rawptr ---
	cmsCreate_sRGBProfile :: proc() -> rawptr ---
	cmsCloseProfile :: proc(h: rawptr) -> c.int ---
	cmsGetColorSpace :: proc(h: rawptr) -> u32 ---
	cmsGetDeviceClass :: proc(h: rawptr) -> u32 ---
	cmsIsTag :: proc(h: rawptr, sig: u32) -> c.int ---
	cmsCreateTransform :: proc(input: rawptr, in_fmt: u32, output: rawptr, out_fmt: u32, intent: u32, flags: u32) -> rawptr ---
	cmsDoTransform :: proc(t: rawptr, input: rawptr, output: rawptr, n: u32) ---
	cmsDeleteTransform :: proc(t: rawptr) ---
	cmsIsMatrixShaper :: proc(h: rawptr) -> c.int ---
	cmsReadTag :: proc(h: rawptr, sig: u32) -> rawptr ---
	cmsEvalToneCurveFloat :: proc(curve: rawptr, v: f32) -> f32 ---
}
