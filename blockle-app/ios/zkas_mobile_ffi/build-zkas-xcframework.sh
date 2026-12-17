#!/usr/bin/env bash
# Rebuild ZkasMobile.xcframework from the Rust crate (zkas-ios/rusty).
#
# DYNAMIC framework (not a static lib). A static .a vendored through CocoaPods
# was dead-stripped out of the Runner binary entirely — `nm Runner` showed zero
# `zkas_*` symbols — so DynamicLibrary.process() could never resolve them and
# addresses read "unavailable". A dynamic framework is embedded + linked by
# CocoaPods as a dylib dependency; its exported C symbols survive into the app
# and load via DynamicLibrary.open('ZkasMobile.framework/ZkasMobile').
set -euo pipefail

RUSTY="${ZKAS_RUSTY_DIR:-/Volumes/ExtremePro/zkas-ios/rusty}"
OUT="$(cd "$(dirname "$0")" && pwd)"
export PATH="$PATH:$HOME/.cargo/bin"
# thin-LTO emits bitcode Apple's linker can't read; strip removes exported C
# symbols the Dart FFI resolves at runtime.
export CARGO_PROFILE_RELEASE_LTO=false
export CARGO_PROFILE_RELEASE_STRIP=false

# `circuit` turns on the on-device Orchard (Halo 2) proving path — piece A, the
# shielded SEND. WITHOUT it the dylib ships NONE of the zkas_build_send /
# zkas_scanner_mark_spent / zkas_scanner_reclaim_* symbols and a shielded send is
# impossible. aarch64-apple-ios is native std+atomics, so multicore proving
# compiles there. The feature is passed to BOTH cbindgen (so the header declares
# the send API) and every cargo build below (so the symbols exist to link).
ZKAS_FEATURES="circuit"

INSTALL_NAME="@rpath/ZkasMobile.framework/ZkasMobile"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cd "$RUSTY"
(cd zkas-mobile-ffi && cbindgen --lang c --quiet -o include/zkas_mobile_ffi.h .)
# cbindgen 0.29 emits the circuit-gated send/reclaim decls regardless of feature
# flags, so the single header above already covers them; the dylib below is what
# must carry the symbols, hence --features on every cargo build.

# Build one ZkasMobile.framework for a given target triple + platform.
build_framework() {
  local triple="$1" platform="$2" destdir="$3"
  echo "[zkas] building $triple ($platform) [features: $ZKAS_FEATURES]"
  cargo build -p zkas-mobile-ffi --release --target "$triple" --features "$ZKAS_FEATURES"
  local dylib="$RUSTY/target/$triple/release/libzkas_mobile_ffi.dylib"

  local fw="$destdir/ZkasMobile.framework"
  mkdir -p "$fw/Headers"
  cp "$dylib" "$fw/ZkasMobile"
  install_name_tool -id "$INSTALL_NAME" "$fw/ZkasMobile"
  cp "$RUSTY/zkas-mobile-ffi/include/zkas_mobile_ffi.h" "$fw/Headers/"
  cat > "$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>ZkasMobile</string>
  <key>CFBundleIdentifier</key><string>org.blockle.ZkasMobile</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>ZkasMobile</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>16.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
</dict>
</plist>
PLIST
}

build_framework aarch64-apple-ios     iPhoneOS        "$WORK/device"
build_framework aarch64-apple-ios-sim iPhoneSimulator "$WORK/sim"

rm -rf "$OUT/ZkasMobile.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/device/ZkasMobile.framework" \
  -framework "$WORK/sim/ZkasMobile.framework" \
  -output "$OUT/ZkasMobile.xcframework"
cp "$RUSTY/zkas-mobile-ffi/include/zkas_mobile_ffi.h" "$OUT/"
echo "[zkas] dynamic xcframework ready at $OUT/ZkasMobile.xcframework"
