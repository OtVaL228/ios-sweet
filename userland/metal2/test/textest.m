/* textest: what backboardd asked relish-metal for: a 1D texture (red = texel 3, 0.75), generateMipmapsForTexture (green
 * = level 3 of an 8x8 texture whose level 0 is green 0.5), a BGR5A1Unorm texture (blue = 0x1f, full). The drivers'
 * bytes should agree. Shader: tex.metal (textest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include "textest_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 16, H = 16;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kTexTest, kTexTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"tx_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"tx_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *d1 = [MTLTextureDescriptor new];
		d1.textureType = MTLTextureType1D; d1.pixelFormat = MTLPixelFormatRGBA8Unorm; d1.width = 4; d1.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t1 = [dev newTextureWithDescriptor:d1];
		uint32_t row1[4] = {0xff000000, 0xff000040, 0xff000080, 0xff0000bf};   /* RGBA bytes: red 0, 0.25, 0.5, 0.75 */
		[t1 replaceRegion:MTLRegionMake1D(0, 4) mipmapLevel:0 withBytes:row1 bytesPerRow:16];
		MTLTextureDescriptor *d2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:YES];
		d2.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
		id<MTLTexture> t2 = [dev newTextureWithDescriptor:d2];
		uint32_t lvl0[64]; for (int i = 0; i < 64; i++) lvl0[i] = 0xff008000;   /* green 0.5 */
		[t2 replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 withBytes:lvl0 bytesPerRow:32];
		MTLTextureDescriptor *d3 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR5A1Unorm width:2 height:2 mipmapped:NO];
		d3.usage = MTLTextureUsageShaderRead;
		id<MTLTexture> t3 = [dev newTextureWithDescriptor:d3];
		if (!t1 || !t2 || !t3) { printf("FAIL textures: 1D %p mip %p bgr5a1 %p\n", t1, t2, t3); return 1; }
		uint16_t px3[4] = {0x801f, 0x801f, 0x801f, 0x801f};   /* A1R5G5B5: alpha 1, blue 31 */
		[t3 replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:px3 bytesPerRow:4];
		MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new]; sd.mipFilter = MTLSamplerMipFilterNearest;
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder]; [bl generateMipmapsForTexture:t2]; [bl endEncoding];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps];
		[en setFragmentTexture:t1 atIndex:0]; [en setFragmentTexture:t2 atIndex:1]; [en setFragmentTexture:t3 atIndex:2];
		[en setFragmentSamplerState:smp atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		if (cb.error) printf("command buffer error: %s\n", cb.error.description.UTF8String);
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		uint32_t v = px[8 * W + 8];
		printf("1D r %d, mipmap level 3 g %d, BGR5A1 b %d (want 191 128 255)\n", (v >> 16) & 255, (v >> 8) & 255, v & 255);
		return 0;
	}
}
