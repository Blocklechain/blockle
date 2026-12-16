#!/usr/bin/env bash
# Build libzkas_mobile_ffi.so (the ZKas shielded + Kaspa native engine) for every
# Android ABI and drop it into android/app/src/main/jniLibs/<abi>/, where Gradle
# bundles it into the APK/AAB automatically. The Dart FFI loads it by name
# (DynamicLibrary.open('libzkas_mobile_ffi.so')) — see lib/multichain/chains/zkas_ffi.dart.
#
# Needs: rustup Android targets + cargo-ndk + an Android NDK. The Rust source
# lives outside this repo (ZKAS_RUSTY_DIR); CI publishes the iOS xcframework as a
# release asset, and this is its Android counterpart.
set -euo pipefail

RUSTY="${ZKAS_RUSTY_DIR:-/Volumes/ExtremePro/zkas-ios/rusty}"
OUT="$(cd "$(dirname "$0")" && pwd)/app/src/main/jniLibs"

# Locate the NDK: ANDROID_NDK_HOME wins, else newest under the brew SDK or ~/Library.
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  for root in /opt/homebrew/share/android-commandlinetools "$HOME/Library/Android/sdk"; do
    cand="$(ls -d "$root"/ndk/*/ 2>/dev/null | sort -V | tail -1 || true)"
    [ -n "$cand" ] && { export ANDROID_NDK_HOME="${cand%/}"; break; }
  done
fi
[ -n "${ANDROID_NDK_HOME:-}" ] || { echo "ERROR: no Android NDK found; set ANDROID_NDK_HOME"; exit 1; }
echo "[zkas-android] NDK: $ANDROID_NDK_HOME"
echo "[zkas-android] out: $OUT"

mkdir -p "$OUT"
cd "$RUSTY"
# cargo-ndk writes jniLibs/<abi>/libzkas_mobile_ffi.so for each -t target.
# NOTE: x86_64 (the emulator ABI) is intentionally omitted — kaspa-hashes'
# asm build.rs panics "Unsupported OS" for x86_64-linux-android. arm64-v8a +
# armeabi-v7a cover every real Android phone; add x86_64 only if an upstream
# fix lands and you need the emulator.
cargo ndk \
  -t arm64-v8a -t armeabi-v7a \
  -o "$OUT" \
  build --release -p zkas-mobile-ffi

echo "[zkas-android] built:"
find "$OUT" -name 'libzkas_mobile_ffi.so' -exec ls -la {} \;
