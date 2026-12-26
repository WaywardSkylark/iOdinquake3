// SPDX-License-Identifier: GPL-2.0-or-later
package render

import vk "vendor:vulkan"
import sdl "vendor:sdl3"
import engine "../core"

// Presentation may outlive the frame fence. The semaphore belongs to the
// acquired image and cannot be signaled again until that image is returned.
Attachment :: struct {
	color, depth, intermediate, multisample: Image,
	final:vk.Framebuffer,
	source:vk.DescriptorSet,
	framebuffer: vk.Framebuffer,
	finished: vk.Semaphore,
}

// Round a request up to a power of two, then fall back to the highest
// supported count at or below it. Some devices skip sample counts.
sample_count :: proc(request:int,available:vk.SampleCountFlags) -> vk.SampleCountFlags {
	if request<=0 do return {._1}
	n:=2
	for n<request && n<64 do n*=2
	for n>1 {
		bits:=transmute(vk.SampleCountFlags)u32(n)
		if bits<=available do return bits
		n/=2
	}
	return {._1}
}

Target :: struct {
	samples:vk.SampleCountFlags,
	swapchain: vk.SwapchainKHR,
	size: vk.Extent2D,
	format: vk.Format,
	pass: vk.RenderPass,
	gamma:Gamma,
	pipeline: vk.Pipeline,
	attachments: []Attachment,
	arena: Arena,
	readback,stencil: Buffer,
	measure:bool,
	overdraw:f32,
	mode: vk.PresentModeKHR,
	ready: [FRAME_COUNT]vk.Semaphore,
	pending: enum {Idle, Ready, Skip},
	index: u32,
	suboptimal,can_capture: bool,
}

destroy_target :: proc(r: ^Renderer) {
	t, d := &r.target, r.device
	for sem in t.ready do vk.DestroySemaphore(d, sem, nil)
	for a in t.attachments {
		vk.DestroyFramebuffer(d, a.framebuffer, nil)
		vk.DestroySemaphore(d, a.finished, nil)
		destroy_image(d, a.depth)
		destroy_image(d,a.multisample)
		vk.DestroyFramebuffer(d,a.final,nil)
		destroy_image(d,a.intermediate)
		vk.DestroyImageView(d, a.color.view, nil)
		if r.window == nil do vk.DestroyImage(d, a.color.handle, nil)
	}
	vk.DestroyDescriptorPool(d,t.gamma.pool,nil)
	vk.DestroySampler(d,t.gamma.sampler,nil)
	vk.DestroyPipeline(d,t.gamma.pipeline,nil)
	vk.DestroyRenderPass(d,t.gamma.pass,nil)
	delete(t.attachments)
	free_arena(d, &t.arena)
	free_buffer(d, &t.readback)
	free_buffer(d, &t.stencil)
	vk.DestroyPipeline(d, t.pipeline, nil)
	vk.DestroyRenderPass(d, t.pass, nil)
	if t.swapchain != 0 do vk.DestroySwapchainKHR(d, t.swapchain, nil)
	t^ = {}
}

// Windows can end exclusive full screen at any time, when another window comes to the front. Both
// are answered with a new swapchain.
surface_changed :: proc(result: vk.Result) -> bool {
	return result == .ERROR_OUT_OF_DATE_KHR || result == .ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT
}

surface_error :: proc(r: ^Renderer, result: vk.Result, operation: string) -> engine.Kind {
	if surface_changed(result) || result == .INCOMPLETE {
		r.dirty = true
		return .None
	}
	return check(r, result, operation)
}

unthrottled_mode :: proc(modes: []vk.PresentModeKHR) -> vk.PresentModeKHR {
	best: vk.PresentModeKHR = .FIFO
	for mode in modes {
		if mode == .IMMEDIATE { return mode }
		if mode == .MAILBOX { best = mode }
	}
	return best
}

// Allow two overlapping submissions and one image on the display.
image_count :: proc(mode: vk.PresentModeKHR, caps: vk.SurfaceCapabilitiesKHR) -> u32 {
	count := max(u32(3), caps.minImageCount)
	if mode != .FIFO do count = max(count, caps.minImageCount+1)
	if caps.maxImageCount != 0 do count = min(count, caps.maxImageCount)
	return count
}

