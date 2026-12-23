package decode

import "core:os"
import "core:strings"

// Picks the decoder from a file's first bytes rather than its name: JPEG,
// PNG (Apple's CgBI variant on macOS), GIF, WebP, HEIC, JPEG 2000, or a
// TIFF-based RAW file, shown through its embedded JPEG preview.

Format :: enum u8 {
	Unknown,
	Jpeg,
	Png,
	Raw,
	Heif, // ImageIO on macOS
	Jp2, // ImageIO on macOS
	Cgbi, // Apple's iOS PNG variant, which libpng rejects; ImageIO on macOS
	Gif,
	Webp,
}

// How many of a file's first bytes sniff looks at.
SNIFF_LEN :: 16

// Major brands of HEVC-coded HEIF files. mif1 and msf1 are the generic
// image and sequence brands, which some HEIC writers put first.
@(private = "file")
HEIF_BRANDS :: [?]string{"heic", "heix", "heim", "heis", "hevc", "hevx", "hevm", "hevs", "mif1", "msf1"}

@(private = "file")
JP2_SIGNATURE :: "\x00\x00\x00\x0cjP  \r\n\x87\n"

sniff :: proc(head: []u8) -> Format {
	if len(head) >= 2 && head[0] == 0xFF && head[1] == 0xD8 do return .Jpeg
	if len(head) >= 4 && string(head[:4]) == PNG_SIGNATURE[:4] {
		// Xcode's "optimized" PNGs put a CgBI chunk before IHDR, then use
		// raw deflate and premultiplied BGRA.
		if len(head) >= 16 && string(head[12:16]) == "CgBI" do return .Cgbi
		return .Png
	}
	if len(head) >= 6 && (string(head[:6]) == "GIF87a" || string(head[:6]) == "GIF89a") do return .Gif
	if len(head) >= 12 && string(head[:4]) == "RIFF" && string(head[8:12]) == "WEBP" do return .Webp
	if is_tiff(head) do return .Raw
	if len(head) >= 12 && string(head[:12]) == JP2_SIGNATURE do return .Jp2
	if len(head) >= 12 && string(head[4:8]) == "ftyp" {
		for b in HEIF_BRANDS do if string(head[8:12]) == b do return .Heif
	}
	return .Unknown
}

// The most pixels a decoded image may have (1 GB as RGBA8). The size comes
// from the header, which a few compressed bytes can make huge.
MAX_PIXELS :: 1 << 28

// The output size for an image of src_w x src_h: `max_px` on the longer
// side (the shorter one with `by_short`) if the image is larger, then
// `limit_px` on the longer side if it is still larger than that (0 = no
// limit for either). Never enlarged.
@(private)
fit_size :: proc(src_w, src_h, max_px, limit_px: int, by_short: bool) -> (w, h: int) {
	scale := 1.0
	if max_px > 0 {
		side := min(src_w, src_h) if by_short else max(src_w, src_h)
		scale = min(1, f64(max_px) / f64(side))
	}
	if limit_px > 0 do scale = min(scale, f64(limit_px) / f64(max(src_w, src_h)))
	return max(1, int(f64(src_w) * scale + 0.5)), max(1, int(f64(src_h) * scale + 0.5))
}

// An image with its header read and the output size chosen, ready to decode
// into a caller-provided buffer (e.g. a mapped GPU transfer buffer).
Image :: struct {
	format:       Format, // .Jpeg, .Png, .Gif, .Webp, .Heif, .Jp2 or .Cgbi: how it decodes (a RAW file's preview is a JPEG)
	handle:       rawptr, // turbojpeg
	png:          ^Png_Image,
	cg:           rawptr, // CGImage, for ImageIO
	gif:          ^Gif,
	data:         []u8, // the file, or the RAW file's preview
	w, h:         int, // output size: after a JPEG's DCT scaling, or a PNG's shrink
	src_w, src_h: int,
	orientation:  int, // EXIF, 1-8; w, h and src_w, src_h are as stored, before it
	icc:          []u8, // embedded ICC profile, owned; nil if there is none
	alpha:        bool, // has transparent pixels; for a GIF, set by image_decode
	warning:      string, // owned; a problem that didn't stop the image from opening
	exif:         Exif, // camera details, when image_open was asked for them
	has_exif:     bool,
}

// Decodes RGBA8 into `dst`, which must hold at least w*h*4 bytes. On
// failure, `detail` holds the library's message (allocated, may be empty).
// Once per Image: libpng frees its state after the first decode.
image_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	assert(len(dst) >= img.w * img.h * 4)
	#partial switch img.format {
	case .Jpeg:
		return jpeg_decode(img, dst)
	case .Png:
		return png_decode(img, dst)
	case .Gif:
		return gif_decode(img, dst)
	case .Webp:
		return webp_decode(img, dst)
	case .Heif, .Jp2, .Cgbi:
		return imageio_decode(img, dst)
	}
	return .Decode, ""
}

