package decode

import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// WebPs from libwebp's lossless encoder, wrapped by hand in the extended
// format (VP8X, ICCP, ANIM, ANMF) where a test needs it.

foreign import webp_enc "system:webp"

@(private = "file", default_calling_convention = "c")
foreign webp_enc {
	WebPEncodeLosslessRGBA :: proc(rgba: [^]u8, width, height, stride: c.int, output: ^[^]u8) -> c.size_t ---
	WebPFree :: proc(p: rawptr) ---
}

// A simple-format lossless file (RIFF, then one VP8L chunk).
@(private = "file")
encode :: proc(rgba: []u8, w, h: int) -> []u8 {
	out: [^]u8
	n := WebPEncodeLosslessRGBA(raw_data(rgba), c.int(w), c.int(h), c.int(w * 4), &out)
	defer WebPFree(out)
	return slice.clone(out[:n], context.temp_allocator)
}

@(private = "file")
put_le :: proc(out: ^[dynamic]u8, v, bytes: int) {
	for i in 0 ..< bytes do append(out, u8(v >> uint(8 * i)))
}

@(private = "file")
chunk :: proc(out: ^[dynamic]u8, name: string, body: []u8) {
	append(out, name)
	put_le(out, len(body), 4)
	append(out, ..body)
	if len(body) & 1 != 0 do append(out, 0)
}

@(private = "file")
riff :: proc(body: []u8) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, "RIFF")
	put_le(&out, 4 + len(body), 4)
	append(&out, "WEBP")
	append(&out, ..body)
	return out[:]
}

@(private = "file")
vp8x :: proc(out: ^[dynamic]u8, flags: u8, w, h: int) {
	body := make([dynamic]u8, context.temp_allocator)
	append(&body, flags, 0, 0, 0)
	put_le(&body, w - 1, 3)
	put_le(&body, h - 1, 3)
	chunk(out, "VP8X", body[:])
}

VP8X_ICC :: 0x20
VP8X_ALPHA :: 0x10
VP8X_ANIM :: 0x02

// The VP8L chunk of a simple-format file, header and padding included.
@(private = "file")
image_chunk :: proc(file: []u8) -> []u8 {
	return file[12:]
}

// An animation with one frame per entry: its pixels at x, y (even), drawn
// without blending, shown for delay_ms.
@(private = "file")
Anim_Spec :: struct {
	x, y, w, h: int,
	rgba:       []u8,
	delay_ms:   int,
}

@(private = "file")
make_anim :: proc(w, h: int, frames: []Anim_Spec, icc: []u8 = nil) -> []u8 {
	body := make([dynamic]u8, context.temp_allocator)
	vp8x(&body, VP8X_ANIM | VP8X_ALPHA | (VP8X_ICC if icc != nil else 0), w, h)
	if icc != nil do chunk(&body, "ICCP", icc)
	anim := make([dynamic]u8, context.temp_allocator)
	put_le(&anim, 0, 4) // background
	put_le(&anim, 0, 2) // loop forever
	chunk(&body, "ANIM", anim[:])
	for f in frames {
		anmf := make([dynamic]u8, context.temp_allocator)
		put_le(&anmf, f.x / 2, 3)
		put_le(&anmf, f.y / 2, 3)
		put_le(&anmf, f.w - 1, 3)
		put_le(&anmf, f.h - 1, 3)
		put_le(&anmf, f.delay_ms, 3)
		append(&anmf, 0x02) // no blending, no disposal
		append(&anmf, ..image_chunk(encode(f.rgba, f.w, f.h)))
		chunk(&body, "ANMF", anmf[:])
	}
	return riff(body[:])
}

@(private = "file")
open_and_decode :: proc(t: ^testing.T, data: []u8, max_px := 0) -> (img: Image, pixels: []u8, ok: bool) {
	err: Error
	detail: string
	img, err, detail = webp_open_data(slice.clone(data), max_px)
	defer delete(detail)
	if !testing.expect_value(t, err, Error.None) do return
	pixels = make([]u8, img.w * img.h * 4, context.temp_allocator)
	err, detail = image_decode(&img, pixels)
	return img, pixels, testing.expect_value(t, err, Error.None)
}

