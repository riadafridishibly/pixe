package decode

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"

// A little-endian TIFF stream with IFD0 (Make, Model, Exif and GPS
// pointers), an Exif IFD and a GPS IFD. Values over 4 bytes go after the
// IFDs.
@(private = "file")
Tiff_Builder :: struct {
	buf:  [dynamic]u8,
	data: [dynamic]u8, // out-of-line values, appended at `data_at`
}

@(private = "file")
put16 :: proc(b: ^[dynamic]u8, v: int) {append(b, u8(v), u8(v >> 8))}
@(private = "file")
put32 :: proc(b: ^[dynamic]u8, v: int) {append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))}

@(private = "file")
Entry :: struct {
	tag, type, count: int,
	value:            []u8, // little-endian bytes
}

@(private = "file")
ascii :: proc(s: string) -> Entry {
	v := make([]u8, len(s) + 1, context.temp_allocator)
	copy(v, s)
	return {0, 2, len(v), v}
}

@(private = "file")
rationals :: proc(pairs: ..[2]int) -> Entry {
	b: [dynamic]u8
	b.allocator = context.temp_allocator
	for p in pairs {put32(&b, p[0]); put32(&b, p[1])}
	return {0, 5, len(pairs), b[:]}
}

@(private = "file")
short :: proc(v: int) -> Entry {
	b: [dynamic]u8
	b.allocator = context.temp_allocator
	put16(&b, v)
	return {0, 3, 1, b[:]}
}

@(private = "file")
long :: proc(v: int) -> Entry {
	b: [dynamic]u8
	b.allocator = context.temp_allocator
	put32(&b, v)
	return {0, 4, 1, b[:]}
}

@(private = "file")
tagged :: proc(tag: int, e: Entry) -> Entry {
	e := e
	e.tag = tag
	return e
}

// Lays out IFDs one after another from offset 8, then their long values.
@(private = "file")
build :: proc(ifds: [][]Entry) -> []u8 {
	ifd_size :: proc(es: []Entry) -> int {return 2 + 12 * len(es) + 4}
	data_at := 8
	for es in ifds do data_at += ifd_size(es)
	b: [dynamic]u8
	b.allocator = context.temp_allocator
	data: [dynamic]u8
	data.allocator = context.temp_allocator
	append(&b, 'I', 'I', 42, 0)
	put32(&b, 8)
	for es in ifds {
		put16(&b, len(es))
		for e in es {
			put16(&b, e.tag); put16(&b, e.type); put32(&b, e.count)
			if len(e.value) <= 4 {
				v: [4]u8
				copy(v[:], e.value)
				append(&b, ..v[:])
			} else {
				put32(&b, data_at + len(data))
				append(&data, ..e.value)
			}
		}
		put32(&b, 0)
	}
	append(&b, ..data[:])
	return b[:]
}

@(private)
sample_tiff :: proc() -> []u8 {
	// IFD0 at 8 holds 5 entries (2 + 60 + 4 = 66 bytes): the Exif IFD
	// follows at 74, holding 7 (90 bytes), then the GPS IFD at 164.
	ifd0 := []Entry {
		tagged(0x010F, ascii("SONY")),
		tagged(0x0110, ascii("ILCE-6400")),
		tagged(0x0131, ascii("ILCE-6400 v2.00")),
		tagged(0x8769, long(74)),
		tagged(0x8825, {0, 13, 1, long(164).value}), // type IFD, not LONG
	}
	exif := []Entry {
		tagged(0x829A, rationals({1, 160})),
		tagged(0x829D, rationals({18, 10})),
		tagged(0x8827, short(8000)),
		tagged(0x9003, ascii("2025:01:11 19:28:15")),
		tagged(0x9204, {0, 10, 1, rationals({-1, 3}).value}),
		tagged(0x9209, short(16)),
		tagged(0xA434, ascii("Viltrox 85mm F1.8")),
	}
	gps := []Entry {
		tagged(1, {0, 2, 2, {'S', 0}}),
		tagged(2, rationals({33, 1}, {51, 1}, {36, 1})),
		tagged(3, {0, 2, 2, {'E', 0}}),
		tagged(4, rationals({151, 1}, {12, 1}, {0, 1})),
	}
	return build({ifd0, exif, gps})
}

@(test)
exif_reads_camera_exposure_and_gps :: proc(t: ^testing.T) {
	e, ok := exif_parse(&Tiff_Source{data = sample_tiff()})
	testing.expect(t, ok)
	testing.expect_value(t, exif_text(&e.make), "SONY")
	testing.expect_value(t, exif_text(&e.model), "ILCE-6400")
	testing.expect_value(t, exif_text(&e.software), "ILCE-6400 v2.00")
	testing.expect_value(t, exif_text(&e.lens), "Viltrox 85mm F1.8")
	testing.expect_value(t, exif_text(&e.taken), "2025:01:11 19:28:15")
	testing.expect_value(t, exif_text(&e.offset), "")
	testing.expect(t, abs(e.exposure - 1.0 / 160) < 1e-6)
	testing.expect(t, abs(e.f_number - 1.8) < 1e-6)
	testing.expect_value(t, e.iso, 8000)
	testing.expect(t, e.has_bias && abs(e.bias + 1.0 / 3) < 1e-6)
	testing.expect_value(t, e.flash, 16)
	testing.expect_value(t, e.focal, 0)
	testing.expect(t, e.has_gps)
	testing.expect(t, math.abs(e.lat + (33 + 51.0 / 60 + 36.0 / 3600)) < 1e-9)
	testing.expect(t, math.abs(e.lon - (151 + 12.0 / 60)) < 1e-9)
}

