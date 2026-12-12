#!/bin/sh
# Build the ios-sweet userland helpers for the iOS 16 root (arm64, A11: no
# arm64e), ad-hoc signed: the kernel makes signed binaries on the root
# volume platform binaries (patch 0035), so no other signature is needed.
#
#   userland/build.sh            -> userland/out/ (autorun, GPU tests, backboardd wrapper)
set -e
cd "$(dirname "$0")"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC="xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=16.0 -isysroot $SDK -O2 -Wall -Wextra"
mkdir -p out
build() { # OUT SRC... [-- extra flags]
	out=$1; shift
	$CC -o "out/$out" "$@"
	codesign -f -s - "out/$out"
	echo "out/$out"
}
build sweet-autorun autorun/sweet-autorun.c
build redwood-gpu-test gputest/redwood-gpu-test.c -framework IOKit -framework CoreFoundation
build sweet-bbd bbd/sweet-bbd.c
build libsweet-bbd.dylib bbd/bbd-insert.c -dynamiclib -install_name /usr/lib/libsweet-bbd.dylib -framework IOSurface -Wl,-not_for_dyld_shared_cache \
	-framework IOKit -framework CoreFoundation
build libsweet-insert-test.dylib dyldtest/insert-test.c -dynamiclib -install_name /private/var/tmp/libsweet-insert-test.dylib
# removable system apps: runs SystemAppMigrator; signed again with the entitlements it needs
build sweet-sysapps sysapps/sweet-sysapps.m -fobjc-arc -framework Foundation
codesign -f -s - --entitlements sysapps/entitlements.plist out/sweet-sysapps
build sweet-fs fsutil/sweet-fs.c -framework CoreFoundation
build hfsgrow fsutil/hfsgrow.c
build sweet-lpm jb/sweet-lpm.c  # Low Power Mode -> kern.sweet_lowpower (job com.sweet.lpm, xnu 0183)
# OpenGL ES test (glprobe -n: no Metal device first) and an app's App Store receipt refresh answered as cancelled
# (skquiet), both from Project Relish (MIT); ANGLE itself: gpu/angle/build.sh
build glprobe jb/glprobe.m -fobjc-arc -framework Foundation -framework Metal -framework OpenGLES -framework IOKit -Wno-deprecated-declarations
build libsweet-skquiet.dylib jb/skquiet.m -fobjc-arc -dynamiclib -install_name /usr/lib/libsweet-skquiet.dylib -framework Foundation -Wl,-not_for_dyld_shared_cache
build kmsg jb/kmsg.c        # kernel message buffer over SSH (/var/local/kmsg [PATTERN])
# Wi-Fi: ios-flame's wland (userland/wland/README.md): modem + WLFW + WCN3990 radio from userland over /dev/pmem
(cd wland && $CC -Wno-unused-parameter -o ../out/wland wland.c smem.c pmem.c glink.c link.c qmi.c rmtfs.c pdmapper.c \
	tftp.c scm.c wlfw.c radio.c ipnet.c bridge.c gnss.c) && codesign -f -s - out/wland && echo out/wland
# from ios-flame (userland/flame/README.md): LaunchServices registration, unified log stream
build lsreg flame/lsreg.m -fobjc-arc -framework Foundation -framework MobileCoreServices
codesign -f -s - --entitlements flame/lsreg-ents.plist out/lsreg
build oslog flame/oslog.m -fobjc-arc -framework Foundation
codesign -f -s - --entitlements flame/oslog-ents.plist out/oslog
build netsvc flame/netsvc.m -fobjc-arc -framework Foundation -framework SystemConfiguration
codesign -f -s - --entitlements flame/netsvc-ents.plist out/netsvc
build nettest flame/nettest.m -fobjc-arc -framework Foundation
# a network service for en0 (preferences.plist from before 0139 has none)
build wifisvc wifisvc/wifisvc.c -framework CoreFoundation -framework SystemConfiguration
codesign -f -s - --entitlements wifisvc/entitlements.plist out/wifisvc
# G3: needs userland/mesa/mk-mesa.sh first (libOSMesa.8.dylib + headers)
MESA=mesa/build
if [ -f $MESA/out/libOSMesa.8.dylib ]; then
	# libOSMesa is @rpath/...: next to the test, or in /usr/lib for libsweet-gl
	build osmesa-triangle gputest/osmesa-triangle.c -I$MESA/mesa-25.0.7/include $MESA/out/libOSMesa.8.dylib \
		-Wl,-rpath,@executable_path
	cp $MESA/out/libOSMesa.8.dylib out/
	# G4: EAGLContext on Mesa for backboardd (eagl.c: HackiOS via topaz, MIT)
	python3 gpu/mkeagl.py gpu/eagl_slots.txt $MESA/out/gl.xml $MESA/out/exported-gl.txt gpu/eagl.c > out/eagl_gen.h
	build libsweet-gl.dylib gpu/eagl.c gpu/gl_osmesa.c -dynamiclib -install_name /usr/lib/libsweet-gl.dylib \
		-Iout -Igpu -I$MESA/mesa-25.0.7/include $MESA/out/libOSMesa.8.dylib -Wl,-rpath,/usr/lib \
		-Wl,-not_for_dyld_shared_cache -Wno-unused-but-set-variable \
		-framework OpenGLES -framework IOKit -framework IOSurface -framework CoreFoundation -lobjc
else
	echo "skipped osmesa-triangle: run userland/mesa/mk-mesa.sh"
fi
# GPS: the modem's GNSS fixes (wland gnss.c -> /var/local/gnss.fix) into locationd's simulation interface
build sweet-gnssfeed jb/sweet-gnssfeed.m -fobjc-arc -framework Foundation -framework CoreLocation
codesign -f -s - --entitlements jb/simloc-ents.plist out/sweet-gnssfeed
