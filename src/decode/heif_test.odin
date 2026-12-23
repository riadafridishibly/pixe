package decode

import "core:fmt"
import "core:os"
import "core:testing"

@(private = "file")
be_bytes :: proc(b: ^[dynamic]u8, v, n: int) {
	for i := n - 1; i >= 0; i -= 1 do append(b, u8(v >> uint(i * 8)))
}

@(private = "file")
box :: proc(type: string, parts: ..[]u8) -> []u8 {
	b := make([dynamic]u8, context.temp_allocator)
	size := 8
	for p in parts do size += len(p)
	be_bytes(&b, size, 4)
	append(&b, type)
	for p in parts do append(&b, ..p)
	return b[:]
}

@(private = "file")
Heif_Options :: struct {
	no_exif:      bool, // the second item isn't an Exif one
	wide:         bool, // 32-bit item ids and 64-bit offsets (infe 3, iloc 2)
	pad:          int, // bytes between `meta` and the item
	length_extra: int, // added to the item's length in iloc
	offset_extra: int, // added to its offset
}

// ftyp, meta (hdlr, iinf, iloc) and mdat, with a picture item and then an
// Exif item holding sample_tiff() after an "Exif\0\0" header, as iPhones
// write it.
@(private = "file")
make_heif :: proc(o: Heif_Options = {}) -> []u8 {
	id_size, offset_size := 2, 4
	if o.wide do id_size, offset_size = 4, 8

	infe :: proc(id, id_size: int, type: string) -> []u8 {
		b := make([dynamic]u8, context.temp_allocator)
		append(&b, 2 if id_size == 2 else 3, 0, 0, 0)
		be_bytes(&b, id, id_size)
		be_bytes(&b, 0, 2) // protection
		append(&b, type)
		append(&b, 0) // name
		return box("infe", b[:])
	}
	iinf := box("iinf", {0, 0, 0, 0, 0, 2}, infe(1, id_size, "hvc1"), infe(7, id_size, "mime" if o.no_exif else "Exif"))

	item := make([dynamic]u8, context.temp_allocator)
	be_bytes(&item, 6, 4)
	append(&item, "Exif\x00\x00")
	append(&item, ..sample_tiff())

	iloc :: proc(o: Heif_Options, id_size, offset_size, at, length: int) -> []u8 {
		b := make([dynamic]u8, context.temp_allocator)
		append(&b, 2 if o.wide else 1, 0, 0, 0)
		append(&b, u8(offset_size << 4 | 4), 0)
		be_bytes(&b, 2, id_size)
		// The picture has two extents, to be stepped over.
		be_bytes(&b, 1, id_size)
		be_bytes(&b, 0, 4) // method, data reference
		be_bytes(&b, 2, 2)
		for _ in 0 ..< 2 {
			be_bytes(&b, 0, offset_size)
			be_bytes(&b, 1, 4)
		}
		be_bytes(&b, 7, id_size)
		be_bytes(&b, 0, 4)
		be_bytes(&b, 1, 2)
		be_bytes(&b, at + o.offset_extra, offset_size)
		be_bytes(&b, length + o.length_extra, 4)
		return box("iloc", b[:])
	}
	ftyp := box("ftyp", transmute([]u8)string("heic\x00\x00\x00\x00mif1heic"))
	hdlr := box("hdlr", make([]u8, 24, context.temp_allocator))
	meta :: proc(hdlr, iinf, iloc: []u8) -> []u8 {return box("meta", {0, 0, 0, 0}, hdlr, iinf, iloc)}
	// The offset doesn't change the size of `meta`.
	at := len(ftyp) + len(meta(hdlr, iinf, iloc(o, id_size, offset_size, 0, 0))) + 8 + o.pad

	b := make([dynamic]u8, context.temp_allocator)
	append(&b, ..ftyp)
	append(&b, ..meta(hdlr, iinf, iloc(o, id_size, offset_size, at, len(item))))
	append(&b, ..box("mdat", make([]u8, o.pad, context.temp_allocator), item[:]))
	return b[:]
}

@(test)
heif_exif_item :: proc(t: ^testing.T) {
	for wide in ([]bool{false, true}) {
		data := make_heif({wide = wide})
		testing.expect_value(t, sniff(data), Format.Heif)
		e, ok := heif_exif(&Tiff_Source{data = data})
		testing.expect(t, ok)
		testing.expect_value(t, exif_text(&e.make), "SONY")
		testing.expect_value(t, exif_text(&e.lens), "Viltrox 85mm F1.8")
		testing.expect_value(t, exif_text(&e.taken), "2025:01:11 19:28:15")
		testing.expect(t, e.has_gps)
	}
}

// As the header pass reads it: only the first bytes in memory, ending
// before, inside or after `meta`, and the item past them.
@(test)
heif_exif_from_file :: proc(t: ^testing.T) {
	data := make_heif({pad = 1000})
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-heif-exif-test.heic", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	f, err := os.open(path)
	if !testing.expect(t, err == nil) do return
	defer os.close(f)
	for n in ([]int{0, 16, 100, 600, len(data) - 100, len(data)}) {
		e, ok := heif_exif(&Tiff_Source{data = data[:n], f = f})
		testing.expectf(t, ok, "nothing found with %d bytes in memory", n)
		testing.expect_value(t, exif_text(&e.taken), "2025:01:11 19:28:15")
	}
}

// A read that fails isn't the same as a file without EXIF: the header pass
// tries it again. Reads fail here because the file is open only for writing.
@(test)
heif_exif_failed_read :: proc(t: ^testing.T) {
	data := make_heif({pad = 1000})
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-heif-failed-read-test.heic", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	f, err := os.open(path, {.Write})
	if !testing.expect(t, err == nil) do return
	defer os.close(f)
	// In `meta`, then at the start of the item, then inside its TIFF block.
	for n in ([]int{16, 600, len(data) - 100}) {
		src := Tiff_Source{data = data[:n], f = f}
		_, _ = heif_exif(&src)
		testing.expectf(t, src.failed, "not reported with %d bytes in memory", n)
	}
	// Reaching the end isn't a failure.
	r, rerr := os.open(path)
	if !testing.expect(t, rerr == nil) do return
	defer os.close(r)
	testing.expect(t, os.write_entire_file(path, data[:len(data) - 100]) == nil)
	src := Tiff_Source{f = r}
	_, _ = heif_exif(&src)
	testing.expect(t, !src.failed)
}

@(test)
heif_exif_damaged :: proc(t: ^testing.T) {
	none :: proc(t: ^testing.T, data: []u8, loc := #caller_location) {
		_, ok := heif_exif(&Tiff_Source{data = data})
		testing.expect(t, !ok, loc = loc)
	}
	none(t, make_heif({no_exif = true}))
	none(t, make_heif({length_extra = 1})) // one byte past the end of the file
	none(t, make_heif({offset_extra = 1 << 30}))
	none(t, make_heif({wide = true, offset_extra = max(int) - 1000})) // near the largest offset
	none(t, make_heif({wide = true, offset_extra = min(int)})) // negative as an int

	// Cut short anywhere, there's no item; the item is last in the file.
	data := make_heif()
	for n in 0 ..< len(data) do none(t, data[:n])

	// Any one byte wrong: whatever comes out, no read out of bounds.
	for i in 0 ..< len(data) {
		for v in ([]u8{0, 1, 0x7F, 0x80, 0xFF}) {
			old := data[i]
			data[i] = v
			_, _ = heif_exif(&Tiff_Source{data = data})
			data[i] = old
		}
	}
}
