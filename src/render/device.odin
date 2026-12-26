// SPDX-License-Identifier: GPL-2.0-or-later
package render

import "core:dynlib"
import "core:fmt"
import "core:strings"
import vk "vendor:vulkan"
import sdl "vendor:sdl3"
import engine "../core"
import "api"

FRAME_COUNT :: 2
Frame :: struct {
	cmd: vk.CommandBuffer,
	done: vk.Fence,
}

Renderer :: struct {
	errors: ^engine.Errors,
	window: ^sdl.Window,
	library: dynlib.Library,
	instance: vk.Instance,
	surface: vk.SurfaceKHR,
	physical: vk.PhysicalDevice,
	device: vk.Device,
	properties: vk.PhysicalDeviceProperties,
	memory: vk.PhysicalDeviceMemoryProperties,
	depth_format: vk.Format,
	graphics, present: u32,
	timestamp_bits: u32,
	timing_pool: vk.QueryPool,
	queue, present_queue: vk.Queue,
	pool: vk.CommandPool,
	frames: [FRAME_COUNT]Frame,
	acquire: vk.Fence,
	next: int,
	cache: vk.PipelineCache,
	layout: vk.PipelineLayout,
	set_layout: vk.DescriptorSetLayout,
	pools: [dynamic]vk.DescriptorPool,
	sets_left: u32,
	sampler,edge: vk.Sampler,
	linear,linear_edge: vk.Sampler,
	textures:Texture_Settings,
	gamma:f32,
	capture:bool,
	pictures: [dynamic]Texture,
	images: Arena,
	upload: Ring,
	target: Target,
	level: Map_State,
	vsync, dirty, lost: bool,
}

fail :: proc(r: ^Renderer, message: string) -> engine.Kind {
	return engine.raise_error(r.errors, .Fatal, message)
}

check :: proc(r: ^Renderer, result: vk.Result, operation: string) -> engine.Kind {
	if result == .SUCCESS { return .None }
	r.lost = result == .ERROR_DEVICE_LOST || result == .ERROR_SURFACE_LOST_KHR
	buf: [256]byte
	message := fmt.bprintf(buf[:], "%s: %v", operation, result)
	return engine.raise_error(r.errors, r.lost ? .Drop : .Fatal, message)
}

// SDL owns the window and its loader. Offscreen rendering needs neither a
// video driver nor a window-system extension.
start :: proc(r: ^Renderer, errors: ^engine.Errors, window: ^sdl.Window, vsync := true, validation := false, textures:=Texture_Settings{picmip=1}) -> engine.Kind {
	r^ = {gamma=1,textures=textures, errors = errors, window = window, vsync = vsync, dirty = true}
	app := vk.ApplicationInfo{sType = .APPLICATION_INFO, pApplicationName = "iOdinquake3", apiVersion = vk.API_VERSION_1_2}
	info := vk.InstanceCreateInfo{sType = .INSTANCE_CREATE_INFO, pApplicationInfo = &app}
	layer: cstring = "VK_LAYER_KHRONOS_validation"
	if validation {
		info.enabledLayerCount, info.ppEnabledLayerNames = 1, &layer
	}
	address: rawptr
	if window != nil {
		address = cast(rawptr)sdl.Vulkan_GetVkGetInstanceProcAddr()
		info.ppEnabledExtensionNames = sdl.Vulkan_GetInstanceExtensions(&info.enabledExtensionCount)
		if info.ppEnabledExtensionNames == nil { return fail(r, "SDL Vulkan extensions unavailable") }
	} else {
		name := ODIN_OS == .Windows ? "vulkan-1.dll" : "libvulkan.so.1"
		lib, ok := dynlib.load_library(name)
		if !ok { return fail(r, "Vulkan loader not found") }
		r.library = lib
		address = dynlib.symbol_address(lib, "vkGetInstanceProcAddr")
	}
	if address == nil { return fail(r, "Vulkan entry point not found") }
	vk.load_proc_addresses_global(address)
	version: u32
	if vk.EnumerateInstanceVersion == nil || vk.EnumerateInstanceVersion(&version) != .SUCCESS ||
	   version < vk.API_VERSION_1_2 { return fail(r, "Vulkan 1.2 required") }
	check(r, vk.CreateInstance(&info, nil, &r.instance), "CreateInstance") or_return
	vk.load_proc_addresses_instance(r.instance)
	if window != nil && !sdl.Vulkan_CreateSurface(window, r.instance, nil, &r.surface) {
		return fail(r, string(sdl.GetError()))
	}
	create_device(r) or_return
	pool := vk.CommandPoolCreateInfo{sType = .COMMAND_POOL_CREATE_INFO, queueFamilyIndex = r.graphics, flags = {.RESET_COMMAND_BUFFER}}
	check(r, vk.CreateCommandPool(r.device, &pool, nil, &r.pool), "CreateCommandPool") or_return
	cache := vk.PipelineCacheCreateInfo{sType = .PIPELINE_CACHE_CREATE_INFO}
	check(r, vk.CreatePipelineCache(r.device, &cache, nil, &r.cache), "CreatePipelineCache") or_return
	if window != nil {
		fence := vk.FenceCreateInfo{sType = .FENCE_CREATE_INFO}
		check(r, vk.CreateFence(r.device, &fence, nil, &r.acquire), "Acquire fence") or_return
	}
	for &frame in r.frames {
		make_frame(r, &frame) or_return
	}
	init_ring(r) or_return
	return create_bindings(r)
}

