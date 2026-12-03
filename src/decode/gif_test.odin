package decode

import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// GIFs built by hand, with a plain LZW encoder.

@(private = "file")
put_le16 :: proc(out: ^[dynamic]u8, v: int) {
	append(out, u8(v), u8(v >> 8))
}

// LZW codes for `indices`, packed LSB first into sub-blocks. When the table
// fills it sends a clear code rather than going on without new entries.
@(private = "file")
lzw_encode :: proc(out: ^[dynamic]u8, indices: []u8, min_size: int) {
	packed := make([dynamic]u8, context.temp_allocator)
	clear := 1 << uint(min_size)
	width, next := min_size + 1, clear + 2
	dict := make(map[int]int, allocator = context.temp_allocator)
	acc: u32
	n := 0
	emit := proc(packed: ^[dynamic]u8, acc: ^u32, n: ^int, code, width: int) {
		acc^ |= u32(code) << uint(n^)
		n^ += width
		for n^ >= 8 {
			append(packed, u8(acc^))
			acc^ >>= 8
			n^ -= 8
		}
	}
	emit(&packed, &acc, &n, clear, width)
	prefix := int(indices[0])
	for b in indices[1:] {
		key := prefix << 8 | int(b)
		if c, ok := dict[key]; ok {
			prefix = c
			continue
		}
		emit(&packed, &acc, &n, prefix, width)
		if next == GIF_MAX_CODES {
			emit(&packed, &acc, &n, clear, width)
			clear_map(&dict)
			width, next = min_size + 1, clear + 2
		} else {
			dict[key] = next
			next += 1
			// The decoder adds this entry one code later.
			if next > 1 << uint(width) && width < 12 do width += 1
		}
		prefix = int(b)
	}
	emit(&packed, &acc, &n, prefix, width)
	if next == 1 << uint(width) && width < 12 do width += 1
	emit(&packed, &acc, &n, clear + 1, width)
	if n > 0 do append(&packed, u8(acc))

	append(out, u8(min_size))
	for i := 0; i < len(packed); i += 255 {
		chunk := packed[i:min(i + 255, len(packed))]
		append(out, u8(len(chunk)))
		append(out, ..chunk)
	}
	append(out, 0)
}

@(private = "file")
Test_Frame :: struct {
	x, y, w, h:  int,
	indices:     []u8, // in stored order: interlaced passes for an interlaced frame
	palette:     []u8, // local table, RGB triples; nil: the global one
	transparent: int, // -1 for none
	disposal:    int,
	delay:       int,
	interlaced:  bool,
}

// A GIF89a of w x h with a global table `palette` (RGB triples, 2^k entries).
@(private = "file")
make_gif :: proc(w, h: int, palette: []u8, frames: []Test_Frame) -> []u8 {
	table_bits :: proc(p: []u8) -> u8 {
		n := len(p) / 3
		b := u8(0)
		for 2 << b < n do b += 1
		return b
	}
	out := make([dynamic]u8, context.temp_allocator)
	append(&out, "GIF89a")
	put_le16(&out, w)
	put_le16(&out, h)
	append(&out, 0x80 | 0x70 | table_bits(palette), 0, 0)
	append(&out, ..palette)
	for f in frames {
		packed := u8(f.disposal << 2)
		if f.transparent >= 0 do packed |= 1
		append(&out, 0x21, 0xF9, 4, packed)
		put_le16(&out, f.delay)
		append(&out, u8(max(f.transparent, 0)), 0)
		append(&out, 0x2C)
		put_le16(&out, f.x)
		put_le16(&out, f.y)
		put_le16(&out, f.w)
		put_le16(&out, f.h)
		desc := u8(0x40) if f.interlaced else 0
		if f.palette != nil do desc |= 0x80 | table_bits(f.palette)
		append(&out, desc)
		if f.palette != nil do append(&out, ..f.palette)
		lzw_encode(&out, f.indices, 8 if len(palette) > 48 else 2)
	}
	append(&out, 0x3B)
	return out[:]
}

// Black, red, green, blue.
@(private = "file")
PALETTE := []u8{0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255}

@(private = "file")
px :: proc(canvas: []u8, w, x, y: int) -> [4]u8 {
	o := (y * w + x) * 4
	return {canvas[o], canvas[o + 1], canvas[o + 2], canvas[o + 3]}
}

@(private = "file")
RED :: [4]u8{255, 0, 0, 255}
@(private = "file")
GREEN :: [4]u8{0, 255, 0, 255}
@(private = "file")
BLUE :: [4]u8{0, 0, 255, 255}
@(private = "file")
CLEAR :: [4]u8{}

