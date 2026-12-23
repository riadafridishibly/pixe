package decode

import "core:c"
import "core:os"
import "core:slice"
import "core:strings"

// WebP through libwebp. Still images decode with WebPDecode, which also
// scales for thumbnails: no faster than a full decode, but it needs no
// full-size buffer. Animations go through WebPAnimDecoder (libwebpdemux),
// which composites each frame onto the canvas itself. The ICC profile and the
// EXIF come from our own walks over the RIFF chunks.

foreign import webp {"system:webp", "system:webpdemux"}

// From decode.h and demux.h (libwebp 1.6.0). The *Internal entry points
// check these against the library's own.
@(private = "file") WEBP_DECODER_ABI_VERSION :: 0x0210
@(private = "file") WEBP_DEMUX_ABI_VERSION :: 0x0107
@(private = "file") MODE_RGBA :: 1 // straight alpha
@(private) VP8_STATUS_OK :: 0
@(private) VP8_STATUS_NOT_ENOUGH_DATA :: 7

// libwebp starts a thread per decode for lossy filtering, which costs more
// than it saves on small images.
@(private = "file")
WEBP_THREADS_PX :: 1 << 20

// The structs mirror libwebp's; webp_test checks their sizes.
@(private)
Webp_Features :: struct {
	width, height: c.int,
	has_alpha:     c.int,
	has_animation: c.int,
	format:        c.int, // 0 mixed, 1 lossy, 2 lossless
	pad:           [5]u32,
}

@(private)
Webp_Dec_Buffer :: struct {
	colorspace:         c.int,
	width, height:      c.int,
	is_external_memory: c.int,
	// The RGBA arm of a union whose YUVA arm is 80 bytes.
	rgba:               [^]u8,
	stride:             c.int,
	size:               c.size_t,
	_:                  [56]u8,
	pad:                [4]u32,
	private_memory:     rawptr,
}

@(private)
Webp_Decoder_Options :: struct {
	bypass_filtering, no_fancy_upsampling:   c.int,
	use_cropping:                            c.int,
	crop_left, crop_top:                     c.int,
	crop_width, crop_height:                 c.int,
	use_scaling:                             c.int,
	scaled_width, scaled_height:             c.int,
	use_threads:                             c.int,
	dithering_strength, flip:                c.int,
	alpha_dithering_strength:                c.int,
	pad:                                     [5]u32,
}

@(private)
Webp_Decoder_Config :: struct {
	input:   Webp_Features,
	output:  Webp_Dec_Buffer,
	options: Webp_Decoder_Options,
}

@(private)
Webp_Data :: struct {
	bytes: [^]u8,
	size:  c.size_t,
}

@(private)
Webp_Anim_Decoder_Options :: struct {
	color_mode:  c.int,
	use_threads: c.int,
	padding:     [7]u32,
}

@(private)
Webp_Anim_Info :: struct {
	canvas_width, canvas_height: u32,
	loop_count, bgcolor:         u32,
	frame_count:                 u32,
	pad:                         [4]u32,
}

@(private, default_calling_convention = "c")
foreign webp {
	WebPGetFeaturesInternal :: proc(data: [^]u8, size: c.size_t, features: ^Webp_Features, version: c.int) -> c.int ---
	WebPInitDecoderConfigInternal :: proc(config: ^Webp_Decoder_Config, version: c.int) -> c.int ---
	WebPDecode :: proc(data: [^]u8, size: c.size_t, config: ^Webp_Decoder_Config) -> c.int ---
	WebPAnimDecoderOptionsInitInternal :: proc(opts: ^Webp_Anim_Decoder_Options, version: c.int) -> c.int ---
	WebPAnimDecoderNewInternal :: proc(data: ^Webp_Data, opts: ^Webp_Anim_Decoder_Options, version: c.int) -> rawptr ---
	WebPAnimDecoderGetInfo :: proc(dec: rawptr, info: ^Webp_Anim_Info) -> c.int ---
	WebPAnimDecoderGetNext :: proc(dec: rawptr, buf: ^[^]u8, timestamp: ^c.int) -> c.int ---
	WebPAnimDecoderReset :: proc(dec: rawptr) ---
	WebPAnimDecoderDelete :: proc(dec: rawptr) ---
}

@(private)
webp_features :: proc(data: []u8) -> (f: Webp_Features, status: c.int) {
	status = WebPGetFeaturesInternal(raw_data(data), c.size_t(len(data)), &f, WEBP_DECODER_ABI_VERSION)
	return
}

// Size from the file's first bytes, with orientation 1. libwebp reads the
// size of an extended file from its VP8X chunk, even when the image data
// starts past the end of `data`.
@(private)
webp_header :: proc(data: []u8) -> (hdr: Header, ok: bool) {
	f, s := webp_features(data)
	hdr = {int(f.width), int(f.height), 1, 0}
	return hdr, (s == VP8_STATUS_OK || s == VP8_STATUS_NOT_ENOUGH_DATA) && hdr.w > 0 && hdr.h > 0
}

