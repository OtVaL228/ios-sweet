/* ycctest: a two-plane 4:2:0 video frame ('420v', BT.709 video range) through Metal as QuartzCore samples one: a
 * texture of format 500 over plane 0 of the IOSurface, sampled into a BGRA target and read back. The frame is solid
 * red (Y 63, Cb 102, Cr 240): PASS when the target reads red (233 under BT.601, which both drivers take: our IOSurface
 * keeps no IOSurfaceYCbCrMatrix value; 255 under BT.709); then blue written in place shows in the next command buffer. Bridge: YCbCr textures of its own; relish-metal: the
 * frontend's RGB conversion (convertedYCbCrTexture). List "ycctest" in /var/local/mtl2-clients;
 * RELISH_METAL=1/0 picks the driver. Shader: ycc.metal, embedded (ycctest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <stdio.h>
#include <string.h>
#include "ycctest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 64, H = 32;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		printf("device %s\n", dev.name.UTF8String);
		NSDictionary *p0 = @{(id)kIOSurfacePlaneWidth: @(W), (id)kIOSurfacePlaneHeight: @(H), (id)kIOSurfacePlaneBytesPerElement: @1,
			(id)kIOSurfacePlaneBytesPerRow: @256, (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @(256 * H)};
		NSDictionary *p1 = @{(id)kIOSurfacePlaneWidth: @(W / 2), (id)kIOSurfacePlaneHeight: @(H / 2), (id)kIOSurfacePlaneBytesPerElement: @2,
			(id)kIOSurfacePlaneBytesPerRow: @256, (id)kIOSurfacePlaneOffset: @(256 * H), (id)kIOSurfacePlaneSize: @(256 * H / 2)};
		NSDictionary *props = @{(id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H), (id)kIOSurfacePixelFormat: @((uint32_t)0x34323076),
			(id)kIOSurfaceAllocSize: @(16384), (id)kIOSurfacePlaneInfo: @[p0, p1], @"IOSurfaceYCbCrMatrix": @"ITU_R_709_2"};
		IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)props);
		if (!s) { printf("FAIL no surface\n"); return 1; }
		printf("surface %#x planes %zu rows %zu/%zu\n", IOSurfaceGetPixelFormat(s), IOSurfaceGetPlaneCount(s),
		       IOSurfaceGetBytesPerRowOfPlane(s, 0), IOSurfaceGetBytesPerRowOfPlane(s, 1));
		IOSurfaceSetValue(s, CFSTR("IOSurfaceYCbCrMatrix"), CFSTR("ITU_R_709_2"));
		IOSurfaceLock(s, 0, NULL);
		uint8_t *y = IOSurfaceGetBaseAddressOfPlane(s, 0), *c = IOSurfaceGetBaseAddressOfPlane(s, 1);
		for (int r = 0; r < H; r++) memset(y + r * IOSurfaceGetBytesPerRowOfPlane(s, 0), 63, W);
		for (int r = 0; r < H / 2; r++)
			for (int x = 0; x < W / 2; x++) { c[r * IOSurfaceGetBytesPerRowOfPlane(s, 1) + 2 * x] = 102; c[r * IOSurfaceGetBytesPerRowOfPlane(s, 1) + 2 * x + 1] = 240; }
		IOSurfaceUnlock(s, 0, NULL);
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)500 width:W height:H mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t = [dev newTextureWithDescriptor:td iosurface:s plane:0];
		printf("YCbCr texture %s\n", t ? "made" : "REFUSED");
		if (!t) return 1;
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kYccTest, kYccTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"t_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"t_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		for (int frame = 0; frame < 2; frame++) {
			if (frame == 1) {   /* the frame changes in place: blue (Y 32, Cb 240, Cr 118) must show in the next command buffer */
				IOSurfaceLock(s, 0, NULL);
				for (int r = 0; r < H; r++) memset(y + r * IOSurfaceGetBytesPerRowOfPlane(s, 0), 32, W);
				for (int r = 0; r < H / 2; r++)
					for (int x = 0; x < W / 2; x++) { c[r * IOSurfaceGetBytesPerRowOfPlane(s, 1) + 2 * x] = 240; c[r * IOSurfaceGetBytesPerRowOfPlane(s, 1) + 2 * x + 1] = 118; }
				IOSurfaceUnlock(s, 0, NULL);
			}
			id<MTLCommandBuffer> cb = [q commandBuffer];
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
			[en setRenderPipelineState:ps]; [en setFragmentTexture:t atIndex:0];
			[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
			[cb commit]; [cb waitUntilCompleted];
			uint32_t px[W * H];
			[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
			uint32_t v = px[(H / 2) * W + W / 2];
			int b = v & 255, g = (v >> 8) & 255, r = (v >> 16) & 255;
			bool ok = frame == 0 ? (r > 220 && g < 15 && b < 15) : (b > 240 && r < 15 && g < 15);
			printf("frame %d (%s): BGRA %#010x = r %d g %d b %d: %s\n", frame, frame ? "blue" : "red", v, r, g, b, ok ? "PASS" : "FAIL");
		}
	}
	return 0;
}
