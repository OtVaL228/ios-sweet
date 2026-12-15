/* fctest: function constants of vector type, as Apple Maps' Clear and style pipelines take their colors: a fragment
 * function returning a float4 constant (then a half4 one) into a BGRA target. Shader: fc.metal (fctest_metallib.h). */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "fctest_metallib.h"

static int run(id<MTLDevice> dev, id<MTLLibrary> lib, bool useHalf)
{
	const int W = 16, H = 16;
	MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
	float color[4] = {0.2f, 0.4f, 0.6f, 1.0f};
	__fp16 half[4] = {(__fp16)0.8f, (__fp16)0.1f, (__fp16)0.3f, (__fp16)1.0f};
	bool flag = useHalf;
	if (getenv("FC_NAMES")) {   /* by name, as Apple Maps may set them */
		[cv setConstantValue:color type:MTLDataTypeFloat4 withName:@"kColor"];
		[cv setConstantValue:half type:MTLDataTypeHalf4 withName:@"kHalf"];
		[cv setConstantValue:&flag type:MTLDataTypeBool withName:@"kUseHalf"];
	} else {
		[cv setConstantValue:color type:MTLDataTypeFloat4 atIndex:0];
		[cv setConstantValue:half type:MTLDataTypeHalf4 atIndex:1];
		[cv setConstantValue:&flag type:MTLDataTypeBool atIndex:2];
	}
	NSError *e = nil;
	id<MTLFunction> f = [lib newFunctionWithName:@"fc_f" constantValues:cv error:&e];
	if (!f) { printf("FAIL function: %s\n", e.description.UTF8String); return 1; }
	MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
	pd.vertexFunction = [lib newFunctionWithName:@"fc_v"]; pd.fragmentFunction = f;
	const MTLPixelFormat fmt = getenv("FC_SRGB") ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
	pd.colorAttachments[0].pixelFormat = fmt;
	id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
	if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
	MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:W height:H mipmapped:NO];
	od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
	id<MTLTexture> out = [dev newTextureWithDescriptor:od];
	id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
	MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
	rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
	id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
	[en setRenderPipelineState:ps]; [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
	[cb commit]; [cb waitUntilCompleted];
	uint32_t px[W * H];
	[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
	uint32_t v = px[8 * W + 8];
	int b = v & 255, g = (v >> 8) & 255, r = (v >> 16) & 255;
	int wr = useHalf ? 204 : 51, wg = useHalf ? 26 : 102, wb = useHalf ? 77 : 153;
	bool ok = abs(r - wr) <= 2 && abs(g - wg) <= 2 && abs(b - wb) <= 2;
	printf("%s constant: r %d g %d b %d (want %d %d %d): %s\n", useHalf ? "half4" : "float4", r, g, b, wr, wg, wb, ok ? "PASS" : "FAIL");
	return ok ? 0 : 1;
}

int main(void)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		dispatch_data_t data = dispatch_data_create(kFcTest, kFcTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		NSError *e = nil;
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		return run(dev, lib, false) | run(dev, lib, true);
	}
}
