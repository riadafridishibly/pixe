package helper

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"

// The freedesktop.org Trash, which GNOME, KDE and `gio trash` share: the
// file goes to Trash/files, and a .trashinfo file in Trash/info records where
// it was and when, so a file manager or `gio trash --restore` can put it
// back. A rename can't cross disks, so a file on the home folder's disk goes
// to $XDG_DATA_HOME/Trash, and one on another disk to that disk's
// .Trash/$uid (when an admin made .Trash) or .Trash-$uid, as the spec says.
// Returns "" or why not.
trash :: proc(path: string) -> string {
	st: posix.stat_t
	if posix.lstat(cstr(path), &st) != .OK do return errno_text()
	uid := posix.getuid()

	data := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	if data == "" do data = join(os.get_env("HOME", context.temp_allocator), ".local/share")
	_ = os.make_directory_all(data)
	dir := join(data, "Trash")
	top := "" // the disk's top folder, for a trash there
	if !make_trash(dir, uid) || dev_of(dir) != st.st_dev {
		top = top_folder(path, st.st_dev)
		shared := join(top, ".Trash")
		dir = join(shared, fmt.tprint(uid))
		if !sticky_folder(shared) || !make_trash(dir, uid) {
			dir = join(top, fmt.tprintf(".Trash-%d", uid))
			if !make_trash(dir, uid) do return fmt.tprintf("can't make a trash folder in %s", top)
		}
	}

	// The spec's path is relative to the top folder in a disk's trash.
	from := strings.trim_left(path[len(top):], "/") if top != "" else path
	now := posix.time_t(time.time_to_unix(time.now()))
	tm: posix.tm
	posix.localtime_r(&now, &tm)
	info := fmt.tprintf(
		"[Trash Info]\nPath=%s\nDeletionDate=%04d-%02d-%02dT%02d:%02d:%02d\n",
		url_escape(from), tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec,
	)

	// The .trashinfo file is made first and exclusively: it claims the name.
	name := filepath.base(path)
	ext := filepath.ext(name)
	for n in 1 ..< 1000 {
		as := name if n == 1 else fmt.tprintf("%s.%d%s", name[:len(name) - len(ext)], n, ext)
		info_path := fmt.tprintf("%s/info/%s.trashinfo", dir, as)
		fd := posix.open(cstr(info_path), {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
		if fd < 0 {
			if posix.errno() == .EEXIST do continue
			return errno_text()
		}
		ok := posix.write(fd, raw_data(info), uint(len(info))) == len(info)
		ok = posix.close(fd) == .OK && ok
		to := fmt.tprintf("%s/files/%s", dir, as)
		if ok && os.exists(to) {
			posix.unlink(cstr(info_path)) // left behind by something else
			continue
		}
		if !ok {
			posix.unlink(cstr(info_path))
			return "can't write to the trash"
		}
		if err := os.rename(path, to); err != nil {
			posix.unlink(cstr(info_path))
			return os.error_string(err)
		}
		return ""
	}
	return "too many files of that name in the trash"
}

// Makes a trash folder and its files and info folders, if they aren't there;
// whether it is a folder of the user's own, not a link.
@(private = "file")
make_trash :: proc(dir: string, uid: posix.uid_t) -> bool {
	for d in ([]string{dir, join(dir, "files"), join(dir, "info")}) {
		if posix.mkdir(cstr(d), {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST do return false
	}
	st: posix.stat_t
	return posix.lstat(cstr(dir), &st) == .OK && posix.S_ISDIR(st.st_mode) && st.st_uid == uid
}

// Whether `dir` is a folder with the sticky bit, not a link: a .Trash an
// admin made for everyone's trash folders.
@(private = "file")
sticky_folder :: proc(dir: string) -> bool {
	st: posix.stat_t
	return posix.lstat(cstr(dir), &st) == .OK && posix.S_ISDIR(st.st_mode) && .ISVXT in st.st_mode
}

@(private = "file")
dev_of :: proc(path: string) -> posix.dev_t {
	st: posix.stat_t
	if posix.stat(cstr(path), &st) != .OK do return ~posix.dev_t(0)
	return st.st_dev
}

// The highest folder above `path` that is on disk `dev`.
@(private = "file")
top_folder :: proc(path: string, dev: posix.dev_t) -> string {
	d := filepath.dir(path)
	for d != "/" {
		up := filepath.dir(d)
		if dev_of(up) != dev do break
		d = up
	}
	return d
}

// Percent-encodes all but unreserved characters and slashes, as the spec's
// Path wants.
@(private = "file")
url_escape :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)s {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~', '/':
			strings.write_byte(&b, c)
		case:
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
join :: proc(a, b: string) -> string {
	return strings.concatenate({a, "/", b}, context.temp_allocator)
}

@(private = "file")
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
errno_text :: proc() -> string {
	return string(posix.strerror())
}
