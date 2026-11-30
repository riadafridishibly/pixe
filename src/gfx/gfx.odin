package gfx

import "core:log"
import "core:math/bits"
import SDL "vendor:sdl3"

// Metal only for now. SPIR-V (Vulkan) and DXIL (D3D12) come later, compiled
// offline from the same shader source.
QUAD_MSL :: #load("quad.metal")

Renderer :: struct {
	device:   ^SDL.GPUDevice,
	window:   ^SDL.Window,
	pipeline: ^SDL.GPUGraphicsPipeline,
	sampler:  ^SDL.GPUSampler,
	cmd:      ^SDL.GPUCommandBuffer,
	pass:     ^SDL.GPURenderPass,
}

Texture :: struct {
	handle: ^SDL.GPUTexture,
	w, h:   int,
}

// Center and half extents in NDC (y up).
Rect :: [4]f32

// Texture region: u0, v0, u1, v1.
UV_FULL :: [4]f32{0, 0, 1, 1}

init :: proc(r: ^Renderer, window: ^SDL.Window) -> bool {
	r.window = window
	r.device = SDL.CreateGPUDevice({.MSL}, ODIN_DEBUG, nil)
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
		code_size           = len(QUAD_MSL),
		code                = raw_data(QUAD_MSL),
		entrypoint          = "vs_main",
		format              = {.MSL},
		stage               = .VERTEX,
		num_uniform_buffers = 1,
	})
	fs := SDL.CreateGPUShader(r.device, {
		code_size           = len(QUAD_MSL),
		code                = raw_data(QUAD_MSL),
		entrypoint          = "fs_main",
		format              = {.MSL},
		stage               = .FRAGMENT,
		num_samplers        = 1,
		num_uniform_buffers = 1,
	})
	if vs == nil || fs == nil {
		log.errorf("CreateGPUShader: %s", SDL.GetError())
		return false
	}
	defer SDL.ReleaseGPUShader(r.device, vs)
	defer SDL.ReleaseGPUShader(r.device, fs)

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
	if r.pipeline == nil {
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

// Copies staged pixels into a new texture and builds the full mip chain, so
// the image stays clean when drawn smaller than its decoded size. Consumes
// the staging buffer. Main thread only.
texture_from_staging :: proc(r: ^Renderer, s: ^Staging) -> (tex: Texture, ok: bool) {
	defer staging_release(r.device, s)
	w, h := s.w, s.h
	levels := u32(bits.log2(uint(max(w, h)))) + 1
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

// An empty single-level RGBA8 texture, filled with texture_upload.
texture_create :: proc(r: ^Renderer, w, h: int) -> (tex: Texture, ok: bool) {
	handle := SDL.CreateGPUTexture(r.device, {
		type                 = .D2,
		format               = .R8G8B8A8_UNORM,
		usage                = {.SAMPLER},
		width                = u32(w),
		height               = u32(h),
		layer_count_or_depth = 1,
		num_levels           = 1,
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

texture_destroy :: proc(r: ^Renderer, tex: ^Texture) {
	if tex.handle != nil do SDL.ReleaseGPUTexture(r.device, tex.handle)
	tex^ = {}
}

// Starts a frame and clears the swapchain. Returns false when there is
// nothing to draw into (minimized window); call frame_end regardless.
frame_begin :: proc(r: ^Renderer, clear: [4]f32) -> bool {
	r.cmd = SDL.AcquireGPUCommandBuffer(r.device)
	swap: ^SDL.GPUTexture
	if !SDL.WaitAndAcquireGPUSwapchainTexture(r.cmd, r.window, &swap, nil, nil) || swap == nil {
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
	return true
}

draw_quad :: proc(r: ^Renderer, tex: Texture, rect: Rect, opacity: f32 = 1) {
	draw_quad_uv(r, tex, rect, UV_FULL, {1, 1, 1, opacity})
}

draw_quad_uv :: proc(r: ^Renderer, tex: Texture, rect: Rect, uv: [4]f32, tint: [4]f32) {
	u := [2][4]f32{rect, uv}
	tint := tint
	SDL.PushGPUVertexUniformData(r.cmd, 0, &u, size_of(u))
	SDL.PushGPUFragmentUniformData(r.cmd, 0, &tint, size_of(tint))
	binding := SDL.GPUTextureSamplerBinding{texture = tex.handle, sampler = r.sampler}
	SDL.BindGPUFragmentSamplers(r.pass, 0, &binding, 1)
	SDL.DrawGPUPrimitives(r.pass, 4, 1, 0, 0)
}

frame_end :: proc(r: ^Renderer) {
	if r.pass != nil do SDL.EndGPURenderPass(r.pass)
	_ = SDL.SubmitGPUCommandBuffer(r.cmd)
	r.pass = nil
	r.cmd = nil
}