@(test)
webp_struct_sizes :: proc(t: ^testing.T) {
	// From the C headers of libwebp 1.6.0 on a 64-bit target.
	testing.expect_value(t, size_of(Webp_Features), 40)
	testing.expect_value(t, size_of(Webp_Dec_Buffer), 120)
	testing.expect_value(t, size_of(Webp_Decoder_Options), 76)
	testing.expect_value(t, size_of(Webp_Decoder_Config), 240)
	testing.expect_value(t, offset_of(Webp_Decoder_Config, output), 40)
	testing.expect_value(t, offset_of(Webp_Decoder_Config, options), 160)
	testing.expect_value(t, size_of(Webp_Anim_Decoder_Options), 36)
	testing.expect_value(t, size_of(Webp_Anim_Info), 36)
	testing.expect_value(t, size_of(Webp_Data), 16)
}

@(test)
webp_lossless_rgba :: proc(t: ^testing.T) {
	// Lossless keeps every value, alpha too (none fully transparent: the
	// encoder may change the color under alpha 0).
	rgba := []u8{255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 1, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 255}
	img, pixels, ok := open_and_decode(t, encode(rgba, 3, 2))
	defer image_close(&img)
	if !ok do return
	testing.expect_value(t, img.format, Format.Webp)
	testing.expect(t, img.src_w == 3 && img.src_h == 2 && img.w == 3 && img.h == 2)
	testing.expect(t, img.alpha)
	testing.expect(t, img.icc == nil)
	testing.expect(t, slice.equal(pixels, rgba))
}

@(test)
webp_scaled :: proc(t: ^testing.T) {
	rgba := make([]u8, 64 * 32 * 4, context.temp_allocator)
	for i := 0; i < len(rgba); i += 4 do rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3] = 200, 100, 50, 255
	img, pixels, ok := open_and_decode(t, encode(rgba, 64, 32), max_px = 16)
	defer image_close(&img)
	if !ok do return
	testing.expect(t, img.w == 16 && img.h == 8)
	testing.expect(t, slice.equal(pixels, rgba[:len(pixels)]))
}

@(test)
webp_icc_and_header :: proc(t: ^testing.T) {
	rgba := []u8{1, 2, 3, 255, 4, 5, 6, 255}
	profile := []u8{'n', 'o', 't', ' ', 'a', 'n', ' ', 'I', 'C', 'C'}
	body := make([dynamic]u8, context.temp_allocator)
	vp8x(&body, VP8X_ICC, 2, 1)
	chunk(&body, "ICCP", profile)
	append(&body, ..image_chunk(encode(rgba, 2, 1)))
	data := riff(body[:])

	img, pixels, ok := open_and_decode(t, data)
	defer image_close(&img)
	if !ok do return
	testing.expect(t, slice.equal(img.icc, profile))
	testing.expect(t, slice.equal(pixels, rgba))

	// The header pass reads the size from VP8X, from the whole file and
	// from a buffer that ends before the image data.
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-webp-test.webp", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	testing.expect(t, !webp_file_animated(path))
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	hdr, hok, io_error := image_header(path, buf)
	testing.expect(t, hok && !io_error)
	testing.expect_value(t, hdr, Header{2, 1, 1, 0})
	hdr, hok = webp_header(data[:32])
	testing.expect(t, hok)
	testing.expect_value(t, hdr, Header{2, 1, 1, 0})

	o, err, detail := image_open(path, 0)
	defer image_close(&o)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, o.format, Format.Webp)
}

