#!/usr/bin/env bash
# Build BlockleShielded.xcframework from the in-repo Rust crate
# (chain/crates/shielded-ffi) — the mobile shielded-BLOCK engine: ML-KEM-768
# addresses, note scan, on-device STARK spend proofs.
#
# DYNAMIC framework (not a static lib), for the same reason zkas learned the
# hard way: a static .a vendored through CocoaPods gets dead-stripped out of the
# Runner binary (nm shows zero symbols) so DynamicLibrary could never resolve
# them. A dynamic framework is embedded + linked as a dylib dependency; its
# exported C symbols survive into the app and load via
# DynamicLibrary.open('BlockleShielded.framework/BlockleShielded').
#
# Unlike zkas (external repo, published as a release asset), this crate is in
# this repo, so CI can run this script directly in the iOS build job.
set -euo pipefail

CHAIN="$(cd "$(dirname "$0")/../../../chain" && pwd)"
OUT="$(cd "$(dirname "$0")" && pwd)"
export PATH="$PATH:$HOME/.cargo/bin"
# thin-LTO emits bitcode Apple's linker can't read; strip removes the exported
# C symbols the Dart FFI resolves at runtime. Keep both off.
export CARGO_PROFILE_RELEASE_LTO=false
export CARGO_PROFILE_RELEASE_STRIP=false

INSTALL_NAME="@rpath/BlockleShielded.framework/BlockleShielded"
HDR="$CHAIN/crates/shielded-ffi/include/blockle_shielded_ffi.h"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cd "$CHAIN"

# Build one BlockleShielded.framework for a target triple + platform.
build_framework() {
  local triple="$1" platform="$2" destdir="$3"
  echo "[shielded-ios] building $triple ($platform)"
  # The crate's Cargo.toml lists cdylib in crate-type, so a plain build emits the
  # .dylib (alongside the .a/.rlib we ignore) — no --crate-type override needed.
  cargo build -p blockle-shielded-ffi --release --target "$triple"
  local dylib="$CHAIN/target/$triple/release/libblockle_shielded_ffi.dylib"

  local fw="$destdir/BlockleShielded.framework"
  mkdir -p "$fw/Headers"
  cp "$dylib" "$fw/BlockleShielded"
  install_name_tool -id "$INSTALL_NAME" "$fw/BlockleShielded"
  cp "$HDR" "$fw/Headers/"
  cat > "$fw/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>BlockleShielded</string>
  <key>CFBundleIdentifier</key><string>org.blockle.BlockleShielded</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>BlockleShielded</string>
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

rm -rf "$OUT/BlockleShielded.xcframework"
xcodebuild -create-xcframework \
  -framework "$WORK/device/BlockleShielded.framework" \
  -framework "$WORK/sim/BlockleShielded.framework" \
  -output "$OUT/BlockleShielded.xcframework"
cp "$HDR" "$OUT/"
echo "[shielded-ios] dynamic xcframework ready at $OUT/BlockleShielded.xcframework"
