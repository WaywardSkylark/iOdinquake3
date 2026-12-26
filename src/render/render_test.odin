// SPDX-License-Identifier: GPL-2.0-or-later
package render

import "core:mem"
import "core:image"
import "core:image/jpeg"
import "core:image/png"
import "core:image/tga"
import "core:os"
import "core:testing"
import vk "vendor:vulkan"
import engine "../core"
import fs "../files"
import ms "mapscene"

@(test)
picture_order :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "pictures-*", context.allocator)
	testing.expect(t, err == nil)
	if err != nil { return }
	defer delete(root)
	defer os.remove_all(root)
	errors: engine.Errors
	files: fs.System
	fs.init(&files, &errors, root)
	defer fs.destroy(&files)
	img := image.Image{width = 16, height = 16, depth = 8, channels = 3}
	img.pixels = make([dynamic]byte, 16*16*3)
	defer delete(img.pixels)
	for name, i in ([3]string{"baseq3/pic.tga", "baseq3/pic.jpg", "baseq3/pic.png"}) {
		for &b, j in img.pixels do b = j%3 == i ? 240 : 0
		encoded: [dynamic]byte
		defer delete(encoded)
		switch i {
		case 0: testing.expect(t, tga.save_to_buffer(&encoded, &img) == nil)
		case 1: testing.expect(t, jpeg.save_to_buffer(&encoded, &img) == nil)
		case 2: testing.expect(t, png.save_to_buffer(&encoded, &img) == nil)
		}
		testing.expect(t, fs.write_home(&files, name, encoded[:]) == .None)
		if i == 1 { testing.expect(t, fs.write_home(&files, "baseq3/other.jpg", encoded[:]) == .None) }
	}
	testing.expect(t, fs.add_game(&files, root, "baseq3") == .None)
	for name, i in ([3]string{"pic", "other.tga", "pic.png"}) {
		p, ok, kind := load_picture(&files, name)
		defer delete(p.rgba)
		testing.expect(t, ok && kind == .None && p.width == 16 && p.height == 16 &&
		                  len(p.rgba) == 16*16*4 && p.rgba[i] > 220 && p.rgba[3] == 255, name)
	}
	p, ok, kind := load_picture(&files, "absent")
	defer delete(p.rgba)
	testing.expect(t, !ok && kind == .None && len(p.rgba) == 16*16*4 && errors.pending == .None)
}

@(test)
odd_mip_chain :: proc(t: ^testing.T) {
	data: [5*3*4]byte
	for &v, i in data do v = i%4 == 3 ? 255 : byte(i/4)
	w, h := reduce(data[:], 5, 3)
	testing.expect(t, w == 2 && h == 1 && data[0] == 6 && data[4] == 8)
	w, h = reduce(data[:], w, h)
	testing.expect(t, w == 1 && h == 1 && data[0] == 7 && data[3] == 255)
}

@(test)
skipped_frame_and_device_loss :: proc(t: ^testing.T) {
	e: engine.Engine
	r := Renderer{errors = &e.errors}
	drawn, kind := frame(&r, {}, nil)
	testing.expect(t, !drawn && kind == .None && r.next == 0)
	testing.expect(t, check(&r, .ERROR_DEVICE_LOST, "test") == .Drop && r.lost)
	shutdown(&r)
	shutdown(&r)
	testing.expect(t, engine.finish_frame(&e, 1000) == .Drop && e.errors.pending == .None)
}

