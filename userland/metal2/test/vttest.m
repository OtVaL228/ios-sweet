/* vttest: texture reads in the vertex stage (Apple Maps' labels and ground read R32Float and cube textures there): an
 * R32Float 4x1 texture (0, 0.25, 0.75, 1) sampled at texel 1 and read at texel 2 by the vertex function, passed as
 * the color: PASS when the target reads r 64 g 191. Shader: vt.metal (vttest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "vttest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 16, H = 16;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kVtTest, kVtTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		const bool norm = getenv("VT_NORM") != NULL;
		pd.vertexFunction = [lib newFunctionWithName:norm ? @"vtn_v" : @"vt_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"vt_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:4 height:1 mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t = [dev newTextureWithDescriptor:td];
		float texels[4] = {0, 0.25f, 0.75f, 1};
		[t replaceRegion:MTLRegionMake2D(0, 0, 4, 1) mipmapLevel:0 withBytes:texels bytesPerRow:16];
		MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
		sd.normalizedCoordinates = norm; sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en setVertexTexture:t atIndex:0]; [en setVertexSamplerState:smp atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		if (cb.error) printf("command buffer error: %s\n", cb.error.description.UTF8String);
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		uint32_t v = px[8 * W + 8];
		int g = (v >> 8) & 255, r = (v >> 16) & 255;
		bool ok = abs(r - 64) <= 2 && abs(g - 191) <= 2;
		printf("vertex texture reads: r %d g %d (want 64 191): %s\n", r, g, ok ? "PASS" : "FAIL");
		return ok ? 0 : 1;
	}
}
