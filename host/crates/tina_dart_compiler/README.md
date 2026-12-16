# tina_dart_compiler — the Dart-to-core-wasm compiler add-on

dart2wasm running on the Dart AOT runtime, as a shared library with a
two-function C ABI. The host (`tina-wasm-host`) downloads it on consent
(`host/src/compiler_addon.rs`), verifies it against a digest baked into the
host binary, and `dlopen`s it in a self-re-exec'd child
(`tina-wasm-host --internal-compile`, `host/src/compile_service.rs`) — zero
bytes of it link into the default host.

## The C ABI (all the cdylib exports)

```c
// Compiles <work_dir>/<entry_rel_path> with dart2wasm into the core module
// <output_wasm_path>. The work dir carries the package resolution the host
// wrote (<work_dir>/.dart_tool/package_config.json); staging, componentizing
// and the embedder-ABI stamp are the host's, around this call.
//   0 TINA_COMPILER_OK             the module was written
//   1 TINA_COMPILER_COMPILE_FAILED  dart2wasm ran and failed (its exitCode, a
//                                  Dart-level exit(), a hang, or no output)
//   2 TINA_COMPILER_EINVAL          null / escaping / missing arguments
//   3 TINA_COMPILER_SETUP_FAILED    the Dart VM could not start
// On a nonzero code *err_out holds a malloc'd diagnostic.
int32_t tina_compile_dart_to_core_wasm(const char* work_dir,
                                       const char* entry_rel_path,
                                       const char* output_wasm_path,
                                       char** err_out);
void tina_compiler_free_error(char* err);
```

`src/lib.rs` embeds `dart2wasm_product.snapshot` and
`dart2wasm_standalone_platform.dill` from PR 2's bundle (`include_bytes!` at
build time), hands them to the C++ shim once, and delegates; `err_out` is
`strdup`'d by the shim and freed by the same library (one allocator for a
pointer: no `libc` dependency in the Rust half). The flag set is PR 1's
standard dart2wasm invocation — `--platform <the embedded dill, materialized
under work_dir/build/> --packages <work_dir>/.dart_tool/package_config.json
--standalone --enable-experimental-wasm-interop --no-minify --no-strip-wasm
-O0 -Ddart.wasm.baseUri=file://<entry dir>/ -Ddart.wasm.isWindows=<bool>
<entry> <output> --recorded-uses <work_dir>/build/recorded_uses.json`.

## The VM, started like dartaotruntime (`src/dart_aot_embedder.cc`)

The shim runs `main_impl.cc`'s sequence on the public API plus two bin
symbols the bundle carries: `dart::embedder::InitOnce`, `Dart_SetVMFlags
(--precompilation)`, `Dart_Initialize`, then per compile a
`Dart_CreateIsolateGroup` on the dlopen'd snapshot's
`_kDartSnapshotData`/`_kDartSnapshotText`, `dart::bin::DartUtils::
SetupCoreLibraries` (print depends on it), `dart:isolate`'s
`_startMainIsolate` with the `main` closure and the args, and the message
loop until no port is live (`Dart_RunLoop`'s shape; dart2wasm's `main` is
async). The isolate is shut down after each compile; the VM is initialized
once per process and kept (the child runs one compile and exits).

## exit() interception