has_swapchain :: proc(p: vk.PhysicalDevice) -> bool {
	n: u32
	if vk.EnumerateDeviceExtensionProperties(p, nil, &n, nil) != .SUCCESS { return false }
	ext := make([]vk.ExtensionProperties, n)
	defer delete(ext)
	if vk.EnumerateDeviceExtensionProperties(p, nil, &n, raw_data(ext)) != .SUCCESS { return false }
	return includes_swapchain(ext[:n])
}

includes_swapchain :: proc(ext: []vk.ExtensionProperties) -> bool {
	for &e in ext {
		// Vulkan specifies a NUL-terminated name. Bytes after it need not be zero.
		name := strings.truncate_to_byte(string(e.extensionName[:]), 0)
		if name == vk.KHR_SWAPCHAIN_EXTENSION_NAME { return true }
	}
	return false
}

create_device :: proc(r: ^Renderer) -> engine.Kind {
	n: u32
	check(r, vk.EnumeratePhysicalDevices(r.instance, &n, nil), "EnumeratePhysicalDevices") or_return
	if n == 0 { return fail(r, "No Vulkan device") }
	devices := make([]vk.PhysicalDevice, n)
	defer delete(devices)
	check(r, vk.EnumeratePhysicalDevices(r.instance, &n, raw_data(devices)), "EnumeratePhysicalDevices") or_return
	best := -1
	for p in devices[:n] {
		props: vk.PhysicalDeviceProperties
		vk.GetPhysicalDeviceProperties(p, &props)
		if props.apiVersion < vk.API_VERSION_1_2 { continue }
		if r.window != nil {
			if !has_swapchain(p) { continue }
			count: u32
			res := vk.GetPhysicalDeviceSurfaceFormatsKHR(p, r.surface, &count, nil)
			if res == .ERROR_SURFACE_LOST_KHR { return check(r, res, "SurfaceFormats") }
			if !surface_changed(res) && (res != .SUCCESS || count == 0) { continue }
		}
		depth := vk.Format.UNDEFINED
		for format in ([]vk.Format{.D32_SFLOAT_S8_UINT, .D24_UNORM_S8_UINT, .D32_SFLOAT, .D16_UNORM}) {
			fp: vk.FormatProperties
			vk.GetPhysicalDeviceFormatProperties(p, format, &fp)
			if .DEPTH_STENCIL_ATTACHMENT in fp.optimalTilingFeatures {
				depth = format
				break
			}
		}
		if depth == .UNDEFINED { continue }
		count: u32
		vk.GetPhysicalDeviceQueueFamilyProperties(p, &count, nil)
		families := make([]vk.QueueFamilyProperties, count)
		defer delete(families)
		vk.GetPhysicalDeviceQueueFamilyProperties(p, &count, raw_data(families))
		g, w := count, count
		for family, i in families {
			can_draw := .GRAPHICS in family.queueFlags
			supported: b32 = true
			if r.window != nil {
				res := vk.GetPhysicalDeviceSurfaceSupportKHR(p, u32(i), r.surface, &supported)
				if res == .ERROR_SURFACE_LOST_KHR { return check(r, res, "SurfaceSupport") }
				if res != .SUCCESS { continue }
			}
			if can_draw { g = u32(i) }
			if supported { w = u32(i) }
			if can_draw && supported { break }
		}
		if g == count || w == count { continue }
		score := (props.deviceType == .DISCRETE_GPU ? 4 : 0) + (g == w ? 1 : 0)
		if score > best {
			best = score
			r.graphics, r.present, r.depth_format = g, w, depth
			r.physical, r.properties = p, props
			r.timestamp_bits = families[g].timestampValidBits
		}
	}
	if best < 0 { return fail(r, "No compatible Vulkan 1.2 graphics queue and depth format") }
	priority: f32 = 1
	queues: [2]vk.DeviceQueueCreateInfo
	for &q, i in queues {
		q = {sType = .DEVICE_QUEUE_CREATE_INFO, queueFamilyIndex = i == 0 ? r.graphics : r.present,
		     queueCount = 1, pQueuePriorities = &priority}
	}
	info := vk.DeviceCreateInfo{sType = .DEVICE_CREATE_INFO, pQueueCreateInfos = &queues[0],
	                            queueCreateInfoCount = r.graphics == r.present ? 1 : 2}
	features:vk.PhysicalDeviceFeatures
	if r.textures.anisotropy>1 {
		supported:vk.PhysicalDeviceFeatures
		vk.GetPhysicalDeviceFeatures(r.physical,&supported)
		features.samplerAnisotropy=supported.samplerAnisotropy
		if !features.samplerAnisotropy do r.textures.anisotropy=0
		info.pEnabledFeatures=&features
	}
	ext: cstring = vk.KHR_SWAPCHAIN_EXTENSION_NAME
	if r.window != nil {
		info.enabledExtensionCount = 1
		info.ppEnabledExtensionNames = &ext
	}
	check(r, vk.CreateDevice(r.physical, &info, nil, &r.device), "CreateDevice") or_return
	vk.load_proc_addresses_device(r.device)
	vk.GetDeviceQueue(r.device, r.graphics, 0, &r.queue)
	vk.GetDeviceQueue(r.device, r.present, 0, &r.present_queue)
	vk.GetPhysicalDeviceMemoryProperties(r.physical, &r.memory)
	return .None
}

