#+build !darwin
package decode

// HEIC and JPEG 2000 are macOS only for now (#38), so nothing lists them
// elsewhere; these keep pixe-remote and other builds compiling. CgBI PNGs
// are listed as .png files and fail to open here.

imageio_open_data :: proc(data: []u8, format: Format, max_px := 0, limit_px := 0, by_short := false) -> (img: Image, err: Error, detail: string) {
	delete(data)
	return {}, .Header, ""
}

@(private)
imageio_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	return .Decode, ""
}

@(private)
imageio_release :: proc(cg: rawptr) {}

@(private)
imageio_header :: proc(path: string) -> (hdr: Header, ok: bool) {
	return
}