dart2wasm ends a compile two ways: `exitCode = <n>` (dart:io's
`Process_SetExitCode` native — the process exit code once `main` returns)
and, on its own argument errors, `exit(<n>)` (`Process_Exit`: the standalone
runtime calls `::exit()` right there, which would take the caller down). The
shim replaces the dart:io native resolver (public `Dart_SetNativeResolver`,
installed after `SetupCoreLibraries` registered the runtime's own) with one
that intercepts exactly three natives — `Process_Exit` and
`Process_SetExitCode` record the code, `Process_GetExitCode` answers with it
— and delegates everything else to `dart::bin::LookupIONative`. `exit(n)`
throws a marked exception out of the Dart frame instead of exiting; the
compile reports `dart2wasm called exit(n)` with code 1. The SDK's own
switch, `_EmbedderConfig._mayExit = false`, would make `dart:io` throw
`UnsupportedError` but lose the code. The three native names (with their
arities) are asserted to resolve in the running VM before the override is
installed, so an SDK that renames one fails the setup loudly instead of
silently letting `exit()` kill the process.

`tests/c_abi.rs` runs the Dart VM inside the test binary, so an `exit()`
that reached the process would take the test runner down: `--help` through
the shim's raw-argument entry (`package:args` exits 64) must come back as
`dart2wasm called exit(64)` with the library still usable afterwards. That
`--help` output (the usage, then `exit(64)`) is the test's expected text —
in a CI log it is not a rejected argument list. A real rejection prints
`Argument Error: FormatException: Could not find an option named "…"` first.

`tests/argv_contract.rs` reads the shim's argument vector and PR 1's
`run("dart2wasm", …)` in `host/src/compile_service.rs` and compares each
against the twelve-argument contract, flag for flag and in order: the two
lists are written in two languages by design, and a drift on either side is
a change dart2wasm reports only as its usage.

## Building

`host/toolchain/build_dart_embedder.sh --with-compiler` builds this crate
from a bundle it just produced (and smoke-tested) with the bundle's own
toolchain:

```
TINA_DART_EMBEDDER_BUNDLE=<bundle> CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=<bundle MANIFEST toolchain_cxx> \
  cargo build --release            # → libtina_dart_compiler.so (linux-x64)
TINA_DART_EMBEDDER_BUNDLE=<bundle> cargo build --release   # macOS: rustc's cc driver, the SDK clang compiles the shim
```

`build.rs` has no dependencies: it compiles the shim with the bundle's
compiler, sysroot and target flags (the archives are the SDK clang's
libc++, `std::__2`; a system g++ cannot link them, and on macOS Apple's
`c++` is the other ABI, `std::__1`), archives it FIRST on the link line
(`libtina_dart_shim.a`, so the Dart archives resolve its references), then
names the Dart archives, the C++ runtime statically (`libc++.a` from the
bundle on both targets, `libunwind.a` too on Linux; `-nostdlib++` so the
driver adds no stdlib of its own), the manifest's `consumer_link_flags`,
and — Linux — the sysroot with `-Wl,--exclude-libs` for the C++ runtime. rustc asks for
`-lgcc_s` (its std's unwinding glue) and the SDK sysroot has no libgcc: the
toolchain's LLVM libunwind answers to that name from the shim dir (the
unwinder the Dart runtime links itself; with `panic = "abort"` nothing in the
add-on unwinds through it). The build refuses a Linux link whose driver is
not the bundle's clang++.

Built linux-x64 from the 3.14.0 bundle: 40.9 MB (`cargo` release, symbols
kept), 14.2 MB gzipped; exports exactly the two functions; `DT_NEEDED` is
`librt libpthread libm libdl libc ld-linux` — no `libc++.so.1`, no
`libstdc++`, no `libgcc_s`; GLIBC floor 2.18 (the SDK sysroot's, PR 2
ruling 4). `cargo test` runs 9 tests (8 through the VM in `c_abi`, plus
the argument-contract check) in ~3 s with `--test-threads=1`.

## What ships where

Two releases carry an add-on built from this crate, from the same recipe:

- `.github/workflows/dart-embedder.yml` builds the deps bundle AND the
  add-on per target and publishes both on the `dart-embedder-<tag>`
  release — the CI/dev artifact (the recipe's own proof: the crate's tests
  run there, on both targets). The tag names the recipe, not only the SDK:
  `3.14.0-ffi1` is the 3.14.0 SDK's dart2wasm with the FFI/WasmI32 patch,
  published beside — never over — the unpatched `dart-embedder-3.14.0`.
- `.github/workflows/release.yml` builds the add-on RELEASED hosts use: it
  fetches the pinned deps bundle from that release (sha256-verified), the
  SDK's clang + Debian sysroot as CIPD packages at the SDK's pins
  (`tool/ci/fetch_embedder_toolchain.sh`, which relocates the bundle
  MANIFEST's build-machine paths), builds the crate exactly as
  `build_dart_embedder.sh --with-compiler` does, signs and notarizes the
  dylib with the runner on macOS, and publishes
  `libtina_dart_compiler-<release-tag>-<target>.so|.dylib.gz` + `.sha256`
  (+ `.bake.env`) as the tina release's own assets — never inside the host
  tarball.

The host of that release bakes five values at build time (`host/build.rs`,
`option_env!`; `.bake.env` is the record): `TINA_DART_COMPILER_TAG` (the
Dart SDK tag), `URL` (the release asset), `SHA256` and `SIZE` (of the .gz —
checked before anything reads it as gzip), `LIB_SHA256` (of the decompressed
library — checked by discovery before anything is dlopen'd). `tina compiler
install`, the engine's consented download and `install.sh --wasm
--with-compiler` all put the library where the host looks first
(`<exe_dir>/../lib/`, then `~/.tina/lib/`); see `host/src/compiler_addon.rs`.
On macOS the released dylib is signed with the host's identity (library
validation under the hardened runtime refuses anything else).

## Validation record: the release chain, run for real (linux-x64)

`tool/ci/release_addon_dry_run.sh` runs the chain on one machine against a
"release" served on loopback — the same steps release.yml, install.sh and
verify_wasm_compiler.py run. 2026-12-09, 4 cores, PATH scrubbed for the
verify steps:

- add-on from the published deps bundle + the CIPD toolchain (the
  release job's exact steps): 5 s, 40.9 MB, GLIBC_2.18 floor, the two
  exports, crate tests 9/9;
- host through `tool/build_wasm_runner.sh` with the bake env exported:
  29 min cold; the binary carries the baked URL and digests;
- `install.sh --wasm --with-compiler` from the loopback release: the
  library lands in `<bundle>/lib/`, byte-identical, mode 755;
- `verify_wasm_compiler.py`: 10/10 PASS in the default mode and 10/10 with
  `--allow-download` (the first-run download from the baked URL, verified
  against the bake, then compile → mount → `greet__echo` → unload), ~10 s
  each; dart2wasm runs in-process on the add-on (1.1 s per compile);
- fail closed both ways: a tampered `.gz` is refused by size and, at the
  same size, by sha256 — nothing installed; a tampered installed library
  is replaced by the verified download before anything runs.

CI-only (untested here): macOS signing, notarization and the dlopen under
hardened runtime; the CIPD fetch of the mac-arm64 clang package; the real
first-run download from a live GitHub release; minisign-verified
`--with-compiler` on a user machine.
