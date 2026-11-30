package color

import "core:c"
import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"

// Run with ./build.sh test. Uses the profiles macOS ships; elsewhere the
// tests that need them are skipped.

SYSTEM_PROFILES :: "/System/Library/ColorSync/Profiles/"

foreign import lcms_ref "system:lcms2"

@(private = "file", default_calling_convention = "c")
foreign lcms_ref {
	cmsSaveProfileToMem :: proc(h: rawptr, mem: rawptr, size: ^u32) -> c.int ---
	cmsCreateXYZProfile :: proc() -> rawptr ---
	cmsPipelineAlloc :: proc(ctx: rawptr, inputs, outputs: u32) -> rawptr ---
	cmsPipelineFree :: proc(lut: rawptr) ---
	cmsPipelineInsertStage :: proc(lut: rawptr, loc: u32, stage: rawptr) -> c.int ---
	cmsStageAllocCLut16bit :: proc(ctx: rawptr, grid_points, inputs, outputs: u32, table: [^]u16) -> rawptr ---
	cmsStageSampleCLut16bit :: proc(stage: rawptr, sampler: proc "c" (input, output: [^]u16, cargo: rawptr) -> c.int, cargo: rawptr, flags: u32) -> c.int ---
	cmsWriteTag :: proc(h: rawptr, sig: u32, data: rawptr) -> c.int ---
	cmsStageAllocToneCurves :: proc(ctx: rawptr, channels: u32, curves: rawptr) -> rawptr ---
}

@(private = "file") TYPE_RGB_FLT :: 0x0044001C
@(private = "file") TYPE_GRAY_FLT :: 0x0043000C
@(private = "file") TYPE_RGB_16 :: 0x4001A
@(private = "file") TYPE_XYZ_16 :: 0x9001A
@(private = "file") TYPE_RGBA_FLT :: 0x44009C

@(private = "file")
load :: proc(name: string) -> (data: []u8, ok: bool) {
	err: os.Error
	data, err = os.read_entire_file(fmt.tprint(SYSTEM_PROFILES, name, sep = ""), context.allocator)
	if err != nil {
		log.infof("skipping %s: %v", name, err)
		return nil, false
	}
	return data, true
}

@(private = "file")
save :: proc(h: rawptr) -> []u8 {
	size: u32
	cmsSaveProfileToMem(h, nil, &size)
	icc := make([]u8, size)
	cmsSaveProfileToMem(h, raw_data(icc), &size)
	return icc
}

// The largest difference, in 8-bit levels before rounding, between apply()
// and lcms2's float transform to sRGB, over a grid of inputs.
@(private = "file")
max_error :: proc(xf: ^Transform, icc: []u8, gray: bool) -> f32 {
	src := cmsOpenProfileFromMem(raw_data(icc), u32(len(icc)))
	defer cmsCloseProfile(src)
	srgb := cmsCreate_sRGBProfile()
	defer cmsCloseProfile(srgb)
	ref := cmsCreateTransform(src, TYPE_GRAY_FLT if gray else TYPE_RGB_FLT, srgb, TYPE_RGB_FLT, INTENT_RELATIVE_COLORIMETRIC, 0)
	defer cmsDeleteTransform(ref)

	worst: f32
	compare :: proc(xf, ref: rawptr, rgb: [3]u8, gray: bool, worst: ^f32) {
		input := [3]f32{f32(rgb.r) / 255, f32(rgb.g) / 255, f32(rgb.b) / 255}
		want: [3]f32
		cmsDoTransform(ref, &input, &want, 1)
		got := apply((^Transform)(xf), rgb)
		for ch in 0 ..< 3 {
			w := clamp(want[ch], 0, 1) * 255 // lcms2 gives encoded sRGB
			worst^ = max(worst^, abs(got[ch] - w))
		}
	}
	if gray {
		for v in 0 ..< 256 do compare(xf, ref, {u8(v), u8(v), u8(v)}, true, &worst)
		return worst
	}
	for r := 0; r < 256; r += 15 {
		for g := 0; g < 256; g += 15 {
			for b := 0; b < 256; b += 15 do compare(xf, ref, {u8(r), u8(g), u8(b)}, false, &worst)
		}
	}
	for v in 0 ..< 256 do compare(xf, ref, {u8(v), u8(v), u8(v)}, false, &worst)
	return worst
}

@(test)
matches_lcms2 :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		gray: bool,
	} {
		{"Display P3.icc", false},
		{"AdobeRGB1998.icc", false},
		{"DCI(P3) RGB.icc", false},
		{"Generic RGB Profile.icc", false},
		{"ITU-2020.icc", false},
		{"ITU-709.icc", false},
		{"ROMM RGB.icc", false},
		{"ACESCG Linear.icc", false},
		{"Generic Gray Profile.icc", true},
	}
	for tc in cases {
		icc := load(tc.name) or_continue
		defer delete(icc)
		p := build(icc)
		defer destroy(&p)
		if !testing.expectf(t, p.status == .Gpu, "%s: status %v", tc.name, p.status) do continue
		err := max_error(p.gpu, icc, tc.gray)
		log.infof("%-36s max error %.4f levels", tc.name, err)
		testing.expectf(t, err < 0.05, "%s: off by %.3f levels from lcms2", tc.name, err)
	}
}

