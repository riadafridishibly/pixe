package decode

import "core:bytes"
import "core:c"
import "core:compress/deflate"
import "core:strings"

// PNG through libpng's simplified API, which expands palette, gray, tRNS
// and 16-bit images to RGBA8 itself and reports errors in the image struct
// instead of longjmp-ing out of the call. The ICC profile and EXIF come from
// our own walk over the chunks, as that API doesn't expose them.

foreign import png "system:png16"

PNG_SIGNATURE :: "\x89PNG\r\n\x1a\n"

// png_image, from png.h. libpng keeps a pointer to it from
// png_image_begin_read_* until png_image_free, so it must not move: Image
// holds it by pointer.
Png_Image :: struct {
	opaque:           rawptr,
	version:          u32,
	width, height:    u32,
	format:           u32,
	flags:            u32,
	colormap_entries: u32,
	warning_or_error: u32,
	message:          [64]u8,
}

@(private = "file") PNG_IMAGE_VERSION :: 1
@(private = "file") PNG_FORMAT_FLAG_ALPHA :: 0x01
@(private = "file") PNG_FORMAT_RGBA :: 0x03 // color | alpha, 8-bit sRGB
// 16-bit files without gAMA or sRGB are taken as sRGB-encoded rather than
// linear, as other viewers do.
@(private = "file") PNG_IMAGE_FLAG_16BIT_sRGB :: 0x04

@(private, default_calling_convention = "c")
foreign png {
	png_image_begin_read_from_memory :: proc(image: ^Png_Image, memory: rawptr, size: c.size_t) -> c.int ---
	png_image_finish_read :: proc(image: ^Png_Image, background: rawptr, buffer: rawptr, row_stride: i32, colormap: rawptr) -> c.int ---
	png_image_free :: proc(image: ^Png_Image) ---
}

// The most pixels a PNG may have (1 GB as RGBA8). The size comes from the
// header, which a few compressed bytes can make huge.
PNG_MAX_PIXELS :: 1 << 28

// Opens PNG bytes, which the Image takes over (context.allocator). libpng
// has no scaled decode, so png_decode decodes at full size and shrinks the
// result: to `max_px` on the longer side (the shorter one with `by_short`)
// if the image is larger, and to `limit_px` on the longer side if it is
// still larger than that (0 = no limit for either). Fails with .Too_Large
// beyond PNG_MAX_PIXELS. With `exif`, also reads the camera details from
// an eXIf chunk.
png_open_data :: proc(data: []u8, max_px := 0, limit_px := 0, by_short := false, exif := false) -> (img: Image, err: Error, detail: string) {
	if len(data) == 0 {
		delete(data)
		return {}, .Empty, ""
	}
	img = Image{format = .Png, data = data, png = new(Png_Image)}
	img.png.version = PNG_IMAGE_VERSION
	if png_image_begin_read_from_memory(img.png, raw_data(data), c.size_t(len(data))) == 0 {
		detail = png_message(img.png)
		image_close(&img)
		return {}, .Header, detail
	}
	img.src_w, img.src_h = int(img.png.width), int(img.png.height)
	if img.src_w * img.src_h > PNG_MAX_PIXELS {
		image_close(&img)
		return {}, .Too_Large, ""
	}
	scale := 1.0
	if max_px > 0 {
		side := min(img.src_w, img.src_h) if by_short else max(img.src_w, img.src_h)
		scale = min(1, f64(max_px) / f64(side))
	}
	if limit_px > 0 do scale = min(scale, f64(limit_px) / f64(max(img.src_w, img.src_h)))
	img.w, img.h = max(1, int(f64(img.src_w) * scale + 0.5)), max(1, int(f64(img.src_h) * scale + 0.5))
	img.alpha = img.png.format & PNG_FORMAT_FLAG_ALPHA != 0
	img.png.format = PNG_FORMAT_RGBA
	img.png.flags |= PNG_IMAGE_FLAG_16BIT_sRGB
	iccp, exif_chunk := png_chunks(data)
	img.icc = png_icc(iccp)
	img.orientation = tiff_orientation(exif_chunk)
	if exif && exif_chunk != nil do img.exif, img.has_exif = exif_parse(&Tiff_Source{data = exif_chunk})
	return img, .None, ""
}

@(private)
png_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	full := dst
	if img.w != img.src_w || img.h != img.src_h do full = make([]u8, img.src_w * img.src_h * 4)
	defer if raw_data(full) != raw_data(dst) do delete(full)
	if png_image_finish_read(img.png, nil, raw_data(full), i32(img.src_w * 4), nil) == 0 {
		return .Decode, png_message(img.png)
	}
	if raw_data(full) != raw_data(dst) && !resize_srgb(full, img.src_w, img.src_h, dst, img.w, img.h) {
		return .Decode, strings.clone("couldn't shrink the image")
	}
	return .None, ""
}

// Size from IHDR, which comes first, and orientation from an eXIf chunk if
// one fits in `data`, the file's first bytes.
@(private)
png_header :: proc(data: []u8) -> (hdr: Header, ok: bool) {
	if len(data) < 24 || string(data[:8]) != PNG_SIGNATURE || string(data[12:16]) != "IHDR" do return
	_, exif := png_chunks(data)
	hdr = {int(be32(data[16:])), int(be32(data[20:])), tiff_orientation(exif)}
	return hdr, hdr.w > 0 && hdr.h > 0
}

// The contents of the iCCP and eXIf chunks among those before the image
// data. Stops at a chunk that runs past the end of `data`.
@(private)
png_chunks :: proc(data: []u8) -> (iccp, exif: []u8) {
	if len(data) < 8 || string(data[:8]) != PNG_SIGNATURE do return
	i := 8
	for len(data) - i >= 8 {
		n := int(be32(data[i:]))
		name := string(data[i + 4:i + 8])
		if name == "IDAT" || n > len(data) - i - 12 do return
		body := data[i + 8:i + 8 + n]
		switch name {
		case "iCCP":
			iccp = body
		case "eXIf":
			exif = body
		}
		i += 12 + n
	}
	return
}

// An iCCP chunk holds the profile's name (1-79 bytes), a NUL, the
// compression method (0, zlib) and the zlib stream. nil if it can't be read,
// and the image then shows as sRGB.
@(private = "file")
png_icc :: proc(chunk: []u8) -> []u8 {
	nul := bytes.index_byte(chunk, 0)
	if nul < 1 || nul + 2 > len(chunk) || chunk[nul + 1] != 0 do return nil
	out: [dynamic]u8
	// Profiles are kilobytes; the cap stops a hostile stream early.
	if deflate.inflate_zlib(&out, chunk[nul + 2:], max_output_size = 16 << 20) != nil || len(out) == 0 {
		delete(out)
		return nil
	}
	return out[:]
}

@(private = "file")
png_message :: proc(p: ^Png_Image) -> string {
	return strings.clone_from_cstring(cstring(raw_data(p.message[:])))
}

@(private = "file")
be32 :: proc(b: []u8) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}
