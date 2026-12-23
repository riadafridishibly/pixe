package ui

import "core:log"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "../color"
import "../gfx"
import fs "vendor:fontstash"
import stbtt "vendor:stb/truetype"

// Minimal text and rectangle drawing for status screens, on top of the quad
// pipeline: fontstash rasterizes glyphs into a CPU atlas, which is mirrored
// into an RGBA texture (white, coverage in alpha) and tinted per draw.
// Coordinates are pixels, origin top-left, y down. Sizes are em sizes in
// pixels, like point sizes elsewhere on the system. Lay out with text/rect,
// then call flush before frame_begin and render inside the frame.
//
// Allo (SIL OFL, assets/fonts) is built into the binary for interface text;
// paths and numbers in status screens use a monospace system font, or Allo
// when none is found. Icons come from a subset of Lucide (ISC), made by
// assets/fonts/make-icons.sh.

ATLAS :: 1024 // starting size; fontstash doubles it when it fills

Font :: enum u8 {
	Mono,
	Regular,
	Medium,
	Semibold,
	Icons,
}

// Codepoints in the icon font.
Icon :: enum rune {
	Home          = 0xe0f5,
	Chevron_Left  = 0xe06e,
	Chevron_Right = 0xe06f,
	Info          = 0xe0f9,
	Close         = 0xe1b2,
	Map_Pin       = 0xe111,
	Copy          = 0xe09e,
	Check         = 0xe06c,
	Folder        = 0xe0d7,
	Sliders       = 0xe29a,
	Reset         = 0xe148,
	Layout_Grid   = 0xe0ff,
	Layout_List   = 0xe1d9,
	Calendar      = 0xe063,
}

@(private = "file")
EMBEDDED := [Font][]u8 {
	.Mono     = nil,
	.Regular  = #load("../../assets/fonts/Allo-Regular.otf"),
	.Medium   = #load("../../assets/fonts/Allo-Medium.otf"),
	.Semibold = #load("../../assets/fonts/Allo-SemiBold.otf"),
	.Icons    = #load("../../assets/fonts/icons.ttf"),
}

// The first one found is used.
@(private = "file")
MONO_PATHS :: [?]string {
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
FAINT :: Color{0.42, 0.42, 0.42, 1}
RULE :: Color{1, 1, 1, 0.07}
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
	fonts:     [Font]int, // fontstash index
	em_scale:  [Font]f32, // fontstash size per em size: it sizes by ascender-to-descender height
	atlas:     gfx.Texture,
	rgba:      []u8,
	quads:     [dynamic]Quad,
	uploaded:  bool,
}

@(private = "file")
Quad_Kind :: enum u8 {
	Glyph, // also solid rectangles, from the atlas's white block
	Round,
	Clip,
	Unclip,
	Image, // a texture, from image()
}

@(private = "file")
Quad :: struct {
	kind:           Quad_Kind,
	x0, y0, x1, y1: f32,
	uv:             [4]f32, // in atlas pixels, which survive the atlas growing
	color:          Color,
	shape:          gfx.Round,
	image:          ^Image,
}

// A texture drawn in order with the rest of the interface, so a panel's
// background doesn't cover it. A Clay image element's imageData points to
// one, which must last until render.
Image :: struct {
	tex: gfx.Texture,
	uv:  gfx.UV_Basis,
	xf:  ^color.Transform, // nil: sRGB
}

init :: proc(t: ^Text, r: ^gfx.Renderer) -> bool {
	fs.Init(&t.fc, ATLAS, ATLAS, .TOPLEFT)
	add :: proc(t: ^Text, f: Font, data: []u8, owned: bool) {
		index := fs.AddFontMem(&t.fc, "", data, owned)
		info := &t.fc.fonts[index].info
		t.fonts[f] = index
		t.em_scale[f] = stbtt.ScaleForMappingEmToPixels(info, 1) / stbtt.ScaleForPixelHeight(info, 1)
	}
	for f in Font.Regular ..= Font.Icons do add(t, f, EMBEDDED[f], false)
	t.fonts[.Mono] = -1
	for p in MONO_PATHS {
		data, err := os.read_entire_file(p, context.allocator)
		if err != nil do continue
		add(t, .Mono, data, true)
		log.debugf("monospace font: %s", p)
		break
	}
	if t.fonts[.Mono] < 0 {
		log.debug("no monospace font found; using Allo")
		t.fonts[.Mono], t.em_scale[.Mono] = t.fonts[.Regular], t.em_scale[.Regular]
	}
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

@(private = "file")
use :: proc(t: ^Text, font: Font, size: f32) {
	fs.SetFont(&t.fc, t.fonts[font])
	fs.SetSize(&t.fc, size * t.em_scale[font])
}

// Lays out one line with its top at y. Returns the advance width.
text :: proc(t: ^Text, x, y: f32, s: string, size: f32, color: Color, align := Align.Left, font := Font.Mono) -> f32 {
	use(t, font, size)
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
		append(&t.quads, Quad{x0 = q.x0, y0 = q.y0, x1 = q.x1, y1 = q.y1, uv = {q.s0 * aw, q.t0 * ah, q.s1 * aw, q.t1 * ah}, color = color})
	}
	return it.nextx - x if align == .Left else 0
}

width :: proc(t: ^Text, s: string, size: f32, font := Font.Mono) -> f32 {
	use(t, font, size)
	return fs.TextBounds(&t.fc, s)
}

line_height :: proc(t: ^Text, size: f32, font := Font.Mono) -> f32 {
	use(t, font, size)
	_, _, lh := fs.VerticalMetrics(&t.fc)
	return lh
}

