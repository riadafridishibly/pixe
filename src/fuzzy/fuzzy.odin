package fuzzy

import "core:unicode"

// Fuzzy matching scored like fzf's default algorithm (v2, src/algo/algo.go):
// the query's characters must appear in the text in order, and of all the
// ways they can, the best scoring one counts. Each matched character scores,
// gaps between them cost, and matches at the start of a word, after a
// delimiter, at a camelCase hump or in a run of consecutive characters earn
// bonuses; the first character's bonus counts double. So a contiguous match
// at a word start beats the same letters scattered across a long path.
//
// Case-insensitive: the query and the text are lowercased.
//
//   m: fuzzy.Matcher
//   fuzzy.set_query(&m, "terra")
//   score, ok := fuzzy.score(&m, "TerracottaTales")
//   fuzzy.destroy(&m)

SCORE_MATCH :: 16
SCORE_GAP_START :: -3
SCORE_GAP_EXTENSION :: -1
BONUS_BOUNDARY :: SCORE_MATCH / 2 // a word character after a non-word one, like "_t"
BONUS_NON_WORD :: SCORE_MATCH / 2
BONUS_CAMEL :: BONUS_BOUNDARY + SCORE_GAP_EXTENSION // "aB", or a digit after a non-digit
BONUS_CONSECUTIVE :: -(SCORE_GAP_START + SCORE_GAP_EXTENSION)
BONUS_BOUNDARY_WHITE :: BONUS_BOUNDARY + 2 // at the start, or after whitespace
BONUS_BOUNDARY_DELIMITER :: BONUS_BOUNDARY + 1 // after / , : ; |
BONUS_FIRST_CHAR :: 2 // multiplier for the query's first character

// In fzf's order: classes above Non_Word are word characters.
@(private)
Class :: enum u8 {
	White,
	Non_Word,
	Delimiter,
	Lower,
	Upper,
	Letter,
	Number,
}

@(private)
NONE :: min(i32) / 2 // no alignment reaches this cell

Matcher :: struct {
	query: [dynamic]rune, // lowercased
	ascii: bool, // the query is ASCII: candidates are screened on bytes first
	// Per text, reused.
	text:  [dynamic]rune, // lowercased
	orig:  [dynamic]rune, // as written, for character classes
	first: [dynamic]int, // where each query character can first match, in order
	bonus: [dynamic]i16,
	h:     [2][dynamic]i32, // best score of the query so far ending at each position: previous and current row
	run:   [2][dynamic]i16, // length of the consecutive run ending there
}

set_query :: proc(m: ^Matcher, q: string) {
	clear(&m.query)
	m.ascii = true
	for r in q {
		append(&m.query, lower(r))
		if r >= 0x80 do m.ascii = false
	}
}

destroy :: proc(m: ^Matcher) {
	delete(m.query)
	delete(m.text)
	delete(m.orig)
	delete(m.first)
	delete(m.bonus)
	for i in 0 ..< 2 {
		delete(m.h[i])
		delete(m.run[i])
	}
	m^ = {}
}

