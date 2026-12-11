/// Dart bindings for the C fixture (`host/testdata/c_fixture/fixture.c`).
///
/// One public API, two backends selected by the platform:
///
/// * `src/c_fixture_native.dart` — `dart:ffi` with `@Native` externals
///   over the native shared library. This is the reference path, the
///   style the dart_notcurses bindings use.
/// * `src/c_fixture_wasm.dart` — `@pragma('wasm:import', 'fixture.*')`
///   externals over the wasm32 core module, with raw reads and writes in
///   the shared linear memory (`package:wasm_components`'s `memory`).
///
/// Both backends allocate the string and the struct through the fixture's
/// own allocator (`fix_malloc` / `fix_free`), so the wasm path allocates
/// in the C module's linear memory, exactly as the native path allocates
/// in the C library's heap.
library;

export 'src/c_fixture.dart';
