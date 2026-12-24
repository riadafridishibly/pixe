package gfx

import "core:log"
import "core:math/bits"
import SDL "vendor:sdl3"
import "../color"

// Metal compiles quad.metal at startup. Elsewhere build.sh compiles quad.hlsl
// to SPIR-V, one file per entry point; DXIL (D3D12) comes later.
when ODIN_OS == .Darwin {
	SHADER_FORMAT :: SDL.GPUShaderFormat{.MSL}
	VS_MAIN :: #load("quad.metal")
	FS_MAIN :: VS_MAIN
	FS_COLOR :: VS_MAIN
	FS_ROUND :: VS_MAIN
} else {
	SHADER_FORMAT :: SDL.GPUShaderFormat{.SPIRV}
	VS_MAIN :: #load("../../build/shaders/vs_main.spv")
	FS_MAIN :: #load("../../build/shaders/fs_main.spv")
	FS_COLOR :: #load("../../build/shaders/fs_color.spv")
	FS_ROUND :: #load("../../build/shaders/fs_round.spv")
}

Renderer :: struct {
	device:   ^SDL.GPUDevice,
	window:   ^SDL.Window,
	pipeline: ^SDL.GPUGraphicsPipeline,
	// Same quad, converting from an embedded color profile (fs_color).
	pipeline_color: ^SDL.GPUGraphicsPipeline,
	// Rounded rectangles and borders for the interface (fs_round).
	pipeline_round: ^SDL.GPUGraphicsPipeline,
	bound:    ^SDL.GPUGraphicsPipeline, // in the current pass
	sampler:  ^SDL.GPUSampler,
	cmd:      ^SDL.GPUCommandBuffer,
	pass:     ^SDL.GPURenderPass,
	target_w, target_h: u32, // swapchain size in the current pass
}

Texture :: struct {
	handle: ^SDL.GPUTexture,
	w, h:   int,
}

// Center and half extents in NDC (y up).
Rect :: [4]f32

// Largest texture side we create. Metal on Apple silicon and D3D12 both
// allow 16384; SDL_GPU has no query for it.
MAX_TEXTURE_PX :: 16384

// Where a quad samples its texture: the corner at c (0..1 from the top left
// of the quad) samples origin + c.x * axis_x + c.y * axis_y.
UV_Basis :: struct {
	origin, axis_x, axis_y: [2]f32,
}

UV_FULL :: UV_Basis{{0, 0}, {1, 0}, {0, 1}}

// The texture region u0, v0, u1, v1, upright.
uv_rect :: proc(r: [4]f32) -> UV_Basis {
	return {r.xy, {r.z - r.x, 0}, {0, r.w - r.y}}
}

// The whole texture shown upright for EXIF `orientation` (1-8), then turned
// `quarter_turns` times 90° clockwise.
uv_oriented :: proc(orientation, quarter_turns: int) -> UV_Basis {
	// Maps a point of the displayed image (0..1, y down) to the texture.
	sample :: proc(c: [2]f32, orientation, turns: int) -> [2]f32 {
		c := c
		// Undo the user's turns: displayed point -> point before turning.
		for _ in 0 ..< turns & 3 do c = {c.y, 1 - c.x}
		// Undo the EXIF transform: upright point -> stored point.
		switch orientation {
		case 2: return {1 - c.x, c.y}
		case 3: return {1 - c.x, 1 - c.y}
		case 4: return {c.x, 1 - c.y}
		case 5: return {c.y, c.x}
		case 6: return {c.y, 1 - c.x}
		case 7: return {1 - c.y, 1 - c.x}
		case 8: return {1 - c.y, c.x}
		}
		return c
	}
	o := sample({0, 0}, orientation, quarter_turns)
	return {o, sample({1, 0}, orientation, quarter_turns) - o, sample({0, 1}, orientation, quarter_turns) - o}
}

// Orientations 5-8 store the image on its side.
swaps_axes :: proc(orientation: int) -> bool {
	return orientation >= 5 && orientation <= 8
}

