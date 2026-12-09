// The C++ half of the Dart compiler add-on: dart2wasm running on the Dart
// AOT runtime from PR 2's libdart_aot_embedder bundle, started the way the
// SDK's own dartaotruntime starts it (main_impl.cc's sequence on the public
// API; see dart_aot_embedder.cc). The Rust half (src/lib.rs) embeds the
// snapshot + platform dill and exports the two functions the host dlopens;
// everything here is internal to the library.
//
// Build: build.rs compiles this file with the SAME compiler the PR 2 archives
// were built with (the bundle's MANIFEST names it) and the SDK sysroot, so
// the C++ ABI (libc++) matches the archives.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Status codes of tina_dart_compile.
enum {
  TINA_DART_OK = 0,
  // dart2wasm ran and failed (its exit code, or a Dart-level exit()).
  TINA_DART_COMPILE_FAILED = 1,
  // Bad arguments: a null pointer, an entry outside work_dir, a missing
  // package_config.json.
  TINA_DART_EINVAL = 2,
  // The Dart VM could not be started (initialization, the snapshot).
  TINA_DART_SETUP_FAILED = 3,
};

// Process-wide, once, before the first compile: the dart2wasm AOT snapshot
// and its platform dill, as embedded by the Rust half. The pointers must
// stay valid for the life of the process (statics).
void tina_dart_configure(const uint8_t* snapshot,
                         size_t snapshot_size,
                         const uint8_t* platform_dill,
                         size_t platform_dill_size);

// Runs dart2wasm on <work_dir>/<entry_rel_path>, writing the core module to
// <output_wasm_path> (both as dart2wasm sees them: absolute paths, the
// process cwd left alone). The flag set is compile_service's standard dart2wasm
// invocation (PR 1): --platform <the embedded dill, materialized under
// work_dir/build/> --packages <work_dir>/.dart_tool/package_config.json
// --standalone --enable-experimental-wasm-interop --no-minify --no-strip-wasm
// -O0 -Ddart.wasm.baseUri=file://<entry dir, percent-encoded>/
// -Ddart.wasm.isWindows=<bool>
// <entry> <output> --recorded-uses <work_dir>/build/recorded_uses.json.
//
// Returns TINA_DART_OK when the output exists and is non-empty; otherwise a
// nonzero code with *err_out set to a malloc'd diagnostic (release it with
// tina_dart_free_error). dart2wasm's own prints (compiler diagnostics) go to
// this process's stdout/stderr, as they did when it was a subprocess — the
// isolated child's parent captures them.
//
// Dart exit() never terminates the process here: see intercept_io_exit().
int32_t tina_dart_compile(const char* work_dir,
                          const char* entry_rel_path,
                          const char* output_wasm_path,
                          char** err_out);

// Frees a diagnostic from tina_dart_compile.
void tina_dart_free_error(char* err);

// Internal (not part of the host-facing ABI; the cdylib's export list keeps
// it out): dart2wasm's main with raw arguments on the same engine and
// interception. The crate's tests reach it through the rlib to pin the
// exit() interception with a dart2wasm path that exits (--help: package:args
// exits 64). [output_wasm_path] may be null.
int32_t tina_dart_run_dart2wasm(const char* const* arg_values,
                                int32_t arg_count,
                                const char* output_wasm_path,
                                char** err_out);

#ifdef __cplusplus
}
#endif
