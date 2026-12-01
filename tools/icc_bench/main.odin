// Measures what converting embedded ICC profiles to sRGB with lcms2 on the CPU
// would cost, next to the JPEG decode itself (issue #35, step 4).
//
//   odin build tools/icc_bench -o:speed -out:build/icc_bench \
//     "-extra-linker-flags:-L$(brew --prefix)/lib"
//   build/icc_bench [--size=N] [--reps=N] [--threads=N] file.jpg...
//
// Single-threaded, each image is decoded `reps` times and transformed `reps`
// times; the medians are reported per image and per profile. With --threads,
// it also decodes all images across a pool twice, without and with the
// transform, and compares wall time, as the loader's workers would see it.
package icc_bench

import "core:c"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../../src/decode"

foreign import lcms "system:lcms2"

@(default_calling_convention = "c")
foreign lcms {
	cmsOpenProfileFromMem :: proc(mem: rawptr, size: u32) -> rawptr ---
	cmsCreate_sRGBProfile :: proc() -> rawptr ---
	cmsCloseProfile :: proc(p: rawptr) -> c.int ---
	cmsCreateTransform :: proc(input: rawptr, in_fmt: u32, output: rawptr, out_fmt: u32, intent: u32, flags: u32) -> rawptr ---
	cmsDeleteTransform :: proc(t: rawptr) ---
	cmsDoTransform :: proc(t: rawptr, input: rawptr, output: rawptr, n: u32) ---
	cmsIsMatrixShaper :: proc(p: rawptr) -> c.int ---
	cmsGetColorSpace :: proc(p: rawptr) -> u32 ---
	cmsGetProfileInfoASCII :: proc(p: rawptr, info: c.int, lang: cstring, country: cstring, buf: [^]u8, size: u32) -> u32 ---
}

TYPE_RGBA_8 :: 262297 // COLORSPACE_SH(PT_RGB)|EXTRA_SH(1)|CHANNELS_SH(3)|BYTES_SH(1)
INTENT_RELATIVE_COLORIMETRIC :: 1
cmsFLAGS_NOCACHE :: 0x40
cmsSigRgbData :: 0x52474220

Profile :: struct {
	desc:          string,
	matrix_shaper: bool,
	xform:         rawptr, // nil: not RGB or unreadable
	create_ms:     f64,
	images:        int,
	mp:            f64,
	decode_ms:     [dynamic]f64,
	xform_ms:      [dynamic]f64,
}

Image :: struct {
	path:    string,
	profile: ^Profile, // nil: no embedded profile
}

median :: proc(s: []f64) -> f64 {
	if len(s) == 0 do return 0
	t := slice.clone(s, context.temp_allocator)
	slice.sort(t)
	return t[len(t) / 2]
}

ms_since :: proc(t: time.Tick) -> f64 {return time.duration_milliseconds(time.tick_since(t))}

