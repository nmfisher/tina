/// Dart bindings for the C fixture (`host/testdata/c_fixture/fixture.c`).
///
/// One public API and ONE set of binding declarations, `@Native` externals
/// over `dart:ffi` (`src/c_fixture_native.dart`) — the style the
/// dart_notcurses bindings use:
///
/// * native builds resolve them through the `@DefaultAsset` code asset the
///   package's build hook declares;
/// * dart2wasm builds (with `--enable-experimental-ffi`) lower the same
///   declarations to core imports `<asset id>.<symbol>` and pass wasm32
///   pointers as scalars into the shared linear memory.
///
/// Both modes allocate the string and the struct through the fixture's own
/// allocator (`fix_malloc` / `fix_free`), so on wasm the allocations land in
/// the C module's linear memory — the same memory the dart:ffi loads and
/// stores read — exactly as the native path allocates in the C library's
/// heap.
///
/// The wasm mode needs the patched dart2wasm from
/// `host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch`
/// (import module/name resolution for a dotted asset id, and the `WasmI32`
/// constructor fix).
library;

export 'src/c_fixture.dart';
