// SPDX-License-Identifier: MIT
// Native Metal API frontend over the bridge (bridge/NativeMetalObjects.h): the metal2vulkan runtime on Turnip, on the Adreno 740 through
// NativeAdreno. Same shape as the offline frontend: the device is a dynamically allocated subclass of the target's own _MTLDevice that
// only adds this file's implementations; every other object is an own class answering the Metal protocol methods it implements.
// Every result comes from the runtime and the GPU: a refused call returns nil/NO with the runtime's reason, an encoder call the runtime
// refuses fails its command buffer (status Error, handlers run) instead of being dropped. A selector this frontend does not implement is
// reported through the missing-selector hook before the usual exception, so a hardware run names the gap.
// Shared events work within this process (no cross-process handle yet). Not yet implemented here: heaps, argument buffers, indirect commands, drawables/presentation.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <os/lock.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <mutex>
#include <pthread.h>
#include <string>
#include <unordered_map>
#include <vector>
#include <sys/mman.h>
#include <sys/stat.h>
#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <mach/mach.h>
#include "bridge/NativeMetalObjects.h"
#include "NativeBridgeMetalFrontend.h"

extern "C" void sys_dcache_flush(void *start, size_t length);

static NmbDevice *gDevice;
static id gDeviceObject;
static uint64_t gRegistryID;
static NSString *gName;
static void (*gMissing)(const char *, const char *);

// What this device has been asked and refused, for the plugin's status line (native_bridge_metal_status): commits, render/compute pipelines made,
// refusals, and the last two refusals' texts. Counters only; nothing here changes a result.
static std::atomic<uint64_t> gCommits,gCommitFailures,gPipelines,gProblems,gCompleted;
// What the render server actually asks of the GPU (int-141: 59 commits in 200 s, and a desktop that behaves like CPU compositing): render passes,
// draws, the pixels of their first colour attachment, compute dispatches, blits and the largest pass (pixels).
static std::atomic<uint64_t> gPasses,gDraws,gPassPixels,gDispatches,gBlits,gBiggestPass,gFullScreenPasses;
// Where the time goes on the CPU side of the bridge: pipeline, library and function creation (count, total and slowest, in microseconds), and the
// last commits with what each held and how long the GPU took (commit to completion).
static uint64_t nowUs() {return clock_gettime_nsec_np(CLOCK_UPTIME_RAW)/1000;}
struct Timed {std::atomic<uint64_t> count{0},total{0},slowest{0};
 void add(uint64_t began){const uint64_t took=nowUs()-began;count++;total+=took;uint64_t seen=slowest.load();while(took>seen && !slowest.compare_exchange_weak(seen,took)){}}};
static Timed gTimePipeline,gTimeLibrary,gTimeFunction,gTimeEncodeToCommit;
static Timed gTimeWaitScheduled,gTimeWaitCompleted;
static Timed gTimeResourceWait;
static std::atomic<uint64_t> gResourceChecks,gResourceSkipped;
static Timed gTimeSurfaceFlush;
static std::atomic<uint64_t> gSurfaceFlushBytes,gSurfaceFlushDuplicates;
struct EncodedWork {uint32_t passes,draws,dispatches,blits;uint64_t pixels;};
struct CommitRecord {uint64_t committedUs=0,callbackUs=0,ageUs=0;int64_t scheduledUs=-1;uint32_t index=0;EncodedWork work={};};
static CommitRecord gCommitRing[32];
static std::mutex gCommitLock;
static std::mutex gProblemLock;
static char gLastProblems[2][200];
static void noteProblem(NSString *what) {
 gProblems++;
 std::lock_guard<std::mutex> lock(gProblemLock);
 memcpy(gLastProblems[1],gLastProblems[0],sizeof gLastProblems[0]);
 strlcpy(gLastProblems[0],what.UTF8String?:"?",sizeof gLastProblems[0]);
}
extern "C" void sm2_logs(const char *);
#define NBLOG(...) do{NSString *nbText=[NSString stringWithFormat:__VA_ARGS__];sm2_logs(nbText.UTF8String);noteProblem(nbText);}while(0)
// The pixel formats textures were asked for (first eight distinct), with how many were refused: native_bridge_metal_formats.
static uint32_t gFormats[8];static unsigned gFormatCount;static std::atomic<uint64_t> gTextureRefusals;
static void noteFormat(uint32_t format,bool made) {
 std::lock_guard<std::mutex> lock(gProblemLock);
 if(!made)gTextureRefusals++;
 for(unsigned i=0;i<gFormatCount;i++)if(gFormats[i]==format)return;
 if(gFormatCount<8)gFormats[gFormatCount++]=format;
}
static NSError *nbError(NSString *why) {
 return [NSError errorWithDomain:@"org.blu-sharky.native-metal" code:-1 userInfo:@{NSLocalizedDescriptionKey:why?:@"refused"}];
}
static NSString *lastError() {return [NSString stringWithUTF8String:nmb_last_error()];}
// The render pipeline journal: one line per render pipeline creation (when, on which thread, how long, the outcome, both functions with
// every constant value, the attachments, blending and vertex descriptor) appended to pipelines.log in the runtime's cache directory, which
// the board log exports with the caches (CacheExport.h): every pipeline a boot made, or was refused, can be made again on the host.
static std::mutex gJournalLock;
static std::string gJournalPath;
static uint64_t gJournalBegan;
static void journal(const std::string &line) {
 if(gJournalPath.empty())return;
 std::lock_guard<std::mutex> lock(gJournalLock);
 if(FILE *f=fopen(gJournalPath.c_str(),"a")){fwrite(line.data(),1,line.size(),f);fputc('\n',f);fclose(f);}
}

@interface NBObject : NSObject
@property(atomic,copy) NSString *label;
@end
@implementation NBObject
- (id<MTLDevice>)device {return gDeviceObject;}
// Metal SPI (Metal Performance Shaders asks every encoder and command buffer): an identity for its traces.
- (uint64_t)globalTraceObjectID {return (uint64_t)(uintptr_t)self;}
- (void)doesNotRecognizeSelector:(SEL)selector {
 if(gMissing)gMissing(class_getName(object_getClass(self)),sel_getName(selector));
 noteProblem([NSString stringWithFormat:@"missing %s %s",class_getName(object_getClass(self)),sel_getName(selector)]);
 [super doesNotRecognizeSelector:selector];
}
@end

