package decode

import "core:fmt"
import "core:os"
import "core:testing"

// Run with ./build.sh test.

// Builds TIFF files: data blocks first, then IFDs, each pointing at what was
// written before it.
@(private = "file")
Tiff :: struct {
	out: [dynamic]u8,
	le:  bool,
}

@(private = "file")
Tag :: struct {
	tag, type: u16,
	count:     u32,
	value:     u32,
}

@(private = "file")
tiff_begin :: proc(le: bool) -> Tiff {
	t := Tiff{le = le}
	append(&t.out, ..([]u8{'I', 'I', 42, 0} if le else []u8{'M', 'M', 0, 42}))
	put32(&t, 0) // IFD0, set by tiff_end
	return t
}

@(private = "file")
put16 :: proc(t: ^Tiff, v: u16) {
	if t.le do append(&t.out, u8(v), u8(v >> 8))
	else do append(&t.out, u8(v >> 8), u8(v))
}

@(private = "file")
put32 :: proc(t: ^Tiff, v: u32) {
	if t.le {
		put16(t, u16(v))
		put16(t, u16(v >> 16))
	} else {
		put16(t, u16(v >> 16))
		put16(t, u16(v))
	}
}

@(private = "file")
blob :: proc(t: ^Tiff, data: []u8) -> u32 {
	if len(t.out) % 2 == 1 do append(&t.out, 0)
	at := u32(len(t.out))
	append(&t.out, ..data)
	return at
}

@(private = "file")
ifd :: proc(t: ^Tiff, tags: []Tag, next: u32 = 0) -> u32 {
	if len(t.out) % 2 == 1 do append(&t.out, 0)
	at := u32(len(t.out))
	put16(t, u16(len(tags)))
	for e in tags {
		put16(t, e.tag)
		put16(t, e.type)
		put32(t, e.count)
		if e.type == 3 && e.count == 1 {
			put16(t, u16(e.value))
			put16(t, 0)
		} else {
			put32(t, e.value)
		}
	}
	put32(t, next)
	return at
}

@(private = "file")
tiff_end :: proc(t: ^Tiff, ifd0: u32) -> []u8 {
	b := [4]u8{u8(ifd0), u8(ifd0 >> 8), u8(ifd0 >> 16), u8(ifd0 >> 24)}
	for i in 0 ..< 4 do t.out[4 + i] = b[i] if t.le else b[3 - i]
	return t.out[:]
}

// SOI, a frame header with `sof` as its marker, SOS: all the header pass reads.
@(private = "file")
fake_jpeg :: proc(w, h: int, sof: u8 = 0xC0) -> []u8 {
	return slice_of(
		0xFF, 0xD8,
		0xFF, sof, 0, 17, 8, u8(h >> 8), u8(h), u8(w >> 8), u8(w), 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1,
		0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0,
		0xFF, 0xD9,
	)
}

@(private = "file")
slice_of :: proc(b: ..u8) -> []u8 {
	out := make([]u8, len(b), context.temp_allocator)
	copy(out, b)
	return out
}

@(private = "file")
SHORT :: 3
@(private = "file")
LONG :: 4

@(private = "file")
write_temp :: proc(t: ^testing.T, name: string, data: []u8) -> string {
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-raw-test-%s", dir, name)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	return path
}

@(private = "file")
preview_of :: proc(t: ^testing.T, name: string, data: []u8) -> (Raw_Preview, bool) {
	path := write_temp(t, name, data)
	defer os.remove(path)
	f, err := os.open(path)
	testing.expect(t, err == nil)
	defer os.close(f)
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	p, ok, io_error := raw_preview(f, buf)
	testing.expect(t, !io_error)
	return p, ok
}

