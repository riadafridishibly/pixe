#+build !darwin
package platform

import "core:log"
import "core:path/filepath"
import "core:strings"
import SDL "vendor:sdl3"

// No trash outside macOS yet: the freedesktop.org trash and the Windows
// recycle bin each need their own code.
CAN_TRASH :: false
REVEAL_LABEL :: "Show in folder"

trash :: proc(path: string, allocator := context.allocator) -> string {
	return strings.clone("moving to the trash isn't supported on this system yet", allocator)
}

// Opens the folder holding the file; selecting the file itself needs each
// file manager's own way.
reveal :: proc(path: string) {
	url := strings.concatenate({"file://", filepath.dir(path)}, context.temp_allocator)
	if !SDL.OpenURL(strings.clone_to_cstring(url, context.temp_allocator)) {
		log.errorf("can't show %s in its folder: %s", path, SDL.GetError())
	}
}
