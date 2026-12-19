#!/usr/bin/env bash
# Build libblockle_shielded_ffi.so (the mobile shielded-BLOCK engine: ML-KEM-768
# addresses, note scan, on-device STARK spend proofs) for every Android ABI and
# drop it into android/app/src/main/jniLibs/<abi>/, where Gradle bundles it into
# the APK/AAB automatically. The Dart FFI loads it by name
# (DynamicLibrary.open('libblockle_shielded_ffi.so')) — see
# lib/multichain/chains/shielded_ffi.dart.
#
# Unlike zkas, the Rust source is IN THIS REPO (chain/crates/shielded-ffi), so
# this builds the workspace crate directly — no external checkout. Needs:
# rustup Android targets + cargo-ndk + an Android NDK.
set -euo pipefail

CHAIN="$(cd "$(dirname "$0")/../../chain" && pwd)"
OUT="$(cd "$(dirname "$0")" && pwd)/app/src/main/jniLibs"
export PATH="$PATH:$HOME/.cargo/bin"

# Locate the NDK: ANDROID_NDK_HOME wins, else newest under the brew SDK or ~/Library.
if [ -z "${ANDROID_NDK_HOME:-}" ]; then
  for root in /opt/homebrew/share/android-commandlinetools "$HOME/Library/Android/sdk"; do
    cand="$(ls -d "$root"/ndk/*/ 2>/dev/null | sort -V | tail -1 || true)"
    [ -n "$cand" ] && { export ANDROID_NDK_HOME="${cand%/}"; break; }
  done
fi
[ -n "${ANDROID_NDK_HOME:-}" ] || { echo "ERROR: no Android NDK found; set ANDROID_NDK_HOME"; exit 1; }
echo "[shielded-android] NDK:  $ANDROID_NDK_HOME"
echo "[shielded-android] out:  $OUT"
echo "[shielded-android] crate: $CHAIN/crates/shielded-ffi"

mkdir -p "$OUT"
cd "$CHAIN"

# blake3 (via blockle-core) compiles C SIMD through cc; the NDK clang handles it.
# arm64-v8a + armeabi-v7a cover every real Android phone. x86_64 (emulator) is
# omitted to match the zkas engine's ABI set; add it only if you need the
# emulator and it builds clean. The STARK prover (winterfell) and ML-KEM
# (fips203) are pure Rust, so both ABIs carry the full send+scan surface.
echo "[shielded-android] arm64-v8a"
cargo ndk -t arm64-v8a   -o "$OUT" build --release -p blockle-shielded-ffi
echo "[shielded-android] armeabi-v7a"
cargo ndk -t armeabi-v7a -o "$OUT" build --release -p blockle-shielded-ffi

echo "[shielded-android] built:"
find "$OUT" -name 'libblockle_shielded_ffi.so' -exec ls -la {} \;
NM="$(ls "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin/llvm-nm 2>/dev/null | head -1)"
echo "[shielded-android] arm64-v8a exported symbols:"
"$NM" -D "$OUT/arm64-v8a/libblockle_shielded_ffi.so" 2>/dev/null | grep "blockle_shielded_" || true
