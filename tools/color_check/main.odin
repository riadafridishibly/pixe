// Renders JPEGs 1:1 through the viewer's quad pipelines, converting from their
// embedded color profile as the viewer does, and compares the result with the
// decoded pixels of a reference JPEG (issue #35).
//
//   odin build tools/color_check -out:build/color_check \
//     "-extra-linker-flags:-L$(brew --prefix)/lib -Wl,-rpath,$(brew --prefix)/lib"
//   build/color_check reference.jpg test.jpg...
//
// The reference is also rendered, which checks that the plain path passes
// pixels through unchanged. For converted images, the last columns compare
// the render with lcms2's float transform of the same decoded pixels, which
// leaves out the test image's own error (JPEG, 8-bit quantization).
package color_check

import "core:fmt"
import "core:os"

import "../../src/color"
import "../../src/decode"
import "../../src/gfx"
import SDL "vendor:sdl3"

foreign import lcms "system:lcms2"

@(default_calling_convention = "c")
foreign lcms {
	cmsOpenProfileFromMem :: proc(mem: rawptr, size: u32) -> rawptr ---
	cmsCreate_sRGBProfile :: proc() -> rawptr ---
	cmsCloseProfile :: proc(h: rawptr) -> i32 ---
	cmsCreateTransform :: proc(input: rawptr, in_fmt: u32, output: rawptr, out_fmt: u32, intent: u32, flags: u32) -> rawptr ---
	cmsDoTransform :: proc(t: rawptr, input: rawptr, output: rawptr, n: u32) ---
	cmsDeleteTransform :: proc(t: rawptr) ---
}

TYPE_RGBA_8 :: 0x40099
TYPE_RGBA_FLT :: 0x44009C

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: color_check reference.jpg [test.jpg...]")
		os.exit(2)
	}
	if !SDL.Init({.VIDEO}) {
		fmt.eprintln("SDL_Init:", SDL.GetError())
		os.exit(1)
	}
	defer SDL.Quit()
	window := SDL.CreateWindow("color_check", 64, 64, {.HIDDEN})
	r: gfx.Renderer
	if window == nil || !gfx.init(&r, window) {
		fmt.eprintln("no GPU renderer")
		os.exit(1)
	}
	defer gfx.destroy(&r)

	ref, rw, rh, ok := decoded(os.args[1])
	if !ok do os.exit(1)
	defer delete(ref)
	fmt.printfln("%-28s %-11s %6s %9s %9s %9s %9s   %s", "file", "profile", "max", "mean", "=0", "<=1", "<=2", "vs lcms2: max, mean")
	failed := false
	for path in os.args[1:] {
		px, w, h, status, icc, rok := render(&r, path)
		defer delete(icc)
		if !rok {
			failed = true
			continue
		}
		defer delete(px)
		if w != rw || h != rh {
			fmt.eprintfln("%s: %dx%d, reference is %dx%d", path, w, h, rw, rh)
			failed = true
			continue
		}
		hist: [256]int
		sum := 0
		worst := 0
		for i in 0 ..< w * h {
			for ch in 0 ..< 3 {
				d := abs(int(px[i * 4 + ch]) - int(ref[i * 4 + ch]))
				hist[d] += 1
				sum += d
				worst = max(worst, d)
			}
		}
		n := f64(w * h * 3)
		pct :: proc(hist: [256]int, upto: int, n: f64) -> f64 {
			c := 0
			for d in 0 ..= upto do c += hist[d]
			return f64(c) / n * 100
		}
		fmt.printf("%-28s %-11v %6d %9.4f %8.3f%% %8.3f%% %8.3f%%", base(path), status, worst, f64(sum) / n, pct(hist, 0, n), pct(hist, 1, n), pct(hist, 2, n))
		if status == .Gpu || status == .Cpu {
			lmax, lmean := vs_lcms2(path, icc, px)
			fmt.printf("   %d, %.4f", lmax, lmean)
		}
		fmt.println()
	}
	if failed do os.exit(1)
}

base :: proc(path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 do if path[i] == '/' do return path[i + 1:]
	return path
}

decoded :: proc(path: string) -> (px: []u8, w, h: int, ok: bool) {
	j, err, detail := decode.image_open(path, 0)
	delete(detail)
	if err != .None {
		fmt.eprintfln("%s: %s", path, decode.error_message(err))
		return
	}
	defer decode.image_close(&j)
	px = make([]u8, j.w * j.h * 4)
	derr, ddetail := decode.image_decode(&j, px)
	delete(ddetail)
	if derr != .None {
		delete(px)
		return nil, 0, 0, false
	}
	return px, j.w, j.h, true
}

