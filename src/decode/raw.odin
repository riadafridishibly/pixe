package decode

import "core:os"

// Embedded JPEG previews of TIFF-based RAW files (DNG, ARW, CR2, NEF, NRW).
// These keep the sensor data in one IFD and JPEG renderings of the photo in
// others: IFD0, its SubIFDs and the IFDs chained after it. A preview is a
// JPEGInterchangeFormat block, or an IFD whose single strip is a JPEG and
// whose pixels aren't sensor data (CFA or Linear Raw). The largest baseline
// or progressive one that ends where its length says wins. Lossless JPEG is
// skipped: that is how DNG and CR2 store sensor data.
//
// Pentax (PEF) and Samsung (SRW) keep their large previews in the MakerNote
// instead, which this doesn't read.

Raw_Preview :: struct {
	offset, size: i64, // of the JPEG in the file
	w, h:         int, // as stored
	orientation:  int, // 1-8: the RAW's, from IFD0, else the preview's own
}

@(private = "file") MAX_IFDS :: 32 // a loop in the IFD links ends here
@(private = "file") MAX_CANDIDATES :: 16
@(private = "file") EOI_TAIL :: 1024 // bytes at the end of a preview searched for its end marker

@(private = "file") TAG_COMPRESSION :: 0x0103
@(private = "file") TAG_PHOTOMETRIC :: 0x0106
@(private = "file") TAG_STRIP_OFFSETS :: 0x0111
@(private = "file") TAG_ORIENTATION :: 0x0112
@(private = "file") TAG_STRIP_BYTE_COUNTS :: 0x0117
@(private = "file") TAG_SUB_IFDS :: 0x014A
@(private = "file") TAG_JPEG_OFFSET :: 0x0201 // JPEGInterchangeFormat
@(private = "file") TAG_JPEG_LENGTH :: 0x0202

@(private = "file") COMPRESSION_OLD_JPEG :: 6
@(private = "file") COMPRESSION_JPEG :: 7
@(private = "file") PHOTOMETRIC_CFA :: 32803
@(private = "file") PHOTOMETRIC_LINEAR_RAW :: 34892

@(private = "file") TYPE_SHORT :: 3
@(private = "file") TYPE_LONG :: 4
@(private = "file") TYPE_IFD :: 13

// Whether `head` starts like a TIFF file: "II*\0" or "MM\0*".
is_tiff :: proc(head: []u8) -> bool {
	return len(head) >= 4 && (string(head[:4]) == "II*\x00" || string(head[:4]) == "MM\x00*")
}

