package fuzzy

import "core:testing"

// Run with ./build.sh test.

@(private = "file")
check :: proc(t: ^testing.T, m: ^Matcher, s: string) -> int {
	v, ok := score(m, s)
	testing.expectf(t, ok, "%q should match %q", m.query[:], s)
	return v
}

// Ranks `better` above each of `worse`.
@(private = "file")
ranks :: proc(t: ^testing.T, query, better: string, worse: ..string) {
	m: Matcher
	defer destroy(&m)
	set_query(&m, query)
	top := check(t, &m, better)
	for w in worse {
		v := check(t, &m, w)
		testing.expectf(t, top > v, "%q: %q (%d) should beat %q (%d)", query, better, top, w, v)
	}
}

// From a library where the scattered matches used to come first.
@(test)
test_contiguous_beats_scattered :: proc(t: ^testing.T) {
	ranks(t, "terra", "/Volumes/T7S/Photos/OfficePhotos/TerracottaTales",
		"/Volumes/T7S/Backups/S23U/sdcard/sdcard/DCIM/Expert RAW",
		"/Volumes/T7S/Backups/Pixel5a/Pictures/Raw",
		"/Volumes/T7S/Photos/Wallpapers/Ghibli/Spirited Away",
		"pexels_terry_magallanes_2635038_52a6.jpg")
}

@(test)
test_exact_beats_spread :: proc(t: ^testing.T) {
	ranks(t, "img_1234", "IMG_1234.jpg", "IMG_1_2_3_4.jpg", "IMG_0001_2034.jpg")
	ranks(t, "fit", "Fit to window", "First image")
	ranks(t, "rot", "Rotate clockwise", "Reset develop settings")
}

@(test)
test_word_start_beats_middle :: proc(t: ^testing.T) {
	ranks(t, "raw", "Show RAW", "Toggle drawer")
	ranks(t, "copy", "Copy path", "photocopy.jpg")
}

@(test)
test_no_match :: proc(t: ^testing.T) {
	m: Matcher
	defer destroy(&m)
	set_query(&m, "terra")
	_, ok := score(&m, "tera")
	testing.expect(t, !ok)
	_, ok = score(&m, "arret")
	testing.expect(t, !ok)
}

@(test)
test_case_and_unicode :: proc(t: ^testing.T) {
	m: Matcher
	defer destroy(&m)
	set_query(&m, "été")
	check(t, &m, "Été 2024")
	set_query(&m, "ÉTÉ")
	check(t, &m, "été 2024")
	set_query(&m, "TERRA")
	check(t, &m, "terracotta")
}

@(test)
test_empty_query :: proc(t: ^testing.T) {
	m: Matcher
	defer destroy(&m)
	set_query(&m, "")
	v, ok := score(&m, "anything")
	testing.expect(t, ok && v == 0)
}

// Letters that lowercase to ASCII ones match an ASCII query.
@(test)
test_non_ascii_lowercases_to_ascii :: proc(t: ^testing.T) {
	m: Matcher
	defer destroy(&m)
	set_query(&m, "ist")
	check(t, &m, "İstanbul.jpg")
}
