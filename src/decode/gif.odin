package decode

import "core:slice"
import "core:strings"

// GIF, decoded here rather than through giflib: the format is small, and
// playing an animation needs our own compositing anyway. A Gif steps
// through the frames over the file's bytes and draws each onto an RGBA
// canvas of the logical screen's size, applying the previous frame's
// disposal first. As in browsers, "restore to background" clears to
// transparent rather than to the background color, and the canvas starts
// transparent.

Gif_Disposal :: enum u8 {
	None, // unspecified: same as Keep
	Keep,
	Background, // clear the frame's area once it has been shown
	Previous, // put back what was under the frame
}

Gif_Rect :: struct {
	x, y, w, h: int,
}

Gif_Frame :: struct {
	dirty:    Gif_Rect, // the canvas area that changed: this frame's, and the last one's if it was disposed
	delay_cs: int, // centiseconds, as stored; 0 when there is no delay
}

Gif :: struct {
	data:       []u8, // borrowed
	w, h:       int, // logical screen
	global:     [256][4]u8, // RGBA; entries past the table are opaque black
	start:      int, // offset of the first block after the header and global table
	pos:        int, // of the next block
	frame:      int, // frames drawn since the start
	// The last frame drawn: its disposal applies before the next one.
	disposal:   Gif_Disposal,
	rect:       Gif_Rect, // clipped to the canvas
	saved:      [dynamic]u8, // with .Previous, the canvas under `rect` before the frame was drawn
	indices:    [dynamic]u8, // one frame's color indices
	// LZW string table: each code is its prefix code plus one last byte.
	prefix:     [4096]u16,
	suffix:     [4096]u8,
	first:      [4096]u8, // first byte of the string
	length:     [4096]u16,
}

GIF_MAX_CODES :: 4096

// Reads the header and global color table of `data`, which must outlive the
// Gif. Free it with gif_destroy.
gif_open :: proc(data: []u8) -> (g: ^Gif, ok: bool) {
	if len(data) < 13 || string(data[:3]) != "GIF" do return nil, false
	w, h := int(le16(data[6:])), int(le16(data[8:]))
	if w == 0 || h == 0 do return nil, false
	g = new(Gif)
	g.data, g.w, g.h = data, w, h
	for &c in g.global do c = {0, 0, 0, 255}
	pos := 13
	if packed := data[10]; packed & 0x80 != 0 {
		n := 2 << (packed & 7)
		if len(data) < pos + 3 * n {
			free(g)
			return nil, false
		}
		read_palette(&g.global, data[pos:][:3 * n])
		pos += 3 * n
	}
	g.start, g.pos = pos, pos
	return g, true
}

gif_destroy :: proc(g: ^Gif) {
	if g == nil do return
	delete(g.saved)
	delete(g.indices)
	free(g)
}

// Whether a second frame follows the first, found by walking the blocks
// without decoding them.
gif_animated :: proc(g: ^Gif) -> bool {
	d := g.data
	pos, frames := g.start, 0
	for pos < len(d) {
		switch d[pos] {
		case 0x21:
			pos, _ = skip_from(d, pos + 2)
		case 0x2C:
			frames += 1
			if frames == 2 do return true
			if pos + 10 > len(d) do return false
			packed := d[pos + 9]
			pos += 10
			if packed & 0x80 != 0 do pos += 3 * (2 << (packed & 7))
			pos, _ = skip_from(d, pos + 1) // after the LZW code size
		case:
			return false
		}
	}
	return false
}

// Goes back to the first frame, for the next loop.
gif_rewind :: proc(g: ^Gif) {
	g.pos, g.frame, g.disposal = g.start, 0, .None
}