swapchain :: proc(r: ^Renderer, requested: vk.Extent2D) -> engine.Kind {
	t := &r.target
	caps: vk.SurfaceCapabilitiesKHR
	if res := vk.GetPhysicalDeviceSurfaceCapabilitiesKHR(r.physical, r.surface, &caps); res != .SUCCESS {
		return surface_error(r, res, "SurfaceCapabilities")
	}
	t.size = caps.currentExtent
	if t.size.width == max(u32) {
		t.size.width = clamp(requested.width, caps.minImageExtent.width, caps.maxImageExtent.width)
		t.size.height = clamp(requested.height, caps.minImageExtent.height, caps.maxImageExtent.height)
	}
	if t.size.width == 0 || t.size.height == 0 { return .None }
	n: u32
	if res := vk.GetPhysicalDeviceSurfaceFormatsKHR(r.physical, r.surface, &n, nil); res != .SUCCESS {
		return surface_error(r, res, "SurfaceFormats")
	}
	if n == 0 { return fail(r, "No surface formats") }
	formats := make([]vk.SurfaceFormatKHR, n)
	defer delete(formats)
	if res := vk.GetPhysicalDeviceSurfaceFormatsKHR(r.physical, r.surface, &n, raw_data(formats)); res != .SUCCESS {
		return surface_error(r, res, "SurfaceFormats")
	}
	chosen := formats[0]
	for f in formats[:n] {
		if f.colorSpace == .SRGB_NONLINEAR && (f.format == .B8G8R8A8_UNORM || f.format == .R8G8B8A8_UNORM) {
			chosen = f
			break
		}
	}
	if chosen.format == .UNDEFINED do chosen.format = .B8G8R8A8_UNORM
	t.format = chosen.format
	t.mode = .FIFO
	if !r.vsync {
		if res := vk.GetPhysicalDeviceSurfacePresentModesKHR(r.physical, r.surface, &n, nil); res != .SUCCESS {
			return surface_error(r, res, "PresentModes")
		}
		modes := make([]vk.PresentModeKHR, n)
		defer delete(modes)
		if res := vk.GetPhysicalDeviceSurfacePresentModesKHR(r.physical, r.surface, &n, raw_data(modes)); res != .SUCCESS {
			return surface_error(r, res, "PresentModes")
		}
		t.mode = unthrottled_mode(modes[:n])
	}
	count := image_count(t.mode, caps)
	info := vk.SwapchainCreateInfoKHR{sType = .SWAPCHAIN_CREATE_INFO_KHR, surface = r.surface, minImageCount = count,
		imageFormat = t.format, imageColorSpace = chosen.colorSpace, imageExtent = t.size, imageArrayLayers = 1,
		imageUsage = {.COLOR_ATTACHMENT}, preTransform = caps.currentTransform, presentMode = t.mode, clipped = true}
	if .TRANSFER_SRC in caps.supportedUsageFlags &&
	   (t.format==.B8G8R8A8_UNORM || t.format==.R8G8B8A8_UNORM || t.format==.B8G8R8A8_SRGB || t.format==.R8G8B8A8_SRGB) {
		info.imageUsage+={.TRANSFER_SRC}
		t.can_capture=true
	}
	for alpha in caps.supportedCompositeAlpha {
		info.compositeAlpha = {alpha}
		break
	}
	families := [2]u32{r.graphics, r.present}
	if r.graphics != r.present {
		info.imageSharingMode = .CONCURRENT
		info.queueFamilyIndexCount, info.pQueueFamilyIndices = 2, &families[0]
	}
	result := vk.CreateSwapchainKHR(r.device, &info, nil, &t.swapchain)
	if result != .SUCCESS { return surface_error(r, result, "CreateSwapchain") }
	check(r, vk.GetSwapchainImagesKHR(r.device, t.swapchain, &n, nil), "GetSwapchainImages") or_return
	images := make([]vk.Image, n)
	defer delete(images)
	check(r, vk.GetSwapchainImagesKHR(r.device, t.swapchain, &n, raw_data(images)), "GetSwapchainImages") or_return
	t.attachments = make([]Attachment, n)
	// Slot fences protect reuse. A resize can discard an acquired image
	// before submission, so retire its semaphore with the swapchain.
	sem := vk.SemaphoreCreateInfo{sType = .SEMAPHORE_CREATE_INFO}
	if t.mode != .FIFO {
		for &ready in t.ready {
			check(r, vk.CreateSemaphore(r.device, &sem, nil, &ready), "Acquire semaphore") or_return
		}
	}
	for &a, i in t.attachments {
		a.color.handle = images[i]
		view(r, &a.color, t.format, {.COLOR}, 1) or_return
		check(r, vk.CreateSemaphore(r.device, &sem, nil, &a.finished), "Presentation semaphore") or_return
	}
	return .None
}