@(test)
gif_first_frame_through_image_open :: proc(t: ^testing.T) {
	data := make_gif(2, 2, PALETTE, {{w = 2, h = 2, indices = {1, 2, 3, 0}, transparent = -1}})

	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-gif-test.gif", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)

	buf := make([]u8, 16 << 10)
	defer delete(buf)
	hdr, ok, io_error := image_header(path, buf)
	testing.expect(t, ok && !io_error)
	testing.expect_value(t, hdr, Header{2, 2, 1, 0})

	img, err, detail := image_open(path, 0)
	defer image_close(&img)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, img.format, Format.Gif)
	if err != .None do return
	pixels := make([]u8, 16, context.temp_allocator)
	derr, ddetail := image_decode(&img, pixels)
	defer delete(ddetail)
	testing.expect_value(t, derr, Error.None)
	testing.expect(t, !img.alpha)
	want := []u8{255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 255}
	testing.expect(t, slice.equal(pixels, want))
}

@(test)
gif_shrinks_to_max_px :: proc(t: ^testing.T) {
	indices := make([]u8, 64 * 32, context.temp_allocator)
	slice.fill(indices, 1)
	img, err, detail := gif_open_data(slice.clone(make_gif(64, 32, PALETTE, {{w = 64, h = 32, indices = indices, transparent = -1}})), 16)
	defer image_close(&img)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, img.w, 16)
	testing.expect_value(t, img.h, 8)
	pixels := make([]u8, 16 * 8 * 4, context.temp_allocator)
	derr, ddetail := image_decode(&img, pixels)
	defer delete(ddetail)
	testing.expect_value(t, derr, Error.None)
	testing.expect_value(t, px(pixels, 16, 7, 4), RED)
}

// Enough pixels and colors that the table fills and is cleared several
// times, with long runs (a code defined by its own use) and noise.
@(test)
gif_long_lzw_stream :: proc(t: ^testing.T) {
	palette := make([]u8, 256 * 3, context.temp_allocator)
	for i in 0 ..< 256 do palette[3 * i] = u8(i)
	w, h := 200, 150
	indices := make([]u8, w * h, context.temp_allocator)
	seed := u32(1)
	for &v, i in indices {
		seed = seed * 1103515245 + 12345
		v = u8(seed >> 16) if (i / 1000) % 2 == 0 else u8(i / 1000)
	}
	g, ok := gif_open(make_gif(w, h, palette, {{w = w, h = h, indices = indices, transparent = -1}}))
	defer gif_destroy(g)
	testing.expect(t, ok)
	canvas := make([]u8, w * h * 4, context.temp_allocator)
	_, fok := gif_next(g, canvas)
	testing.expect(t, fok)
	for v, i in indices {
		if canvas[4 * i] != v {
			testing.expectf(t, false, "pixel %d: got %d, want %d", i, canvas[4 * i], v)
			break
		}
	}
	_, more := gif_next(g, canvas)
	testing.expect(t, !more)
}

@(test)
gif_interlaced_rows :: proc(t: ^testing.T) {
	// One column of 10 rows. Stored order: 0 8 | 4 | 2 6 | 1 3 5 7 9.
	color := [10]u8{1, 2, 3, 1, 2, 3, 1, 2, 3, 1}
	order := [10]int{0, 8, 4, 2, 6, 1, 3, 5, 7, 9}
	stored: [10]u8
	for r, i in order do stored[i] = color[r]
	g, _ := gif_open(make_gif(1, 10, PALETTE, {{w = 1, h = 10, indices = stored[:], transparent = -1, interlaced = true}}))
	defer gif_destroy(g)
	canvas := make([]u8, 40, context.temp_allocator)
	_, ok := gif_next(g, canvas)
	testing.expect(t, ok)
	for c, y in color do testing.expectf(t, canvas[4 * y:][:3][int(c) - 1] == 255, "row %d", y)
}

@(test)
gif_transparency_and_local_palette :: proc(t: ^testing.T) {
	local := []u8{0, 0, 0, 0, 0, 255, 0, 0, 0, 0, 0, 0} // index 1 is blue
	data := make_gif(2, 1, PALETTE, {
		{w = 2, h = 1, indices = {1, 0}, transparent = 0}, // red, nothing
		{w = 2, h = 1, indices = {0, 1}, transparent = 0, palette = local}, // nothing, blue
	})
	g, _ := gif_open(data)
	defer gif_destroy(g)
	canvas := make([]u8, 8, context.temp_allocator)
	_, ok := gif_next(g, canvas)
	testing.expect(t, ok)
	testing.expect_value(t, px(canvas, 2, 0, 0), RED)
	testing.expect_value(t, px(canvas, 2, 1, 0), CLEAR)
	_, ok = gif_next(g, canvas)
	testing.expect(t, ok)
	testing.expect_value(t, px(canvas, 2, 0, 0), RED)
	testing.expect_value(t, px(canvas, 2, 1, 0), BLUE)

	img, err, detail := gif_open_data(slice.clone(data))
	defer image_close(&img)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	pixels := make([]u8, 8, context.temp_allocator)
	derr, ddetail := image_decode(&img, pixels)
	defer delete(ddetail)
	testing.expect_value(t, derr, Error.None)
	testing.expect(t, img.alpha)
}

