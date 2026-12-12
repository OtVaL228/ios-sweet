#!/bin/sh
# ios-sweet (guacamole): build-m4.sh for iOS 16 arm64 (our apps and SweetMetal2 are arm64, no PAC): relish-metal with
# Rust's prebuilt aarch64-apple-ios std, then Mesa (release) + relish-metalbench + librelish_nmb.dylib, no pac-rewrite.
set -e
here=$(cd "$(dirname "$0")" && pwd); top=$(dirname "$here")
B=$top/build/relish-gpu; OUT=$here/out; mkdir -p "$OUT/m4" "$B"
export PATH=/opt/homebrew/opt/rustup/bin:$PATH
xcrun -sdk iphoneos metal -c "$here/tools/m3/kernels.metal" -o "$OUT/m4/kernels.air"
IPHONEOS_DEPLOYMENT_TARGET=16.0 CARGO_TARGET_AARCH64_APPLE_IOS_RUSTFLAGS="-C target-cpu=cortex-a76" \
	cargo +1.98.0 build --release --manifest-path "$here/metal/Cargo.toml" --target aarch64-apple-ios --target-dir "$B/metal-target-ios"
cp "$B/metal-target-ios/aarch64-apple-ios/release/librelish_metal.a" "$OUT/librelish_metal.a"
/opt/homebrew/opt/llvm/bin/llvm-objcopy --redefine-sym=_pthread_create=_rl_pac_pthread_create --redefine-sym=__tlv_atexit=_rl_pac_tlv_atexit \
	--redefine-sym=_atexit=_rl_pac_atexit --redefine-sym=___cxa_atexit=_rl_pac_cxa_atexit \
	--redefine-sym=__dyld_register_func_for_add_image=_rl_pac_dyld_register_func_for_add_image \
	--redefine-sym=__Unwind_Backtrace=_rl_pac_Unwind_Backtrace "$OUT/librelish_metal.a" "$OUT/librelish_metal_pac.a"
RELEASE=1 TARGETS="relish-metalbench librelish_nmb.dylib" sh "$here/build-m2.sh"
codesign -f -s - "$OUT/librelish_nmb.dylib"
nm -gU "$OUT/librelish_nmb.dylib" | grep -c " _nmb_" | sed 's/^/librelish_nmb.dylib: exported nmb_ entry points: /'
