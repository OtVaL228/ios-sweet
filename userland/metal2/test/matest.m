/* matest: a vertex attribute the shader reads but the vertex descriptor leaves out (CoreAnimation's fixed_vert_lph_spc with
 * a position+color descriptor). A quad over the target's left half (x -1..0), stride 16 (float2 position, half4 color red);
 * attribute 1 has no source. Prints the lit columns and the green the shader got (0.5 + attribute 1's x). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include "matest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 64, H = 8;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kMaTest, kMaTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
		vd.attributes[0].format = MTLVertexFormatFloat2; vd.attributes[0].offset = 0; vd.attributes[0].bufferIndex = 1;
		vd.attributes[3].format = MTLVertexFormatHalf4; vd.attributes[3].offset = 8; vd.attributes[3].bufferIndex = 1;
		vd.layouts[1].stride = 16;
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"ma_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"ma_f"];
		pd.vertexDescriptor = vd;
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		struct { float x, y; __fp16 c[4]; } v[6] = {{-1, -1}, {0, -1}, {-1, 1}, {0, -1}, {0, 1}, {-1, 1}};
		for (int i = 0; i < 6; i++) { v[i].c[0] = 1; v[i].c[1] = 0; v[i].c[2] = 0; v[i].c[3] = 1; }
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en setVertexBytes:v length:sizeof v atIndex:1];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		int x0 = W, x1 = -1, g = -1;
		for (int x = 0; x < W; x++) if (px[4 * W + x] & 0xff) { if (x < x0) x0 = x; x1 = x; g = (px[4 * W + x] >> 8) & 255; }
		printf("lit x %d..%d (want 0..31), green %d (want 128: attribute 1 read as 0)\n", x0, x1, g);
		return 0;
	}
}
