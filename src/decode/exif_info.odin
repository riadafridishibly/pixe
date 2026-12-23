package decode

import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// Camera details for the info drawer, from the EXIF of a JPEG (its APP1
// "Exif" TIFF block), a PNG, a WebP, a HEIC (heif.odin) or a TIFF-based RAW
// file: IFD0, the Exif IFD and the GPS IFD. Maker notes aren't read. Sony ARW
// keeps IFD0 at the end of the file, so RAW files are read at offsets rather
// than from a prefix.

Exif :: struct {
	make, model, lens, software: Exif_Text,
	taken:                       Exif_Text, // "YYYY:MM:DD HH:MM:SS", the camera's local time
	offset:                      Exif_Text, // of `taken` from UTC, "+06:00"; empty when not recorded
	f_number:                    f32, // 0 when not recorded, like the other numbers
	exposure:                    f32, // seconds
	focal:                       f32, // mm
	focal_35:                    int, // mm, 35 mm equivalent
	iso:                         int,
	bias:                        f32, // exposure compensation, EV
	has_bias:                    bool,
	program:                     int, // ExposureProgram code
	metering:                    int, // MeteringMode code
	flash:                       int, // Flash bits; -1 when not recorded
	has_gps:                     bool,
	lat, lon:                    f64, // degrees, north and east positive
}

// Fixed-size text, so an Exif needs no allocation.
Exif_Text :: struct {
	buf: [64]u8,
	len: u8,
}

exif_text :: proc(t: ^Exif_Text) -> string {
	return string(t.buf[:t.len])
}

// The camera details of a whole JPEG file in memory. Returns false when it
// has none. image_open reads them this way, and from a RAW file's IFDs.
jpeg_exif :: proc(data: []u8) -> (e: Exif, ok: bool) {
	tiff := jpeg_exif_block(data)
	if tiff == nil do return
	return exif_parse(&Tiff_Source{data = tiff})
}

// The TIFF block of a JPEG's APP1 "Exif" segment, or nil.
jpeg_exif_block :: proc(data: []u8) -> []u8 {
	if len(data) < 4 || data[0] != 0xFF || data[1] != 0xD8 do return nil
	i := 2
	for i + 4 <= len(data) {
		if data[i] != 0xFF do return nil
		marker := data[i + 1]
		switch marker {
		case 0xFF:
			i += 1
			continue
		case 0x01, 0xD0 ..= 0xD7:
			i += 2
			continue
		case 0xD9, 0xDA:
			return nil
		}
		n := int(data[i + 2]) << 8 | int(data[i + 3])
		if n < 2 do return nil
		end := min(i + 2 + n, len(data))
		seg := data[i + 4:end]
		if marker == 0xE1 && len(seg) >= 6 && string(seg[:6]) == "Exif\x00\x00" do return seg[6:]
		i += 2 + n
	}
	return nil
}

// A TIFF stream in memory, or a file read at offsets, or both: the first
// bytes in memory and the rest read from the file, the stream starting
// `base` bytes into it.
Tiff_Source :: struct {
	data: []u8,
	f:    ^os.File,
	base: i64,
	le:   bool,

	failed: bool, // a read failed, other than by reaching the end of the file
}

@(private)
src_read :: proc(s: ^Tiff_Source, at: int, dst: []u8) -> bool {
	if at < 0 do return false
	if at + len(dst) <= len(s.data) {
		copy(dst, s.data[at:])
		return true
	}
	if s.f == nil do return false
	n, err := os.read_at(s.f, dst, s.base + i64(at))
	if err != nil && err != .EOF do s.failed = true
	return n == len(dst)
}

// The date taken in seconds since 1970: in UTC when the offset was recorded,
// else the camera's local time read as UTC. 0 when there is none.
exif_seconds :: proc(e: ^Exif) -> i64 {
	s := exif_text(&e.taken) // "YYYY:MM:DD HH:MM:SS"
	if len(s) < 19 do return 0
	num :: proc(s: string) -> int {
		n, ok := strconv.parse_int(s, 10)
		return n if ok else -1
	}
	t, ok := time.components_to_time(num(s[0:4]), num(s[5:7]), num(s[8:10]), num(s[11:13]), num(s[14:16]), num(s[17:19]))
	if !ok do return 0
	secs := time.to_unix_seconds(t)
	o := exif_text(&e.offset) // "+06:00"
	if len(o) == 6 && (o[0] == '+' || o[0] == '-') {
		h, m := num(o[1:3]), num(o[4:6])
		if h >= 0 && m >= 0 do secs -= (1 if o[0] == '+' else -1) * i64(h * 3600 + m * 60)
	}
	return secs
}

@(private = "file")
rd16 :: proc(s: ^Tiff_Source, b: []u8) -> int {
	return int(b[0]) | int(b[1]) << 8 if s.le else int(b[0]) << 8 | int(b[1])
}

@(private = "file")
rd32 :: proc(s: ^Tiff_Source, b: []u8) -> int {
	lo, hi := rd16(s, b), rd16(s, b[2:])
	return lo | hi << 16 if s.le else lo << 16 | hi
}

@(private = "file") MAX_ENTRIES :: 512

@(private = "file")
TYPE_SIZES := [14]int{0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4}

@(private = "file")
Ifd :: enum {
	Zero,
	Next, // the IFD after IFD0: only for a make and model IFD0 lacks
	Exif,
	Gps,
}

