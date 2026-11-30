package library

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// Phase 0 handles JPEG only.
is_supported :: proc(path: string) -> bool {
	ext := filepath.ext(path)
	return strings.equal_fold(ext, ".jpg") || strings.equal_fold(ext, ".jpeg")
}

// Expands files and directories into a sorted list of supported images.
// Directories are read one level deep unless `recursive` is set.
// A single file argument also pulls in its siblings, and `start` points at it.
collect :: proc(args: []string, recursive: bool) -> (paths: [dynamic]string, start: int) {
	single_file := ""
	for arg in args {
		if os.is_directory(arg) {
			add_dir(&paths, arg, recursive)
		} else if is_supported(arg) {
			if len(args) == 1 {
				single_file = arg
				add_dir(&paths, filepath.dir(arg), false)
			} else {
				append(&paths, strings.clone(arg))
			}
		}
	}
	slice.sort(paths[:])
	if single_file != "" {
		abs, _ := filepath.abs(single_file, context.temp_allocator)
		for p, i in paths {
			pa, _ := filepath.abs(p, context.temp_allocator)
			if pa == abs {
				start = i
				break
			}
		}
	}
	return
}

@(private)
add_dir :: proc(paths: ^[dynamic]string, dir: string, recursive: bool) {
	if recursive {
		w := os.walker_create(dir)
		defer os.walker_destroy(&w)
		for fi in os.walker_walk(&w) {
			if fi.type == .Regular && is_supported(fi.name) {
				append(paths, strings.clone(fi.fullpath))
			}
		}
		return
	}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	for fi in entries {
		if fi.type == .Regular && is_supported(fi.name) {
			append(paths, strings.clone(fi.fullpath))
		}
	}
}