init :: proc(r: ^Renderer, window: ^SDL.Window) -> bool {
	r.window = window
	r.device = SDL.CreateGPUDevice(SHADER_FORMAT, ODIN_DEBUG, nil)
	if r.device == nil {
		log.errorf("CreateGPUDevice: %s", SDL.GetError())
		return false
	}
	if !SDL.ClaimWindowForGPUDevice(r.device, window) {
		log.errorf("ClaimWindowForGPUDevice: %s", SDL.GetError())
		return false
	}
	_ = SDL.SetGPUSwapchainParameters(r.device, window, .SDR, .VSYNC)

	vs := SDL.CreateGPUShader(r.device, {
		code_size           = len(VS_MAIN),
		code                = raw_data(VS_MAIN),
		entrypoint          = "vs_main",
		format              = SHADER_FORMAT,
		stage               = .VERTEX,
		num_uniform_buffers = 1,
	})
	fs := SDL.CreateGPUShader(r.device, {
		code_size           = len(FS_MAIN),
		code                = raw_data(FS_MAIN),
		entrypoint          = "fs_main",
		format              = SHADER_FORMAT,
		stage               = .FRAGMENT,
		num_samplers        = 1,
		num_uniform_buffers = 1,
	})
	fs_color := SDL.CreateGPUShader(r.device, {
		code_size           = len(FS_COLOR),
		code                = raw_data(FS_COLOR),
		entrypoint          = "fs_color",
		format              = SHADER_FORMAT,
		stage               = .FRAGMENT,
		num_samplers        = 1,
		num_uniform_buffers = 2,
	})
	fs_round := SDL.CreateGPUShader(r.device, {
		code_size           = len(FS_ROUND),
		code                = raw_data(FS_ROUND),
		entrypoint          = "fs_round",
		format              = SHADER_FORMAT,
		stage               = .FRAGMENT,
		num_uniform_buffers = 1,
	})
	if vs == nil || fs == nil || fs_color == nil || fs_round == nil {
		log.errorf("CreateGPUShader: %s", SDL.GetError())
		return false
	}
	defer SDL.ReleaseGPUShader(r.device, vs)
	defer SDL.ReleaseGPUShader(r.device, fs)
	defer SDL.ReleaseGPUShader(r.device, fs_color)
	defer SDL.ReleaseGPUShader(r.device, fs_round)

	targets := []SDL.GPUColorTargetDescription {
		{
			format = SDL.GetGPUSwapchainTextureFormat(r.device, window),
			blend_state = {
				enable_blend          = true,
				src_color_blendfactor = .SRC_ALPHA,
				dst_color_blendfactor = .ONE_MINUS_SRC_ALPHA,
				color_blend_op        = .ADD,
				src_alpha_blendfactor = .ONE,
				dst_alpha_blendfactor = .ONE_MINUS_SRC_ALPHA,
				alpha_blend_op        = .ADD,
			},
		},
	}
	r.pipeline = SDL.CreateGPUGraphicsPipeline(r.device, {
		vertex_shader = vs,
		fragment_shader = fs,
		primitive_type = .TRIANGLESTRIP,
		target_info = {color_target_descriptions = raw_data(targets), num_color_targets = 1},
	})
	r.pipeline_color = SDL.CreateGPUGraphicsPipeline(r.device, {
		vertex_shader = vs,
		fragment_shader = fs_color,
		primitive_type = .TRIANGLESTRIP,
		target_info = {color_target_descriptions = raw_data(targets), num_color_targets = 1},
	})
	r.pipeline_round = SDL.CreateGPUGraphicsPipeline(r.device, {
		vertex_shader = vs,
		fragment_shader = fs_round,
		primitive_type = .TRIANGLESTRIP,
		target_info = {color_target_descriptions = raw_data(targets), num_color_targets = 1},
	})
	if r.pipeline == nil || r.pipeline_color == nil || r.pipeline_round == nil {
		log.errorf("CreateGPUGraphicsPipeline: %s", SDL.GetError())
		return false
	}

	r.sampler = SDL.CreateGPUSampler(r.device, {
		min_filter     = .LINEAR,
		mag_filter     = .LINEAR,
		mipmap_mode    = .LINEAR,
		address_mode_u = .CLAMP_TO_EDGE,
		address_mode_v = .CLAMP_TO_EDGE,
		address_mode_w = .CLAMP_TO_EDGE,
		max_lod        = 1000,
	})
	return r.sampler != nil
}

