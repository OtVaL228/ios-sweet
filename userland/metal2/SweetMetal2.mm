/*
 * SweetMetal2.bundle: the Metal driver for the Adreno 640 on metal2vulkan + Turnip (boot-arg sweetmtl=2: the kernel's
 * SweetAccelerator names this bundle and class SweetMTL2Device). Metal.framework loads it in every process that asks
 * for a device; -initWithAcceleratorPort: hands back the frontend's device (NativeBridgeMetalFrontend.mm, UniXNU's,
 * over the bridge in bridge/, which drives Turnip, the libvulkan_freedreno.dylib inside this bundle, through the
 * kernel's SweetAcceleratorUserClient, xnu patch 0144). Which processes get one: those /var/local/mtl2-clients
 * lists ("*" = all, "-NAME" excludes NAME); the rest get none, so their frameworks take their CPU paths. guacamole:
 * backboardd too only when listed (ios-flame gives it one always), since it composites through freedreno GL.
 * Log: /dev/console and /var/local/mtl2.log (when it exists, mode 666), lines "MTL2[pid name]: ...".
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <pthread.h>
#include <fcntl.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>
#include "NativeBridgeMetalFrontend.h"
#include "bridge/NativeMetalObjects.h"

extern "C" void sm2_logs(const char *s)
{
	char buf[700];
	int n = snprintf(buf, sizeof(buf), "MTL2[%d %s]: %s\n", getpid(), getprogname(), s);
	if (n > (int)sizeof(buf) - 1)
		n = (int)sizeof(buf) - 1;
	static int console = -2, file = -2;
	if (console == -2)
		console = open("/dev/console", O_WRONLY | O_NOCTTY);
	if (file == -2)
		file = open("/var/local/mtl2.log", O_WRONLY | O_APPEND);
	if (console >= 0)
		write(console, buf, (size_t)n);
	if (file >= 0)
		write(file, buf, (size_t)n);
}

static void sm2_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void sm2_log(const char *fmt, ...)
{
	char buf[600];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	sm2_logs(buf);
}

/*
 * The A640 does not snoop the CPU caches: libSystem's sys_dcache_flush (a no-op where the GPU is coherent) must
 * really clean and invalidate here. User space may (SCTLR_EL1.UCI). This definition wins at link time, for the
 * bridge and the frontend alike (IOSurface imports).
 */
extern "C" void sys_dcache_flush(void *start, size_t len)
{
	uintptr_t a = (uintptr_t)start & ~(uintptr_t)63, end = (uintptr_t)start + len;
	for (; a < end; a += 64)
		__asm__ volatile("dc civac, %0" :: "r"(a) : "memory");
	__asm__ volatile("dsb sy" ::: "memory");
}

/* Metal validation failures abort by default; frameworks with Apple-GPU-only kernels (MPS) report one on any other device. */
__attribute__((constructor)) static void sm2_error_mode(void)
{
	void (*set)(unsigned, unsigned) = (void (*)(unsigned, unsigned))dlsym(RTLD_DEFAULT, "MTLFailureTypeSetErrorModeType");
	for (unsigned t = 0; set && t < 5; t++)
		set(t, 5);	/* 5 = NSLog */
}

/* Selectors the frontend lacks, each logged once (the frontend then raises the usual unrecognised-selector exception) */
static void missing(const char *cls, const char *sel)
{
	static NSMutableSet *seen;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		seen = [NSMutableSet new];
	});
	NSString *k = [NSString stringWithFormat:@"%s %s", cls, sel];
	@synchronized(seen) {
		if ([seen containsObject:k])
			return;
		[seen addObject:k];
	}
	sm2_log("MISSING %s -%s", cls, sel);
}

@interface NBDeviceMethods : NSObject
@end

/* iOS 16's QuartzCore asks for its precompiled pipeline archive (Apple GPU code): none, it builds its pipelines itself. */
@interface NBDeviceMethods (SweetMetal2)
@end
@implementation NBDeviceMethods (SweetMetal2)
/*
 * CoreImage's CIMetalDeviceGetLimits asks it (private: the memory the GPU shares with the CPU) inside a dispatch_once:
 * unanswered, the exception left that once unfinished and every later CoreImage user waited on it (Telegram's photo
 * editor and its chat videos hung, mtl2 run 10). What a client may hold of the kernel's GPU pool (0147: 768 MB a
 * process) rounded to 1 GB; CoreImage sizes its caches by it.
 */
