package ui

import "base:runtime"
import "core:log"
import "core:math"
import "core:unicode/utf8"
import "../clay"
import "../gfx"

// Interface laid out with Clay, drawn through Text. Layouts are in points:
// Clay sees the window in points, text is measured at the pixel size it will
// be drawn at, and draw commands are scaled to pixels and rounded.
//
// Clay's font ids are Font values and its font sizes are points. Text is
// placed so its capitals sit centered in the box Clay gives it, which is
// what centers a label in a button; Icons glyphs are centered as a whole.
//
//   ui.layer_begin(&layer, w, h, scale, pointer, down)
//   if clay.UI()({...}) { ... }
//   ui.layer_end(&layer, alpha)

Layer :: struct {
	text:   ^Text,
	memory: []u8,
	ctx:    ^clay.Context,
	scale:  f32, // pixels per point, for measuring
	odin:   runtime.Context, // for Clay's callbacks
}

layer_init :: proc(l: ^Layer, t: ^Text) -> bool {
	l.text = t
	l.scale = 1
	l.odin = context
	size := uint(clay.MinMemorySize())
	l.memory = make([]u8, size)
	arena := clay.CreateArenaWithCapacityAndMemory(size, raw_data(l.memory))
	l.ctx = clay.Initialize(arena, {1, 1}, {handler = layer_error, userData = l})
	if l.ctx == nil do return false
	clay.SetMeasureTextFunction(layer_measure, l)
	return true
}

layer_destroy :: proc(l: ^Layer) {
	delete(l.memory)
	l^ = {}
}

@(private = "file")
layer_error :: proc "c" (e: clay.ErrorData) {
	l := (^Layer)(e.userData)
	context = l.odin
	log.errorf("clay: %v: %s", e.errorType, string(e.errorText.chars[:e.errorText.length]))
}

@(private = "file")
layer_measure :: proc "c" (s: clay.StringSlice, cfg: ^clay.TextElementConfig, user: rawptr) -> clay.Dimensions {
	l := (^Layer)(user)
	context = l.odin
	str := string(s.chars[:s.length])
	font := Font(cfg.fontId)
	px := f32(cfg.fontSize) * l.scale
	w := width(l.text, str, px, font)
	h := f32(cfg.lineHeight) if cfg.lineHeight != 0 else line_height(l.text, px, font) / l.scale
	if font == .Icons do h = f32(cfg.fontSize)
	return {w / l.scale, h}
}

// Starts a layout of a w x h point window. `pointer` is in points.
layer_begin :: proc(l: ^Layer, w, h, scale: f32, pointer: [2]f32, down: bool, scroll: [2]f32 = {}, dt: f32 = 0) {
	clay.SetCurrentContext(l.ctx)
	if scale != l.scale {
		l.scale = scale
		clay.ResetMeasureTextCache()
	}
	clay.SetLayoutDimensions({w, h})
	clay.SetPointerState(pointer, down)
	clay.UpdateScrollContainers(false, scroll, dt)
	clay.BeginLayout()
}

// Moves the pointer between layouts, for hit tests with clay.PointerOver
// against the last layout.
layer_pointer :: proc(l: ^Layer, pointer: [2]f32, down: bool) {
	clay.SetCurrentContext(l.ctx)
	clay.SetPointerState(pointer, down)
}

// Ends the layout and queues its drawing, with every color's alpha times
// `alpha`.
layer_end :: proc(l: ^Layer, alpha: f32 = 1) {
	cmds := clay.EndLayout()
	if alpha <= 0 do return
	t, s := l.text, l.scale
	px :: proc(x, s: f32) -> f32 {return math.round(x * s)}
	fade :: proc(c: clay.Color, a: f32) -> Color {return {c.r, c.g, c.b, c.a * a}}
	radii :: proc(r: clay.CornerRadius, s: f32) -> [4]f32 {
		return {r.topLeft * s, r.topRight * s, r.bottomRight * s, r.bottomLeft * s}
	}
	for i in 0 ..< cmds.length {
		c := clay.RenderCommandArray_Get(&cmds, i)
		b := c.boundingBox
		x0, y0 := px(b.x, s), px(b.y, s)
		x1, y1 := px(b.x + b.width, s), px(b.y + b.height, s)
		#partial switch c.commandType {
		case .Rectangle:
			d := c.renderData.rectangle
			round_rect(t, x0, y0, x1, y1, fade(d.backgroundColor, alpha), {radii = radii(d.cornerRadius, s)})
		case .Border:
			d := c.renderData.border
			wd := d.width
			// Hairlines stay one pixel at any scale.
			bw :: proc(w: u16, s: f32) -> f32 {return 0 if w == 0 else max(1, math.round(f32(w) * s))}
			shape := gfx.Round{radii(d.cornerRadius, s), {bw(wd.left, s), bw(wd.top, s), bw(wd.right, s), bw(wd.bottom, s)}}
			round_rect(t, x0, y0, x1, y1, fade(d.color, alpha), shape)
		case .Text:
			d := c.renderData.text
			str := string(d.stringContents.chars[:d.stringContents.length])
			font := Font(d.fontId)
			size := f32(d.fontSize) * s
			color := fade(d.textColor, alpha)
			if font == .Icons {
				r, _ := utf8.decode_rune_in_string(str)
				icon(t, x0, (y0 + y1) / 2, Icon(r), size, color)
				break
			}
			cap := cap_height(t, size, font)
			top := math.round((y0 + y1) / 2 + cap / 2 - ascender(t, size, font))
			text(t, x0, top, str, size, color, font = font)
		case .Image:
			image(t, x0, y0, x1, y1, (^Image)(c.renderData.image.imageData))
		case .ScissorStart:
			clip_begin(t, x0, y0, x1, y1)
		case .ScissorEnd:
			clip_end(t)
		}
	}
}
