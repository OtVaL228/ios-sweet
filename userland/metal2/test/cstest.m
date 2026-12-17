/* cstest: compute threadgroups of 256, 512 and 1024 threads (AegirPoster's previews dispatch 1024), each thread writing its
 * index and a threadgroup-memory reduction of them (4 KiB of shared memory): checks every value. cs.metal. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "cstest_metallib.h"

int main(void)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kCsTest, kCsTest_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"cs_big"] error:&e];
		if (!ps) { printf("FAIL pipeline: %s\n", e.description.UTF8String); return 1; }
		setvbuf(stdout, NULL, _IONBF, 0);
		printf("maxTotalThreadsPerThreadgroup %lu\n", (unsigned long)ps.maxTotalThreadsPerThreadgroup);
		id<MTLCommandQueue> q = [dev newCommandQueue];
		int failed = 0;
		/* CS_FROM / CS_TO: the sizes tried (default 256..1024) */
		const unsigned from = getenv("CS_FROM") ? atoi(getenv("CS_FROM")) : 256, to = getenv("CS_TO") ? atoi(getenv("CS_TO")) : 1024;
		for (unsigned tpg = from; tpg <= to; tpg *= 2) {
			id<MTLBuffer> b = [dev newBufferWithLength:(8192 + 64) * 4 options:MTLResourceStorageModeShared];
			memset(b.contents, 0xff, b.length);
			id<MTLCommandBuffer> cb = [q commandBuffer];
			id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
			[en setComputePipelineState:ps]; [en setBuffer:b offset:0 atIndex:0];
			const unsigned groups = 8192 / tpg;
			[en dispatchThreadgroups:MTLSizeMake(groups, 1, 1) threadsPerThreadgroup:MTLSizeMake(tpg, 1, 1)];
			[en endEncoding]; [cb commit]; [cb waitUntilCompleted];
			const uint32_t *o = b.contents; int bad = 0;
			for (unsigned i = 0; i < 8192; i++) if (o[i] != (i % tpg) * 3u + 1u) bad++;
			for (unsigned g = 0; g < groups; g++) if (o[8192 + g] != tpg * (tpg - 1) / 2) bad++;
			printf("%4u threads a group: status %ld, %d bad\n", tpg, (long)cb.status, bad);
			if (bad || cb.status != MTLCommandBufferStatusCompleted) failed++;
		}
		printf("%s\n", failed ? "FAIL" : "PASS");
		return failed != 0;
	}
}