@(test)
webp_animation :: proc(t: ^testing.T) {
	red := []u8{255, 0, 0, 255, 255, 0, 0, 255}
	blue := []u8{0, 0, 255, 255}
	profile := []u8{'p', 'r', 'o', 'f'}
	data := make_anim(2, 1, {{0, 0, 2, 1, red, 50}, {0, 0, 1, 1, blue, 0}}, profile)

	// The player checks the flag before reading the whole file.
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-webp-anim-test.webp", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	testing.expect(t, webp_file_animated(path))

	// Thumbnails and image mode get the first frame.
	img, pixels, ok := open_and_decode(t, data)
	defer image_close(&img)
	if ok do testing.expect(t, slice.equal(pixels, red))

	a, aok := anim_open(data)
	defer anim_destroy(a)
	if !testing.expect(t, aok) do return
	testing.expect(t, a.w == 2 && a.h == 1)
	testing.expect(t, slice.equal(a.icc, profile))
	canvas := make([]u8, 2 * 1 * 4, context.temp_allocator)
	for _ in 0 ..< 2 {
		f, fok := anim_next(a, canvas)
		testing.expect(t, fok)
		testing.expect_value(t, f.delay_ms, 50)
		testing.expect_value(t, f.dirty, Gif_Rect{0, 0, 2, 1})
		testing.expect(t, slice.equal(canvas, red))
		f, fok = anim_next(a, canvas)
		testing.expect(t, fok)
		testing.expect_value(t, f.delay_ms, 0)
		// The second frame covers only the first pixel.
		testing.expect(t, slice.equal(canvas, []u8{0, 0, 255, 255, 255, 0, 0, 255}))
		_, fok = anim_next(a, canvas)
		testing.expect(t, !fok)
		testing.expect_value(t, a.frame, 2)
		anim_rewind(a)
	}
}

@(test)
webp_still_is_not_an_animation :: proc(t: ^testing.T) {
	a, ok := anim_open(encode([]u8{1, 2, 3, 255}, 1, 1))
	testing.expect(t, !ok && a == nil)
	// One frame in the animated format doesn't play either.
	a, ok = anim_open(make_anim(2, 1, {{0, 0, 2, 1, []u8{1, 2, 3, 255, 4, 5, 6, 255}, 100}}))
	testing.expect(t, !ok && a == nil)
}

@(test)
webp_damaged :: proc(t: ^testing.T) {
	data := encode([]u8{1, 2, 3, 255}, 1, 1)
	data[12] = 'X' // not a VP8L chunk any more
	img, err, detail := webp_open_data(slice.clone(data))
	defer image_close(&img)
	defer delete(detail)
	testing.expect_value(t, err, Error.Header)
}

// EXIF comes after the image data, as the format has it. An odd-sized chunk
// before it checks the padding.
@(private = "file")
make_exif_webp :: proc(exif: []u8, flags: u8 = VP8X_EXIF, padding := 0) -> []u8 {
	body := make([dynamic]u8, context.temp_allocator)
	vp8x(&body, flags, 2, 1)
	append(&body, ..image_chunk(encode([]u8{1, 2, 3, 255, 4, 5, 6, 255}, 2, 1)))
	chunk(&body, "XXXX", make([]u8, padding + 1, context.temp_allocator))
	chunk(&body, "EXIF", exif)
	return riff(body[:])
}

@(test)
webp_exif :: proc(t: ^testing.T) {
	prefixed := make([dynamic]u8, context.temp_allocator)
	append(&prefixed, "Exif\x00\x00")
	append(&prefixed, ..sample_tiff())
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-webp-exif-test.webp", dir)
	defer os.remove(path)
	buf := make([]u8, 1 << 10)
	defer delete(buf)
	for exif in ([][]u8{sample_tiff(), prefixed[:]}) {
		data := make_exif_webp(exif, padding = 4000) // the chunk is past `buf`
		testing.expect(t, os.write_entire_file(path, data) == nil)
		img, err, detail := image_open(path, 0, exif = true)
		defer image_close(&img)
		defer delete(detail)
		testing.expect_value(t, err, Error.None)
		testing.expect(t, img.has_exif && img.exif.has_gps)
		testing.expect_value(t, exif_text(&img.exif.make), "SONY")
		testing.expect_value(t, img.orientation, 1) // no tag
		// The second buffer doesn't hold all of the EXIF either.
		for n in ([]int{len(buf), 64}) {
			hdr, ok, io_error := image_header(path, buf[:n])
			testing.expect(t, ok && !io_error)
			testing.expect_value(t, hdr, Header{2, 1, 1, exif_seconds(&img.exif)})
			testing.expect(t, hdr.taken != 0)
		}
	}
}

