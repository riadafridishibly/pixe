#+build windows
package library

import "core:os"
import "core:strings"
import "core:sync"

// Same contract as the POSIX version. FindNextFile already returns the type,
// so core:os's iterator costs no extra syscalls here.
@(private)
read_dir :: proc(s: ^Scanner, job: Dir_Job, names, subdirs: ^[dynamic]string) -> (files: int, ok: bool) {
	f, err := os.open(job.path)
	if err != nil do return 0, false
	defer os.close(f)
	it := os.read_directory_iterator_create(f)
	defer os.read_directory_iterator_destroy(&it)

	for fi in os.read_directory_iterator(&it) {
		if sync.atomic_load(&s.cancel) do break
		if len(fi.name) == 0 || fi.name[0] == '.' do continue
		#partial switch fi.type {
		case .Directory:
			if job.recursive do append(subdirs, join(job.path, fi.name))
		case .Regular:
			files += 1
			if is_supported(fi.name) && !(job.skip_start && fi.name == s.skip_name) {
				append(names, strings.clone(fi.name, context.temp_allocator))
			}
		}
	}
	return files, true
}
