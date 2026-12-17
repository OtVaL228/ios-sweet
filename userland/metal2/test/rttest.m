/* rttest: a render target over an IOSurface whose rows freedreno does not take (432 bytes for 100 BGRA texels; backboardd's
 * 1125x2436 capture surface has 4512): a pass clears it blue, a second one loads it and draws the left half red. PASS when
 * the surface's bytes read red on the left and blue on the right, on every row. Shader: rt.metal (rttest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <stdio.h>
#include "rttest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 100, H = 50, ROW = 432;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)@{(id)kIOSurfaceWidth: @(W), (id)kIOSurfaceHeight: @(H),
			(id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(ROW), (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241)});
		if (!s) { printf("FAIL surface\n"); return 1; }
		printf("surface rows %zu bytes\n", IOSurfaceGetBytesPerRow(s));
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
		id<MTLTexture> t = [dev newTextureWithDescriptor:td iosurface:s plane:0];
		if (!t) { printf("FAIL texture over the surface refused\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kRtTest, kRtTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"rt_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"rt_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		for (int pass = 0; pass < 2; pass++) {
			id<MTLCommandBuffer> cb = [q commandBuffer];
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = t; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			rp.colorAttachments[0].loadAction = pass == 0 ? MTLLoadActionClear : MTLLoadActionLoad;
			rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1);
			id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
			if (pass == 1) { [en setRenderPipelineState:ps]; [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6]; }
			[en endEncoding];
			[cb commit]; [cb waitUntilCompleted];
			if (cb.error) printf("pass %d error: %s\n", pass, cb.error.description.UTF8String);
		}
		IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
		const uint8_t *b = IOSurfaceGetBaseAddress(s);
		int good = 0;
		for (int y = 0; y < H; y++)
			for (int x = 0; x < W; x += W - 1) {
				uint32_t v; memcpy(&v, b + y * ROW + x * 4, 4);
				good += x == 0 ? v == 0xffff0000u : v == 0xff0000ffu;
			}
		uint32_t l, r; memcpy(&l, b + 25 * ROW, 4); memcpy(&r, b + 25 * ROW + (W - 1) * 4, 4);
		IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
		printf("left %#010x right %#010x, %d/%d edge texels right: %s\n", l, r, good, 2 * H, good == 2 * H ? "PASS" : "FAIL");
		return good == 2 * H ? 0 : 1;
	}
}
