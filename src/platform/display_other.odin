#+build !darwin
package platform

// No focused-screen query yet; the caller falls back to the mouse position.
focused_screen_center :: proc() -> (x, y: f32, ok: bool) {
	return
}

activate_app :: proc() {}
