#+build !windows
package library

import "core:strings"
import "core:sync"
import "core:sys/posix"

// Lists one folder. Image names go to `names` (temp allocator), subfolders to
// `subdirs` as owned full paths when the job is recursive. The type comes from
// readdir; only symlinks and filesystems that don't report types get a stat.
@(private)
read_dir :: proc(s: ^Scanner, job: Dir_Job, names, subdirs: ^[dynamic]string) -> (files: int, ok: bool) {
	d := posix.opendir(strings.clone_to_cstring(job.path, context.temp_allocator))
	if d == nil do return 0, false
	defer posix.closedir(d)

	for !sync.atomic_load(&s.cancel) {
		e := posix.readdir(d)
		if e == nil do break
		cname := cstring(raw_data(e.d_name[:]))
		name := string(cname)
		// Also skips "." and "..", and the "._" files macOS leaves on other filesystems.
		if len(name) == 0 || name[0] == '.' do continue

		type := e.d_type
		if type == .LNK && !is_supported(name) do continue // links to folders are not followed
		if type == .LNK || type == .UNKNOWN {
			st: posix.stat_t
			flags := posix.AT_Flags{} if type == .LNK else {.SYMLINK_NOFOLLOW}
			if posix.fstatat(posix.dirfd(d), cname, &st, flags) != .OK do continue
			switch {
			case posix.S_ISREG(st.st_mode):
				type = .REG
			case posix.S_ISDIR(st.st_mode) && type == .UNKNOWN:
				type = .DIR
			case:
				continue
			}
		}

		#partial switch type {
		case .DIR:
			if job.recursive do append(subdirs, join(job.path, name))
		case .REG:
			files += 1
			if is_supported(name) && !(job.skip_start && name == s.skip_name) {
				append(names, strings.clone(name, context.temp_allocator))
			}
		}
	}
	return files, true
}
