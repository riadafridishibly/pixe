#+build darwin
package platform

import "base:intrinsics"
import AK "vendor:darwin/AppKit"

// Installs an NSEvent local monitor for scroll wheel events. It records the
// phase and momentum phase that SDL discards, then passes the event on so
// SDL still sees it. It also counts smart zoom (two-finger double-tap),
// which SDL ignores. Returns true when phase-aware events are available.
scroll_install :: proc() -> bool {
	handler := intrinsics.objc_block(proc "c" (ev: ^AK.Event) -> ^AK.Event {
		if ev->type() == .SmartMagnify {
			smart_zooms += 1
			return ev
		}
		dx, dy := ev->scrollingDelta()
		scroll_push(Scroll_Event {
			dx       = f32(dx),
			dy       = f32(dy),
			phase    = to_phase(ev->phase()),
			momentum = to_phase(ev->momentumPhase()),
			precise  = ev->hasPreciseScrollingDeltas(),
			mods     = to_mods(ev->modifierFlags()),
			inverted = ev->isDirectionInvertedFromDevice(),
			time     = f64(ev->timestamp()),
		})
		return ev
	})
	monitor := AK.Event_addLocalMonitorForEventsMatchingMask({.ScrollWheel, .SmartMagnify}, handler)
	return monitor != nil
}

@(private = "file")
to_mods :: proc "contextless" (f: AK.EventModifierFlags) -> (m: bit_set[Modifier; u8]) {
	if .Shift in f do m += {.Shift}
	if .Control in f do m += {.Ctrl}
	if .Option in f do m += {.Alt}
	if .Command in f do m += {.Cmd}
	return
}

@(private = "file")
to_phase :: proc "contextless" (p: AK.EventPhase) -> Scroll_Phase {
	switch {
	case .Began in p:
		return .Began
	case .Changed in p:
		return .Changed
	case .Ended in p:
		return .Ended
	case .Cancelled in p:
		return .Cancelled
	}
	return .None
}