// ---- resources ----
// The wait takes a strong snapshot of already-committed buffers; new commits require the
// caller's usual resource synchronization. Storage dependency checks are in the runtime.
static NSMutableSet *gInFlight;
static void waitForResource(id resource);
// Resource SPI the runtime has no state for: no protected content (Metal's default options), and no owner transfer
// (memory attribution is the kernel driver's, by the importing task), refused as not supported.
#define NB_RESOURCE_SPI \
- (uint64_t)protectionOptions {return 0;} \
- (id<MTLHeap>)heap {return _parentHeap;} \
- (BOOL)isAliasable {return NO;} \
- (int)setOwnerWithIdentity:(unsigned)identity {(void)identity;return 46; /* KERN_NOT_SUPPORTED */} \
- (void)waitUntilComplete {waitForResource(self);}
@interface NBBuffer : NBObject
@property(nonatomic) NmbBuffer *handle;
@property(nonatomic) MTLResourceOptions options;
@property(nonatomic,copy) void (^deallocator)(void *,NSUInteger);
@property(nonatomic) void *wrapped;
@property(nonatomic) IOSurfaceRef surfaceOwner; // keeps a shared import's CPU mapping alive
@property(nonatomic,strong) id<MTLHeap> parentHeap;   // the heap that made the buffer, nil otherwise
@property(nonatomic) NSUInteger heapOffset;
@end
@interface NBTexture : NBObject
@property(nonatomic) NmbTexture *handle;
@property(nonatomic) NmbTextureDescriptor descriptor;
@property(nonatomic,strong) NBBuffer *buffer;
@property(nonatomic) IOSurfaceRef surface;
@property(nonatomic) NSUInteger offset,rowBytes;
@property(nonatomic,strong) id<MTLTexture> parent;
@property(nonatomic,strong) id<MTLHeap> parentHeap;
@property(nonatomic) NSUInteger heapOffset;
@end
@implementation NBBuffer
- (void)dealloc {
 const NSUInteger length=nmb_buffer_length(_handle);nmb_buffer_release(_handle);
 if(_deallocator)_deallocator(_wrapped,length);
 if(_surfaceOwner)CFRelease(_surfaceOwner);
}
- (NSUInteger)length {return nmb_buffer_length(_handle);}
- (void *)contents {return nmb_buffer_contents(_handle);}
- (uint64_t)gpuAddress {return nmb_buffer_gpu_address(_handle);}
- (MTLResourceOptions)resourceOptions {return _options;}
- (MTLStorageMode)storageMode {return (MTLStorageMode)((_options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);}
- (MTLCPUCacheMode)cpuCacheMode {return (MTLCPUCacheMode)((_options&MTLResourceCPUCacheModeMask)>>MTLResourceCPUCacheModeShift);}
- (MTLHazardTrackingMode)hazardTrackingMode {return (MTLHazardTrackingMode)((_options&MTLResourceHazardTrackingModeMask)>>MTLResourceHazardTrackingModeShift);}
- (void)didModifyRange:(NSRange)range {(void)range;}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
 const uint64_t answer=nmb_buffer_set_purgeable_state(_handle,state);
 if(!answer)NBLOG(@"native-metal: buffer setPurgeableState refused: %@",lastError());
 return (MTLPurgeableState)answer;
}
- (NSUInteger)allocatedSize {return nmb_buffer_length(_handle);}
- (IOSurfaceRef)iosurface {return nullptr;}   // a buffer is never the backing of a surface here (surfaces back textures)
NB_RESOURCE_SPI
@end
// Reuse only an import still held by a texture/view or pending command. Weak
// values never extend a GPU allocation's lifetime. The strong buffer snapshot
// and its retained surface prevent object/address reuse during a hit. A new
// mapping, allocation identity or size needs a separate import; ordinary
// caller-owned no-copy buffers do not enter this cache.
static NSMapTable<NSValue *,NBBuffer *> *gSurfaceImports;
static std::mutex gSurfaceImportLock;
static NBBuffer *surfaceBuffer(IOSurfaceRef surface,void *base,size_t bytes) {
 struct Key {uint64_t identity,address,bytes;};
 const Key value={IOSurfaceGetID(surface),(uintptr_t)base,bytes};
 NSValue *key=value.identity?[NSValue valueWithBytes:&value objCType:@encode(Key)]:nil;
 std::lock_guard<std::mutex> lock(gSurfaceImportLock);
 if(!gSurfaceImports)gSurfaceImports=[NSMapTable strongToWeakObjectsMapTable];
 NBBuffer *buffer=key?[gSurfaceImports objectForKey:key]:nil;
 if(buffer)return buffer;
 NmbBuffer *handle=nmb_buffer_new_no_copy(gDevice,base,bytes,MTLResourceStorageModeShared);
 if(!handle){NBLOG(@"native-metal: surface import refused: %@",lastError());return nil;}
 buffer=[NBBuffer new];buffer.handle=handle;buffer.options=MTLResourceStorageModeShared;
 buffer.surfaceOwner=(IOSurfaceRef)CFRetain(surface);
 if(key) {
  // Bound metadata without retaining old frames. Evicting an association is
  // harmless: its owners still retain the actual import until their own end.
  if(gSurfaceImports.count>=256) {
   for(NSValue *old in gSurfaceImports.keyEnumerator.allObjects)
    if(![gSurfaceImports objectForKey:old])[gSurfaceImports removeObjectForKey:old];
   if(gSurfaceImports.count>=256)[gSurfaceImports removeObjectForKey:gSurfaceImports.keyEnumerator.nextObject];
  }
  [gSurfaceImports setObject:buffer forKey:key];
 }
 return buffer;
}
// guacamole: the kernel's IOSurface (SweetSurface.cpp) stores the 10-bit wide-colour formats ('w30r', 'b3a8' with its alpha
// plane, ...) as one-plane BGRA8, which backboardd composites as BGRA8 (the panel is 8-bit sRGB). QuartzCore still asks the
// 10-bit XR pixel formats (550/551 RGB10A8_2P_XR10, 552/553 BGRA10_XR, 554/555 BGR10_XR; 550 is private and metal2vulkan
// has none): every texture and every pipeline attachment of them is BGRA8Unorm(_sRGB), so they agree with each other
static uint64_t sweetNarrow(NSUInteger format) {
 return format>=550 && format<=555?((format&1)?MTLPixelFormatBGRA8Unorm_sRGB:MTLPixelFormatBGRA8Unorm):format;
}
static bool textureDescriptor(MTLTextureDescriptor *d,NmbTextureDescriptor *out) {
 if(!d)return false;
 *out={(uint64_t)d.textureType,sweetNarrow(d.pixelFormat),d.width,d.height,d.depth,d.mipmapLevelCount,d.sampleCount,d.arrayLength,(uint64_t)d.usage,(uint64_t)d.resourceOptions};
 return true;
}
@implementation NBTexture
- (void)dealloc {nmb_texture_release(_handle);if(_surface)CFRelease(_surface);}
- (MTLTextureType)textureType {return (MTLTextureType)_descriptor.type;}
- (MTLPixelFormat)pixelFormat {return (MTLPixelFormat)_descriptor.format;}
- (NSUInteger)width {return _descriptor.width;}
- (NSUInteger)height {return _descriptor.height;}
- (NSUInteger)depth {return _descriptor.depth;}
- (NSUInteger)mipmapLevelCount {return _descriptor.levels;}
- (NSUInteger)sampleCount {return _descriptor.samples;}
- (NSUInteger)arrayLength {return _descriptor.array_length;}
- (MTLTextureUsage)usage {return (MTLTextureUsage)_descriptor.usage;}
- (MTLResourceOptions)resourceOptions {return (MTLResourceOptions)_descriptor.options;}
- (MTLStorageMode)storageMode {return (MTLStorageMode)((_descriptor.options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);}
- (MTLCPUCacheMode)cpuCacheMode {return (MTLCPUCacheMode)((_descriptor.options&MTLResourceCPUCacheModeMask)>>MTLResourceCPUCacheModeShift);}
- (BOOL)isFramebufferOnly {return NO;}
- (IOSurfaceRef)iosurface {return _surface;}
- (NSUInteger)iosurfacePlane {return 0;}
- (id<MTLBuffer>)buffer {return _surface?nil:(id<MTLBuffer>)_buffer;}
- (NSUInteger)bufferOffset {return _offset;}
- (NSUInteger)bufferBytesPerRow {return _rowBytes;}
- (id<MTLTexture>)parentTexture {return _parent;}
- (NSUInteger)rotation {return 0;}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
 const uint64_t answer=nmb_texture_set_purgeable_state(_handle,state);
 if(!answer)NBLOG(@"native-metal: texture setPurgeableState refused: %@",lastError());
 return (MTLPurgeableState)answer;
}
NB_RESOURCE_SPI
- (id<MTLTexture>)view:(NmbTexture *)handle {
 if(!handle){NBLOG(@"native-metal: texture view refused: %@",lastError());return nil;}
 NBTexture *view=[NBTexture new];view.handle=handle;NmbTextureDescriptor descriptor;nmb_texture_describe(handle,&descriptor);view.descriptor=descriptor;
 view.parent=(id<MTLTexture>)self;view.buffer=_buffer;view.offset=_offset;view.rowBytes=_rowBytes;
 if(_surface)view.surface=(IOSurfaceRef)CFRetain(_surface);
 return (id<MTLTexture>)view;
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)format {
 return [self view:nmb_texture_new_view(_handle,format,0,nullptr,nullptr,true)];
}
- (id<MTLTexture>)newTextureViewWithPixelFormat:(MTLPixelFormat)format textureType:(MTLTextureType)type levels:(NSRange)levels slices:(NSRange)slices {
 const uint64_t l[2]={levels.location,levels.length},s[2]={slices.location,slices.length};
 return [self view:nmb_texture_new_view(_handle,format,type,l,s,false)];
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image {
 const uint64_t region[6]={r.origin.x,r.origin.y,r.origin.z,r.size.width,r.size.height,r.size.depth};
 const uint64_t length=(r.size.depth>1?image*(r.size.depth-1):0)+row*r.size.height;
 if(!nmb_texture_replace(_handle,region,level,slice,bytes,row,image,length))NBLOG(@"native-metal: replaceRegion refused: %@",lastError());
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level withBytes:(const void *)bytes bytesPerRow:(NSUInteger)row {
 [self replaceRegion:r mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:row bytesPerImage:row*r.size.height];
}
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice {
 const uint64_t region[6]={r.origin.x,r.origin.y,r.origin.z,r.size.width,r.size.height,r.size.depth};
 const uint64_t length=(r.size.depth>1?image*(r.size.depth-1):0)+row*r.size.height;
 if(!nmb_texture_get_bytes(_handle,bytes,row,image,length,region,level,slice))NBLOG(@"native-metal: getBytes refused: %@",lastError());
}
- (void)getBytes:(void *)bytes bytesPerRow:(NSUInteger)row fromRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level {
 [self getBytes:bytes bytesPerRow:row bytesPerImage:row*r.size.height fromRegion:r mipmapLevel:level slice:0];
}
@end
// A command can use many independent imports/views of one IOSurface. Their
// owners keep the mapping live through this phase. Maintain each exact CPU
// range once; no address identity or decision is carried into another phase
// or command, and distinct/partially overlapping ranges retain their calls.
// guacamole: a surface is cleaned only when the CPU wrote it since its last clean (IOSurface's seed moves on every unlock after a
// write lock) or never was: cleaning every surface of every command buffer (the 11 MB framebuffer, each app layer) took ~10% of
// backboardd's render thread (tsample, mtl2 run 11), and most are written by the GPU alone.
static std::unordered_map<uint32_t,uint32_t> gSurfaceSeeds;
static os_unfair_lock gSurfaceSeedsLock=OS_UNFAIR_LOCK_INIT;
static void flushSurfaces(NSMutableSet *surfaces) {
 if(!surfaces.count)return;
 std::vector<std::pair<uintptr_t,size_t>> ranges;
 ranges.reserve(surfaces.count);
 os_unfair_lock_lock(&gSurfaceSeedsLock);
 for(NBTexture *texture in surfaces)if(texture.surface) {
  const uint32_t id=IOSurfaceGetID(texture.surface),seed=IOSurfaceGetSeed(texture.surface);
  auto it=gSurfaceSeeds.find(id);
  if(it!=gSurfaceSeeds.end() && it->second==seed)continue;
  gSurfaceSeeds[id]=seed;
  ranges.emplace_back(reinterpret_cast<uintptr_t>(IOSurfaceGetBaseAddress(texture.surface)),IOSurfaceGetAllocSize(texture.surface));
 }
 if(gSurfaceSeeds.size()>4096)gSurfaceSeeds.clear();     // ids of surfaces long gone: clean them all once more
 os_unfair_lock_unlock(&gSurfaceSeedsLock);
 std::sort(ranges.begin(),ranges.end());
 const auto last=std::unique(ranges.begin(),ranges.end());
 gSurfaceFlushDuplicates+=(uint64_t)(ranges.end()-last);
 for(auto it=ranges.begin();it!=last;++it) {
  const uint64_t began=nowUs();
  sys_dcache_flush(reinterpret_cast<void *>(it->first),it->second);
  gSurfaceFlushBytes+=it->second;gTimeSurfaceFlush.add(began);
 }
}
// 2026-12-15 (WebKit on relish-metal: shapes drawn in part): a driver that cannot lay a texture over the buffer as asked
// (freedreno's linear rows must be 64-byte aligned; WebKit's masks and video planes have rows of 208, 560, 5872
// bytes) gets, for a texture shaders only read, a private texture of ours that every command buffer binding it first
// fills from the buffer with a blit of its own on the same queue (copyStagedBefore), as the bridge stages such rows.
// 2026-12-17 (backboardd on relish-metal: its 1125x2436 capture surface, rows 4512 bytes apart, was refused as a render
// target): a render target is staged too, if its texels are 32-bit: a pass that loads it copies the surface in first, and
// every command buffer that rendered into it ends with stage_copy (stagecopy.metal), a kernel writing it back into the
// buffer at the surface's rows.
static bool stageCopyFormat(MTLPixelFormat f) {
 return f==MTLPixelFormatBGRA8Unorm || f==MTLPixelFormatBGRA8Unorm_sRGB || f==MTLPixelFormatRGBA8Unorm || f==MTLPixelFormatRGBA8Unorm_sRGB;
}
static NBTexture *stagedTextureOnBuffer(NBBuffer *buffer,MTLTextureDescriptor *d,NSUInteger offset,NSUInteger row) {
 const bool target=(d.usage&MTLTextureUsageRenderTarget)!=0;
 if((d.usage&MTLTextureUsageShaderWrite) || (target && (!stageCopyFormat(d.pixelFormat) || (offset&3) || (row&3))) ||
    d.textureType!=MTLTextureType2D || d.mipmapLevelCount>1 ||
    d.sampleCount>1 || !row || (uint64_t)offset+(uint64_t)row*d.height>buffer.length)return nil;
 MTLTextureDescriptor *pd=[d copy];pd.storageMode=MTLStorageModePrivate;pd.usage=d.usage|MTLTextureUsageShaderRead;
 id<MTLTexture> t=[(id<MTLDevice>)gDeviceObject newTextureWithDescriptor:pd];
 if(![(id)t isKindOfClass:[NBTexture class]])return nil;
 objc_setAssociatedObject(t,"stageBuffer",buffer,OBJC_ASSOCIATION_RETAIN);
 objc_setAssociatedObject(t,"stageAt",@[@(offset),@(row)],OBJC_ASSOCIATION_RETAIN);
 if(target)objc_setAssociatedObject(t,"stageTarget",@YES,OBJC_ASSOCIATION_RETAIN);
 static std::atomic<uint32_t> said{0};
 if(said++<3)NBLOG(@"native-metal: texture over buffer staged: %lux%lu format %lu, rows %lu bytes apart (copied before each use)",
  (unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.pixelFormat,(unsigned long)row);
 return (NBTexture *)t;
}
static NBTexture *textureOnBuffer(NBBuffer *buffer,MTLTextureDescriptor *d,NSUInteger offset,NSUInteger row,bool surface) {
 NmbTextureDescriptor descriptor;if(!buffer || !textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_texture_new_on_buffer(buffer.handle,&descriptor,offset,row,surface);
 if(!handle){
  if(NBTexture *staged=stagedTextureOnBuffer(buffer,d,offset,row))return staged;
  NBLOG(@"native-metal: texture over buffer refused: %@",lastError());return nil;
 }
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.buffer=buffer;texture.offset=offset;texture.rowBytes=row;return texture;
}
// 2026-12-15: a driver without YCbCr textures (relish-metal answers nmb_texture_new_on_surface with NULL): a two-plane
// 8-bit 4:2:0 frame ('420v' video range, '420f' full range) is answered with an RGB texture of our own (BGRA8, the
// frame's size) and two plain textures over the surface, its luma (R8) and chroma (RG8, half size). Every command buffer
// that binds the RGB texture first sends, on the same queue, a pass that fills it from the planes (ycbcr.metal), so it
// shows the frame the surface holds then. The matrix comes from the surface (601, 709, 2020; 601 when unnamed).
#include "ycbcr_metallib.h"
static std::atomic<uint64_t> gYCbCrPasses{0};
static id<MTLRenderPipelineState> ycbcrPipeline(void) {
 static std::mutex lock;static id<MTLRenderPipelineState> state;static bool failed;
 std::lock_guard<std::mutex> guard(lock);
 if(state || failed)return state;
 NSError *error=nil;
 dispatch_data_t data=dispatch_data_create(kYCbCrMetallib,kYCbCrMetallib_len,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
 id<MTLLibrary> library=[(id<MTLDevice>)gDeviceObject newLibraryWithData:data error:&error];
 MTLRenderPipelineDescriptor *d=[MTLRenderPipelineDescriptor new];
 d.label=@"sweet YCbCr to RGB";
 d.vertexFunction=[library newFunctionWithName:@"ycc_v"];d.fragmentFunction=[library newFunctionWithName:@"ycc_f"];
 d.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
 state=d.vertexFunction && d.fragmentFunction?[(id<MTLDevice>)gDeviceObject newRenderPipelineStateWithDescriptor:d error:&error]:nil;
 if(!state){failed=true;NBLOG(@"native-metal: YCbCr to RGB: no pipeline: %@",error);}
 return state;
}
static NBTexture *convertedYCbCrTexture(NBBuffer *buffer,MTLTextureDescriptor *d,IOSurfaceRef surface,NSUInteger plane,size_t planes,
                                        NSUInteger offset,NSUInteger row,uint64_t chroma,uint64_t chromaRow,uint32_t matrix) {
 const OSType type=IOSurfaceGetPixelFormat(surface);
 const bool full=type=='420f';
 static std::atomic<uint32_t> said{0};
 if(planes!=2 || plane!=0 || (type!='420v' && type!='420f') || !chroma || !chromaRow){
  if(said++<8)NBLOG(@"native-metal: YCbCr surface '%c%c%c%c' plane %lu of %zu: no conversion for it",(char)(type>>24),(char)(type>>16),
   (char)(type>>8),(char)type,(unsigned long)plane,planes);
  return nil;
 }
 if(!ycbcrPipeline())return nil;
 const NSUInteger w=IOSurfaceGetWidth(surface),h=IOSurfaceGetHeight(surface);
 MTLTextureDescriptor *ld=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:NO];
 ld.usage=MTLTextureUsageShaderRead;
 MTLTextureDescriptor *cd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:(w+1)/2 height:(h+1)/2 mipmapped:NO];
 cd.usage=MTLTextureUsageShaderRead;
 NBTexture *luma=textureOnBuffer(buffer,ld,offset,row,true),*chromaTexture=textureOnBuffer(buffer,cd,(NSUInteger)chroma,(NSUInteger)chromaRow,true);
 MTLTextureDescriptor *rd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
 rd.storageMode=MTLStorageModePrivate;rd.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
 id<MTLTexture> rgb=[(id<MTLDevice>)gDeviceObject newTextureWithDescriptor:rd];
 if(!luma || !chromaTexture || ![(id)rgb isKindOfClass:[NBTexture class]]){
  if(said++<8)NBLOG(@"native-metal: YCbCr surface %#x: planes or RGB texture not made",IOSurfaceGetID(surface));
  return nil;
 }
 luma.surface=(IOSurfaceRef)CFRetain(surface);chromaTexture.surface=(IOSurfaceRef)CFRetain(surface);
 // v = (Y, Cb, Cr, 1) as sampled (0..1): range first, then the matrix (Kr, Kb per standard)
 double kr=0.299,kb=0.114;
 if(matrix==2){kr=0.2126;kb=0.0722;}else if(matrix==3){kr=0.2627;kb=0.0593;}else if(matrix==4){kr=0.212;kb=0.087;}
 const double kg=1.0-kr-kb;
 const double ys=full?1.0:255.0/219.0,yo=full?0.0:-16.0/219.0,cs=full?1.0:255.0/224.0,co=-128.0/255.0*cs;
 // R = Y + 2(1-kr) Cr, G = Y - 2kb(1-kb)/kg Cb - 2kr(1-kr)/kg Cr, B = Y + 2(1-kb) Cb (Cb, Cr centred)
 const double rcr=2*(1-kr),gcb=-2*kb*(1-kb)/kg,gcr=-2*kr*(1-kr)/kg,bcb=2*(1-kb);
 float p[12]={
  (float)ys,0.0f,(float)(rcr*cs),(float)(yo+rcr*co),
  (float)ys,(float)(gcb*cs),(float)(gcr*cs),(float)(yo+(gcb+gcr)*co),
  (float)ys,(float)(bcb*cs),0.0f,(float)(yo+bcb*co)};
 objc_setAssociatedObject(rgb,"yccLuma",luma,OBJC_ASSOCIATION_RETAIN);
 objc_setAssociatedObject(rgb,"yccChroma",chromaTexture,OBJC_ASSOCIATION_RETAIN);
 objc_setAssociatedObject(rgb,"yccParams",[NSData dataWithBytes:p length:sizeof p],OBJC_ASSOCIATION_RETAIN);
 static std::atomic<uint32_t> made{0};
 if(made++<3)NBLOG(@"native-metal: YCbCr surface %#x '%c%c%c%c' %lux%lu (matrix %u): RGB texture of ours, converted per command buffer",
  IOSurfaceGetID(surface),(char)(type>>24),(char)(type>>16),(char)(type>>8),(char)type,(unsigned long)w,(unsigned long)h,matrix);
 (void)d;
 return (NBTexture *)rgb;
}
// guacamole: the two-plane YCbCr formats (500-545: YCBCR8_420_2P and kin), which QuartzCore asks over plane 0 of a decoded '420v'
// frame and which the runtime makes only with the surface's facts (OSType, size, chroma plane, kIOSurfaceYCbCrMatrix): video was black
static NBTexture *surfaceYCbCrTexture(NBBuffer *buffer,MTLTextureDescriptor *d,IOSurfaceRef surface,NSUInteger plane,size_t planes,
                                      NSUInteger offset,NSUInteger row) {
 NmbTextureDescriptor descriptor;if(!buffer || !textureDescriptor(d,&descriptor))return nil;
 const uintptr_t base=(uintptr_t)IOSurfaceGetBaseAddress(surface);
 const uint64_t chroma=planes>1?(uintptr_t)IOSurfaceGetBaseAddressOfPlane(surface,1)-base:0,chromaRow=planes>1?IOSurfaceGetBytesPerRowOfPlane(surface,1):0;
 uint32_t matrix=0;
 CFTypeRef m=IOSurfaceCopyValue(surface,CFSTR("IOSurfaceYCbCrMatrix"));
 if(m && CFGetTypeID(m)==CFStringGetTypeID()){
  NSString *s=(__bridge NSString *)m;
  matrix=[s isEqualToString:@"ITU_R_601_4"]?1:[s isEqualToString:@"ITU_R_709_2"]?2:[s isEqualToString:@"ITU_R_2020"]?3:
   [s isEqualToString:@"SMPTE_240M_1995"]?4:7;
 }
 if(m)CFRelease(m);
 NmbTexture *handle=nmb_texture_new_on_surface(buffer.handle,&descriptor,offset,row,planes>0,IOSurfaceGetPixelFormat(surface),plane,
  IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),chroma,chromaRow,matrix);
 if(!handle){
  if(NBTexture *converted=convertedYCbCrTexture(buffer,d,surface,plane,planes,offset,row,chroma,chromaRow,matrix))return converted;
  NBLOG(@"native-metal: YCbCr texture over surface refused: %@",lastError());return nil;
 }
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.buffer=buffer;texture.offset=offset;texture.rowBytes=row;return texture;
}
@implementation NBBuffer (Textures)
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)row {
 return (id<MTLTexture>)textureOnBuffer(self,d,offset,row,false);
}
- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset bytesPerRow:(NSUInteger)row bytesPerImage:(NSUInteger)image {
 NmbTextureDescriptor descriptor;if(!textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_texture_new_linear(self.handle,&descriptor,offset,row,image);
 // 2026-12-15 (WebKit's path data on relish-metal, which has no linear textures): a 2D one is a texture over the buffer
 // (staged when its rows do not suit the driver)
 if(!handle && d.textureType==MTLTextureType2D)if(NBTexture *t=textureOnBuffer(self,d,offset,row,false))return (id<MTLTexture>)t;
 if(!handle){NBLOG(@"native-metal: linear texture refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.buffer=self;texture.offset=offset;texture.rowBytes=row;return (id<MTLTexture>)texture;
}
@end

// ---- libraries, functions, states ----
@interface NBLibrary : NBObject
@property(nonatomic) NmbLibrary *handle;
@end
@interface NBFunction : NBObject
@property(nonatomic) NmbFunction *handle;
@property(nonatomic,copy) NSString *name;
@property(nonatomic) MTLFunctionType functionType;
@property(nonatomic) std::string constantsText;   // name:type:hex of each constant value it was specialized with (the journal's)
@property(nonatomic,strong) id library;           // 2026-12-13: its NBLibrary, for reflection (nmb_library_reflection_text)
@end
// 2026-12-13: pipeline reflection (MTLPipelineOptionBufferTypeInfo / ArgumentInfo). bgfx (Minecraft) asks it for every render
// pipeline to find its uniforms and recreated the pipelines forever while we answered nil. Built from the bridge's reflection of
// each function (nmb_library_reflection_text): one object answers MTLArgument's and MTLBinding's properties, structs one level deep.
@interface NBReflArray : NSObject
@property(nonatomic) MTLDataType elementType;
@property(nonatomic) NSUInteger arrayLength,stride,argumentIndexStride;
@end
@implementation NBReflArray
- (MTLStructType *)elementStructType {return nil;}
- (MTLArrayType *)elementArrayType {return nil;}
- (MTLTextureReferenceType *)elementTextureReferenceType {return nil;}
- (MTLPointerType *)elementPointerType {return nil;}
- (MTLDataType)dataType {return MTLDataTypeArray;}
@end
@interface NBReflMember : NSObject
@property(nonatomic,copy) NSString *name;
@property(nonatomic) NSUInteger offset,argumentIndex;
@property(nonatomic) MTLDataType dataType;
@property(nonatomic,strong) NBReflArray *array;
@end
@implementation NBReflMember
- (MTLStructType *)structType {return nil;}
- (MTLArrayType *)arrayType {return (MTLArrayType *)_array;}
- (MTLTextureReferenceType *)textureReferenceType {return nil;}
- (MTLPointerType *)pointerType {return nil;}
@end
@interface NBReflStruct : NSObject
@property(nonatomic,strong) NSMutableArray *list;
@end
@implementation NBReflStruct
- (NSArray *)members {return _list;}
- (MTLStructMember *)memberByName:(NSString *)name {
 for(NBReflMember *m in _list)if([m.name isEqualToString:name])return (MTLStructMember *)m;
 return nil;
}
- (MTLDataType)dataType {return MTLDataTypeStruct;}
@end
@interface NBReflArgument : NSObject
@property(nonatomic,copy) NSString *name;
@property(nonatomic) NSUInteger type,access,index,bufferAlignment,bufferDataSize,threadgroupMemoryAlignment,threadgroupMemoryDataSize,
 arrayLength,textureType;
@property(nonatomic) BOOL active,depthTexture;
@property(nonatomic) MTLDataType bufferDataType,textureDataType;
@property(nonatomic,strong) NBReflStruct *structType;
@end
@implementation NBReflArgument
- (BOOL)isActive {return _active;}
- (BOOL)isUsed {return _active;}
- (BOOL)used {return _active;}
- (BOOL)isArgument {return NO;}
- (BOOL)argument {return NO;}
- (BOOL)isDepthTexture {return _depthTexture;}
- (MTLStructType *)bufferStructType {return (MTLStructType *)_structType;}
- (MTLPointerType *)bufferPointerType {return nil;}
- (NSString *)description {return [NSString stringWithFormat:@"<NBReflArgument %@ type %lu index %lu%@>",_name,(unsigned long)_type,(unsigned long)_index,_active?@"":@" unused"];}
@end
@interface NBReflPipeline : NSObject
@property(nonatomic,strong) NSArray *vertexArguments,*fragmentArguments;
@end
@implementation NBReflPipeline
- (NSArray *)vertexBindings {return _vertexArguments;}
- (NSArray *)fragmentBindings {return _fragmentArguments;}
- (NSArray *)tileArguments {return nil;}
- (NSArray *)tileBindings {return nil;}
- (NSArray *)objectBindings {return nil;}
- (NSArray *)meshBindings {return nil;}
- (NSArray *)arguments {return _vertexArguments;}
- (NSArray *)bindings {return _vertexArguments;}
- (uint64_t)usageFlags {return 0;}
@end
static NSArray *reflectionArguments(id function) {
 if(![function isKindOfClass:[NBFunction class]])return nil;
 NBFunction *f=(NBFunction *)function;
 id lib=f.library;if(!lib || !f.name)return nil;
 NmbLibrary *handle=((NBLibrary *)lib).handle;
 std::vector<char> text(16384);
 size_t need=nmb_library_reflection_text(handle,f.name.UTF8String,text.data(),text.size());
 if(need==0)return nil;
 if(need>=text.size()){text.resize(need+1);nmb_library_reflection_text(handle,f.name.UTF8String,text.data(),text.size());}
 NSMutableArray *out=[NSMutableArray array];NBReflArgument *last=nil;
 for(NSString *line in [@(text.data()) componentsSeparatedByString:@"\n"]){
  NSArray<NSString *> *c=[line componentsSeparatedByString:@"\t"];
  if(c.count>=6 && [c[0] isEqualToString:@"B"]){
   NBReflArgument *a=[NBReflArgument new];a.name=c[1];a.type=(NSUInteger)c[2].integerValue;a.index=(NSUInteger)c[3].integerValue;
   a.active=c[4].integerValue!=0;a.access=(NSUInteger)c[5].integerValue;
   if(a.type==0 && c.count>=10){a.bufferAlignment=(NSUInteger)c[6].longLongValue;a.bufferDataSize=(NSUInteger)c[7].longLongValue;
    a.bufferDataType=(MTLDataType)c[8].integerValue;if(c[9].integerValue){a.structType=[NBReflStruct new];a.structType.list=[NSMutableArray array];}}
   else if(a.type==2 && c.count>=10){a.textureType=(NSUInteger)c[6].integerValue;a.textureDataType=(MTLDataType)c[7].integerValue;
    a.depthTexture=c[8].integerValue!=0;a.arrayLength=(NSUInteger)c[9].integerValue;}
   else if(a.type==1 && c.count>=8){a.threadgroupMemoryAlignment=(NSUInteger)c[6].longLongValue;a.threadgroupMemoryDataSize=(NSUInteger)c[7].longLongValue;}
   if(!a.arrayLength)a.arrayLength=1;
   [out addObject:a];last=a;
  } else if(c.count>=7 && [c[0] isEqualToString:@"M"] && last.structType){
   NBReflMember *m=[NBReflMember new];m.name=c[1];m.offset=(NSUInteger)c[2].longLongValue;m.dataType=(MTLDataType)c[3].integerValue;
   if(c[4].integerValue){NBReflArray *arr=[NBReflArray new];arr.arrayLength=(NSUInteger)c[4].integerValue;arr.elementType=(MTLDataType)c[5].integerValue;
    arr.stride=(NSUInteger)c[6].longLongValue;m.array=arr;}
   [last.structType.list addObject:m];
  }
 }
 return out;
}
// 2026-12-12: MTLVertexAttribute / MTLAttribute as vertexAttributes and stageInputAttributes answer them (MTLVertexAttribute's
// getters: isActive, isPatchData, isPatchControlPointData). From Project Relish's adrenometal-vattr (MIT).
@interface NBAttribute : NSObject
@property(nonatomic,copy) NSString *name;
@property(nonatomic) NSUInteger attributeIndex;
@property(nonatomic) MTLDataType attributeType;
@property(nonatomic) BOOL active,patchData,patchControlPointData;
@end
@implementation NBAttribute
- (BOOL)isActive {return _active;}
- (BOOL)isPatchData {return _patchData;}
- (BOOL)isPatchControlPointData {return _patchControlPointData;}
- (NSString *)description {return [NSString stringWithFormat:@"<NBAttribute %@ [[attribute(%lu)]] type %lu%@>",_name,(unsigned long)_attributeIndex,
                                    (unsigned long)_attributeType,_active?@"":@" inactive"];}
@end
// bgfx (Minecraft) builds its vertex descriptors from vertexAttributes; unanswered (nil), every one was empty and the game drew
// nothing after the Mojang splash. nil when the function has none (as Metal).
static NSArray *functionAttributes(NmbFunction *handle,bool stageInput) {
 if(!handle)return nil;
 const int32_t n=nmb_function_attribute_count(handle,stageInput);if(n<0)return nil;
 NSMutableArray *out=[NSMutableArray arrayWithCapacity:(NSUInteger)n];
 for(int32_t i=0;i<n;i++) {
  char name[256]={};uint64_t index=0,type=0;uint32_t flags=0;
  if(!nmb_function_attribute_at(handle,stageInput,(uint32_t)i,name,sizeof name,&index,&type,&flags))return nil;
  NBAttribute *a=[NBAttribute new];a.name=@(name);a.attributeIndex=(NSUInteger)index;a.attributeType=(MTLDataType)type;
  a.active=(flags&1)!=0;a.patchData=(flags&2)!=0;a.patchControlPointData=(flags&4)!=0;[out addObject:a];
 }
 return out;
}
@implementation NBFunction
- (void)dealloc {nmb_function_release(_handle);}
- (MTLFunctionOptions)options {return MTLFunctionOptionNone;}
- (NSArray *)vertexAttributes {return functionAttributes(_handle,false);}
- (NSArray *)stageInputAttributes {return functionAttributes(_handle,true);}
@end
// The target's own accessors of MTLFunctionConstantValues (as the offline frontend reads them); their ABI is checked before any call.
@interface MTLFunctionConstantValues (NBOriginalConstantAccess)
- (NSArray *)newIndexedConstantArray;
- (NSArray *)newNamedConstantArray;
@end
@protocol NBOriginalConstantValue
- (NSUInteger)dataType;
- (void *)data;
- (NSUInteger)index;
- (NSString *)name;
@end
static bool methodABI(id object,SEL selector,const char *encoding) {
 Method method=class_getInstanceMethod(object_getClass(object),selector);
 return method && !strcmp(method_getTypeEncoding(method),encoding);
}
// Bytes of a function constant of MTLDataType `type`: lanes packed tightly, as metal2vulkan takes them (its CLI: bool3 = 3 bytes).
// 3-wide vectors added for iOS 16, whose QuartzCore specialises fixed_frag with uchar3 fc_color_opcodes0/1 (MTLDataTypeUChar3).
static uint64_t constantBytes(uint64_t type) {
 switch(type) {
  case 5:case 31:case 35:return 12;	/* float3, int3, uint3 */
  case 18:case 39:case 43:return 6;	/* half3, short3, ushort3 */
  case 47:case 51:case 55:return 3;	/* char3, uchar3, bool3 */
  case 83:case 87:return 24;		/* long3, ulong3 */
  case 3:case 29:case 33:return 4;
  case 4:case 30:case 34:return 8;
  case 6:case 32:case 36:return 16;
  case 16:case 37:case 41:return 2;
  case 17:case 38:case 42:return 4;
  case 19:case 40:case 44:return 8;
  case 45:case 49:case 53:return 1;
  case 46:case 50:case 54:return 2;
  case 48:case 52:case 56:return 4;
  case 81:case 85:return 8;
  case 82:case 86:return 16;
  case 84:case 88:return 32;
  default:return 0;
 }
}
static std::string quartzCoreCallers();
@implementation NBLibrary
- (void)dealloc {nmb_library_release(_handle);}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values error:(NSError **)error {
 if(!name || !values || !methodABI(values,@selector(newIndexedConstantArray),"@16@0:8") || !methodABI(values,@selector(newNamedConstantArray),"@16@0:8")) {
  NBLOG(@"native-metal: %@: unqualified function constant values (%s)",name,values?object_getClassName(values):"nil");
  if(error)*error=nbError(@"unqualified function constant values");return nil;
 }
 MTLFunctionConstantValues *snapshot=[values copy];
 NSArray *indexed=[snapshot newIndexedConstantArray],*named=[snapshot newNamedConstantArray];
 std::vector<NmbConstant> constants;
 for(unsigned group=0;group<2;group++)for(id value in (group?named:indexed)) {
  if(!methodABI(value,@selector(dataType),"Q16@0:8") || !methodABI(value,@selector(data),"^v16@0:8") ||
     !methodABI(value,group?@selector(name):@selector(index),group?"@16@0:8":"Q16@0:8")) {
   NBLOG(@"native-metal: %@: unqualified constant value ABI (%s)",name,object_getClassName(value));
   if(error)*error=nbError(@"unqualified constant value ABI");return nil;
  }
  id<NBOriginalConstantValue> v=value;
  const uint64_t bytes=constantBytes(v.dataType);
  if(!bytes || !v.data){NBLOG(@"native-metal: %@: constant type %lu is not qualified",name,(unsigned long)v.dataType);
   if(error)*error=nbError([NSString stringWithFormat:@"constant type %lu is not qualified",(unsigned long)v.dataType]);return nil;}
  constants.push_back({v.dataType,group?0:v.index,group?v.name.UTF8String:nullptr,v.data,bytes});
 }
 std::string text;
 for(const NmbConstant &c:constants) {
  char head[32];if(!c.name)snprintf(head,sizeof head,"#%llu",(unsigned long long)c.index);
  text+=text.empty()?"":" ";text+=c.name?c.name:head;snprintf(head,sizeof head,":%llu:",(unsigned long long)c.type);text+=head;
  for(uint64_t i=0;i<c.length;i++){snprintf(head,sizeof head,"%02x",((const uint8_t *)c.bytes)[i]);text+=head;}
 }
 const uint64_t functionBegan=nowUs();
 NmbFunction *handle=nmb_function_new_specialized(_handle,name.UTF8String,constants.data(),(uint32_t)constants.size());gTimeFunction.add(functionBegan);
 // One S line per specialization (int-155: every QuartzCore pipeline was made on its draw, and a refused generic function would leave its
 // generic pipeline unmade without a word): the function, its constants, the time, the refusal and QuartzCore's callers.
 if(!gJournalPath.empty()) {
  char head[96];snprintf(head,sizeof head,"S t=%llu us=%llu ok=%d name=",(unsigned long long)((functionBegan-gJournalBegan)/1000),
      (unsigned long long)(nowUs()-functionBegan),handle?1:0);
  journal(head+std::string(name.UTF8String?:"?")+" k="+text+(handle?std::string():" err="+std::string(lastError().UTF8String?:"?"))+" | "+quartzCoreCallers());
 }
 if(!handle){
  noteProblem([NSString stringWithFormat:@"specialized function %@: %@",name,lastError()]);
  if(error)*error=nbError([NSString stringWithFormat:@"specialized function: %@",lastError()]);return nil;
 }
 NBFunction *function=[NBFunction new];function.handle=handle;function.name=name;function.functionType=(MTLFunctionType)nmb_function_type(handle);function.library=self;
 function.constantsText=text;if(error)*error=nil;return (id<MTLFunction>)function;
}
- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values completionHandler:(void (^)(id<MTLFunction>,NSError *))handler {
 NSError *error=nil;id<MTLFunction> function=[self newFunctionWithName:name constantValues:values error:&error];
 handler(function,error);
}
// 2026-12-15: Apple Maps (VectorKit) makes its functions with a pipeline library (an SPI form): there is none to share
// here, so the plain form; and the descriptor forms with completion handlers, for the same callers.
- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
                        pipelineLibrary:(id)library error:(NSError **)error {
 (void)library;
 if(!values){id<MTLFunction> f=[self newFunctionWithName:name];if(!f && error)*error=nbError([NSString stringWithFormat:@"function %@: %@",name,lastError()]);
  else if(error)*error=nil;return f;}
 return [self newFunctionWithName:name constantValues:values error:error];
}
- (void)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d completionHandler:(void (^)(id<MTLFunction>,NSError *))handler {
 NSError *error=nil;id<MTLFunction> function=[self newFunctionWithDescriptor:d error:&error];
 handler(function,error);
}
- (MTLLibraryType)type {return MTLLibraryTypeExecutable;}
// The descriptor's name and constants; its specialized name only labels Metal's function and its options ask for compile-time work the
// runtime does when the function is made.
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d error:(NSError **)error {
 if(!d.name){if(error)*error=nbError(@"a function name is required");return nil;}
 if(d.constantValues)return [self newFunctionWithName:d.name constantValues:d.constantValues error:error];
 id<MTLFunction> function=[self newFunctionWithName:d.name];
 if(!function){if(error)*error=nbError([NSString stringWithFormat:@"function %@: %@",d.name,lastError()]);return nil;}
 if(error)*error=nil;return function;
}
- (NSArray<NSString *> *)functionNames {
 NSMutableArray *names=[NSMutableArray array];
 for(uint32_t i=0,n=nmb_library_function_count(_handle);i<n;i++) {
  char name[256];nmb_library_function_name(_handle,i,name,sizeof name);[names addObject:[NSString stringWithUTF8String:name]];
 }
 return names;
}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name {
 const uint64_t functionBegan=nowUs();
 NmbFunction *handle=name?nmb_function_new(_handle,name.UTF8String):nullptr;gTimeFunction.add(functionBegan);
 if(!handle)return nil;
 NBFunction *function=[NBFunction new];function.handle=handle;function.name=name;function.functionType=(MTLFunctionType)nmb_function_type(handle);function.library=self;
 return (id<MTLFunction>)function;
}
@end
@interface NBComputePipeline : NBObject
@property(nonatomic) NmbComputePipeline *handle;
@end
@implementation NBComputePipeline
- (void)dealloc {nmb_compute_pipeline_release(_handle);}
- (NSUInteger)maxTotalThreadsPerThreadgroup {return nmb_compute_pipeline_max_threads(_handle);}
- (NSUInteger)threadExecutionWidth {return nmb_compute_pipeline_execution_width(_handle);}
@end
@interface NBRenderPipeline : NBObject
@property(nonatomic) NmbRenderPipeline *handle;
@end
@implementation NBRenderPipeline
- (void)dealloc {nmb_render_pipeline_release(_handle);}
// The threadgroup size a tile dispatch of this pipeline could use: the device's limit (no tile shaders are offered).
- (NSUInteger)maxTotalThreadsPerThreadgroup {
 uint64_t s[3]={};if(!nmb_device_max_threads_per_threadgroup(gDevice,s))return 0;
 return s[0];
}
@end
@interface NBSampler : NBObject
@property(nonatomic) NmbSampler *handle;
@end
@implementation NBSampler
- (void)dealloc {nmb_sampler_release(_handle);}
- (NSUInteger)pixelFormat {return MTLPixelFormatInvalid;}   // SPI: a sampler built from a plain descriptor names no format
@end
@interface NBDepthStencil : NBObject
@property(nonatomic) NmbDepthStencil *handle;
@end
@implementation NBDepthStencil
- (void)dealloc {nmb_depth_stencil_release(_handle);}
@end

// ---- events and fences ----
@interface NBEvent : NBObject
@property(nonatomic) NmbEvent *handle;
@end
@implementation NBEvent
- (void)dealloc {nmb_event_release(_handle);}
@end
@interface NBSharedEvent : NBEvent
@end
static void notified(void *context,uint64_t value);
@implementation NBSharedEvent
- (uint64_t)signaledValue {return nmb_shared_event_value(self.handle);}
- (void)setSignaledValue:(uint64_t)value {nmb_shared_event_set_value(self.handle,value);}
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds {return nmb_shared_event_wait(self.handle,value,milliseconds);}
// The block runs on the listener's dispatch queue (Metal's contract); the bridge's listener thread only forwards it there.
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value block:(MTLSharedEventNotificationBlock)block {
 if(!block)return;
 dispatch_queue_t queue=listener.dispatchQueue?:dispatch_get_global_queue(QOS_CLASS_DEFAULT,0);
 NSArray *job=@[self,queue,[block copy]];
 if(!nmb_shared_event_notify(self.handle,value,notified,(__bridge_retained void *)job)) {
  (void)(__bridge_transfer NSArray *)(__bridge void *)job;
  NBLOG(@"native-metal: notifyListener refused: %@",lastError());
 }
}
// A handle for another process needs a kernel-backed event this bridge does not have yet: refused, never a handle that could not work.
- (MTLSharedEventHandle *)newSharedEventHandle {
 if(gMissing)gMissing("NBSharedEvent","newSharedEventHandle (cross-process)");
 return nil;
}
@end
static void notified(void *context,uint64_t value) {
 NSArray *job=(__bridge_transfer NSArray *)context;
 id<MTLSharedEvent> event=job[0];MTLSharedEventNotificationBlock block=job[2];
 dispatch_async(job[1],^{block(event,value);});
}
@interface NBFence : NBObject
@property(nonatomic) NmbFence *handle;
@end
@implementation NBFence
- (void)dealloc {nmb_fence_release(_handle);}
@end

// ---- command buffers and encoders ----
@interface NBQueue : NBObject
@property(nonatomic) NmbQueue *handle;
@property(atomic,strong) dispatch_queue_t completionQueue;   // SPI: where command buffers' handlers run (nil: the runtime's thread)
@end
// 2026-12-13: which pipelines a GPU hang ran. Minecraft's world hung the GPU every ~5 s (the kernel's 0185 recovery
// dropped the job each time). Source libraries get a tag (FNV-1a of their source), render pipelines "v<tag>/f<tag>",
// a command buffer remembers the pipelines it bound; one that completes more than 1.5 s after its commit (the hung
// one and those queued behind it) logs them, and the sources of those tags go to the app's tmp/mtl2-hang/<tag>.metal.
static std::mutex gSourceLock;
static std::unordered_map<std::string,std::string> gSources;   // tag -> source
static NSString *sourceTag(NSString *source) {
 const char *c=source.UTF8String;uint32_t h=2166136261u;
 for(;c && *c;c++){h^=(uint8_t)*c;h*=16777619u;}
 return [NSString stringWithFormat:@"%08x",h];
}
static NSString *functionTag(id function) {
 if(!function)return @"-";
 id lib=[function respondsToSelector:@selector(library)]?[function performSelector:@selector(library)]:nil;
 NSString *t=lib?objc_getAssociatedObject(lib,"srcTag"):nil;
 return t?t:@"bin";
}
static void dumpHangSource(NSString *tag) {
 static NSMutableSet *done;static std::mutex lock;
 std::lock_guard<std::mutex> g(lock);
 if(!done)done=[NSMutableSet set];
 if([done containsObject:tag])return;
 [done addObject:tag];
 std::string src;
 {std::lock_guard<std::mutex> l(gSourceLock);auto it=gSources.find(tag.UTF8String);if(it==gSources.end())return;src=it->second;}
 // the app's own tmp: a sandboxed game cannot create directories in /var/local
 NSString *dir=[NSTemporaryDirectory() stringByAppendingPathComponent:@"mtl2-hang"];
 mkdir(dir.fileSystemRepresentation,0755);
 NSString *path=[dir stringByAppendingPathComponent:[tag stringByAppendingString:@".metal"]];
 static std::atomic<uint32_t> told{0};
 if(told++==0)NBLOG(@"native-metal: sources of hung pipelines go to %@",dir);
 [[NSData dataWithBytes:src.data() length:src.size()] writeToFile:path atomically:YES];
}
@interface NBCommandBuffer : NBObject {
@public
 EncodedWork encodedWork;   // the command buffer's single encoder thread, not global counter deltas
 uint64_t createdUs;
}
@property(nonatomic) NmbCommandBuffer *handle;
@property(nonatomic,strong) NBQueue *queue;
@property(atomic,copy) NSString *encodeFailure;
@property(atomic) BOOL committed,failedLocally;
@property(nonatomic) uint64_t committedUs;
@property(nonatomic) uint32_t commitIndex;
@property(nonatomic,strong) NSMutableArray *scheduledHandlers,*completedHandlers;
@property(nonatomic,strong) NSMutableSet *surfaces;
@property(nonatomic,strong) NSMutableSet *rotatedShadows;   // landscape stand-ins rendered into (rotatedSurfaceTexture)
// Runtime handles retain GPU storage, but only the Objective-C owner retains
// a no-copy deallocator, its memory owner and texture/heap ancestry.
@property(nonatomic,strong) NSMutableSet *resourceOwners;
@property(nonatomic,strong) dispatch_group_t handlers;
@property(nonatomic,strong) dispatch_group_t schedulingHandlers;
@property(nonatomic) BOOL schedulingDelivered;
@property(atomic,strong) NSMutableOrderedSet *pipelinesUsed;   // tags of the pipelines bound (hang diagnosis)
@property(atomic) BOOL drewSurface;   // rendered into an IOSurface (a drawable): waitUntilScheduled waits for the GPU
@property(atomic,strong) NSMutableArray *drawnSurfaces;   // those textures (diagnostics; _surfaces is emptied at completion)
- (void)refuse:(NSString *)what;
- (void)usedPipeline:(id)state;
@end
// 2026-12-15 (convertedYCbCrTexture): fill the RGB texture from its surface's planes with a command buffer of its own,
// committed on the same queue before `cb` (which is still being encoded), once per command buffer that binds it.
// stagedTextureOnBuffer's copy: once per command buffer that binds the texture, a blit command buffer of its own on the
// same queue, committed before it
static void copyStagedBefore(NBCommandBuffer *cb,NBTexture *t) {
 if(!cb || cb.committed)return;
 NSMutableSet *done=objc_getAssociatedObject(cb,"stageDone");
 if(!done){done=[NSMutableSet set];objc_setAssociatedObject(cb,"stageDone",done,OBJC_ASSOCIATION_RETAIN);}
 NSValue *key=[NSValue valueWithNonretainedObject:t];
 if([done containsObject:key])return;
 [done addObject:key];
 NBBuffer *buffer=objc_getAssociatedObject(t,"stageBuffer");NSArray *at=objc_getAssociatedObject(t,"stageAt");
 if(!buffer || at.count!=2)return;
 const NSUInteger offset=[at[0] unsignedIntegerValue],row=[at[1] unsignedIntegerValue];
 const NSUInteger w=t.descriptor.width,h=t.descriptor.height;
 if(t.surface)sys_dcache_flush(IOSurfaceGetBaseAddress(t.surface),IOSurfaceGetAllocSize(t.surface));   // decoder's DMA writes
 id<MTLCommandBuffer> copy=[(id<MTLCommandQueue>)cb.queue commandBuffer];
 id<MTLBlitCommandEncoder> e=[copy blitCommandEncoder];
 if(!e)return;
 [e copyFromBuffer:(id<MTLBuffer>)buffer sourceOffset:offset sourceBytesPerRow:row sourceBytesPerImage:row*h
  sourceSize:MTLSizeMake(w,h,1) toTexture:(id<MTLTexture>)t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
 [e endEncoding];
 [copy commit];
}
static void convertYCbCrBefore(NBCommandBuffer *cb,NBTexture *rgb) {
 if(!cb || cb.committed)return;
 NSMutableSet *done=objc_getAssociatedObject(cb,"yccDone");
 if(!done){done=[NSMutableSet set];objc_setAssociatedObject(cb,"yccDone",done,OBJC_ASSOCIATION_RETAIN);}
 NSValue *key=[NSValue valueWithNonretainedObject:rgb];
 if([done containsObject:key])return;
 [done addObject:key];
 id<MTLRenderPipelineState> state=ycbcrPipeline();
 id<MTLTexture> luma=objc_getAssociatedObject(rgb,"yccLuma"),chroma=objc_getAssociatedObject(rgb,"yccChroma");
 NSData *params=objc_getAssociatedObject(rgb,"yccParams");
 id<MTLCommandBuffer> pass=[(id<MTLCommandQueue>)cb.queue commandBuffer];
 if(!state || !luma || !chroma || !params || !pass)return;
 MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
 rp.colorAttachments[0].texture=(id<MTLTexture>)rgb;rp.colorAttachments[0].loadAction=MTLLoadActionDontCare;
 rp.colorAttachments[0].storeAction=MTLStoreActionStore;
 id<MTLRenderCommandEncoder> e=[pass renderCommandEncoderWithDescriptor:rp];
 if(!e)return;
 [e setRenderPipelineState:state];
 [e setFragmentTexture:luma atIndex:0];[e setFragmentTexture:chroma atIndex:1];
 [e setFragmentBytes:params.bytes length:params.length atIndex:0];
 [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
 [e endEncoding];
 [pass commit];
 const uint64_t n=++gYCbCrPasses;
 if(n<=3 || n%600==0)NBLOG(@"native-metal: YCbCr to RGB pass %llu (%lux%lu)",(unsigned long long)n,(unsigned long)rgb.descriptor.width,
  (unsigned long)rgb.descriptor.height);
}
#include "stagecopy_metallib.h"
static id<MTLComputePipelineState> stageCopyPipeline(void) {
 static std::mutex lock;static id<MTLComputePipelineState> state;static bool failed;
 std::lock_guard<std::mutex> guard(lock);
 if(state || failed)return state;
 NSError *error=nil;
 dispatch_data_t data=dispatch_data_create(kStageCopyMetallib,kStageCopyMetallib_len,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
 id<MTLLibrary> library=[(id<MTLDevice>)gDeviceObject newLibraryWithData:data error:&error];
 id<MTLFunction> f=[library newFunctionWithName:@"stage_copy"];
 state=f?[(id<MTLDevice>)gDeviceObject newComputePipelineStateWithFunction:f error:&error]:nil;
 if(!state){failed=true;NBLOG(@"native-metal: staged render targets: no copy-back pipeline: %@",error);}
 return state;
}
// stagedTextureOnBuffer's render targets: the texels written back into the surface's buffer at its rows (stage_copy)
static void stageCopyBack(NBCommandBuffer *cb,NSSet *targets) {
 id<MTLComputePipelineState> state=stageCopyPipeline();
 if(!state)return;
 id<MTLComputeCommandEncoder> e=[(id<MTLCommandBuffer>)cb computeCommandEncoder];
 if(!e)return;
 [e setComputePipelineState:state];
 for(NBTexture *t in targets){
  NBBuffer *buffer=objc_getAssociatedObject(t,"stageBuffer");NSArray *at=objc_getAssociatedObject(t,"stageAt");
  if(!buffer || at.count!=2)continue;
  const MTLPixelFormat f=(MTLPixelFormat)t.descriptor.format;
  const uint32_t p[4]={(uint32_t)([at[0] unsignedIntegerValue]/4),(uint32_t)([at[1] unsignedIntegerValue]/4),
   (uint32_t)(f==MTLPixelFormatBGRA8Unorm || f==MTLPixelFormatBGRA8Unorm_sRGB),
   (uint32_t)(f==MTLPixelFormatBGRA8Unorm_sRGB || f==MTLPixelFormatRGBA8Unorm_sRGB)};
  [e setTexture:(id<MTLTexture>)t atIndex:0];
  [e setBuffer:(id<MTLBuffer>)buffer offset:0 atIndex:0];
  [e setBytes:p length:sizeof p atIndex:1];
  const NSUInteger w=t.descriptor.width,h=t.descriptor.height;
  [e dispatchThreads:MTLSizeMake(w,h,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];   // 64: within the 128 relish-metal's profile allows
  static std::atomic<uint32_t> said{0};
  if(said++<3)NBLOG(@"native-metal: staged render target %lux%lu written back into its surface (rows %u words)",(unsigned long)w,(unsigned long)h,p[1]);
 }
 [e endEncoding];
}
@interface NBEncoder : NBObject
@property(nonatomic) NmbEncoder *handle;
@property(nonatomic,strong) NBCommandBuffer *commandBuffer;
@end
static void waitForResource(id resource) {
 const uint64_t began=nowUs();
 NSArray *pending;@synchronized(gInFlight){pending=gInFlight.allObjects;}
 for(NBCommandBuffer *commandBuffer in pending) {
  int dependency=-1;
  if([resource isKindOfClass:[NBBuffer class]])dependency=nmb_command_buffer_uses_buffer(commandBuffer.handle,[(NBBuffer *)resource handle]);
  else if([resource isKindOfClass:[NBTexture class]])dependency=nmb_command_buffer_uses_texture(commandBuffer.handle,[(NBTexture *)resource handle]);
  gResourceChecks++;
  // An unknown result retains the old conservative wait. False means no matching storage
  // (or GPU work already completed), not a fabricated completion for a pending dependency.
  if(dependency!=0)[(id<MTLCommandBuffer>)commandBuffer waitUntilCompleted];else gResourceSkipped++;
 }
 gTimeResourceWait.add(began);
}
@implementation NBEncoder
- (void)dealloc {if(_handle)nmb_encoder_discard(_handle);}
- (bool)check:(bool)ok what:(const char *)what {
 if(!ok)[_commandBuffer refuse:[NSString stringWithFormat:@"%s: %@",what,lastError()]];
 return ok;
}
- (void)endEncoding {
 NmbEncoder *handle=_handle;_handle=nullptr;
 if(!handle){[_commandBuffer refuse:@"endEncoding twice"];return;}
 [self check:nmb_encoder_end(handle) what:"endEncoding"];
}
- (void)insertDebugSignpost:(NSString *)s {(void)s;}
- (void)pushDebugGroup:(NSString *)s {(void)s;}
- (void)popDebugGroup {}
// Stage 0 compute, 1 vertex, 2 fragment (the bridge's numbering).
// the last buffers bound at indices 0..3 per stage on this thread, for /var/local/mtl2-trace-win's dumps
static thread_local __unsafe_unretained id<MTLBuffer> tBound[3][4];
static thread_local NSUInteger tBoundAt[3][4];
- (void)buffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset index:(NSUInteger)index stage:(uint32_t)stage {
 if(stage<3 && index<4){tBound[stage][index]=buffer;tBoundAt[stage][index]=offset;}
 if(buffer && ![(id)buffer isKindOfClass:[NBBuffer class]]){[_commandBuffer refuse:@"foreign buffer"];return;}
 if(buffer)[_commandBuffer.resourceOwners addObject:buffer];
 [self check:nmb_encoder_set_buffer(_handle,stage,buffer?[(NBBuffer *)buffer handle]:nullptr,offset,(uint32_t)index) what:"setBuffer"];
}
// /var/local/mtl2-dump-wide (2026-12-17, the keyboard's plates): the bytes behind a texture over a buffer at least 1000 texels wide,
// as bound, written once per texture to /var/local/m2v-cache/dump-<w>x<h>-f<format>-r<row>-<n>.raw
static void dumpWide(NBTexture *t) {
 static int on=-1;if(on<0)on=access("/var/local/mtl2-dump-wide",F_OK)==0;
 if(!on || t.descriptor.width<1000)return;
 NBBuffer *b=t.buffer?t.buffer:objc_getAssociatedObject(t,"stageBuffer");
 NSUInteger off=t.offset,row=t.rowBytes;
 if(NSArray *at=objc_getAssociatedObject(t,"stageAt")){off=[at[0] unsignedIntegerValue];row=[at[1] unsignedIntegerValue];}
 if(!b || !row || objc_getAssociatedObject(t,"dumped"))return;
 objc_setAssociatedObject(t,"dumped",@YES,OBJC_ASSOCIATION_RETAIN);
 static std::atomic<uint32_t> n{0};const uint32_t k=n++;if(k>=12)return;
 const NSUInteger h=t.descriptor.height,len=MIN(row*h,b.length-MIN(off,b.length));
 NSString *path=[NSString stringWithFormat:@"/var/local/m2v-cache/dump-%llux%llu-f%u-r%lu-%u.raw",(unsigned long long)t.descriptor.width,
  (unsigned long long)h,(unsigned)t.descriptor.format,(unsigned long)row,k];
 [[NSData dataWithBytes:(const uint8_t *)b.contents+off length:len] writeToFile:path atomically:NO];
 NBLOG(@"native-metal: dumped %@",path);
}
- (void)texture:(id<MTLTexture>)texture index:(NSUInteger)index stage:(uint32_t)stage {
 if(texture && ![(id)texture isKindOfClass:[NBTexture class]]){[_commandBuffer refuse:@"foreign texture"];return;}
 if(texture)dumpWide((NBTexture *)texture);
 if(texture && objc_getAssociatedObject(texture,"yccLuma"))convertYCbCrBefore(_commandBuffer,(NBTexture *)texture);
 if(texture && objc_getAssociatedObject(texture,"stageBuffer"))copyStagedBefore(_commandBuffer,(NBTexture *)texture);
 if(texture)[_commandBuffer.resourceOwners addObject:texture];
 if(texture && [(NBTexture *)texture surface])[_commandBuffer.surfaces addObject:texture];
 [self check:nmb_encoder_set_texture(_handle,stage,texture?[(NBTexture *)texture handle]:nullptr,(uint32_t)index) what:"setTexture"];
}
- (void)sampler:(id<MTLSamplerState>)sampler index:(NSUInteger)index stage:(uint32_t)stage {
 if(sampler && ![(id)sampler isKindOfClass:[NBSampler class]]){[_commandBuffer refuse:@"foreign sampler"];return;}
 [self check:nmb_encoder_set_sampler(_handle,stage,sampler?[(NBSampler *)sampler handle]:nullptr,(uint32_t)index) what:"setSamplerState"];
}
- (void)bytes:(const void *)bytes length:(NSUInteger)length index:(NSUInteger)index stage:(uint32_t)stage {
 [self check:nmb_encoder_set_bytes(_handle,stage,bytes,length,(uint32_t)index) what:"setBytes"];
}
- (void)fence:(id<MTLFence>)fence stages:(uint64_t)stages update:(bool)update {
 if(![(id)fence isKindOfClass:[NBFence class]]){[_commandBuffer refuse:@"foreign fence"];return;}
 NmbFence *handle=[(NBFence *)fence handle];
 [self check:update?nmb_encoder_update_fence(_handle,handle,stages):nmb_encoder_wait_fence(_handle,handle,stages) what:update?"updateFence":"waitForFence"];
}
- (void)updateFence:(id<MTLFence>)fence {[self fence:fence stages:0 update:true];}
- (void)waitForFence:(id<MTLFence>)fence {[self fence:fence stages:0 update:false];}
- (void)offset:(NSUInteger)offset index:(NSUInteger)index stage:(uint32_t)stage {
 if(stage<3 && index<4)tBoundAt[stage][index]=offset;
 [self check:nmb_encoder_set_buffer_offset(_handle,stage,offset,(uint32_t)index) what:"setBufferOffset"];
}
@end

@interface NBComputeEncoder : NBEncoder
@end
@implementation NBComputeEncoder
- (MTLDispatchType)dispatchType {return MTLDispatchTypeSerial;}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
 if(![(id)state isKindOfClass:[NBComputePipeline class]]){[self.commandBuffer refuse:@"foreign compute pipeline"];return;}
 [self.commandBuffer usedPipeline:state];
 [self check:nmb_compute_set_pipeline(self.handle,[(NBComputePipeline *)state handle]) what:"setComputePipelineState"];
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {[self buffer:b offset:o index:i stage:0];}
- (void)setBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {[self offset:o index:i stage:0];}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained [])b offsets:(const NSUInteger [])o withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self buffer:b[k] offset:o[k] index:r.location+k stage:0];
}
- (void)setBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {[self bytes:p length:n index:i stage:0];}
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {[self texture:t index:i stage:0];}
- (void)setTextures:(const id<MTLTexture> __unsafe_unretained [])t withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self texture:t[k] index:r.location+k stage:0];
}
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {[self sampler:s index:i stage:0];}
- (void)setThreadgroupMemoryLength:(NSUInteger)n atIndex:(NSUInteger)i {
 [self check:nmb_compute_set_threadgroup_memory(self.handle,(uint32_t)n,(uint32_t)i) what:"setThreadgroupMemoryLength"];
}
- (void)dispatch:(MTLSize)size group:(MTLSize)group threads:(bool)threads {
 gDispatches++;self.commandBuffer->encodedWork.dispatches++;
 const uint64_t s[3]={size.width,size.height,size.depth},g[3]={group.width,group.height,group.depth};
 [self check:nmb_compute_dispatch(self.handle,s,g,threads) what:"dispatch"];
}
- (void)dispatchThreads:(MTLSize)t threadsPerThreadgroup:(MTLSize)g {[self dispatch:t group:g threads:true];}
- (void)dispatchThreadgroups:(MTLSize)t threadsPerThreadgroup:(MTLSize)g {[self dispatch:t group:g threads:false];}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u {(void)r;(void)u;}
- (void)memoryBarrierWithScope:(MTLBarrierScope)s {(void)s;}
@end

// /var/local/mtl2-trace-win (2026-12-17, backboardd's keyboard plates drawn twice on relish-metal): while the file exists
// (checked twice a second), up to 8000 lines of a window: passes, viewports, scissors, textures bound, bytes, draws and blits
static bool traceWin(void) {
 static std::atomic<uint64_t> next{0};static std::atomic<bool> on{false};static std::atomic<uint32_t> lines{0};
 const uint64_t now=nowUs();
 if(now>=next.load()){next=now+500000;const bool o=access("/var/local/mtl2-trace-win",F_OK)==0;if(o && !on.load())lines=0;on=o;}
 return on.load() && lines++<60000;
}
static NSString *traceTex(id<MTLTexture> t) {
 if(!t)return @"nil";
 if(![(id)t isKindOfClass:[NBTexture class]])return [NSString stringWithFormat:@"foreign %@",NSStringFromClass([(id)t class])];
 NBTexture *n=(NBTexture *)t;
 return [NSString stringWithFormat:@"%p %lux%lu f%lu%s%s%s%s",n,(unsigned long)t.width,(unsigned long)t.height,(unsigned long)t.pixelFormat,
  n.surface?" surface":"",n.buffer?" on-buffer":"",objc_getAssociatedObject(n,"stageBuffer")?" staged":"",
  objc_getAssociatedObject(n,"stageTarget")?"-target":""];
}
#define TW(fmt,...) do{if(traceWin())NBLOG(@"native-metal: tw " fmt,##__VA_ARGS__);}while(0)
static NSString *traceWords(uint32_t stage,uint32_t index,NSUInteger count,bool asFloat) {
 id<MTLBuffer> b=tBound[stage][index];
 if(!b)return @"-";
 const NSUInteger at=tBoundAt[stage][index];
 if(at+count*4>b.length)return @"(short)";
 NSMutableString *out=[NSMutableString string];const uint8_t *p=(const uint8_t *)b.contents+at;
 for(NSUInteger k=0;k<count;k++){uint32_t w;memcpy(&w,p+k*4,4);float f;memcpy(&f,&w,4);
  if(asFloat)[out appendFormat:@" %.4g",f];else [out appendFormat:@" %08x",w];}
 return out;
}
// the vertices an indexed draw reads (up to 6), position as float2/float4 by the pipeline's stride
static NSString *traceVertices(id<MTLBuffer> ib,NSUInteger ioff,MTLIndexType k,NSUInteger n,NSUInteger stride,NSUInteger first=0) {
 id<MTLBuffer> vb=tBound[1][1];
 if(!vb || !stride)return @"-";
 NSMutableString *out=[NSMutableString string];
 for(NSUInteger i=0;i<MIN(n,(NSUInteger)6);i++){
  const uint8_t *ip=ib?(const uint8_t *)ib.contents+ioff:nullptr;
  const uint32_t idx=!ip?(uint32_t)(first+i):k==MTLIndexTypeUInt16?((const uint16_t *)ip)[i]:((const uint32_t *)ip)[i];
  const NSUInteger at=tBoundAt[1][1]+idx*stride;
  if(at+stride>vb.length){[out appendString:@" (out)"];continue;}
  const float *f=(const float *)((const uint8_t *)vb.contents+at);
  if(stride==16)[out appendFormat:@" [%u: %.1f %.1f]",idx,f[0],f[1]];
  else [out appendFormat:@" [%u: %.1f %.1f %.2f %.2f | t %.3f %.3f | %.3f %.3f]",idx,f[0],f[1],f[2],f[3],f[4],f[5],f[6],f[7]];
 }
 return out;
}
@interface NBRenderEncoder : NBEncoder
@end
@implementation NBRenderEncoder
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state {
 if(![(id)state isKindOfClass:[NBRenderPipeline class]]){[self.commandBuffer refuse:@"foreign render pipeline"];return;}
 [self.commandBuffer usedPipeline:state];
 objc_setAssociatedObject(self,"pipeNames",objc_getAssociatedObject(state,"pipeNames"),OBJC_ASSOCIATION_RETAIN);
 objc_setAssociatedObject(self,"vstride",objc_getAssociatedObject(state,"vstride"),OBJC_ASSOCIATION_RETAIN);
 [self check:nmb_render_set_pipeline(self.handle,[(NBRenderPipeline *)state handle]) what:"setRenderPipelineState"];
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {[self buffer:b offset:o index:i stage:1];}
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {[self buffer:b offset:o index:i stage:2];}
- (void)setVertexBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {[self offset:o index:i stage:1];}
- (void)setFragmentBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {[self offset:o index:i stage:2];}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained [])b offsets:(const NSUInteger [])o withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self buffer:b[k] offset:o[k] index:r.location+k stage:1];
}
- (void)setFragmentBuffers:(const id<MTLBuffer> __unsafe_unretained [])b offsets:(const NSUInteger [])o withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++)[self buffer:b[k] offset:o[k] index:r.location+k stage:2];
}
static NSString *traceFloats(const void *p,NSUInteger n) {
 NSMutableString *out=[NSMutableString string];const float *f=(const float *)p;
 for(NSUInteger k=0;k<MIN(n/4,(NSUInteger)24);k++)[out appendFormat:@" %g",f[k]];
 return out;
}
- (void)setVertexBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {
 TW(@"vbytes %lu len %lu:%@",(unsigned long)i,(unsigned long)n,traceFloats(p,n));[self bytes:p length:n index:i stage:1];
}
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {
 TW(@"fbytes %lu len %lu:%@",(unsigned long)i,(unsigned long)n,traceFloats(p,n));[self bytes:p length:n index:i stage:2];
}
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {TW(@"vtex %lu %@",(unsigned long)i,traceTex(t));[self texture:t index:i stage:1];}
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {TW(@"ftex %lu %@",(unsigned long)i,traceTex(t));[self texture:t index:i stage:2];}
- (void)setFragmentTextures:(const id<MTLTexture> __unsafe_unretained [])t withRange:(NSRange)r {
 for(NSUInteger k=0;k<r.length;k++){TW(@"ftex %lu %@",(unsigned long)(r.location+k),traceTex(t[k]));[self texture:t[k] index:r.location+k stage:2];}
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {[self sampler:s index:i stage:1];}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {[self sampler:s index:i stage:2];}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state {
 if(state && ![(id)state isKindOfClass:[NBDepthStencil class]]){[self.commandBuffer refuse:@"foreign depth/stencil state"];return;}
 [self check:nmb_render_set_depth_stencil(self.handle,state?[(NBDepthStencil *)state handle]:nullptr) what:"setDepthStencilState"];
}
- (void)setViewport:(MTLViewport)v {
 TW(@"viewport %g %g %g %g",v.originX,v.originY,v.width,v.height);
 const double values[6]={v.originX,v.originY,v.width,v.height,v.znear,v.zfar};
 [self check:nmb_render_set_viewport(self.handle,values) what:"setViewport"];
}
- (void)setScissorRect:(MTLScissorRect)r {
 TW(@"scissor %lu %lu %lu %lu",(unsigned long)r.x,(unsigned long)r.y,(unsigned long)r.width,(unsigned long)r.height);
 const uint64_t values[4]={r.x,r.y,r.width,r.height};
 [self check:nmb_render_set_scissor(self.handle,values) what:"setScissorRect"];
}
// The runtime takes cull mode, winding and fill mode together; this encoder keeps Metal's defaults until each is set.
- (void)raster {
 NSNumber *cull=objc_getAssociatedObject(self,"cull"),*winding=objc_getAssociatedObject(self,"winding"),*fill=objc_getAssociatedObject(self,"fill");
 [self check:nmb_render_set_raster(self.handle,cull.unsignedLongLongValue,winding.unsignedLongLongValue,fill.unsignedLongLongValue) what:"raster state"];
}
- (void)setCullMode:(MTLCullMode)m {objc_setAssociatedObject(self,"cull",@(m),OBJC_ASSOCIATION_RETAIN);[self raster];}
- (void)setFrontFacingWinding:(MTLWinding)w {objc_setAssociatedObject(self,"winding",@(w),OBJC_ASSOCIATION_RETAIN);[self raster];}
- (void)setTriangleFillMode:(MTLTriangleFillMode)f {objc_setAssociatedObject(self,"fill",@(f),OBJC_ASSOCIATION_RETAIN);[self raster];}
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp {
 [self check:nmb_render_set_depth_bias(self.handle,bias,slope,clamp) what:"setDepthBias"];
}
- (void)setLineWidth:(float)width {[self check:nmb_render_set_line_width(self.handle,width) what:"setLineWidth"];}
// 2026-12-15: Apple Maps (VectorKit) sets it every frame; without it Maps died of the unrecognized selector
- (void)setDepthClipMode:(MTLDepthClipMode)mode {[self check:nmb_render_set_depth_clip_mode(self.handle,mode) what:"setDepthClipMode"];}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset {
 [self check:nmb_render_set_visibility_mode(self.handle,mode,offset) what:"setVisibilityResultMode"];
}
- (void)setFragmentTexture:(id<MTLTexture>)t atTextureIndex:(NSUInteger)ti samplerState:(id<MTLSamplerState>)s atSamplerIndex:(NSUInteger)si {
 [self texture:t index:ti stage:2];[self sampler:s index:si stage:2];
}
// Tile shaders and imageblock tile memory (Apple GPU families 4 and up) are not offered: supportsTileShaders answers no, and a call that
// reaches one anyway fails its command buffer.
- (NSUInteger)tileWidth {return 0;}
- (NSUInteger)tileHeight {return 0;}
- (void)setTileTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {(void)t;(void)i;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)setTileBytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i {(void)p;(void)n;(void)i;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)dispatchThreadsPerTile:(MTLSize)size {(void)size;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)dispatchThreadsPerTile:(MTLSize)size inRegion:(MTLRegion)region {(void)size;(void)region;[self.commandBuffer refuse:@"tile shaders are not supported"];}
- (void)setStencilReferenceValue:(uint32_t)v {[self check:nmb_render_set_stencil_reference(self.handle,v,v) what:"setStencilReferenceValue"];}
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b {
 [self check:nmb_render_set_stencil_reference(self.handle,f,b) what:"setStencilReferenceValues"];
}
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a {
 const float c[4]={r,g,b,a};[self check:nmb_render_set_blend_color(self.handle,c) what:"setBlendColor"];
}
// diagnostics (2026-12-15, WebKit's shapes cut on relish-metal): /var/local/mtl2-trace-draw logs the first 300 draws
// of a process (pipeline functions, primitive type and counts)
static bool traceDraw(void) {static int on=-1;if(on<0)on=access("/var/local/mtl2-trace-draw",F_OK)==0;return on;}
static std::atomic<uint32_t> gTracedDraws{0};
// /var/local/mtl2-trace-new: the first draw of every pipeline (its functions), with the time, so the pipelines a UI element
// brings can be told apart (2026-12-17, backboardd's keyboard plates drawn twice on relish-metal)
static void traceNewPipeline(NSString *names,const char *how) {
 static int on=-1;if(on<0)on=access("/var/local/mtl2-trace-new",F_OK)==0;
 if(!on || !names)return;
 static NSMutableSet *seen;static std::mutex lock;
 std::lock_guard<std::mutex> g(lock);
 if(!seen)seen=[NSMutableSet set];
 if([seen containsObject:names])return;
 [seen addObject:names];
 NBLOG(@"native-metal: trace new pipeline at %.1f s: %@ (%s)",nowUs()/1e6,names,how);
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i baseInstance:(NSUInteger)b {
 gDraws++;self.commandBuffer->encodedWork.draws++;
 traceNewPipeline(objc_getAssociatedObject(self,"pipeNames"),"draw");
 if(traceWin()){
  NSNumber *st=objc_getAssociatedObject(self,"vstride");
  NBLOG(@"native-metal: tw verts%@ mvp%@ tm%@ cfg%@ uni%@",traceVertices(nil,0,MTLIndexTypeUInt16,n,st.unsignedIntegerValue,s),traceWords(1,2,16,true),
   traceWords(1,3,8,true),traceWords(2,0,8,false),traceWords(2,1,12,true));
 }
 if((traceDraw() && gTracedDraws++<3000) || traceWin())NBLOG(@"native-metal: trace draw %@: type %lu start %lu count %lu instances %lu base %lu",
  objc_getAssociatedObject(self,"pipeNames"),(unsigned long)t,(unsigned long)s,(unsigned long)n,(unsigned long)i,(unsigned long)b);
 [self check:nmb_render_draw(self.handle,t,(uint32_t)s,(uint32_t)n,(uint32_t)i,(uint32_t)b) what:"drawPrimitives"];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i {
 [self drawPrimitives:t vertexStart:s vertexCount:n instanceCount:i baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n {
 [self drawPrimitives:t vertexStart:s vertexCount:n instanceCount:1 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o
                instanceCount:(NSUInteger)i baseVertex:(NSInteger)v baseInstance:(NSUInteger)bi {
 if(![(id)b isKindOfClass:[NBBuffer class]]){[self.commandBuffer refuse:@"foreign index buffer"];return;}
 [self.commandBuffer.resourceOwners addObject:b];
 gDraws++;self.commandBuffer->encodedWork.draws++;
 traceNewPipeline(objc_getAssociatedObject(self,"pipeNames"),"indexed");
 if(traceWin()){
  NSNumber *st=objc_getAssociatedObject(self,"vstride");
  NBLOG(@"native-metal: tw verts%@ mvp%@ tm%@ cfg%@ uni%@",traceVertices(b,o,k,n,st.unsignedIntegerValue),traceWords(1,2,16,true),
   traceWords(1,3,8,true),traceWords(2,0,8,false),traceWords(2,1,12,true));
 }
 if((traceDraw() && gTracedDraws++<3000) || traceWin())NBLOG(@"native-metal: trace indexed draw %@: type %lu count %lu index type %lu offset %lu instances %lu base vertex %ld base instance %lu",
  objc_getAssociatedObject(self,"pipeNames"),(unsigned long)t,(unsigned long)n,(unsigned long)k,(unsigned long)o,(unsigned long)i,(long)v,(unsigned long)bi);
 [self check:nmb_render_draw_indexed(self.handle,t,(uint32_t)n,k,[(NBBuffer *)b handle],o,(uint32_t)i,(int32_t)v,(uint32_t)bi) what:"drawIndexedPrimitives"];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o
                instanceCount:(NSUInteger)i {
 [self drawIndexedPrimitives:t indexCount:n indexType:k indexBuffer:b indexBufferOffset:o instanceCount:i baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)k indexBuffer:(id<MTLBuffer>)b indexBufferOffset:(NSUInteger)o {
 [self drawIndexedPrimitives:t indexCount:n indexType:k indexBuffer:b indexBufferOffset:o instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)useResource:(id<MTLResource>)r usage:(MTLResourceUsage)u stages:(MTLRenderStages)s {(void)r;(void)u;(void)s;}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {[self fence:fence stages:stages update:true];}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {[self fence:fence stages:stages update:false];}
@end

@interface NBBlitEncoder : NBEncoder
@end
@implementation NBBlitEncoder
// The arguments are passed as a plain array: an NSArray literal raises on a nil element, and a nil resource (a refused allocation) must fail the
// command buffer like any invalid argument, not abort the host process.
#define NB_OBJECTS(...) ((__unsafe_unretained id[]){__VA_ARGS__})
- (bool)buffers:(__unsafe_unretained id *)objects count:(size_t)count {
 for(size_t i=0;i<count;i++)if(![objects[i] isKindOfClass:[NBBuffer class]]){[self.commandBuffer refuse:@"missing or foreign blit buffer"];return false;}
 for(size_t i=0;i<count;i++)[self.commandBuffer.resourceOwners addObject:objects[i]];
 return true;
}
- (bool)textures:(__unsafe_unretained id *)objects count:(size_t)count {
 for(size_t i=0;i<count;i++) {
  id o=objects[i];
  if(![o isKindOfClass:[NBTexture class]]){[self.commandBuffer refuse:@"missing or foreign blit texture"];return false;}
  [self.commandBuffer.resourceOwners addObject:o];
  if([(NBTexture *)o surface])[self.commandBuffer.surfaces addObject:o];
 }
 return true;
}
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)so toBuffer:(id<MTLBuffer>)d destinationOffset:(NSUInteger)dO size:(NSUInteger)n {
 if(![self buffers:NB_OBJECTS(s,d) count:2])return;
 [self check:nmb_blit_copy_buffer(self.handle,[(NBBuffer *)s handle],so,[(NBBuffer *)d handle],dO,n) what:"copyFromBuffer:toBuffer:"];
}
- (void)fillBuffer:(id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v {
 if(![self buffers:NB_OBJECTS(b) count:1])return;
 [self check:nmb_blit_fill_buffer(self.handle,[(NBBuffer *)b handle],r.location,r.location+r.length,v) what:"fillBuffer"];
}
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)ss sourceLevel:(NSUInteger)sl sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)z
              toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)ds destinationLevel:(NSUInteger)dl destinationOrigin:(MTLOrigin)dO {
 TW(@"blit tex %@ (%lu,%lu) %lux%lu -> %@ (%lu,%lu)",traceTex(s),(unsigned long)so.x,(unsigned long)so.y,(unsigned long)z.width,(unsigned long)z.height,
  traceTex(d),(unsigned long)dO.x,(unsigned long)dO.y);
 if(![self textures:NB_OBJECTS(s,d) count:2])return;
 const uint64_t a[3]={so.x,so.y,so.z},size[3]={z.width,z.height,z.depth},b[3]={dO.x,dO.y,dO.z};
 [self check:nmb_blit_copy_texture(self.handle,[(NBTexture *)s handle],ss,sl,a,size,[(NBTexture *)d handle],ds,dl,b) what:"copyFromTexture:toTexture:"];
}
- (void)copyFromTexture:(id<MTLTexture>)s toTexture:(id<MTLTexture>)d {
 if(![self textures:NB_OBJECTS(s,d) count:2])return;
 const NSUInteger levels=MIN(s.mipmapLevelCount,d.mipmapLevelCount),slices=MIN(s.arrayLength,d.arrayLength);
 for(NSUInteger slice=0;slice<slices;slice++)for(NSUInteger level=0;level<levels;level++) {
  MTLSize size=MTLSizeMake(MAX(s.width>>level,(NSUInteger)1),MAX(s.height>>level,(NSUInteger)1),MAX(s.depth>>level,(NSUInteger)1));
  [self copyFromTexture:s sourceSlice:slice sourceLevel:level sourceOrigin:MTLOriginMake(0,0,0) sourceSize:size toTexture:d destinationSlice:slice
       destinationLevel:level destinationOrigin:MTLOriginMake(0,0,0)];
 }
}
- (void)copyFromBuffer:(id<MTLBuffer>)s sourceOffset:(NSUInteger)o sourceBytesPerRow:(NSUInteger)row sourceBytesPerImage:(NSUInteger)image
            sourceSize:(MTLSize)z toTexture:(id<MTLTexture>)d destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)dO {
 if(![self buffers:NB_OBJECTS(s) count:1] || ![self textures:NB_OBJECTS(d) count:1])return;
 const uint64_t size[3]={z.width,z.height,z.depth},b[3]={dO.x,dO.y,dO.z};
 [self check:nmb_blit_buffer_to_texture(self.handle,[(NBBuffer *)s handle],o,row,image,size,[(NBTexture *)d handle],slice,level,b) what:"copyFromBuffer:toTexture:"];
}
- (void)copyFromTexture:(id<MTLTexture>)s sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level sourceOrigin:(MTLOrigin)so sourceSize:(MTLSize)z
               toBuffer:(id<MTLBuffer>)d destinationOffset:(NSUInteger)o destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)image {
 if(![self textures:NB_OBJECTS(s) count:1] || ![self buffers:NB_OBJECTS(d) count:1])return;
 const uint64_t a[3]={so.x,so.y,so.z},size[3]={z.width,z.height,z.depth};
 [self check:nmb_blit_texture_to_buffer(self.handle,[(NBTexture *)s handle],slice,level,a,size,[(NBBuffer *)d handle],o,row,image) what:"copyFromTexture:toBuffer:"];
}
- (void)generateMipmapsForTexture:(id<MTLTexture>)t {
 if(![self textures:NB_OBJECTS(t) count:1])return;
 [self check:nmb_blit_generate_mipmaps(self.handle,[(NBTexture *)t handle]) what:"generateMipmapsForTexture"];
}
- (void)synchronizeResource:(id<MTLResource>)r {(void)r;}
@end

// 2026-12-12: CoreAnimation's framebuffer while a landscape app is in front (Minecraft: black screen). backboardd asks for
// its portrait framebuffer surfaces (1125x2436, 4608 bytes a row) as 2436x1125 textures: Apple's driver gives a texture
// whose texels land rotated in the surface. The runtime cannot ("texture over buffer refused: RowPitch 4608 < 9744"), so
// CA had nowhere to draw. Instead it gets a landscape texture of our own (the "shadow", which keeps what CA drew, so loads
// and partial redraws work); every command buffer that rendered into it ends with one full-screen pass that turns it into
// the surface (a portrait texture over the surface). Counter-clockwise by default; `touch /var/local/sweet-rotate-cw`
// turns it the other way, `touch /var/local/sweet-norotate` refuses as before (read when a shadow is made).
// From Project Relish's iOS 16 SweetMetal2 (0196, MIT); the shader (rotate.metal) is precompiled here, our device has no
// source compiler.
#include "rotate_metallib.h"
static std::atomic<uint64_t> gRotations{0};
static id<MTLRenderPipelineState> rotationPipeline(MTLPixelFormat format,unsigned mode) {
 static std::mutex lock;static NSMutableDictionary *pipelines;static id<MTLLibrary> library;static bool failed;
 std::lock_guard<std::mutex> guard(lock);
 if(!pipelines)pipelines=[NSMutableDictionary dictionary];
 NSNumber *key=@((uint64_t)format*2+mode);
 if(id state=pipelines[key])return state;
 if(failed)return nil;
 NSError *error=nil;
 if(!library){
  dispatch_data_t data=dispatch_data_create(kRotationMetallib,kRotationMetallib_len,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
  library=[(id<MTLDevice>)gDeviceObject newLibraryWithData:data error:&error];
  if(!library){failed=true;NBLOG(@"native-metal: rotated framebuffer: the turning shader does not load: %@",error);return nil;}
 }
 MTLRenderPipelineDescriptor *d=[MTLRenderPipelineDescriptor new];
 d.label=@"sweet rotated framebuffer";
 d.vertexFunction=[library newFunctionWithName:@"rot_v"];
 d.fragmentFunction=[library newFunctionWithName:mode?@"rot_ccw":@"rot_cw"];
 d.colorAttachments[0].pixelFormat=format;
 id<MTLRenderPipelineState> state=d.vertexFunction && d.fragmentFunction?
  [(id<MTLDevice>)gDeviceObject newRenderPipelineStateWithDescriptor:d error:&error]:nil;
 if(!state){NBLOG(@"native-metal: rotated framebuffer: no pipeline for format %lu: %@",(unsigned long)format,error);return nil;}
 pipelines[key]=state;
 return state;
}
// The shadow a texture is, or is a view of (nil: none).
static NBTexture *rotationShadowOf(id t) {
 for(int depth=0;t && depth<4;depth++){
  if(![t isKindOfClass:[NBTexture class]])return nil;
  if(objc_getAssociatedObject(t,"rotPortrait"))return (NBTexture *)t;
  t=[(NBTexture *)t parent];
 }
 return nil;
}
static id<MTLTexture> rotatedSurfaceTexture(id device,MTLTextureDescriptor *d,IOSurfaceRef surface) {
 if(access("/var/local/sweet-norotate",F_OK)==0)return nil;
 const unsigned mode=access("/var/local/sweet-rotate-cw",F_OK)==0?0:1;
 static std::mutex lock;static NSMutableDictionary *shadows;static std::atomic<uint32_t> said{0};
 std::lock_guard<std::mutex> guard(lock);
 if(!shadows)shadows=[NSMutableDictionary dictionary];
 NSString *key=[NSString stringWithFormat:@"%u:%lu:%lux%lu",IOSurfaceGetID(surface),(unsigned long)d.pixelFormat,(unsigned long)d.width,(unsigned long)d.height];
 if(NBTexture *shadow=shadows[key]){
  NBTexture *portrait=objc_getAssociatedObject(shadow,"rotPortrait");
  if(portrait && IOSurfaceGetBaseAddress(portrait.surface)==IOSurfaceGetBaseAddress(surface) &&
     [objc_getAssociatedObject(shadow,"rotMode") unsignedIntValue]==mode)return (id<MTLTexture>)shadow;
  [shadows removeObjectForKey:key];
 }
 if(!rotationPipeline(d.pixelFormat,mode))return nil;
 MTLTextureDescriptor *pd=[d copy];pd.width=d.height;pd.height=d.width;pd.usage=d.usage|MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
 id<MTLTexture> portrait=[(id<MTLDevice>)device newTextureWithDescriptor:pd iosurface:surface plane:0];
 if(![(id)portrait isKindOfClass:[NBTexture class]]){NBLOG(@"native-metal: rotated framebuffer: surface %#x refused even the right way up",IOSurfaceGetID(surface));return nil;}
 MTLTextureDescriptor *sd=[d copy];sd.storageMode=MTLStorageModePrivate;sd.usage=d.usage|MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
 id<MTLTexture> made=[(id<MTLDevice>)device newTextureWithDescriptor:sd];
 if(![(id)made isKindOfClass:[NBTexture class]]){NBLOG(@"native-metal: rotated framebuffer: no %lux%lu texture of our own",(unsigned long)d.width,(unsigned long)d.height);return nil;}
 NBTexture *shadow=(NBTexture *)made;
 shadow.surface=(IOSurfaceRef)CFRetain(surface);    // what CA asked for: -iosurface answers it
 objc_setAssociatedObject(shadow,"rotPortrait",portrait,OBJC_ASSOCIATION_RETAIN);
 objc_setAssociatedObject(shadow,"rotMode",@(mode),OBJC_ASSOCIATION_RETAIN);
 if(shadows.count>=8)[shadows removeAllObjects];
 shadows[key]=shadow;
 if(said.fetch_add(1)<16)
  NBLOG(@"native-metal: rotated framebuffer: surface %#x %zux%zu asked as %lux%lu fmt %lu: a landscape texture of ours, turned %s into the surface",
   IOSurfaceGetID(surface),IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),(unsigned long)d.width,(unsigned long)d.height,
   (unsigned long)d.pixelFormat,mode?"counter-clockwise":"clockwise");
 return (id<MTLTexture>)shadow;
}
static void completed(void *context);
static void scheduled(void *context);
@implementation NBCommandBuffer
- (instancetype)init {
 if((self=[super init])){_scheduledHandlers=[NSMutableArray array];_completedHandlers=[NSMutableArray array];_surfaces=[NSMutableSet set];_rotatedShadows=[NSMutableSet set];_resourceOwners=[NSMutableSet set];_handlers=dispatch_group_create();_schedulingHandlers=dispatch_group_create();}
 if(self)createdUs=nowUs();
 return self;
}
- (void)dealloc {nmb_command_buffer_release(_handle);}
- (id<MTLCommandQueue>)commandQueue {return (id<MTLCommandQueue>)_queue;}
- (BOOL)retainedReferences {return YES;}
// Protected content is not supported (the runtime's AppleOnlyCall::SetProtectionOptions takes Metal's default only): any other option fails
// the command buffer.
- (uint64_t)protectionOptions {return 0;}
- (void)setProtectionOptions:(uint64_t)options {if(options)[self refuse:[NSString stringWithFormat:@"protection options 0x%llx",options]];}
- (void)refuse:(NSString *)what {
 if(!self.encodeFailure){self.encodeFailure=what;NBLOG(@"native-metal: command buffer refused: %@",what);}
}
- (MTLCommandBufferStatus)status {
 if(self.failedLocally)return MTLCommandBufferStatusError;
 return (MTLCommandBufferStatus)nmb_command_buffer_status(_handle);
}
- (NSError *)error {
 if(self.failedLocally)return nbError(self.encodeFailure);
 if(self.status!=MTLCommandBufferStatusError)return nil;
 char text[512]={};nmb_command_buffer_error(_handle,text,sizeof text);
 return nbError([NSString stringWithUTF8String:text]);
}
// Debug groups and cache hints name work for tools and the driver's caches; they change nothing the GPU computes here.
- (void)pushDebugGroup:(NSString *)name {(void)name;}
- (void)popDebugGroup {}
- (void)encodeCacheHintTag:(uint64_t)tag resourceGroups:(const id __unsafe_unretained [])groups count:(NSUInteger)count {(void)tag;(void)groups;(void)count;}
- (void)encodeCacheHintFinalize:(uint64_t)tag resourceGroups:(const id __unsafe_unretained [])groups count:(NSUInteger)count {(void)tag;(void)groups;(void)count;}
// The kernel driver's own submission times are not recorded: 0 is Metal's answer where they are unavailable.
- (CFTimeInterval)kernelStartTime {return 0;}
- (CFTimeInterval)kernelEndTime {return 0;}
- (BOOL)commitAndWaitUntilSubmitted {[(id<MTLCommandBuffer>)self commit];[self waitUntilScheduled];return !self.failedLocally;}
- (CFTimeInterval)GPUStartTime {return nmb_command_buffer_gpu_time(_handle,false);}
- (CFTimeInterval)GPUEndTime {return nmb_command_buffer_gpu_time(_handle,true);}
- (id)encoder:(NBEncoder *)encoder handle:(NmbEncoder *)handle what:(NSString *)what {
 if(self.committed){[self refuse:[what stringByAppendingString:@" after commit"]];return nil;}
 if(!handle){[self refuse:[NSString stringWithFormat:@"%@: %@",what,lastError()]];return nil;}
 encoder.handle=handle;encoder.commandBuffer=self;return encoder;
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
 return [self encoder:[NBComputeEncoder new] handle:self.committed?nullptr:nmb_compute_encoder_new(_handle) what:@"computeCommandEncoder"];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)type {
 if(type!=MTLDispatchTypeSerial){[self refuse:@"concurrent compute dispatch"];return nil;}
 return [self computeCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
 gBlits++;encodedWork.blits++;
 return [self encoder:[NBBlitEncoder new] handle:self.committed?nullptr:nmb_blit_encoder_new(_handle) what:@"blitCommandEncoder"];
}
// 2026-12-12 (Minecraft 1.26.52 aborted at start: "MISSING NBCommandBuffer -blitCommandEncoderWithDescriptor:"): the
// descriptor forms of the blit and compute encoders (Metal 3 / iOS 15+), as Project Relish's adrenometal-blitdesc.diff
// (MIT). The descriptors' sample buffer attachments (GPU counters) are not kept.
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)d {
 (void)d;return [self blitCommandEncoder];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)d {
 return [self computeCommandEncoderWithDispatchType:d?d.dispatchType:MTLDispatchTypeSerial];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d {
 NmbRenderPassDescriptor pass={};
 for(int k=0;k<4;k++)if(d.colorAttachments[k].texture)TW(@"pass color %d %@ level %lu slice %lu load %lu store %lu",k,traceTex(d.colorAttachments[k].texture),
  (unsigned long)d.colorAttachments[k].level,(unsigned long)d.colorAttachments[k].slice,(unsigned long)d.colorAttachments[k].loadAction,
  (unsigned long)d.colorAttachments[k].storeAction);
 {
  id<MTLTexture> first=d.colorAttachments[0].texture;
  if(first) {
   const uint64_t pixels=(uint64_t)first.width*first.height;
   gPasses++;gPassPixels+=pixels;encodedWork.passes++;encodedWork.pixels+=pixels;
   uint64_t seen=gBiggestPass.load();while(pixels>seen && !gBiggestPass.compare_exchange_weak(seen,pixels)){}
   if(pixels>=2000000)gFullScreenPasses++;
  }
 }
 // guacamole: removing /var/local/m2v-cache/passlog (a directory its processes can write: backboardd runs as mobile) logs the
 // next 400 passes' attachments (size, format, load/store, surface or not): which of a frame's passes cost the GPU (YouTube in
 // Safari: 34 passes and 27 Mpx a frame). Only a removal arms it: a trigger it could not remove logged every second, for days.
 {
  static std::atomic<uint64_t> checkedUs{0};static std::atomic<int> left{0};
  const uint64_t now=nowUs();
  if(now-checkedUs.load()>1000000){checkedUs=now;if(left.load()<=0 && unlink("/var/local/m2v-cache/passlog")==0)left=400;}
  if(left.load()>0 && left.fetch_sub(1)>0) {
   NSMutableString *line=[NSMutableString stringWithFormat:@"pass %lux%lu",(unsigned long)d.renderTargetWidth,(unsigned long)d.renderTargetHeight];
   for(unsigned i=0;i<8;i++){MTLRenderPassColorAttachmentDescriptor *c=d.colorAttachments[i];if(!c.texture)continue;
    [line appendFormat:@" c%u %lux%lu f%lu L%lu S%lu%s",i,(unsigned long)c.texture.width,(unsigned long)c.texture.height,(unsigned long)c.texture.pixelFormat,
     (unsigned long)c.loadAction,(unsigned long)c.storeAction,[(id)c.texture isKindOfClass:[NBTexture class]] && ((NBTexture *)c.texture).surface?" surf":""];}
   if(d.depthAttachment.texture)[line appendFormat:@" d L%lu S%lu",(unsigned long)d.depthAttachment.loadAction,(unsigned long)d.depthAttachment.storeAction];
   if(d.stencilAttachment.texture)[line appendFormat:@" s L%lu S%lu",(unsigned long)d.stencilAttachment.loadAction,(unsigned long)d.stencilAttachment.storeAction];
   sm2_logs(line.UTF8String);
  }
 }
 auto attachment=[&](MTLRenderPassAttachmentDescriptor *a,NmbPassAttachment &out)->bool {
  if(!a.texture)return true;
  if(![(id)a.texture isKindOfClass:[NBTexture class]])return false;
  NBTexture *texture=(NBTexture *)a.texture;
  if(objc_getAssociatedObject(texture,"stageTarget")){   // staged render target (stagedTextureOnBuffer)
   if(a.loadAction==MTLLoadActionLoad)copyStagedBefore(self,texture);
   NSMutableSet *w=objc_getAssociatedObject(self,"stageWrites");
   if(!w){w=[NSMutableSet set];objc_setAssociatedObject(self,"stageWrites",w,OBJC_ASSOCIATION_RETAIN);}
   [w addObject:texture];
  }
  if(texture.surface){[_surfaces addObject:texture];self.drewSurface=YES;if(!self.drawnSurfaces)self.drawnSurfaces=[NSMutableArray array];[self.drawnSurfaces addObject:texture];}
  if(NBTexture *shadow=rotationShadowOf(texture))[_rotatedShadows addObject:shadow];   // rotated framebuffer
  [_resourceOwners addObject:texture];
  out.texture=texture.handle;out.level=a.level;out.slice=a.slice;out.depth_plane=a.depthPlane;out.load=a.loadAction;out.store=a.storeAction;
  // 2026-12-15 (Apple Maps: 4x MSAA resolved into the drawable, which stayed black): the resolve target
  if(a.resolveTexture){
   if(![(id)a.resolveTexture isKindOfClass:[NBTexture class]])return false;
   NBTexture *r=(NBTexture *)a.resolveTexture;if(r.surface){[_surfaces addObject:r];self.drewSurface=YES;if(!self.drawnSurfaces)self.drawnSurfaces=[NSMutableArray array];[self.drawnSurfaces addObject:r];}
   if(NBTexture *shadow=rotationShadowOf(r))[_rotatedShadows addObject:shadow];
   [_resourceOwners addObject:r];
   out.resolve_texture=r.handle;out.resolve_level=a.resolveLevel;out.resolve_slice=a.resolveSlice;out.resolve_depth_plane=a.resolveDepthPlane;
  }
  return true;
 };
 for(unsigned i=0;i<8;i++) {
  MTLRenderPassColorAttachmentDescriptor *c=d.colorAttachments[i];
  if(!attachment(c,pass.colors[i])){[self refuse:@"foreign color attachment"];return nil;}
  pass.colors[i].clear[0]=c.clearColor.red;pass.colors[i].clear[1]=c.clearColor.green;pass.colors[i].clear[2]=c.clearColor.blue;pass.colors[i].clear[3]=c.clearColor.alpha;
 }
 if(!attachment(d.depthAttachment,pass.depth) || !attachment(d.stencilAttachment,pass.stencil)){[self refuse:@"foreign depth/stencil attachment"];return nil;}
 pass.depth.clear[0]=d.depthAttachment.clearDepth;pass.stencil.clear[0]=d.stencilAttachment.clearStencil;
 pass.width=d.renderTargetWidth;pass.height=d.renderTargetHeight;pass.array_length=d.renderTargetArrayLength;pass.samples=d.defaultRasterSampleCount;
 if(d.visibilityResultBuffer) {
  if(![(id)d.visibilityResultBuffer isKindOfClass:[NBBuffer class]]){[self refuse:@"foreign visibility result buffer"];return nil;}
  [_resourceOwners addObject:d.visibilityResultBuffer];
  pass.visibility=[(NBBuffer *)d.visibilityResultBuffer handle];
 }
 return [self encoder:[NBRenderEncoder new] handle:self.committed?nullptr:nmb_render_encoder_new(_handle,&pass) what:@"renderCommandEncoder"];
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)block {if(block)@synchronized(self){[_scheduledHandlers addObject:[block copy]];}}
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {if(block)@synchronized(self){[_completedHandlers addObject:[block copy]];}}
// 2026-12-12 (Minecraft: "MISSING NBCommandBuffer -presentDrawable:"; apps drawing into a CAMetalLayer): the drawable is
// presented from the completed handlers, which run after the GPU finished and the imported surfaces were flushed (finish),
// so CoreAnimation never shows a half-written IOSurface (Project Relish's rule, MIT). Not after a refusal (status Error).
static std::atomic<uint64_t> gPresentQueued{0},gPresentShown{0},gPresentDropped{0};
- (void)present:(id<MTLDrawable>)drawable how:(void (^)(id<MTLDrawable>))how {
 if(!drawable || ![drawable respondsToSelector:@selector(present)]){[self refuse:@"presentDrawable: invalid drawable"];return;}
 if(self.committed){[self refuse:@"presentDrawable: after commit"];return;}
 const uint64_t q=++gPresentQueued;
 if(q<=3 || q%600==0){
  id<MTLTexture> t=[(id)drawable respondsToSelector:@selector(texture)]?[(id)drawable texture]:nil;
  NBLOG(@"native-metal: drawable #%llu %@ texture %@ %lux%lu fmt %lu (shown %llu, dropped %llu)",(unsigned long long)q,
   NSStringFromClass([(id)drawable class]),NSStringFromClass([(id)t class]),(unsigned long)t.width,(unsigned long)t.height,
   (unsigned long)t.pixelFormat,(unsigned long long)gPresentShown.load(),(unsigned long long)gPresentDropped.load());
 }
 [self addCompletedHandler:^(id<MTLCommandBuffer> cb){
  if(cb.status==MTLCommandBufferStatusCompleted){
   const uint64_t shown=++gPresentShown;
   // 2026-12-13 diagnostics (Minecraft black on relish-metal with every drawable shown): every 300th shown drawable,
   // 64 points of its surface, how many are not black (a frame drawn into it, or not)
   if(shown==30 || shown%300==0){
    id<MTLTexture> t=[(id)drawable respondsToSelector:@selector(texture)]?[(id)drawable texture]:nil;
    IOSurfaceRef sf=[(id)t isKindOfClass:[NBTexture class]]?((NBTexture *)t).surface:nullptr;
    if(sf && IOSurfaceGetBytesPerElement(sf)==4){
     const uint8_t *base=(const uint8_t *)IOSurfaceGetBaseAddress(sf);const size_t row=IOSurfaceGetBytesPerRow(sf);
     const size_t W=IOSurfaceGetWidth(sf),H=IOSurfaceGetHeight(sf);unsigned lit=0;uint32_t any=0;
     for(unsigned yy=0;yy<8;yy++)for(unsigned xx=0;xx<8;xx++){
      uint32_t px;memcpy(&px,base+(H*(2*yy+1)/16)*row+(W*(2*xx+1)/16)*4,4);
      if(px&0x00ffffffu){lit++;if(!any)any=px;}
     }
     NBLOG(@"native-metal: drawable #%llu surface %#x %zux%zu: %u/64 points not black (first %#x)",(unsigned long long)shown,
      IOSurfaceGetID(sf),W,H,lit,any);
    }
   }
   @try{how(drawable);}@catch(NSException *e){NBLOG(@"native-metal: present: %@",e);}
  }
  else {const uint64_t d=++gPresentDropped;if(d<=3 || d%600==0)NBLOG(@"native-metal: drawable dropped: command buffer status %ld error %@",(long)cb.status,cb.error);}
 }];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable {[self present:drawable how:^(id<MTLDrawable> d){[d present];}];}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)t {[self present:drawable how:^(id<MTLDrawable> d){[d presentAtTime:t];}];}
- (void)presentDrawable:(id<MTLDrawable>)drawable afterMinimumDuration:(CFTimeInterval)duration {
 [self present:drawable how:^(id<MTLDrawable> d){
  if([(id)d respondsToSelector:@selector(presentAfterMinimumDuration:)])[d presentAfterMinimumDuration:duration];else [d present];
 }];
}
- (void)enqueue {}
- (void)event:(id<MTLEvent>)event value:(uint64_t)value signal:(bool)signal {
 if(![(id)event isKindOfClass:[NBEvent class]]){[self refuse:@"foreign event"];return;}
 if(self.committed){[self refuse:@"event encoded after commit"];return;}
 NmbEvent *handle=[(NBEvent *)event handle];
 if(!(signal?nmb_command_buffer_signal_event(_handle,handle,value):nmb_command_buffer_wait_event(_handle,handle,value)))
  [self refuse:[NSString stringWithFormat:@"%s: %@",signal?"encodeSignalEvent":"encodeWaitForEvent",lastError()]];
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {[self event:event value:value signal:true];}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {[self event:event value:value signal:false];}
// The runtime has submitted the work. Deliver scheduling without waiting for GPU completion.
- (void)didSchedule {
 {
  const uint64_t took=nowUs()-self.committedUs;
  std::lock_guard<std::mutex> lock(gCommitLock);
  CommitRecord &r=gCommitRing[self.commitIndex%32];
  if(r.index==self.commitIndex)r.scheduledUs=took;
 }
 NSArray *handlers;
 // 2026-12-16 (backboardd on relish-metal died in dispatch_group_leave, called from nmb_command_buffer_commit): a
 // scheduled event delivered twice, or after finish already delivered it (a commit refused after relish-metal ran the
 // callback), left the group once too often. Only the first delivery leaves it.
 @synchronized(self){
  if(_schedulingDelivered){
   static std::atomic<uint32_t> said{0};
   if(said++<5)NBLOG(@"native-metal: command buffer #%u: scheduled again (ignored)",self.commitIndex);
   return;
  }
  _schedulingDelivered=YES;handlers=[_scheduledHandlers copy];[_scheduledHandlers removeAllObjects];
 }
 void (^run)(void)=^{
  for(MTLCommandBufferHandler block in handlers)block((id<MTLCommandBuffer>)self);
  dispatch_group_leave(self->_schedulingHandlers);
 };
 // Run on the runtime's scheduled-handler thread, preserving its ordering and own-wait
 // deadlock checks. The queue's completionQueue routes completed handlers only.
 run();
}
// After completion (or a refusal): invalidate the CPU's view of imported surfaces, then completed handlers, once.
- (void)usedPipeline:(id)state {
 NSString *tag=objc_getAssociatedObject(state,"pipeTag");
 if(!tag)return;
 @synchronized(self){if(!_pipelinesUsed)_pipelinesUsed=[NSMutableOrderedSet orderedSet];[_pipelinesUsed addObject:tag];}
}
- (void)finish {
 // 2026-12-16 (Apple Maps on relish-metal: its frames present without presentDrawable:, so a failed command buffer
 // left no trace): the first errors of completed command buffers
 if(self.status==MTLCommandBufferStatusError){
  static std::atomic<uint32_t> said{0};
  if(said++<20)NBLOG(@"native-metal: command buffer #%u failed: %@",self.commitIndex,self.error.localizedDescription);
 }
 // /var/local/mtl2-trace-time (2026-12-17, the astronomy wallpaper stuttering on relish-metal only): every 2 s while the
 // file exists, this process's command buffers: count, mean and longest commit-to-complete, with their passes and draws
 if(self.committedUs && !self.failedLocally){
  static std::atomic<uint64_t> n{0},sum{0},longest{0},draws{0},passes{0},since{0},checked{0};static std::atomic<int> on{0};
  const uint64_t now=nowUs(),took=now-self.committedUs;
  if(now-checked.load()>1000000){checked=now;on=access("/var/local/mtl2-trace-time",F_OK)==0;}
  if(on.load()){
   n++;sum+=took;draws+=encodedWork.draws;passes+=encodedWork.passes;
   uint64_t seen=longest.load();while(took>seen && !longest.compare_exchange_weak(seen,took)){}
   if(!since.load())since=now;
   if(now-since.load()>2000000){
    const uint64_t k=n.exchange(0),s=sum.exchange(0),l=longest.exchange(0),d=draws.exchange(0),ps=passes.exchange(0);since=now;
    if(k)NBLOG(@"native-metal: trace time: %llu command buffers in 2 s, commit to complete mean %.1f ms, longest %.1f ms, %llu passes %llu draws",
     (unsigned long long)k,s/1e3/k,l/1e3,(unsigned long long)ps,(unsigned long long)d);
   }
  }
 }
 if(self.committedUs && !self.failedLocally && nowUs()-self.committedUs>1500000){
  static std::atomic<uint32_t> slow{0};
  NSArray *tags;@synchronized(self){tags=[_pipelinesUsed array];}
  if(slow++<60){
   NBLOG(@"native-metal: SLOW command buffer #%u: completed %.2f s after commit, pipelines %@",self.commitIndex,
    (nowUs()-self.committedUs)/1e6,[tags componentsJoinedByString:@" "]);
   for(NSString *t in tags)for(NSString *part in [t componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/vfc"]])
    if(part.length==8)dumpHangSource(part);
  }
 }
 flushSurfaces(_surfaces);
 // Actual GPU completion (or a local refusal that never submitted) is the
 // release point. A retained completed command must not pin every old frame.
 [_surfaces removeAllObjects];[_resourceOwners removeAllObjects];
 @synchronized(gInFlight){[gInFlight removeObject:self];}
 NSArray *completedHandlers;
 @synchronized(self){
  // A frontend refusal or a failed submission never scheduled. Unblock its waiter without inventing a scheduled event.
  if(!_schedulingDelivered){_schedulingDelivered=YES;[_scheduledHandlers removeAllObjects];dispatch_group_leave(_schedulingHandlers);}
  completedHandlers=[_completedHandlers copy];[_completedHandlers removeAllObjects];
 }
 void (^run)(void)=^{
  for(MTLCommandBufferHandler block in completedHandlers)block((id<MTLCommandBuffer>)self);
  dispatch_group_leave(self->_handlers);
 };
 dispatch_queue_t queue=_queue.completionQueue;
 if(queue)dispatch_async(queue,run);else run();
}
- (void)commit {
 if(self.committed){NBLOG(@"native-metal: commit twice");return;}
 // diagnostics (2026-12-15, Apple Maps black): /var/local/mtl2-trace-cb logs the first 40 commits of a process
 static int traceCb=-1;if(traceCb<0)traceCb=access("/var/local/mtl2-trace-cb",F_OK)==0;
 if(traceCb){static std::atomic<uint32_t> n{0};const uint32_t k=++n;
  if(k<=40)NBLOG(@"native-metal: trace cb %u: passes %u draws %u blits %u dispatches %u, into a surface %d, surfaces %lu, label %@",k,
   encodedWork.passes,encodedWork.draws,encodedWork.blits,encodedWork.dispatches,self.drewSurface,(unsigned long)_surfaces.count,self.label);}
 if(_rotatedShadows.count && !self.encodeFailure){   // what CA drew in landscape, into the portrait surface
  NSArray *shadows=[_rotatedShadows allObjects];[_rotatedShadows removeAllObjects];
  for(NBTexture *shadow in shadows){
   NBTexture *portrait=objc_getAssociatedObject(shadow,"rotPortrait");
   id<MTLRenderPipelineState> state=rotationPipeline(shadow.pixelFormat,[objc_getAssociatedObject(shadow,"rotMode") unsignedIntValue]);
   if(!portrait || !state)continue;
   MTLRenderPassDescriptor *rp=[MTLRenderPassDescriptor renderPassDescriptor];
   rp.colorAttachments[0].texture=(id<MTLTexture>)portrait;rp.colorAttachments[0].loadAction=MTLLoadActionDontCare;rp.colorAttachments[0].storeAction=MTLStoreActionStore;
   id<MTLRenderCommandEncoder> encoder=[(id<MTLCommandBuffer>)self renderCommandEncoderWithDescriptor:rp];
   if(!encoder)break;
   [encoder setRenderPipelineState:state];
   [encoder setFragmentTexture:(id<MTLTexture>)shadow atIndex:0];
   [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
   [encoder endEncoding];
   const uint64_t n=++gRotations;
   if(n<=3 || n%600==0)NBLOG(@"native-metal: rotated framebuffer: turn %llu into surface %#x",(unsigned long long)n,IOSurfaceGetID(portrait.surface));
  }
 }
 {NSSet *w=objc_getAssociatedObject(self,"stageWrites");
  if(w.count && !self.encodeFailure)stageCopyBack(self,w);}
 self.committed=YES;
 self.committedUs=nowUs();
 {
  std::lock_guard<std::mutex> lock(gCommitLock);
  // Assign once under the same lock as publication. A concurrent commit cannot reuse this index.
  const uint32_t index=(uint32_t)(gCommits.fetch_add(1)+1);self.commitIndex=index;
  CommitRecord &r=gCommitRing[index%32];
  r={};r.index=index;r.committedUs=self.committedUs;r.ageUs=self.committedUs-createdUs;r.work=encodedWork;
 }
 dispatch_group_enter(_handlers);
 dispatch_group_enter(_schedulingHandlers);
 @synchronized(gInFlight){[gInFlight addObject:self];}
 if(!self.encodeFailure) {
  flushSurfaces(_surfaces);
  // Completion owns this reference; the runtime orders the non-owning scheduled callback before it.
  void *context=(__bridge_retained void *)self;
  if(nmb_command_buffer_on_completed(_handle,completed,context) &&
     nmb_command_buffer_on_scheduled(_handle,scheduled,context) && nmb_command_buffer_commit(_handle))return;
  (void)CFBridgingRelease(context);   // refused registration/commit cannot call the registered handlers
  [self refuse:[@"commit: " stringByAppendingString:lastError()]];
 }
 self.failedLocally=YES;gCommitFailures++;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{[self finish];});
}
- (void)waitUntilCompleted {
 if(!self.committed)return;
 {static int traceCb=-1;if(traceCb<0)traceCb=access("/var/local/mtl2-trace-cb",F_OK)==0;
  static std::atomic<uint32_t> n{0};if(traceCb && ++n<=20)NBLOG(@"native-metal: trace waitUntilCompleted (surface %d)",self.drewSurface);}
 const uint64_t began=nowUs();
 if(!self.failedLocally)nmb_command_buffer_wait(_handle,0);
 dispatch_group_wait(_handlers,DISPATCH_TIME_FOREVER);
 gTimeWaitCompleted.add(began);
}
- (void)waitUntilScheduled {
 if(!self.committed)return;
 {static int traceCb=-1;if(traceCb<0)traceCb=access("/var/local/mtl2-trace-cb",F_OK)==0;
  static std::atomic<uint32_t> n{0};if(traceCb && ++n<=20)NBLOG(@"native-metal: trace waitUntilScheduled (surface %d)",self.drewSurface);}
 const uint64_t began=nowUs();
 // 2026-12-16: no wait for the GPU here. It was added for Apple Maps' presentsWithTransaction (2026-12-15), which it did
 // not fix (CA_DISABLE_DETACHED did), and it made every frame of backboardd, which renders into IOSurfaces and waits
 // until scheduled each frame, wait for the GPU outright (~11 frames a second on relish-metal). One GPU ring orders
 // an app's drawing before the compositor's reads anyway.
 if(!self.failedLocally && !nmb_command_buffer_wait_scheduled(_handle)){
  NBLOG(@"native-metal: waitUntilScheduled refused: %@",lastError());return;
 }
 dispatch_group_wait(_schedulingHandlers,DISPATCH_TIME_FOREVER);
 gTimeWaitScheduled.add(began);
}
@end
static void scheduled(void *context) {[(__bridge NBCommandBuffer *)context didSchedule];}
// The runtime's completion: the command buffer's own reference, taken at commit, is given back here.
static void completed(void *context) {
 gCompleted++;
 NBCommandBuffer *commandBuffer=(__bridge_transfer NBCommandBuffer *)context;
 {
  const uint64_t took=nowUs()-commandBuffer.committedUs;
  gTimeEncodeToCommit.count++;gTimeEncodeToCommit.total+=took;
  uint64_t seen=gTimeEncodeToCommit.slowest.load();while(took>seen && !gTimeEncodeToCommit.slowest.compare_exchange_weak(seen,took)){}
  std::lock_guard<std::mutex> lock(gCommitLock);
  CommitRecord &r=gCommitRing[commandBuffer.commitIndex%32];
  if(r.index==commandBuffer.commitIndex)r.callbackUs=took;
 }
 [commandBuffer finish];
}

@implementation NBQueue
- (void)dealloc {nmb_queue_release(_handle);}
- (id<MTLCommandBuffer>)commandBuffer {
 NmbCommandBuffer *handle=nmb_command_buffer_new(_handle);
 if(!handle){NBLOG(@"native-metal: commandBuffer refused: %@",lastError());return nil;}
 NBCommandBuffer *commandBuffer=[NBCommandBuffer new];commandBuffer.handle=handle;commandBuffer.queue=self;return (id<MTLCommandBuffer>)commandBuffer;
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {return [self commandBuffer];}
- (void)setSubmissionQueue:(dispatch_queue_t)queue {(void)queue;}   // submission happens on the caller's thread here
// setCompletionQueue: is the property's setter.
// GPU priorities are not applied (one hardware queue): reported as not applied.
- (BOOL)setGPUPriority:(NSUInteger)priority {(void)priority;return NO;}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority {(void)priority;return NO;}
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)d {(void)d;return [self commandBuffer];}
@end

// ---- the device ----
template <typename T> static T failWith(NSError **error,NSString *what,T value) {
 noteProblem([NSString stringWithFormat:@"%@: %@",what,lastError()]);
 // 2026-12-12: the first refusals of each process also to the log (they reached only the app: Minecraft drew 0 a frame)
 {static std::atomic<uint32_t> said{0};const uint32_t k=said++;
  if(k<40 || k%500==0)NBLOG(@"native-metal: refused #%u %@: %@",k+1,what,lastError());}
 if(error)*error=nbError([NSString stringWithFormat:@"%@: %@",what,lastError()]);
 return value;
}
// Which of QuartzCore's paths asked for a pipeline (int-153: every one was made synchronously on its render thread and no generic pipeline
// was ever asked for): its return addresses as offsets from its image header (header 0x189429000 in the 21H461 cache, so offset +
// 0x189429000 is the address in that image's disassembly), the global feature flags it ORs into every context's flags, and its
// CA_DISABLE_GENERIC_SHADERS, CA_FORCE_GENERIC_SHADERS and CA_DISABLE_PRECOMPILED_PIPELINES debug options (ca_debug_options +0x55..0x57,
// read only where dladdr places that address in QuartzCore).
static std::string quartzCoreCallers() {
 /* SweetMetal2 (iOS 16.7): only the return addresses into QuartzCore, as offsets from its header. UniXNU's version also read
  * MetalContext fields and debug bytes at iPadOS 17.7.11 (21H461) offsets, which mean nothing here. */
 void *frames[24];const int n=backtrace(frames,24);
 std::string out="qc";char item[32];unsigned kept=0;
 for(int i=0;i<n && kept<8;i++) {
  Dl_info info{};
  if(!dladdr(frames[i],&info) || !info.dli_fname || !strstr(info.dli_fname,"/QuartzCore"))continue;
  snprintf(item,sizeof item," %lx",(unsigned long)((uintptr_t)frames[i]-(uintptr_t)info.dli_fbase));out+=item;++kept;
 }
 return out;
}
// What a creation cost beyond its wall time (int-156: a translation the host does in 6 ms took 665 ms on the tablet, whose single core is
// as fast): this thread's CPU time (user and system, microseconds) and the task's page faults, page-ins and context switches. A creation
// whose CPU time is near its wall time computed; one whose faults are many paid the 4 KiB fault path; one far below it waited.
struct NBCost {
 uint64_t user=0,system=0;int64_t faults=0,pageins=0,switches=0;
 static NBCost now() {
  NBCost c;thread_basic_info_data_t t{};mach_msg_type_number_t n=THREAD_BASIC_INFO_COUNT;mach_port_t self=mach_thread_self();
  if(thread_info(self,THREAD_BASIC_INFO,(thread_info_t)&t,&n)==KERN_SUCCESS) {
   c.user=(uint64_t)t.user_time.seconds*1000000+t.user_time.microseconds;c.system=(uint64_t)t.system_time.seconds*1000000+t.system_time.microseconds;
  }
  mach_port_deallocate(mach_task_self(),self);
  task_events_info_data_t e{};n=TASK_EVENTS_INFO_COUNT;
  if(task_info(mach_task_self(),TASK_EVENTS_INFO,(task_info_t)&e,&n)==KERN_SUCCESS){c.faults=e.faults;c.pageins=e.pageins;c.switches=e.csw;}
  return c;
 }
 std::string since(const NBCost &b) const {
  char text[128];snprintf(text,sizeof text," cpu=%llu sys=%llu flt=%lld pin=%lld csw=%lld",(unsigned long long)(user+system-b.user-b.system),
      (unsigned long long)(system-b.system),(long long)(faults-b.faults),(long long)(pageins-b.pageins),(long long)(switches-b.switches));
  return text;
 }
};
// One journal line of a render pipeline creation begun at `began` (microseconds), `refused` its refusal or null. The label is the
// caller's name for the pipeline (QuartzCore's: its spec's encoded name).
static void journalRenderPipeline(MTLRenderPipelineDescriptor *d,uint64_t began,const char *refused,const std::string &cost) {
 if(gJournalPath.empty())return;
 const uint64_t ended=nowUs();uint64_t tid=0;pthread_threadid_np(nullptr,&tid);
 char head[256];
 snprintf(head,sizeof head,"R t=%llu tid=%llu main=%d us=%llu ok=%d samples=%lu topo=%lu ds=%lu/%lu",(unsigned long long)((began-gJournalBegan)/1000),
     (unsigned long long)tid,pthread_main_np(),(unsigned long long)(ended-began),refused?0:1,(unsigned long)d.rasterSampleCount,
     (unsigned long)d.inputPrimitiveTopology,(unsigned long)d.depthAttachmentPixelFormat,(unsigned long)d.stencilAttachmentPixelFormat);
 std::string line=head;
 line+=cost;
 line+=" label=";line+=d.label.length?d.label.UTF8String:"-";
 for(unsigned i=0;i<8;i++) {
  MTLRenderPipelineColorAttachmentDescriptor *a=d.colorAttachments[i];if(a.pixelFormat==MTLPixelFormatInvalid)continue;
  snprintf(head,sizeof head," c%u=%lu:%lu:%d:%lu:%lu:%lu:%lu:%lu:%lu",i,(unsigned long)sweetNarrow(a.pixelFormat),(unsigned long)a.writeMask,(int)a.blendingEnabled,
      (unsigned long)a.sourceRGBBlendFactor,(unsigned long)a.destinationRGBBlendFactor,(unsigned long)a.rgbBlendOperation,(unsigned long)a.sourceAlphaBlendFactor,
      (unsigned long)a.destinationAlphaBlendFactor,(unsigned long)a.alphaBlendOperation);
  line+=head;
 }
 if(MTLVertexDescriptor *v=d.vertexDescriptor)for(unsigned i=0;i<31;i++) {
  MTLVertexAttributeDescriptor *a=v.attributes[i];if(a.format==MTLVertexFormatInvalid)continue;
  MTLVertexBufferLayoutDescriptor *l=v.layouts[a.bufferIndex<31?a.bufferIndex:0];
  snprintf(head,sizeof head," a%u=%lu:%lu:%lu:%lu:%lu:%lu",i,(unsigned long)a.format,(unsigned long)a.offset,(unsigned long)a.bufferIndex,(unsigned long)l.stride,
      (unsigned long)l.stepFunction,(unsigned long)l.stepRate);
  line+=head;
 }
 NBFunction *vf=[(id)d.vertexFunction isKindOfClass:[NBFunction class]]?(NBFunction *)d.vertexFunction:nil;
 NBFunction *ff=[(id)d.fragmentFunction isKindOfClass:[NBFunction class]]?(NBFunction *)d.fragmentFunction:nil;
 line+=" | v ";line+=vf?vf.name.UTF8String:"-";line+=" ";line+=vf?vf.constantsText:"";
 line+=" | f ";line+=ff?ff.name.UTF8String:"-";line+=" ";line+=ff?ff.constantsText:"";
 if(refused){line+=" | refused ";line+=refused;}
 line+=" | ";line+=quartzCoreCallers();
 for(char &c:line)if(c=='\n')c=' ';
 journal(line);
}
// A render pipeline descriptor in the bridge's form; false, with the error, for a function of another device.
static bool renderDescriptor(MTLRenderPipelineDescriptor *d,NmbRenderPipelineDescriptor *p,NSError **error) {
 if(![(id)d.vertexFunction isKindOfClass:[NBFunction class]] || (d.fragmentFunction && ![(id)d.fragmentFunction isKindOfClass:[NBFunction class]])) {
  if(error)*error=nbError(@"foreign function");return false;
 }
 p->vertex=[(NBFunction *)d.vertexFunction handle];p->fragment=d.fragmentFunction?[(NBFunction *)d.fragmentFunction handle]:nullptr;
 for(unsigned i=0;i<8;i++) {
  MTLRenderPipelineColorAttachmentDescriptor *a=d.colorAttachments[i];
  p->colors[i]={sweetNarrow(a.pixelFormat),(uint64_t)a.writeMask,(uint64_t)a.blendingEnabled,(uint64_t)a.sourceRGBBlendFactor,(uint64_t)a.destinationRGBBlendFactor,
      (uint64_t)a.rgbBlendOperation,(uint64_t)a.sourceAlphaBlendFactor,(uint64_t)a.destinationAlphaBlendFactor,(uint64_t)a.alphaBlendOperation};
 }
 p->depth_format=d.depthAttachmentPixelFormat;p->stencil_format=d.stencilAttachmentPixelFormat;p->samples=d.rasterSampleCount;
 p->topology=d.inputPrimitiveTopology;p->rasterization=d.rasterizationEnabled;
 if(MTLVertexDescriptor *v=d.vertexDescriptor) {
  for(unsigned i=0;i<31;i++) {
   MTLVertexAttributeDescriptor *a=v.attributes[i];if(a.format==MTLVertexFormatInvalid)continue;
   p->vertex_inputs=1;p->attributes[i]={(uint64_t)a.format,a.offset,a.bufferIndex};
   if(a.bufferIndex<31){MTLVertexBufferLayoutDescriptor *l=v.layouts[a.bufferIndex];p->layouts[a.bufferIndex]={l.stride,(uint64_t)l.stepFunction,l.stepRate};}
  }
 }
 return true;
}

// ---- heaps ----
// Metal heaps over the runtime's: an automatic heap places each resource, a placement heap takes an offset. Resources made from one keep it
// alive (their `heap`); a heap's resources share its storage mode, CPU cache mode and (here) hazard tracking mode.
@interface NBHeap : NBObject
@property(nonatomic) NmbHeap *handle;
@property(nonatomic) MTLResourceOptions options;
@property(nonatomic) MTLHeapType heapType;
@end
@implementation NBHeap
- (void)dealloc {nmb_heap_release(_handle);}
- (NSUInteger)size {return nmb_heap_size(_handle);}
- (NSUInteger)usedSize {return nmb_heap_used_size(_handle);}
- (NSUInteger)currentAllocatedSize {return nmb_heap_allocated_size(_handle);}
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment {return nmb_heap_max_available_size(_handle,alignment);}
- (MTLResourceOptions)resourceOptions {return _options;}
- (MTLStorageMode)storageMode {return (MTLStorageMode)((_options&MTLResourceStorageModeMask)>>MTLResourceStorageModeShift);}
- (MTLCPUCacheMode)cpuCacheMode {return (MTLCPUCacheMode)((_options&MTLResourceCPUCacheModeMask)>>MTLResourceCPUCacheModeShift);}
- (MTLHazardTrackingMode)hazardTrackingMode {return (MTLHazardTrackingMode)((_options&MTLResourceHazardTrackingModeMask)>>MTLResourceHazardTrackingModeShift);}
- (MTLHeapType)type {return _heapType;}
- (uint64_t)protectionOptions {return 0;}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state {
 const uint64_t answer=nmb_heap_set_purgeable_state(_handle,state);
 if(!answer)NBLOG(@"native-metal: heap setPurgeableState refused: %@",lastError());
 return (MTLPurgeableState)answer;
}
- (id<MTLBuffer>)bufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(uint64_t)offset {
 NmbBuffer *handle=nmb_heap_new_buffer(_handle,length,options,offset);
 if(!handle){NBLOG(@"native-metal: heap buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;buffer.parentHeap=(id<MTLHeap>)self;
 buffer.heapOffset=offset==UINT64_MAX?0:offset;return (id<MTLBuffer>)buffer;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {return [self bufferWithLength:length options:options offset:UINT64_MAX];}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset {
 return [self bufferWithLength:length options:options offset:offset];
}
- (id<MTLTexture>)textureWithDescriptor:(MTLTextureDescriptor *)d offset:(uint64_t)offset {
 NmbTextureDescriptor descriptor;if(!textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_heap_new_texture(_handle,&descriptor,offset);
 if(!handle){NBLOG(@"native-metal: heap texture refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;
 texture.parentHeap=(id<MTLHeap>)self;texture.heapOffset=offset==UINT64_MAX?0:offset;return (id<MTLTexture>)texture;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d {return [self textureWithDescriptor:d offset:UINT64_MAX];}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset {return [self textureWithDescriptor:d offset:offset];}
@end
// Apple's SPI resource groups name resources for cache hints (encodeCacheHintTag:/Finalize:); a group only keeps its resources alive.
@interface NBResourceGroup : NBObject
@property(nonatomic,strong) NSArray *resources;
@end
@implementation NBResourceGroup
@end

// Creation and archive population must use the same complete supported descriptor.
static bool computeDescriptor(MTLComputePipelineDescriptor *d,NmbComputePipelineDescriptor *p,NSError **error) {
 if(!d || ![(id)d.computeFunction isKindOfClass:[NBFunction class]]){if(error)*error=nbError(@"foreign compute function");return false;}
 // Metal may materialize empty stage/linked descriptors on access. Preserve the
 // default meaning while refusing state this frontend cannot yet represent.
 MTLStageInputOutputDescriptor *stage=d.stageInputDescriptor;
 bool empty=!stage || (stage.indexType==MTLIndexTypeUInt16 && stage.indexBufferIndex==0);
 for(NSUInteger index=0;stage && index<31;++index) {
  MTLAttributeDescriptor *a=stage.attributes[index];MTLBufferLayoutDescriptor *b=stage.layouts[index];
  empty=empty && a.format==MTLAttributeFormatInvalid && !a.offset && !a.bufferIndex && !b.stride &&
        b.stepFunction==MTLStepFunctionPerVertex && b.stepRate==1;
 }
 if(!empty){if(error)*error=nbError(@"compute stage inputs are not implemented");return false;}
 MTLLinkedFunctions *linked=d.linkedFunctions;
 if(linked.functions.count || linked.binaryFunctions.count || linked.privateFunctions.count || linked.groups.count ||
    d.preloadedLibraries.count || d.insertLibraries.count) {
  if(error)*error=nbError(@"compute linked/dynamic libraries are not implemented");return false;
 }
 p->function=[(NBFunction *)d.computeFunction handle];p->max_threads=d.maxTotalThreadsPerThreadgroup;
 p->multiple_of_execution_width=d.threadGroupSizeIsMultipleOfThreadExecutionWidth;p->indirect=d.supportIndirectCommandBuffers;
 p->max_call_stack_depth=d.maxCallStackDepth;p->adding_binary_functions=d.supportAddingBinaryFunctions;
 for(NSUInteger index=0;index<31;++index)p->mutability[index]=d.buffers[index].mutability;
 return true;
}

// ---- binary archives ----
@interface NBBinaryArchive : NBObject
@property(nonatomic) NmbBinaryArchive *handle;
@end
@implementation NBBinaryArchive
- (void)dealloc {nmb_binary_archive_release(_handle);}
- (NSUInteger)options {return 0;}
- (BOOL)addRenderPipelineFunctionsWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error {
 auto *p=new NmbRenderPipelineDescriptor();
 const bool ok=renderDescriptor(d,p,error) && nmb_binary_archive_add_render(_handle,p);delete p;
 if(!ok)return failWith<BOOL>(error,@"archive render pipeline",NO);
 if(error)*error=nil;return YES;
}
- (BOOL)addComputePipelineFunctionsWithDescriptor:(MTLComputePipelineDescriptor *)d error:(NSError **)error {
 NmbComputePipelineDescriptor p={};if(!computeDescriptor(d,&p,error))return NO;
 if(!nmb_binary_archive_add_compute_descriptor(_handle,&p))return failWith<BOOL>(error,@"archive compute pipeline",NO);
 if(error)*error=nil;return YES;
}
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error {
 if(!url.isFileURL){if(error)*error=nbError(@"a file URL is required");return NO;}
 if(!nmb_binary_archive_serialize(_handle,url.fileSystemRepresentation))return failWith<BOOL>(error,@"archive serialize",NO);
 if(error)*error=nil;return YES;
}
@end

static bool pipelineArchives(NSArray *list,std::vector<NmbBinaryArchive *> &archives,NSError **error) {
 for(id archive in list) {
  if(![archive isKindOfClass:[NBBinaryArchive class]]){if(error)*error=nbError(@"foreign binary archive");return false;}
  archives.push_back([(NBBinaryArchive *)archive handle]);
 }
 return true;
}

@interface NBDeviceMethods : NSObject
@end
// Bytes of one texel of the uncompressed formats Core Animation and RenderBox use (4 for the rest).
static uint64_t sweetTexelBytes(MTLPixelFormat f) {
 switch((NSUInteger)f) {
 case 1: case 10: case 11: case 12: case 13: case 14: return 1;
 case 20: case 22: case 23: case 24: case 25: case 30: case 32: case 33: case 34: case 40: case 41: case 42: case 43: return 2;
 case 103: case 104: case 105: case 110: case 111: case 112: case 113: case 114: case 115: case 552: case 553: return 8;
 case 123: case 124: case 125: return 16;
 default: return 4;
 }
}
typedef struct {uint64_t w[2];} SweetWatermark;   /* AGXTextureLayout's {?=[2Q]} watermark */
// Block footprint and bytes of the compressed formats the A640 samples (ASTC LDR/sRGB, ETC2/EAC); false for the rest.
static bool sweetBlock(MTLPixelFormat f, uint32_t *bw, uint32_t *bh, uint32_t *bytes) {
 static const uint8_t astc[][2] = {{4,4},{5,4},{5,5},{6,5},{6,6},{0,0},{8,5},{8,6},{8,8},{10,5},{10,6},{10,8},{10,10},{12,10},{12,12}};
 const NSUInteger n = (NSUInteger)f;
 if((n >= 186 && n <= 200) || (n >= 204 && n <= 218)) {
  const NSUInteger i = n >= 204 ? n - 204 : n - 186;
  if(!astc[i][0]) return false;
  *bw = astc[i][0]; *bh = astc[i][1]; *bytes = 16; return true;
 }
 switch(n) {
 case 170: case 172: case 180: case 181: case 182: case 183: *bw = 4; *bh = 4; *bytes = 8; return true;   /* EAC R11, ETC2 RGB8(A1) */
 case 174: case 176: case 178: case 179: *bw = 4; *bh = 4; *bytes = 16; return true;                          /* EAC RG11, RGBA8 */
 default: return false;
 }
}
// Keeps a no-copy texture's memory owner until the texture goes (its deallocator runs then).
@interface SweetMemoryOwner : NSObject
@property(nonatomic,copy) void (^deallocator)(void *,NSUInteger);
@property(nonatomic) void *bytes;
@property(nonatomic) NSUInteger length;
@end
@implementation SweetMemoryOwner
- (void)dealloc {if(_deallocator)_deallocator(_bytes,_length);}
@end
static char sweetMemoryOwnerKey;
// SweetMetal2's MTLTextureLayout (Metal SPI: AGXTextureLayout's protocol on Apple's GPUs): a linear layout of `row`-byte rows.
@interface SweetTextureLayout : NSObject
- (instancetype)initWithRow:(uint64_t)row height:(uint64_t)height texel:(uint64_t)texel;
- (instancetype)initWithBlocks:(uint32_t)bw by:(uint32_t)bh bytes:(uint32_t)bytes width:(uint64_t)width height:(uint64_t)height;
@end
@implementation SweetTextureLayout {
 uint64_t _row,_height,_texel;
 uint32_t _bw,_bh;     /* block footprint (1x1 uncompressed); _height and _texel count block rows and block bytes */
}
- (instancetype)initWithRow:(uint64_t)row height:(uint64_t)height texel:(uint64_t)texel {
 if((self=[super init])){_row=row;_height=height;_texel=texel?texel:4;_bw=_bh=1;}
 return self;
}
- (instancetype)initWithBlocks:(uint32_t)bw by:(uint32_t)bh bytes:(uint32_t)bytes width:(uint64_t)width height:(uint64_t)height {
 if((self=[super init])){_bw=bw;_bh=bh;_texel=bytes;_row=(width+bw-1)/bw*bytes;_height=(height+bh-1)/bh;}
 return self;
}
- (NSUInteger)size {const uint64_t page=(uint64_t)getpagesize();return (NSUInteger)((_row*_height+page-1)&~(page-1));}
- (NSUInteger)alignment {return (NSUInteger)getpagesize();}
- (MTLSize)copyGranularity {return MTLSizeMake(_bw,_bh,1);}
- (SweetWatermark)watermark {SweetWatermark none={{0,0}};return none;}
- (void)initializeTextureMemory:(void *)memory {(void)memory;}
- (void)finalizeTextureMemory:(void *)memory {(void)memory;}
- (void)copyFromLinearBytes:(const void *)src linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)srcRow linearBytesPerImage:(NSUInteger)image
            toTextureMemory:(void *)dst textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level textureRegion:(MTLRegion)r {
 (void)image;if(slice || level)return;
 const NSUInteger x0=r.origin.x/_bw,y0=r.origin.y/_bh,w=(r.size.width+_bw-1)/_bw,h=(r.size.height+_bh-1)/_bh;
 for(NSUInteger y=0;y<h && y0+y<_height;y++)
  memcpy((uint8_t *)dst+(y0+y)*_row+x0*_texel,(const uint8_t *)src+offset+y*srcRow,w*_texel);
}
- (void)copyFromTextureMemory:(const void *)src textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level textureRegion:(MTLRegion)r
              toLinearBytes:(void *)dst linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)dstRow linearBytesPerImage:(NSUInteger)image {
 (void)image;if(slice || level)return;
 const NSUInteger x0=r.origin.x/_bw,y0=r.origin.y/_bh,w=(r.size.width+_bw-1)/_bw,h=(r.size.height+_bh-1)/_bh;
 for(NSUInteger y=0;y<h && y0+y<_height;y++)
  memcpy((uint8_t *)dst+offset+y*dstRow,(const uint8_t *)src+(y0+y)*_row+x0*_texel,w*_texel);
}
@end
@implementation NBDeviceMethods
- (NSString *)name {return gName;}
- (uint64_t)registryID {return gRegistryID;}
- (NSUInteger)maxBufferLength {return nmb_device_max_buffer_length(gDevice);}
- (BOOL)hasUnifiedMemory {return YES;}
- (BOOL)isLowPower {return NO;}
- (BOOL)isRemovable {return NO;}
- (BOOL)isHeadless {return NO;}
// supportsFamily: and the other queries the runtime answers are installed from it (installAnswers); supportsFamily: also answers the target
// hardware's families (the bridge's TARGET_FAMILIES, journaled with their waived rows as F lines). No legacy feature set is claimed: the
// base implementation reads Apple tables this device does not have.
- (BOOL)supportsFeatureSet:(MTLFeatureSet)set {(void)set;return NO;}
// The original discovery (_MTLAddDevice) runs these four on every device it registers. The target's own versions fill the base class's limits
// and feature tables from a hardware profile (`featureProfile`, `indirectArgumentBufferCapabilities`, a table of Apple GPUs) that this device
// has not got: running them would claim an Apple GPU's capabilities. They are empty here, so a limit or feature the runtime measured is answered
// by this file's own answers (installAnswers) and any other stays the base class's neutral 0/NO. Nothing is claimed that nothing measured.
- (void)initLimits {}
- (void)initFeatureQueries {}
- (void)initGPUFamilySupport {}
- (void)initWorkarounds {}
- (NSString *)productName {return gName;}
- (NSString *)vendorName {char name[64]={};nmb_device_vendor_name(gDevice,name,sizeof name);return [NSString stringWithUTF8String:name];}
- (MTLSize)maxThreadsPerThreadgroup {
 uint64_t s[3]={};if(!nmb_device_max_threads_per_threadgroup(gDevice,s))NBLOG(@"native-metal: maxThreadsPerThreadgroup: %@",lastError());
 return MTLSizeMake(s[0],s[1],s[2]);
}
- (void)doesNotRecognizeSelector:(SEL)selector {
 if(gMissing)gMissing("NativeBridgeMetalDevice",sel_getName(selector));
 noteProblem([NSString stringWithFormat:@"missing device %s",sel_getName(selector)]);
 [super doesNotRecognizeSelector:selector];
}
- (id<MTLEvent>)newEvent {
 NmbEvent *handle=nmb_event_new(gDevice,false);if(!handle)return nil;
 NBEvent *event=[NBEvent new];event.handle=handle;return (id<MTLEvent>)event;
}
- (id<MTLSharedEvent>)newSharedEvent {
 NmbEvent *handle=nmb_event_new(gDevice,true);if(!handle)return nil;
 NBSharedEvent *event=[NBSharedEvent new];event.handle=handle;return (id<MTLSharedEvent>)event;
}
- (id<MTLFence>)newFence {
 NmbFence *handle=nmb_fence_new(gDevice);if(!handle)return nil;
 NBFence *fence=[NBFence new];fence.handle=handle;return (id<MTLFence>)fence;
}
- (id<MTLCommandQueue>)newCommandQueue {
 NmbQueue *handle=nmb_queue_new(gDevice);if(!handle)return nil;
 NBQueue *queue=[NBQueue new];queue.handle=handle;return (id<MTLCommandQueue>)queue;
}
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)d {
 if(!d)return nil;
 NmbHeap *handle=nmb_heap_new(gDevice,d.type,d.size,(uint64_t)d.resourceOptions);
 if(!handle){NBLOG(@"native-metal: heap refused: %@",lastError());return nil;}
 NBHeap *heap=[NBHeap new];heap.handle=handle;heap.options=d.resourceOptions;heap.heapType=d.type;return (id<MTLHeap>)heap;
}
- (id)newResourceGroupFromResources:(const id __unsafe_unretained [])resources count:(NSUInteger)count {
 NBResourceGroup *group=[NBResourceGroup new];
 NSMutableArray *held=[NSMutableArray arrayWithCapacity:count];
 for(NSUInteger i=0;i<count;i++)if(resources[i])[held addObject:resources[i]];
 group.resources=held;return group;
}
// SweetMetal2: a texture over raw memory, and the layout object for such memory (MTLTextureLayout SPI), in one linear layout of
// our choosing that both answer alike: rows of the runtime's required linear pitch, level 0 of a 2D texture, page-aligned
// memory (it is imported, not copied). Clients ask the layout for size and alignment, allocate, then wrap the memory
// (RenderBox's drawables; without these: "RBDisplayList: no drawable" and blank widgets). A caller that never asked
// gets the pitch its length implies where the required one does not fit.
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)d deallocator:(void (^)(void *,NSUInteger))deallocator {
 const size_t page=(size_t)getpagesize();
 if(!bytes || !d || !length || ((uintptr_t)bytes&(page-1)) || d.textureType!=MTLTextureType2D || d.mipmapLevelCount>1 || d.arrayLength>1 || d.sampleCount>1){
  NBLOG(@"native-metal: newTextureWithBytesNoCopy refused (%p %lu type %lu levels %lu)",bytes,(unsigned long)length,(unsigned long)d.textureType,(unsigned long)d.mipmapLevelCount);
  return nil;
 }
 uint32_t bw=0,bh=0,bb=0;
 if(sweetBlock(d.pixelFormat,&bw,&bh,&bb)) {
  /* compressed: no linear texture of it exists, so a texture of its own, filled from the caller's blocks (packed rows) */
  const NSUInteger row=(d.width+bw-1)/bw*bb,rows=(d.height+bh-1)/bh;
  if(row*rows>length){NBLOG(@"native-metal: newTextureWithBytesNoCopy: %lux%lu fmt %lu needs %lu bytes, has %lu",(unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.pixelFormat,(unsigned long)(row*rows),(unsigned long)length);return nil;}
  MTLTextureDescriptor *own=[d copy];
  own.storageMode=MTLStorageModeShared;
  id<MTLTexture> texture=[(id<MTLDevice>)self newTextureWithDescriptor:own];
  if(!texture)return nil;
  [texture replaceRegion:MTLRegionMake2D(0,0,d.width,d.height) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
  SweetMemoryOwner *owner=[SweetMemoryOwner new];owner.deallocator=deallocator;owner.bytes=bytes;owner.length=length;
  objc_setAssociatedObject(texture,&sweetMemoryOwnerKey,owner,OBJC_ASSOCIATION_RETAIN);
  return texture;
 }
 uint64_t row=nmb_device_linear_bytes_per_row(gDevice,d.pixelFormat,d.width);
 if(row && row*d.height>length && length%d.height==0)row=length/d.height;
 if(!row || row*d.height>length){NBLOG(@"native-metal: newTextureWithBytesNoCopy: %lux%lu fmt %lu does not fit %lu bytes",(unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.pixelFormat,(unsigned long)length);return nil;}
 id<MTLBuffer> buffer=[(id<MTLDevice>)self newBufferWithBytesNoCopy:bytes length:(length+page-1)&~(page-1) options:MTLResourceStorageModeShared deallocator:deallocator];
 if(!buffer)return nil;
 return (id<MTLTexture>)textureOnBuffer((NBBuffer *)buffer,d,0,row,false);
}
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)d isHeapOrBufferBacked:(BOOL)backed {
 (void)backed;
 if(!d || d.textureType!=MTLTextureType2D || d.mipmapLevelCount>1 || d.arrayLength>1 || d.sampleCount>1){
  NBLOG(@"native-metal: newTextureLayoutWithDescriptor refused (type %lu levels %lu)",(unsigned long)d.textureType,(unsigned long)d.mipmapLevelCount);
  return nil;
 }
 uint32_t bw=0,bh=0,bb=0;
 if(sweetBlock(d.pixelFormat,&bw,&bh,&bb))
  return [[SweetTextureLayout alloc] initWithBlocks:bw by:bh bytes:bb width:d.width height:d.height];
 const uint64_t row=nmb_device_linear_bytes_per_row(gDevice,d.pixelFormat,d.width);
 if(!row){NBLOG(@"native-metal: newTextureLayoutWithDescriptor: no linear pitch for fmt %lu: %@",(unsigned long)d.pixelFormat,lastError());return nil;}
 return [[SweetTextureLayout alloc] initWithRow:row height:d.height texel:sweetTexelBytes(d.pixelFormat)];
}
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count {(void)count;return [(id<MTLDevice>)self newCommandQueue];}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
 NmbBuffer *handle=nmb_buffer_new(gDevice,length,options,nullptr);
 if(!handle){NBLOG(@"native-metal: buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;return (id<MTLBuffer>)buffer;
}
- (id<MTLBuffer>)newBufferWithBytes:(const void *)bytes length:(NSUInteger)length options:(MTLResourceOptions)options {
 if(!bytes)return nil;
 NmbBuffer *handle=nmb_buffer_new(gDevice,length,options,bytes);
 if(!handle){NBLOG(@"native-metal: buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;return (id<MTLBuffer>)buffer;
}
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options deallocator:(void (^)(void *,NSUInteger))deallocator {
 NmbBuffer *handle=nmb_buffer_new_no_copy(gDevice,pointer,length,options);
 if(!handle){NBLOG(@"native-metal: no-copy buffer refused: %@",lastError());return nil;}
 NBBuffer *buffer=[NBBuffer new];buffer.handle=handle;buffer.options=options;
 buffer.wrapped=pointer;buffer.deallocator=deallocator;
 return (id<MTLBuffer>)buffer;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d {
 {static int on=-1;if(on<0)on=access("/var/local/mtl2-trace-draw",F_OK)==0;static std::atomic<uint32_t> n{0};
  if(on && n++<120)NBLOG(@"native-metal: trace texture type %lu format %lu %lux%lux%lu array %lu levels %lu samples %lu usage %lu storage %lu",
   (unsigned long)d.textureType,(unsigned long)d.pixelFormat,(unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.depth,
   (unsigned long)d.arrayLength,(unsigned long)d.mipmapLevelCount,(unsigned long)d.sampleCount,(unsigned long)d.usage,(unsigned long)d.storageMode);}
 NmbTextureDescriptor descriptor;if(!textureDescriptor(d,&descriptor))return nil;
 NmbTexture *handle=nmb_texture_new(gDevice,&descriptor);noteFormat((uint32_t)descriptor.format,handle!=nullptr);
 if(!handle){NBLOG(@"native-metal: texture refused: %@",lastError());return nil;}
 NBTexture *texture=[NBTexture new];texture.handle=handle;nmb_texture_describe(handle,&descriptor);texture.descriptor=descriptor;return (id<MTLTexture>)texture;
}
// The surface's pages are the texels: its mapping in this process is imported without a copy (pinned by the kernel, mapped into the GPU's
// 4 KiB context by Turnip), so every process that imports the surface renders and samples the same memory.
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)d iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane {
 // guacamole: planar surfaces too (QuartzCore's 'b3a8' tiles, one plane after xnu 0143): the texture is the plane's texels,
 // at its offset in the surface's import, with its row stride
 const size_t planes=surface?IOSurfaceGetPlaneCount(surface):0;
 if(!surface || !d || (planes?plane>=planes:plane!=0)){
  // 2026-12-17 (PosterBoard): which argument, and the caller (symbols of the first return addresses)
  NSMutableString *from=[NSMutableString string];
  NSArray<NSString *> *stack=[NSThread callStackSymbols];
  for(NSUInteger k=1;k<MIN(stack.count,(NSUInteger)6);k++)[from appendFormat:@" | %@",[stack[k] substringFromIndex:MIN((NSUInteger)40,stack[k].length)]];
  NBLOG(@"native-metal: surface texture refused: plane %lu of %lu, surface %p, descriptor %@%@",(unsigned long)plane,(unsigned long)planes,surface,
   d?[NSString stringWithFormat:@"%lux%lu f%lu",(unsigned long)d.width,(unsigned long)d.height,(unsigned long)d.pixelFormat]:@"nil",from);
  return nil;}
 void *base=IOSurfaceGetBaseAddress(surface);const size_t page=(size_t)getpagesize(),allocation=IOSurfaceGetAllocSize(surface);
 if(!page || (page&(page-1)) || !base || ((uintptr_t)base&(page-1)) || !allocation || allocation>SIZE_MAX-(page-1))return nil;
 const size_t bytes=(allocation+page-1)&~(page-1);
 const uintptr_t at=planes?(uintptr_t)IOSurfaceGetBaseAddressOfPlane(surface,plane):(uintptr_t)base;
 size_t row=planes?IOSurfaceGetBytesPerRowOfPlane(surface,plane):IOSurfaceGetBytesPerRow(surface);
 if(!row)row=IOSurfaceGetBytesPerRow(surface);
 if(!row && sweetNarrow(d.pixelFormat)!=(uint64_t)d.pixelFormat)row=IOSurfaceGetWidth(surface)*4;  // 10-bit asked over BGRA
 if(at<(uintptr_t)base || at-(uintptr_t)base>=allocation){NBLOG(@"native-metal: surface texture refused: plane %lu outside the surface",(unsigned long)plane);return nil;}
 NBBuffer *buffer=surfaceBuffer(surface,base,bytes);if(!buffer)return nil;
 NBTexture *texture=(uint64_t)d.pixelFormat>=500 && (uint64_t)d.pixelFormat<=545?
  surfaceYCbCrTexture(buffer,d,surface,plane,planes,at-(uintptr_t)base,row):textureOnBuffer(buffer,d,at-(uintptr_t)base,row,true);
 if(!texture && planes<=1 && plane==0 && d.width==IOSurfaceGetHeight(surface) && d.height==IOSurfaceGetWidth(surface) && d.width!=d.height){
  if(id<MTLTexture> rotated=rotatedSurfaceTexture(self,d,surface))return rotated;   // landscape view of a portrait surface
 }
 if(!texture){const uint32_t f=IOSurfaceGetPixelFormat(surface);
  NBLOG(@"native-metal: surface %#x '%c%c%c%c' %zux%zu plane %lu: format %lu %lux%lu, row %zu refused",IOSurfaceGetID(surface),
   (char)(f>>24),(char)(f>>16),(char)(f>>8),(char)f,IOSurfaceGetWidth(surface),IOSurfaceGetHeight(surface),
   (unsigned long)plane,(unsigned long)d.pixelFormat,(unsigned long)d.width,(unsigned long)d.height,row);return nil;}
 texture.surface=(IOSurfaceRef)CFRetain(surface);return (id<MTLTexture>)texture;
}
- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error {
 const void *bytes=nullptr;size_t size=0;dispatch_data_t mapped=dispatch_data_create_map(data,&bytes,&size);
 const uint64_t libraryBegan=nowUs();
 NmbLibrary *handle=nmb_library_new(gDevice,bytes,size,false);(void)mapped;gTimeLibrary.add(libraryBegan);
 if(!handle)return failWith<id<MTLLibrary>>(error,@"library",nil);
 NBLibrary *library=[NBLibrary new];library.handle=handle;if(error)*error=nil;return (id<MTLLibrary>)library;
}
// 2026-12-13 (Minecraft compiles its shaders from source; the call went to Apple's _MTLDevice and gave a library our
// pipelines cannot use: no pipeline, no draw, black frames). As Project Relish's iOS 16 frontend (MIT): iOS's own
// compiler service compiles through the inherited implementation, and the metallib it made (its library's
// libraryDataContents SPI) is opened again through newLibraryWithData: here.
static id<MTLLibrary> bridgeCompiledLibrary(id device,id<MTLLibrary> nativeLibrary,NSError **error) {
 if(!nativeLibrary)return nil;
 SEL contents=sel_registerName("libraryDataContents");
 if(![(id)nativeLibrary respondsToSelector:contents]){if(error)*error=nbError(@"the system compiler did not expose compiled metallib data");return nil;}
 NSData *bytes=((NSData *(*)(id,SEL))objc_msgSend)((id)nativeLibrary,contents);
 if(!bytes.length){if(error)*error=nbError(@"the system compiler returned an empty metallib");return nil;}
 NSData *retained=[bytes copy];
 dispatch_data_t data=dispatch_data_create(retained.bytes,retained.length,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{(void)retained;});
 return [(id<MTLDevice>)device newLibraryWithData:data error:error];
}
- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options error:(NSError **)error {
 struct objc_super superInfo={self,class_getSuperclass(object_getClass(self))};
 NSError *compileError=nil;
 id<MTLLibrary> nativeLibrary=((id<MTLLibrary> (*)(struct objc_super *,SEL,NSString *,MTLCompileOptions *,NSError **))objc_msgSendSuper)(
  &superInfo,@selector(newLibraryWithSource:options:error:),source,options,&compileError);
 if(!nativeLibrary){
  static std::atomic<uint32_t> said{0};
  if(said++<8)NBLOG(@"native-metal: source library: the system compiler refused: %@",compileError);
  if(error)*error=compileError;return nil;
 }
 const uint64_t began=nowUs();
 id<MTLLibrary> library=bridgeCompiledLibrary(self,nativeLibrary,error);gTimeLibrary.add(began);
 if(library){
  NSString *tag=sourceTag(source);
  objc_setAssociatedObject(library,"srcTag",tag,OBJC_ASSOCIATION_RETAIN);
  std::lock_guard<std::mutex> l(gSourceLock);gSources[tag.UTF8String]=source.UTF8String;
 }
 static std::atomic<uint32_t> made{0};
 if(made++<3)NBLOG(@"native-metal: source library %s (%lu bytes of source)",library?"made":"refused",(unsigned long)source.length);
 return library;
}
- (void)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options completionHandler:(MTLNewLibraryCompletionHandler)handler {
 if(!handler)return;
 id me=self;
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  NSError *error=nil;id<MTLLibrary> library=[(id<MTLDevice>)me newLibraryWithSource:source options:options error:&error];
  handler(library,error);
 });
}
- (id<MTLLibrary>)newLibraryWithFile:(NSString *)path error:(NSError **)error {
 NSData *bytes=path?[NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:error]:nil;if(!bytes)return nil;
 const uint64_t libraryBegan=nowUs();
 NmbLibrary *handle=nmb_library_new(gDevice,bytes.bytes,bytes.length,false);gTimeLibrary.add(libraryBegan);
 if(!handle)return failWith<id<MTLLibrary>>(error,@"library",nil);
 NBLibrary *library=[NBLibrary new];library.handle=handle;if(error)*error=nil;return (id<MTLLibrary>)library;
}
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error {
 if(!url.isFileURL){if(error)*error=nbError(@"a file URL is required");return nil;}
 return [(id<MTLDevice>)self newLibraryWithFile:url.path error:error];
}
- (id<MTLLibrary>)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error {
 NSURL *url=[bundle URLForResource:@"default" withExtension:@"metallib"];
 if(!url){if(error)*error=nbError(@"the bundle has no default.metallib");return nil;}
 return [(id<MTLDevice>)self newLibraryWithURL:url error:error];
}
- (id<MTLLibrary>)newDefaultLibrary {return [(id<MTLDevice>)self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:nil];}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function error:(NSError **)error {
 return [(id<MTLDevice>)self newComputePipelineStateWithFunction:function options:MTLPipelineOptionNone reflection:nil error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function options:(MTLPipelineOption)options
                                                         reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error {
 if(reflection)*reflection=nil;
 if(![(id)function isKindOfClass:[NBFunction class]]){if(error)*error=nbError(@"foreign function");return nil;}
 const NmbPipelineOptions creation={(uint64_t)options,nullptr,0};
 const uint64_t pipelineBegan=nowUs();
 NmbComputePipeline *handle=nmb_compute_pipeline_new_with_options(gDevice,[(NBFunction *)function handle],&creation);gTimePipeline.add(pipelineBegan);
 if(!handle)return failWith<id<MTLComputePipelineState>>(error,@"compute pipeline",nil);
 NBComputePipeline *state=[NBComputePipeline new];state.handle=handle;gPipelines++;if(error)*error=nil;objc_setAssociatedObject(state,"pipeTag",[@"c" stringByAppendingString:functionTag(function)],OBJC_ASSOCIATION_RETAIN);return (id<MTLComputePipelineState>)state;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)options
                                                       reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error {
 if(reflection)*reflection=nil;
 NmbComputePipelineDescriptor p={};if(!computeDescriptor(d,&p,error))return nil;
 std::vector<NmbBinaryArchive *> archives;
 if(!pipelineArchives(d.binaryArchives,archives,error))return nil;
 const NmbPipelineOptions creation={(uint64_t)options,archives.data(),archives.size()};
 const uint64_t pipelineBegan=nowUs();
 NmbComputePipeline *handle=nmb_compute_pipeline_new_with_descriptor(gDevice,&p,&creation);gTimePipeline.add(pipelineBegan);
 if(!handle)return failWith<id<MTLComputePipelineState>>(error,@"compute pipeline",nil);
 NBComputePipeline *state=[NBComputePipeline new];state.handle=handle;state.label=d.label;gPipelines++;
 objc_setAssociatedObject(state,"pipeTag",[@"c" stringByAppendingString:functionTag(d.computeFunction)],OBJC_ASSOCIATION_RETAIN);
 if(error)*error=nil;return (id<MTLComputePipelineState>)state;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d error:(NSError **)error {
 return [(id<MTLDevice>)self newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:error];
}
// 2026-12-13: the asynchronous forms (Minecraft made no pipeline and no draw on either driver, its frames black: these
// went to Apple's _MTLDevice, whose handlers never came). Made with the synchronous call on a background queue, the
// handler called there, as Metal calls it on a queue of its own.
static dispatch_queue_t compileQueue(void) {
 static dispatch_queue_t q;static dispatch_once_t once;
 dispatch_once(&once,^{q=dispatch_queue_create("sweet.metal.compile",DISPATCH_QUEUE_CONCURRENT);});
 return q;
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d completionHandler:(MTLNewRenderPipelineStateCompletionHandler)handler {
 if(!handler)return;
 MTLRenderPipelineDescriptor *copy=[d copy];id me=self;
 dispatch_async(compileQueue(),^{
  NSError *error=nil;id<MTLRenderPipelineState> s=[(id<MTLDevice>)me newRenderPipelineStateWithDescriptor:copy options:MTLPipelineOptionNone reflection:nil error:&error];
  handler(s,error);
 });
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)options
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)handler {
 if(!handler)return;
 MTLRenderPipelineDescriptor *copy=[d copy];id me=self;
 dispatch_async(compileQueue(),^{
  NSError *error=nil;id<MTLRenderPipelineState> s=[(id<MTLDevice>)me newRenderPipelineStateWithDescriptor:copy options:options reflection:nil error:&error];
  handler(s,nil,error);
 });
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)function completionHandler:(MTLNewComputePipelineStateCompletionHandler)handler {
 if(!handler)return;
 id me=self;
 dispatch_async(compileQueue(),^{
  NSError *error=nil;id<MTLComputePipelineState> s=[(id<MTLDevice>)me newComputePipelineStateWithFunction:function error:&error];
  handler(s,error);
 });
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)function options:(MTLPipelineOption)options
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler {
 if(!handler)return;
 id me=self;
 dispatch_async(compileQueue(),^{
  NSError *error=nil;id<MTLComputePipelineState> s=[(id<MTLDevice>)me newComputePipelineStateWithFunction:function options:options reflection:nil error:&error];
  handler(s,nil,error);
 });
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)d options:(MTLPipelineOption)options
                            completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler {
 if(!handler)return;
 MTLComputePipelineDescriptor *copy=[d copy];id me=self;
 dispatch_async(compileQueue(),^{
  NSError *error=nil;id<MTLComputePipelineState> s=[(id<MTLDevice>)me newComputePipelineStateWithDescriptor:copy options:options reflection:nil error:&error];
  handler(s,nil,error);
 });
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)d options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection error:(NSError **)error {
 {static std::atomic<uint32_t> said{0};const uint32_t k=said++;   // 2026-12-13 diagnostics: what apps ask (Minecraft recreates)
  if(k<6 || k%5000==0)NBLOG(@"native-metal: render pipeline #%u asked: options %#lx reflection %s, vertex %@ fragment %@",k+1,
   (unsigned long)options,reflection?"wanted":"not wanted",d.vertexFunction.name,d.fragmentFunction.name);}
 if(reflection){
  // autoreleased, as Metal's MTLAutoreleasedRenderPipelineReflection
  NBReflPipeline *r=[NBReflPipeline new];r.vertexArguments=reflectionArguments(d.vertexFunction);r.fragmentArguments=reflectionArguments(d.fragmentFunction);
  *reflection=(MTLRenderPipelineReflection *)r;
 }
 auto *p=new NmbRenderPipelineDescriptor();
 if(!renderDescriptor(d,p,error)){delete p;return nil;}
 std::vector<NmbBinaryArchive *> archives;
 if(!pipelineArchives(d.binaryArchives,archives,error)){delete p;return nil;}
 const NmbPipelineOptions creation={(uint64_t)options,archives.data(),archives.size()};
 const uint64_t pipelineBegan=nowUs();const NBCost costBegan=NBCost::now();
 NmbRenderPipeline *handle=nmb_render_pipeline_new_with_options(gDevice,p,&creation);delete p;gTimePipeline.add(pipelineBegan);
 journalRenderPipeline(d,pipelineBegan,handle?nullptr:nmb_last_error(),gJournalPath.empty()?std::string():NBCost::now().since(costBegan));
 if(!handle){NBLOG(@"native-metal: render pipeline refused (vertex %@, fragment %@): %@",d.vertexFunction.name,d.fragmentFunction.name,lastError());
  return failWith<id<MTLRenderPipelineState>>(error,@"render pipeline",nil);}
 NBRenderPipeline *state=[NBRenderPipeline new];state.handle=handle;gPipelines++;if(error)*error=nil;
 objc_setAssociatedObject(state,"pipeTag",[NSString stringWithFormat:@"v%@/f%@",functionTag(d.vertexFunction),functionTag(d.fragmentFunction)],OBJC_ASSOCIATION_RETAIN);
 objc_setAssociatedObject(state,"pipeNames",[NSString stringWithFormat:@"%@/%@",d.vertexFunction.name,d.fragmentFunction.name],OBJC_ASSOCIATION_RETAIN);
 if(d.vertexDescriptor)objc_setAssociatedObject(state,"vstride",@(d.vertexDescriptor.layouts[1].stride),OBJC_ASSOCIATION_RETAIN);
 {static int on=-1;if(on<0)on=access("/var/local/mtl2-trace-draw",F_OK)==0;static std::atomic<uint32_t> n{0};
  if(on && n++<40)for(id fn in @[d.vertexFunction?:(id)[NSNull null],d.fragmentFunction?:(id)[NSNull null]]){
   if(fn==[NSNull null])continue;
   NSMutableString *line=[NSMutableString stringWithFormat:@"native-metal: trace args %@:",[fn name]];
   for(NBReflArgument *a in reflectionArguments(fn))[line appendFormat:@" %@(t%lu i%lu%s%s)",a.name,(unsigned long)a.type,(unsigned long)a.index,
    a.active?"":" unused",a.type==2?[[NSString stringWithFormat:@" tex%lu dt%lu",(unsigned long)a.textureType,(unsigned long)a.textureDataType] UTF8String]:""];
   NBLOG(@"%@",line);
  }
  if(on && n<=40 && d.vertexDescriptor){
   NSMutableString *vd=[NSMutableString stringWithFormat:@"native-metal: trace vertex descriptor %@:",d.vertexFunction.name];
   for(NSUInteger a=0;a<16;a++){MTLVertexAttributeDescriptor *at=d.vertexDescriptor.attributes[a];if(at.format==MTLVertexFormatInvalid)continue;
    [vd appendFormat:@" a%lu(fmt %lu off %lu buf %lu)",(unsigned long)a,(unsigned long)at.format,(unsigned long)at.offset,(unsigned long)at.bufferIndex];}
   for(NSUInteger l=0;l<31;l++){MTLVertexBufferLayoutDescriptor *ly=d.vertexDescriptor.layouts[l];if(ly.stride==0)continue;
    [vd appendFormat:@" L%lu(stride %lu step %lu)",(unsigned long)l,(unsigned long)ly.stride,(unsigned long)ly.stepFunction];}
   NBLOG(@"%@",vd);
  }}
 return (id<MTLRenderPipelineState>)state;
}
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)d error:(NSError **)error {
 if(d.url && !d.url.isFileURL){if(error)*error=nbError(@"a file URL is required");return nil;}
 NmbBinaryArchive *handle=nmb_binary_archive_new(gDevice,d.url?d.url.fileSystemRepresentation:nullptr);
 if(!handle)return failWith<id<MTLBinaryArchive>>(error,@"binary archive",nil);
 NBBinaryArchive *archive=[NBBinaryArchive new];archive.handle=handle;if(error)*error=nil;return (id<MTLBinaryArchive>)archive;
}
- (NSUInteger)requiredLinearTextureBytesPerRowForDescriptor:(MTLTextureDescriptor *)d {
 const uint64_t row=nmb_device_linear_bytes_per_row(gDevice,d.pixelFormat,d.width);
 if(!row)NBLOG(@"native-metal: requiredLinearTextureBytesPerRow: %@",lastError());
 return row;
}
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)d {
 NmbSamplerDescriptor s={(uint64_t)d.minFilter,(uint64_t)d.magFilter,(uint64_t)d.mipFilter,(uint64_t)d.sAddressMode,(uint64_t)d.tAddressMode,(uint64_t)d.rAddressMode,
     (uint64_t)d.borderColor,(uint64_t)d.normalizedCoordinates,d.maxAnisotropy,(uint64_t)d.compareFunction,(uint64_t)d.lodAverage,d.lodMinClamp,d.lodMaxClamp};
 NmbSampler *handle=nmb_sampler_new(gDevice,&s);
 if(!handle){NBLOG(@"native-metal: sampler refused: %@",lastError());return nil;}
 NBSampler *sampler=[NBSampler new];sampler.handle=handle;return (id<MTLSamplerState>)sampler;
}
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)d {
 auto face=[](MTLStencilDescriptor *s)->NmbStencil {
  return {(uint64_t)s.stencilCompareFunction,(uint64_t)s.stencilFailureOperation,(uint64_t)s.depthFailureOperation,(uint64_t)s.depthStencilPassOperation,s.readMask,s.writeMask};
 };
 NmbDepthStencilDescriptor s={(uint64_t)d.depthCompareFunction,(uint64_t)d.depthWriteEnabled,face(d.frontFaceStencil),face(d.backFaceStencil)};
 NmbDepthStencil *handle=nmb_depth_stencil_new(gDevice,&s);
 if(!handle){NBLOG(@"native-metal: depth/stencil state refused: %@",lastError());return nil;}
 NBDepthStencil *state=[NBDepthStencil new];state.handle=handle;return (id<MTLDepthStencilState>)state;
}
@end

// The device queries the runtime answers (nmb_device_answer_selector), as methods of the device class. One without an argument is read once
// and installed only where the device has an answer of its own; one with an argument asks the runtime each call, and a refusal answers 0/NO
// with the reason logged.
static std::unordered_map<SEL,uint64_t> gAnswers;
static NSUInteger countAnswer(id,SEL cmd) {return (NSUInteger)gAnswers.at(cmd);}
static BOOL flagAnswer(id,SEL cmd) {return gAnswers.at(cmd)!=0;}
// guacamole: answers with an argument are the device's too and never change; asking the runtime each call cost 29% of backboardd's
// render thread (supportsFamily: per draw, each a full family audit cloning the format tables: tsample, mtl2 run 11). Remembered per
// (selector, argument), refusals included (logged once).
struct NBAnswerKey {SEL sel;NSUInteger arg;bool operator==(const NBAnswerKey &o) const {return sel==o.sel && arg==o.arg;}};
struct NBAnswerHash {size_t operator()(const NBAnswerKey &k) const {return std::hash<void *>()((void *)k.sel)^(std::hash<NSUInteger>()(k.arg)*31);}};
static std::unordered_map<NBAnswerKey,uint64_t,NBAnswerHash> gArgAnswers;
static os_unfair_lock gArgAnswersLock=OS_UNFAIR_LOCK_INIT;
static uint64_t askAnswer(SEL cmd,NSUInteger arg) {
 const NBAnswerKey key={cmd,arg};
 os_unfair_lock_lock(&gArgAnswersLock);
 auto it=gArgAnswers.find(key);
 if(it!=gArgAnswers.end()){uint64_t value=it->second;os_unfair_lock_unlock(&gArgAnswersLock);return value;}
 os_unfair_lock_unlock(&gArgAnswersLock);
 uint64_t value=0;
 if(!nmb_device_answer(gDevice,sel_getName(cmd),arg,&value)){NBLOG(@"native-metal: %s(%lu): %@",sel_getName(cmd),(unsigned long)arg,lastError());value=0;}
 os_unfair_lock_lock(&gArgAnswersLock);
 gArgAnswers[key]=value;
 os_unfair_lock_unlock(&gArgAnswersLock);
 return value;
}
static NSUInteger countArgAnswer(id,SEL cmd,NSUInteger arg) {return (NSUInteger)askAnswer(cmd,arg);}
static BOOL flagArgAnswer(id,SEL cmd,NSUInteger arg) {return askAnswer(cmd,arg)!=0;}
static void installAnswers(Class cls) {
 uint32_t kind=0;
 for(size_t i=0;const char *name=nmb_device_answer_selector(i,&kind);i++) {
  SEL sel=sel_registerName(name);uint64_t value=0;
  switch(kind) {
  case NMB_ANSWER_COUNT: case NMB_ANSWER_FLAG:
   if(!nmb_device_answer(gDevice,name,0,&value)){NBLOG(@"native-metal: no device answer: %@",lastError());continue;}
   // Extended-range 10-bit (XR10) framebuffers are withheld: this display chain presents 8-bit BGRX scanout only. The render server picks its
   // wide-gamut 64-bit (and Apple-compressed) framebuffer when a device offers them, and the display driver could not show it (int-089: the
   // swap's surface was '&w4a', 8 bytes per pixel, and every swap was refused).
   if(!strcmp(name,"supportsExtendedXR10Formats"))value=0;
   gAnswers[sel]=value;
   class_addMethod(cls,sel,kind==NMB_ANSWER_COUNT?(IMP)countAnswer:(IMP)flagAnswer,kind==NMB_ANSWER_COUNT?"Q16@0:8":"B16@0:8");
   break;
  case NMB_ANSWER_COUNT_ARG: class_addMethod(cls,sel,(IMP)countArgAnswer,"Q24@0:8Q16");break;
  case NMB_ANSWER_FLAG_ARG: class_addMethod(cls,sel,(IMP)flagArgAnswer,"B24@0:8Q16");break;
  }
 }
}

extern "C" id native_bridge_metal_open(const char *loader,const char *cache,uint64_t registryID,void (*missing)(const char *,const char *)) {
 if(gDeviceObject)return gDeviceObject;
 gMissing=missing;gInFlight=[NSMutableSet set];
 gDevice=nmb_device_open(loader,cache);
 if(!gDevice){NBLOG(@"native-metal: device refused: %s",nmb_last_error());return nil;}
 if(cache){gJournalPath=std::string(cache)+"/pipelines.log";gJournalBegan=nowUs();}
 char name[128]={};nmb_device_name(gDevice,name,sizeof name);gName=[NSString stringWithUTF8String:name];gRegistryID=registryID;
 // The target families supportsFamily: answers true, with the rows of Apple's tables the device does not meet in them (nmb_device_family_waivers).
 {char waived[4096]={};nmb_device_family_waivers(gDevice,waived,sizeof waived);
  for(char *line=waived,*next;*line;line=next){next=strchr(line,'\n');if(next)*next++=0;else next=line+strlen(line);journal(std::string("F ")+line);}}
 Class base=objc_getClass("_MTLDevice");
#if !TARGET_OS_IPHONE
 // Host instrument: on NSObject every selector a client sends that this file lacks reaches the missing hook, instead of the host's
 // own _MTLDevice implementation.
 if(getenv("NMB_DEVICE_BASE_NSOBJECT"))base=[NSObject class];
#endif
#if TARGET_OS_IPHONE
 // The dynamic subclass adds no instance variables, so any base size works (iPadOS 17.7.11: 536 bytes).
 if(!base){NBLOG(@"native-metal: no _MTLDevice");return nil;}
 NBLOG(@"native-metal: _MTLDevice is %zu bytes",class_getInstanceSize(base));
#endif
 if(!base)base=[NSObject class];
 Class cls=objc_allocateClassPair(base,"NativeBridgeMetalDevice",0);if(!cls)return nil;
 unsigned count=0;Method *methods=class_copyMethodList([NBDeviceMethods class],&count);
 for(unsigned i=0;i<count;i++)class_addMethod(cls,method_getName(methods[i]),method_getImplementation(methods[i]),method_getTypeEncoding(methods[i]));
 free(methods);installAnswers(cls);class_addProtocol(cls,@protocol(MTLDevice));
 // The original registration (_MTLAddDevice) asserts that a plugin's device conforms to Metal's private device protocol as well; the target's own
 // drivers get it from their IOGPU base class. Conformance only answers conformsToProtocol:, the methods are still looked up one by one.
 if(Protocol *spi=objc_getProtocol("MTLDeviceSPI"))class_addProtocol(cls,spi);
 // SweetMetal2: Metal checks textures against its private implementation protocol too, and NSLogs "texture is not a
 // MTLTextureImplementation." on every miss (~600 lines/s from backboardd while scrolling).
 {Protocol *tp=objc_getProtocol("MTLTextureImplementation");if(tp)class_addProtocol([NBTexture class],tp);
  NBLOG(@"native-metal: MTLTextureImplementation %s",tp?([NBTexture conformsToProtocol:tp]?"adopted":"not adopted"):"missing");}
 // 2026-12-12: Metal's descriptor setters check the public protocols too. -[MTLRenderPassDescriptorInternal
 // setVisibilityResultBuffer:] logged "buffer is not a MTLBuffer." ~280 times a second for Minecraft and dropped the buffer,
 // so its occlusion-query passes had none (setVisibilityResultMode with no buffer). Conformance only answers conformsToProtocol:.
 class_addProtocol([NBBuffer class],@protocol(MTLBuffer));
 class_addProtocol([NBTexture class],@protocol(MTLTexture));
 // and the rest ("vertexFunction is not a MTLFunction." from MTLRenderPipelineDescriptor's setter, relish-mtltest)
 class_addProtocol([NBFunction class],@protocol(MTLFunction));
 class_addProtocol([NBLibrary class],@protocol(MTLLibrary));
 class_addProtocol([NBRenderPipeline class],@protocol(MTLRenderPipelineState));
 class_addProtocol([NBComputePipeline class],@protocol(MTLComputePipelineState));
 class_addProtocol([NBSampler class],@protocol(MTLSamplerState));
 class_addProtocol([NBDepthStencil class],@protocol(MTLDepthStencilState));
 class_addProtocol([NBHeap class],@protocol(MTLHeap));
 class_addProtocol([NBEvent class],@protocol(MTLEvent));
 class_addProtocol([NBSharedEvent class],@protocol(MTLSharedEvent));
 class_addProtocol([NBFence class],@protocol(MTLFence));
 class_addProtocol([NBQueue class],@protocol(MTLCommandQueue));
 class_addProtocol([NBCommandBuffer class],@protocol(MTLCommandBuffer));
 if(Protocol *bp=objc_getProtocol("MTLBufferSPI"))class_addProtocol([NBBuffer class],bp);
 // 2026-12-13 diagnostics (`touch /var/local/mtl2-trace-device`): every _MTLDevice method this class does not answer
 // itself goes through forwardInvocation: below, which logs its selector once and calls Apple's implementation, to find
 // what an app waits on there (Minecraft: no pipeline, no draw, black frames, no refusal).
 if(access("/var/local/mtl2-trace-device",F_OK)==0){
  unsigned n=0;unsigned traced=0;
  for(Class c=base;c && c!=[NSObject class];c=class_getSuperclass(c)){
   Method *ms=class_copyMethodList(c,&n);
   for(unsigned i=0;i<n;i++){
    SEL sel=method_getName(ms[i]);const char *name=sel_getName(sel);
    if(!strncmp(name,".cxx",4) || !strcmp(name,"dealloc") || !strcmp(name,"retain") || !strcmp(name,"release") ||
       !strcmp(name,"autorelease") || !strcmp(name,"retainCount") || !strcmp(name,"forwardInvocation:") ||
       !strcmp(name,"methodSignatureForSelector:") || !strcmp(name,"respondsToSelector:") || !strcmp(name,"class") ||
       !strcmp(name,"isKindOfClass:") || !strcmp(name,"conformsToProtocol:") || !strcmp(name,"_tryRetain") || !strcmp(name,"_isDeallocating"))continue;
    if(class_addMethod(cls,sel,(IMP)_objc_msgForward,method_getTypeEncoding(ms[i])))traced++;
   }
   free(ms);
  }
  static Class traceBase;traceBase=base;
  class_addMethod(cls,@selector(forwardInvocation:),imp_implementationWithBlock(^(id me,NSInvocation *inv){
   static std::mutex lock;static NSMutableSet *said;
   {std::lock_guard<std::mutex> g(lock);if(!said)said=[NSMutableSet set];
    NSString *name=NSStringFromSelector(inv.selector);
    if(![said containsObject:name]){[said addObject:name];NBLOG(@"native-metal: device trace: %@ (Apple's)",name);}}
   IMP imp=class_getMethodImplementation(traceBase,inv.selector);
   ((void (*)(id,SEL,IMP))objc_msgSend)(inv,sel_registerName("invokeUsingIMP:"),imp);
  }),"v24@0:8@16");
  NBLOG(@"native-metal: device trace on: %u of Apple's methods logged on first use",traced);
 }
 objc_registerClassPair(cls);
 gDeviceObject=[cls new];
 return gDeviceObject;
}

// Bare AIR bitcode (no metallib wrapper), which Metal itself refuses: for the bridge's own fixtures only.
extern "C" id native_bridge_metal_library_with_air(const void *bytes,size_t length) {
 NmbLibrary *handle=gDevice?nmb_library_new(gDevice,bytes,length,true):nullptr;if(!handle)return nil;
 NBLibrary *library=[NBLibrary new];library.handle=handle;return library;
}
extern "C" bool native_bridge_metal_shader_cache_stats(NmbShaderCacheStats *out) {
 return gDevice && nmb_device_shader_cache_stats(gDevice,out);
}
extern "C" bool native_bridge_metal_work_stats(uint64_t out[10]) {
 return gDevice && nmb_device_work_stats(gDevice,out);
}

extern "C" size_t native_bridge_metal_status(char *out,size_t size) {
 std::lock_guard<std::mutex> lock(gProblemLock);
 return (size_t)snprintf(out,size,"c%llu/%llu d%llu p%llu x%llu R%llu D%llu F%llu M%llu C%llu B%llu %s | %s",(unsigned long long)gCommits.load(),(unsigned long long)gCommitFailures.load(),(unsigned long long)gCompleted.load(),
  (unsigned long long)gPipelines.load(),(unsigned long long)gProblems.load(),(unsigned long long)gPasses.load(),(unsigned long long)gDraws.load(),(unsigned long long)gFullScreenPasses.load(),(unsigned long long)(gBiggestPass.load()>>10),(unsigned long long)gDispatches.load(),(unsigned long long)gBlits.load(),gLastProblems[0],gLastProblems[1]);
}

static size_t native_bridge_metal_formats_locked(char *out,size_t size) {
 int n=snprintf(out,size,"tex x%llu f",(unsigned long long)gTextureRefusals.load());
 for(unsigned i=0;i<gFormatCount && n>0 && (size_t)n<size;i++)n+=snprintf(out+n,size-(size_t)n,"%u ",gFormats[i]);
 return n>0?(size_t)n:0;
}
// The benchmark's rows (native_bridge_metal_benchmark), kept for the telemetry table.
static std::mutex gBenchLock;
static char gBench[4][96];
static std::atomic<unsigned> gBenchRuns;
extern "C" size_t native_bridge_metal_benchmark(id device,const char *metallib,unsigned pairs,char *out,size_t size) {
 auto now=[]{return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);};
 // the first run fills rows 0-1 (Y, Y1), a later one rows 2-3 (Z, Z1), so a busy and an idle run are both kept
 const unsigned base=gBenchRuns++?2u:0u;
 auto put=[&](unsigned row,const char *format,auto... args){std::lock_guard<std::mutex> lock(gBenchLock);snprintf(gBench[base+row],sizeof gBench[base+row],format,args...);
  if(base)gBench[base+row][0]='Z';};
 // compute: a dependent integer chain (no memory), 100M steps
 uint64_t t=now(),x=0x9e3779b97f4a7c15ull;
 for(uint32_t i=0;i<100000000u;i++){x^=x<<13;x^=x>>7;x^=x<<17;}
 const uint64_t computeUs=(now()-t)/1000;
 // first touch: 32 MiB of fresh anonymous memory (the tablet's free memory is small), one store per 4 KiB page (the kernel's fault and zero-fill), then four memsets of it
 const size_t bytes=32u<<20;
 uint64_t faultUs=0,fillUs=0,shaUs=0;
 void *m=mmap(nullptr,bytes,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
 if(m!=MAP_FAILED) {
  volatile uint8_t *b=(volatile uint8_t *)m;
  t=now();for(size_t at=0;at<bytes;at+=4096)b[at]=1;faultUs=(now()-t)/1000;
  t=now();for(int k=0;k<4;k++)memset(m,k,bytes);fillUs=(now()-t)/1000;
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  t=now();CC_SHA256(m,(CC_LONG)(16u<<20),digest);shaUs=(now()-t)/1000;
  x^=digest[0];
  munmap(m,bytes);
 }
 put(0,"Y cpu=%llums(100M) fault=%lluus/32MiB=%lluns/pg fill=%lluMB/s sha=%lluMB/s %llx",(unsigned long long)(computeUs/1000),
  (unsigned long long)faultUs,(unsigned long long)(faultUs*1000/8192),(unsigned long long)(fillUs?4ull*32*1000000/fillUs:0),
  (unsigned long long)(shaUs?16ull*1000000/shaUs:0),(unsigned long long)(x&0xf));
 // pipelines: the host tool's pairs, in its order
 uint64_t made=0,refused=0,createUs=0,createMax=0,drawUs=0,drawMax=0,libraryUs=0;
 @autoreleasepool {
  id<MTLDevice> dev=(id<MTLDevice>)device;NSError *error=nil;
  t=now();
  id<MTLLibrary> qc=metallib?[dev newLibraryWithURL:[NSURL fileURLWithPath:@(metallib)] error:&error]:nil;
  libraryUs=(now()-t)/1000;
  if(qc) {
   NSArray<NSString *> *names=qc.functionNames;
   id<MTLCommandQueue> queue=[dev newCommandQueue];
   MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:64 height:64 mipmapped:NO];
   td.usage=MTLTextureUsageRenderTarget;
   id<MTLTexture> target=[dev newTextureWithDescriptor:td];
   id<MTLBuffer> zeros=[dev newBufferWithLength:65536 options:MTLResourceStorageModeShared];
   unsigned n=0;
   for(NSString *name in names) {
    if(n>=pairs)break;
    id<MTLFunction> f=[qc newFunctionWithName:name];
    if(f.functionType!=MTLFunctionTypeVertex)continue;
    NSString *fragmentName=[name stringByReplacingOccurrencesOfString:@"_vert_" withString:@"_frag_"];
    if([fragmentName isEqualToString:name] || ![names containsObject:fragmentName])continue;
    ++n;
    MTLRenderPipelineDescriptor *d=[MTLRenderPipelineDescriptor new];
    d.vertexFunction=f;d.fragmentFunction=[qc newFunctionWithName:fragmentName];
    d.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
    t=now();
    id<MTLRenderPipelineState> state=[dev newRenderPipelineStateWithDescriptor:d error:&error];
    const uint64_t took=(now()-t)/1000;
    if(!state){++refused;continue;}
    ++made;createUs+=took;createMax=std::max(createMax,took);
    t=now();
    MTLRenderPassDescriptor *pass=[MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture=target;pass.colorAttachments[0].loadAction=MTLLoadActionClear;pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    id<MTLCommandBuffer> commands=[queue commandBuffer];
    id<MTLRenderCommandEncoder> encoder=[commands renderCommandEncoderWithDescriptor:pass];
    [encoder setRenderPipelineState:state];
    for(NSUInteger i=0;i<8;++i){[encoder setVertexBuffer:zeros offset:0 atIndex:i];[encoder setFragmentBuffer:zeros offset:0 atIndex:i];}
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];[commands commit];[commands waitUntilCompleted];
    const uint64_t drew=(now()-t)/1000;
    drawUs+=drew;drawMax=std::max(drawMax,drew);
   }
  }
 }
 put(1,"Y1 qc lib=%llums made=%llu refused=%llu create=%llums max=%llums draw=%llums max=%llums",(unsigned long long)(libraryUs/1000),
  (unsigned long long)made,(unsigned long long)refused,(unsigned long long)(createUs/1000),(unsigned long long)(createMax/1000),
  (unsigned long long)(drawUs/1000),(unsigned long long)(drawMax/1000));
 size_t at=0;
 if(out && size) {
  std::lock_guard<std::mutex> lock(gBenchLock);
  out[0]=0;for(unsigned r=base;r<base+2;r++)at+=(size_t)snprintf(out+at,size>at?size-at:0,"%s\n",gBench[r]);
 }
 return at;
}
// The telemetry table the plugin streams to the kernel's log: newline-separated rows of at most 90 characters.
extern "C" size_t native_bridge_metal_telemetry(char *out,size_t size) {
 size_t at=0;out[0]=0;
 auto row=[&](const char *format,auto... args){
  char text[200];int n=snprintf(text,sizeof text,format,args...);if(n<=0)return;if(n>90)n=90;
  if(at+(size_t)n+2>=size)return;memcpy(out+at,text,(size_t)n);at+=(size_t)n;out[at++]='\n';out[at]=0;};
 auto ms=[](uint64_t us){return (unsigned long long)(us/1000);};
 {std::lock_guard<std::mutex> lock(gBenchLock);for(unsigned r=0;r<4;r++)if(gBench[r][0])row("%.90s",gBench[r]);}
 row("S c%llu/%llu d%llu p%llu x%llu R%llu D%llu F%llu M%lluk C%llu B%llu",(unsigned long long)gCommits.load(),(unsigned long long)gCommitFailures.load(),
  (unsigned long long)gCompleted.load(),(unsigned long long)gPipelines.load(),(unsigned long long)gProblems.load(),(unsigned long long)gPasses.load(),
  (unsigned long long)gDraws.load(),(unsigned long long)gFullScreenPasses.load(),(unsigned long long)(gBiggestPass.load()>>10),
  (unsigned long long)gDispatches.load(),(unsigned long long)gBlits.load());
 row("T pipeline n=%llu total=%llums max=%llums",(unsigned long long)gTimePipeline.count.load(),ms(gTimePipeline.total.load()),ms(gTimePipeline.slowest.load()));
 row("T library n=%llu total=%llums max=%llums",(unsigned long long)gTimeLibrary.count.load(),ms(gTimeLibrary.total.load()),ms(gTimeLibrary.slowest.load()));
 row("T function n=%llu total=%llums max=%llums",
  (unsigned long long)gTimeFunction.count.load(),ms(gTimeFunction.total.load()),ms(gTimeFunction.slowest.load()));
 row("G commit-to-complete n=%llu total=%llums max=%llums mean=%lluus",(unsigned long long)gTimeEncodeToCommit.count.load(),ms(gTimeEncodeToCommit.total.load()),
  ms(gTimeEncodeToCommit.slowest.load()),(unsigned long long)(gTimeEncodeToCommit.count.load()?gTimeEncodeToCommit.total.load()/gTimeEncodeToCommit.count.load():0));
 row("J scheduled wait n=%llu total=%llums max=%llums",(unsigned long long)gTimeWaitScheduled.count.load(),ms(gTimeWaitScheduled.total.load()),ms(gTimeWaitScheduled.slowest.load()));
 row("J completed wait n=%llu total=%llums max=%llums",(unsigned long long)gTimeWaitCompleted.count.load(),ms(gTimeWaitCompleted.total.load()),ms(gTimeWaitCompleted.slowest.load()));
 row("J resource wait n=%llu total=%llums max=%llums",(unsigned long long)gTimeResourceWait.count.load(),ms(gTimeResourceWait.total.load()),ms(gTimeResourceWait.slowest.load()));
 row("J resource checks=%llu skipped=%llu",(unsigned long long)gResourceChecks.load(),(unsigned long long)gResourceSkipped.load());
 row("J surface cache n=%llu bytes=%llu dup=%llu us=%llu max=%llu",(unsigned long long)gTimeSurfaceFlush.count.load(),
  (unsigned long long)gSurfaceFlushBytes.load(),(unsigned long long)gSurfaceFlushDuplicates.load(),
  (unsigned long long)gTimeSurfaceFlush.total.load(),(unsigned long long)gTimeSurfaceFlush.slowest.load());
 // The runtime's VkPipeline makings (the creation log, METAL2VULKAN_LOG_PIPELINES; they happen at draws, not at the state's creation) and
 // its shader cache: where the driver's compile time goes.
 uint64_t work[10]={};
 if(gDevice && nmb_device_work_stats(gDevice,work)) {
  row("V vkpipe n=%llu total=%llums max=%llums waited=%llums failed=%llu",
   (unsigned long long)work[0],ms(work[1]),ms(work[2]),ms(work[3]),(unsigned long long)work[4]);
  row("V cache hit%llu miss%llu wr%llu | msg i%llu w%llu",(unsigned long long)work[7],(unsigned long long)work[8],(unsigned long long)work[9],(unsigned long long)work[5],
   (unsigned long long)work[6]);
  char warning[200];size_t n=nmb_last_warning(warning,sizeof warning);
  if(n){row("W %.86s",warning);if(n>86)row("Wb %.86s",warning+86);}
 }
 {
  std::lock_guard<std::mutex> lock(gProblemLock);
  char formats[160];native_bridge_metal_formats_locked(formats,sizeof formats);row("F %.86s",formats);
  row("P0 %.86s",gLastProblems[0]);row("P0b %.86s",strlen(gLastProblems[0])>86?gLastProblems[0]+86:"");
  row("P1 %.86s",gLastProblems[1]);row("P1b %.86s",strlen(gLastProblems[1])>86?gLastProblems[1]+86:"");
 }
 {
  std::lock_guard<std::mutex> lock(gCommitLock);
  const uint32_t newest=(uint32_t)gCommits.load();
  row("%s","Q timing v2: per-buffer API counts; ctc=commit-to-callback; age includes caller idle");
  for(uint32_t k=0;k<20 && k<newest;k++) {
   const CommitRecord &r=gCommitRing[(newest-k)%32];
   if(r.index!=newest-k)continue;
   row("K%u t=%llu.%03llus rp%u dr%u kpx%llu cs%u bl%u ctc=%lluus",r.index,(unsigned long long)(r.committedUs/1000000),(unsigned long long)((r.committedUs/1000)%1000),
    r.work.passes,r.work.draws,(unsigned long long)(r.work.pixels>>10),r.work.dispatches,r.work.blits,(unsigned long long)r.callbackUs);
   if(k<4)row("E%u age=%lluus scheduled=%lldus",r.index,(unsigned long long)r.ageUs,(long long)r.scheduledUs);
  }
 }
 return at;
}

extern "C" size_t native_bridge_metal_formats(char *out,size_t size) {
 std::lock_guard<std::mutex> lock(gProblemLock);
 return native_bridge_metal_formats_locked(out,size);
}