destroy :: proc(r: ^Renderer) {
	_ = SDL.WaitForGPUIdle(r.device)
	SDL.ReleaseGPUSampler(r.device, r.sampler)
	SDL.ReleaseGPUGraphicsPipeline(r.device, r.pipeline)
	SDL.ReleaseGPUGraphicsPipeline(r.device, r.pipeline_color)
	SDL.ReleaseGPUGraphicsPipeline(r.device, r.pipeline_round)
	SDL.ReleaseWindowFromGPUDevice(r.device, r.window)
	SDL.DestroyGPUDevice(r.device)
}

// CPU-visible RGBA8 pixels waiting to become a texture. SDL_GPU allows
// creating and mapping transfer buffers off the main thread, so decoders write
// straight into one and the main thread only records the copy.
Staging :: struct {
	buf:  ^SDL.GPUTransferBuffer,
	w, h: int,
}

// Returns the mapped bytes (w*h*4); call staging_unmap when they are written.
staging_create :: proc(device: ^SDL.GPUDevice, w, h: int) -> (s: Staging, mapped: []u8, ok: bool) {
	size := w * h * 4
	buf := SDL.CreateGPUTransferBuffer(device, {usage = .UPLOAD, size = u32(size)})
	if buf == nil do return {}, nil, false
	ptr := SDL.MapGPUTransferBuffer(device, buf, false)
	if ptr == nil {
		SDL.ReleaseGPUTransferBuffer(device, buf)
		return {}, nil, false
	}
	return {buf, w, h}, ([^]u8)(ptr)[:size], true
}

staging_unmap :: proc(device: ^SDL.GPUDevice, s: Staging) {
	SDL.UnmapGPUTransferBuffer(device, s.buf)
}

staging_release :: proc(device: ^SDL.GPUDevice, s: ^Staging) {
	if s.buf != nil do SDL.ReleaseGPUTransferBuffer(device, s.buf)
	s^ = {}
}

// Down to 1x1, but outside macOS only to where the shorter side is 1 pixel:
// SDL_GPU halves both sides per level without stopping at 1, and Vulkan
// doesn't allow a level of size 0.
@(private)
mip_levels :: proc(w, h: int) -> u32 {
	side := max(w, h) when ODIN_OS == .Darwin else min(w, h)
	return u32(bits.log2(uint(side))) + 1
}

// Copies staged pixels into a new texture and builds its mip chain, so
// the image stays clean when drawn smaller than its decoded size. Consumes
// the staging buffer. Main thread only.
texture_from_staging :: proc(r: ^Renderer, s: ^Staging) -> (tex: Texture, ok: bool) {
	defer staging_release(r.device, s)
	w, h := s.w, s.h
	levels := mip_levels(w, h)
	handle := SDL.CreateGPUTexture(r.device, {
		type                 = .D2,
		format               = .R8G8B8A8_UNORM,
		usage                = {.SAMPLER, .COLOR_TARGET}, // COLOR_TARGET is required for mip generation
		width                = u32(w),
		height               = u32(h),
		layer_count_or_depth = 1,
		num_levels           = levels,
	})
	if handle == nil {
		log.errorf("CreateGPUTexture %dx%d: %s", w, h, SDL.GetError())
		return {}, false
	}
	cmd := SDL.AcquireGPUCommandBuffer(r.device)
	cp := SDL.BeginGPUCopyPass(cmd)
	SDL.UploadToGPUTexture(cp, {transfer_buffer = s.buf}, {texture = handle, w = u32(w), h = u32(h), d = 1}, false)
	SDL.EndGPUCopyPass(cp)
	if levels > 1 do SDL.GenerateMipmapsForGPUTexture(cmd, handle)
	_ = SDL.SubmitGPUCommandBuffer(cmd)
	return {handle, w, h}, true
}

