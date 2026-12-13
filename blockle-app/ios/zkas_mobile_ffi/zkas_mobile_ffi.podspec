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
  # so with static linkage the linker would dead-strip them. CocoaPods already
  # links the archive (-l"zkas_mobile_ffi"); we keep the exported symbols by
  # marking each as a required (undefined) symbol with -u. This avoids the
  # -force_load-on-the-extracted-slice approach, which Xcode rejected as an
  # undeclared build input ("Build input file cannot be found ...
  # XCFrameworkIntermediates/zkas_mobile_ffi/libzkas_mobile_ffi.a").
  _keep = [
    '-Wl,-u,_zkas_address_from_seed',
    '-Wl,-u,_zkas_address_from_root_seed',
    '-Wl,-u,_zkas_kaspa_address_from_root_seed',
    '-Wl,-u,_zkas_string_free',
    # On-device balance scanner (resolved at runtime via DynamicLibrary.process).
    '-Wl,-u,_zkas_scanner_new_from_root',
    '-Wl,-u,_zkas_scanner_ingest_segment',
    '-Wl,-u,_zkas_scanner_ingest_page',
    '-Wl,-u,_zkas_scanner_balance',
    '-Wl,-u,_zkas_scanner_free',
  ].join(' ')
  s.user_target_xcconfig = { 'OTHER_LDFLAGS' => _keep }
  s.pod_target_xcconfig  = { 'DEFINES_MODULE' => 'YES' }
end
