package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"

// Thumbnail throughput: decode every JPEG at the smallest DCT scale that still
// covers `opts.size`, across the worker pool, and report images per second.
// Needs no window or GPU, so it runs over SSH on the Linux box too.
run_bench :: proc(paths: []string, opts: Options) {
	threads := opts.threads if opts.threads > 0 else max(1, os.get_processor_core_count() - 1)

	l: Loader
	loader_init(&l, threads)
	defer loader_destroy(&l)

	t0 := time.tick_now()
	for p, i in paths do loader_request(&l, p, i, opts.size)

	times := make([dynamic]f64, 0, len(paths))
	defer delete(times)
	failed := 0
	pixels := 0
	batch: [dynamic]Decode_Result
	defer delete(batch)
	for len(times) + failed < len(paths) {
		loader_drain(&l, &batch)
		for &r in batch {
			if r.err != .None {
				fmt.eprintfln("%v: %s", r.err, paths[r.index])
				failed += 1
			} else {
				append(&times, r.decode_ms)
				pixels += r.w * r.h
			}
			result_destroy(&l, &r)
		}
		clear(&batch)
		time.sleep(time.Millisecond)
	}
	wall := time.duration_seconds(time.tick_since(t0))

	slice.sort(times[:])
	pct :: proc(s: []f64, p: f64) -> f64 {
		return s[min(len(s) - 1, int(p * f64(len(s))))] if len(s) > 0 else 0
	}
	fmt.printfln("%d images (%d failed), %d threads, size %d", len(paths), failed, threads, opts.size)
	fmt.printfln("wall %.2f s, %.1f images/s, %.1f output MP/s", wall, f64(len(times)) / wall, f64(pixels) / 1e6 / wall)
	fmt.printfln("per image ms: p50 %.1f  p90 %.1f  max %.1f", pct(times[:], 0.5), pct(times[:], 0.9), pct(times[:], 1))
}
