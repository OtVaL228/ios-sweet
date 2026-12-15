/* fbtest2: WebKit's path pattern (path_cubic accumulates coverage, path_blit reads it): a pass of two attachments,
 * 0 BGRA8 and 2 R32Float cleared to 0; four instances of a full-screen strip add 0.25 each to attachment 2 (blend
 * one + one, attachment 0 masked off); then a function reads [[color(2)]] by framebuffer fetch and writes it to
 * attachment 0 as red. PASS when attachment 0 reads red 255 (coverage 1.0). Shader: fb2.metal (fbtest2_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "fbtest2_metallib.h"

int main(void)
{
	@autoreleasepool {
		const int W = 64, H = 32;
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kFb2Test, kFb2Test_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		const bool rgba = getenv("FB2_RGBA") != NULL, write2 = getenv("FB2_WRITE") != NULL;
		const MTLPixelFormat covFormat = rgba ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatR32Float;
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"acc_v"]; pd.fragmentFunction = [lib newFunctionWithName:rgba ? @"acc8_f" : @"acc_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm; pd.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
		pd.colorAttachments[2].pixelFormat = covFormat; pd.colorAttachments[2].blendingEnabled = YES;
		pd.colorAttachments[2].sourceRGBBlendFactor = MTLBlendFactorOne; pd.colorAttachments[2].destinationRGBBlendFactor = MTLBlendFactorOne;
		pd.colorAttachments[2].sourceAlphaBlendFactor = MTLBlendFactorOne; pd.colorAttachments[2].destinationAlphaBlendFactor = MTLBlendFactorOne;
		id<MTLRenderPipelineState> acc = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!acc) { printf("FAIL acc pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLRenderPipelineDescriptor *sd = [MTLRenderPipelineDescriptor new];
		sd.vertexFunction = [lib newFunctionWithName:@"acc_v"]; sd.fragmentFunction = [lib newFunctionWithName:rgba ? @"show8_f" : write2 ? @"show2_f" : @"show_f"];
		sd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm; sd.colorAttachments[2].pixelFormat = covFormat;
		id<MTLRenderPipelineState> show = [dev newRenderPipelineStateWithDescriptor:sd error:&e];
		if (!show) { printf("FAIL show pipeline: %s\n", e.description.UTF8String); return 1; }
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:covFormat width:W height:H mipmapped:NO];
		const bool accOnly = getenv("FB2_ACC") != NULL;   /* only the accumulation: attachment 2 stored and read back */
		cd.usage = MTLTextureUsageRenderTarget; cd.storageMode = accOnly ? MTLStorageModeShared : MTLStorageModePrivate;
		id<MTLTexture> cov = [dev newTextureWithDescriptor:cd];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLCommandBuffer> cb = [q commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
		rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1); rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		rp.colorAttachments[2].texture = cov; rp.colorAttachments[2].loadAction = MTLLoadActionClear;
		rp.colorAttachments[2].clearColor = MTLClearColorMake(0, 0, 0, 0); rp.colorAttachments[2].storeAction = accOnly ? MTLStoreActionStore : MTLStoreActionDontCare;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:acc];
		[en drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:4];
		if (!accOnly) {
			[en setRenderPipelineState:show];
			[en drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
		}
		[en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		if (cb.error) printf("command buffer error: %s\n", cb.error.description.UTF8String);
		if (accOnly) {
			float c[W * H];
			[cov getBytes:c bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
			float v = c[(H / 2) * W + W / 2];
			printf("attachment 2 after four instances: %.3f (want 1.000): %s\n", v, v > 0.99f && v < 1.01f ? "PASS" : "FAIL");
			return 0;
		}
		uint32_t px[W * H];
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		uint32_t v = px[(H / 2) * W + W / 2];
		int b = v & 255, g = (v >> 8) & 255, r = (v >> 16) & 255;
		bool ok = r >= 250 && g < 5 && b < 5;
		printf("attachment 0: r %d g %d b %d (want 255 0 0): %s\n", r, g, b, ok ? "PASS" : "FAIL");
		return ok ? 0 : 1;
	}
}
