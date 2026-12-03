#+build darwin
package platform

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import "core:thread"

CAN_TRASH :: true
REVEAL_LABEL :: "Reveal in Finder"

// Moves a file or folder to the Trash. Returns "" on success, else why not,
// allocated with `allocator`.
trash :: proc(path: string, allocator := context.allocator) -> string {
	NS.scoped_autoreleasepool()
	ok, err := NS.FileManager_defaultManager()->trashItemAtURL(file_url(path), nil)
	if ok do return ""
	if err == nil do return strings.clone("unknown error", allocator)
	return strings.clone(err->localizedDescription()->odinString(), allocator)
}

// Opens a Finder window with the file selected. Through `open -R` rather
// than NSWorkspace's activateFileViewerSelectingURLs, which gives up when
// another event arrives while it waits for Finder: the release of the click
// or key that asked for it. On a thread of its own, so the window doesn't
// wait either.
reveal :: proc(path: string) {
	heap := runtime.heap_allocator()
	thread.create_and_start_with_poly_data(strings.clone(path, heap), proc(path: string) {
		heap := runtime.heap_allocator()
		defer delete(path, heap)
		state, out, errs, err := os.process_exec({command = {"/usr/bin/open", "-R", path}}, heap)
		defer delete(out, heap)
		defer delete(errs, heap)
		// No logger on this thread.
		if err != nil do fmt.eprintfln("can't reveal %s: %v", path, err)
		else if !state.success do fmt.eprintfln("can't reveal %s: %s", path, strings.trim_space(string(errs)))
	}, self_cleanup = true)
}

// Autoreleased.
@(private = "file")
file_url :: proc(path: string) -> ^NS.URL {
	s := NS.String.alloc()->initWithBytes(raw_data(path), NS.UInteger(len(path)), NS.UTF8StringEncoding)
	s->autorelease()
	return NS.URL_fileURLWithPath_(s)
}
