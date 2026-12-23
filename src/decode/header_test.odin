package decode

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:testing"

// Run with ./build.sh test.

@(private = "file")
segment :: proc(out: ^[dynamic]u8, marker: u8, payload: []u8) {
	n := len(payload) + 2
	append(out, 0xFF, marker, u8(n >> 8), u8(n))
	append(out, ..payload)
}

// SOI, optional padding segment, Exif with `orientation`, SOF0, SOS; or the
// Exif block after SOF0 with `exif_last`.
@(private = "file")
make_jpeg :: proc(w, h, orientation: int, padding: int, exif_last := false) -> [dynamic]u8 {
	out: [dynamic]u8
	append(&out, 0xFF, 0xD8)
	if padding > 0 {
		pad := make([]u8, padding, context.temp_allocator)
		segment(&out, 0xE2, pad)
	}
	// Big-endian TIFF, one IFD entry: Orientation, SHORT, count 1.
	exif := [?]u8 {
		'E', 'x', 'i', 'f', 0, 0,
		'M', 'M', 0, 42, 0, 0, 0, 8,
		0, 1,
		0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, u8(orientation), 0, 0,
		0, 0, 0, 0,
	}
	sof := [?]u8{8, u8(h >> 8), u8(h), u8(w >> 8), u8(w), 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1}
	if !exif_last do segment(&out, 0xE1, exif[:])
	segment(&out, 0xC0, sof[:])
	if exif_last do segment(&out, 0xE1, exif[:])
	segment(&out, 0xDA, {1, 1, 0, 0, 63, 0})
	return out
}

@(private = "file")
read_header :: proc(t: ^testing.T, name: string, data: []u8, buf_size: int) -> (Header, bool) {
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-header-test-%s.jpg", dir, name)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	buf := make([]u8, buf_size)
	defer delete(buf)
	hdr, ok, io_error := jpeg_header(path, buf)
	testing.expect(t, !io_error)
	return hdr, ok
}

@(test)
header_size_and_orientation :: proc(t: ^testing.T) {
	data := make_jpeg(4000, 3000, 6, 0)
	defer delete(data)
	hdr, ok := read_header(t, "plain", data[:], 16 << 10)
	testing.expect(t, ok)
	testing.expect_value(t, hdr, Header{4000, 3000, 6, 0})
}

// A segment longer than the buffer is skipped by reading again after it.
@(test)
header_after_large_segment :: proc(t: ^testing.T) {
	data := make_jpeg(640, 480, 8, 40000)
	defer delete(data)
	hdr, ok := read_header(t, "large", data[:], 4096)
	testing.expect(t, ok)
	testing.expect_value(t, hdr, Header{640, 480, 8, 0})
}

// An Exif block that doesn't fit the buffer still gives its orientation
// when the tag is in the part that does.
@(test)
header_exif_larger_than_buffer :: proc(t: ^testing.T) {
	data := make_jpeg(100, 200, 3, 0)
	defer delete(data)
	hdr, ok := read_header(t, "small-buf", data[:], 34)
	testing.expect(t, ok)
	testing.expect_value(t, hdr, Header{100, 200, 3, 0})
}

// Not where the standard puts it, but the decoder finds it there, so the
// header pass must too or the two would disagree on the aspect.
@(test)
header_exif_after_frame_header :: proc(t: ^testing.T) {
	data := make_jpeg(4000, 3000, 6, 0, exif_last = true)
	defer delete(data)
	hdr, ok := read_header(t, "exif-last", data[:], 16 << 10)
	testing.expect(t, ok)
	testing.expect_value(t, hdr, Header{4000, 3000, 6, 0})
	testing.expect_value(t, jpeg_orientation(data[:]), 6)
}

@(test)
header_rejects_bad_files :: proc(t: ^testing.T) {
	data := make_jpeg(100, 200, 1, 0)
	defer delete(data)
	// Cut before the frame header.
	_, ok := read_header(t, "cut", data[:40], 16 << 10)
	testing.expect(t, !ok)
	_, ok = read_header(t, "png", {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}, 16 << 10)
	testing.expect(t, !ok)
	_, ok = read_header(t, "empty", {}, 16 << 10)
	testing.expect(t, !ok)
}