make_frame :: proc(r: ^Renderer, f: ^Frame) -> engine.Kind {
	info := vk.CommandBufferAllocateInfo{sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = r.pool, commandBufferCount = 1, level = .PRIMARY}
	check(r, vk.AllocateCommandBuffers(r.device, &info, &f.cmd), "AllocateCommandBuffers") or_return
	fence := vk.FenceCreateInfo{sType = .FENCE_CREATE_INFO, flags = {.SIGNALED}}
	check(r, vk.CreateFence(r.device, &fence, nil, &f.done), "CreateFence") or_return
	return .None
}

release_frame :: proc(d: vk.Device, f: Frame) {
	vk.DestroyFence(d, f.done, nil)
}

// Safe after partial initialization and on the device-lost path. Command
// buffers go away together with their pool, before the objects they recorded.
shutdown :: proc(r: ^Renderer) {
	d := r.device
	if d != nil {
		_ = vk.DeviceWaitIdle(d)
		if r.timing_pool != 0 do vk.DestroyQueryPool(d, r.timing_pool, nil)
		vk.DestroyFence(d, r.acquire, nil)
		vk.DestroyCommandPool(d, r.pool, nil)
		for frame in r.frames do release_frame(d, frame)
		for slot in r.upload.slots do release_frame(d, slot)
		destroy_target(r)
		free_map(r)
		vk.DestroyPipelineCache(d, r.cache, nil)
		for pool in r.pools do vk.DestroyDescriptorPool(d, pool, nil)
		delete(r.pools)
		vk.DestroyPipelineLayout(d, r.layout, nil)
		vk.DestroyDescriptorSetLayout(d, r.set_layout, nil)
		vk.DestroySampler(d, r.sampler, nil)
		vk.DestroySampler(d,r.edge,nil)
		vk.DestroySampler(d,r.linear,nil)
		vk.DestroySampler(d,r.linear_edge,nil)
		for pic in r.pictures do destroy_image(d, pic.image)
		delete(r.pictures)
		free_arena(d, &r.images)
		free_buffer(d, &r.upload.buffer)
		vk.DestroyDevice(d, nil)
	}
	if r.surface != 0 do sdl.Vulkan_DestroySurface(r.instance, r.surface, nil)
	if r.instance != nil do vk.DestroyInstance(r.instance, nil)
	if r.library != nil do dynlib.unload_library(r.library)
	r^ = {}
}

// The UI caches this at startup. Report the selected format, including
// machines on which only a depth attachment was available.
device_config :: proc(r:^Renderer,cfg:^api.Config) {
	p:=&r.properties
	cfg.renderer,cfg.vendor,cfg.version={},{},{}
	copy(cfg.renderer[:],strings.truncate_to_byte(string(p.deviceName[:]),0))
	fmt.bprintf(cfg.vendor[:],"PCI vendor %04x",p.vendorID)
	fmt.bprintf(cfg.version[:],"Vulkan %d.%d.%d",(p.apiVersion>>22)&127,(p.apiVersion>>12)&1023,p.apiVersion&4095)
	cfg.max_texture_size=i32(p.limits.maxImageDimension2D)
	cfg.depth_bits=r.depth_format==.D16_UNORM ? 16 : r.depth_format==.D24_UNORM_S8_UINT ? 24 : 32
	cfg.stencil_bits=has_stencil(r) ? 8 : 0
}