main :: proc() {
	size, reps, threads := 0, 3, 0
	files: [dynamic]string
	for a in os.args[1:] {
		switch {
		case strings.has_prefix(a, "--size="):
			size, _ = strconv.parse_int(a[7:])
		case strings.has_prefix(a, "--reps="):
			reps, _ = strconv.parse_int(a[7:])
		case strings.has_prefix(a, "--threads="):
			threads, _ = strconv.parse_int(a[10:])
		case:
			append(&files, a)
		}
	}
	if len(files) == 0 {
		fmt.eprintln("usage: icc_bench [--size=N] [--reps=N] [--threads=N] file.jpg...")
		os.exit(2)
	}
	reps = max(reps, 1)

	srgb := cmsCreate_sRGBProfile()
	profiles: map[u64]^Profile
	none := new(Profile)
	none.desc = "(no profile)"
	images: [dynamic]Image
	buf, scratch: []u8

	fmt.printfln("%-36s %-3s %9s %9s %9s %8s %6s", "profile", "m/s", "out MP", "decode", "lcms2", "MP/s", "ratio")
	for path in files {
		j, err, detail := decode.jpeg_open(path, size)
		delete(detail)
		if err != .None {
			fmt.eprintfln("%s: %s", path, decode.error_message(err))
			continue
		}
		defer decode.image_close(&j)

		need := j.w * j.h * 4
		if len(buf) < need {
			delete(buf)
			delete(scratch)
			buf, scratch = make([]u8, need), make([]u8, need)
		}

		// The profile.
		p := none
		if len(j.icc) > 0 {
			key := hash.fnv64a(j.icc)
			if q, ok := profiles[key]; ok {
				p = q
			} else {
				p = new(Profile)
				profiles[key] = p
				t := time.tick_now()
				h := cmsOpenProfileFromMem(raw_data(j.icc), u32(len(j.icc)))
				if h == nil {
					p.desc = "(unreadable)"
				} else {
					d: [128]u8
					n := cmsGetProfileInfoASCII(h, 0, "en", "US", &d[0], len(d))
					p.desc = strings.clone(string(d[:max(int(n), 1) - 1]))
					p.matrix_shaper = cmsIsMatrixShaper(h) != 0
					if cmsGetColorSpace(h) == cmsSigRgbData {
						p.xform = cmsCreateTransform(h, TYPE_RGBA_8, srgb, TYPE_RGBA_8, INTENT_RELATIVE_COLORIMETRIC, cmsFLAGS_NOCACHE)
					}
					cmsCloseProfile(h)
				}
				p.create_ms = ms_since(t)
			}
		}

		dms := make([]f64, reps, context.temp_allocator)
		ok := true
		for r in 0 ..< reps {
			t := time.tick_now()
			derr, ddetail := decode.image_decode(&j, buf[:need])
			dms[r] = ms_since(t)
			delete(ddetail)
			if derr != .None do ok = false
		}
		if !ok {
			fmt.eprintfln("%s: decode failed", path)
			continue
		}
		xms := make([]f64, reps, context.temp_allocator)
		if p.xform != nil {
			for r in 0 ..< reps {
				mem.copy(raw_data(scratch), raw_data(buf), need)
				t := time.tick_now()
				cmsDoTransform(p.xform, raw_data(scratch), raw_data(scratch), u32(j.w * j.h))
				xms[r] = ms_since(t)
			}
		}

		mp := f64(j.w * j.h) / 1e6
		d, x := median(dms), median(xms)
		p.images += 1
		p.mp += mp
		append(&p.decode_ms, d)
		if p.xform != nil do append(&p.xform_ms, x)
		append(&images, Image{path, p if p != none else nil})

		if p.xform != nil {
			fmt.printfln("%-36.36s %-3s %9.2f %7.1fms %7.1fms %8.0f %5.0f%%  %s", p.desc, "yes" if p.matrix_shaper else "no", mp, d, x, mp / x * 1000, x / d * 100, path)
		} else {
			fmt.printfln("%-36.36s %-3s %9.2f %7.1fms %9s %8s %6s  %s", p.desc, "", mp, d, "-", "-", "-", path)
		}
		free_all(context.temp_allocator)
	}

	fmt.println("\nper profile (medians over images)")
	fmt.printfln("%-36s %-3s %6s %8s %9s %9s %8s %6s %9s", "profile", "m/s", "images", "avg MP", "decode", "lcms2", "MP/s", "ratio", "create")
	all := make([dynamic]^Profile, 0, len(profiles) + 1)
	append(&all, none)
	for _, p in profiles do append(&all, p)
	slice.sort_by(all[:], proc(a, b: ^Profile) -> bool {return a.images > b.images})
	for p in all {
		if p.images == 0 do continue
		d := median(p.decode_ms[:])
		if p.xform != nil {
			// Ratio of the per-image medians, not median of ratios; close enough here.
			x := median(p.xform_ms[:])
			fmt.printfln("%-36.36s %-3s %6d %8.2f %7.1fms %7.1fms %8.0f %5.0f%% %7.2fms", p.desc, "yes" if p.matrix_shaper else "no", p.images, p.mp / f64(p.images), d, x, p.mp / f64(p.images) / x * 1000, x / d * 100, p.create_ms)
		} else {
			fmt.printfln("%-36.36s %-3s %6d %8.2f %7.1fms %9s", p.desc, "", p.images, p.mp / f64(p.images), d, "-")
		}
	}

	if threads > 0 do run_pool(images[:], size, threads)
}

Pool :: struct {
	images:    []Image,
	size:      int,
	transform: bool,
	next:      int, // atomic
	xform_ns:  i64, // atomic, summed across threads
}

pool_worker :: proc(s: ^Pool) {
	buf: []u8
	defer delete(buf)
	for {
		i := sync.atomic_add(&s.next, 1)
		if i >= len(s.images) do return
		img := s.images[i]
		j, err, detail := decode.jpeg_open(img.path, s.size)
		delete(detail)
		if err != .None do continue
		need := j.w * j.h * 4
		if len(buf) < need {
			delete(buf)
			buf = make([]u8, need)
		}
		_, ddetail := decode.image_decode(&j, buf[:need])
		delete(ddetail)
		if s.transform && img.profile != nil && img.profile.xform != nil {
			t := time.tick_now()
			cmsDoTransform(img.profile.xform, raw_data(buf), raw_data(buf), u32(j.w * j.h))
			sync.atomic_add(&s.xform_ns, i64(time.tick_since(t)))
		}
		decode.image_close(&j)
	}
}

run_pool :: proc(images: []Image, size, threads: int) {
	run :: proc(images: []Image, size, threads: int, transform: bool) -> (wall_s: f64, xform_s: f64) {
		s := Pool{images = images, size = size, transform = transform}
		t := time.tick_now()
		ts := make([]^thread.Thread, threads)
		defer delete(ts)
		for &th in ts do th = thread.create_and_start_with_poly_data(&s, pool_worker)
		for th in ts {
			thread.join(th)
			thread.destroy(th)
		}
		return time.duration_seconds(time.tick_since(t)), f64(s.xform_ns) / 1e9
	}
	converted := 0
	for img in images do if img.profile != nil && img.profile.xform != nil do converted += 1

	fmt.printfln("\npool: %d images (%d converted), %d threads, size %d", len(images), converted, threads, size)
	run(images, size, threads, false) // warm the file cache
	base, _ := run(images, size, threads, false)
	with, xs := run(images, size, threads, true)
	fmt.printfln("decode only       %6.2f s  %6.1f images/s", base, f64(len(images)) / base)
	fmt.printfln("decode + lcms2    %6.2f s  %6.1f images/s  (+%.0f%% wall, lcms2 %.2f s summed over threads)", with, f64(len(images)) / with, (with / base - 1) * 100, xs)
}
