package library

import "core:time"

// The months of a list sorted by date, for the grid's month headers.

// Photos of one month that follow each other in the list.
Month :: struct {
	first, count: int, // positions
	year:         int,
	month:        time.Month,
}

// The month a date is in. It holds the dates start ..< end, in the unit of
// the date.
Month_Span :: struct {
	year:       int,
	month:      time.Month,
	start, end: i64,
}

// The month of a date in seconds since 1970 on the local clock.
month_span :: proc(seconds: i64) -> (s: Month_Span) {
	s.year, s.month, _ = time.date(time.unix(seconds, 0))
	start, _ := time.components_to_time(s.year, int(s.month), 1, 0, 0, 0)
	end, _ := time.components_to_time(s.year + int(s.month) / 12, int(s.month) % 12 + 1, 1, 0, 0, 0)
	s.start, s.end = time.to_unix_seconds(start), time.to_unix_seconds(end)
	return
}

// Splits a list sorted by date where the month changes. `dates` is by entry
// id, what the list was sorted by; nil for the modification times. `span`
// gives a date's month: it is called once per month, not per photo.
list_months :: proc(l: ^List, dates: []i64, span: proc(date: i64) -> Month_Span, out: ^[dynamic]Month) {
	clear(out)
	cur: Month_Span
	for id, p in l.order {
		d := l.entries[id].mtime if dates == nil else dates[id]
		if p == 0 || d < cur.start || d >= cur.end {
			cur = span(d)
			append(out, Month{first = p, year = cur.year, month = cur.month})
		}
		out[len(out) - 1].count += 1
	}
}
