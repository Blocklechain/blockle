#
# zkas_mobile_ffi — the native ZKas shielded (Orchard / Halo 2) engine, linked
# into the Runner so the Dart FFI (lib/multichain/chains/zkas_ffi.dart) can
# resolve its symbols in-process via DynamicLibrary.process().
#
# The xcframework is a BUILD ARTIFACT produced by build-zkas-xcframework.sh
# (from the Rust crate at zkas-ios/rusty/zkas-mobile-ffi). It is not committed;
# CI/local builds regenerate it.
#
Pod::Spec.new do |s|
  s.name             = 'zkas_mobile_ffi'
  s.version          = '0.1.0'
  s.summary          = 'Native ZKas shielded (Orchard/Halo2) engine for the Blockle wallet'
  s.description      = 'On-device, non-custodial ZKas: address derivation, note scan, and Halo 2 spend proving. Rust static lib over kaspa-shielded-core.'
  s.homepage         = 'https://blockle.org'
  s.license          = { :type => 'ISC' }
  s.author           = { 'Alienbeing LLC' => 'dev@blockle.org' }
  s.source           = { :path => '.' }
  s.platform         = :ios, '16.0'
  s.vendored_frameworks = 'ZkasMobile.xcframework'

  # The FFI symbols are only referenced at RUNTIME (DynamicLibrary.process()),
  # so with static linkage the linker would dead-strip them. -force_load keeps
  # the whole archive's symbols in the app binary. CocoaPods stages the active
  # slice at ${PODS_XCFRAMEWORKS_BUILD_DIR}/zkas_mobile_ffi/libzkas_mobile_ffi.a.
  _force = '-force_load "${PODS_XCFRAMEWORKS_BUILD_DIR}/zkas_mobile_ffi/libzkas_mobile_ffi.a"'
  s.user_target_xcconfig = { 'OTHER_LDFLAGS' => _force }
  s.pod_target_xcconfig  = { 'DEFINES_MODULE' => 'YES' }
end
