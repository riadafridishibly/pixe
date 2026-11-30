package platform

// Trackpad and wheel scroll events with gesture phases. SDL3 drops the phase
// information, so each OS fills this queue its own way (scroll_darwin.odin
// reads NSEvent; other platforms have no source yet and fall back to SDL).

Scroll_Phase :: enum u8 {
	None, // discrete wheel, or a momentum event
	Began,
	Changed,
	Ended,
	Cancelled,
}

Modifier :: enum u8 {
	Shift,
	Ctrl,
	Alt,
	Cmd, // Command on macOS, the Windows/Super key elsewhere
}

Scroll_Event :: struct {
	dx, dy:   f32, // points; positive dx means content moves right
	phase:    Scroll_Phase,
	momentum: Scroll_Phase, // OS-generated momentum after the fingers lift
	precise:  bool, // trackpad or Magic Mouse rather than a notched wheel
	mods:     bit_set[Modifier; u8], // held when the event happened
	inverted: bool, // dx, dy follow content ("natural" scrolling) rather than the device
	time:     f64, // seconds, monotonic
}

SCROLL_QUEUE_CAP :: 256

@(private)
scroll_queue: [SCROLL_QUEUE_CAP]Scroll_Event
@(private)
scroll_count: int

@(private)
scroll_push :: proc "contextless" (ev: Scroll_Event) {
	if scroll_count < SCROLL_QUEUE_CAP {
		scroll_queue[scroll_count] = ev
		scroll_count += 1
	}
}

@(private)
smart_zooms: int

// Smart zoom gestures (two-finger double-tap) since the last call. Main
// thread only, like scroll_drain.
smart_zoom_drain :: proc() -> int {
	n := smart_zooms
	smart_zooms = 0
	return n
}

// Events gathered since the last call. Only touched on the main thread:
// SDL pumps the OS event queue there, which is where they get recorded.
scroll_drain :: proc() -> []Scroll_Event {
	n := scroll_count
	scroll_count = 0
	return scroll_queue[:n]
}
