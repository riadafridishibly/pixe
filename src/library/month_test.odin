package library

import "core:testing"
import "core:time"

@(private = "file")
at :: proc(year, month, day: int, hour := 0, minute := 0, second := 0) -> i64 {
	t, _ := time.components_to_time(year, month, day, hour, minute, second)
	return time.to_unix_seconds(t)
}

@(test)
month_bounds :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, date: i64, year, month: int, loc := #caller_location) {
		s := month_span(date)
		testing.expect_value(t, s.year, year, loc)
		testing.expect_value(t, int(s.month), month, loc)
		testing.expect_value(t, s.start, at(year, month, 1), loc)
		testing.expect_value(t, s.end, at(year + month / 12, month % 12 + 1, 1), loc)
		testing.expect(t, date >= s.start && date < s.end, loc = loc)
	}
	expect(t, at(2026, 12, 31, 23, 59, 59), 2026, 12)
	expect(t, at(2027, 1, 1), 2027, 1)
	expect(t, at(2024, 2, 29, 12), 2024, 2)
	expect(t, at(1965, 7, 4), 1965, 7) // before 1970
}

@(test)
months_of_a_list :: proc(t: ^testing.T) {
	l: List
	list_init(&l)
	defer list_destroy(&l)
	d := list_add_dir(&l, "/photos")
	dates := []i64{at(2026, 11, 30, 23, 59, 59), at(2026, 12, 1), at(2025, 12, 5), at(2026, 12, 23), at(2025, 12, 4)}
	names := []string{"a", "b", "c", "d", "e"}
	for date, i in dates do list_add(&l, d, names[i], {mtime = date})
	list_sort(&l)

	months: [dynamic]Month
	defer delete(months)
	check :: proc(t: ^testing.T, got: []Month, want: []Month, loc := #caller_location) {
		testing.expect_value(t, len(got), len(want), loc)
		for m, i in want do if i < len(got) do testing.expect_value(t, got[i], m, loc)
	}
	want := []Month{{0, 2, 2026, .December}, {2, 1, 2026, .November}, {3, 2, 2025, .December}}
	list_arrange(&l, {.Taken, .None}, dates)
	list_months(&l, dates, month_span, &months)
	check(t, months[:], want)
	list_months(&l, nil, month_span, &months) // by mtime, the same here
	check(t, months[:], want)

	// The only photo of its month goes, and the month with it.
	list_remove(&l, 2)
	list_months(&l, dates, month_span, &months)
	check(t, months[:], {{0, 2, 2026, .December}, {2, 2, 2025, .December}})
}
