package decode

import "core:os"
import "core:strings"

// Picks the decoder from a file's first bytes rather than its name: JPEG,
// PNG, or a TIFF-based RAW file, shown through its embedded JPEG preview.

Format :: enum u8 {
	Unknown,
	Jpeg,
	Png,
	Raw,
}

sniff :: proc(head: []u8) -> Format {
	if len(head) >= 2 && head[0] == 0xFF && head[1] == 0xD8 do return .Jpeg
	if len(head) >= 4 && string(head[:4]) == PNG_SIGNATURE[:4] do return .Png
	if is_tiff(head) do return .Raw
	return .Unknown
}

// An image with its header read and the output size chosen, ready to decode
// into a caller-provided buffer (e.g. a mapped GPU transfer buffer).
Image :: struct {
	format:       Format, // .Jpeg or .Png: how it decodes (a RAW file's preview is a JPEG)
	handle:       rawptr, // turbojpeg
	png:          ^Png_Image,
	data:         []u8, // the file, or the RAW file's preview
	w, h:         int, // output size, after a JPEG's DCT scaling
	src_w, src_h: int,
	orientation:  int, // EXIF, 1-8; w, h and src_w, src_h are as stored, before it
	icc:          []u8, // embedded ICC profile, owned; nil if there is none
	alpha:        bool, // has transparent pixels (PNG)
	warning:      string, // owned; a problem that didn't stop the image from opening
	exif:         Exif, // camera details, when image_open was asked for them
	has_exif:     bool,
}

// Decodes RGBA8 into `dst`, which must hold at least w*h*4 bytes. On
// failure, `detail` holds the library's message (allocated, may be empty).
image_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	assert(len(dst) >= img.w * img.h * 4)
	#partial switch img.format {
	case .Jpeg:
		return jpeg_decode(img, dst)
	case .Png:
		return png_decode(img, dst)
	}
	return .Decode, ""
}

image_close :: proc(img: ^Image) {
	if img.handle != nil do tj3Destroy(img.handle)
	if img.png != nil {
		png_image_free(img.png)
		free(img.png)
	}
	delete(img.data)
	delete(img.icc)
	delete(img.warning)
	img^ = {}
}

// Size and orientation as jpeg_header gives them, for a JPEG, a PNG or a
// RAW file's preview.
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
	case .Png:
		m, perr := os.read_at(f, buf, 0)
		if m <= 0 && perr != nil && perr != .EOF do return {}, false, true
		hdr, ok = png_header(buf[:max(m, 0)])
	case .Raw:
		p: Raw_Preview
		p, ok, io_error = raw_preview(f, buf)
		hdr = {p.w, p.h, p.orientation}
	case .Unknown:
	}
	return
}

// Opens a JPEG, a PNG, or a RAW file's embedded preview. A JPEG is scaled as
// jpeg_open does; a PNG has no scaled decode, so it opens at full size, and
// fails with .Too_Large when its longer side exceeds `limit_px`. For a RAW
// file only the preview is read, with the RAW's orientation. With `exif`,
// also reads the file's camera details into img.exif: from the file already
// in memory, or from the RAW's IFDs.
image_open :: proc(path: string, max_px: int, limit_px := 0, by_short := false, exif := false) -> (img: Image, err: Error, detail: string) {
	f, oerr := os.open(path)
	if oerr != nil do return {}, .Read, strings.clone(os.error_string(oerr))
	defer os.close(f)
	head: [4]u8
	n, rerr := os.read_at(f, head[:], 0)
	if n < len(head) && rerr != nil && rerr != .EOF do return {}, .Read, strings.clone(os.error_string(rerr))
	if n <= 0 do return {}, .Empty, ""
	switch format := sniff(head[:n]); format {
	case .Jpeg, .Png:
		data, derr := os.read_entire_file(f, context.allocator)
		if derr != nil do return {}, .Read, strings.clone(os.error_string(derr))
		if format == .Jpeg {
			img, err, detail = jpeg_open_data(data, max_px, limit_px, by_short)
			if err == .None && exif do img.exif, img.has_exif = jpeg_exif(img.data)
		} else {
			img, err, detail = png_open_data(data, limit_px, exif)
		}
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
		img, err, detail = jpeg_open_data(data, max_px, limit_px, by_short)
		if err == .None do img.orientation = p.orientation
		if err == .None && exif do img.exif, img.has_exif = exif_parse(&Tiff_Source{f = f})
		return
	case .Unknown:
	}
	return {}, .Header, ""
}
