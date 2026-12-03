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
	testing.expect(t, !l.emptied[d])
	e := list_add_dir(&l, "/photos/old")
	list_add(&l, e, "z.jpg", {})
	list_sort(&l)
	list_remove(&l, 3)
	testing.expect(t, l.emptied[e])
	testing.expect(t, !l.emptied[d])
}
