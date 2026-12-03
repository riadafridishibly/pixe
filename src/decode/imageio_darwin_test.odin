#+build darwin
package decode

import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"

// HEICs and JPEG 2000s encoded by ImageIO itself, so the tests need no
// fixture files.

foreign import imageio "system:ImageIO.framework"

@(private = "file", default_calling_convention = "c")
foreign imageio {
	CGImageDestinationCreateWithData :: proc(data: CF.MutableDataRef, type: CF.StringRef, count: c.size_t, options: CF.DictionaryRef) -> rawptr ---
	CGImageDestinationAddImage :: proc(dest: rawptr, image: CG.ImageRef, properties: CF.DictionaryRef) ---
	CGImageDestinationFinalize :: proc(dest: rawptr) -> bool ---

	kCGImageDestinationLossyCompressionQuality: CF.StringRef
}

// A w x h image of one straight-alpha RGBA color in `space` (a
// CGColorSpace name), encoded as `type` ("public.heic" or
// "public.jpeg-2000") with an EXIF orientation, which ImageIO only writes
// into HEICs.
@(private = "file")
encode :: proc(type: string, w, h: int, rgba: [4]u8, space: CF.StringRef, orientation: c.int) -> []u8 {
	px := make([]u8, w * h * 4, context.temp_allocator)
	a := u32(rgba[3])
	for i := 0; i < len(px); i += 4 {
		// The bitmap context takes premultiplied alpha.
		for k in 0 ..< 3 do px[i + k] = u8((u32(rgba[k]) * a + 127) / 255)
		px[i + 3] = rgba[3]
	}
	cs := CG.ColorSpaceCreateWithName(space)
	defer CG.ColorSpaceRelease(cs)
	info := CG.ImageAlphaInfo.PremultipliedLast if a < 255 else .NoneSkipLast
	ctx := CG.BitmapContextCreate(raw_data(px), c.size_t(w), c.size_t(h), 8, c.size_t(w * 4), cs, CG.BitmapInfo(info))
	defer CG.ContextRelease(ctx)
	img := CG.BitmapContextCreateImage(ctx)
	defer CG.ImageRelease(img)

	out := CF.DataCreateMutable(nil, 0)
	defer CF.Release(CF.TypeRef(out))
	uti := CF.StringCreateWithBytes(nil, raw_data(type), CF.Index(len(type)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
	defer CF.Release(CF.TypeRef(uti))
	dest := CGImageDestinationCreateWithData(out, uti, 1, nil)
	defer CF.Release(CF.TypeRef(dest))
	o := orientation
	quality := f64(1)
	on := CF.NumberCreate(nil, .IntType, &o)
	defer CF.Release(CF.TypeRef(on))
	qn := CF.NumberCreate(nil, .Float64Type, &quality)
	defer CF.Release(CF.TypeRef(qn))
	keys := [2]rawptr{rawptr(kCGImagePropertyOrientation), rawptr(kCGImageDestinationLossyCompressionQuality)}
	values := [2]rawptr{rawptr(on), rawptr(qn)}
	props := CF.DictionaryCreate(nil, &keys[0], &values[0], len(keys), &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
	defer CF.Release(CF.TypeRef(props))
	CGImageDestinationAddImage(dest, img, props)
	if !CGImageDestinationFinalize(dest) do return nil
	n := int(CF.DataGetLength(CF.DataRef(out)))
	data := make([]u8, n)
	copy(data, ([^]u8)(CF.DataGetBytePtr(CF.DataRef(out)))[:n])
	return data
}

@(private = "file")
close_to :: proc(t: ^testing.T, got, want: [4]u8, tolerance: int, loc := #caller_location) {
	for k in 0 ..< 4 {
		if abs(int(got[k]) - int(want[k])) > tolerance {
			testing.expectf(t, false, "got %v, want %v (±%d)", got, want, tolerance, loc = loc)
			return
		}
	}
}

@(private = "file")
decode_all :: proc(t: ^testing.T, img: ^Image) -> []u8 {
	px := make([]u8, img.w * img.h * 4, context.temp_allocator)
	err, detail := image_decode(img, px)
	defer delete(detail)
	testing.expect_value(t, err, Error.None)
	return px
}

@(test)
heic_full_size :: proc(t: ^testing.T) {
	data := encode("public.heic", 64, 48, {200, 100, 50, 255}, CG.ColorSpaceDisplayP3, 6)
	if !testing.expect(t, data != nil, "ImageIO couldn't encode a HEIC") do return
	testing.expect_value(t, sniff(data[:SNIFF_LEN]), Format.Heif)

	img, err, detail := imageio_open_data(data, .Heif)
	defer image_close(&img)
	defer delete(detail)
	if !testing.expect_value(t, err, Error.None) do return
	// As stored: the orientation is left to the caller.
	testing.expect_value(t, img.w, 64)
	testing.expect_value(t, img.h, 48)
	testing.expect_value(t, img.src_w, 64)
	testing.expect_value(t, img.orientation, 6)
	testing.expect(t, !img.alpha)
	// Display P3 stays Display P3: its profile goes on to color.lookup.
	testing.expect(t, len(img.icc) > 0)
	px := decode_all(t, &img)
	close_to(t, {px[0], px[1], px[2], px[3]}, {200, 100, 50, 255}, 3)
	n := len(px) - 4
	close_to(t, {px[n], px[n + 1], px[n + 2], px[n + 3]}, {200, 100, 50, 255}, 3)
}

@(test)
heic_scaled :: proc(t: ^testing.T) {
	data := encode("public.heic", 256, 128, {30, 160, 90, 255}, CG.ColorSpaceSRGB, 1)
	if !testing.expect(t, data != nil, "ImageIO couldn't encode a HEIC") do return
	{
		img, err, detail := imageio_open_data(data, .Heif, 64)
		defer image_close(&img)
		defer delete(detail)
		if !testing.expect_value(t, err, Error.None) do return
		testing.expect_value(t, img.w, 64)
		testing.expect_value(t, img.h, 32)
		testing.expect_value(t, img.src_w, 256)
		px := decode_all(t, &img)
		close_to(t, {px[0], px[1], px[2], px[3]}, {30, 160, 90, 255}, 3)
	}
	// By the short side; imageio_open_data took the first copy.
	data = encode("public.heic", 256, 128, {30, 160, 90, 255}, CG.ColorSpaceSRGB, 1)
	img, err, detail := imageio_open_data(data, .Heif, 64, by_short = true)
	defer image_close(&img)
	defer delete(detail)
	if !testing.expect_value(t, err, Error.None) do return
	testing.expect_value(t, img.w, 128)
	testing.expect_value(t, img.h, 64)
}

@(test)
jp2_alpha :: proc(t: ^testing.T) {
	data := encode("public.jpeg-2000", 16, 8, {240, 40, 20, 128}, CG.ColorSpaceSRGB, 1)
	if !testing.expect(t, data != nil, "ImageIO couldn't encode a JPEG 2000") do return
	testing.expect_value(t, sniff(data[:SNIFF_LEN]), Format.Jp2)

	// Through a file: the header pass and image_open agree.
	dir, _ := os.temp_directory(context.temp_allocator)
	path := fmt.tprintf("%s/pixe-imageio-test.jp2", dir)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	defer os.remove(path)
	delete(data)
	buf := make([]u8, 16 << 10)
	defer delete(buf)
	hdr, hok, io_error := image_header(path, buf)
	testing.expect(t, hok && !io_error)
	testing.expect_value(t, hdr, Header{16, 8, 1, 0})

	img, err, detail := image_open(path, 0)
	defer image_close(&img)
	defer delete(detail)
	if !testing.expect_value(t, err, Error.None) do return
	testing.expect_value(t, img.format, Format.Jp2)
	testing.expect(t, img.alpha)
	// Straight alpha, as the shader expects.
	px := decode_all(t, &img)
	close_to(t, {px[0], px[1], px[2], px[3]}, {240, 40, 20, 128}, 3)
}

@(test)
heic_damaged :: proc(t: ^testing.T) {
	data := encode("public.heic", 64, 48, {200, 100, 50, 255}, CG.ColorSpaceSRGB, 1)
	if !testing.expect(t, data != nil, "ImageIO couldn't encode a HEIC") do return
	defer delete(data)
	// Cut off at several points, open or decode fails: ImageIO itself
	// reports no error for a file cut short in the image data, and draws
	// nothing.
	for cut in ([]int{SNIFF_LEN, len(data) / 4, len(data) / 2, len(data) - 16}) {
		part := make([]u8, cut)
		copy(part, data[:cut])
		img, err, detail := imageio_open_data(part, .Heif)
		delete(detail)
		if err == .None {
			px := make([]u8, img.w * img.h * 4)
			// What a reused upload buffer might hold.
			for &b in px do b = 255
			err, detail = image_decode(&img, px)
			delete(detail)
			delete(px)
		}
		testing.expectf(t, err != .None, "a HEIC cut to %d of %d bytes decoded", cut, len(data))
		image_close(&img)
	}
	img, err, detail := imageio_open_data(nil, .Heif)
	testing.expect_value(t, err, Error.Empty)
	image_close(&img)
	delete(detail)
}

@(test)
cgbi_png :: proc(t: ^testing.T) {
	// Red, blue, then red at half alpha, stored as premultiplied BGRA.
	data := make_png(3, 1, 8, 6, {0, 0, 255, 255, 255, 0, 0, 255, 0, 0, 128, 128}, {cgbi = true})
	if !testing.expect_value(t, sniff(data[:SNIFF_LEN]), Format.Cgbi) do return
	{
		pimg, perr, pdetail := png_open_data(slice.clone(data))
		defer image_close(&pimg)
		defer delete(pdetail)
		testing.expect(t, perr != .None, "libpng opened a CgBI PNG")
	}

	img, err, detail := imageio_open_data(slice.clone(data), .Cgbi)
	defer image_close(&img)
	defer delete(detail)
	if !testing.expect_value(t, err, Error.None) do return
	testing.expect_value(t, img.w, 3)
	testing.expect_value(t, img.h, 1)
	px := decode_all(t, &img)
	close_to(t, {px[0], px[1], px[2], px[3]}, {255, 0, 0, 255}, 1)
	close_to(t, {px[4], px[5], px[6], px[7]}, {0, 0, 255, 255}, 1)
	close_to(t, {px[8], px[9], px[10], px[11]}, {255, 0, 0, 128}, 2)
}