// Load the render pass, pipelines and attachments before the first
// game tick. A minimized or zero-sized window defers this until restore.
prepare_target :: proc(r: ^Renderer) -> engine.Kind {
	if !r.dirty || .MINIMIZED in sdl.GetWindowFlags(r.window) { return .None }
	w, h: i32
	if !sdl.GetWindowSizeInPixels(r.window, &w, &h) { return fail(r, string(sdl.GetError())) }
	if w <= 0 || h <= 0 { return .None }
	return resize(r, {u32(w), u32(h)})
}

resize :: proc(r: ^Renderer, size: vk.Extent2D) -> engine.Kind {
	t := &r.target
	if len(t.attachments) != 0 || t.swapchain != 0 {
		check(r, vk.DeviceWaitIdle(r.device), "Resize wait") or_return
		if t.measure!=measure(r) || (t.gamma.pass!=0)!=needs_gamma(r) do free_pipelines(r)
		destroy_target(r)
	}
	if r.window != nil {
		swapchain(r, size) or_return
		if len(t.attachments) == 0 { return .None }
	} else {
		t.size, t.format = size, .R8G8B8A8_UNORM
		t.attachments = make([]Attachment, 1)
		make_image(r, &t.arena, &t.attachments[0].color, size, t.format,
		           {.COLOR_ATTACHMENT, .TRANSFER_SRC}, {.COLOR}) or_return
		mapped_buffer(r, &t.readback, vk.DeviceSize(size.width)*vk.DeviceSize(size.height)*4, {.TRANSFER_DST}) or_return
	}
	if needs_gamma(r) do gamma_setup(r) or_return
	limits:=&r.properties.limits
	mask:=limits.framebufferColorSampleCounts & limits.framebufferDepthSampleCounts
	if has_stencil(r) do mask&=limits.framebufferStencilSampleCounts
	t.samples=sample_count(r.textures.samples,mask)
	t.measure=measure(r)
	usage:=vk.ImageUsageFlags{.DEPTH_STENCIL_ATTACHMENT}
	if t.measure {
		usage+={.TRANSFER_SRC}
		mapped_buffer(r,&t.stencil,vk.DeviceSize(t.size.width)*vk.DeviceSize(t.size.height),{.TRANSFER_DST}) or_return
	}
	create_pass(r) or_return
	create_pipeline(r) or_return
	for &a in t.attachments {
		aspects:vk.ImageAspectFlags={.DEPTH}
		if has_stencil(r) do aspects+={.STENCIL}
		make_image(r, &t.arena, &a.depth, t.size, r.depth_format, usage, aspects,1,t.samples) or_return
		views := [3]vk.ImageView{a.color.view, a.depth.view,0}
		if t.gamma.pass!=0 do views[0]=a.intermediate.view
		count:=u32(2)
		if t.samples!={._1} {
			make_image(r,&t.arena,&a.multisample,t.size,t.format,{.COLOR_ATTACHMENT},{.COLOR},1,t.samples) or_return
			views[2],views[0]=views[0],a.multisample.view
			count=3
		}
		info := vk.FramebufferCreateInfo{sType = .FRAMEBUFFER_CREATE_INFO, renderPass = t.pass,
			attachmentCount = count, pAttachments = &views[0], width = t.size.width, height = t.size.height, layers = 1}
		check(r, vk.CreateFramebuffer(r.device, &info, nil, &a.framebuffer), "CreateFramebuffer") or_return
	}
	r.next = 0
	r.dirty = false
	return .None
}

set_vsync :: proc(r: ^Renderer, enabled: bool) {
	if enabled != r.vsync { r.vsync, r.dirty = enabled, true }
}

set_fullscreen :: proc(r: ^Renderer, enabled: bool) -> engine.Kind {
	if r.window == nil || !sdl.SetWindowFullscreen(r.window, enabled) { return fail(r, "Fullscreen switch failed") }
	r.dirty = true
	return .None
}
