#
# zkas_mobile_ffi — the native ZKas shielded (Orchard / Halo 2) engine, shipped
# as a DYNAMIC framework and embedded in the app so the Dart FFI
# (lib/multichain/chains/zkas_ffi.dart) can load it via
# DynamicLibrary.open('ZkasMobile.framework/ZkasMobile').
#
# It used to be a static .a. CocoaPods vendored it but the linker dead-stripped
# every object out of the Runner binary (nm Runner showed zero zkas_* symbols),
# so DynamicLibrary.process() never resolved them and addresses read
# "unavailable". A dynamic framework is linked as a dylib dependency and
# embedded + code-signed by CocoaPods; its exported C symbols always reach the
# running app. No -u/-force_load tricks needed.
#
# The xcframework is a BUILD ARTIFACT produced by build-zkas-xcframework.sh
# (from the Rust crate at zkas-ios/rusty/zkas-mobile-ffi). It is not committed;
# CI/local builds regenerate it.
#
Pod::Spec.new do |s|
  s.name             = 'zkas_mobile_ffi'
  s.version          = '0.1.0'
  s.summary          = 'Native ZKas shielded (Orchard/Halo2) engine for the Blockle wallet'
  s.description      = 'On-device, non-custodial ZKas: address derivation, note scan, and Halo 2 spend proving. Rust dynamic framework over kaspa-shielded-core.'
  s.homepage         = 'https://blockle.org'
  s.license          = { :type => 'ISC' }
  s.author           = { 'Alienbeing LLC' => 'dev@blockle.org' }
  s.source           = { :path => '.' }
  s.platform         = :ios, '16.0'
  s.vendored_frameworks = 'ZkasMobile.xcframework'
  s.pod_target_xcconfig  = { 'DEFINES_MODULE' => 'YES' }
end
