package decode

import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:testing"

// PNGs built by hand: zlib streams are stored (uncompressed) blocks, so the
// tests need no encoder.

@(private = "file")
put_be32 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v))
}

@(private = "file")
chunk :: proc(out: ^[dynamic]u8, name: string, body: []u8) {
	put_be32(out, u32(len(body)))
	start := len(out)
	append(out, name)
	append(out, ..body)
	put_be32(out, hash.crc32(out[start:]))
}

// A zlib stream of one stored block.
@(private = "file")
stored :: proc(data: []u8) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	n := len(data)
	append(&out, 0x78, 0x01, 1, u8(n), u8(n >> 8), ~u8(n), ~u8(n >> 8))
	append(&out, ..data)
	put_be32(&out, hash.adler32(data))
	return out[:]
}

// Big-endian TIFF with one IFD entry: Orientation.
@(private = "file")
exif_tiff :: proc(orientation: int) -> []u8 {
	t := [?]u8{'M', 'M', 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, u8(orientation), 0, 0, 0, 0, 0, 0}
	return slice.clone(t[:], context.temp_allocator)
}

Png_Opts :: struct {
	icc:         []u8,
	orientation: int, // 0: no eXIf
	palette:     []u8, // RGB triples, with color type 3
	trns:        []u8,
	interlaced:  bool, // Adam7; `rows` then holds the passes' scanlines, each with its filter byte
	cgbi:        bool, // Apple's variant: CgBI chunk first, raw deflate; `rows` are premultiplied BGRA
}

// Rows of `bytes_per_row` raw samples each, filter 0, in one IDAT.
@(private)
make_png :: proc(w, h, depth, color_type: int, rows: []u8, opts := Png_Opts{}) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, PNG_SIGNATURE)
	// ImageIO reads alpha only with these flags; with 0x50002006, which
	// Xcode writes for opaque images, it decodes the image as opaque.
	if opts.cgbi do chunk(&out, "CgBI", {0x50, 0x00, 0x20, 0x02})
	ihdr := make([dynamic]u8, context.temp_allocator)
	put_be32(&ihdr, u32(w))
	put_be32(&ihdr, u32(h))
	append(&ihdr, u8(depth), u8(color_type), 0, 0, u8(opts.interlaced))
	chunk(&out, "IHDR", ihdr[:])
	if opts.icc != nil {
		body := make([dynamic]u8, context.temp_allocator)
		append(&body, "test")
		append(&body, 0, 0)
		append(&body, ..stored(opts.icc))
		chunk(&out, "iCCP", body[:])
	}
	if opts.orientation != 0 do chunk(&out, "eXIf", exif_tiff(opts.orientation))
	if opts.palette != nil do chunk(&out, "PLTE", opts.palette)
	if opts.trns != nil do chunk(&out, "tRNS", opts.trns)
	raw := make([dynamic]u8, context.temp_allocator)
	if opts.interlaced {
		append(&raw, ..rows)
	} else {
		stride := len(rows) / h
		for y in 0 ..< h {
			append(&raw, 0)
			append(&raw, ..rows[y * stride:][:stride])
		}
	}
	z := stored(raw[:])
	// No zlib header or Adler-32.
	chunk(&out, "IDAT", z[2:len(z) - 4] if opts.cgbi else z)
	chunk(&out, "IEND", {})
	return out[:]
}

@(private = "file")
decode_png :: proc(t: ^testing.T, data: []u8) -> (img: Image, pixels: []u8, ok: bool) {
	err: Error
	detail: string
	img, err, detail = png_open_data(slice.clone(data))
	defer delete(detail)
	testing.expectf(t, err == .None, "open: %v %s", err, detail)
	if err != .None do return
	pixels = make([]u8, img.w * img.h * 4, context.temp_allocator)
	derr, ddetail := image_decode(&img, pixels)
	defer delete(ddetail)
	testing.expectf(t, derr == .None, "decode: %v %s", derr, ddetail)
	return img, pixels, derr == .None
}

@(test)
png_rgba_with_profile_and_orientation :: proc(t: ^testing.T) {
	profile := []u8{'n', 'o', 't', ' ', 'a', ' ', 'r', 'e', 'a', 'l', ' ', 'p', 'r', 'o', 'f', 'i', 'l', 'e'}
	rows := []u8{255, 0, 0, 255, 0, 0, 255, 128}
	data := make_png(2, 1, 8, 6, rows, {icc = profile, orientation = 6})
	img, pixels, ok := decode_png(t, data)
	defer image_close(&img)
	if !ok do return
	testing.expect_value(t, img.w, 2)
	testing.expect_value(t, img.h, 1)
	testing.expect_value(t, img.orientation, 6)
	testing.expect(t, img.alpha)
	testing.expect(t, slice.equal(img.icc, profile))
	testing.expect(t, slice.equal(pixels, rows))

	// The header pass agrees, from the file's first bytes.
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-png-test.png", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	hdr, hok, io_error := image_header(path, buf)
	testing.expect(t, hok && !io_error)
	testing.expect_value(t, hdr, Header{2, 1, 6, 0})

	// And image_open picks the PNG decoder by signature.
	o, err, detail := image_open(path, 0)
	defer image_close(&o)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, o.format, Format.Png)
}