// The largest and mean difference in levels between `px` and lcms2's float
// conversion of the file's decoded pixels to sRGB.
vs_lcms2 :: proc(path: string, icc: []u8, px: []u8) -> (worst: int, mean: f64) {
	src, _, _, ok := decoded(path)
	if !ok do return -1, 0
	defer delete(src)
	hp := cmsOpenProfileFromMem(raw_data(icc), u32(len(icc)))
	srgb := cmsCreate_sRGBProfile()
	xf := cmsCreateTransform(hp, TYPE_RGBA_8, srgb, TYPE_RGBA_FLT, 1, 0)
	defer {
		cmsDeleteTransform(xf)
		cmsCloseProfile(hp)
		cmsCloseProfile(srgb)
	}
	n := len(src) / 4
	out := make([]f32, n * 4)
	defer delete(out)
	cmsDoTransform(xf, raw_data(src), raw_data(out), u32(n))
	sum := 0
	for i in 0 ..< n {
		for ch in 0 ..< 3 {
			want := int(clamp(out[i * 4 + ch], 0, 1) * 255 + 0.5)
			d := abs(int(px[i * 4 + ch]) - want)
			worst = max(worst, d)
			sum += d
		}
	}
	return worst, f64(sum) / f64(n * 3)
}

// RGBA8 as the swapchain would receive it, and a copy of the file's profile.
render :: proc(r: ^gfx.Renderer, path: string) -> (px: []u8, w, h: int, status: color.Status, icc: []u8, ok: bool) {
	j, err, detail := decode.image_open(path, 0)
	delete(detail)
	if err != .None {
		fmt.eprintfln("%s: %s", path, decode.error_message(err))
		return
	}
	defer decode.image_close(&j)
	w, h = j.w, j.h
	profile := color.lookup(j.icc)
	status = profile.status
	icc = make([]u8, len(j.icc))
	copy(icc, j.icc)

	s, mapped, sok := gfx.staging_create(r.device, w, h)
	if !sok do return
	// As the loader does: decode to the heap first when lcms2 converts, since
	// the mapped upload buffer is slow to read.
	derr: decode.Error
	ddetail: string
	if status == .Cpu {
		tmp := make([]u8, len(mapped))
		defer delete(tmp)
		derr, ddetail = decode.image_decode(&j, tmp)
		if derr == .None do color.convert(profile, tmp, mapped)
	} else {
		derr, ddetail = decode.image_decode(&j, mapped)
	}
	delete(ddetail)
	gfx.staging_unmap(r.device, s)
	if derr != .None {
		gfx.staging_release(r.device, &s)
		return
	}
	tex, tok := gfx.texture_from_staging(r, &s)
	if !tok do return
	defer gfx.texture_destroy(r, &tex)

	format := SDL.GetGPUSwapchainTextureFormat(r.device, r.window)
	target := SDL.CreateGPUTexture(r.device, {
		type = .D2, format = format, usage = {.COLOR_TARGET},
		width = u32(w), height = u32(h), layer_count_or_depth = 1, num_levels = 1,
	})
	defer SDL.ReleaseGPUTexture(r.device, target)
	size := u32(w * h * 4)
	dl := SDL.CreateGPUTransferBuffer(r.device, {usage = .DOWNLOAD, size = size})
	defer SDL.ReleaseGPUTransferBuffer(r.device, dl)

	r.cmd = SDL.AcquireGPUCommandBuffer(r.device)
	ct := SDL.GPUColorTargetInfo{texture = target, clear_color = {0, 0, 0, 1}, load_op = .CLEAR, store_op = .STORE}
	r.pass = SDL.BeginGPURenderPass(r.cmd, &ct, 1, nil)
	r.bound = nil
	gfx.draw_quad(r, tex, {0, 0, 1, 1}, 1, gfx.UV_FULL, profile.gpu)
	SDL.EndGPURenderPass(r.pass)
	r.pass = nil
	cp := SDL.BeginGPUCopyPass(r.cmd)
	SDL.DownloadFromGPUTexture(cp, {texture = target, w = u32(w), h = u32(h), d = 1}, {transfer_buffer = dl})
	SDL.EndGPUCopyPass(cp)
	fence := SDL.SubmitGPUCommandBufferAndAcquireFence(r.cmd)
	r.cmd = nil
	_ = SDL.WaitForGPUFences(r.device, true, &fence, 1)
	SDL.ReleaseGPUFence(r.device, fence)

	src := ([^]u8)(SDL.MapGPUTransferBuffer(r.device, dl, false))[:size]
	px = make([]u8, size)
	copy(px, src)
	SDL.UnmapGPUTransferBuffer(r.device, dl)
	if format == .B8G8R8A8_UNORM {
		for i := 0; i < len(px); i += 4 do px[i], px[i + 2] = px[i + 2], px[i]
	} else if format != .R8G8B8A8_UNORM {
		fmt.eprintfln("unexpected swapchain format %v", format)
		delete(px)
		return nil, 0, 0, status, icc, false
	}
	return px, w, h, status, icc, true
}
