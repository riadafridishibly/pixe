// pixe-remote: what `pixe host:path` runs on the host over ssh (#57). Built
// for Linux and linked statically against musl (build.sh), so it runs
// whatever libc the host has. src/remote uploads it and starts it.
//
//   pixe-remote scan <folder, hex-encoded>
//
// writes REMOTE_MAGIC, then the records in src/library/remote.odin. The
// folder is hex-encoded so no shell between here and pixe has to quote it.
// Exits with 3 when the folder can't be listed.
package helper

import "core:bufio"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "../library"

PROGRESS_INTERVAL :: 250 * time.Millisecond

out: library.Record_Writer

main :: proc() {
	if len(os.args) != 3 || os.args[1] != "scan" {
		fmt.eprintln("usage: pixe-remote scan <folder, hex-encoded>")
		os.exit(2)
	}
	raw, ok := hex.decode(transmute([]u8)os.args[2])
	if !ok {
		fmt.eprintln("pixe-remote: bad folder argument")
		os.exit(2)
	}
	root := string(raw)
	// The shell that would expand ~ never sees the path.
	if root == "~" || strings.has_prefix(root, "~/") {
		root = strings.concatenate({os.get_env("HOME", context.allocator), root[1:]})
	}
	abs, err := os.get_absolute_path(root, context.allocator)
	if err != nil || !os.is_directory(abs) {
		fmt.eprintfln("%s: %s", root, "not a folder" if os.exists(abs) else "no such folder")
		os.exit(3)
	}

	bufio.writer_init(&out.w, os.to_writer(os.stdout), 64 * 1024)
	bufio.writer_write_string(&out.w, library.REMOTE_MAGIC)

	s: library.Scanner
	s.on_folder = proc(dir: string, names: []library.Found) {library.write_folder(&out, dir, names)}
	library.scan_start(&s, {abs}, true)
	for !library.scan_done(&s) && out.err == nil {
		time.sleep(PROGRESS_INTERVAL)
		library.write_progress(&out, library.scan_progress(&s), false)
		free_all(context.temp_allocator)
	}
	if out.err != nil do os.exit(1) // pixe went away
	library.scan_wait(&s)
	library.write_progress(&out, library.scan_progress(&s), true)
	os.exit(0 if out.err == nil else 1)
}
