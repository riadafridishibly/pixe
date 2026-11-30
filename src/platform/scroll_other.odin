#+build !darwin
package platform

// No phase source outside macOS yet. The caller uses SDL wheel events and
// ends the gesture after a short quiet period instead.
scroll_install :: proc() -> bool {
	return false
}