// An empty RGBA8 texture, filled with texture_upload; with `mips`, with a
// mip chain, filled with texture_update.
texture_create :: proc(r: ^Renderer, w, h: int, mips := false) -> (tex: Texture, ok: bool) {
	handle := SDL.CreateGPUTexture(r.device, {
		type                 = .D2,
		format               = .R8G8B8A8_UNORM,
		usage                = {.SAMPLER, .COLOR_TARGET} if mips else {.SAMPLER},
		width                = u32(w),
		height               = u32(h),
		layer_count_or_depth = 1,
		num_levels           = mip_levels(w, h) if mips else 1,
	})
	if handle == nil {
		log.errorf("CreateGPUTexture %dx%d: %s", w, h, SDL.GetError())
		return {}, false
	}
	return {handle, w, h}, true
}

// Replaces a w*h region at x, y with tightly packed RGBA8 `pixels`. Records
// and submits its own copy, so call it outside frame_begin/frame_end.
texture_upload :: proc(r: ^Renderer, tex: Texture, x, y, w, h: int, pixels: []u8) -> bool {
	s, mapped, ok := staging_create(r.device, w, h)
	if !ok do return false
	defer staging_release(r.device, &s)
	copy(mapped, pixels[:w * h * 4])
	staging_unmap(r.device, s)
	cmd := SDL.AcquireGPUCommandBuffer(r.device)
	cp := SDL.BeginGPUCopyPass(cmd)
	SDL.UploadToGPUTexture(cp, {transfer_buffer = s.buf}, {
		texture = tex.handle,
		x = u32(x), y = u32(y), w = u32(w), h = u32(h), d = 1,
	}, false)
	SDL.EndGPUCopyPass(cp)
	return SDL.SubmitGPUCommandBuffer(cmd)
}

// Copies staged pixels to x, y in a texture made with mips, and builds the
// mip chain again. Consumes the staging buffer. Main thread only.
texture_update :: proc(r: ^Renderer, tex: Texture, s: ^Staging, x, y: int) -> bool {
	defer staging_release(r.device, s)
	cmd := SDL.AcquireGPUCommandBuffer(r.device)
	cp := SDL.BeginGPUCopyPass(cmd)
	SDL.UploadToGPUTexture(cp, {transfer_buffer = s.buf}, {
		texture = tex.handle,
		x = u32(x), y = u32(y), w = u32(s.w), h = u32(s.h), d = 1,
	}, false)
	SDL.EndGPUCopyPass(cp)
	if mip_levels(tex.w, tex.h) > 1 do SDL.GenerateMipmapsForGPUTexture(cmd, tex.handle)
	return SDL.SubmitGPUCommandBuffer(cmd)
}

texture_destroy :: proc(r: ^Renderer, tex: ^Texture) {
	if tex.handle != nil do SDL.ReleaseGPUTexture(r.device, tex.handle)
	tex^ = {}
}

// Starts a frame and clears the swapchain. Returns false when there is
// nothing to draw into (minimized window); call frame_end regardless.
frame_begin :: proc(r: ^Renderer, clear: [4]f32) -> bool {
	r.cmd = SDL.AcquireGPUCommandBuffer(r.device)
	swap: ^SDL.GPUTexture
	if !SDL.WaitAndAcquireGPUSwapchainTexture(r.cmd, r.window, &swap, &r.target_w, &r.target_h) || swap == nil {
		return false
	}
	target := SDL.GPUColorTargetInfo {
		texture     = swap,
		clear_color = {clear.r, clear.g, clear.b, clear.a},
		load_op     = .CLEAR,
		store_op    = .STORE,
	}
	r.pass = SDL.BeginGPURenderPass(r.cmd, &target, 1, nil)
	SDL.BindGPUGraphicsPipeline(r.pass, r.pipeline)
	r.bound = r.pipeline
	return true
}

