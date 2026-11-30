// Converts images with an embedded ICC profile to sRGB, the space the
// swapchain is tagged with (macOS converts from there to the display).
//
// Matrix/TRC profiles (Display P3, Adobe RGB, camera and display profiles)
// become a Transform that the quad shader applies: decode the tone curve,
// apply a 3x3 matrix to linear sRGB, encode sRGB. Profiles are parsed with
// lcms2 on the decode workers and cached by a hash of their bytes, since
// most photos in a library share a handful of profiles.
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
	Converted,
	Unsupported, // not RGB or gray, or a LUT-based profile
	Damaged,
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

// The transform for an embedded profile; nil unless status is .Converted.
// Thread-safe. Transforms live for the rest of the program.
lookup :: proc(icc: []u8) -> (xf: ^Transform, status: Status) {
	if len(icc) == 0 do return nil, .None
	key := hash.fnv64a(icc) ~ u64(len(icc))

	sync.guard(&cache_mutex)
	if cache == nil do cache = make(map[u64]Entry, runtime.heap_allocator())
	if e, ok := cache[key]; ok do return e.xf, e.status
	// Built under the lock: a miss costs well under a millisecond and is rare,
	// and this keeps two workers from building the same profile.
	xf, status = build(icc, runtime.heap_allocator())
	cache[key] = {xf, status}
	return
}

@(private)
Entry :: struct {
	xf:     ^Transform,
	status: Status,
}

@(private) cache: map[u64]Entry
@(private) cache_mutex: sync.Mutex

// Parses `icc` with lcms2. Relative colorimetric, as for matrix/TRC profiles:
// both sides' colorants are already adapted to the D50 PCS, so the matrix is
// sRGB's colorants inverted times the source's, as lcms2 builds it.
build :: proc(icc: []u8, allocator := context.allocator) -> (xf: ^Transform, status: Status) {
	h := cmsOpenProfileFromMem(raw_data(icc), u32(len(icc)))
	if h == nil do return nil, .Damaged
	defer cmsCloseProfile(h)

	space := cmsGetColorSpace(h)
	if space != SIG_RGB && space != SIG_GRAY do return nil, .Unsupported
	switch cmsGetDeviceClass(h) {
	case SIG_LINK_CLASS, SIG_ABSTRACT_CLASS, SIG_NAMED_COLOR_CLASS:
		return nil, .Unsupported
	}
	// An AToB tag takes precedence over the matrix/TRC tags.
	if cmsIsCLUT(h, INTENT_RELATIVE_COLORIMETRIC, LCMS_USED_AS_INPUT) != 0 do return nil, .Unsupported
	if cmsIsMatrixShaper(h) == 0 do return nil, .Damaged

	t: Transform
	m := matrix[3, 3]f64{1, 0, 0, 0, 1, 0, 0, 0, 1}
	if space == SIG_RGB {
		src, ok := read_colorants(h)
		if !ok do return nil, .Damaged
		m = linalg.inverse(srgb_colorants()) * src
		for curve, ch in ([3]u32{SIG_RED_TRC, SIG_GREEN_TRC, SIG_BLUE_TRC}) {
			if !read_curve(h, curve, &t, ch) do return nil, .Damaged
		}
	} else {
		// Gray: Y relative to the white is linear sRGB with R = G = B.
		for ch in 0 ..< 3 {
			if !read_curve(h, SIG_GRAY_TRC, &t, ch) do return nil, .Damaged
		}
	}
	for row in 0 ..< 3 {
		for col in 0 ..< 3 {
			v := m[row, col]
			if math.is_nan(v) || math.is_inf(v) do return nil, .Damaged
			t.rows[row][col] = f32(v)
		}
	}
	if is_identity(&t) do return nil, .None

	xf = new(Transform, allocator)
	xf^ = t
	return xf, .Converted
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
@(private) LCMS_USED_AS_INPUT :: 0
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
	cmsIsCLUT :: proc(h: rawptr, intent: u32, direction: u32) -> c.int ---
	cmsIsMatrixShaper :: proc(h: rawptr) -> c.int ---
	cmsReadTag :: proc(h: rawptr, sig: u32) -> rawptr ---
	cmsEvalToneCurveFloat :: proc(curve: rawptr, v: f32) -> f32 ---
}
