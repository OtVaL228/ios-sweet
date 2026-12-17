/* astctest: ASTC textures of every LDR block size (AegirPoster, the astronomy wallpaper: 6x6 and 10x10): a 2x2-block
 * texture whose blocks are void-extent (constant color) blocks of four colors, uploaded with replaceRegion, read and
 * sampled at each block's center (a8.metal's RG mode: red and green read, red sampled). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include "a8test_metallib.h"

static void block(uint8_t *b, uint16_t r, uint16_t g)
{
	const uint8_t head[8] = {0xfc, 0xfd, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};   /* LDR void extent, no extent */
	memcpy(b, head, 8);
	const uint16_t c[4] = {r, g, 0, 0xffff};
	memcpy(b + 8, c, 8);
}

int main(void)
{
	@autoreleasepool {
		const struct { MTLPixelFormat f; int w, h; } fm[] = {
			{MTLPixelFormatASTC_4x4_LDR, 4, 4}, {MTLPixelFormatASTC_5x4_LDR, 5, 4}, {MTLPixelFormatASTC_5x5_LDR, 5, 5},
			{MTLPixelFormatASTC_6x5_LDR, 6, 5}, {MTLPixelFormatASTC_6x6_LDR, 6, 6}, {MTLPixelFormatASTC_8x5_LDR, 8, 5},
			{MTLPixelFormatASTC_8x6_LDR, 8, 6}, {MTLPixelFormatASTC_8x8_LDR, 8, 8}, {MTLPixelFormatASTC_10x5_LDR, 10, 5},
			{MTLPixelFormatASTC_10x6_LDR, 10, 6}, {MTLPixelFormatASTC_10x8_LDR, 10, 8}, {MTLPixelFormatASTC_10x10_LDR, 10, 10},
			{MTLPixelFormatASTC_12x10_LDR, 12, 10}, {MTLPixelFormatASTC_12x12_LDR, 12, 12}, {MTLPixelFormatASTC_6x6_sRGB, 6, 6},
			{MTLPixelFormatASTC_10x10_sRGB, 10, 10}};
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kA8Test, kA8Test_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"a8_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"a8_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		id<MTLCommandQueue> q = [dev newCommandQueue];
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
		int failed = 0;
		for (unsigned i = 0; i < sizeof fm / sizeof fm[0]; i++) {
			const int W = fm[i].w * 2, H = fm[i].h * 2;
			MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fm[i].f width:W height:H mipmapped:NO];
			td.usage = MTLTextureUsageShaderRead;
			id<MTLTexture> t = [dev newTextureWithDescriptor:td];
			if (!t) { printf("%2dx%-2d %s: no texture\n", fm[i].w, fm[i].h, fm[i].f < 204 ? "sRGB" : "LDR "); failed++; continue; }
			uint8_t blocks[64];
			const uint16_t rg[4][2] = {{0xffff, 0}, {0, 0xffff}, {0x8000, 0x8000}, {0x4000, 0xc000}};
			for (int k = 0; k < 4; k++) block(blocks + k * 16, rg[k][0], rg[k][1]);
			[t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:blocks bytesPerRow:32];
			MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
			od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
			id<MTLTexture> out = [dev newTextureWithDescriptor:od];
			id<MTLCommandBuffer> cb = [q commandBuffer];
			MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
			const uint32_t one = 1;
			[en setRenderPipelineState:ps]; [en setFragmentTexture:t atIndex:0]; [en setFragmentSamplerState:smp atIndex:0];
			[en setFragmentBytes:&one length:4 atIndex:0];
			[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
			[cb commit]; [cb waitUntilCompleted];
			uint32_t px[24 * 24];
			[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
			char got[128] = ""; bool ok = cb.status == MTLCommandBufferStatusCompleted;
			const bool srgb = fm[i].f < 204;
			for (int k = 0; k < 4; k++) {
				const int x = (k & 1) * fm[i].w + fm[i].w / 2, y = (k >> 1) * fm[i].h + fm[i].h / 2;
				const uint32_t v = px[y * W + x];
				const int r = v & 255, g = (v >> 8) & 255;
				int wr = rg[k][0] >> 8, wg = rg[k][1] >> 8;
				if (srgb) { wr = (int)(255 * pow(wr / 255.0 <= 0.04045 ? wr / 255.0 / 12.92 : pow((wr / 255.0 + 0.055) / 1.055, 2.4), 1)); wg = (int)(255 * (wg / 255.0 <= 0.04045 ? wg / 255.0 / 12.92 : pow((wg / 255.0 + 0.055) / 1.055, 2.4))); }
				if (abs(r - wr) > 3 || abs(g - wg) > 3) ok = false;
				snprintf(got + strlen(got), sizeof got - strlen(got), " (%d %d)", r, g);
			}
			printf("%2dx%-2d %s:%s %s\n", fm[i].w, fm[i].h, srgb ? "sRGB" : "LDR ", got, ok ? "ok" : "FAIL");
			if (!ok) failed++;
		}
		printf("%s\n", failed ? "FAIL" : "PASS");
		return failed != 0;
	}
}