// Distance from the top of a line, as text places it, to its baseline.
ascender :: proc(t: ^Text, size: f32, font := Font.Mono) -> f32 {
	use(t, font, size)
	asc, _, _ := fs.VerticalMetrics(&t.fc)
	return asc
}

// Height of the capitals, for centering things on a line of text.
cap_height :: proc(t: ^Text, size: f32, font := Font.Mono) -> f32 {
	_, y0, _, y1 := glyph_box(t, font, 'H', size)
	return y1 - y0
}

// Lays out an icon centered vertically on cy. Returns the advance width.
icon :: proc(t: ^Text, x, cy: f32, which: Icon, size: f32, color: Color) -> f32 {
	_, y0, _, y1 := glyph_box(t, .Icons, rune(which), size)
	baseline := cy + (y0 + y1) / 2
	buf, n := utf8.encode_rune(rune(which))
	return text(t, x, baseline - ascender(t, size, .Icons), string(buf[:n]), size, color, font = .Icons)
}

icon_width :: proc(t: ^Text, which: Icon, size: f32) -> f32 {
	buf, n := utf8.encode_rune(rune(which))
	return width(t, string(buf[:n]), size, .Icons)
}

// A glyph's ink box in pixels, y up from the baseline.
@(private = "file")
glyph_box :: proc(t: ^Text, font: Font, r: rune, size: f32) -> (x0, y0, x1, y1: f32) {
	info := &t.fc.fonts[t.fonts[font]].info
	scale := stbtt.ScaleForMappingEmToPixels(info, size)
	ix0, iy0, ix1, iy1: i32
	if stbtt.GetCodepointBox(info, r, &ix0, &iy0, &ix1, &iy1) == 0 do return
	return f32(ix0) * scale, f32(iy0) * scale, f32(ix1) * scale, f32(iy1) * scale
}

// Drops leading characters until the rest, after an ellipsis, fits. For
// paths, where the end matters most.
fit_left :: proc(t: ^Text, s: string, size, max_w: f32, font := Font.Mono) -> string {
	if width(t, s, size, font) <= max_w do return s
	rest := s
	for len(rest) > 0 {
		_, n := utf8.decode_rune_in_string(rest)
		rest = rest[n:]
		out := strings.concatenate({"…", rest}, context.temp_allocator)
		if width(t, out, size, font) <= max_w do return out
	}
	return ""
}

// Drops trailing characters until the rest, plus an ellipsis, fits.
fit_right :: proc(t: ^Text, s: string, size, max_w: f32, font := Font.Mono) -> string {
	if width(t, s, size, font) <= max_w do return s
	rest := s
	for len(rest) > 0 {
		_, n := utf8.decode_last_rune_in_string(rest)
		rest = rest[:len(rest) - n]
		out := strings.concatenate({rest, "…"}, context.temp_allocator)
		if width(t, out, size, font) <= max_w do return out
	}
	return ""
}

// A solid rectangle, sampled from the white block fontstash keeps at the
// atlas origin.
rect :: proc(t: ^Text, x0, y0, x1, y1: f32, color: Color) {
	append(&t.quads, Quad{x0 = x0, y0 = y0, x1 = x1, y1 = y1, uv = {0.5, 0.5, 1.5, 1.5}, color = color})
}

// A rectangle with rounded corners, filled, or only its border when
// shape.border has a width. See gfx.Round.
round_rect :: proc(t: ^Text, x0, y0, x1, y1: f32, color: Color, shape: gfx.Round) {
	if x1 <= x0 || y1 <= y0 || color.a <= 0 do return
	append(&t.quads, Quad{kind = .Round, x0 = x0, y0 = y0, x1 = x1, y1 = y1, color = color, shape = shape})
}

image :: proc(t: ^Text, x0, y0, x1, y1: f32, img: ^Image) {
	if img == nil || img.tex.handle == nil || x1 <= x0 || y1 <= y0 do return
	append(&t.quads, Quad{kind = .Image, x0 = x0, y0 = y0, x1 = x1, y1 = y1, image = img})
}

// Limits what is drawn after it to a rectangle, until clip_end. Doesn't nest.
clip_begin :: proc(t: ^Text, x0, y0, x1, y1: f32) {
	append(&t.quads, Quad{kind = .Clip, x0 = x0, y0 = y0, x1 = x1, y1 = y1})
}

clip_end :: proc(t: ^Text) {
	append(&t.quads, Quad{kind = .Unclip})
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
	clipped := false
	defer if clipped do gfx.clip_reset(r)
	for q in t.quads {
		rc := gfx.Rect {
			(q.x0 + q.x1) / view_w - 1,
			1 - (q.y0 + q.y1) / view_h,
			(q.x1 - q.x0) / view_w,
			(q.y1 - q.y0) / view_h,
		}
		switch q.kind {
		case .Glyph:
			gfx.draw_quad_uv(r, t.atlas, rc, gfx.uv_rect(q.uv / atlas_size), q.color)
		case .Round:
			gfx.draw_round(r, rc, {q.x1 - q.x0, q.y1 - q.y0}, q.shape, q.color)
		case .Clip:
			x0, y0 := int(q.x0), int(q.y0)
			gfx.clip(r, x0, y0, int(q.x1) - x0, int(q.y1) - y0)
			clipped = true
		case .Unclip:
			gfx.clip_reset(r)
			clipped = false
		case .Image:
			gfx.draw_quad(r, q.image.tex, rc, 1, q.image.uv, q.image.xf)
		}
	}
}
