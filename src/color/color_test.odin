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
	cmsCreateTransform :: proc(input: rawptr, in_fmt: u32, output: rawptr, out_fmt: u32, intent: u32, flags: u32) -> rawptr ---
	cmsDoTransform :: proc(t: rawptr, input: rawptr, output: rawptr, n: u32) ---
	cmsDeleteTransform :: proc(t: rawptr) ---
	cmsSaveProfileToMem :: proc(h: rawptr, mem: rawptr, size: ^u32) -> c.int ---
}

@(private = "file") TYPE_RGB_FLT :: 0x0044001C
@(private = "file") TYPE_GRAY_FLT :: 0x0043000C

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
		xf, status := build(icc)
		defer free(xf)
		if !testing.expectf(t, status == .Converted, "%s: status %v", tc.name, status) do continue
		err := max_error(xf, icc, tc.gray)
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
		xf, status := build(icc)
		testing.expectf(t, status == .None && xf == nil, "%s: status %v", name, status)
	}

	h := cmsCreate_sRGBProfile()
	defer cmsCloseProfile(h)
	size: u32
	cmsSaveProfileToMem(h, nil, &size)
	icc := make([]u8, size)
	defer delete(icc)
	cmsSaveProfileToMem(h, raw_data(icc), &size)
	xf, status := build(icc)
	testing.expect_value(t, status, Status.None)
	testing.expect(t, xf == nil)
}

@(test)
unsupported_profiles :: proc(t: ^testing.T) {
	for name in ([]string{"Generic CMYK Profile.icc", "Generic Lab Profile.icc", "Generic XYZ Profile.icc"}) {
		icc := load(name) or_continue
		defer delete(icc)
		_, status := build(icc)
		testing.expectf(t, status == .Unsupported, "%s: status %v", name, status)
	}
}

@(test)
damaged_profiles :: proc(t: ^testing.T) {
	junk := make([]u8, 600)
	defer delete(junk)
	for &b, i in junk do b = u8(i * 7919 >> 3)
	_, status := build(junk)
	testing.expect_value(t, status, Status.Damaged)
	_, status = build(nil)
	testing.expect_value(t, status, Status.Damaged)

	icc, ok := load("Display P3.icc")
	if !ok do return
	defer delete(icc)
	// Cut at every length: nothing crashes, and a profile cut inside its
	// header or tag table is never converted.
	for n in 0 ..< len(icc) {
		xf, s := build(icc[:n])
		free(xf)
		if n < 132 do testing.expectf(t, s == .Damaged, "cut at %d: status %v", n, s)
	}
}

@(test)
lookup_caches :: proc(t: ^testing.T) {
	icc, ok := load("Display P3.icc")
	if !ok do return
	defer delete(icc)
	a, sa := lookup(icc)
	b, sb := lookup(icc)
	testing.expect_value(t, sa, Status.Converted)
	testing.expect_value(t, sb, Status.Converted)
	testing.expect(t, a != nil && a == b)
	none, s := lookup(nil)
	testing.expect(t, none == nil && s == .None)
}

