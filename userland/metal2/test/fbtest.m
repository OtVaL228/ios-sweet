/* fbtest: framebuffer fetch (a fragment function reading [[color(0)]]), as WebKit's path and blend pipelines use it.
 * A pass clears a BGRA target to (0.25, 0, 0.5) and draws twice a function that turns r into 1 - r and adds 0.5 to g:
 * after the first draw (0.75, 0.5, 0.5), after the second (0.25, 1, 0.5) when it read what the first wrote.
 * List "fbtest" in /var/local/mtl2-clients; RELISH_METAL=1/0 picks the driver. Shader: fb.metal (fbtest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "fbtest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 64, H = 32;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		printf("device %s\n", dev.name.UTF8String);
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kFbTest, kFbTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"fb_v"]; pd.fragmentFunction = [lib newFunctionWithName:getenv("FB_ID") ? @"fb_id_f" : @"fb_f"];
		const bool srgb = getenv("FB_SRGB") != NULL;   /* an sRGB target: the fetch reads Metal's decode of its bytes */
		const MTLPixelFormat fmt = srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
		pd.colorAttachments[0].pixelFormat = fmt;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0, 0.5, 1); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		if (cb.error) printf("command buffer error: %s\n", cb.error.description.UTF8String);
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		uint32_t v = px[(H / 2) * W + W / 2];
		int b = v & 255, g = (v >> 8) & 255, r = (v >> 16) & 255;
		bool ok = srgb ? true : (abs(r - 64) <= 3 && g >= 252 && abs(b - 128) <= 3);   /* sRGB: compare the drivers */
		printf("after two draws: r %d g %d b %d (want 64 255 128): %s\n", r, g, b, ok ? "PASS" : "FAIL");
		return ok ? 0 : 1;
	}
}