// Draws the next frame onto `canvas` (w*h*4 bytes, RGBA8), which must hold
// what the previous call left there. The first frame clears it. Returns
// false after the last frame, or when the next one is damaged before its
// pixels start. Pixel data that ends early leaves the rest of the frame
// undrawn, as browsers do.
gif_next :: proc(g: ^Gif, canvas: []u8) -> (f: Gif_Frame, ok: bool) {
	assert(len(canvas) >= g.w * g.h * 4)
	d := g.data
	disposal := Gif_Disposal.None
	transparent := -1
	for {
		if g.pos >= len(d) do return
		b := d[g.pos]
		g.pos += 1
		switch b {
		case 0x21: // extension
			if g.pos >= len(d) do return
			label := d[g.pos]
			g.pos += 1
			// Graphic Control: one 4-byte sub-block.
			if label == 0xF9 && g.pos + 5 <= len(d) && d[g.pos] >= 4 {
				packed := d[g.pos + 1]
				v := (packed >> 2) & 7
				disposal = Gif_Disposal(v) if v <= 3 else .None // 4-7 are undefined
				f.delay_cs = int(le16(d[g.pos + 2:]))
				transparent = int(d[g.pos + 4]) if packed & 1 != 0 else -1
			}
			if !skip_blocks(g) do return
		case 0x2C: // image descriptor
			if g.pos + 9 > len(d) do return
			fx, fy := int(le16(d[g.pos:])), int(le16(d[g.pos + 2:]))
			fw, fh := int(le16(d[g.pos + 4:])), int(le16(d[g.pos + 6:]))
			packed := d[g.pos + 8]
			g.pos += 9
			palette := g.global
			if packed & 0x80 != 0 {
				n := 2 << (packed & 7)
				if g.pos + 3 * n > len(d) do return
				for &c in palette do c = {0, 0, 0, 255}
				read_palette(&palette, d[g.pos:][:3 * n])
				g.pos += 3 * n
			}
			if transparent >= 0 do palette[transparent].a = 0
			if g.pos >= len(d) do return
			min_size := int(d[g.pos])
			g.pos += 1

			if fw * fh > MAX_PIXELS || resize(&g.indices, fw * fh) != nil do return
			n := lzw_decode(g, min_size, g.indices[:])
			rect := clip(g, {fx, fy, fw, fh})
			f.dirty = dispose(g, canvas, rect)
			g.disposal, g.rect = disposal, rect
			if disposal == .Previous do save(g, canvas)
			draw(g, canvas, palette, {fx, fy, fw, fh}, packed & 0x40 != 0, n)
			g.frame += 1
			return f, true
		case:
			// 0x3B, the trailer, or bytes that aren't a block.
			return
		}
	}
}

// Undoes the last frame as its disposal asks, or clears the canvas before
// the first one. Returns the area that will change: the new frame's
// `rect`, and what was disposed.
@(private = "file")
dispose :: proc(g: ^Gif, canvas: []u8, rect: Gif_Rect) -> Gif_Rect {
	if g.frame == 0 {
		slice.zero(canvas[:g.w * g.h * 4])
		return {0, 0, g.w, g.h}
	}
	r := g.rect
	switch g.disposal {
	case .None, .Keep:
		return rect
	case .Background:
		for y in r.y ..< r.y + r.h {
			row := canvas[(y * g.w + r.x) * 4:][:r.w * 4]
			slice.zero(row)
		}
	case .Previous:
		for y in r.y ..< r.y + r.h do copy(canvas[(y * g.w + r.x) * 4:][:r.w * 4], g.saved[(y - r.y) * r.w * 4:][:r.w * 4])
	}
	if r.w == 0 || r.h == 0 do return rect
	if rect.w == 0 || rect.h == 0 do return r
	x0, y0 := min(r.x, rect.x), min(r.y, rect.y)
	x1, y1 := max(r.x + r.w, rect.x + rect.w), max(r.y + r.h, rect.y + rect.h)
	return {x0, y0, x1 - x0, y1 - y0}
}

@(private = "file")
save :: proc(g: ^Gif, canvas: []u8) {
	r := g.rect
	resize(&g.saved, r.w * r.h * 4)
	for y in r.y ..< r.y + r.h do copy(g.saved[(y - r.y) * r.w * 4:][:r.w * 4], canvas[(y * g.w + r.x) * 4:][:r.w * 4])
}

// The part of `r` on the canvas; frames may reach past it.
@(private = "file")
clip :: proc(g: ^Gif, r: Gif_Rect) -> Gif_Rect {
	x0, y0 := min(r.x, g.w), min(r.y, g.h)
	x1, y1 := min(r.x + r.w, g.w), min(r.y + r.h, g.h)
	return {x0, y0, x1 - x0, y1 - y0}
}

// Draws the first `n` of the frame's color indices, in rows of r.w; an
// interlaced frame stores rows 0, 8, 16..., then 4, 12..., then 2, 6...,
// then 1, 3.... Transparent pixels leave the canvas as it is.
@(private = "file")
draw :: proc(g: ^Gif, canvas: []u8, palette: [256][4]u8, r: Gif_Rect, interlaced: bool, n: int) {
	if r.w == 0 do return
	rows := min(r.h, (n + r.w - 1) / r.w)
	starts, steps := [4]int{0, 4, 2, 1}, [4]int{8, 8, 4, 2}
	pass, step, y := 0, 8, 0
	for i in 0 ..< rows {
		row := i
		if interlaced {
			for y >= r.h && pass < 3 {
				pass += 1
				y, step = starts[pass], steps[pass]
			}
			row = y
			y += step
		}
		cy := r.y + row
		if cy >= g.h do continue
		src := g.indices[i * r.w:min((i + 1) * r.w, n)]
		for idx, x in src {
			cx := r.x + x
			if cx >= g.w do break
			c := palette[idx]
			if c.a == 0 do continue
			o := (cy * g.w + cx) * 4
			canvas[o], canvas[o + 1], canvas[o + 2], canvas[o + 3] = c.r, c.g, c.b, c.a
		}
	}
}