// Like a DNG: IFD0 holds a small preview strip and the orientation, a
// SubIFD the sensor data (as lossless JPEG), another SubIFD a larger
// preview, and IFD1 a thumbnail. The largest preview wins.
@(private = "file")
dng_like :: proc(le: bool) -> (data: []u8, preview_at: u32) {
	t := tiff_begin(le)
	small := fake_jpeg(256, 171)
	large := fake_jpeg(4000, 3000)
	sensor := fake_jpeg(6000, 4000, 0xC3)
	thumb := fake_jpeg(160, 120)
	small_at := blob(&t, small)
	large_at := blob(&t, large)
	sensor_at := blob(&t, sensor)
	thumb_at := blob(&t, thumb)
	raw_ifd := ifd(&t, {
		{0x0103, SHORT, 1, 7},
		{0x0106, SHORT, 1, 32803}, // CFA
		{0x0111, LONG, 1, sensor_at},
		{0x0117, LONG, 1, u32(len(sensor))},
	})
	preview_ifd := ifd(&t, {
		{0x0103, SHORT, 1, 7},
		{0x0106, SHORT, 1, 6}, // YCbCr
		{0x0111, LONG, 1, large_at},
		{0x0117, LONG, 1, u32(len(large))},
	})
	ifd1 := ifd(&t, {{0x0201, LONG, 1, thumb_at}, {0x0202, LONG, 1, u32(len(thumb))}})
	subs := Tiff{le = le}
	put32(&subs, raw_ifd)
	put32(&subs, preview_ifd)
	subs_at := blob(&t, subs.out[:])
	delete(subs.out)
	ifd0 := ifd(&t, {
		{0x0103, SHORT, 1, 7},
		{0x0106, SHORT, 1, 6},
		{0x0111, LONG, 1, small_at},
		{0x0112, SHORT, 1, 6},
		{0x0117, LONG, 1, u32(len(small))},
		{0x014A, LONG, 2, subs_at},
	}, next = ifd1)
	return tiff_end(&t, ifd0), large_at
}

@(test)
raw_preview_picks_the_largest :: proc(t: ^testing.T) {
	for le in ([]bool{true, false}) {
		data, at := dng_like(le)
		defer delete(data)
		p, ok := preview_of(t, "dng", data)
		testing.expect(t, ok)
		testing.expect_value(t, p.w, 4000)
		testing.expect_value(t, p.h, 3000)
		testing.expect_value(t, p.offset, i64(at))
		testing.expect_value(t, p.orientation, 6)
	}
}

// Like a CR2: IFD0 is a full-size JPEG strip, and the sensor data is a
// lossless JPEG strip with no photometric tag, which only its frame header
// tells apart.
@(test)
raw_preview_skips_lossless :: proc(t: ^testing.T) {
	t_ := tiff_begin(true)
	full := fake_jpeg(5472, 3648)
	sensor := fake_jpeg(5568, 3708, 0xC3)
	full_at := blob(&t_, full)
	sensor_at := blob(&t_, sensor)
	raw_ifd := ifd(&t_, {{0x0103, SHORT, 1, 6}, {0x0111, LONG, 1, sensor_at}, {0x0117, LONG, 1, u32(len(sensor))}})
	ifd0 := ifd(&t_, {
		{0x0103, SHORT, 1, 6},
		{0x0111, LONG, 1, full_at},
		{0x0112, SHORT, 1, 8},
		{0x0117, LONG, 1, u32(len(full))},
	}, next = raw_ifd)
	data := tiff_end(&t_, ifd0)
	defer delete(data)
	p, ok := preview_of(t, "cr2", data)
	testing.expect(t, ok)
	testing.expect_value(t, p.w, 5472)
	testing.expect_value(t, p.orientation, 8)
}

