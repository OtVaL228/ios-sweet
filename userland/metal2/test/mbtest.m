/* mbtest: what Apple Maps' DaVinci ground pipeline does that others do not: 16 constant buffers in one stage (each
 * 1/64 red: PASS red 64) and a cube texture sampled in the vertex stage (face +X green 0.75: PASS green 191).
 * Shader: mb.metal (mbtest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "mbtest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 16, H = 16;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kMbTest, kMbTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"mb_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"mb_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *cd = [MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm size:4 mipmapped:NO];
		cd.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> cube = [dev newTextureWithDescriptor:cd];
		uint32_t face[16];
		for (int f = 0; f < 6; f++) {
			for (int i = 0; i < 16; i++) face[i] = f == 0 ? 0xff00bf00u : 0xff000000u;   /* RGBA bytes: G = 0xbf on +X */
			[cube replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 slice:f withBytes:face bytesPerRow:16 bytesPerImage:64];
		}
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
		id<MTLBuffer> ub = [dev newBufferWithLength:16 * 256 options:MTLResourceStorageModeShared];
		for (int i = 0; i < 16; i++) ((float *)ub.contents)[i * 64] = 1.0f / 64.0f;
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en setVertexTexture:cube atIndex:0]; [en setVertexSamplerState:smp atIndex:0];
		for (int i = 0; i < 16; i++) [en setFragmentBuffer:ub offset:i * 256 atIndex:i];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		if (cb.error) printf("command buffer error: %s\n", cb.error.description.UTF8String);
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		uint32_t v = px[8 * W + 8];
		int g = (v >> 8) & 255, r = (v >> 16) & 255;
		printf("16 constant buffers: red %d (want 64): %s\n", r, abs(r - 64) <= 2 ? "PASS" : "FAIL");
		printf("vertex cube sample: green %d (want 191): %s\n", g, abs(g - 191) <= 2 ? "PASS" : "FAIL");
		return 0;
	}
}
