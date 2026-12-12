#!/bin/sh
# OpenGL ES for apps on ANGLE (OpenGL ES 1 / 2 / 3 on Vulkan, straight to Turnip; no Metal, no Apple GL-on-Metal).
# From Project Relish / coreycusick/ios-guacamole (2026-11-27, MIT): eagl.c, gl_angle.c, glapp.c, nullal.c,
# mkeagl.py, redwood_gl.h are their files (eagl.c is newer than ../eagl.c, which backboardd's Mesa library keeps).
# Everything installs under /usr/lib/angle/, so backboardd's /usr/lib/libsweet-gl.dylib (Mesa) is not touched:
#   /usr/lib/angle/libGLESv2.dylib, libEGL.dylib      ANGLE (../../../../angle-work, docs/guacamole.md "Games")
#   /usr/lib/angle/libsweet-gl.dylib                  EAGLContext on ANGLE (eagl.c + gl_angle.c)
#   /usr/lib/angle/libsweet-glapp.dylib               the app's gl* calls into it, silent OpenAL (glapp.c, nullal.c)
# An app gets it through tools/angle-app.sh (an LC_LOAD_DYLIB of libsweet-glapp.dylib).
#   ANGLE_OUT  ANGLE's out dir (default ../../../../angle-work/angle/out/ios)
#   ANGLE_SRC  ANGLE's checkout (gl.xml from its third_party/OpenGL-Registry)
set -e
cd "$(dirname "$0")"
ANGLE_SRC=${ANGLE_SRC:-../../../../angle-work/angle}
ANGLE_OUT=${ANGLE_OUT:-$ANGLE_SRC/out/ios}
GLXML=${ANGLE_GLXML:-$ANGLE_SRC/third_party/OpenGL-Registry/src/xml/gl.xml}
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC="xcrun --sdk iphoneos clang -arch arm64 -mios-version-min=16.0 -isysroot $SDK -O2 -Wall -Wextra"
O=../../out/angle
mkdir -p $O

for lib in libEGL libGLESv2; do
	src=$ANGLE_OUT/$lib.dylib
	[ -f "$src" ] || src=$ANGLE_OUT/$lib.framework/$lib
	cp "$src" $O/$lib.dylib
	chmod u+w $O/$lib.dylib
	install_name_tool -id /usr/lib/angle/$lib.dylib $O/$lib.dylib
done
old=$(otool -L $O/libEGL.dylib | awk '/libGLESv2/ {print $1; exit}')
[ -z "$old" ] || install_name_tool -change "$old" /usr/lib/angle/libGLESv2.dylib $O/libEGL.dylib
codesign -f -s - $O/libEGL.dylib $O/libGLESv2.dylib

grep -o '_gl[A-Za-z0-9_]*' "$SDK/System/Library/Frameworks/OpenGLES.framework/OpenGLES.tbd" | sed 's/^_//' | sort -u \
	> $O/opengles-exports.txt
nm -gU $O/libGLESv2.dylib | awk '$3 ~ /^_gl/ {print substr($3, 2)}' | sort -u > $O/exported-gl.txt
python3 mkeagl.py eagl_slots.txt "$GLXML" $O/exported-gl.txt eagl.c $O/opengles-exports.txt > $O/eagl_gen.h

$CC -o $O/libsweet-gl.dylib eagl.c gl_angle.c -dynamiclib -install_name /usr/lib/angle/libsweet-gl.dylib \
	-I$O -I. $O/libGLESv2.dylib -Wl,-not_for_dyld_shared_cache -Wno-unused-but-set-variable \
	-framework OpenGLES -framework IOKit -framework IOSurface -framework CoreFoundation -lobjc
codesign -f -s - $O/libsweet-gl.dylib
$CC -o $O/libsweet-glapp.dylib glapp.c nullal.c -dynamiclib -install_name /usr/lib/angle/libsweet-glapp.dylib \
	-I$O $O/libsweet-gl.dylib -Wl,-not_for_dyld_shared_cache -Wno-unused-function -Wno-unused-parameter \
	-framework OpenGLES -framework OpenAL -Wl,-U,_sweet_gl_current_table -Wno-deprecated-declarations
codesign -f -s - $O/libsweet-glapp.dylib
ls -la $O/*.dylib
