#+build linux, freebsd, openbsd, netbsd, darwin
package library

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// A folder that can be listed but not searched (r--) gives names whose stat
// fails. Its images are left out and the folder counts as an error, rather
// than the images disappearing without a trace.
@(test)
unstattable_images_count_as_errors :: proc(t: ^testing.T) {
	if posix.geteuid() == 0 do return // root can stat anything
	context.allocator = runtime.heap_allocator()
	base, _ := os.temp_directory(context.temp_allocator)
	root := fmt.tprintf("%s/pixe-stat-error-test", base)
	locked := fmt.tprintf("%s/locked", root)
	clocked := strings.clone_to_cstring(locked, context.temp_allocator)
	_ = posix.chmod(clocked, {.IRUSR, .IWUSR, .IXUSR})
	_ = os.remove_all(root)
	defer os.remove_all(root)
	defer posix.chmod(clocked, {.IRUSR, .IWUSR, .IXUSR})
	testing.expect(t, os.make_directory_all(locked) == nil)
	for f in ([]string{"a.jpg", "locked/b.jpg", "locked/notes.txt"}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", root, f), []u8{}) == nil)
	}
	testing.expect(t, posix.chmod(clocked, {.IRUSR}) == .OK)

	s: Scanner
	scan_start(&s, {root}, true)
	scan_wait(&s)
	p := scan_progress(&s)
	testing.expect_value(t, len(s.list.entries), 1) // a.jpg
	testing.expect_value(t, p.errors, 1)
	testing.expect_value(t, p.files, 2) // a.jpg and notes.txt, not b.jpg
	scan_destroy(&s)
}