@(test)
webp_orientation :: proc(t: ^testing.T) {
	// Big-endian TIFF with one IFD entry: Orientation 6.
	tiff := []u8{'M', 'M', 0, 42, 0, 0, 0, 8, 0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, 0, 0, 0, 0}
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-webp-orientation-test.webp", dir)
	defer os.remove(path)
	buf: [1 << 10]u8
	for flags in ([]u8{VP8X_EXIF, 0}) {
		want := 6 if flags != 0 else 1 // not looked for without the flag
		data := make_exif_webp(tiff, flags)
		img, _, ok := open_and_decode(t, data)
		defer image_close(&img)
		if !ok do return
		testing.expect(t, img.src_w == 2 && img.src_h == 1) // as stored
		testing.expect_value(t, img.orientation, want)
		testing.expect(t, os.write_entire_file(path, data) == nil)
		hdr, hok, _ := image_header(path, buf[:])
		testing.expect(t, hok)
		testing.expect_value(t, hdr, Header{2, 1, want, 0})
	}
}

// As heif_exif_failed_read. A cut file and one that ends in zeros have no
// EXIF, which isn't a failure, and the walk stops at the first zeros.
@(test)
webp_exif_failed_read :: proc(t: ^testing.T) {
	data := make_exif_webp(sample_tiff(), padding = 4000)
	at, _, ok := webp_exif_block(&Tiff_Source{data = data})
	testing.expect(t, ok)
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-webp-failed-read-test.webp", dir)
	defer os.remove(path)
	buf: [1 << 10]u8

	testing.expect(t, os.write_entire_file(path, data) == nil)
	w, err := os.open(path, {.Write})
	if !testing.expect(t, err == nil) do return
	defer os.close(w)
	src := Tiff_Source{data = data[:64], f = w}
	_, _, ok = webp_exif_block(&src)
	testing.expect(t, !ok && src.failed)

	testing.expect(t, os.write_entire_file(path, data[:at - 8]) == nil)
	hdr, hok, io_error := image_header(path, buf[:])
	testing.expect(t, hok && !io_error)
	testing.expect_value(t, hdr, Header{2, 1, 1, 0})

	// EXIF after the zeros shows whether the walk went past them.
	zeros := make([dynamic]u8, context.temp_allocator)
	append(&zeros, ..data[:at - 8])
	append(&zeros, ..make([]u8, 64, context.temp_allocator))
	append(&zeros, ..data[at - 8:])
	src = {data = zeros[:]}
	_, _, ok = webp_exif_block(&src)
	testing.expect(t, !ok && !src.failed)
}

@(test)
webp_exif_damaged :: proc(t: ^testing.T) {
	data := make_exif_webp(sample_tiff())
	at, size, ok := webp_exif_block(&Tiff_Source{data = data})
	testing.expect(t, ok)
	testing.expect_value(t, at + size + size & 1, len(data))
	// Cut short anywhere, or any one byte wrong: no read out of bounds.
	for n in 0 ..= len(data) {
		img, _, detail := webp_open_data(slice.clone(data[:n]), exif = true)
		image_close(&img)
		delete(detail)
	}
	for i in 0 ..< len(data) {
		for v in ([]u8{0, 1, 0x7F, 0xFF}) {
			old := data[i]
			data[i] = v
			img, _, detail := webp_open_data(slice.clone(data), exif = true)
			image_close(&img)
			delete(detail)
			data[i] = old
		}
	}
}