image_close :: proc(img: ^Image) {
	if img.handle != nil do tj3Destroy(img.handle)
	if img.png != nil {
		png_image_free(img.png)
		free(img.png)
	}
	if img.cg != nil do imageio_release(img.cg) // before the data it may read
	gif_destroy(img.gif)
	delete(img.data)
	delete(img.icc)
	delete(img.warning)
	img^ = {}
}

// Size, orientation and date taken as jpeg_header gives them, for a JPEG, a
// PNG, a CgBI PNG, a GIF, a WebP, a HEIC, a JPEG 2000 or a RAW file's
// preview. The date comes from JPEG, PNG, HEIC and RAW files only, a RAW's
// from its own IFDs.
image_header :: proc(path: string, buf: []u8) -> (hdr: Header, ok: bool, io_error: bool) {
	f, err := os.open(path)
	if err != nil do return {}, false, true
	defer os.close(f)
	head: [SNIFF_LEN]u8
	n, rerr := os.read_at(f, head[:], 0)
	if n < len(head) && rerr != nil && rerr != .EOF do return {}, false, true
	switch sniff(head[:max(n, 0)]) {
	case .Jpeg:
		hdr, _, ok, io_error = jpeg_header_at(f, 0, buf)
	case .Png:
		m, perr := os.read_at(f, buf, 0)
		if m <= 0 && perr != nil && perr != .EOF do return {}, false, true
		hdr, ok = png_header(buf[:max(m, 0)])
	case .Gif:
		// The logical screen size follows the signature.
		hdr = {int(head[6]) | int(head[7]) << 8, int(head[8]) | int(head[9]) << 8, 1, 0}
		ok = hdr.w > 0 && hdr.h > 0
	case .Webp:
		m, werr := os.read_at(f, buf, 0)
		if m <= 0 && werr != nil && werr != .EOF do return {}, false, true
		hdr, ok = webp_header(buf[:max(m, 0)])
	case .Raw:
		p: Raw_Preview
		p, ok, io_error = raw_preview(f, buf)
		hdr = {p.w, p.h, p.orientation, 0}
		if ok {
			e, _ := exif_parse(&Tiff_Source{f = f})
			hdr.taken = exif_seconds(&e)
		}
	case .Heif:
		hdr, ok = imageio_header(path)
		if ok {
			m, herr := os.read_at(f, buf, 0)
			if m <= 0 && herr != nil && herr != .EOF do return {}, false, true
			e, _ := heif_exif(&Tiff_Source{data = buf[:max(m, 0)], f = f})
			hdr.taken = exif_seconds(&e)
		}
	case .Jp2, .Cgbi:
		hdr, ok = imageio_header(path)
	case .Unknown:
	}
	return
}

// Opens a JPEG, a PNG, a CgBI PNG, a GIF or WebP (its first frame), a HEIC,
// a JPEG 2000, or a RAW file's embedded preview, sized as jpeg_open or png_open_data
// does. For a RAW
// file only the preview is read, with the RAW's orientation. With `exif`,
// also reads the file's camera details into img.exif: from the file already
// in memory, or from the RAW's IFDs.
image_open :: proc(path: string, max_px: int, limit_px := 0, by_short := false, exif := false) -> (img: Image, err: Error, detail: string) {
	f, oerr := os.open(path)
	if oerr != nil do return {}, .Read, strings.clone(os.error_string(oerr))
	defer os.close(f)
	head: [SNIFF_LEN]u8
	n, rerr := os.read_at(f, head[:], 0)
	if n < len(head) && rerr != nil && rerr != .EOF do return {}, .Read, strings.clone(os.error_string(rerr))
	if n <= 0 do return {}, .Empty, ""
	switch format := sniff(head[:n]); format {
	case .Jpeg, .Png, .Gif, .Webp, .Heif, .Jp2, .Cgbi:
		data, derr := os.read_entire_file(f, context.allocator)
		if derr != nil do return {}, .Read, strings.clone(os.error_string(derr))
		#partial switch format {
		case .Jpeg:
			img, err, detail = jpeg_open_data(data, max_px, limit_px, by_short)
			if err == .None && exif do img.exif, img.has_exif = jpeg_exif(img.data)
		case .Png:
			img, err, detail = png_open_data(data, max_px, limit_px, by_short, exif)
		case .Gif:
			img, err, detail = gif_open_data(data, max_px, limit_px, by_short)
		case .Webp:
			img, err, detail = webp_open_data(data, max_px, limit_px, by_short)
		case:
			img, err, detail = imageio_open_data(data, format, max_px, limit_px, by_short)
			if err == .None && exif && format == .Heif do img.exif, img.has_exif = heif_exif(&Tiff_Source{data = img.data})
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