@(test)
srgb_needs_no_conversion :: proc(t: ^testing.T) {
	// Apple's sRGB, and a gray profile that despite its name has the sRGB curve.
	for name in ([]string{"sRGB Profile.icc", "Generic Gray Gamma 2.2 Profile.icc"}) {
		icc := load(name) or_continue
		defer delete(icc)
		p := build(icc)
		testing.expectf(t, p == {}, "%s: %v", name, p)
	}

	h := cmsCreate_sRGBProfile()
	defer cmsCloseProfile(h)
	icc := save(h)
	defer delete(icc)
	p := build(icc)
	testing.expect_value(t, p, Profile{})
}

// lcms2 reads A2B0 for relative colorimetric when there is no A2B1, and
// prefers it to matrix/TRC tags. This profile has Display P3's matrix/TRC
// tags plus an A2B0 sampled from Adobe RGB, so the CPU path must follow
// lcms2's float transform of that profile and give Adobe RGB's colors, not
// P3's. A 33-point grid in XYZ, sampled from gamma-encoded input, is coarse
// near black, and lcms2's 8-bit precalculation resamples it, so only the
// mean is tight; the maximum is bounded loosely.
@(test)
lut_profile_converts_on_cpu :: proc(t: ^testing.T) {
	p3_icc, p3_icc_ok := load("Display P3.icc")
	if !p3_icc_ok do return
	defer delete(p3_icc)
	adobe_icc, adobe_icc_ok := load("AdobeRGB1998.icc")
	if !adobe_icc_ok do return
	defer delete(adobe_icc)

	adobe := cmsOpenProfileFromMem(raw_data(adobe_icc), u32(len(adobe_icc)))
	defer cmsCloseProfile(adobe)
	xyz := cmsCreateXYZProfile()
	defer cmsCloseProfile(xyz)
	to_xyz := cmsCreateTransform(adobe, TYPE_RGB_16, xyz, TYPE_XYZ_16, INTENT_RELATIVE_COLORIMETRIC, 0)
	defer cmsDeleteTransform(to_xyz)

	lut := cmsPipelineAlloc(nil, 3, 3)
	defer cmsPipelineFree(lut)
	clut := cmsStageAllocCLut16bit(nil, 33, 3, 3, nil)
	sample :: proc "c" (input, output: [^]u16, cargo: rawptr) -> c.int {
		cmsDoTransform(cargo, input, output, 1)
		return 1
	}
	testing.expect(t, cmsStageSampleCLut16bit(clut, sample, to_xyz, 0) != 0)
	// A curves, CLUT, B curves: the layout a v4 lutAtoBType tag can store.
	cmsPipelineInsertStage(lut, 1, cmsStageAllocToneCurves(nil, 3, nil)) // cmsAT_END, identity
	cmsPipelineInsertStage(lut, 1, clut)
	cmsPipelineInsertStage(lut, 1, cmsStageAllocToneCurves(nil, 3, nil))
	h := cmsOpenProfileFromMem(raw_data(p3_icc), u32(len(p3_icc)))
	defer cmsCloseProfile(h)
	testing.expect(t, cmsWriteTag(h, SIG_A2B0, lut) != 0)
	icc := save(h)
	defer delete(icc)

	p := build(icc)
	defer destroy(&p)
	if !testing.expect_value(t, p.status, Status.Cpu) do return

	// A grid of colors as RGBA, with alpha that must survive.
	pixels: [dynamic]u8
	defer delete(pixels)
	for r := 0; r < 256; r += 17 {
		for g := 0; g < 256; g += 17 {
			for b := 0; b < 256; b += 17 do append(&pixels, u8(r), u8(g), u8(b), u8(r ~ g))
		}
	}
	src := make([]u8, len(pixels))
	defer delete(src)
	copy(src, pixels[:])
	convert(p, pixels[:], pixels[:])

	// lcms2's float transform of the LUT profile and of Adobe RGB, and what
	// P3's matrix would have given.
	n := len(src) / 4
	float_ref :: proc(h: rawptr, src: []u8, n: int) -> []f32 {
		srgb := cmsCreate_sRGBProfile()
		defer cmsCloseProfile(srgb)
		xf := cmsCreateTransform(h, TYPE_RGBA_8, srgb, TYPE_RGBA_FLT, INTENT_RELATIVE_COLORIMETRIC, 0)
		defer cmsDeleteTransform(xf)
		out := make([]f32, n * 4)
		cmsDoTransform(xf, raw_data(src), raw_data(out), u32(n))
		return out
	}
	lut_h := cmsOpenProfileFromMem(raw_data(icc), u32(len(icc)))
	defer cmsCloseProfile(lut_h)
	want_lut := float_ref(lut_h, src, n)
	defer delete(want_lut)
	want_adobe := float_ref(adobe, src, n)
	defer delete(want_adobe)
	p3 := build(p3_icc)
	defer destroy(&p3)

	vs_lut, vs_p3, adobe_sum: f32
	for i in 0 ..< n {
		testing.expect_value(t, pixels[i * 4 + 3], src[i * 4 + 3])
		matrix_path := apply(p3.gpu, {src[i * 4], src[i * 4 + 1], src[i * 4 + 2]})
		for ch in 0 ..< 3 {
			got := f32(pixels[i * 4 + ch])
			vs_lut = max(vs_lut, abs(got - clamp(want_lut[i * 4 + ch], 0, 1) * 255))
			vs_p3 = max(vs_p3, abs(got - matrix_path[ch]))
			adobe_sum += abs(got - clamp(want_adobe[i * 4 + ch], 0, 1) * 255)
		}
	}
	vs_adobe := adobe_sum / f32(n * 3)
	log.infof("LUT profile on the CPU: max %.2f levels from lcms2 float, mean %.2f from Adobe RGB, max %.2f from P3", vs_lut, vs_adobe, vs_p3)
	testing.expectf(t, vs_lut <= 4, "off by %.2f levels from lcms2's float transform", vs_lut)
	testing.expectf(t, vs_adobe < 1, "mean %.2f levels from Adobe RGB", vs_adobe)
	testing.expectf(t, vs_p3 > 20, "only %.2f levels from P3: matrix/TRC tags used?", vs_p3)
}

