package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:strings"
import "core:time"
import "platform"

// Reports a main thread that stops coming back to the event loop: the stage
// of the loop it is stuck in, the viewer state and the last inputs. With
// --stats it also takes a stack sample of the process (macOS `sample`).
// The report reads main-thread state without locking; it only runs after the
// loop has made no progress for STALL_AFTER, and it's a debugging aid.
// Moving or resizing the window can hold the main thread inside the OS event
// loop for a while, which shows up here as a stall in the Events stage.

STALL_AFTER :: 2 * time.Second
INPUT_RING :: 64

// Only the macOS report uses these.
_ :: os
_ :: strings

Loop_Stage :: enum u8 {
	Wait,
	Events,
	Scroll,
	Scan,
	Results,
	Animate,
	Render,
}

Input_Kind :: enum u8 {
	Scroll,
	Pinch,
	Key,
	Mouse_Down,
	Mouse_Up,
	Smart_Zoom,
	Go, // the current image changed
}

Input_Record :: struct {
	time:     time.Tick,
	kind:     Input_Kind,
	x, y:     f32, // scroll deltas, pinch scale, key scancode, button
	phase:    platform.Scroll_Phase,
	momentum: platform.Scroll_Phase,
	mods:     bit_set[platform.Modifier; u8],
	precise:  bool,
	pos:      int, // Go: the new position
}

Watchdog :: struct {
	beat:   u64, // atomic, bumped at every stage of the main loop
	stage:  Loop_Stage, // atomic
	quit:   bool, // atomic
	thread: ^thread.Thread,
	viewer: ^Viewer,
	sample: bool,
	// Written by the main thread; read by the watchdog only once the main
	// thread has stopped moving.
	inputs: [INPUT_RING]Input_Record,
	head:   int,
	count:  int,
}

watchdog_start :: proc(w: ^Watchdog, v: ^Viewer, sample: bool) {
	w.viewer = v
	w.sample = sample
	w.thread = thread.create_and_start_with_data(w, watch)
}

watchdog_stop :: proc(w: ^Watchdog) {
	if w.thread == nil do return
	sync.atomic_store(&w.quit, true)
	thread.join(w.thread)
	thread.destroy(w.thread)
	w.thread = nil
}

watchdog_mark :: proc(w: ^Watchdog, stage: Loop_Stage) {
	sync.atomic_store(&w.stage, stage)
	sync.atomic_add(&w.beat, 1)
}

watchdog_input :: proc(w: ^Watchdog, r: Input_Record) {
	r := r
	r.time = time.tick_now()
	w.inputs[w.head] = r
	w.head = (w.head + 1) % INPUT_RING
	w.count = min(w.count + 1, INPUT_RING)
}

@(private = "file")
watch :: proc(data: rawptr) {
	w := (^Watchdog)(data)
	last := sync.atomic_load(&w.beat)
	since := time.tick_now()
	reported := false
	for !sync.atomic_load(&w.quit) {
		time.sleep(200 * time.Millisecond)
		if b := sync.atomic_load(&w.beat); b != last {
			if reported do fmt.eprintln("pixe watchdog: main loop running again")
			last, since, reported = b, time.tick_now(), false
		} else if !reported && time.tick_since(since) >= STALL_AFTER {
			reported = true
			report(w, time.tick_since(since))
		}
		free_all(context.temp_allocator)
	}
}

@(private = "file")
report :: proc(w: ^Watchdog, stuck: time.Duration) {
	v := w.viewer
	stage := sync.atomic_load(&w.stage)
	fmt.eprintfln("\npixe watchdog: main loop stuck for %.1f s in stage %v", time.duration_seconds(stuck), stage)
	fmt.eprintfln("  list: n=%d cur=%d scanning=%v results queued=%d slots=%d", v.n, v.cur, v.scanning, len(v.results), len(v.slots))
	fmt.eprintfln("  strip: state=%v offset=%.4f velocity=%.4f visible=%v side_fade=%.3f gesture=%v locked=%v horizontal=%v",
		v.state, v.offset, v.velocity, v.strip_visible, v.side_fade, v.gesture, v.locked, v.horizontal)
	fmt.eprintfln("  view: zoom=%.4f pan=%v turns=%d animating=%v target=%.4f vel=%.4f dragging=%v",
		v.view.zoom, v.view.pan, v.view.turns, v.view.animating, v.view.target, v.view.vel, v.view.dragging)
	fmt.eprintfln("  window: %.0fx%.0f px, %.0fx%.0f pt", v.pix_w, v.pix_h, v.pts_w, v.pts_h)

	now := time.tick_now()
	fmt.eprintfln("  last %d inputs, oldest first (seconds before now):", w.count)
	for i in 0 ..< w.count {
		r := w.inputs[(w.head - w.count + i + INPUT_RING) % INPUT_RING]
		ago := time.duration_seconds(time.tick_diff(r.time, now))
		switch r.kind {
		case .Scroll:
			mods := ""
			for m in r.mods do mods = fmt.tprintf("%s %v", mods, m)
			fmt.eprintfln("    %7.3f scroll dx=%.2f dy=%.2f phase=%v momentum=%v precise=%v mods=[%s]",
				ago, r.x, r.y, r.phase, r.momentum, r.precise, mods[1:] if len(mods) > 0 else "")
		case .Pinch:
			fmt.eprintfln("    %7.3f pinch scale=%.4f", ago, r.x)
		case .Key:
			fmt.eprintfln("    %7.3f key scancode=%.0f", ago, r.x)
		case .Mouse_Down, .Mouse_Up:
			fmt.eprintfln("    %7.3f %v button=%.0f clicks=%.0f", ago, r.kind, r.x, r.y)
		case .Smart_Zoom:
			fmt.eprintfln("    %7.3f smart zoom", ago)
		case .Go:
			fmt.eprintfln("    %7.3f go -> %d", ago, r.pos)
		}
	}

	when ODIN_OS == .Darwin {
		if !w.sample do return
		pid := os.get_pid()
		// $TMPDIR is a per-user folder on macOS, unlike /tmp.
		dir := os.get_env("TMPDIR", context.temp_allocator)
		if dir == "" do dir = "/tmp"
		path := fmt.tprintf("%s/pixe-hang-%d.txt", strings.trim_right(dir, "/"), pid)
		fmt.eprintfln("  sampling the process for 2 s into %s ...", path)
		state, out, errs, err := os.process_exec({command = {"/usr/bin/sample", fmt.tprint(pid), "2", "-file", path}}, context.temp_allocator)
		if err != nil || !state.success {
			fmt.eprintfln("  sample failed: %v %s", err, string(errs))
		} else {
			fmt.eprintfln("  stack sample written to %s", path)
		}
		_ = out
	}
}