// 4x1: frame 1 fills it red; frame 2 draws green at x=1 and asks for its
// area back (background or previous); frame 3 draws blue at x=3.
@(private = "file")
disposal_gif :: proc(disposal: int) -> []u8 {
	return make_gif(4, 1, PALETTE, {
		{w = 4, h = 1, indices = {1, 1, 1, 1}, transparent = -1},
		{x = 1, w = 1, h = 1, indices = {2}, transparent = -1, disposal = disposal, delay = 7},
		{x = 3, w = 1, h = 1, indices = {3}, transparent = -1},
	})
}

@(test)
gif_dispose_to_background :: proc(t: ^testing.T) {
	g, _ := gif_open(disposal_gif(2))
	defer gif_destroy(g)
	canvas := make([]u8, 16, context.temp_allocator)
	f, _ := gif_next(g, canvas)
	testing.expect_value(t, f.dirty, Gif_Rect{0, 0, 4, 1})
	f, _ = gif_next(g, canvas)
	testing.expect_value(t, f.dirty, Gif_Rect{1, 0, 1, 1})
	testing.expect_value(t, f.delay_cs, 7)
	testing.expect_value(t, px(canvas, 4, 1, 0), GREEN)
	f, _ = gif_next(g, canvas)
	testing.expect_value(t, f.dirty, Gif_Rect{1, 0, 3, 1}) // the cleared pixel and the new one
	testing.expect_value(t, px(canvas, 4, 0, 0), RED)
	testing.expect_value(t, px(canvas, 4, 1, 0), CLEAR)
	testing.expect_value(t, px(canvas, 4, 3, 0), BLUE)

	// Then it loops from a clean canvas.
	_, ok := gif_next(g, canvas)
	testing.expect(t, !ok)
	gif_rewind(g)
	f, ok = gif_next(g, canvas)
	testing.expect(t, ok)
	testing.expect_value(t, f.dirty, Gif_Rect{0, 0, 4, 1})
	testing.expect_value(t, px(canvas, 4, 1, 0), RED)
	testing.expect_value(t, px(canvas, 4, 3, 0), RED)
}

@(test)
gif_dispose_to_previous :: proc(t: ^testing.T) {
	g, _ := gif_open(disposal_gif(3))
	defer gif_destroy(g)
	canvas := make([]u8, 16, context.temp_allocator)
	for _ in 0 ..< 3 do _, _ = gif_next(g, canvas)
	testing.expect_value(t, px(canvas, 4, 1, 0), RED)
	testing.expect_value(t, px(canvas, 4, 3, 0), BLUE)

	// On the first frame it goes back to the empty canvas, as ImageMagick
	// does. (Pillow keeps the frame, which its own encoder doesn't expect.)
	g2, _ := gif_open(make_gif(2, 1, PALETTE, {
		{w = 2, h = 1, indices = {1, 1}, transparent = -1, disposal = 3},
		{w = 1, h = 1, indices = {2}, transparent = -1},
	}))
	defer gif_destroy(g2)
	for _ in 0 ..< 2 do _, _ = gif_next(g2, canvas)
	testing.expect_value(t, px(canvas, 2, 0, 0), GREEN)
	testing.expect_value(t, px(canvas, 2, 1, 0), CLEAR)
}

@(test)
gif_damaged_data :: proc(t: ^testing.T) {
	// A frame past the canvas edge is clipped.
	g, _ := gif_open(make_gif(2, 1, PALETTE, {{x = 1, w = 3, h = 1, indices = {2, 3, 3}, transparent = -1}}))
	canvas := make([]u8, 8, context.temp_allocator)
	_, ok := gif_next(g, canvas)
	testing.expect(t, ok)
	testing.expect_value(t, px(canvas, 2, 0, 0), CLEAR)
	testing.expect_value(t, px(canvas, 2, 1, 0), GREEN)
	gif_destroy(g)

	// Cut off inside the pixel data: what was decoded is drawn, and every
	// shorter cut fails cleanly rather than reading past the end.
	full := make_gif(4, 1, PALETTE, {{w = 4, h = 1, indices = {1, 2, 3, 1}, transparent = -1}})
	for n in 0 ..< len(full) {
		g, ok = gif_open(full[:n])
		if !ok do continue
		_, _ = gif_next(g, make([]u8, g.w * g.h * 4, context.temp_allocator))
		gif_destroy(g)
	}
	_, err, detail := gif_open_data(slice.clone([]u8{'G', 'I', 'F', '8', '9', 'a', 0, 0, 0, 0, 0, 0, 0}))
	delete(detail)
	testing.expect_value(t, err, Error.Header)
}

@(test)
gif_animated_without_decoding :: proc(t: ^testing.T) {
	one := make_gif(2, 1, PALETTE, {{w = 2, h = 1, indices = {1, 2}, transparent = -1}})
	g, _ := gif_open(one)
	testing.expect(t, !gif_animated(g))
	gif_destroy(g)
	g, _ = gif_open(disposal_gif(0))
	testing.expect(t, gif_animated(g))
	testing.expect_value(t, g.frame, 0) // nothing decoded
	gif_destroy(g)
}