// Size, orientation and date taken of the WebP in `f`, read through `buf`.
@(private)
webp_header_at :: proc(f: ^os.File, buf: []u8) -> (hdr: Header, ok: bool, io_error: bool) {
	n, err := os.read_at(f, buf, 0)
	if n <= 0 && err != nil && err != .EOF do return {}, false, true
	head := buf[:max(n, 0)]
	hdr, ok = webp_header(head)
	if !ok do return
	src := Tiff_Source{data = head, f = f}
	at, size, found := webp_exif_block(&src)
	if !found do return hdr, ok, src.failed
	n, err = os.read_at(f, buf[:min(size, len(buf))], i64(at))
	if err != nil && err != .EOF do return hdr, ok, true
	tiff := buf[:max(n, 0)]
	hdr.orientation = tiff_orientation(tiff)
	src = {data = tiff, f = f, base = i64(at)}
	e, _ := exif_parse(&src)
	hdr.taken = exif_seconds(&e)
	return hdr, ok, src.failed
}

// Opens WebP bytes, which the Image takes over (context.allocator), sized
// as png_open_data does. An animation opens for its first frame. With
// `exif`, also reads the camera details.
webp_open_data :: proc(data: []u8, max_px := 0, limit_px := 0, by_short := false, exif := false) -> (img: Image, err: Error, detail: string) {
	if len(data) == 0 {
		delete(data)
		return {}, .Empty, ""
	}
	img = Image{format = .Webp, data = data, orientation = 1}
	f, s := webp_features(data)
	if s != VP8_STATUS_OK || f.width <= 0 || f.height <= 0 {
		image_close(&img)
		return {}, .Header, webp_status(s)
	}
	img.src_w, img.src_h = int(f.width), int(f.height)
	if img.src_w * img.src_h > MAX_PIXELS {
		image_close(&img)
		return {}, .Too_Large, ""
	}
	img.w, img.h = fit_size(img.src_w, img.src_h, max_px, limit_px, by_short)
	img.alpha = f.has_alpha != 0
	if icc := webp_icc(data); icc != nil do img.icc = slice.clone(icc)
	if at, size, ok := webp_exif_block(&Tiff_Source{data = data}); ok {
		tiff := data[at:min(at + size, len(data))]
		img.orientation = tiff_orientation(tiff)
		if exif do img.exif, img.has_exif = exif_parse(&Tiff_Source{data = tiff})
	}
	return img, .None, ""
}

@(private)
webp_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	cfg: Webp_Decoder_Config
	if WebPInitDecoderConfigInternal(&cfg, WEBP_DECODER_ABI_VERSION) == 0 {
		return .Decode, strings.clone("libwebp version mismatch")
	}
	if s := WebPGetFeaturesInternal(raw_data(img.data), c.size_t(len(img.data)), &cfg.input, WEBP_DECODER_ABI_VERSION); s != VP8_STATUS_OK {
		return .Decode, webp_status(s)
	}
	if cfg.input.has_animation != 0 do return webp_first_frame(img, dst)
	if img.w != img.src_w || img.h != img.src_h {
		cfg.options.use_scaling = 1
		cfg.options.scaled_width, cfg.options.scaled_height = c.int(img.w), c.int(img.h)
	}
	cfg.options.use_threads = c.int(img.src_w * img.src_h >= WEBP_THREADS_PX)
	cfg.output.colorspace = MODE_RGBA
	cfg.output.is_external_memory = 1
	cfg.output.rgba = raw_data(dst)
	cfg.output.stride = c.int(img.w * 4)
	cfg.output.size = c.size_t(img.w * img.h * 4)
	if s := WebPDecode(raw_data(img.data), c.size_t(len(img.data)), &cfg); s != VP8_STATUS_OK {
		return .Decode, webp_status(s)
	}
	return .None, ""
}

@(private = "file")
webp_first_frame :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	a, ok := webp_anim_open(img.data)
	if !ok do return .Decode, ""
	defer webp_anim_close(&a)
	if a.w != img.src_w || a.h != img.src_h do return .Decode, ""
	buf: [^]u8
	ts: c.int
	if WebPAnimDecoderGetNext(a.dec, &buf, &ts) == 0 do return .Decode, ""
	full := buf[:a.w * a.h * 4]
	if img.w == img.src_w && img.h == img.src_h {
		copy(dst, full)
	} else if !resize_srgb(full, img.src_w, img.src_h, dst, img.w, img.h) {
		return .Decode, strings.clone("couldn't shrink the image")
	}
	return .None, ""
}

// Whether the WebP at `path` is an animation, from its first bytes, which
// hold the VP8X chunk's flag; false if it can't be read.
webp_file_animated :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	head: [64]u8
	n, _ := os.read_at(f, head[:], 0)
	features, _ := webp_features(head[:max(n, 0)])
	return features.has_animation != 0
}

