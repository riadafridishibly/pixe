package decode

import "core:os"

// Camera details of a HEIF file. ImageIO only gives them as dictionaries,
// and other platforms don't have it, so this walks the file's boxes: `meta`
// holds `iinf`, which lists the items by type, and `iloc`, which has their
// places in the file. The item of type "Exif" is a 4-byte offset, then a
// TIFF stream that many bytes further on.

// Reads the camera details of the HEIF in `s`, whole in memory or read from
// its file. Returns false when it has none, or with s.failed set when a read
// failed.
heif_exif :: proc(s: ^Tiff_Source) -> (e: Exif, ok: bool) {
	at, size := exif_item(s) or_return
	skip := be(s, at, 4) or_return
	start, end := at + 4 + skip, at + size
	if start >= end do return
	tiff := Tiff_Source{f = s.f, base = s.base + i64(start)}
	if start < len(s.data) do tiff.data = s.data[start:min(end, len(s.data))]
	e, ok = exif_parse(&tiff)
	s.failed |= tiff.failed
	return
}

// Where the Exif item's bytes are. Only an item stored in one piece at a
// file offset is found, which is how cameras and phones write it.
@(private = "file")
exif_item :: proc(s: ^Tiff_Source) -> (at, size: int, ok: bool) {
	file_len := len(s.data)
	if s.f != nil {
		n, err := os.file_size(s.f)
		if err != nil {
			s.failed = true
			return
		}
		file_len = int(n - s.base)
	}
	meta, meta_end := find_box(s, 0, file_len, "meta") or_return
	meta += 4 // version and flags
	id := exif_item_id(s, meta, meta_end) or_return

	p, end := find_box(s, meta, meta_end, "iloc") or_return
	version := be(s, p, 1) or_return
	if version > 2 do return
	sizes := be(s, p + 4, 2) or_return // bytes per field, 4 bits each
	offset_size, length_size, base_size := sizes >> 12, sizes >> 8 & 15, sizes >> 4 & 15
	index_size := sizes & 15 if version > 0 else 0
	id_size := 4 if version == 2 else 2 // of the count too
	count := be(s, p + 6, id_size) or_return
	p += 6 + id_size
	for _ in 0 ..< count {
		if p >= end do return
		item := be(s, p, id_size) or_return
		p += id_size
		method := 0 // 0: a file offset
		if version > 0 {
			method = be(s, p, 2) or_return
			method &= 15
			p += 2
		}
		p += 2 // data reference
		base := be(s, p, base_size) or_return
		p += base_size
		extents := be(s, p, 2) or_return
		p += 2
		if item != id {
			p += extents * (index_size + offset_size + length_size)
			continue
		}
		if method != 0 || extents != 1 do return
		p += index_size
		offset := be(s, p, offset_size) or_return
		size = be(s, p + offset_size, length_size) or_return
		// Checked one at a time, as the sum of 64-bit fields can overflow.
		if base < 0 || base > file_len do return
		if offset < 0 || offset > file_len - base do return
		at = base + offset
		return at, size, size >= 4 && size <= file_len - at
	}
	return
}

@(private = "file")
exif_item_id :: proc(s: ^Tiff_Source, meta, meta_end: int) -> (id: int, ok: bool) {
	p, end := find_box(s, meta, meta_end, "iinf") or_return
	version := be(s, p, 1) or_return
	p += 6 if version == 0 else 8 // version and flags, count
	for {
		infe, infe_end := find_box(s, p, end, "infe") or_return
		p = infe_end
		v := be(s, infe, 1) or_return
		if v != 2 && v != 3 do continue // older ones have no item type
		id_size := 2 if v == 2 else 4
		type: [4]u8
		src_read(s, infe + 4 + id_size + 2, type[:]) or_return
		if string(type[:]) == "Exif" do return be(s, infe + 4, id_size)
	}
}

// The contents of the first box of `type` among those from `at` to `end`.
@(private = "file")
find_box :: proc(s: ^Tiff_Source, at, end: int, type: string) -> (body, body_end: int, ok: bool) {
	at := at
	for end - at >= 8 {
		size := be(s, at, 4) or_return
		name: [4]u8
		src_read(s, at + 4, name[:]) or_return
		head := 8
		switch size {
		case 0: // to the end
			size = end - at
		case 1: // a 64-bit size follows
			size = be(s, at + 8, 8) or_return
			head = 16
		}
		if size < head || size > end - at do return
		if string(name[:]) == type do return at + head, at + size, true
		at += size
	}
	return
}

// A big-endian number of `n` bytes, 0 to 8. A 64-bit one can come out negative.
@(private = "file")
be :: proc(s: ^Tiff_Source, at, n: int) -> (v: int, ok: bool) {
	b: [8]u8
	if n > len(b) do return
	src_read(s, at, b[:n]) or_return
	for x in b[:n] do v = v << 8 | int(x)
	return v, true
}
