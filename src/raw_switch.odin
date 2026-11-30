package main

import "core:math"
import "ui"

// The JPEG | RAW switch in image mode, in the top right corner, for photos
// shot as RAW+JPEG. A lone RAW file gets a plain RAW tag instead. Next to it,
// whether the RAW is being developed. Drawn by hand like the folder headers.
//
// Sizes are points.

SWITCH_TEXT :: 11
SWITCH_PAD :: 9 // left and right of each label
SWITCH_HEIGHT :: 22
SWITCH_INSET :: 14 // from the window's top and right edges
SWITCH_GAP :: 10 // between the status and the switch
SWITCH_BG :: ui.Color{0, 0, 0, 0.55}
SWITCH_ON :: ui.Color{1, 1, 1, 0.22}

@(private = "file")
Raw_Switch :: struct {
	shown:          bool,
	pair:           bool,
	x0, y0, x1, y1: f32, // pixels
	split:          f32, // where the RAW segment starts; x0 for a lone RAW
}

@(private = "file")
raw_switch_geometry :: proc(v: ^Viewer) -> (sw: Raw_Switch) {
	if v.mode != .Image || v.n == 0 || v.state == .Tracking || v.state == .Momentum do return
	id := id_at(v, v.cur)
	if v.scanning || !(id in v.slots) do return
	sw.pair = is_pair(v, id)
	if !sw.pair && !wants_raw(v, id) do return
	scale := v.pix_w / v.pts_w
	size := SWITCH_TEXT * scale
	pad := math.round(SWITCH_PAD * scale)
	raw_w := math.round(ui.width(&v.text, "RAW", size, .Semibold)) + 2 * pad
	jpeg_w := math.round(ui.width(&v.text, "JPEG", size, .Semibold)) + 2 * pad if sw.pair else 0
	inset := math.round(SWITCH_INSET * scale)
	sw.x1 = v.pix_w - inset
	sw.split = sw.x1 - raw_w
	sw.x0 = sw.split - jpeg_w
	sw.y0 = inset
	sw.y1 = sw.y0 + math.round(SWITCH_HEIGHT * scale)
	sw.shown = true
	return
}

// Whether a click at (x, y) in pixels lands on the switch, and which side.
raw_switch_hit :: proc(v: ^Viewer, x, y: f32) -> (raw: bool, hit: bool) {
	sw := raw_switch_geometry(v)
	if !sw.shown || !sw.pair || x < sw.x0 || x >= sw.x1 || y < sw.y0 || y >= sw.y1 do return
	return x >= sw.split, true
}

layout_raw_switch :: proc(v: ^Viewer) {
	sw := raw_switch_geometry(v)
	if !sw.shown do return
	scale := v.pix_w / v.pts_w
	size := SWITCH_TEXT * scale
	pad := math.round(SWITCH_PAD * scale)
	cap := ui.cap_height(&v.text, size, .Semibold)
	// Top of a line whose capitals sit centered in the switch.
	top := math.round(sw.y0 + (sw.y1 - sw.y0 - cap) / 2 - (ui.ascender(&v.text, size, .Semibold) - cap))

	ui.rect(&v.text, sw.x0, sw.y0, sw.x1, sw.y1, SWITCH_BG)
	raw := v.raw_mode || !sw.pair
	if sw.pair {
		if raw do ui.rect(&v.text, sw.split, sw.y0, sw.x1, sw.y1, SWITCH_ON)
		else do ui.rect(&v.text, sw.x0, sw.y0, sw.split, sw.y1, SWITCH_ON)
		ui.text(&v.text, sw.x0 + pad, top, "JPEG", size, ui.DIM if raw else ui.FG, font = .Semibold)
	}
	ui.text(&v.text, sw.split + pad, top, "RAW", size, ui.FG if raw else ui.DIM, font = .Semibold)

	s := v.slots[id_at(v, v.cur)]
	if !s.raw || !s.developing do return
	status: string
	color := ui.DIM
	#partial switch s.full {
	case .Requested:
		status = "developing…"
	case .Failed:
		status, color = "can't develop", ui.WARN
	}
	if status != "" {
		ui.text(&v.text, sw.x0 - math.round(SWITCH_GAP * scale), top, status, size, color, .Right, .Semibold)
	}
}
