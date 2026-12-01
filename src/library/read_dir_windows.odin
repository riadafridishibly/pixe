#+build windows
package library

import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// Same contract as the POSIX version. FindNextFile already returns the type,
// size and time, so core:os's iterator costs no extra syscalls here.
@(private)
read_dir :: proc(s: ^Scanner, job: Dir_Job, names: ^[dynamic]Found, subdirs: ^[dynamic]string) -> (files: int, ok: bool) {
	f, err := os.open(job.path)
	if err != nil do return 0, false
	defer os.close(f)
	it := os.read_directory_iterator_create(f)
	defer os.read_directory_iterator_destroy(&it)

	for fi in os.read_directory_iterator(&it) {
		if sync.atomic_load(&s.cancel) do break
		if skip_entry(s, fi.name) do continue
		#partial switch fi.type {
		case .Directory:
			if job.recursive && !skip_dir(s, job.path, fi.name) do append(subdirs, join(job.path, fi.name))
		case .Regular:
			if is_cache_tag(job, fi.name) {
				drop_folder(names, subdirs)
				return 0, true
			}
			files += 1
			if is_supported(fi.name) && fi.size >= s.min_size && !(job.skip_start && fi.name == s.skip_name) {
				stat := Stat{fi.size, time.to_unix_nanoseconds(fi.modification_time)}
				append(names, Found{name = strings.clone(fi.name, context.temp_allocator), stat = stat})
			}
		}
	}
	return files, true
}
