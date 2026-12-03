#+build darwin
package decode

import "core:c"
import "core:strings"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"

// HEIC/HEIF, JPEG 2000 and Apple's CgBI PNGs through ImageIO, which
// decodes iPhone HEICs about 5x faster than libheif (#38). Pixels come out
// in the image's own color space, with its ICC profile handed on, so they go
// through color.lookup like a JPEG's; an image in a space without a usable
// profile (gray, CMYK, HDR transfer functions) is drawn in sRGB instead.
// ImageIO's scaled decode makes images that are larger than needed.
// Orientation is left to the caller, so thumbnails and full size agree.

foreign import imageio "system:ImageIO.framework"

@(private = "file")
Image_Source :: distinct rawptr // CGImageSourceRef

@(private, default_calling_convention = "c")
foreign imageio {
	CGImageSourceCreateWithData :: proc(data: CF.DataRef, options: CF.DictionaryRef) -> Image_Source ---
	CGImageSourceCreateWithURL :: proc(url: CF.URLRef, options: CF.DictionaryRef) -> Image_Source ---
	CGImageSourceCopyPropertiesAtIndex :: proc(src: Image_Source, index: c.size_t, options: CF.DictionaryRef) -> CF.DictionaryRef ---
	CGImageSourceCreateImageAtIndex :: proc(src: Image_Source, index: c.size_t, options: CF.DictionaryRef) -> CG.ImageRef ---
	CGImageSourceCreateThumbnailAtIndex :: proc(src: Image_Source, index: c.size_t, options: CF.DictionaryRef) -> CG.ImageRef ---
	// A HEIF's primary image need not be its first; 0 for other formats.
	CGImageSourceGetPrimaryImageIndex :: proc(src: Image_Source) -> c.size_t ---

	kCGImageSourceCreateThumbnailFromImageAlways: CF.StringRef
	kCGImageSourceThumbnailMaxPixelSize: CF.StringRef
	kCGImagePropertyPixelWidth: CF.StringRef
	kCGImagePropertyPixelHeight: CF.StringRef
	kCGImagePropertyOrientation: CF.StringRef
}

// Each call below runs in an autorelease pool: ImageIO autoreleases objects
// internally, and the loader's worker threads have no pool to drain them.

// Opens HEIC, JPEG 2000 or CgBI PNG bytes, which the Image takes over
// (context.allocator), sized as png_open_data does. A smaller size comes
// from ImageIO's scaled decode, which runs here; full size decodes in
// imageio_decode.
imageio_open_data :: proc(data: []u8, format: Format, max_px := 0, limit_px := 0, by_short := false) -> (img: Image, err: Error, detail: string) {
	if len(data) == 0 {
		delete(data)
		return {}, .Empty, ""
	}
	NS.scoped_autoreleasepool()
	img = Image{format = format, data = data}
	// The source and a full-size CGImage keep reading `data`, so it lives
	// until image_close.
	cf := CF.DataCreateWithBytesNoCopy(nil, raw_data(data), CF.Index(len(data)), CF.kAllocatorNull)
	src := CGImageSourceCreateWithData(cf, nil)
	CF.Release(CF.TypeRef(cf))
	if src == nil {
		image_close(&img)
		return {}, .Header, ""
	}
	defer CF.Release(CF.TypeRef(src))
	index := CGImageSourceGetPrimaryImageIndex(src)
	hdr, ok := source_header(src, index)
	if !ok {
		image_close(&img)
		return {}, .Header, ""
	}
	img.src_w, img.src_h, img.orientation = hdr.w, hdr.h, hdr.orientation
	img.w, img.h = fit_size(img.src_w, img.src_h, max_px, limit_px, by_short)
	// The full size, as ImageIO may decode it even for a thumbnail.
	if img.src_w * img.src_h > MAX_PIXELS {
		image_close(&img)
		return {}, .Too_Large, ""
	}

	cg: CG.ImageRef
	if img.w < img.src_w || img.h < img.src_h {
		px := c.int(max(img.w, img.h))
		n := CF.NumberCreate(nil, .IntType, &px)
		keys := [2]rawptr{rawptr(kCGImageSourceCreateThumbnailFromImageAlways), rawptr(kCGImageSourceThumbnailMaxPixelSize)}
		values := [2]rawptr{rawptr(CF.kBooleanTrue), rawptr(n)}
		opts := CF.DictionaryCreate(nil, &keys[0], &values[0], len(keys), &CF.kTypeDictionaryKeyCallBacks, &CF.kTypeDictionaryValueCallBacks)
		cg = CGImageSourceCreateThumbnailAtIndex(src, index, opts)
		CF.Release(CF.TypeRef(opts))
		CF.Release(CF.TypeRef(n))
	} else {
		cg = CGImageSourceCreateImageAtIndex(src, index, nil)
	}
	if cg == nil {
		image_close(&img)
		return {}, .Decode, ""
	}
	img.cg = rawptr(cg)
	// ImageIO rounds the scaled size its own way.
	img.w, img.h = int(CG.ImageGetWidth(cg)), int(CG.ImageGetHeight(cg))
	#partial switch CG.ImageGetAlphaInfo(cg) {
	case .None, .NoneSkipLast, .NoneSkipFirst:
	case:
		img.alpha = true
	}
	space := CG.ImageGetColorSpace(cg)
	if CG.ColorSpaceGetModel(space) == .RGB && !CG.ColorSpaceUsesITUR_2100TF(space) {
		if icc := CG.ColorSpaceCopyICCData(space); icc != nil {
			n := int(CF.DataGetLength(icc))
			if n > 0 {
				img.icc = make([]u8, n)
				copy(img.icc, ([^]u8)(CF.DataGetBytePtr(icc))[:n])
			}
			CF.Release(CF.TypeRef(icc))
		}
	}
	return img, .None, ""
}

