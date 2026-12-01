package main

import "core:fmt"
import "core:math"
import "core:strings"
import "library"
import "ui"

// What the window shows while the library is being scanned (or when the scan
// found nothing): counts, the folder being read, and the latest folders that
// had images, in the spirit of ncdu/gdu.

SCAN_SCREEN_DELAY :: 0.15 // seconds; quick scans go straight to the first image

// Lays out the screen into `t`; w, h are the window size in pixels and
// scale is pixels per point.
layout_scan_screen :: proc(t: ^ui.Text, p: library.Progress, w, h, scale: f32) {
	pt :: proc(v, scale: f32) -> f32 {return math.round(v * scale)}
	margin := pt(40, scale)
	x, y := margin, margin
	right := w - margin
	inner := right - x
	// Writes a line at y and moves y below it, plus `after` points.
	line :: proc(t: ^ui.Text, x: f32, y: ^f32, s: string, size: f32, color: ui.Color, after, scale: f32) {
		ui.text(t, x, y^, s, size, color)
		y^ += ui.line_height(t, size) + pt(after, scale)
	}

	if p.done {
		line(t, x, &y, "No JPEG images found", pt(28, scale), ui.FG, 14, scale)
		line(t, x, &y, fmt.tprintf("Looked through %s folders and %s files in %s.",
			thousands(p.dirs), thousands(p.files), seconds(p.seconds)), pt(16, scale), ui.DIM, 6, scale)
		for e in p.remote_errors do line(t, x, &y, ui.fit_left(t, e, pt(15, scale), inner), pt(15, scale), ui.WARN, 6, scale)
		line(t, x, &y, "Press Q to quit.", pt(16, scale), ui.DIM, 0, scale)
		return
	}

	title := pt(28, scale)
	ui.text(t, right, y + (ui.line_height(t, title) - ui.line_height(t, pt(16, scale))) / 2,
		seconds(p.seconds), pt(16, scale), ui.DIM, .Right)
	line(t, x, &y, "Sorting" if p.sorting else "Scanning", title, ui.FG, 12, scale)

	// Indeterminate bar: a segment sweeping back and forth.
	bar_h := pt(3, scale)
	ui.rect(t, x, y, right, y + bar_h, ui.TRACK)
	seg := inner * 0.25
	phase := f32(p.seconds * 0.8)
	f := phase - math.floor(phase)
	f = f * 2 if f < 0.5 else 2 - f * 2
	f = f * f * (3 - 2 * f)
	sx := x + (inner - seg) * f
	ui.rect(t, sx, y, sx + seg, y + bar_h, ui.ACCENT)
	y += bar_h + pt(18, scale)

	line(t, x, &y, fmt.tprintf("%s images  ·  %s folders  ·  %s files",
		thousands(p.images), thousands(p.dirs), thousands(p.files)), pt(17, scale), ui.FG, 6, scale)
	if p.errors > 0 {
		line(t, x, &y, fmt.tprintf("%s %s could not be read", thousands(p.errors), "folder" if p.errors == 1 else "folders"), pt(15, scale), ui.WARN, 6, scale)
	}
	for e in p.remote_errors do line(t, x, &y, ui.fit_left(t, e, pt(15, scale), inner), pt(15, scale), ui.WARN, 6, scale)
	size := pt(15, scale)
	line(t, x, &y, ui.fit_left(t, p.current, size, inner), size, ui.DIM, 28, scale)

	if p.nrecent == 0 do return
	line(t, x, &y, "Folders with images", pt(14, scale), ui.DIM, 8, scale)
	row := ui.line_height(t, size) + pt(6, scale)
	count_w := ui.width(t, "0000000", size)
	gap := pt(16, scale)
	for i := p.nrecent - 1; i >= 0 && y + row <= h - margin; i -= 1 {
		r := p.recent[i]
		ui.text(t, x + count_w, y, thousands(r.images), size, ui.FG, .Right)
		ui.text(t, x + count_w + gap, y, ui.fit_left(t, r.path, size, inner - count_w - gap), size, ui.DIM)
		y += row
	}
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
