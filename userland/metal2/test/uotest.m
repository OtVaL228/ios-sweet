/* uotest: draws from one uniform buffer whose offset changes between them (CoreAnimation draws its layers so): three
 * quads, the left one red at offset 0, setVertexBufferOffset 256 for the middle green one, setVertexBuffer at 512 for
 * the right blue one. PASS when each third of the target holds its color. Shader: uo.metal (uotest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include "uotest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 48, H = 16;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kUoTest, kUoTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"uo_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"uo_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		id<MTLBuffer> u = [dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
		float *f = u.contents;
		const float rects[3][8] = {{-1, -1, -1.0f / 3, 1, 1, 0, 0, 1}, {-1.0f / 3, -1, 1.0f / 3, 1, 0, 1, 0, 1}, {1.0f / 3, -1, 1, 1, 0, 0, 1, 1}};
		for (int i = 0; i < 3; i++) memcpy(f + i * 64, rects[i], 32);
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en setVertexBuffer:u offset:0 atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		[en setVertexBufferOffset:256 atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		[en setVertexBuffer:u offset:512 atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
		[en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		uint32_t l = px[8 * W + 8], m = px[8 * W + 24], r = px[8 * W + 40];
		bool ok = l == 0xff0000ffu && m == 0xff00ff00u && r == 0xffff0000u;
		printf("left %#010x middle %#010x right %#010x (want red green blue): %s\n", l, m, r, ok ? "PASS" : "FAIL");
		return ok ? 0 : 1;
	}
}