// Decodes the LZW data starting at g.pos into `out`, and moves g.pos past
// its sub-blocks. Returns how many indices it wrote: fewer than len(out)
// when the data ends early or holds a code it can't decode.
@(private = "file")
lzw_decode :: proc(g: ^Gif, min_size: int, out: []u8) -> (n: int) {
	d := g.data
	defer {
		n = min(n, len(out))
		_ = skip_blocks(g)
	}
	if min_size < 1 || min_size > 11 do return
	clear := 1 << uint(min_size)
	eoi := clear + 1
	for i in 0 ..< clear {
		g.prefix[i], g.suffix[i], g.first[i], g.length[i] = 0, u8(i), u8(i), 1
	}
	width := min_size + 1
	next := clear + 2
	prev := -1
	bits: u32
	nbits := 0
	left := 0 // bytes left in the current sub-block
	for n < len(out) {
		for nbits < width {
			if left == 0 {
				if g.pos >= len(d) || d[g.pos] == 0 do return
				left = int(d[g.pos])
				g.pos += 1
			}
			if g.pos >= len(d) do return
			bits |= u32(d[g.pos]) << uint(nbits)
			g.pos += 1
			left -= 1
			nbits += 8
		}
		code := int(bits & (u32(1) << uint(width) - 1))
		bits >>= uint(width)
		nbits -= width

		if code == clear {
			width, next, prev = min_size + 1, clear + 2, -1
			continue
		}
		if code == eoi do break
		if prev < 0 {
			if code > clear do break
			out[n] = u8(code)
			n += 1
			prev = code
			continue
		}
		if code > next || (code == next && next >= GIF_MAX_CODES) do break
		if next < GIF_MAX_CODES {
			// For code == next (the string being defined), its last byte is
			// its own first, which is prev's.
			g.prefix[next] = u16(prev)
			g.first[next] = g.first[prev]
			g.suffix[next] = g.first[code] if code < next else g.first[prev]
			g.length[next] = g.length[prev] + 1
			next += 1
			if next == 1 << uint(width) && width < 12 do width += 1
		}
		// Written back to front, cut off at the end of `out`.
		l := int(g.length[code])
		c := code
		for i := n + l - 1; i >= n; i -= 1 {
			if i < len(out) do out[i] = g.suffix[c]
			c = int(g.prefix[c])
		}
		n += l
		prev = code
	}
	// Past the rest of the current sub-block; skip_blocks does the others.
	g.pos = min(g.pos + left, len(d))
	return
}

// Moves g.pos past a run of sub-blocks and their terminator. False if the
// data ends first.
@(private = "file")
skip_blocks :: proc(g: ^Gif) -> (ok: bool) {
	g.pos, ok = skip_from(g.data, g.pos)
	return
}

// The offset after the run of sub-blocks at `pos` and its terminator, or
// len(d) and false if the data ends first.
@(private = "file")
skip_from :: proc(d: []u8, pos: int) -> (int, bool) {
	pos := pos
	for pos < len(d) {
		n := int(d[pos])
		pos += 1 + n
		if n == 0 do return pos, true
	}
	return len(d), false
}

@(private = "file")
read_palette :: proc(p: ^[256][4]u8, rgb: []u8) {
	for i in 0 ..< len(rgb) / 3 do p[i] = {rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2], 255}
}

@(private = "file")
le16 :: proc(b: []u8) -> u16 {
	return u16(b[0]) | u16(b[1]) << 8
}

// Opens GIF bytes, which the Image takes over (context.allocator), for its
// first frame. Like a PNG, it is decoded at full size and shrunk to fit
// `max_px` and `limit_px` (see png_open_data).
gif_open_data :: proc(data: []u8, max_px := 0, limit_px := 0, by_short := false) -> (img: Image, err: Error, detail: string) {
	if len(data) == 0 {
		delete(data)
		return {}, .Empty, ""
	}
	img = Image{format = .Gif, data = data, orientation = 1}
	ok: bool
	img.gif, ok = gif_open(data)
	if !ok {
		image_close(&img)
		return {}, .Header, ""
	}
	img.src_w, img.src_h = img.gif.w, img.gif.h
	if img.src_w * img.src_h > MAX_PIXELS {
		image_close(&img)
		return {}, .Too_Large, ""
	}
	img.w, img.h = fit_size(img.src_w, img.src_h, max_px, limit_px, by_short)
	return img, .None, ""
}

// The first frame. Sets img.alpha if any of its pixels are transparent.
@(private)
gif_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	full := dst
	if img.w != img.src_w || img.h != img.src_h do full = make([]u8, img.src_w * img.src_h * 4)
	defer if raw_data(full) != raw_data(dst) do delete(full)
	gif_rewind(img.gif)
	if _, ok := gif_next(img.gif, full); !ok do return .Decode, ""
	img.alpha = false
	for i := 3; i < img.src_w * img.src_h * 4; i += 4 {
		if full[i] != 255 {
			img.alpha = true
			break
		}
	}
	if raw_data(full) != raw_data(dst) && !resize_srgb(full, img.src_w, img.src_h, dst, img.w, img.h) {
		return .Decode, strings.clone("couldn't shrink the image")
	}
	return .None, ""
}
