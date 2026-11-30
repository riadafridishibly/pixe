#+build !darwin
package platform

// No phase source outside macOS yet, so there is no trackpad swipe there:
// SDL wheel events only step between images.
scroll_install :: proc() -> bool {
	return false
}