// Finds the largest embedded preview, using `buf` as scratch space (16 KB
// is plenty). Returns false if the file isn't a TIFF or has no usable
// preview; `io_error` is set if it couldn't be read.
raw_preview :: proc(f: ^os.File, buf: []u8) -> (p: Raw_Preview, ok: bool, io_error: bool) {
	file_size, serr := os.file_size(f)
	if serr != nil do return {}, false, true
	head: [8]u8
	if !read_exact(f, head[:], 0, &io_error) || !is_tiff(head[:]) do return
	le := head[0] == 'I'

	Span :: struct {
		offset, size: i64,
	}
	candidates: [MAX_CANDIDATES]Span
	ncand := 0
	add :: proc(c: ^[MAX_CANDIDATES]Span, n: ^int, offset, size, file_size: i64) {
		if n^ < MAX_CANDIDATES && offset > 0 && size > 0 && offset + size <= file_size {
			c[n^] = {offset, size}
			n^ += 1
		}
	}

	queue: [MAX_IFDS]i64
	queue[0] = i64(u32_at(head[:], 4, le))
	nq := 1
	orientation := 0 // none in IFD0
	for qi := 0; qi < nq; qi += 1 {
		at := queue[qi]
		count_buf: [2]u8
		if at < 8 || !read_exact(f, count_buf[:], at, &io_error) {
			if io_error do return
			continue
		}
		count := u16_at(count_buf[:], 0, le)
		// The entries, then the offset of the next IFD.
		size := count * 12 + 4
		if count == 0 || size > len(buf) do continue
		entries := buf[:size]
		if !read_exact(f, entries, at + 2, &io_error) {
			if io_error do return
			continue
		}

		compression, photometric := 0, 0
		strip_offset, strip_size: i64 = -1, -1
		jpeg_offset, jpeg_size: i64 = -1, -1
		sub_at, sub_count: i64 = 0, 0
		for k in 0 ..< count {
			e := entries[k * 12:][:12]
			tag, type, n := u16_at(e, 0, le), u16_at(e, 2, le), u32_at(e, 4, le)
			v, scalar := value(e, type, n, le)
			switch tag {
			case TAG_COMPRESSION:
				if scalar do compression = int(v)
			case TAG_PHOTOMETRIC:
				if scalar do photometric = int(v)
			case TAG_STRIP_OFFSETS:
				if scalar do strip_offset = v
			case TAG_STRIP_BYTE_COUNTS:
				if scalar do strip_size = v
			case TAG_JPEG_OFFSET:
				if scalar do jpeg_offset = v
			case TAG_JPEG_LENGTH:
				if scalar do jpeg_size = v
			case TAG_ORIENTATION:
				if qi == 0 && scalar && v >= 1 && v <= 8 do orientation = int(v)
			case TAG_SUB_IFDS:
				if (type == TYPE_LONG || type == TYPE_IFD) && n > 0 {
					// One offset sits in the entry; more are an array elsewhere.
					sub_at, sub_count = (-1 if n == 1 else i64(u32_at(e, 8, le))), i64(n)
					if n == 1 && nq < MAX_IFDS && !seen(queue[:nq], i64(u32_at(e, 8, le))) {
						queue[nq] = i64(u32_at(e, 8, le))
						nq += 1
					}
				}
			}
		}
		if jpeg_offset >= 0 do add(&candidates, &ncand, jpeg_offset, jpeg_size, file_size)
		if (compression == COMPRESSION_JPEG || compression == COMPRESSION_OLD_JPEG) &&
		   photometric != PHOTOMETRIC_CFA && photometric != PHOTOMETRIC_LINEAR_RAW {
			add(&candidates, &ncand, strip_offset, strip_size, file_size)
		}
		// SubIFDs stored as an array elsewhere in the file.
		if sub_at > 0 {
			n := min(int(sub_count), MAX_IFDS - nq)
			offsets: [MAX_IFDS * 4]u8
			if n > 0 && read_exact(f, offsets[:n * 4], sub_at, &io_error) {
				for k in 0 ..< n {
					if sub := i64(u32_at(offsets[:], k * 4, le)); !seen(queue[:nq], sub) {
						queue[nq] = sub
						nq += 1
					}
				}
			} else if io_error {
				return
			}
		}
		if next := i64(u32_at(entries, count * 12, le)); next != 0 && nq < MAX_IFDS && !seen(queue[:nq], next) {
			queue[nq] = next
			nq += 1
		}
	}

	best_area := 0
	for c in candidates[:ncand] {
		hdr, sof, hok, herr := jpeg_header_at(f, c.offset, buf)
		// With a size found, only the preview's Exif couldn't be read.
		if herr && !hok {
			io_error = true
			return
		}
		if !hok || sof > 0xC2 do continue // lossless, hierarchical or arithmetic-coded
		area := hdr.w * hdr.h
		if area <= best_area do continue
		// A length that's too short would cut the image data off.
		ends, eerr := has_end_marker(f, c.offset, c.size, buf)
		if eerr {
			io_error = true
			return
		}
		if !ends do continue
		best_area = area
		p = {c.offset, c.size, hdr.w, hdr.h, orientation if orientation != 0 else hdr.orientation}
	}
	return p, best_area > 0, false
}

// Whether the JPEG at offset ..< offset + size ends there: its EOI marker
// (FF D9) is in the last EOI_TAIL bytes. Image data can't contain FF D9, so
// a JPEG cut short doesn't have one; some files pad past it.
@(private = "file")
has_end_marker :: proc(f: ^os.File, offset, size: i64, buf: []u8) -> (ends: bool, io_error: bool) {
	n := min(size, EOI_TAIL, i64(len(buf)))
	tail := buf[:n]
	if !read_exact(f, tail, offset + size - n, &io_error) do return
	for i in 0 ..< len(tail) - 1 {
		if tail[i] == 0xFF && tail[i + 1] == 0xD9 do return true, false
	}
	return
}

// A single SHORT, LONG or IFD value, which sits in the entry itself.
@(private = "file")
value :: proc(e: []u8, type, count: int, le: bool) -> (v: i64, ok: bool) {
	if count != 1 do return
	switch type {
	case TYPE_SHORT:
		return i64(u16_at(e, 8, le)), true
	case TYPE_LONG, TYPE_IFD:
		return i64(u32_at(e, 8, le)), true
	}
	return
}

@(private = "file")
seen :: proc(queue: []i64, at: i64) -> bool {
	for q in queue do if q == at do return true
	return false
}

@(private = "file")
read_exact :: proc(f: ^os.File, dst: []u8, offset: i64, io_error: ^bool) -> bool {
	n, err := os.read_at(f, dst, offset)
	if n == len(dst) do return true
	if err != nil && err != .EOF do io_error^ = true
	return false
}

@(private = "file")
u16_at :: proc(b: []u8, at: int, le: bool) -> int {
	return int(b[at]) | int(b[at + 1]) << 8 if le else int(b[at]) << 8 | int(b[at + 1])
}

@(private = "file")
u32_at :: proc(b: []u8, at: int, le: bool) -> int {
	lo, hi := u16_at(b, at, le), u16_at(b, at + 2, le)
	return lo | hi << 16 if le else lo << 16 | hi
}
