#!/bin/bash
# OpenGL ES on ANGLE for one app (2026-11-27): add $GLAPP (userland/gpu: eagl.c + gl_angle.c,
# ANGLE on Vulkan / Turnip) to the app's executable on the phone, re-signed ad hoc with the executable's own
# entitlements. The original stays as EXECUTABLE.pre-angle next to it. Run on the Mac.
# guacamole (ios-sweet): the libraries are in /usr/lib/angle/ (userland/gpu/angle/build.sh), the phone is
# root@$PHONE with ~/.ssh/ios_sweet_ed25519 (PHONE defaults to 192.168.0.93). From Project Relish (MIT).
#   tools/angle-app.sh /Applications/Name.app            add ANGLE
#   tools/angle-app.sh /Applications/Name.app --undo     put the original back
#   EXTRA_DYLIBS="/usr/lib/libX.dylib ..." tools/angle-app.sh ...   also load these (e.g. libsweet-skquiet.dylib)
#   ENTS=ents.plist tools/angle-app.sh ...                sign with these entitlements instead (an app installed without
#                                                         its IPA's, e.g. iCloud: CloudKit traps in CKContainer)
# ios-sweet, MIT.
set -euo pipefail
PHONE=${PHONE:-192.168.0.93}
guac() { ssh -i ~/.ssh/ios_sweet_ed25519 -o BatchMode=yes "root@$PHONE" "$@"; }
GLAPP=/usr/lib/angle/libsweet-glapp.dylib
APP=${1:?usage: angle-app.sh /Applications/Name.app [--undo]}
TOOLS=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d /tmp/angle-app.XXXXXX)
trap 'rm -rf "$W"' EXIT

guac "cat \"$APP/Info.plist\"" > "$W/Info.plist"
EXE=$(plutil -extract CFBundleExecutable raw "$W/Info.plist")
echo "app $APP, executable $EXE"

if [ "${2:-}" = "--undo" ]; then
	guac "cd \"$APP\" && [ -f \"$EXE.pre-angle\" ] && mv \"$EXE.pre-angle\" \"$EXE\" && echo restored"
	exit 0
fi

# start from the original if ANGLE was added before
guac "cd \"$APP\" && if [ -f \"$EXE.pre-angle\" ]; then cat \"$EXE.pre-angle\"; else cat \"$EXE\"; fi" > "$W/$EXE"
if [ -n "${ENTS:-}" ]; then cp "$ENTS" "$W/ents.plist"; else codesign -d --entitlements :- "$W/$EXE" > "$W/ents.plist" 2>/dev/null || true; fi
python3 "$TOOLS/insert-dylib.py" "$W/$EXE" "$GLAPP" --make-room
for extra in ${EXTRA_DYLIBS:-}; do python3 "$TOOLS/insert-dylib.py" "$W/$EXE" "$extra"; done
if [ -s "$W/ents.plist" ]; then
	codesign -f -s - --entitlements "$W/ents.plist" "$W/$EXE"
else
	codesign -f -s - "$W/$EXE"
fi
guac "cat > \"$APP/$EXE.new\"" < "$W/$EXE"
guac "cd \"$APP\" && { [ -f \"$EXE.pre-angle\" ] || cp -p \"$EXE\" \"$EXE.pre-angle\"; } && mv \"$EXE.new\" \"$EXE\" && chmod 755 \"$EXE\" && ls -l \"$EXE\" \"$EXE.pre-angle\""
echo "done: open the app; undo with: tools/angle-app.sh \"$APP\" --undo"
