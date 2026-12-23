package library

import "core:testing"

@(test)
remove_keeps_ids :: proc(t: ^testing.T) {
	l: List
	list_init(&l)
	defer list_destroy(&l)
	d := list_add_dir(&l, "/photos")
	for name in ([]string{"c.jpg", "a.jpg", "b.jpg"}) do list_add(&l, d, name, {})
	list_sort(&l) // a b c: ids 1 2 0
	list_remove(&l, 1)
	testing.expect_value(t, list_len(&l), 2)
	testing.expect_value(t, l.order[0], 1)
	testing.expect_value(t, l.order[1], 0)
	testing.expect_value(t, l.pos[0], 1)
	testing.expect_value(t, l.pos[1], 0)
	testing.expect_value(t, l.pos[2], REMOVED)
	testing.expect_value(t, l.entries[2].name, "b.jpg")
	testing.expect_value(t, l.counts[d], 2)
	e := list_add_dir(&l, "/photos/old")
	list_add(&l, e, "z.jpg", {})
	list_sort(&l) // b.jpg stays out
	testing.expect_value(t, list_len(&l), 3)
	testing.expect_value(t, l.pos[2], REMOVED)
	list_remove(&l, 2)
	testing.expect_value(t, l.counts[e], 0)
	testing.expect_value(t, l.counts[d], 2)
}

@(private = "file")
expect_order :: proc(t: ^testing.T, l: ^List, want: []u32, loc := #caller_location) {
	testing.expect_value(t, len(l.order), len(want), loc)
	for id, p in want {
		testing.expect_value(t, l.order[p], id, loc)
		testing.expect_value(t, l.pos[id], u32(p), loc)
	}
}

@(test)
arrange_by_date :: proc(t: ^testing.T) {
	l: List
	list_init(&l)
	defer list_destroy(&l)
	b := list_add_dir(&l, "/photos/b")
	a := list_add_dir(&l, "/photos/a")
	list_add(&l, b, "2.jpg", {}) // 0
	list_add(&l, b, "1.jpg", {}) // 1
	list_add(&l, a, "2.jpg", {}) // 2
	list_add(&l, a, "1.jpg", {}) // 3
	list_add(&l, a, "3.jpg", {}) // 4
	dates := []i64{50, 10, 30, 30, 90}
	list_sort(&l)
	expect_order(t, &l, {3, 2, 4, 1, 0})
	list_arrange(&l, {.Taken, .None}, dates) // newest first, equal dates by path
	expect_order(t, &l, {4, 0, 3, 2, 1})
	list_arrange(&l, {.Taken, .Folder}, dates)
	expect_order(t, &l, {4, 3, 2, 0, 1})

	// A removed entry stays out of every order.
	list_arrange(&l, {.Taken, .None}, dates)
	list_remove(&l, 0)
	list_arrange(&l, {.Modified, .Folder}, dates)
	expect_order(t, &l, {3, 2, 0, 1})
	list_arrange(&l, {})
	expect_order(t, &l, {3, 2, 1, 0})
	testing.expect_value(t, l.pos[4], REMOVED)
	testing.expect_value(t, l.counts[a], 2)
}
