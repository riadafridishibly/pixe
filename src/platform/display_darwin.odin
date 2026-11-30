#+build darwin
package platform

import AK "vendor:darwin/AppKit"

// Center of the screen that has keyboard focus (NSScreen.main), in SDL's
// global coordinates: points, origin at the top left of the primary screen.
// Call after SDL_Init(VIDEO) so NSApplication exists.
focused_screen_center :: proc() -> (x, y: f32, ok: bool) {
	main := AK.Screen_mainScreen()
	screens := AK.Screen_screens()
	if main == nil || screens == nil || screens->count() == 0 do return
	primary := (^AK.Screen)(screens->objectAtIndex(0))
	f := main->frame()
	// Cocoa puts the origin at the bottom left of the primary screen, y up.
	x = f32(f.origin.x + f.size.width / 2)
	y = f32(primary->frame().size.height - (f.origin.y + f.size.height / 2))
	return x, y, true
}
