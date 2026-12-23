package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"
import "decode"
import "library"

// Thumbnail throughput: decode every JPEG at the smallest DCT scale that still
// covers `opts.size`, across the worker pool, and report images per second.
// Needs no window or GPU, so it runs over SSH on the Linux box too.
run_bench :: proc(opts: Options) -> bool {
	scan := library.Scanner{hidden = opts.hidden, no_skip = opts.no_skip, min_size = opts.min_size, skip_kinds = opts.skip_kinds}
	library.scan_start(&scan, opts.inputs[:], !opts.no_recursive, opts.scan_threads)
	defer library.scan_destroy(&scan)
	library.scan_wait(&scan)
	list := &scan.list
	n := library.list_len(list)
	if n == 0 {
		fmt.eprintln("no JPEG files found")
		return false
	}
	p := library.scan_progress(&scan)
	fmt.printfln("scan %.0f ms: %d folders, %d files, %d images", p.seconds * 1000, p.dirs, p.files, n)

	threads := opts.threads if opts.threads > 0 else max(1, os.get_processor_core_count() - 1)

	l: Loader
	loader_init(&l, threads)
	defer loader_destroy(&l)

	t0 := time.tick_now()
	for id in list.order do loader_request(&l, library.path(list, int(id)), int(id), 0, opts.size)

	times := make([dynamic]f64, 0, n)
	defer delete(times)
	failed := 0
	pixels := 0
	batch: [dynamic]Decode_Result
	defer delete(batch)
	for len(times) + failed < n {
		loader_drain(&l, &batch)
		for &r in batch {
			if r.err != .None {
				fmt.eprintfln("%s: %s %s", library.path(list, r.id, context.temp_allocator), decode.error_message(r.err), r.detail)
				failed += 1
			} else {
				if r.warning != "" do fmt.eprintfln("%s: %s", library.path(list, r.id, context.temp_allocator), r.warning)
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
	fmt.printfln("%d images (%d failed), %d threads, size %d", n, failed, threads, opts.size)
	fmt.printfln("wall %.2f s, %.1f images/s, %.1f output MP/s", wall, f64(len(times)) / wall, f64(pixels) / 1e6 / wall)
	fmt.printfln("per image ms: p50 %.1f  p90 %.1f  max %.1f", pct(times[:], 0.5), pct(times[:], 0.9), pct(times[:], 1))
	return true
}