// How well `s` matches the query, higher is better. ok is false when the
// query's characters don't all appear in `s` in order. An empty query
// matches everything with 0.
score :: proc(m: ^Matcher, s: string) -> (score: int, ok: bool) #no_bounds_check {
	q := m.query[:]
	if len(q) == 0 do return 0, true

	// The text as runes, lowercased, with the originals for their classes.
	// ASCII text, most names, skips decoding.
	ascii := true
	for i in 0 ..< len(s) do if s[i] >= 0x80 {
		ascii = false
		break
	}
	// Bytes only compare for ASCII text: other letters may lowercase to
	// ASCII ones, as "İ" does to "i".
	if ascii && m.ascii && !ascii_subsequence(s, q) do return 0, false
	clear(&m.orig)
	if ascii {
		resize(&m.text, len(s))
		for i in 0 ..< len(s) do m.text[i] = lower(rune(s[i]))
	} else {
		clear(&m.text)
		for r in s {
			append(&m.orig, r)
			append(&m.text, lower(r))
		}
	}
	t := m.text[:]
	n := len(t)
	orig :: proc(m: ^Matcher, s: string, ascii: bool, j: int) -> rune {
		return rune(s[j]) if ascii else m.orig[j]
	}

	// As in fzf, the matrix only spans from where the first query character
	// can first match to where the last one last does, and row i starts
	// where character i can first match.
	resize(&m.first, len(q))
	k := 0
	for j in 0 ..< n {
		if t[j] == q[k] {
			m.first[k] = j
			k += 1
			if k == len(q) do break
		}
	}
	if k < len(q) do return 0, false
	last := n - 1
	for t[last] != q[len(q) - 1] do last -= 1
	lo := m.first[0]
	w := last - lo + 1

	resize(&m.bonus, w)
	prev := Class.White if lo == 0 else class_of(orig(m, s, ascii, lo - 1))
	for j in 0 ..< w {
		c := class_of(orig(m, s, ascii, lo + j))
		m.bonus[j] = bonus_for(prev, c)
		prev = c
	}
	b := m.bonus[:]
	t = t[lo:last + 1]
	for i in 0 ..< 2 {
		resize(&m.h[i], w)
		resize(&m.run[i], w)
	}
	h0, h1 := m.h[0][:], m.h[1][:]
	r0, r1 := m.run[0][:], m.run[1][:]

	// First query character: a match starts a new alignment, with its bonus
	// doubled; elsewhere the best one so far carries over, less the gap.
	{
		left: i32 = NONE
		in_gap := false
		for j in 0 ..< w {
			if t[j] == q[0] {
				h0[j] = SCORE_MATCH + i32(b[j]) * BONUS_FIRST_CHAR
				r0[j] = 1
				in_gap = false
			} else {
				h0[j] = gap(left, in_gap)
				r0[j] = 0
				in_gap = true
			}
			left = h0[j]
		}
	}

	for i in 1 ..< len(q) {
		start := m.first[i] - lo
		for j in 0 ..< start {
			h1[j] = NONE
			r1[j] = 0
		}
		left: i32 = NONE
		in_gap := false
		for j in start ..< w {
			skip := gap(left, in_gap)
			take: i32 = NONE
			run: i16 = 0
			if t[j] == q[i] && h0[j - 1] != NONE {
				take = h0[j - 1] + SCORE_MATCH
				bonus := b[j]
				run = r0[j - 1] + 1
				if run > 1 {
					// A run carries the bonus it started with, unless this
					// character starts a word of its own.
					first := b[j - int(run) + 1]
					if bonus >= BONUS_BOUNDARY && bonus > first {
						run = 1
					} else {
						bonus = max(bonus, BONUS_CONSECUTIVE, first)
					}
				}
				if take + i32(bonus) < skip {
					take += i32(b[j])
					run = 0
				} else {
					take += i32(bonus)
				}
			}
			r1[j] = run
			in_gap = take < skip
			h1[j] = max(take, skip)
			left = h1[j]
		}
		h0, h1 = h1, h0
		r0, r1 = r1, r0
	}

	best: i32 = NONE
	for v in h0 do best = max(best, v)
	return int(best), best != NONE
}

// The score of carrying the best alignment to the left one character
// further without a match. Never below 0, as in fzf.
@(private)
gap :: #force_inline proc(left: i32, in_gap: bool) -> i32 {
	if left == NONE do return NONE
	return max(left + (SCORE_GAP_EXTENSION if in_gap else SCORE_GAP_START), 0)
}

// Whether the ASCII query appears in `s` in order, ignoring case. Bytes of
// other characters never equal an ASCII one, so this only rules out.
@(private)
ascii_subsequence :: proc(s: string, q: []rune) -> bool {
	k := 0
	for i := 0; i < len(s) && k < len(q); i += 1 {
		c := s[i]
		if 'A' <= c && c <= 'Z' do c += 'a' - 'A'
		if rune(c) == q[k] do k += 1
	}
	return k == len(q)
}

@(private)
lower :: #force_inline proc(r: rune) -> rune {
	if r < 0x80 {
		if 'A' <= r && r <= 'Z' do return r + ('a' - 'A')
		return r
	}
	return unicode.to_lower(r)
}

@(private)
class_of :: #force_inline proc(r: rune) -> Class {
	if r < 0x80 {
		switch r {
		case 'a' ..= 'z':
			return .Lower
		case 'A' ..= 'Z':
			return .Upper
		case '0' ..= '9':
			return .Number
		case ' ', '\t', '\n', '\r':
			return .White
		case '/', ',', ':', ';', '|':
			return .Delimiter
		}
		return .Non_Word
	}
	switch {
	case unicode.is_lower(r):
		return .Lower
	case unicode.is_upper(r):
		return .Upper
	case unicode.is_letter(r):
		return .Letter
	case unicode.is_digit(r):
		return .Number
	case unicode.is_white_space(r):
		return .White
	}
	return .Non_Word
}

@(private)
bonus_for :: #force_inline proc(prev, c: Class) -> i16 {
	if c > .Non_Word {
		#partial switch prev {
		case .White:
			return BONUS_BOUNDARY_WHITE
		case .Delimiter:
			return BONUS_BOUNDARY_DELIMITER
		case .Non_Word:
			return BONUS_BOUNDARY
		}
	}
	if prev == .Lower && c == .Upper || prev != .Number && c == .Number do return BONUS_CAMEL
	#partial switch c {
	case .Non_Word, .Delimiter:
		return BONUS_NON_WORD
	case .White:
		return BONUS_BOUNDARY_WHITE
	}
	return 0
}
