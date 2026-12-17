/* h16test: half data read from setFragmentBytes and from a buffer at odd half offsets (Metal's half uniforms; relish-metal
 * with 16-bit uniform and push-constant loads, 2026-12-17). Prints three pixels; the drivers must agree. h16.metal. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include "h16test_metallib.h"

typedef struct { __fp16 a; __fp16 pad0; __fp16 b[4]; __fp16 c[2]; __fp16 d; __fp16 pad1; float e; } H; /* Metal's layout: half3 is 8 bytes, aligned 8 */

int main(void)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kH16Test, kH16Test_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"h16_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"h16_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		H x = {0}; x.a = 0.25; x.b[0] = 0.125; x.b[1] = 0.5; x.b[2] = 0.75; x.c[0] = 0.375; x.c[1] = 0.5; x.d = 0.875; x.e = 0.625f;
		id<MTLBuffer> yb = [dev newBufferWithLength:sizeof(H) * 2 options:MTLResourceStorageModeShared];
		H *y = yb.contents;
		y[0].d = 0.5; y[1].a = 0.125; y[1].b[0] = 0.5; y[1].b[2] = 0.625; y[1].c[1] = 0.75;
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:1 mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en setFragmentBytes:&x length:sizeof x atIndex:0];
		[en setFragmentBuffer:yb offset:0 atIndex:1];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		uint32_t px[4];
		[out getBytes:px bytesPerRow:16 fromRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0];
		for (int i = 0; i < 3; i++) printf("px%d: %3u %3u %3u %3u\n", i, px[i] & 255, (px[i] >> 8) & 255, (px[i] >> 16) & 255, px[i] >> 24);
		printf("want: 64 128 96 223 / 32 159 191 159 / 159 64 0 255\n");
		return 0;
	}
}