@(test)
complete_shader_modules :: proc(t: ^testing.T) {
	modules := [2][]byte{#load("shaders/scene.vert.spv"), #load("shaders/scene.frag.spv")}
	for bytes in modules {
		words := shader_words(bytes)
		defer delete(words)
		testing.expect(t, len(words)*4 == len(bytes) && words[0] == 0x07230203)
		testing.expect(t, string(mem.slice_to_bytes(words)) == string(bytes))
	}
}

@(test)
surface_retry_and_restart :: proc(t: ^testing.T) {
	e: engine.Engine
	r := Renderer{errors = &e.errors}
	testing.expect(t, surface_error(&r, .ERROR_OUT_OF_DATE_KHR, "size") == .None)
	testing.expect(t, r.dirty && !r.lost && e.errors.pending == .None)
	r.dirty = false
	testing.expect(t, surface_error(&r, .ERROR_FULL_SCREEN_EXCLUSIVE_MODE_LOST_EXT, "present") == .None)
	testing.expect(t, r.dirty && !r.lost && e.errors.pending == .None)
	testing.expect(t, surface_error(&r, .ERROR_SURFACE_LOST_KHR, "modes") == .Drop)
	testing.expect(t, r.lost && engine.finish_frame(&e, 1000) == .Drop)
}

@(test)
oversize_header :: proc(t: ^testing.T) {
	bytes: [18]byte
	bytes[2], bytes[16] = 2, 24
	for i in 12..<16 do bytes[i] = 255
	p, ok := decode(bytes[:], "tga")
	testing.expect(t, !ok && p.rgba == nil)
}

@(test)
movie_poster :: proc(t:^testing.T) {
	// One 16x16 frame, a single neutral codebook entry and four VQ blocks.
	data:=[56]byte{0x84,0x10,255,255,255,255,30,0,
		1,16,8,0,0,0,0,0,16,0,16,0,8,0,4,0,
		2,16,10,0,0,0,1,1,120,120,120,120,128,128,0,0,0,0,
		17,16,6,0,0,0,0,0,0,170,0,0,0,0}
	p,ok:=first_frame(data[:])
	defer delete(p.rgba)
	testing.expect(t,ok && p.width==16 && p.height==16 && len(p.rgba)==1024 && p.rgba[3]==255)
	_,bad:=first_frame(data[:32])
	testing.expect(t,!bad)
}

@(test)
round_before_picmip :: proc(t:^testing.T) {
	data:[3*5*4]byte
	for &x,i in data do x=byte(i)
	p:=Pixels{3,5,data[:]}
	round_picture(&p)
	testing.expect(t,p.width==2 && p.height==4 && len(p.rgba)==32)
	// Source column pairs (0,1), (1,2) and row pairs (0,0),
	// (1,2), (2,3), (4,4) include both in-place and separated reads.
	for first,y in ([4]int{2,20,32,50}) {
		for i in 0..<8 do testing.expect(t,p.rgba[y*8+i]==byte(first+i))
	}
}

@(test)
picmip_uses_rounded_dimensions :: proc(t:^testing.T) {
	data:=make([]byte,66*640*4)
	defer delete(data)
	for &b in data do b=137
	base:=picture_base({66,640,data},true,1)
	testing.expect(t,base.width==32 && base.height==256 && len(base.rgba)==32*256*4)
	testing.expect(t,base.rgba[len(base.rgba)-1]==137)
}

@(test)
view_rect_is_cut_at_target :: proc(t: ^testing.T) {
	size := vk.Extent2D{640, 480}
	testing.expect(t, visible_rect(10, 20, 100, 50, size) == vk.Rect2D{{10, 20}, {100, 50}})
	testing.expect(t, visible_rect(400, -40, 300, 440, size) == vk.Rect2D{{400, 0}, {240, 400}})
	testing.expect(t, visible_rect(400, -40, 320, 560, size) == vk.Rect2D{{400, 0}, {240, 480}})
	testing.expect(t, visible_rect(-50, -50, 50, 50, size) == vk.Rect2D{{0, 0}, {0, 0}})
	testing.expect(t, visible_rect(700, 500, 50, 50, size) == vk.Rect2D{{640, 480}, {0, 0}})
}

@(test)
swapchain_extension_name :: proc(t: ^testing.T) {
	ext: [2]vk.ExtensionProperties
	copy(ext[0].extensionName[:], "VK_KHR_swapchain_mutable_format")
	testing.expect(t, !includes_swapchain(ext[:]))
	copy(ext[1].extensionName[:], "VK_KHR_swapchain")
	testing.expect(t, includes_swapchain(ext[:]))
	ext[1].extensionName[len(vk.KHR_SWAPCHAIN_EXTENSION_NAME)+1] = 0xff
	testing.expect(t, includes_swapchain(ext[:]))
}

@(test)
presentation_limits :: proc(t: ^testing.T) {
	caps := vk.SurfaceCapabilitiesKHR{minImageCount=2}
	testing.expect(t, FRAME_COUNT==2)
	testing.expect(t, image_count(.FIFO,caps)==3)
	testing.expect(t, image_count(.MAILBOX,caps)==3)
	testing.expect(t, image_count(.IMMEDIATE,caps)==3)
	caps.maxImageCount=2
	testing.expect(t, image_count(.FIFO,caps)==2)
	testing.expect(t, image_count(.MAILBOX,caps)==2)
	caps.minImageCount,caps.maxImageCount=3,0
	testing.expect(t, image_count(.IMMEDIATE,caps)==4)
	testing.expect(t, image_count(.FIFO,caps)==3)
	modes := []vk.PresentModeKHR{.FIFO,.MAILBOX,.IMMEDIATE}
	testing.expect(t, unthrottled_mode(modes)==.IMMEDIATE)
	testing.expect(t, unthrottled_mode(modes[:2])==.MAILBOX)
	testing.expect(t, unthrottled_mode(modes[:1])==.FIFO)
}

@(test)
wait_without_window :: proc(t: ^testing.T) {
	r:Renderer
	testing.expect(t, wait_frame(&r)==.None && r.target.pending==.Idle)
	r.target.pending=.Ready
	drawn,kind:=frame(&r,{},nil)
	testing.expect(t, !drawn && kind==.None && r.target.pending==.Idle && r.dirty)
}

@(test)
window_pixels :: proc(t:^testing.T) {
	pixels:[16*16][4]byte
	for &p,i in pixels do p=i<128 ? [4]byte{0,0,255,255} : [4]byte{255,0,0,255}
	target:=Target{format=.B8G8R8A8_UNORM,size={16,16},can_capture=true}
	target.readback.mapped=&pixels[0]
	for jpg in ([]bool{false,true}) {
		data:[dynamic]byte
		defer delete(data)
		testing.expect(t,encode_frame(&target,jpg,90,&data))
		p,ok:=decode(data[:],jpg ? "jpg" : "tga")
		defer delete(p.rgba)
		testing.expect(t,ok && p.width==16 && p.height==16 && p.rgba[0]>240 && p.rgba[255*4+2]>240)
	}
}

@(test)
display_correction :: proc(t:^testing.T) {
	r:=Renderer{gamma=1}
	s:ms.Scene
	r.level.scene=&s
	testing.expect(t,!needs_gamma(&r))
	s.settings.overbright=1
	testing.expect(t,needs_gamma(&r))
	set_gamma(&r,1.6)
	testing.expect(t,!r.dirty && needs_gamma(&r))
	set_gamma(&r,1)
	testing.expect(t,!r.dirty && needs_gamma(&r))
	s.settings.overbright=0
	set_gamma(&r,1.6)
	testing.expect(t,r.dirty && needs_gamma(&r))
}

@(test)
wrapped_mips :: proc(t:^testing.T) {
	data:[4*4*4]byte
	data[0]=255
	data[4*15+3]=255
	simple:=data
	_=picture_base({4,4,simple[:]},true,1)
	testing.expect(t,simple[0]==63)
	base:=picture_base({4,4,data[:]},true,1,true)
	testing.expect(t,base.width==2 && base.height==2)
	for expected,i in ([4]byte{28,14,14,7}) {
		testing.expect(t,data[4*i]==expected && data[4*(3-i)+3]==expected)
	}
	w,h:=reduce(base.rgba,2,2,true,true)
	testing.expect(t,w==1 && h==1 && data[0]==15 && data[3]==15)
	for size in ([2][2]int{{1,4},{4,1}}) {
		tail:=[16]byte{0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15}
		p:=picture_base({size.x,size.y,tail[:]},true,1,true)
		testing.expect(t,len(p.rgba)==8 && p.rgba[0]==0 && p.rgba[7]==7)
	}
}

@(test)
sky_depth_range :: proc(t:^testing.T) {
	vp:=vk.Viewport{maxDepth=1}
	testing.expect(t,set_depth_range(&vp,true,false))
	testing.expect(t,vp.minDepth==1 && vp.maxDepth==1)
	testing.expect(t,!set_depth_range(&vp,true,false))
	testing.expect(t,set_depth_range(&vp,false,true))
	testing.expect(t,vp.minDepth==0 && vp.maxDepth==0.3)
	testing.expect(t,set_depth_range(&vp,false,false))
	testing.expect(t,vp.minDepth==0 && vp.maxDepth==1)
}

@(test)
single_level_filter :: proc(t:^testing.T) {
	r:=Renderer{sampler=1,edge=2,linear=3,linear_edge=4}
	atlas:=Texture{levels=1}
	video:=Texture{levels=1,edge=true}
	world:=Texture{levels=5}
	testing.expect(t,picture_sampler(&r,&atlas)==3 && picture_sampler(&r,&video)==4)
	testing.expect(t,picture_sampler(&r,&world)==1)
	r.sampler,r.edge=5,6
	testing.expect(t,picture_sampler(&r,&atlas)==3 && picture_sampler(&r,&video)==4)
	testing.expect(t,picture_sampler(&r,&world)==5)
}

@(test)
geometry_copy_is_atomic :: proc(t:^testing.T) {
	a,b:=[4]byte{},[4]byte{}
	ib:=Buffer{mapped=&a[0],mapped_size=4}
	vb:=Buffer{mapped=&b[0],mapped_size=4}
	ok:=[]byte{1,2,3,4}
	long:=[]byte{5,6,7,8,9}
	testing.expect(t,!copy_geometry(&ib,&vb,long,ok))
	testing.expect(t,!copy_geometry(&ib,&vb,ok,long))
	testing.expect(t,a==[4]byte{} && b==[4]byte{})
	testing.expect(t,copy_geometry(&ib,&vb,ok,ok))
	testing.expect(t,a==[4]byte{1,2,3,4} && b==a)
}

@(test)
default_image :: proc(t:^testing.T) {
	p:=grid()
	defer delete(p.rgba)
	testing.expect(t,p.width==16 && p.height==16)
	if p.width!=16 || p.height!=16 {return}
	for y in 0..<16 {
		for x in 0..<16 {
			v:=byte(x==0 || y==0 || x==15 || y==15 ? 255 : 32)
			for i in 0..<4 do testing.expect(t,p.rgba[(y*16+x)*4+i]==v)
		}
	}
}

@(test)
texture_intensity :: proc(t:^testing.T) {
	data:=[8]byte{0,60,200,49,4,127,128,128}
	intensify(data[:],1.5)
	testing.expect(t,data==[8]byte{0,90,255,49,6,190,192,128})
}

@(test)
multisample_selection :: proc(t:^testing.T) {
	mask:=vk.SampleCountFlags{._1,._4,._8}
	testing.expect(t,sample_count(0,mask)=={._1})
	testing.expect(t,sample_count(2,mask)=={._1})
	testing.expect(t,sample_count(3,mask)=={._4})
	testing.expect(t,sample_count(64,mask)=={._8})
}

@(test)
overdraw_counts :: proc(t:^testing.T) {
	testing.expect(t,stencil_average([]byte{0,1,2,4})==1.75)
}
