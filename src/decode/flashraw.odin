package decode

import "core:c"
import "core:os"
import "core:strings"

// Develops RAW sensor data with flashraw (third_party/flashraw, built by
// build.sh) into display-ready sRGB. Only the part of its C API that pixe
// uses is bound here; the struct layouts follow flashraw.h at the pinned
// version, so check them against the header when updating it.

// The system libraries are what `cargo rustc -- --print native-static-libs`
// lists; only the macOS set has been tried.
when ODIN_OS == .Darwin {
	foreign import flashraw {"../../build/cargo/release/libpixe_flashraw.a", "system:iconv", "system:System"}
} else when ODIN_OS == .Windows {
	foreign import flashraw {"../../build/cargo/release/pixe_flashraw.lib", "system:kernel32.lib", "system:advapi32.lib", "system:ntdll.lib", "system:userenv.lib", "system:ws2_32.lib", "system:dbghelp.lib"}
} else {
	foreign import flashraw {"../../build/cargo/release/libpixe_flashraw.a", "system:gcc_s", "system:util", "system:rt", "system:pthread", "system:m", "system:dl", "system:c"}
}

@(private)
Fr_Rect :: struct {
	x, y, width, height: u32,
}

// flashraw_decode_options, size-versioned: flashraw_decode_options_init sets
// `size` and the defaults. It writes the whole C struct, so a field missing at
// the end here is a write past the end of ours.
@(private)
Fr_Decode_Options :: struct {
	size:                      u32,
	backend:                   i32,
	output:                    i32,
	demosaic:                  i32,
	corruption_policy:         i32,
	threads:                   u32,
	crop:                      i32,
	apply_opcodes:             i32,
	use_region:                i32,
	region:                    Fr_Rect,
	max_dimension:             u32,
	max_samples:               u64,
	exposure:                  f32,
	black_point:               f32,
	white_point:               f32,
	preview_fallback:          i32,
	color_space:               i32,
	intent:                    i32,
	black_point_compensation:  i32,
	highlights:                i32,
	output_profile:            [^]u8,
	output_profile_len:        c.size_t,
	white_balance:             i32,
	chromatic_aberration:      i32,
	camera_profile:            [^]u8,
	camera_profile_len:        c.size_t,
	camera_profile_embedded:   i32,
	noise_reduction:           i32,
	white_balance_multipliers: [3]f32,
	cancel:                    rawptr,
	luma_noise_reduction:      f32,
	chroma_noise_reduction:    f32,
	tone:                      i32,
	reserved2:                 u32,
	apply_gain_table_map:      i32,
	reserved3:                 u32,
	lens_correction:           u32,
	lens_crop:                 i32,
	lens_resampling:           i32,
	lens_distortion_strength:  f32,
	lens_aberration_strength:  f32,
	lens_vignetting_strength:  f32,
	allow_software_gpu:        u32,
	lens_policy:               i32,
	max_output_pixels:         u64,
	max_memory:                u64,
}

@(private) FR_OK :: 0
@(private) FR_ERROR_OUT_OF_MEMORY :: 7
@(private) FR_ERROR_LIMIT_EXCEEDED :: 8
@(private) FR_ERROR_IO :: 11
@(private) FR_OUTPUT_RGBA8 :: 4

@(private, default_calling_convention = "c")
foreign flashraw {
	flashraw_version :: proc() -> cstring ---
	flashraw_open_memory :: proc(data: [^]u8, len: c.size_t, opts: rawptr, out: ^rawptr) -> i32 ---
	flashraw_file_free :: proc(f: rawptr) ---
	flashraw_decode_options_init :: proc(opts: ^Fr_Decode_Options) -> i32 ---
	flashraw_decode :: proc(file: rawptr, opts: ^Fr_Decode_Options, out: ^rawptr) -> i32 ---
	flashraw_frame_free :: proc(f: rawptr) ---
	flashraw_frame_width :: proc(f: rawptr) -> u32 ---
	flashraw_frame_height :: proc(f: rawptr) -> u32 ---
	flashraw_frame_data :: proc(f: rawptr) -> rawptr ---
	flashraw_frame_data_len :: proc(f: rawptr) -> c.size_t ---
	flashraw_last_error_message :: proc() -> cstring ---
}

