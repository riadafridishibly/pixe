package ui

import "core:log"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "../gfx"
import fs "vendor:fontstash"
import stbtt "vendor:stb/truetype"

// Minimal text and rectangle drawing for status screens, on top of the quad
// pipeline: fontstash rasterizes glyphs into a CPU atlas, which is mirrored
// into an RGBA texture (white, coverage in alpha) and tinted per draw.
// Coordinates are pixels, origin top-left, y down. Sizes are em sizes in
// pixels, like point sizes elsewhere on the system. Lay out with text/rect,
// then call flush before frame_begin and render inside the frame.

ATLAS :: 1024 // starting size; fontstash doubles it when it fills

// A monospace system font; the first one found is used.
@(private = "file")
FONT_PATHS :: [?]string {
	"/System/Library/Fonts/SFNSMono.ttf",
	"/System/Library/Fonts/Menlo.ttc",
	"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
	"/usr/share/fonts/TTF/DejaVuSansMono.ttf",
	"/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf",
	`C:\Windows\Fonts\consola.ttf`,
}

Color :: [4]f32

FG :: Color{0.92, 0.92, 0.92, 1}
DIM :: Color{0.62, 0.62, 0.62, 1}
TRACK :: Color{1, 1, 1, 0.08}
ACCENT :: Color{0.45, 0.65, 1, 1}
WARN :: Color{1, 0.7, 0.35, 1}

Align :: enum {
	Left,
	Center,
	Right,
}

Text :: struct {
	fc:        fs.FontContext,
	has_font:  bool, // without one, text draws nothing; rects still work
	em_scale:  f32, // fontstash size per em size: it sizes by ascender-to-descender height
	atlas:     gfx.Texture,
	rgba:      []u8,
	quads:     [dynamic]Quad,
	uploaded:  bool,
}

@(private = "file")
Quad :: struct {
	x0, y0, x1, y1: f32,
	uv:             [4]f32, // in atlas pixels, which survive the atlas growing
	color:          Color,
}

init :: proc(t: ^Text, r: ^gfx.Renderer) -> bool {
	fs.Init(&t.fc, ATLAS, ATLAS, .TOPLEFT)
	for p in FONT_PATHS {
		data, err := os.read_entire_file(p, context.allocator)
		if err != nil do continue
		index := fs.AddFontMem(&t.fc, "mono", data, true)
		font := &t.fc.fonts[index]
		t.em_scale = stbtt.ScaleForMappingEmToPixels(&font.info, 1) / stbtt.ScaleForPixelHeight(&font.info, 1)
		t.has_font = true
		log.debugf("font: %s (em scale %.3f)", p, t.em_scale)
		break
	}
	if !t.has_font do log.warn("no monospace font found; status text disabled")
	fs.SetAlignVertical(&t.fc, .TOP)
	t.rgba = make([]u8, ATLAS * ATLAS * 4)
	ok: bool
	t.atlas, ok = gfx.texture_create(r, ATLAS, ATLAS)
	return ok
}

destroy :: proc(t: ^Text, r: ^gfx.Renderer) {
	gfx.texture_destroy(r, &t.atlas)
	fs.Destroy(&t.fc)
	delete(t.rgba)
	delete(t.quads)
}

// Lays out one line with its top at y. Returns the advance width.
text :: proc(t: ^Text, x, y: f32, s: string, size: f32, color: Color, align := Align.Left) -> f32 {
	if !t.has_font do return 0
	fs.SetSize(&t.fc, size * t.em_scale)
	switch align {
	case .Left:
		fs.SetAlignHorizontal(&t.fc, .LEFT)
	case .Center:
		fs.SetAlignHorizontal(&t.fc, .CENTER)
	case .Right:
		fs.SetAlignHorizontal(&t.fc, .RIGHT)
	}
	it := fs.TextIterInit(&t.fc, x, y, s)
	q: fs.Quad
	for fs.TextIterNext(&t.fc, &it, &q) {
		// Read the size per glyph: rasterizing this one may have grown the atlas.
		aw, ah := f32(t.fc.width), f32(t.fc.height)
		append(&t.quads, Quad{q.x0, q.y0, q.x1, q.y1, {q.s0 * aw, q.t0 * ah, q.s1 * aw, q.t1 * ah}, color})
	}
	return it.nextx - it.x if align == .Left else 0
}

