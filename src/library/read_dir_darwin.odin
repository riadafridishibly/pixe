#+build darwin
package library

import "base:intrinsics"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/posix"

// Same contract as the POSIX version. getattrlistbulk returns the name, type,
// size and modification time of a batch of entries per call, so images cost
// no stat each, as readdir alone would need.
@(private)
read_dir :: proc(s: ^Scanner, job: Dir_Job, names: ^[dynamic]Found, subdirs: ^[dynamic]string) -> (files: int, ok: bool) {
	fd := posix.open(strings.clone_to_cstring(job.path, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if fd < 0 do return 0, false
	defer posix.close(fd)

	attrs := Attrlist {
		bitmapcount = ATTR_BIT_MAP_COUNT,
		commonattr  = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME,
		fileattr    = ATTR_FILE_DATALENGTH,
	}
	buf := make([]u8, 64 << 10, context.temp_allocator)
	for !sync.atomic_load(&s.cancel) {
		count := getattrlistbulk(fd, &attrs, raw_data(buf), len(buf), FSOPT_PACK_INVAL_ATTRS)
		if count < 0 do return files, false
		if count == 0 do break
		at := 0
		for _ in 0 ..< count {
			e := buf[at:]
			at += int(load(u32, e, 0))
			// Fields in attribute bit order, each 4-byte aligned: length,
			// returned set (20 bytes), name reference, type, time, size.
			name_off := int(load(i32, e, 24))
			name_len := int(load(u32, e, 28))
			if name_len < 1 do continue
			name := string(e[24 + name_off:][:name_len - 1]) // without the NUL
			if len(name) == 0 || name[0] == '.' do continue
			type := load(u32, e, 32)
			stat := Stat{load(i64, e, 52), load(i64, e, 36) * 1e9 + load(i64, e, 44)}

			if type == VLNK {
				// Links to image files count; links to folders are not followed.
				if !is_supported(name) do continue
				st: posix.stat_t
				cname := strings.clone_to_cstring(name, context.temp_allocator)
				if posix.fstatat(fd, cname, &st, {}) != .OK || !posix.S_ISREG(st.st_mode) do continue
				type = VREG
				stat = {i64(st.st_size), i64(st.st_mtim.tv_sec) * 1e9 + i64(st.st_mtim.tv_nsec)}
			}
			switch type {
			case VDIR:
				if job.recursive do append(subdirs, join(job.path, name))
			case VREG:
				if is_cache_tag(job, name) {
					drop_folder(names, subdirs)
					return 0, true
				}
				files += 1
				if is_supported(name) && !(job.skip_start && name == s.skip_name) {
					append(names, Found{name = strings.clone(name, context.temp_allocator), stat = stat})
				}
			}
		}
	}
	return files, true
}

@(private = "file")
load :: #force_inline proc($T: typeid, b: []u8, at: int) -> T {
	assert(at + size_of(T) <= len(b))
	return intrinsics.unaligned_load((^T)(&b[at]))
}

@(private = "file")
Attrlist :: struct {
	bitmapcount: u16,
	reserved:    u16,
	commonattr:  u32,
	volattr:     u32,
	dirattr:     u32,
	fileattr:    u32,
	forkattr:    u32,
}

@(private = "file") ATTR_BIT_MAP_COUNT :: 5
@(private = "file") ATTR_CMN_NAME :: 0x00000001
@(private = "file") ATTR_CMN_OBJTYPE :: 0x00000008
@(private = "file") ATTR_CMN_MODTIME :: 0x00000400
@(private = "file") ATTR_CMN_RETURNED_ATTRS :: 0x80000000
@(private = "file") ATTR_FILE_DATALENGTH :: 0x00000200
// Fields the entry lacks (a folder's size) are still packed, as zero, so
// every entry has the same layout.
@(private = "file") FSOPT_PACK_INVAL_ATTRS :: 0x00000008
@(private = "file") VREG :: 1
@(private = "file") VDIR :: 2
@(private = "file") VLNK :: 5

foreign import libc "system:System"

@(private = "file", default_calling_convention = "c")
foreign libc {
	getattrlistbulk :: proc(dirfd: posix.FD, attrs: ^Attrlist, buf: rawptr, size: c.size_t, options: u64) -> c.int ---
}
