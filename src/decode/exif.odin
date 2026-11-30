package decode

// EXIF orientation (1-8) of a JPEG, read from the TIFF block in its APP1
// "Exif" segment. Returns 1 when there is no tag or the data is malformed.
//
//   1 as stored          5 transposed (mirrored along the top-left diagonal)
//   2 mirrored left-right  6 rotate 90° clockwise to display
//   3 rotated 180°        7 transversed (mirrored along the top-right diagonal)
//   4 mirrored top-bottom 8 rotate 90° counter-clockwise to display
jpeg_orientation :: proc(data: []u8) -> int {
	if len(data) < 4 || data[0] != 0xFF || data[1] != 0xD8 do return 1
	i := 2
	for i + 4 <= len(data) {
		if data[i] != 0xFF do return 1
		marker := data[i + 1]
		switch marker {
		case 0xFF: // fill byte
			i += 1
			continue
		case 0x01, 0xD0 ..= 0xD7: // no length field
			i += 2
			continue
		case 0xD9, 0xDA: // end of image, start of scan: no more metadata
			return 1
		}
		n := int(data[i + 2]) << 8 | int(data[i + 3])
		if n < 2 || i + 2 + n > len(data) do return 1
		seg := data[i + 4:i + 2 + n]
		if marker == 0xE1 && len(seg) >= 6 && string(seg[:6]) == "Exif\x00\x00" {
			return tiff_orientation(seg[6:])
		}
		i += 2 + n
	}
	return 1
}

@(private = "file")
tiff_orientation :: proc(t: []u8) -> int {
	if len(t) < 8 do return 1
	le: bool
	switch string(t[:2]) {
	case "II":
		le = true
	case "MM":
		le = false
	case:
		return 1
	}
	u16_at :: proc(t: []u8, at: int, le: bool) -> int {
		return int(t[at]) | int(t[at + 1]) << 8 if le else int(t[at]) << 8 | int(t[at + 1])
	}
	u32_at :: proc(t: []u8, at: int, le: bool) -> int {
		lo, hi := u16_at(t, at, le), u16_at(t, at + 2, le)
		return lo | hi << 16 if le else lo << 16 | hi
	}
	if u16_at(t, 2, le) != 42 do return 1
	ifd := u32_at(t, 4, le)
	if ifd < 8 || ifd + 2 > len(t) do return 1
	count := u16_at(t, ifd, le)
	for k in 0 ..< count {
		e := ifd + 2 + 12 * k
		if e + 12 > len(t) do return 1
		if u16_at(t, e, le) != 0x0112 do continue
		// Type SHORT, one value, stored in the first two bytes of the value field.
		if u16_at(t, e + 2, le) != 3 do return 1
		o := u16_at(t, e + 8, le)
		return o if o >= 1 && o <= 8 else 1
	}
	return 1
}