// An animation's decoder and canvas, which libwebp owns.
@(private)
Webp_Anim :: struct {
	dec:    rawptr,
	w, h:   int,
	frames: int, // in the file
	time:   int, // when the last frame drawn ends, in ms from the start
}

// Opens `data`, which must outlive the decoder. libwebp allocates the
// canvas here, so check the size first.
@(private)
webp_anim_open :: proc(data: []u8, threads := false) -> (a: Webp_Anim, ok: bool) {
	opts: Webp_Anim_Decoder_Options
	if WebPAnimDecoderOptionsInitInternal(&opts, WEBP_DEMUX_ABI_VERSION) == 0 do return
	opts.color_mode = MODE_RGBA
	opts.use_threads = c.int(threads)
	wd := Webp_Data{raw_data(data), c.size_t(len(data))}
	a.dec = WebPAnimDecoderNewInternal(&wd, &opts, WEBP_DEMUX_ABI_VERSION)
	if a.dec == nil do return
	info: Webp_Anim_Info
	if WebPAnimDecoderGetInfo(a.dec, &info) == 0 || info.canvas_width == 0 || info.canvas_height == 0 {
		webp_anim_close(&a)
		return
	}
	a.w, a.h, a.frames = int(info.canvas_width), int(info.canvas_height), int(info.frame_count)
	return a, true
}

@(private)
webp_anim_close :: proc(a: ^Webp_Anim) {
	if a.dec != nil do WebPAnimDecoderDelete(a.dec)
	a^ = {}
}

// Copies the next frame, composited, into `canvas` (w*h*4 bytes). False
// after the last frame or on damaged data.
@(private)
webp_anim_next :: proc(a: ^Webp_Anim, canvas: []u8) -> (delay_ms: int, ok: bool) {
	buf: [^]u8
	ts: c.int
	if WebPAnimDecoderGetNext(a.dec, &buf, &ts) == 0 do return
	copy(canvas[:a.w * a.h * 4], buf[:a.w * a.h * 4])
	delay_ms = max(0, int(ts) - a.time)
	a.time = int(ts)
	return delay_ms, true
}

@(private)
webp_anim_rewind :: proc(a: ^Webp_Anim) {
	WebPAnimDecoderReset(a.dec)
	a.time = 0
}

// The ICCP chunk's contents, within `data`; nil if there is none. It comes
// before the image data, so the walk stops there.
@(private)
webp_icc :: proc(data: []u8) -> []u8 {
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WEBP" do return nil
	i := 12
	for len(data) - i >= 8 {
		n := int(u32(data[i + 4]) | u32(data[i + 5]) << 8 | u32(data[i + 6]) << 16 | u32(data[i + 7]) << 24)
		if n > len(data) - i - 8 do return nil
		switch string(data[i:i + 4]) {
		case "ICCP":
			if n == 0 do return nil
			return data[i + 8:][:n]
		case "VP8 ", "VP8L", "ANIM", "ANMF":
			return nil
		}
		i += 8 + n + (n & 1) // chunks are padded to an even size
	}
	return nil
}

@(private)
VP8X_EXIF :: 0x08 // the flag for an EXIF chunk

// Where the TIFF block of the EXIF chunk is. The chunk comes after the image
// data, so the walk goes over the whole file, but only when VP8X says there
// is one.
@(private)
webp_exif_block :: proc(s: ^Tiff_Source) -> (at, size: int, ok: bool) {
	vp8x: [9]u8
	src_read(s, 12, vp8x[:]) or_return
	if string(vp8x[:4]) != "VP8X" || vp8x[8] & VP8X_EXIF == 0 do return
	at = 12
	for {
		head: [8]u8
		src_read(s, at, head[:]) or_return
		size = int(u32(head[4]) | u32(head[5]) << 8 | u32(head[6]) << 16 | u32(head[7]) << 24)
		at += 8
		if string(head[:4]) == "EXIF" do break
		// The zeros of an unfinished download would read as empty chunks.
		if string(head[:4]) == "\x00\x00\x00\x00" do return
		at += size + (size & 1)
	}
	// Some writers keep the header a JPEG's Exif segment has.
	prefix: [6]u8
	if size >= 6 && src_read(s, at, prefix[:]) && string(prefix[:]) == "Exif\x00\x00" {
		at += 6
		size -= 6
	}
	return at, size, true
}

@(private = "file")
webp_status :: proc(s: c.int) -> string {
	switch s {
	case 1:
		return strings.clone("out of memory")
	case 2:
		// Also what a libwebp with another ABI version returns.
		return strings.clone("invalid parameter, or a libwebp version pixe wasn't built for")
	case 3:
		return strings.clone("bitstream error")
	case 4:
		return strings.clone("unsupported feature")
	case VP8_STATUS_NOT_ENOUGH_DATA:
		return strings.clone("the file is cut short")
	}
	return ""
}