// Draws the image into `dst` as RGBA8: in its own color space when img.icc
// holds its profile, otherwise in sRGB.
@(private)
imageio_decode :: proc(img: ^Image, dst: []u8) -> (err: Error, detail: string) {
	NS.scoped_autoreleasepool()
	cg := CG.ImageRef(img.cg)
	space := CG.ImageGetColorSpace(cg) if img.icc != nil else CG.ColorSpaceCreateWithName(CG.ColorSpaceSRGB)
	// Bitmap contexts only take premultiplied alpha. An opaque image comes
	// out with alpha 255, the same either way; one with transparency is
	// drawn on the heap and divided back out, as the shader expects
	// straight alpha.
	out := dst[:img.w * img.h * 4]
	if img.alpha do out = make([]u8, len(out))
	defer if img.alpha do delete(out)
	ctx := CG.BitmapContextCreate(raw_data(out), c.size_t(img.w), c.size_t(img.h), 8, c.size_t(img.w * 4), space, CG.BitmapInfo(CG.ImageAlphaInfo.PremultipliedLast))
	if img.icc == nil do CG.ColorSpaceRelease(space)
	if ctx == nil do return .Decode, strings.clone("couldn't create a bitmap context")
	// ImageIO draws nothing, without an error, when the data is cut short.
	// An opaque image comes out with alpha 255 everywhere, so clear the alpha
	// of a few pixels and check that the draw filled them in. The heap
	// buffer of one with transparency starts at 0.
	samples := [3]int{3, len(out) / 8 * 4 + 3, len(out) - 1}
	if !img.alpha do for i in samples do out[i] = 0
	// Copy, not the default source-over, so CoreGraphics only writes `dst`,
	// which may be a write-combined GPU upload buffer (the samples are
	// three reads).
	CG.ContextSetBlendMode(ctx, .Copy)
	CG.ContextDrawImage(ctx, {size = {CG.Float(img.w), CG.Float(img.h)}}, cg)
	CG.ContextRelease(ctx)
	if img.alpha {
		if !unpremultiply(out, dst) do return .Decode, ""
	} else {
		for i in samples do if out[i] != 255 do return .Decode, ""
	}
	return .None, ""
}

@(private)
imageio_release :: proc(cg: rawptr) {
	CG.ImageRelease(CG.ImageRef(cg))
}

// Size and orientation from the file's properties, without decoding.
@(private)
imageio_header :: proc(path: string) -> (hdr: Header, ok: bool) {
	NS.scoped_autoreleasepool()
	url := CF.URLCreateFromFileSystemRepresentation(nil, raw_data(path), CF.Index(len(path)), false)
	if url == nil do return
	defer CF.Release(CF.TypeRef(url))
	src := CGImageSourceCreateWithURL(url, nil)
	if src == nil do return
	defer CF.Release(CF.TypeRef(src))
	return source_header(src, CGImageSourceGetPrimaryImageIndex(src))
}

@(private = "file")
source_header :: proc(src: Image_Source, index: c.size_t) -> (hdr: Header, ok: bool) {
	props := CGImageSourceCopyPropertiesAtIndex(src, index, nil)
	if props == nil do return
	defer CF.Release(CF.TypeRef(props))
	hdr = {dict_int(props, kCGImagePropertyPixelWidth), dict_int(props, kCGImagePropertyPixelHeight), dict_int(props, kCGImagePropertyOrientation), 0}
	if hdr.orientation < 1 || hdr.orientation > 8 do hdr.orientation = 1
	return hdr, hdr.w > 0 && hdr.h > 0
}

@(private = "file")
dict_int :: proc(d: CF.DictionaryRef, key: CF.StringRef) -> int {
	n := CF.NumberRef(CF.DictionaryGetValue(d, rawptr(key)))
	v: c.int
	if n == nil || !CF.NumberGetValue(n, .IntType, &v) do return 0
	return int(v)
}

// False if every pixel is transparent, as when ImageIO drew nothing.
@(private = "file")
unpremultiply :: proc(src, dst: []u8) -> (drawn: bool) {
	for i := 0; i < len(src); i += 4 {
		a := u32(src[i + 3])
		for k in 0 ..< 3 do dst[i + k] = u8(min(255, (u32(src[i + k]) * 255 + a / 2) / a)) if a > 0 else 0
		dst[i + 3] = u8(a)
		drawn ||= a > 0
	}
	return
}
