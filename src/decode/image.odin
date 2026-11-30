package decode

import "core:os"
import "core:strings"

// Picks the decoder from a file's first bytes rather than its name: JPEG, or
// a TIFF-based RAW file, shown through its embedded JPEG preview.

Format :: enum u8 {
	Unknown,
	Jpeg,
	Raw,
}

sniff :: proc(head: []u8) -> Format {
	if len(head) >= 2 && head[0] == 0xFF && head[1] == 0xD8 do return .Jpeg
	if is_tiff(head) do return .Raw
	return .Unknown
}

// Size and orientation as jpeg_header gives them, for a JPEG or a RAW
// file's preview.
image_header :: proc(path: string, buf: []u8) -> (hdr: Header, ok: bool, io_error: bool) {
	f, err := os.open(path)
	if err != nil do return {}, false, true
	defer os.close(f)
	head: [4]u8
	n, rerr := os.read_at(f, head[:], 0)
	if n < len(head) && rerr != nil && rerr != .EOF do return {}, false, true
	switch sniff(head[:max(n, 0)]) {
	case .Jpeg:
		hdr, _, ok, io_error = jpeg_header_at(f, 0, buf)
	case .Raw:
		p: Raw_Preview
		p, ok, io_error = raw_preview(f, buf)
		hdr = {p.w, p.h, p.orientation}
	case .Unknown:
	}
	return
}

// Opens a JPEG, or a RAW file's embedded preview, as jpeg_open does. For a
// RAW file only the preview is read, with the RAW's orientation. With
// `exif`, also reads the file's camera details into j.exif: from the JPEG
// already in memory, or from the RAW's IFDs.
image_open :: proc(path: string, max_px: int, limit_px := 0, by_short := false, exif := false) -> (j: Jpeg, err: Error, detail: string) {
	f, oerr := os.open(path)
	if oerr != nil do return {}, .Read, strings.clone(os.error_string(oerr))
	defer os.close(f)
	head: [4]u8
	n, rerr := os.read_at(f, head[:], 0)
	if n < len(head) && rerr != nil && rerr != .EOF do return {}, .Read, strings.clone(os.error_string(rerr))
	if n <= 0 do return {}, .Empty, ""
	switch sniff(head[:n]) {
	case .Jpeg:
		data, derr := os.read_entire_file(f, context.allocator)
		if derr != nil do return {}, .Read, strings.clone(os.error_string(derr))
		j, err, detail = jpeg_open_data(data, max_px, limit_px, by_short)
		if err == .None && exif do j.exif, j.has_exif = jpeg_exif(j.data)
		return
	case .Raw:
		buf := make([]u8, 16 << 10)
		defer delete(buf)
		p, ok, io_error := raw_preview(f, buf)
		if io_error do return {}, .Read, ""
		if !ok do return {}, .No_Preview, ""
		data := make([]u8, int(p.size))
		if got, derr := os.read_at(f, data, p.offset); got != len(data) {
			delete(data)
			return {}, .Read, strings.clone(os.error_string(derr)) if derr != nil else ""
		}
		j, err, detail = jpeg_open_data(data, max_px, limit_px, by_short)
		if err == .None do j.orientation = p.orientation
		if err == .None && exif do j.exif, j.has_exif = exif_parse(&Tiff_Source{f = f})
		return
	case .Unknown:
	}
	return {}, .Header, ""
}