width :: proc(t: ^Text, s: string, size: f32) -> f32 {
	if !t.has_font do return 0
	fs.SetSize(&t.fc, size * t.em_scale)
	return fs.TextBounds(&t.fc, s)
}

line_height :: proc(t: ^Text, size: f32) -> f32 {
	if !t.has_font do return size
	fs.SetSize(&t.fc, size * t.em_scale)
	_, _, lh := fs.VerticalMetrics(&t.fc)
	return lh
}

// Drops leading characters until the rest, after an ellipsis, fits. For
// paths, where the end matters most.
fit_left :: proc(t: ^Text, s: string, size, max_w: f32) -> string {
	if width(t, s, size) <= max_w do return s
	rest := s
	for len(rest) > 0 {
		_, n := utf8.decode_rune_in_string(rest)
		rest = rest[n:]
		out := strings.concatenate({"…", rest}, context.temp_allocator)
		if width(t, out, size) <= max_w do return out
	}
	return ""
}

// Drops trailing characters until the rest, plus an ellipsis, fits.
fit_right :: proc(t: ^Text, s: string, size, max_w: f32) -> string {
	if width(t, s, size) <= max_w do return s
	rest := s
	for len(rest) > 0 {
		_, n := utf8.decode_last_rune_in_string(rest)
		rest = rest[:len(rest) - n]
		out := strings.concatenate({rest, "…"}, context.temp_allocator)
		if width(t, out, size) <= max_w do return out
	}
	return ""
}

// A solid rectangle, sampled from the white block fontstash keeps at the
// atlas origin.
rect :: proc(t: ^Text, x0, y0, x1, y1: f32, color: Color) {
	append(&t.quads, Quad{x0, y0, x1, y1, {0.5, 0.5, 1.5, 1.5}, color})
}

// Uploads glyphs rasterized since the last flush. Call before frame_begin.
flush :: proc(t: ^Text, r: ^gfx.Renderer) {
	aw, ah := t.fc.width, t.fc.height
	if aw != t.atlas.w || ah != t.atlas.h {
		// fontstash grew the atlas: start over with a texture of the new size.
		gfx.texture_destroy(r, &t.atlas)
		delete(t.rgba)
		t.rgba = make([]u8, aw * ah * 4)
		t.atlas, _ = gfx.texture_create(r, aw, ah)
		t.uploaded = false
	}
	if t.atlas.handle == nil do return

	dirty: [4]f32
	x0, y0, x1, y1: int
	if !t.uploaded {
		_ = fs.ValidateTexture(&t.fc, &dirty)
		x0, y0, x1, y1 = 0, 0, aw, ah
	} else if fs.ValidateTexture(&t.fc, &dirty) {
		x0, y0, x1, y1 = int(dirty[0]), int(dirty[1]), int(dirty[2]), int(dirty[3])
	} else {
		return
	}
	w, h := x1 - x0, y1 - y0
	region := t.rgba[:w * h * 4]
	for y in 0 ..< h {
		for x in 0 ..< w {
			a := t.fc.textureData[(y0 + y) * aw + x0 + x]
			i := (y * w + x) * 4
			region[i], region[i + 1], region[i + 2], region[i + 3] = 255, 255, 255, a
		}
	}
	t.uploaded = gfx.texture_upload(r, t.atlas, x0, y0, w, h, region) || t.uploaded
}

// Drops what was laid out, for frames that can't be drawn.
discard :: proc(t: ^Text) {
	clear(&t.quads)
}

// Draws everything laid out since the last render, in order, into a view of
// view_w x view_h pixels.
render :: proc(t: ^Text, r: ^gfx.Renderer, view_w, view_h: f32) {
	defer clear(&t.quads)
	if t.atlas.handle == nil do return
	atlas_size := [4]f32{f32(t.atlas.w), f32(t.atlas.h), f32(t.atlas.w), f32(t.atlas.h)}
	for q in t.quads {
		rc := gfx.Rect {
			(q.x0 + q.x1) / view_w - 1,
			1 - (q.y0 + q.y1) / view_h,
			(q.x1 - q.x0) / view_w,
			(q.y1 - q.y0) / view_h,
		}
		gfx.draw_quad_uv(r, t.atlas, rc, gfx.uv_rect(q.uv / atlas_size), q.color)
	}
}