@(test)
raw_preview_rejects_bad_files :: proc(t: ^testing.T) {
	// Only sensor data.
	{
		t_ := tiff_begin(true)
		sensor := fake_jpeg(100, 100)
		at := blob(&t_, sensor)
		ifd0 := ifd(&t_, {{0x0103, SHORT, 1, 7}, {0x0106, SHORT, 1, 34892}, {0x0111, LONG, 1, at}, {0x0117, LONG, 1, u32(len(sensor))}})
		data := tiff_end(&t_, ifd0)
		defer delete(data)
		_, ok := preview_of(t, "linear", data)
		testing.expect(t, !ok)
	}
	// A preview pointing past the end of the file.
	{
		t_ := tiff_begin(true)
		ifd0 := ifd(&t_, {{0x0201, LONG, 1, 100000}, {0x0202, LONG, 1, 5000}})
		data := tiff_end(&t_, ifd0)
		defer delete(data)
		_, ok := preview_of(t, "past-end", data)
		testing.expect(t, !ok)
	}
	// IFDs linked in a loop still end.
	{
		t_ := tiff_begin(false)
		jpeg := fake_jpeg(640, 480)
		at := blob(&t_, jpeg)
		ifd0_at := u32(len(t_.out) + len(t_.out) % 2)
		ifd0 := ifd(&t_, {{0x0201, LONG, 1, at}, {0x0202, LONG, 1, u32(len(jpeg))}}, next = ifd0_at)
		testing.expect_value(t, ifd0, ifd0_at)
		data := tiff_end(&t_, ifd0)
		defer delete(data)
		p, ok := preview_of(t, "loop", data)
		testing.expect(t, ok)
		testing.expect_value(t, p.w, 640)
	}
	_, ok := preview_of(t, "not-tiff", slice_of('P', 'K', 3, 4, 0, 0, 0, 0))
	testing.expect(t, !ok)
}

// The whole path through image_open and image_header: a real JPEG inside a
// TIFF decodes with the RAW's orientation.
@(test)
raw_preview_decodes :: proc(t: ^testing.T) {
	pixels := make([]u8, 64 * 48 * 4)
	defer delete(pixels)
	for &b in pixels do b = 0x80
	jpeg, ok := jpeg_encode(pixels, 64, 48, 90)
	testing.expect(t, ok)
	defer delete(jpeg)
	t_ := tiff_begin(true)
	at := blob(&t_, jpeg)
	ifd0 := ifd(&t_, {{0x0112, SHORT, 1, 5}, {0x0201, LONG, 1, at}, {0x0202, LONG, 1, u32(len(jpeg))}})
	data := tiff_end(&t_, ifd0)
	defer delete(data)
	path := write_temp(t, "decode.dng", data)
	defer os.remove(path)

	buf := make([]u8, 16 << 10)
	defer delete(buf)
	hdr, hok, _ := image_header(path, buf)
	testing.expect(t, hok)
	testing.expect_value(t, hdr, Header{64, 48, 5, 0})

	j, err, detail := image_open(path, 0)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	defer image_close(&j)
	testing.expect_value(t, j.w, 64)
	testing.expect_value(t, j.orientation, 5)
	out := make([]u8, j.w * j.h * 4)
	defer delete(out)
	derr, ddetail := image_decode(&j, out)
	defer delete(ddetail)
	testing.expect_value(t, derr, Error.None)
}

// A preview whose stored length cuts off its image data loses to a smaller
// one that's whole.
@(test)
raw_preview_skips_truncated :: proc(t: ^testing.T) {
	t_ := tiff_begin(true)
	big := fake_jpeg(4000, 3000)
	small := fake_jpeg(1600, 1200)
	big_at := blob(&t_, big)
	small_at := blob(&t_, small)
	ifd1 := ifd(&t_, {{0x0201, LONG, 1, small_at}, {0x0202, LONG, 1, u32(len(small))}})
	// Ends before FF D9.
	ifd0 := ifd(&t_, {{0x0201, LONG, 1, big_at}, {0x0202, LONG, 1, u32(len(big) - 4)}}, next = ifd1)
	data := tiff_end(&t_, ifd0)
	defer delete(data)
	p, ok := preview_of(t, "truncated", data)
	testing.expect(t, ok)
	testing.expect_value(t, p.w, 1600)
}