@(test)
exif_from_jpeg_app1 :: proc(t: ^testing.T) {
	tiff := sample_tiff()
	jpeg: [dynamic]u8
	jpeg.allocator = context.temp_allocator
	append(&jpeg, 0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0) // a short APP0 first
	n := len(tiff) + 8
	append(&jpeg, 0xFF, 0xE1, u8(n >> 8), u8(n))
	append(&jpeg, ..transmute([]u8)string("Exif\x00\x00"))
	append(&jpeg, ..tiff)
	append(&jpeg, 0xFF, 0xD9)
	block := jpeg_exif_block(jpeg[:])
	testing.expect_value(t, len(block), len(tiff))
	e, ok := exif_parse(&Tiff_Source{data = block})
	testing.expect(t, ok)
	testing.expect_value(t, e.iso, 8000)
}

@(test)
exif_rejects_garbage :: proc(t: ^testing.T) {
	_, ok := exif_parse(&Tiff_Source{data = {'I', 'I', 42, 0, 0xFF, 0xFF, 0xFF, 0x7F}})
	testing.expect(t, !ok)
	testing.expect(t, jpeg_exif_block({0xFF, 0xD8, 0xFF, 0xDA}) == nil)
	short_ifd := sample_tiff()[:40] // IFD0 cut off mid-entry
	_, ok = exif_parse(&Tiff_Source{data = short_ifd})
	testing.expect(t, !ok)
}

@(test)
exif_seconds_with_and_without_offset :: proc(t: ^testing.T) {
	e: Exif
	text :: proc(t: ^Exif_Text, s: string) {t.len = u8(copy(t.buf[:], s))}
	text(&e.taken, "2025:01:11 19:28:15")
	testing.expect_value(t, exif_seconds(&e), 1736623695) // local time read as UTC
	text(&e.offset, "+06:00")
	testing.expect_value(t, exif_seconds(&e), 1736623695 - 6 * 3600)
	text(&e.offset, "-03:30")
	testing.expect_value(t, exif_seconds(&e), 1736623695 + 3 * 3600 + 30 * 60)
	for bad in ([]string{"", "0000:00:00 00:00:00", "    :  :     :  :  ", "2025:13:01 00:00:00"}) {
		text(&e.taken, bad)
		testing.expect_value(t, exif_seconds(&e), 0)
	}
}

// The first bytes in memory, the rest from the file: the Exif IFD with the
// date lies past the part in memory.
@(test)
exif_reads_past_memory_from_file :: proc(t: ^testing.T) {
	tiff := sample_tiff()
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-exif-split-test.bin", dir)
	file: [dynamic]u8
	file.allocator = context.temp_allocator
	append(&file, ..[]u8{1, 2, 3, 4, 5}) // the TIFF starts 5 bytes in
	append(&file, ..tiff)
	testing.expect(t, os.write_entire_file(path, file[:]) == nil)
	defer os.remove(path)
	f, err := os.open(path)
	testing.expect(t, err == nil)
	defer os.close(f)

	e, ok := exif_parse(&Tiff_Source{data = tiff[:40], f = f, base = 5})
	testing.expect(t, ok)
	testing.expect_value(t, exif_text(&e.taken), "2025:01:11 19:28:15")
	_, ok = exif_parse(&Tiff_Source{data = tiff[:40]})
	testing.expect(t, !ok)
}

// The header pass reads the date with a buffer smaller than the Exif block.
@(test)
exif_date_in_jpeg_header :: proc(t: ^testing.T) {
	tiff := sample_tiff()
	jpeg: [dynamic]u8
	jpeg.allocator = context.temp_allocator
	append(&jpeg, 0xFF, 0xD8)
	n := len(tiff) + 8
	append(&jpeg, 0xFF, 0xE1, u8(n >> 8), u8(n))
	append(&jpeg, ..transmute([]u8)string("Exif\x00\x00"))
	append(&jpeg, ..tiff)
	append(&jpeg, 0xFF, 0xC0, 0, 17, 8, 0, 20, 0, 10, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1)
	append(&jpeg, 0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0)
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-exif-date-test.jpg", dir)
	testing.expect(t, os.write_entire_file(path, jpeg[:]) == nil)
	defer os.remove(path)
	buf: [64]u8
	hdr, ok, _ := jpeg_header(path, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, hdr, Header{10, 20, 1, 1736623695})
}
