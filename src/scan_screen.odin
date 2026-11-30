package main

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import "library"
import "ui"

// What the window shows while the library is being scanned (or when the scan
// found nothing): counts, the folder being read, and the latest folders that
// had images, in the spirit of ncdu/gdu.

SCAN_SCREEN_DELAY :: 0.15 // seconds; quick scans go straight to the first image

@(private = "file")
FG :: ui.Color{0.92, 0.92, 0.92, 1}
@(private = "file")
DIM :: ui.Color{0.55, 0.55, 0.55, 1}
@(private = "file")
TRACK :: ui.Color{1, 1, 1, 0.08}
@(private = "file")
ACCENT :: ui.Color{0.45, 0.65, 1, 1}
@(private = "file")
WARN :: ui.Color{1, 0.7, 0.35, 1}

// Lays out the screen into `t`; w, h are the window size in pixels and
// scale is pixels per point.
layout_scan_screen :: proc(t: ^ui.Text, p: library.Progress, w, h, scale: f32) {
	pt :: proc(v, scale: f32) -> f32 {return math.round(v * scale)}
	margin := pt(40, scale)
	x, y := margin, margin
	right := w - margin
	inner := right - x

	if p.done {
		ui.text(t, x, y, "No JPEG images found", pt(22, scale), FG)
		y += pt(40, scale)
		ui.text(t, x, y, fmt.tprintf("Looked through %s folders and %s files in %s.",
			thousands(p.dirs), thousands(p.files), seconds(p.seconds)), pt(14, scale), DIM)
		y += pt(24, scale)
		ui.text(t, x, y, "Press Q to quit.", pt(14, scale), DIM)
		return
	}

	title := "Sorting" if p.sorting else "Scanning"
	ui.text(t, x, y, title, pt(22, scale), FG)
	ui.text(t, right, y + pt(6, scale), seconds(p.seconds), pt(14, scale), DIM, .Right)
	y += pt(38, scale)

	// Indeterminate bar: a segment sweeping back and forth.
	bar_h := pt(3, scale)
	ui.rect(t, x, y, right, y + bar_h, TRACK)
	seg := inner * 0.25
	phase := f32(p.seconds * 0.8)
	f := phase - math.floor(phase)
	f = f * 2 if f < 0.5 else 2 - f * 2
	f = f * f * (3 - 2 * f)
	sx := x + (inner - seg) * f
	ui.rect(t, sx, y, sx + seg, y + bar_h, ACCENT)
	y += pt(22, scale)

	ui.text(t, x, y, fmt.tprintf("%s images  ·  %s folders  ·  %s files",
		thousands(p.images), thousands(p.dirs), thousands(p.files)), pt(14, scale), FG)
	y += pt(24, scale)
	if p.errors > 0 {
		ui.text(t, x, y, fmt.tprintf("%s folders could not be read", thousands(p.errors)), pt(13, scale), WARN)
		y += pt(22, scale)
	}
	size := pt(13, scale)
	ui.text(t, x, y, fit_left(t, p.current, size, inner), size, DIM)
	y += pt(40, scale)

	if p.nrecent == 0 do return
	ui.text(t, x, y, "Folders with images", pt(12, scale), DIM)
	y += pt(24, scale)
	row := pt(22, scale)
	count_w := ui.width(t, "0000000", size)
	gap := pt(16, scale)
	for i := p.nrecent - 1; i >= 0 && y + row <= h - margin; i -= 1 {
		r := p.recent[i]
		ui.text(t, x + count_w, y, thousands(r.images), size, FG, .Right)
		ui.text(t, x + count_w + gap, y, fit_left(t, r.path, size, inner - count_w - gap), size, DIM)
		y += row
	}
}

// Drops leading characters until the rest, after an ellipsis, fits.
@(private = "file")
fit_left :: proc(t: ^ui.Text, s: string, size, max_w: f32) -> string {
	if ui.width(t, s, size) <= max_w do return s
	rest := s
	for len(rest) > 0 {
		_, n := utf8.decode_rune_in_string(rest)
		rest = rest[n:]
		out := strings.concatenate({"…", rest}, context.temp_allocator)
		if ui.width(t, out, size) <= max_w do return out
	}
	return ""
}

thousands :: proc(n: int) -> string {
	digits := fmt.tprint(n)
	b := strings.builder_make(context.temp_allocator)
	for c, i in digits {
		if i > 0 && (len(digits) - i) % 3 == 0 do strings.write_byte(&b, ',')
		strings.write_rune(&b, c)
	}
	return strings.to_string(b)
}

@(private = "file")
seconds :: proc(s: f64) -> string {
	return fmt.tprintf("%.1f s", s)
}