exif_parse :: proc(s: ^Tiff_Source) -> (e: Exif, ok: bool) {
	head: [8]u8
	src_read(s, 0, head[:]) or_return
	switch string(head[:2]) {
	case "II":
		s.le = true
	case "MM":
		s.le = false
	case:
		return
	}
	if rd16(s, head[2:]) != 42 do return
	e.flash = -1
	gps: Gps
	next := walk_ifd(s, rd32(s, head[4:]), .Zero, &e, &gps)
	if e.make.len == 0 || e.model.len == 0 do walk_ifd(s, next, .Next, &e, &gps)
	if gps.lat_ok && gps.lon_ok && (gps.lat != 0 || gps.lon != 0) {
		e.has_gps = true
		e.lat = -gps.lat if gps.lat_ref == 'S' else gps.lat
		e.lon = -gps.lon if gps.lon_ref == 'W' else gps.lon
	}
	ok = e.make.len > 0 || e.model.len > 0 || e.exposure > 0 || e.f_number > 0 || e.taken.len > 0 || e.has_gps
	return
}

@(private = "file")
Gps :: struct {
	lat, lon:         f64,
	lat_ok, lon_ok:   bool,
	lat_ref, lon_ref: u8,
}

// Reads the entries of one IFD into `e`. Returns the offset of the next IFD.
@(private = "file")
walk_ifd :: proc(s: ^Tiff_Source, at: int, which: Ifd, e: ^Exif, gps: ^Gps) -> (next: int) {
	if at < 8 do return
	cb: [2]u8
	if !src_read(s, at, cb[:]) do return
	count := min(rd16(s, cb[:]), MAX_ENTRIES)
	entries: [MAX_ENTRIES * 12 + 4]u8
	block := entries[:count * 12 + 4]
	if !src_read(s, at + 2, block) {
		block = block[:count * 12] // a last IFD may end the file without its link
		if !src_read(s, at + 2, block) do return
	} else {
		next = rd32(s, block[count * 12:])
	}
	for k in 0 ..< count {
		en := block[k * 12:][:12]
		tag, type, n := rd16(s, en), rd16(s, en[2:]), rd32(s, en[4:])
		if type <= 0 || type >= len(TYPE_SIZES) || n <= 0 do continue
		size := TYPE_SIZES[type] * n
		// The value, or its first 64 bytes; values of 4 bytes or less sit in the entry.
		vbuf: [64]u8
		val := vbuf[:min(size, len(vbuf))]
		if size <= 4 do copy(val, en[8:12])
		else if !src_read(s, rd32(s, en[8:]), val) do continue

		text :: proc(t: ^Exif_Text, v: []u8) {
			str := strings.trim_right(string(v), "\x00 ")
			t.len = u8(copy(t.buf[:], str))
		}
		uint_ :: proc(s: ^Tiff_Source, type: int, v: []u8) -> int {
			switch type {
			case 1, 7: return int(v[0])
			case 3: return rd16(s, v)
			case 4, 13: return rd32(s, v) // 13: IFD, which Exif and GPS pointers may use
			}
			return 0
		}
		rational :: proc(s: ^Tiff_Source, type: int, v: []u8) -> (f64, bool) {
			if len(v) < 8 || (type != 5 && type != 10) do return 0, false
			num, den := rd32(s, v), rd32(s, v[4:])
			if type == 10 do num, den = int(i32(u32(num))), int(i32(u32(den)))
			if den == 0 do return 0, false
			return f64(num) / f64(den), true
		}
		degrees :: proc(s: ^Tiff_Source, type: int, v: []u8) -> (deg: f64, ok: bool) {
			if len(v) < 24 do return 0, false
			d := rational(s, type, v) or_return
			m := rational(s, type, v[8:]) or_return
			sec := rational(s, type, v[16:]) or_return
			return d + m / 60 + sec / 3600, true
		}

		switch which {
		case .Zero, .Next:
			switch tag {
			case 0x010F: if e.make.len == 0 && type == 2 do text(&e.make, val)
			case 0x0110: if e.model.len == 0 && type == 2 do text(&e.model, val)
			case 0x0131: if which == .Zero && type == 2 do text(&e.software, val)
			case 0x8769: if which == .Zero do walk_ifd(s, uint_(s, type, val), .Exif, e, gps)
			case 0x8825: if which == .Zero do walk_ifd(s, uint_(s, type, val), .Gps, e, gps)
			}
		case .Exif:
			switch tag {
			case 0x829A: if r, ok := rational(s, type, val); ok do e.exposure = f32(r)
			case 0x829D: if r, ok := rational(s, type, val); ok do e.f_number = f32(r)
			case 0x8822: e.program = uint_(s, type, val)
			case 0x8827: e.iso = uint_(s, type, val)
			case 0x9003: if type == 2 do text(&e.taken, val)
			case 0x9011: if type == 2 do text(&e.offset, val)
			case 0x9204: if r, ok := rational(s, type, val); ok do e.bias, e.has_bias = f32(r), true
			case 0x9207: e.metering = uint_(s, type, val)
			case 0x9209: e.flash = uint_(s, type, val)
			case 0x920A: if r, ok := rational(s, type, val); ok do e.focal = f32(r)
			case 0xA405: e.focal_35 = uint_(s, type, val)
			case 0xA434: if type == 2 do text(&e.lens, val)
			}
		case .Gps:
			switch tag {
			case 1: if type == 2 do gps.lat_ref = val[0]
			case 2: gps.lat, gps.lat_ok = degrees(s, type, val)
			case 3: if type == 2 do gps.lon_ref = val[0]
			case 4: gps.lon, gps.lon_ok = degrees(s, type, val)
			}
		}
	}
	return
}
