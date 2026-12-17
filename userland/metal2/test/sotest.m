/* sotest: texture sampling with constant texel offsets (CoreAnimation's blurs read neighbours so), nearest filter: an 8x8
 * RGBA8 texture with x/8 in red and y/8 in green, read at texel (2, 3) plainly (0.25 0.375), with offset (2, 1) (red
 * 0.5) and with level(0) and offset (-1, 2) (green 0.625). Shader: so.metal (sotest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include "sotest_metallib.h"

int main(void)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kSoTest, kSoTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"so_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"so_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t = [dev newTextureWithDescriptor:td];
		uint32_t tx[64];
		for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++) tx[y * 8 + x] = 0xff000000u | ((uint32_t)(y * 32) << 8) | (uint32_t)(x * 32);
		[t replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 withBytes:tx bytesPerRow:32];
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps]; [en setFragmentTexture:t atIndex:0]; [en setFragmentSamplerState:smp atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		uint32_t v; [out getBytes:&v bytesPerRow:16 fromRegion:MTLRegionMake2D(1, 1, 1, 1) mipmapLevel:0];
		printf("plain r %d g %d, offset (2,1) r %d, offset (-1,2) g %d (want 64 96 128 160)\n", v & 255, (v >> 8) & 255, (v >> 16) & 255, v >> 24);
		return 0;
	}
}