@(test)
unsupported_profiles :: proc(t: ^testing.T) {
	for name in ([]string{"Generic CMYK Profile.icc", "Generic Lab Profile.icc", "Generic XYZ Profile.icc"}) {
		icc := load(name) or_continue
		defer delete(icc)
		p := build(icc)
		testing.expectf(t, p.status == .Unsupported, "%s: status %v", name, p.status)
	}
}

@(test)
damaged_profiles :: proc(t: ^testing.T) {
	junk := make([]u8, 600)
	defer delete(junk)
	for &b, i in junk do b = u8(i * 7919 >> 3)
	testing.expect_value(t, build(junk).status, Status.Damaged)
	testing.expect_value(t, build(nil).status, Status.Damaged)

	icc, icc_ok := load("Display P3.icc")
	if !icc_ok do return
	defer delete(icc)
	// Cut at every length: nothing crashes, and a profile cut inside its
	// header or tag table is never converted.
	for n in 0 ..< len(icc) {
		p := build(icc[:n])
		if n < 132 do testing.expectf(t, p.status == .Damaged, "cut at %d: status %v", n, p.status)
		destroy(&p)
	}
}

@(test)
lookup_caches :: proc(t: ^testing.T) {
	icc, icc_ok := load("Display P3.icc")
	if !icc_ok do return
	defer delete(icc)
	a := lookup(icc)
	b := lookup(icc)
	testing.expect_value(t, a.status, Status.Gpu)
	testing.expect(t, a.gpu != nil && a == b)
	testing.expect_value(t, lookup(nil), Profile{})
}

// The CPU path for stored thumbnails rounds to the same levels as the shader's
// math, give or take one.
@(test)
to_srgb_matches_shader_math :: proc(t: ^testing.T) {
	for name in ([]string{"Display P3.icc", "AdobeRGB1998.icc", "Generic Gray Profile.icc"}) {
		icc := load(name) or_continue
		defer delete(icc)
		p := build(icc)
		defer destroy(&p)
		if !testing.expect(t, p.status == .Gpu) do continue
		pixels: [dynamic]u8
		defer delete(pixels)
		for r := 0; r < 256; r += 5 {
			for g := 0; g < 256; g += 15 {
				for b := 0; b < 256; b += 15 do append(&pixels, u8(r), u8(g), u8(b), 255)
			}
		}
		src := make([]u8, len(pixels))
		defer delete(src)
		copy(src, pixels[:])
		to_srgb(p, pixels[:])
		worst: f32
		for i := 0; i < len(src); i += 4 {
			want := apply(p.gpu, {src[i], src[i + 1], src[i + 2]})
			for ch in 0 ..< 3 do worst = max(worst, abs(f32(pixels[i + ch]) - want[ch]))
			testing.expect_value(t, pixels[i + 3], 255)
		}
		log.infof("%-28s to_srgb max error %.2f levels", name, worst)
		testing.expectf(t, worst <= 1, "%s: off by %.2f levels", name, worst)
	}
}
