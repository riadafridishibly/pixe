package feed

import "core:testing"

// Run with ./build.sh test.

P :: Params {
	width      = 320, // 300 of room inside the padding
	row_height = 100,
	gap        = 0,
	padding    = 10,
}

@(test)
justified_rows :: proc(t: ^testing.T) {
	f: Feed
	defer destroy(&f)
	append(&f.sections, Section{first = 0, count = 5})
	// Two 1.5 (150 each) fill 300 exactly; 1, 1 is 200 and the next 1.5
	// would overflow, so that row stretches; the last row is not stretched.
	layout(&f, P, {1.5, 1.5, 1, 1, 1.5})
	testing.expect_value(t, len(f.rows), 3)
	testing.expect_value(t, f.rows[0].h, 100)
	testing.expect_value(t, f.rows[1].count, 2)
	testing.expect_value(t, f.rows[1].h, 150)
	testing.expect_value(t, cell(&f, 3), Rect{160, 110, 150, 150})
	testing.expect_value(t, f.rows[2].h, 100)
	testing.expect_value(t, f.cell_w[4], 150)
	testing.expect_value(t, f.height, 10 + 100 + 150 + 100 + 10)
}

@(test)
unknown_aspect_is_square :: proc(t: ^testing.T) {
	f: Feed
	defer destroy(&f)
	append(&f.sections, Section{first = 0, count = 3})
	layout(&f, P, {0, 0, 0})
	testing.expect_value(t, len(f.rows), 1)
	testing.expect_value(t, f.cell_w[2], 100)
}

@(test)
sections_break_rows :: proc(t: ^testing.T) {
	f: Feed
	defer destroy(&f)
	append(&f.sections, Section{first = 0, count = 1}, Section{first = 1, count = 2})
	p := P
	p.header_height = 20
	p.section_gap = 5
	layout(&f, p, {1, 1, 1})
	testing.expect_value(t, len(f.blocks), 4) // header, row, header, row
	testing.expect_value(t, f.blocks[0].kind, Block_Kind.Header)
	testing.expect_value(t, f.rows[0].count, 1)
	testing.expect_value(t, f.rows[1].first, 1)
	testing.expect_value(t, f.blocks[2].y, 10 + 20 + 100 + 5)
	testing.expect_value(t, f.rows[1].y, 10 + 20 + 100 + 5 + 20)
	testing.expect(t, in_first_row(&f, 2))
}

@(test)
hit_and_navigation :: proc(t: ^testing.T) {
	f: Feed
	defer destroy(&f)
	append(&f.sections, Section{first = 0, count = 3}, Section{first = 3, count = 3})
	p := P
	p.header_height = 20
	// Section 0: [0 1 2] in one row; section 1: [3 4 5].
	layout(&f, p, {1, 1, 1, 1, 1, 1})
	testing.expect_value(t, hit(&f, 15, 35), 0)
	testing.expect_value(t, hit(&f, 115, 35), 1)
	testing.expect_value(t, hit(&f, 15, 15), -1) // header
	testing.expect_value(t, hit(&f, 5, 35), -1) // padding
	// Down from the middle cell skips the next header and lands in the middle.
	testing.expect_value(t, step_rows(&f, 1, 1, center_x(&f, 1)), 4)
	testing.expect_value(t, step_rows(&f, 4, 5, center_x(&f, 4)), 4) // clamped to the last row
	first, end := positions_in(&f, 0, 40)
	testing.expect_value(t, first, 0)
	testing.expect_value(t, end, 3)
	first, end = positions_in(&f, 0, f.height)
	testing.expect_value(t, end, 6)
}

@(test)
page_moves_a_view :: proc(t: ^testing.T) {
	f: Feed
	defer destroy(&f)
	append(&f.sections, Section{first = 0, count = 30})
	aspects: [30]f32
	for &a in aspects do a = 3 // one per row, 100 high
	layout(&f, P, aspects[:])
	testing.expect_value(t, page(&f, 0, 1, 250, 0), 3)
	testing.expect_value(t, page(&f, 3, -1, 250, 0), 0)
	testing.expect_value(t, page(&f, 28, 1, 250, 0), 29)
}
