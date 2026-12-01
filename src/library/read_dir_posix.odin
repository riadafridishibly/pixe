#+build linux, freebsd, openbsd, netbsd, darwin
package library

import "core:strings"
import "core:sync"
import "core:sys/posix"

// Lists one folder. Images go to `names` (temp allocator), subfolders to
// `subdirs` as owned full paths when the job is recursive. The type comes from
// readdir; images get a stat for their size and time, and so do symlinks and
// entries on filesystems that don't report types. A cache folder the walk
// came across (is_cache_tag) gives nothing. `ok` is false when the folder
// couldn't be read to the end, or an image in it couldn't be stat'ed.
@(private)
read_dir :: proc(s: ^Scanner, job: Dir_Job, names: ^[dynamic]Found, subdirs: ^[dynamic]string) -> (files: int, ok: bool) {
	d := posix.opendir(strings.clone_to_cstring(job.path, context.temp_allocator))
	if d == nil do return 0, false
	defer posix.closedir(d)

	ok = true
	for !sync.atomic_load(&s.cancel) {
		// readdir returns nil both at the end and on an error.
		posix.set_errno(.NONE)
		e := posix.readdir(d)
		if e == nil {
			if posix.get_errno() != .NONE do return files, false
			break
		}
		cname := cstring(raw_data(e.d_name[:]))
		name := string(cname)
		// Also skips "." and "..", and the "._" files macOS leaves on other filesystems.
		if len(name) == 0 || name[0] == '.' do continue

		type := e.d_type
		st: posix.stat_t
		if type == .UNKNOWN {
			if posix.fstatat(posix.dirfd(d), cname, &st, {.SYMLINK_NOFOLLOW}) != .OK do continue
			switch {
			case posix.S_ISREG(st.st_mode):
				type = .REG
			case posix.S_ISDIR(st.st_mode):
				type = .DIR
			case posix.S_ISLNK(st.st_mode):
				type = .LNK
			case:
				continue
			}
		}
		if type == .LNK {
			// Links to image files count; links to folders are not followed.
			if !is_supported(name) do continue
			if posix.fstatat(posix.dirfd(d), cname, &st, {}) != .OK || !posix.S_ISREG(st.st_mode) do continue
			type = .REG
		}

		#partial switch type {
		case .DIR:
			if job.recursive do append(subdirs, join(job.path, name))
		case .REG:
			if is_cache_tag(job, name) {
				drop_folder(names, subdirs)
				return 0, true
			}
			if is_supported(name) && !(job.skip_start && name == s.skip_name) {
				// Followed for links, so it describes the image itself.
				if posix.fstatat(posix.dirfd(d), cname, &st, {}) != .OK {
					if posix.get_errno() != .ENOENT do ok = false // not just deleted since
					continue
				}
				stat := Stat{i64(st.st_size), i64(st.st_mtim.tv_sec) * 1e9 + i64(st.st_mtim.tv_nsec)}
				append(names, Found{name = strings.clone(name, context.temp_allocator), stat = stat})
			}
			files += 1
		}
	}
	return
}
