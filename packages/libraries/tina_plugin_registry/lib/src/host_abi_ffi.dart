/// The native-assets platform key for the host, from `dart:ffi`'s [Abi] —
/// the VM side of a conditional import. `dart:ffi` is not available on
/// wasm, and the TUI component (`bin/tui.dart`) reaches `build.dart`
/// through the build contribution, so the key is resolved behind
/// `import 'host_abi_none.dart' if (dart.library.ffi) 'host_abi_ffi.dart'`
/// there and in the umbrella library.
library;

import 'dart:ffi' show Abi;

import 'build_flow.dart' show PluginBuildException;

/// The native-assets PLATFORM KEY for [abi] — the OS vocabulary the
/// manifest and the Dart tooling key on: `macos_arm64`, never `darwin_*`
/// (that vocabulary belongs to the precompiled .dylib FILE names, the
/// same split the host service's `bindgen_asset_name` makes). Pure so
/// tests can pin the mapping without a Mac.
String nativeAssetsPlatformKey(Abi abi) {
  switch (abi) {
    case Abi.linuxX64:
      return 'linux_x64';
    case Abi.linuxArm64:
      return 'linux_arm64';
    case Abi.macosArm64:
      return 'macos_arm64';
    case Abi.macosX64:
      return 'macos_x64';
    default:
      throw const PluginBuildException(
          'no precompiled bindgen library for this platform');
  }
}

/// The host's key.
String hostNativeAssetsPlatformKey() => nativeAssetsPlatformKey(Abi.current());

/// The precompiled witgen bindgen library for the host (the wasm.dart
/// checkout's file-name vocabulary: `linux_x64`/`.so`, `darwin_arm64`/
/// `.dylib` — not the native-assets key's).
String hostBindgenLibraryName() {
  switch (Abi.current()) {
    case Abi.linuxX64:
      return 'libwit_bindgen_dart.linux_x64.so';
    case Abi.linuxArm64:
      return 'libwit_bindgen_dart.linux_arm64.so';
    case Abi.macosArm64:
      return 'libwit_bindgen_dart.darwin_arm64.dylib';
    case Abi.macosX64:
      return 'libwit_bindgen_dart.darwin_x64.dylib';
    default:
      throw const PluginBuildException(
          'no precompiled bindgen library for this platform');
  }
}