- (NSUInteger)sharedMemorySize
{
	return 1ull << 30;
}
/* The same probe asks these next: no memory of the GPU's own (unified), and the kernel's per-process pool cap */
- (NSUInteger)dedicatedMemorySize
{
	return 0;
}
- (uint64_t)recommendedMaxWorkingSetSize
{
	return 768ull << 20;
}
- (NSUInteger)currentAllocatedSize
{
	return 0;
}
- (id)newPipelineLibraryWithFilePath:(NSString *)path error:(NSError **)error
{
	if (error)
		*error = [NSError errorWithDomain:@"SweetMetal2" code:1 userInfo:@{ NSLocalizedDescriptionKey : @"no pipeline libraries" }];
	return nil;
}
@end

#include <mach-o/dyld.h>
static bool listed(void)
{
	FILE *f = fopen("/var/local/mtl2-clients", "r");
	if (!f)
		return false;
	char text[2048] = { 0 };
	size_t n = fread(text, 1, sizeof(text) - 1, f);
	fclose(f);
	text[n] = 0;
	/* names, "*" = all, "@apps" = every process whose executable is in an .app bundle (2026-12-17), "-NAME" = never NAME
	 * (wins over "*" and "@apps") */
	char exe[PATH_MAX];
	uint32_t exesize = sizeof(exe);
	const bool app = _NSGetExecutablePath(exe, &exesize) == 0 && strstr(exe, ".app/") != NULL;
	char *save = NULL;
	bool yes = false;
	for (char *name = strtok_r(text, " ,\t\r\n", &save); name; name = strtok_r(NULL, " ,\t\r\n", &save)) {
		if (name[0] == '-' && !strcmp(name + 1, getprogname()))
			return false;
		if (!strcmp(name, "*") || !strcmp(name, getprogname()) || (!strcmp(name, "@apps") && app))
			yes = true;
	}
	return yes;
}

@interface _MTLDevice : NSObject
@end

/*
 * 2026-12-13: render scale. Minecraft (GPU-bound, 100 % busy at 2436x1125) draws as many pixels as its layer's drawable
 * has; with /var/local/mtl2-scale-<proc> = S (e.g. 2) this process sees UIScreen scale/nativeScale no larger than S, so
 * UIKit gives its views and layers contentsScale S and the game sizes its drawables from that; Core Animation scales
 * the layer up to the screen. The first drawable sizes are logged either way (how the game picks them).
 */
#include <CoreGraphics/CoreGraphics.h>
#include <mach-o/dyld.h>
static double sm2_scale;
static IMP sm2_old_scale, sm2_old_native, sm2_old_drawable;
static CGFloat sm2_scale_hook(id self, SEL sel)
{
	CGFloat v = ((CGFloat(*)(id, SEL))sm2_old_scale)(self, sel);
	return sm2_scale > 0 && v > sm2_scale ? (CGFloat)sm2_scale : v;
}
static CGFloat sm2_native_hook(id self, SEL sel)
{
	CGFloat v = ((CGFloat(*)(id, SEL))sm2_old_native)(self, sel);
	return sm2_scale > 0 && v > sm2_scale ? (CGFloat)sm2_scale : v;
}
static void sm2_drawable_hook(id self, SEL sel, CGSize size)
{
	static int said;
	if (said < 8) {
		said++;
		CGRect b = ((CGRect(*)(id, SEL))objc_msgSend)(self, sel_registerName("bounds"));
		CGFloat cs = ((CGFloat(*)(id, SEL))objc_msgSend)(self, sel_registerName("contentsScale"));
		sm2_log("CAMetalLayer %p setDrawableSize %.0fx%.0f (bounds %.0fx%.0f, contentsScale %.2f)", self, size.width,
		    size.height, b.size.width, b.size.height, cs);
	}
	((void (*)(id, SEL, CGSize))sm2_old_drawable)(self, sel, size);
}
/* 2026-12-15 (Apple Maps black and flickering; it never calls presentDrawable: on a command buffer): the first layers'
 * drawables, with how the layer presents (pixel format, framebufferOnly, presentsWithTransaction, the drawable's
 * texture class and size). */
static IMP sm2_old_next;
static id sm2_next_hook(id self, SEL sel)
{
	id d = ((id(*)(id, SEL))sm2_old_next)(self, sel);
	static int said;
	if (said < 6) {
		said++;
		id t = d ? ((id(*)(id, SEL))objc_msgSend)(d, sel_registerName("texture")) : nil;
		unsigned long pf = ((unsigned long (*)(id, SEL))objc_msgSend)(self, sel_registerName("pixelFormat"));
		BOOL fbo = ((BOOL(*)(id, SEL))objc_msgSend)(self, sel_registerName("framebufferOnly"));
		BOOL txn = ((BOOL(*)(id, SEL))objc_msgSend)(self, sel_registerName("presentsWithTransaction"));
		unsigned long w = t ? ((unsigned long (*)(id, SEL))objc_msgSend)(t, sel_registerName("width")) : 0;
		unsigned long h = t ? ((unsigned long (*)(id, SEL))objc_msgSend)(t, sel_registerName("height")) : 0;
		sm2_log("CAMetalLayer %p nextDrawable %p: format %lu framebufferOnly %d presentsWithTransaction %d texture %s %lux%lu", self, d,
		    pf, fbo, txn, t ? object_getClassName(t) : "nil", w, h);
	}
	return d;
}