// A file that can't be read isn't the same as one that isn't a JPEG: the
// cache records only the second.
@(test)
header_read_error :: proc(t: ^testing.T) {
	buf := make([]u8, 1024)
	defer delete(buf)
	_, ok, io_error := jpeg_header("/nonexistent/pixe-header-test.jpg", buf)
	testing.expect(t, !ok)
	testing.expect(t, io_error)
}

// Makes reads of `f` that start at `at` or later fail, as on a disk that
// was unplugged.
@(private)
fail_reads_from :: proc(f: ^os.File, at: i64) {
	@(thread_local) from: i64
	@(thread_local) real: os.File_Stream_Proc
	from, real = at, f.stream.procedure
	f.stream.procedure = proc(data: rawptr, mode: os.File_Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From, allocator: runtime.Allocator) -> (n: i64, err: os.Error) {
		if mode == .Read_At && offset >= from do return 0, .Invalid_File
		return real(data, mode, p, offset, whence, allocator)
	}
}

// An Exif block whose Make is stored 100000 bytes into it.
@(private)
FAR_EXIF := [?]u8 {
	'E', 'x', 'i', 'f', 0, 0,
	'M', 'M', 0, 42, 0, 0, 0, 8,
	0, 1,
	0x01, 0x0F, 0, 2, 0, 0, 0, 5, 0, 1, 0x86, 0xA0,
	0, 0, 0, 0,
}

// A read that fails partway is reported, whether or not the size was found.
@(test)
header_failed_read :: proc(t: ^testing.T) {
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-header-test-failed-read.jpg", dir)
	defer os.remove(path)
	read :: proc(t: ^testing.T, path: string, data: []u8, from: i64) -> (Header, bool, bool) {
		testing.expect(t, os.write_entire_file(path, data) == nil)
		f, err := os.open(path)
		testing.expect(t, err == nil)
		defer os.close(f)
		fail_reads_from(f, from)
		buf: [64]u8
		hdr, _, ok, io_error := jpeg_header_at(f, 0, buf[:])
		return hdr, ok, io_error
	}

	// At the start, then on the way to the frame header.
	data := make_jpeg(640, 480, 6, 4000)
	defer delete(data)
	for from in ([]i64{0, 1}) {
		_, ok, io_error := read(t, path, data[:], from)
		testing.expect(t, !ok && io_error)
	}

	// Inside an Exif block larger than the buffer, after the frame header.
	exif := make([dynamic]u8, context.temp_allocator)
	append(&exif, "Exif\x00\x00")
	append(&exif, ..sample_tiff())
	jpeg := make([dynamic]u8, context.temp_allocator)
	append(&jpeg, 0xFF, 0xD8)
	segment(&jpeg, 0xC0, {8, 1, 224, 2, 128, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1})
	at := i64(len(jpeg))
	segment(&jpeg, 0xE1, exif[:])
	hdr, ok, io_error := read(t, path, jpeg[:], max(i64))
	testing.expect(t, ok && !io_error && hdr.taken != 0)
	hdr, ok, io_error = read(t, path, jpeg[:], at + 1)
	testing.expect(t, ok && io_error)
	testing.expect_value(t, hdr, Header{640, 480, 1, 0})

	// Before the frame header, which is still read.
	clear(&jpeg)
	append(&jpeg, 0xFF, 0xD8)
	segment(&jpeg, 0xE1, FAR_EXIF[:])
	segment(&jpeg, 0xE2, make([]u8, 200, context.temp_allocator)) // so that the buffer is filled again
	segment(&jpeg, 0xC0, {8, 1, 224, 2, 128, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1})
	hdr, ok, io_error = read(t, path, jpeg[:], i64(len(jpeg)))
	testing.expect(t, ok && io_error)
	testing.expect_value(t, hdr, Header{640, 480, 1, 0})
}
