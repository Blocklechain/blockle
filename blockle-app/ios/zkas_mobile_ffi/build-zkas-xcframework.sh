#!/usr/bin/env bash
# Rebuild ZkasMobile.xcframework from the Rust crate (zkas-ios/rusty).
# The FFI staticlib must be built with LTO + strip OFF: thin-LTO emits LLVM
# bitcode objects Apple's linker can't consume, and strip removes the exported
# C symbols the Dart FFI resolves at runtime.
set -euo pipefail

RUSTY="${ZKAS_RUSTY_DIR:-/Volumes/ExtremePro/zkas-ios/rusty}"
OUT="$(cd "$(dirname "$0")" && pwd)"
export PATH="$PATH:$HOME/.cargo/bin"
export CARGO_PROFILE_RELEASE_LTO=false
export CARGO_PROFILE_RELEASE_STRIP=false

cd "$RUSTY"
for t in aarch64-apple-ios aarch64-apple-ios-sim; do
  echo "[zkas] building $t"
  cargo build -p zkas-mobile-ffi --release --target "$t"
done

cd "$RUSTY"
(cd zkas-mobile-ffi && cbindgen --lang c --quiet -o include/zkas_mobile_ffi.h .)

rm -rf "$OUT/ZkasMobile.xcframework"
xcodebuild -create-xcframework \
  -library "$RUSTY/target/aarch64-apple-ios/release/libzkas_mobile_ffi.a"     -headers "$RUSTY/zkas-mobile-ffi/include" \
  -library "$RUSTY/target/aarch64-apple-ios-sim/release/libzkas_mobile_ffi.a" -headers "$RUSTY/zkas-mobile-ffi/include" \
  -output "$OUT/ZkasMobile.xcframework"
cp "$RUSTY/zkas-mobile-ffi/include/zkas_mobile_ffi.h" "$OUT/"
echo "[zkas] xcframework ready at $OUT/ZkasMobile.xcframework"