static IMP sm2_old_present;
static void sm2_present_hook(id self, SEL sel)
{
	static int said;
	if (said < 10) {
		said++;
		sm2_log("CAMetalDrawable %p present (direct)%s", self, pthread_main_np() ? " on the main thread" : "");
	}
	((void (*)(id, SEL))sm2_old_present)(self, sel);
}

static void sm2_render_scale(void)
{
	char path[160];
	snprintf(path, sizeof(path), "/var/local/mtl2-scale-%s", getprogname());
	if (FILE *f = fopen(path, "r")) {
		if (fscanf(f, "%lf", &sm2_scale) != 1)
			sm2_scale = 0;
		fclose(f);
	}
	Class layer = objc_getClass("CAMetalLayer");
	Method m = layer ? class_getInstanceMethod(layer, sel_registerName("setDrawableSize:")) : NULL;
	if (m)
		sm2_old_drawable = method_setImplementation(m, (IMP)sm2_drawable_hook);
	Class drawable = objc_getClass("CAMetalDrawable");
	Method mp = drawable ? class_getInstanceMethod(drawable, sel_registerName("present")) : NULL;
	if (mp)
		sm2_old_present = method_setImplementation(mp, (IMP)sm2_present_hook);
	Method mn2 = layer ? class_getInstanceMethod(layer, sel_registerName("nextDrawable")) : NULL;
	if (mn2)
		sm2_old_next = method_setImplementation(mn2, (IMP)sm2_next_hook);
	if (sm2_scale <= 0)
		return;
	Class screen = objc_getClass("UIScreen");
	Method ms = screen ? class_getInstanceMethod(screen, sel_registerName("scale")) : NULL;
	Method mn = screen ? class_getInstanceMethod(screen, sel_registerName("nativeScale")) : NULL;
	if (ms)
		sm2_old_scale = method_setImplementation(ms, (IMP)sm2_scale_hook);
	if (mn)
		sm2_old_native = method_setImplementation(mn, (IMP)sm2_native_hook);
	sm2_log("render scale: UIScreen scale/nativeScale capped at %.2f (%s)", sm2_scale, path);
}

@interface SweetMTL2Device : _MTLDevice
- (id)initWithAcceleratorPort:(mach_port_t)port;
@end

