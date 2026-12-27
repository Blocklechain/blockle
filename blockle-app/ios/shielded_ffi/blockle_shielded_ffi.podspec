#
# blockle_shielded_ffi — the native shielded-BLOCK engine (ML-KEM-768 / FIPS 203
# addresses, note scan, on-device STARK spend proofs), shipped as a DYNAMIC
# framework and embedded in the app so the Dart FFI
# (lib/multichain/chains/shielded_ffi.dart) can load it via
# DynamicLibrary.open('BlockleShielded.framework/BlockleShielded') (or, since it
# is a linked dynamic framework, straight from the process image).
#
# Dynamic, not static, for the reason zkas learned the hard way: a static .a
# gets dead-stripped out of Runner (nm shows zero symbols). A dynamic framework
# is linked as a dylib dependency and embedded + code-signed by CocoaPods; its
# exported C symbols always reach the running app.
#
# The xcframework is a BUILD ARTIFACT produced by build-shielded-xcframework.sh
# from the in-repo Rust crate (chain/crates/shielded-ffi). It is not committed;
# CI/local builds regenerate it.
#
Pod::Spec.new do |s|
  s.name             = 'blockle_shielded_ffi'
  s.version          = '0.1.0'
  s.summary          = 'Native shielded-BLOCK engine for the Blockle wallet'
  s.description      = 'On-device, non-custodial shielded BLOCK: ML-KEM-768 address derivation, note scan, and STARK spend proving. Rust dynamic framework over blockle-shielded-wallet.'
  s.homepage         = 'https://blockle.org'
  s.license          = { :type => 'MIT OR Apache-2.0' }
  s.author           = { 'Alienbeing LLC' => 'dev@blockle.org' }
  s.source           = { :path => '.' }
  s.platform         = :ios, '16.0'
  s.vendored_frameworks = 'BlockleShielded.xcframework'
  s.pod_target_xcconfig  = { 'DEFINES_MODULE' => 'YES' }
end
