// SPDX-License-Identifier: GPL-2.0-or-later
package render

import "core:image"
import "core:image/png"
import "core:math/linalg"
import vk "vendor:vulkan"
import sdl "vendor:sdl3"
import engine "../core"

Draw :: struct {
	picture: int,
	cube: bool,
	mvp: linalg.Matrix4f32,
}

record :: proc(r: ^Renderer, cmd: vk.CommandBuffer, a: ^Attachment, draws: []Draw) {
	t := &r.target
	clear: [2]vk.ClearValue
	clear[0].color.float32 = {0.035, 0.052, 0.11, 1}
	if r.level.scene!=nil {
		clear[0].color.float32={0,0,0,1}
		if r.level.scene.settings.clear_color do clear[0].color.float32={1,0,0.5,1}
	}
	clear[1].depthStencil = {1, 0}
	area := vk.Rect2D{extent = t.size}
	info := vk.RenderPassBeginInfo{sType = .RENDER_PASS_BEGIN_INFO, renderPass = t.pass, framebuffer = a.framebuffer,
		renderArea = area, clearValueCount = 2, pClearValues = &clear[0]}
	if r.timing_pool != 0 {
		vk.CmdResetQueryPool(cmd, r.timing_pool, 0, 2)
		vk.CmdWriteTimestamp(cmd, {.TOP_OF_PIPE}, r.timing_pool, 0)
	}
	vk.CmdBeginRenderPass(cmd, &info, .INLINE)
	if r.level.scene==nil do vk.CmdBindPipeline(cmd, .GRAPHICS, t.pipeline)
	vp := vk.Viewport{width = f32(t.size.width), height = f32(t.size.height), maxDepth = 1}
	vk.CmdSetViewport(cmd, 0, 1, &vp)
	vk.CmdSetScissor(cmd, 0, 1, &area)
	if r.level.scene != nil { draw_map(r, cmd) }
	for draw in draws {
		if draw.picture < 0 || draw.picture >= len(r.pictures) { continue }
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.layout, 0, 1, &r.pictures[draw.picture].set, 0, nil)
		mvp := draw.mvp
		vk.CmdPushConstants(cmd, r.layout, {.VERTEX}, 0, size_of(mvp), &mvp)
		if draw.cube { vk.CmdDraw(cmd, 36, 1, 0, 0) }
		else { vk.CmdDraw(cmd, 6, 1, 36, 0) }
	}
	vk.CmdEndRenderPass(cmd)
	if t.measure do read_stencil(t,cmd,a.depth.handle)
	if t.gamma.pass!=0 do gamma_draw(r,cmd,a)
	if r.capture && t.can_capture do capture_frame(t,cmd,a.color.handle)
	if r.timing_pool != 0 {
		vk.CmdWriteTimestamp(cmd, {.BOTTOM_OF_PIPE}, r.timing_pool, 1)
	} else if r.window == nil {
		copy_info := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			imageExtent = {t.size.width, t.size.height, 1}}
		vk.CmdCopyImageToBuffer(cmd, a.color.handle, .TRANSFER_SRC_OPTIMAL, t.readback.handle, 1, &copy_info)
		barrier := vk.MemoryBarrier{sType = .MEMORY_BARRIER, srcAccessMask = {.TRANSFER_WRITE}, dstAccessMask = {.HOST_READ}}
		vk.CmdPipelineBarrier(cmd, {.TRANSFER}, {.HOST}, {}, 1, &barrier, 0, nil, 0, nil)
	}
}

// Call after rate limiting, before sampling the game clock and input.
// A menu or level transition may skip drawing or replace the device.
// Only one acquisition may be outstanding on a given swapchain.
wait_frame :: proc(r: ^Renderer) -> engine.Kind {
	if r.window == nil || r.device == nil || r.target.pending != .Idle { return .None }
	prepare_target(r) or_return
	if r.dirty || .MINIMIZED in sdl.GetWindowFlags(r.window) {
		r.target.pending = .Skip
		return .None
	}
	return acquire_image(r)
}

acquire_image :: proc(r: ^Renderer) -> engine.Kind {
	t := &r.target
	wait(r, &r.frames[r.next]) or_return
	// FIFO can return an index before the display releases the image.
	// Wait for release before sampling input. In unthrottled modes the
	// GPU waits at color output while the CPU prepares the next frame.
	fence: vk.Fence
	if t.mode == .FIFO {
		fence = r.acquire
		check(r, vk.ResetFences(r.device, 1, &fence), "Reset acquire fence") or_return
	}
	result := vk.AcquireNextImageKHR(r.device, t.swapchain, 50_000_000, t.ready[r.next], fence, &t.index)
	#partial switch result {
	case .TIMEOUT, .NOT_READY:
		t.pending = .Skip
		return .None
	case .ERROR_OUT_OF_DATE_KHR, .ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT:
		r.dirty = true
		t.pending = .Skip
		return .None
	case .SUBOPTIMAL_KHR: t.suboptimal = true
	case: check(r, result, "AcquireNextImage") or_return
	}
	if fence != 0 do check(r, vk.WaitForFences(r.device, 1, &fence, true, max(u64)), "Wait for image") or_return
	t.pending = .Ready
	return .None
}

