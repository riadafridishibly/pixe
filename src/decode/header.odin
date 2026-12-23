package decode

import "core:os"

Header :: struct {
	w, h:        int, // as stored, before orientation
	orientation: int, // EXIF, 1-8
	taken:       i64, // EXIF date taken, see exif_seconds; 0 when there is none
}

// Reads a JPEG's size, EXIF orientation and date taken from its markers
// without decoding: it walks the segments from the start of the file,
// reading into `buf` (scratch space; 16 KB keeps it to one read for most
// files), and stops at the frame header, or at the image data if no Exif
// block came before the frame header (jpeg_orientation looks that far too).
// Returns false if the file can't be read or has no frame header before the
// image data. `io_error` tells that a read failed, which may succeed on
// another try; with a size found, the orientation or the date may be missing.
jpeg_header :: proc(path: string, buf: []u8) -> (hdr: Header, ok: bool, io_error: bool) {
	f, err := os.open(path)
	if err != nil do return {}, false, true
	defer os.close(f)
	hdr, _, ok, io_error = jpeg_header_at(f, 0, buf)
	return
}

// The same for a JPEG that starts `start` bytes into an open file, such as
// a RAW file's preview. `sof` is the frame header's marker: C0 baseline, C1
// extended, C2 progressive, C3 lossless, and so on.
@(private)
jpeg_header_at :: proc(f: ^os.File, start: i64, buf: []u8) -> (hdr: Header, sof: u8, ok: bool, io_error: bool) {
	base := start // file offset of buf[0]
	n := fill(f, buf, base, &io_error)
	if io_error || n < 4 || buf[0] != 0xFF || buf[1] != 0xD8 do return
	hdr.orientation = 1
	exif := false
	i := 2
	for {
		if i + 4 > n {
			base += i64(i)
			i = 0
			n = fill(f, buf, base, &io_error)
			if io_error || n < 4 do return
		}
		if buf[i] != 0xFF do return
		marker := buf[i + 1]
		switch marker {
		case 0xFF: // fill byte
			i += 1
			continue
		case 0x01, 0xD0 ..= 0xD7: // no length field
			i += 2
			continue
		case 0xD9, 0xDA: // end of image, start of scan
			return
		}
		size := int(buf[i + 2]) << 8 | int(buf[i + 3])
		if size < 2 do return
		// SOF0-15, except DHT (C4), JPG (C8) and DAC (CC).
		is_sof := marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC
		if is_sof && !ok || marker == 0xE1 && !exif {
			// The orientation sits near the start of the Exif block, so a
			// block larger than buf is read only as far as fits.
			if i + 2 + size > n && i > 0 {
				base += i64(i)
				i = 0
				n = fill(f, buf, base, &io_error)
				if io_error || n < 4 do return
			}
			seg := buf[i + 4:min(i + 2 + size, n)]
			if is_sof {
				// precision, height, width
				if len(seg) < 5 do return
				sof = marker
				hdr.h = int(seg[1]) << 8 | int(seg[2])
				hdr.w = int(seg[3]) << 8 | int(seg[4])
				ok = hdr.w > 0 && hdr.h > 0
				if !ok || exif do return
			} else if len(seg) >= 6 && string(seg[:6]) == "Exif\x00\x00" {
				hdr.orientation = tiff_orientation(seg[6:])
				// The part of the block that didn't fit is read from the file.
				src := Tiff_Source{data = seg[6:], f = f, base = base + i64(i) + 10}
				e, _ := exif_parse(&src)
				hdr.taken = exif_seconds(&e)
				io_error = src.failed
				exif = true
				if ok || io_error do return
			}
		}
		i += 2 + size
	}
}

// Reads from `offset` into buf; sets io_error if the read failed before the
// end of the file. Not for or_return, which would overwrite the caller's
// io_error when that is its last result.
@(private = "file")
fill :: proc(f: ^os.File, buf: []u8, offset: i64, io_error: ^bool) -> int {
	n, err := os.read_at(f, buf, offset)
	if err != nil && err != .EOF && n <= 0 {
		io_error^ = true
		return 0
	}
	return max(n, 0)
}