// Without an Orientation tag in IFD0, the preview's own Exif one is used.
@(test)
raw_preview_orientation_from_preview :: proc(t: ^testing.T) {
	exif := slice_of(
		'E', 'x', 'i', 'f', 0, 0,
		'M', 'M', 0, 42, 0, 0, 0, 8,
		0, 1,
		0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 8, 0, 0,
		0, 0, 0, 0,
	)
	jpeg := make([dynamic]u8, context.temp_allocator)
	append(&jpeg, 0xFF, 0xD8, 0xFF, 0xE1, 0, u8(len(exif) + 2))
	append(&jpeg, ..exif)
	append(&jpeg, ..fake_jpeg(640, 480)[2:])
	t_ := tiff_begin(true)
	at := blob(&t_, jpeg[:])
	ifd0 := ifd(&t_, {{0x0201, LONG, 1, at}, {0x0202, LONG, 1, u32(len(jpeg))}})
	data := tiff_end(&t_, ifd0)
	defer delete(data)
	p, ok := preview_of(t, "exif-orientation", data)
	testing.expect(t, ok)
	testing.expect_value(t, p.orientation, 8)
}

// flashraw is linked and reports failures as errors: the fake sensor data
// here is a lossless JPEG header with nothing after it.
@(test)
raw_develop_fails_cleanly :: proc(t: ^testing.T) {
	testing.expect(t, raw_library_version() != "")

	d, err, detail := raw_develop("/nonexistent/pixe-raw-test.dng")
	testing.expect_value(t, err, Error.Read)
	delete(detail)

	data, _ := dng_like(true)
	defer delete(data)
	path := write_temp(t, "develop.dng", data)
	defer os.remove(path)
	d, err, detail = raw_develop(path)
	defer delete(detail)
	testing.expect(t, err != .None)
	testing.expect(t, d.frame == nil)
}

// A file that couldn't be read isn't recorded as one without a preview.
@(test)
raw_preview_failed_read :: proc(t: ^testing.T) {
	data, preview_at := dng_like(true)
	defer delete(data)
	path := write_temp(t, "failed-read.dng", data)
	defer os.remove(path)
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	// The TIFF header, the IFDs, the preview.
	for from in ([]i64{0, 1, i64(preview_at)}) {
		f, err := os.open(path)
		if !testing.expect(t, err == nil) do return
		defer os.close(f)
		fail_reads_from(f, from)
		_, ok, io_error := raw_preview(f, buf)
		testing.expectf(t, !ok && io_error, "not reported from byte %d", from)
	}
}

// Exif that can't be read, in the preview used or in another, doesn't stop
// the RAW from opening.
@(test)
raw_preview_failed_exif :: proc(t: ^testing.T) {
	with_exif :: proc(w, h: int) -> []u8 {
		jpeg := make([dynamic]u8, context.temp_allocator)
		append(&jpeg, 0xFF, 0xD8, 0xFF, 0xE1, 0, u8(len(FAR_EXIF) + 2))
		append(&jpeg, ..FAR_EXIF[:])
		append(&jpeg, ..fake_jpeg(w, h)[2:])
		return jpeg[:]
	}
	for previews in ([][2][]u8{{with_exif(160, 120), fake_jpeg(4000, 3000)}, {fake_jpeg(160, 120), with_exif(4000, 3000)}}) {
		t_ := tiff_begin(true)
		small, large := previews[0], previews[1]
		small_at, large_at := blob(&t_, small), blob(&t_, large)
		ifd1 := ifd(&t_, {{0x0201, LONG, 1, large_at}, {0x0202, LONG, 1, u32(len(large))}})
		ifd0 := ifd(&t_, {{0x0201, LONG, 1, small_at}, {0x0202, LONG, 1, u32(len(small))}}, next = ifd1)
		data := tiff_end(&t_, ifd0)
		defer delete(data)
		path := write_temp(t, "failed-exif.dng", data)
		defer os.remove(path)
		f, err := os.open(path)
		if !testing.expect(t, err == nil) do return
		defer os.close(f)
		fail_reads_from(f, i64(len(data)))
		buf: [1 << 10]u8
		p, ok, io_error := raw_preview(f, buf[:])
		testing.expect(t, ok && !io_error)
		testing.expect_value(t, p.w, 4000)
	}
}
