#+build darwin
package platform

import "core:strings"
import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"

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

// Opens a Finder window with the file selected.
reveal :: proc(path: string) {
	NS.scoped_autoreleasepool()
	urls := [1]NS.id{(NS.id)(file_url(path))}
	list := (^NS.Array)(NS.Array_arrayWithObjects_count(&urls[0], 1))
	AK.Workspace_sharedWorkspace()->activateFileViewerSelectingURLs(list)
}

// Autoreleased.
@(private = "file")
file_url :: proc(path: string) -> ^NS.URL {
	s := NS.String.alloc()->initWithBytes(raw_data(path), NS.UInteger(len(path)), NS.UTF8StringEncoding)
	s->autorelease()
	return NS.URL_fileURLWithPath_(s)
}
