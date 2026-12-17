/* heaptest: MTLHeap (SpringBoard makes one): a 4 MiB automatic heap, a shared buffer and a private texture from it; the
 * buffer copied into a second heap buffer by a blit, the texture filled by a blit from the buffer and read back through a
 * shared buffer; sizes and purgeable state. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(void)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
		hd.size = 4 << 20; hd.storageMode = MTLStorageModeShared;
		id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
		if (!heap) { printf("FAIL no heap\n"); return 1; }
		MTLHeapDescriptor *pd = [MTLHeapDescriptor new];
		pd.size = 4 << 20; pd.storageMode = MTLStorageModePrivate;
		id<MTLHeap> priv = [dev newHeapWithDescriptor:pd];
		id<MTLBuffer> a = [heap newBufferWithLength:65536 options:MTLResourceStorageModeShared];
		id<MTLBuffer> b = [heap newBufferWithLength:65536 options:MTLResourceStorageModeShared];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
		td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead;
		/* HEAP_PLAIN=1: the texture from the device instead (a control) */
		id<MTLTexture> t = getenv("HEAP_PLAIN") ? [dev newTextureWithDescriptor:td] : [priv newTextureWithDescriptor:td];
		printf("heap %p size %lu used %lu max %lu; buffers %p %p (heap %p); texture %p (heap %p)\n", heap, (unsigned long)heap.size,
		       (unsigned long)heap.usedSize, (unsigned long)[heap maxAvailableSizeWithAlignment:256], a, b, a.heap, t, t.heap);
		if (!a || !b || !t) { printf("FAIL resources\n"); return 1; }
		uint32_t *p = a.contents;
		for (int i = 0; i < 16384; i++) p[i] = i * 2654435761u;
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
		[bl copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:65536];
		[bl copyFromBuffer:a sourceOffset:0 sourceBytesPerRow:256 sourceBytesPerImage:65536 sourceSize:MTLSizeMake(64, 64, 1)
		         toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
		id<MTLBuffer> back = [dev newBufferWithLength:65536 options:MTLResourceStorageModeShared];
		/* HEAP_SPLIT=1: the read-back in a command buffer of its own, after the first completed */
		if (getenv("HEAP_SPLIT")) {
			[bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
			cb = [[dev newCommandQueue] commandBuffer]; bl = [cb blitCommandEncoder];
		}
		[bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(64, 64, 1)
		           toBuffer:back destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:65536];
		[bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
		int bad1 = memcmp(a.contents, b.contents, 65536) != 0, bad2 = memcmp(a.contents, back.contents, 64 * 64 * 4) != 0;   /* the texture's 16 KiB */
		{ const uint32_t *q = back.contents; int first = -1; for (int i = 0; i < 4096; i++) if (q[i] != p[i]) { first = i; break; }
		  if (first >= 0) printf("first difference at word %d: %#x want %#x\n", first, q[first], p[first]); }
		MTLPurgeableState s0 = [heap setPurgeableState:MTLPurgeableStateVolatile], s1 = [heap setPurgeableState:MTLPurgeableStateKeepCurrent];
		printf("status %ld, buffer copy %s, texture round trip %s, purgeable %lu then %lu\n", (long)cb.status, bad1 ? "WRONG" : "right",
		       bad2 ? "WRONG" : "right", (unsigned long)s0, (unsigned long)s1);
		printf("%s\n", bad1 || bad2 || cb.status != MTLCommandBufferStatusCompleted ? "FAIL" : "PASS");
		return 0;
	}
}