@implementation SweetMTL2Device
- (id)initWithAcceleratorPort:(mach_port_t)port
{
	/* this object is dropped for the frontend's device: initialised, so its -[_MTLDevice dealloc] has queues to release */
	if (!(self = [super init]))
		return nil;
	static id device;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		if (!listed()) {
			sm2_log("not listed (/var/local/mtl2-clients): no Metal device");
			return;
		}
		NSString *bundle = [[NSBundle bundleForClass:[SweetMTL2Device class]] bundlePath];
		NSString *turnip = [bundle stringByAppendingPathComponent:@"libvulkan_freedreno.dylib"];
		char cache[256];
		mkdir("/var/local/m2v-cache", 0777);
		chmod("/var/local/m2v-cache", 0777);
		snprintf(cache, sizeof(cache), "/var/local/m2v-cache/%s", getprogname());
		mkdir(cache, 0777);
		if (access(cache, W_OK) != 0) {
			/* a sandboxed process: its own caches directory */
			char dir[256];
			if (confstr(_CS_DARWIN_USER_CACHE_DIR, dir, sizeof(dir) - 8)) {
				snprintf(cache, sizeof(cache), "%sm2v", dir);
				mkdir(cache, 0700);
			}
		}
		sm2_render_scale();
		/* plain rows everywhere: no Apple framebuffer compression, no 10-bit deep framebuffer */
		setenv("CA_DISABLE_FRAMEBUFFER_COMPRESSION", "1", 1);
		CFPreferencesSetAppValue(CFSTR("CAEnableFramebufferCompression"), kCFBooleanFalse, kCFPreferencesCurrentApplication);
		CFPreferencesSetAppValue(CFSTR("CAEnableIOSurfaceCompression"), kCFBooleanFalse, kCFPreferencesCurrentApplication);
		CFPreferencesSetAppValue(CFSTR("CAEnableDeepFramebuffer"), kCFBooleanFalse, kCFPreferencesCurrentApplication);
		/* the runtime's VkPipeline makings count into the telemetry (V row) */
		setenv("METAL2VULKAN_LOG_PIPELINES", "1", 0);
		/* debugging: KEY=VALUE lines of /var/local/mtl2-env into this process's environment */
		if (FILE *ef = fopen("/var/local/mtl2-env", "r")) {
			char line[256];
			while (fgets(line, sizeof(line), ef)) {
				line[strcspn(line, "\r\n")] = 0;
				char *eq = strchr(line, '=');
				if (line[0] != '#' && eq) {
					*eq = 0;
					setenv(line, eq + 1, 1);
					sm2_log("env %s=%s", line, eq + 1);
				}
			}
			fclose(ef);
		}
		/*
		 * debugging: Turnip options for this process from /var/local/mtl2-tu-debug (TU_DEBUG), its log to
		 * /var/local/turnip-<proc>.log. 2026-12-13: /var/local/mtl2-tu-debug-<proc> wins when it exists (empty: no
		 * TU_DEBUG): the global sysmem, chosen for backboardd, kept Minecraft's 3D passes out of GMEM.
		 */
		{
			char opts[128] = { 0 }, own[160];
			snprintf(own, sizeof(own), "/var/local/mtl2-tu-debug-%s", getprogname());
			FILE *f = fopen(own, "r");
			if (f)
				sm2_log("Turnip options from %s", own);
			else
				f = fopen("/var/local/mtl2-tu-debug", "r");
			if (f) {
				if (fgets(opts, sizeof(opts), f))
					opts[strcspn(opts, "\r\n")] = 0;
				fclose(f);
			}
			if (opts[0]) {
				char path[128];
				snprintf(path, sizeof(path), "/var/local/turnip-%s.log", getprogname());
				setenv("TU_DEBUG", opts, 1);
				setenv("MESA_LOG_FILE", path, 1);
				sm2_log("TU_DEBUG=%s, log %s", opts, path);
			}
		}
		uint64_t registryID = 0;
		IORegistryEntryGetRegistryEntryID(port, &registryID);
		double t0 = CFAbsoluteTimeGetCurrent();
		@try {
			device = native_bridge_metal_open(turnip.UTF8String, cache, registryID, missing);
		} @catch (NSException *e) {
			sm2_log("device: exception %s", e.reason.UTF8String);
			device = nil;
		}
		sm2_log("device %s in %.0f ms (cache %s)%s%s", device ? [[device name] UTF8String] : "refused",
			(CFAbsoluteTimeGetCurrent() - t0) * 1000, cache, device ? "" : ": ", device ? "" : nmb_last_error());
		/*
		 * Extended-range (XR10) formats: the frontend withholds them so backboardd keeps an 8-bit framebuffer; other
		 * processes may render into them (AegirPoster's CAMetalLayer throws "unsupported extended range format" without).
		 */
		if (device && strcmp(getprogname(), "backboardd") != 0)
			class_replaceMethod(object_getClass(device), sel_registerName("supportsExtendedXR10Formats"),
					    imp_implementationWithBlock(^BOOL(id me) { (void)me; return YES; }), "B16@0:8");
		/* image bases, for symbolicating pstack samples (atos -o out/SweetMetal2.dSYM -l BASE ADDR) */
		Dl_info self = { 0 }, tu = { 0 };
		dladdr((void *)sm2_logs, &self);
		void *th = dlopen(turnip.UTF8String, RTLD_NOW | RTLD_NOLOAD);
		void *vk = th ? dlsym(th, "vk_icdGetInstanceProcAddr") : NULL;
		if (vk)
			dladdr(vk, &tu);
		sm2_log("images: SweetMetal2 %p, libvulkan_freedreno %p", self.dli_fbase, tu.dli_fbase);
		/*
		 * The frontend's counters every 10 s, into /var/local/mtl2.log (with /var/local/mtl2-telemetry): backboardd, and
		 * 2026-12-12 any process whose name is a word of that file (Minecraft's black screen).
		 */
		if (device)
			dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
				for (;;) {
					sleep(10);
					FILE *tf = fopen("/var/local/mtl2-telemetry", "r");
					if (!tf)
						continue;
					char want[512] = "";
					size_t got = fread(want, 1, sizeof(want) - 1, tf);
					fclose(tf);
					want[got] = 0;
					bool listed = !strcmp(getprogname(), "backboardd");
					for (char *w = strtok(want, " \t\n"); w && !listed; w = strtok(NULL, " \t\n"))
						listed = !strcmp(w, getprogname());
					if (!listed)
						continue;
					static char text[8192];
					native_bridge_metal_telemetry(text, sizeof(text));
					int fd = open("/var/local/mtl2.log", O_WRONLY | O_APPEND);
					if (fd >= 0) {
						dprintf(fd, "MTL2[%d %s]: telemetry\n%s", getpid(), getprogname(), text);
						close(fd);
					}
				}
			});
	});
	return device;
}
@end