@(test)
png_opaque_rgb :: proc(t: ^testing.T) {
	img, pixels, ok := decode_png(t, make_png(1, 2, 8, 2, {10, 20, 30, 40, 50, 60}))
	defer image_close(&img)
	if !ok do return
	testing.expect(t, !img.alpha)
	testing.expect_value(t, img.orientation, 1)
	testing.expect(t, img.icc == nil)
	testing.expect(t, slice.equal(pixels, []u8{10, 20, 30, 255, 40, 50, 60, 255}))
}

// Without gAMA or sRGB, 16-bit samples are taken as sRGB-encoded, as 8-bit
// ones are: 0x8080 becomes 128, not the 188 that reading them as linear
// light would give.
@(test)
png_16_bit_gray :: proc(t: ^testing.T) {
	img, pixels, ok := decode_png(t, make_png(1, 1, 16, 0, {0x80, 0x80}))
	defer image_close(&img)
	if !ok do return
	testing.expect(t, slice.equal(pixels, []u8{128, 128, 128, 255}))
}

@(test)
png_palette_with_transparency :: proc(t: ^testing.T) {
	img, pixels, ok := decode_png(t, make_png(2, 1, 8, 3, {0, 1}, {palette = {255, 0, 0, 0, 0, 255}, trns = {0}}))
	defer image_close(&img)
	if !ok do return
	testing.expect(t, img.alpha)
	testing.expect_value(t, pixels[3], 0)
	testing.expect(t, slice.equal(pixels[4:], []u8{0, 0, 255, 255}))
}

@(test)
png_damaged :: proc(t: ^testing.T) {
	data := make_png(4, 4, 8, 2, make([]u8, 48, context.temp_allocator))
	// Cut inside the image data: the header reads, the decode fails.
	img, err, detail := png_open_data(slice.clone(data[:len(data) - 30]))
	defer image_close(&img)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	if err == .None {
		pixels := make([]u8, img.w * img.h * 4, context.temp_allocator)
		derr, ddetail := image_decode(&img, pixels)
		defer delete(ddetail)
		testing.expect_value(t, derr, Error.Decode)
	}
	// Cut inside IHDR.
	_, err2, detail2 := png_open_data(slice.clone(data[:20]))
	defer delete(detail2)
	testing.expect_value(t, err2, Error.Header)
	_, ok := png_header(data[:20])
	testing.expect(t, !ok)
}

@(test)
png_gray_alpha :: proc(t: ^testing.T) {
	img, pixels, ok := decode_png(t, make_png(1, 1, 8, 4, {100, 50}))
	defer image_close(&img)
	if !ok do return
	testing.expect(t, img.alpha)
	testing.expect(t, slice.equal(pixels, []u8{100, 100, 100, 50}))
}

// A 2x2 Adam7 image has pixels in three passes: 1 has (0,0), 6 has (1,0),
// 7 has the second row.
@(test)
png_interlaced :: proc(t: ^testing.T) {
	passes := []u8{0, 1, 2, 3, 0, 4, 5, 6, 0, 7, 8, 9, 10, 11, 12}
	img, pixels, ok := decode_png(t, make_png(2, 2, 8, 2, passes, {interlaced = true}))
	defer image_close(&img)
	if !ok do return
	testing.expect(t, slice.equal(pixels, []u8{1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255}))
}

// Shrunk on the CPU to max_px on the longer side, or the shorter one with
// by_short; limit_px caps the longer side.
@(test)
png_shrinks :: proc(t: ^testing.T) {
	rows := make([]u8, 8 * 4 * 3, context.temp_allocator)
	for i := 0; i < len(rows); i += 3 do rows[i], rows[i + 1], rows[i + 2] = 200, 100, 50
	data := make_png(8, 4, 8, 2, rows)
	Case :: struct {
		max_px, limit_px: int,
		by_short:         bool,
		w, h:             int,
	}
	for c in ([]Case{{4, 0, false, 4, 2}, {2, 0, true, 4, 2}, {0, 2, false, 2, 1}, {100, 0, false, 8, 4}}) {
		img, err, detail := png_open_data(slice.clone(data), c.max_px, c.limit_px, c.by_short)
		defer image_close(&img)
		defer delete(detail)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, img.w, c.w)
		testing.expect_value(t, img.h, c.h)
		testing.expect_value(t, img.src_w, 8)
		pixels := make([]u8, img.w * img.h * 4, context.temp_allocator)
		derr, ddetail := image_decode(&img, pixels)
		defer delete(ddetail)
		testing.expect_value(t, derr, Error.None)
		for i := 0; i < len(pixels); i += 4 do testing.expect(t, slice.equal(pixels[i:i + 4], []u8{200, 100, 50, 255}))
	}
}

// The header's size is checked before anything is allocated for it.
@(test)
png_too_many_pixels :: proc(t: ^testing.T) {
	data := make_png(100000, 100000, 8, 2, {})
	_, err, detail := png_open_data(slice.clone(data))
	defer delete(detail)
	testing.expect_value(t, err, Error.Too_Large)
}
