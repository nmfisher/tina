/// The wasm side of the host-abi conditional import: a component has no
/// `dart:ffi` and never writes the native-assets manifest — that is the
/// dev toolchain's path, which runs the compiler as a process. The TUI
/// component reaches `build.dart` through the build contribution, so the
/// unresolved symbol must exist, not the capability.
library;

String hostNativeAssetsPlatformKey() => throw UnsupportedError(
    'the native-assets platform key needs dart:ffi on the host VM; '
    'a wasm component cannot run the toolchain it keys');

String hostBindgenLibraryName() => throw UnsupportedError(
    'the bindgen library name needs dart:ffi on the host VM; '
    'a wasm component cannot load it');