// `xf` converts the texture from its embedded color profile; nil draws the
// pixels as they are (sRGB).
draw_quad :: proc(r: ^Renderer, tex: Texture, rect: Rect, opacity: f32 = 1, uv := UV_FULL, xf: ^color.Transform = nil) {
	draw_quad_uv(r, tex, rect, uv, {1, 1, 1, opacity}, xf)
}

draw_quad_uv :: proc(r: ^Renderer, tex: Texture, rect: Rect, uv: UV_Basis, tint: [4]f32, xf: ^color.Transform = nil) {
	want := r.pipeline_color if xf != nil else r.pipeline
	if r.bound != want {
		SDL.BindGPUGraphicsPipeline(r.pass, want)
		r.bound = want
	}
	u := [3][4]f32{rect, {uv.origin.x, uv.origin.y, uv.axis_x.x, uv.axis_x.y}, {uv.axis_y.x, uv.axis_y.y, 0, 0}}
	SDL.PushGPUVertexUniformData(r.cmd, 0, &u, size_of(u))
	if xf != nil {
		#assert(size_of(xf.lut) <= 4096) // all SDL_GPU binds of a uniform buffer in Vulkan
		f := [4][4]f32{tint, xf.rows[0], xf.rows[1], xf.rows[2]}
		SDL.PushGPUFragmentUniformData(r.cmd, 0, &f, size_of(f))
		SDL.PushGPUFragmentUniformData(r.cmd, 1, &xf.lut, size_of(xf.lut))
	} else {
		tint := tint
		SDL.PushGPUFragmentUniformData(r.cmd, 0, &tint, size_of(tint))
	}
	binding := SDL.GPUTextureSamplerBinding{texture = tex.handle, sampler = r.sampler}
	SDL.BindGPUFragmentSamplers(r.pass, 0, &binding, 1)
	SDL.DrawGPUPrimitives(r.pass, 4, 1, 0, 0)
}

// Corner radii run top left, top right, bottom right, bottom left; border
// widths left, top, right, bottom, and all zero fills the shape. Pixels.
Round :: struct {
	radii:  [4]f32,
	border: [4]f32,
}

draw_round :: proc(r: ^Renderer, rect: Rect, size_px: [2]f32, shape: Round, color: [4]f32) {
	if r.bound != r.pipeline_round {
		SDL.BindGPUGraphicsPipeline(r.pass, r.pipeline_round)
		r.bound = r.pipeline_round
	}
	uv := UV_FULL
	u := [3][4]f32{rect, {uv.origin.x, uv.origin.y, uv.axis_x.x, uv.axis_x.y}, {uv.axis_y.x, uv.axis_y.y, 0, 0}}
	f := [4][4]f32{color, {size_px.x, size_px.y, 0, 0}, shape.radii, shape.border}
	SDL.PushGPUVertexUniformData(r.cmd, 0, &u, size_of(u))
	SDL.PushGPUFragmentUniformData(r.cmd, 0, &f, size_of(f))
	SDL.DrawGPUPrimitives(r.pass, 4, 1, 0, 0)
}

// Limits drawing to x, y, w, h in pixels (top left origin) until
// clip_reset.
clip :: proc(r: ^Renderer, x, y, w, h: int) {
	x0, y0 := clamp(x, 0, int(r.target_w)), clamp(y, 0, int(r.target_h))
	x1, y1 := clamp(x + w, x0, int(r.target_w)), clamp(y + h, y0, int(r.target_h))
	rc := SDL.Rect{i32(x0), i32(y0), i32(x1 - x0), i32(y1 - y0)}
	SDL.SetGPUScissor(r.pass, rc)
}

clip_reset :: proc(r: ^Renderer) {
	SDL.SetGPUScissor(r.pass, {0, 0, i32(r.target_w), i32(r.target_h)})
}

frame_end :: proc(r: ^Renderer) {
	if r.pass != nil do SDL.EndGPURenderPass(r.pass)
	_ = SDL.SubmitGPUCommandBuffer(r.cmd)
	r.pass = nil
	r.cmd = nil
	r.bound = nil
}
