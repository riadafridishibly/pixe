package feed

// Coarse layout of the thumbnail browser: a vertical list of blocks, each a
// section header or a row of thumbnails justified to the view width. Rows
// never span sections. Units are points, y down, 0 at the top of the content.
// Cells are indexed by position in the list's view order.
//
// The caller fills `sections` (one covering every position when grouping is
// off), then calls layout with each position's aspect ratio.

Params :: struct {
	width:          f32, // of the view
	row_height:     f32, // target; rows scale to fill the width
	max_row_height: f32, // cap for rows of few, narrow images; 0 = none
	gap:            f32, // between cells and between rows
	padding:        f32, // around the content
	header_height:  f32, // 0: sections get no header
	section_gap:    f32, // extra space above each section but the first
	top:            f32, // extra space above the content, under a bar drawn over it
}

Section :: struct {
	first, count: int,
	footer:       f32, // fixed height added below each cell of its rows, for a caption
}

Block_Kind :: enum u8 {
	Header,
	Row,
}

Block :: struct {
	kind:  Block_Kind,
	index: int, // section for a header, row for a row
	y, h:  f32,
}

Row :: struct {
	first, count: int,
	section:      int,
	y, h:         f32,
}

Rect :: struct {
	x, y, w, h: f32,
}

Feed :: struct {
	sections: [dynamic]Section,
	blocks:   [dynamic]Block,
	rows:     [dynamic]Row,
	cell_x:   [dynamic]f32, // by position
	cell_w:   [dynamic]f32,
	row_of:   [dynamic]i32,
	params:   Params,
	height:   f32, // of the whole content
}

MIN_ASPECT :: 0.1
MAX_ASPECT :: 10

destroy :: proc(f: ^Feed) {
	delete(f.sections)
	delete(f.blocks)
	delete(f.rows)
	delete(f.cell_x)
	delete(f.cell_w)
	delete(f.row_of)
	f^ = {}
}

// Width over height as laid out: unknown (0) counts as square, extremes are
// clamped and the cell crops the image.
cell_aspect :: proc(a: f32) -> f32 {
	return 1 if a <= 0 else clamp(a, MIN_ASPECT, MAX_ASPECT)
}

// Lays out len(aspects) positions over f.sections, which must cover them in
// order.
layout :: proc(f: ^Feed, p: Params, aspects: []f32) {
	n := len(aspects)
	f.params = p
	clear(&f.blocks)
	clear(&f.rows)
	resize(&f.cell_x, n)
	resize(&f.cell_w, n)
	resize(&f.row_of, n)
	avail := p.width - 2 * p.padding
	y := p.padding + p.top
	if avail <= 0 || p.row_height <= 0 {
		f.height = 2 * p.padding + p.top
		return
	}

	for s, si in f.sections {
		if si > 0 do y += p.section_gap
		if p.header_height > 0 {
			append(&f.blocks, Block{.Header, si, y, p.header_height})
			y += p.header_height + p.gap
		}
		end := s.first + s.count
		start := s.first
		for start < end {
			// Fill the row until the next image would overflow it.
			natural: f32
			k := start
			for k < end {
				w := p.row_height * cell_aspect(aspects[k])
				if k > start && natural + w + f32(k - start) * p.gap > avail do break
				natural += w
				k += 1
			}
			space := avail - f32(k - start - 1) * p.gap
			scale := space / natural
			if k == end do scale = min(scale, 1) // a section's last row isn't stretched
			h := p.row_height * scale
			if p.max_row_height > 0 do h = min(h, p.max_row_height)

			ri := len(f.rows)
			x := p.padding
			for i in start ..< k {
				w := h * cell_aspect(aspects[i])
				f.cell_x[i], f.cell_w[i], f.row_of[i] = x, w, i32(ri)
				x += w + p.gap
			}
			h += s.footer
			append(&f.rows, Row{start, k - start, si, y, h})
			append(&f.blocks, Block{.Row, ri, y, h})
			y += h + p.gap
			start = k
		}
	}
	f.height = (y - p.gap if len(f.blocks) > 0 else y) + p.padding
}

cell :: proc(f: ^Feed, pos: int) -> Rect {
	r := f.rows[f.row_of[pos]]
	return {f.cell_x[pos], r.y, f.cell_w[pos], r.h}
}

// Index of the first block whose bottom is at or below y; len(blocks) if none.
block_at :: proc(f: ^Feed, y: f32) -> int {
	lo, hi := 0, len(f.blocks)
	for lo < hi {
		mid := (lo + hi) / 2
		b := f.blocks[mid]
		if b.y + b.h < y do lo = mid + 1
		else do hi = mid
	}
	return lo
}

// Positions in rows that overlap [top, bottom]: first ..< end. Empty when no
// row does.
positions_in :: proc(f: ^Feed, top, bottom: f32) -> (first, end: int) {
	first, end = -1, -1
	for bi := block_at(f, top); bi < len(f.blocks) && f.blocks[bi].y <= bottom; bi += 1 {
		b := f.blocks[bi]
		if b.kind != .Row do continue
		r := f.rows[b.index]
		if first < 0 do first = r.first
		end = r.first + r.count
	}
	if first < 0 do return 0, 0
	return
}

// The position under (x, y), or -1 over a gap, a header or nothing.
hit :: proc(f: ^Feed, x, y: f32) -> int {
	bi := block_at(f, y)
	if bi >= len(f.blocks) do return -1
	b := f.blocks[bi]
	if b.kind != .Row || y < b.y do return -1
	r := f.rows[b.index]
	for i in r.first ..< r.first + r.count {
		if x >= f.cell_x[i] && x < f.cell_x[i] + f.cell_w[i] do return i
	}
	return -1
}

center_x :: proc(f: ^Feed, pos: int) -> f32 {
	return f.cell_x[pos] + f.cell_w[pos] / 2
}

// The cell in `row` whose center is nearest x.
closest_in_row :: proc(f: ^Feed, row: int, x: f32) -> int {
	r := f.rows[row]
	best, best_d := r.first, max(f32)
	for i in r.first ..< r.first + r.count {
		if d := abs(center_x(f, i) - x); d < best_d {
			best, best_d = i, d
		}
	}
	return best
}

// Moves `rows` rows down (negative: up) from pos, to the cell nearest x.
// Headers are skipped since they aren't rows. Stops at the first and last row.
step_rows :: proc(f: ^Feed, pos, rows: int, x: f32) -> int {
	if len(f.rows) == 0 do return pos
	target := clamp(int(f.row_of[pos]) + rows, 0, len(f.rows) - 1)
	return closest_in_row(f, target, x)
}

// About one view height down (dir > 0) or up from pos, nearest x.
page :: proc(f: ^Feed, pos, dir: int, view_h, x: f32) -> int {
	if len(f.rows) == 0 do return pos
	ri := int(f.row_of[pos])
	start := f.rows[ri].y
	for {
		next := ri + (1 if dir > 0 else -1)
		if next < 0 || next >= len(f.rows) do break
		ri = next
		if abs(f.rows[ri].y - start) >= view_h do break
	}
	return closest_in_row(f, ri, x)
}

// True when pos is in its section's first row.
in_first_row :: proc(f: ^Feed, pos: int) -> bool {
	r := f.rows[f.row_of[pos]]
	return r.first == f.sections[r.section].first
}