// A developed RAW image: sRGB RGBA8, rows of w*4 bytes, already turned
// upright (EXIF orientation 1). The pixels belong to flashraw.
Developed :: struct {
	frame:  rawptr,
	w, h:   int,
	pixels: []u8,
}

// flashraw_white_balance.
White_Balance :: enum i32 {
	As_Shot  = 0,
	Auto     = 1,
	Daylight = 2,
}

// flashraw_highlights.
Highlights :: enum i32 {
	Clip        = 0,
	Neutral     = 1,
	Blend       = 2,
	Reconstruct = 3,
}

// Changes to a develop for viewing. The zero value is flashraw's defaults.
Adjustments :: struct {
	exposure:      f32, // EV, on top of the camera's baseline
	white_balance: White_Balance,
	highlights:    Highlights,
}

// Demosaics and color-converts a RAW file's sensor data with flashraw's
// defaults (as-shot white balance, its standard tone curve, or the gain table
// map and tone curve of a DNG that has them) changed by
// `adjust`, cropped to the camera's default crop. Uses all cores. Fails with
// .Too_Large when the longer side would exceed `limit_px` (0 = no limit).
// `detail` is as for jpeg_open.
raw_develop :: proc(path: string, limit_px := 0, adjust := Adjustments{}) -> (d: Developed, err: Error, detail: string) {
	// Read rather than memory-mapped (flashraw_open_path), so a file on a
	// drive that goes away is a read error instead of a crash.
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil do return {}, .Read, strings.clone(os.error_string(rerr))
	defer delete(data)
	if len(data) == 0 do return {}, .Empty, ""

	file: rawptr
	if st := flashraw_open_memory(raw_data(data), c.size_t(len(data)), nil, &file); st != FR_OK {
		return {}, fr_error(st), fr_detail()
	}
	// The frame doesn't refer to the file or its bytes once decoded.
	defer flashraw_file_free(file)

	o: Fr_Decode_Options
	flashraw_decode_options_init(&o)
	o.output = FR_OUTPUT_RGBA8
	o.max_dimension = u32(limit_px)
	o.exposure = adjust.exposure
	o.white_balance = i32(adjust.white_balance)
	o.highlights = i32(adjust.highlights)
	frame: rawptr
	if st := flashraw_decode(file, &o, &frame); st != FR_OK {
		return {}, fr_error(st), fr_detail()
	}
	d = {frame = frame, w = int(flashraw_frame_width(frame)), h = int(flashraw_frame_height(frame))}
	n := int(flashraw_frame_data_len(frame))
	if d.w <= 0 || d.h <= 0 || n < d.w * d.h * 4 {
		developed_free(&d)
		return {}, .Decode, strings.clone("flashraw returned an empty frame")
	}
	d.pixels = ([^]u8)(flashraw_frame_data(frame))[:n]
	return d, .None, ""
}

developed_free :: proc(d: ^Developed) {
	if d.frame != nil do flashraw_frame_free(d.frame)
	d^ = {}
}

// flashraw's version string, e.g. "0.7.1".
raw_library_version :: proc() -> string {
	return string(flashraw_version())
}

@(private)
fr_error :: proc(st: i32) -> Error {
	switch st {
	case FR_ERROR_IO:
		return .Read
	case FR_ERROR_LIMIT_EXCEEDED, FR_ERROR_OUT_OF_MEMORY:
		return .Too_Large
	}
	return .Decode
}

// The calling thread's last flashraw error message, cloned.
@(private)
fr_detail :: proc() -> string {
	msg := flashraw_last_error_message()
	return strings.clone_from_cstring(msg) if msg != nil else ""
}
