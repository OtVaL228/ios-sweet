#!/bin/sh
# Build SweetMetal2.bundle (metal2vulkan + Turnip) for iOS 16 arm64 into phone/metal2/out, signed ad hoc.
#   userland/metal2/build.sh        (first: tools/build-turnip-ios.sh, tools/build-m2v-bridge.sh)
# Also m2vtest (the bridge's self-test). From ios-flame phone/metal2 (MIT).
set -e
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
W=${METAL_WORK:-$(dirname "$ROOT")/metal-work}
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC="xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=16.0 -isysroot $SDK"
BRIDGE=$W/m2v-bridge/ios/libnative_metal_bridge.a
TURNIP=$W/turnip/build-ios/src/freedreno/vulkan/libvulkan_freedreno.dylib
B=out/SweetMetal2.bundle
# the rotated framebuffer's turning shader, precompiled (needs Xcode's Metal Toolchain: xcodebuild -downloadComponent
# MetalToolchain); rotate_metallib.h is kept in git, so a build without the toolchain uses the last one
if xcrun -sdk iphoneos -f metal >/dev/null 2>&1; then
	xcrun -sdk iphoneos metal -std=ios-metal2.4 -mios-version-min=16.0 -c rotate.metal -o out/rotate.air &&
	xcrun -sdk iphoneos metallib out/rotate.air -o out/rotate.metallib &&
	{ echo "/* generated from rotate.metal (xcrun metal / metallib, see build.sh) */"; xxd -i -n kRotationMetallib out/rotate.metallib; } > rotate_metallib.h
	# the YCbCr -> RGB pass for drivers without YCbCr textures (relish-metal), the same way
	xcrun -sdk iphoneos metal -std=ios-metal2.4 -mios-version-min=16.0 -c ycbcr.metal -o out/ycbcr.air &&
	xcrun -sdk iphoneos metallib out/ycbcr.air -o out/ycbcr.metallib &&
	{ echo "/* generated from ycbcr.metal (xcrun metal / metallib, see build.sh) */"; xxd -i -n kYCbCrMetallib out/ycbcr.metallib; } > ycbcr_metallib.h
	# render targets staged off their surfaces' rows: the copy back (stagecopy.metal)
	xcrun -sdk iphoneos metal -std=ios-metal2.4 -mios-version-min=16.0 -c stagecopy.metal -o out/stagecopy.air &&
	xcrun -sdk iphoneos metallib out/stagecopy.air -o out/stagecopy.metallib &&
	{ echo "/* generated from stagecopy.metal (xcrun metal / metallib, see build.sh) */"; xxd -i -n kStageCopyMetallib out/stagecopy.metallib; } > stagecopy_metallib.h
fi
rm -rf "$B" && mkdir -p "$B"
# RELISH_GPU=../metal-work/relish-gpu (docs/native-metal.md, step 4): each process chooses relish-metal
# (librelish_nmb.dylib in the bundle, Mesa gallium freedreno) or this bridge, by RELISH_METAL=1/0 or
# /var/local/relish-metal-clients; the bridge's nmb_* are renamed m2v_nmb_* under the dispatch (mknmbdispatch.py)
LINKBRIDGE=$BRIDGE
if [ -n "$RELISH_GPU" ]; then
	mkdir -p out/relish
	python3 mknmbdispatch.py "$RELISH_GPU" bridge/NativeMetalObjects.h out/relish/nmb_dispatch.c out/relish/m2v.syms
	$CC -O2 -std=c11 -I. -Wno-unused-function -c out/relish/nmb_dispatch.c -o out/relish/nmb_dispatch.o
	/opt/homebrew/opt/llvm/bin/llvm-objcopy --redefine-syms=out/relish/m2v.syms "$BRIDGE" out/relish/libbridge_m2v.a
	LINKBRIDGE="out/relish/nmb_dispatch.o out/relish/libbridge_m2v.a"
fi
$CC -x objective-c++ -std=c++17 -fobjc-arc -O2 -g -Wall -Wno-deprecated-declarations -Wno-unused-function -bundle \
	-o "$B/SweetMetal2" SweetMetal2.mm NativeBridgeMetalFrontend.mm -x none $LINKBRIDGE -Wl,-dead_strip -lc++ \
	-framework Foundation -framework Metal -framework IOSurface -framework IOKit -framework CoreFoundation 2>&1 |
	grep -v "was built for newer 'iOS' version" || true
[ -f "$B/SweetMetal2" ] || exit 1
rm -rf out/SweetMetal2.dSYM; mv "$B/SweetMetal2.dSYM" out/ 2>/dev/null || dsymutil "$B/SweetMetal2" -o out/SweetMetal2.dSYM 2>/dev/null || true
strip -x "$B/SweetMetal2"
cp Info.plist "$B/Info.plist"
cp "$TURNIP" "$B/libvulkan_freedreno.dylib"
if [ -n "$RELISH_GPU" ]; then
	cp "$RELISH_GPU/out/librelish_nmb.dylib" "$B/librelish_nmb.dylib"
	codesign -f -s - "$B/librelish_nmb.dylib" 2>/dev/null
fi
strip -x "$B/libvulkan_freedreno.dylib"
codesign -f -s - "$B/libvulkan_freedreno.dylib" 2>/dev/null
codesign -f -s - "$B" 2>/dev/null
$CC -O2 -Wall -o out/m2vtest m2vtest.c "$BRIDGE" -Wl,-dead_strip 2>&1 | grep -v "was built for newer" || true
strip -x out/m2vtest && codesign -f -s - out/m2vtest 2>/dev/null
nm -m "$B/SweetMetal2" | grep "weak external" | grep -v "dynamically looked up" || true
ls -la "$B"