// A skipped frame leaves the submission fence signaled. If an event
// invalidates a prepared image, retire its chain at the next resize.
frame :: proc(r: ^Renderer, size: vk.Extent2D, draws: []Draw) -> (drawn: bool, kind: engine.Kind) {
	t := &r.target
	if size.width == 0 || size.height == 0 || (r.window != nil && .MINIMIZED in sdl.GetWindowFlags(r.window)) {
		if t.pending == .Ready do r.dirty = true
		t.pending = .Idle
		return false, .None
	}
	if t.measure!=measure(r) do r.dirty=true
	if r.window != nil {
		if t.pending == .Idle {
			if r.dirty do resize(r, size) or_return
			if r.dirty { return false, .None }
			acquire_image(r) or_return
		}
		ready := t.pending == .Ready
		t.pending = .Idle
		if !ready || r.dirty { return false, .None }
		r.dirty = t.suboptimal
	} else {
		if r.dirty || t.size != size do resize(r, size) or_return
		wait(r, &r.frames[r.next]) or_return
	}
	flush_uploads(r) or_return
	f := &r.frames[r.next]
	index := t.index
	a := &t.attachments[index]
	if r.capture && t.can_capture && t.readback.mapped==nil {
		mapped_buffer(r,&t.readback,vk.DeviceSize(t.size.width)*vk.DeviceSize(t.size.height)*4,{.TRANSFER_DST}) or_return
	}
	begin(r, f) or_return
	record(r, f.cmd, a, draws)
	submit(r, f, a.finished, t.ready[r.next]) or_return
	r.next = (r.next+1)%FRAME_COUNT
	if t.measure {
		wait(r,f) or_return
		n:=int(t.size.width)*int(t.size.height)
		t.overdraw=stencil_average((cast([^]byte)t.stencil.mapped)[:n])
	}
	if r.window != nil {
		info := vk.PresentInfoKHR{sType = .PRESENT_INFO_KHR, swapchainCount = 1, pSwapchains = &t.swapchain,
			pImageIndices = &index, waitSemaphoreCount = 1, pWaitSemaphores = &a.finished}
		result := vk.QueuePresentKHR(r.present_queue, &info)
		if r.capture && t.can_capture do wait(r,f) or_return
		if result == .SUBOPTIMAL_KHR || surface_changed(result) {
			r.dirty = true
			return result == .SUBOPTIMAL_KHR, .None
		}
		check(r, result, "QueuePresent") or_return
	} else {
		wait(r, f) or_return
	}
	return true, .None
}

save_png :: proc(r: ^Renderer, path: string) -> engine.Kind {
	t := &r.target
	if t.readback.mapped == nil { return fail(r, "No offscreen frame") }
	img := image.Image{width = int(t.size.width), height = int(t.size.height), channels = 4, depth = 8}
	n := img.width*img.height*4
	img.pixels = make([dynamic]byte, n)
	defer delete(img.pixels)
	copy(img.pixels[:], (cast([^]byte)t.readback.mapped)[:n])
	// Blend alpha is framebuffer state, not screenshot transparency.
	if r.level.scene!=nil {
		for i:=3;i<n;i+=4 do img.pixels[i]=255
	}
	if png.save_to_file(path, &img) != nil { return fail(r, "Cannot write PNG") }
	return .None
}

// A timed offscreen frame waits for completion as usual, skipping readback.
// Window submissions overlap and cannot share this pair of queries.
time_offscreen :: proc(r: ^Renderer) -> engine.Kind {
	if r.window != nil || r.timestamp_bits == 0 { return fail(r, "Offscreen timestamps unavailable") }
	if r.timing_pool != 0 { return .None }
	info := vk.QueryPoolCreateInfo{sType = .QUERY_POOL_CREATE_INFO, queryType = .TIMESTAMP, queryCount = 2}
	return check(r, vk.CreateQueryPool(r.device, &info, nil, &r.timing_pool), "CreateQueryPool")
}

gpu_ms :: proc(r: ^Renderer) -> (ms: f64, kind: engine.Kind) {
	if r.timing_pool == 0 { return 0, fail(r, "Frame timer disabled") }
	t: [2]u64
	check(r, vk.GetQueryPoolResults(r.device, r.timing_pool, 0, 2, size_of(t), &t, 8, {._64}), "Frame timestamps") or_return
	mask := max(u64) >> (64-r.timestamp_bits)
	return f64((t[1]-t[0]) & mask)*f64(r.properties.limits.timestampPeriod)/1e6, .None
}
