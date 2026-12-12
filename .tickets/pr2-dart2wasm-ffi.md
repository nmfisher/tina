---
id: pr2-dart2wasm-ffi
status: closed
deps: [pr1-dart-calls-c-wasm]
links: []
created: 2026-12-11T00:00:00Z
type: report
priority: 1
assignee: Nick Fisher
tags: [wasm, dart2wasm, ffi, sdk-patch, componentize, ci]
---

# PR 2 — the dart2wasm patch: the same declarations pass the same test (steps 4–5)

Branch: `asb/dart2wasm-ffi-p2`, cut fresh from `origin/main` (`cb72ff9f`,
PR 1 merged). Nothing pushed. Commits are per step, plus this report.

**Result: PASS.** The same `@Native` FFI declaration file — unchanged from
PR 1 except where this report says so — compiles for native AOT and for
Dart/Wasm with the patched dart2wasm, and both backends record the same
eight values. The packaging step fails at build time, naming the symbol,
when the linked C module lacks an export the Dart side imports.

## Step 4 — what the SDK patch changes

Checked in as
`host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch`,
applied by `host/toolchain/build_dart_embedder.sh` against the pinned
`3.14.0` tag with the same apply-or-already-applied check as the `-fPIC`
patch; a tree with any other tracked change fails the build naming the
patch. The bundle now ships the snapshot built from the patched sources
(`ninja dart2wasm_product.snapshot`, by the same checkout's
`gen_snapshot`) instead of the official SDK's.

Constructs × files:

| Construct | File | Change |
|---|---|---|
| `@Native` external → the right `wasm:import` module/name | `pkg/dart2wasm/lib/ffi_native_transformer.dart`, `pkg/dart2wasm/lib/util.dart` | The FFI transform used to spell the import as one `wasm:import` string (`"<asset id>.<symbol>"`) that the namer split at the FIRST dot. With the ffigen default `@DefaultAsset('package:x/x.dart')` — the dart_notcurses style the survey documents — the module came out as `package:c_fixture/src/c_fixture_native` and the name as `dart.fix_free`. The transform now writes the pair `wasm:import-module` / `wasm:import-name`; `getWasmImportPragma` reads the pair and keeps the one-string form (whose item name may contain dots — `component.canon.context.get_i32_0`) unchanged. |
| wasm32 pointers as scalars | — | Already works in 3.14 with `--enable-experimental-ffi`: the FFI transform unboxes `Pointer<T>` to `i32` (`WasmI32`) at the call boundary, and `Pointer` itself is a `WasmI32 _address` (`_internal/wasm/common/ffi_patch.dart`). No patch needed; the pass run is the proof. |
| Struct fields at the pinned offsets (count 0, ratio 8, ok 16) | — | Already works: `Pointer<Struct>.ref` and the `@Int32()/@Double()/@Bool()` field accessors lower to `_loadInt32/_storeDouble/...` intrinsics on the shared memory. No patch needed; the pass run is the proof. |
| `WasmI32` constructor body (`$this`, not `$preciseThis`) | `pkg/dart2wasm/lib/code_generator.dart`, `pkg/dart2wasm/lib/translator.dart` | Two fixes. (a) `preciseThisFor` returned the unboxed `i32` for a constructor of a builtin class, so `_initializeThis` converted the allocated struct to an `i32` by unboxing a box class — a cast failure at runtime, and the reason the body's `this` was an `i32` in the first place; a constructor's `this` is now the struct. (b) The two "read a parameter back from its field" loads in `_setupConstructorBodyParametersAndContexts` used `preciseThisLocal` as the `struct.get` receiver; they now use `thisLocal`. Before: `wasm-tools validate` rejected the module (`type mismatch: expected (ref null $type), found i32`); after: it validates and the body runs. |

The patch applies cleanly to a pristine `3.14.0` checkout (`git apply
--check`) and touches only
`pkg/dart2wasm/lib/{code_generator,ffi_native_transformer,functions,translator,util}.dart`
(5 files; +141/−18 after the review pass added the unboxed-constructor
fix in `functions.dart` and `code_generator.dart`).

`build_dart_embedder.sh` now builds two ninja targets
(`dartaotruntime_product` and `dart2wasm_product.snapshot`, 1571 steps,
954 s on 4 cores here; the snapshot alone rebuilds in ~1 min), refuses to
continue if the snapshot is missing, and `assemble_bundle.sh` copies the
built snapshot (never the official one) and records both patches in
`MANIFEST.txt`. The bundle's smoke still passes: `hello.dart
--standalone` compiles through the archive with the patched snapshot (71
KB core module), so the patch changes no non-FFI compile.

## Step 4 — the pass condition, from both backends

`host/testdata/c_fixture/dart/tool/wasm_test.sh` is the one command: it
builds the native AOT app (`dart build cli` — `dart compile exe` refuses
packages with build hooks in 3.14), runs it, builds the wasm component
from the same declarations, runs that under the case runner, and compares.
Actual output (the native block, then the wasm block):

```text
=== native AOT records:
{"type":"start","test":0}
{"type":"int","value":5}
{"type":"int","value":6}
{"type":"int","value":6}
{"type":"double","value":3.0}
{"type":"bool","value":true}
{"type":"int","value":0}
{"type":"double","value":0.0}
{"type":"bool","value":false}
{"type":"end","test":0}
=== wasm records:
{"type":"start","test":0}
{"type":"int","value":5}
{"type":"int","value":6}
{"type":"int","value":6}
{"type":"double","value":3.0}
{"type":"bool","value":true}
{"type":"int","value":0}
{"type":"double","value":0.0}
{"type":"bool","value":false}
{"type":"end","test":0}
{"type":"start","test":1}
{"type":"int","value":5}
{"type":"end","test":1}
native AOT: 8 recorded values match the reference
wasm: 8 recorded values match the native reference
wasm: the WasmI32 constructor case recorded the value (the dart2wasm patch is in effect)
PASS: native AOT and Dart/Wasm agree on the 8 recorded values
```

The eight values are, in order: `count('héllo').codePoints = 5`,
`.byteLength = 6` (the `é` is two bytes), `fill(6).count = 6`,
`.ratio = 3.0`, `.ok = true`, `fill(0).count = 0`, `.ratio = 0.0`,
`.ok = false`. Case 1 records `5` from the `WasmI32` constructor path.

The same declarations file is `lib/src/c_fixture_native.dart`
(`@DefaultAsset('package:c_fixture/src/c_fixture_native.dart')` + the four
`@Native` externals + `NativeFixture`); the hand-written
`@pragma('wasm:import', 'fixture.*')` backend is deleted. What the wasm
side now proves about the compiler:

- the imports are `package:c_fixture/src/c_fixture_native.dart.fix_malloc`
  etc. (the asset id as module, the symbol as name), wired by
  `tina-componentize --module package:c_fixture/src/c_fixture_native.dart=fixture.wasm`;
- `ffi.memory` (dart:ffi's linear memory) is passed the runtime helpers'
  instance — the same memory the C module is instantiated with
  (`shared memories: ffi.memory` in the packaging report);
- `Pointer<T>` crosses the boundary as an `i32` address, and
  `record.ref.count` / `.ratio` / `.ok` read the struct at 0 / 8 / 16.

With the OFFICIAL 3.14 snapshot (no patch) the same build fails at the
packaging step, which is the "before" for the import-name fix:

```text
tina-componentize: unsupported import package:c_fixture/src/c_fixture_native.dart.fix_free: the componentizer knows libc, component and dart
```

(module `package:c_fixture/src/c_fixture_native`, name `dart.fix_free` —
the split at the wrong dot). With a dot-free asset id the unpatched
compiler gets past packaging, and its `WasmI32(runtimeValue)` module fails
validation instead — PR 1's finding, unchanged.

## Step 5 — CI and the missing-export case

`.github/workflows/dart-embedder.yml` gains a `fixture` job that consumes
the bundle this run built (the same artifact hand-off the publish job
uses, so it always tests the patched dart2wasm and never a stale release):
it builds `tina-componentize` and `tina-case-runner`, compiles
`fixture.c` two ways, runs `wasm_test.sh`, then
`missing_export_test.sh`. The trigger paths now include
`host/testdata/c_fixture/**`, `host/src/componentize/**` and
`host/crates/tina_componentize/**`, and `publish` needs `[build, fixture]`
so a bundle whose dart2wasm cannot run the fixture never becomes the
release consumers download.

The missing-export case
(`host/testdata/c_fixture/dart/tool/missing_export_test.sh`) renames the
C module's `fix_count` export to `fix_counT` (same byte length, so the
module stays well-formed — the shape of a typo or a stale packaging
regression) and runs the packaging step with that module. Actual output:

```text
renamed 2 occurrence(s) of fix_count to fix_counT in .../build/wasm/fixture-missing-export.wasm
=== componentize with the renamed export (must fail)
tina-componentize: extra module package:c_fixture/src/c_fixture_native.dart has no function export named fix_count (import package:c_fixture/src/c_fixture_native.dart.fix_count): the symbol-to-module mapping names an export that is not there
PASS: the missing export fails at componentize time and names the symbol
```

The error names the symbol (`fix_count`), the import, and the module; the
failed step leaves no output behind. PR 1's componentize-time export check
(`validate_extra_import`) is the hook; this is the CI case that proves it
fires.

## Surfaced decisions and remainders

1. **The import module is the asset id.** The `@Native` transform's module
   name is the `@DefaultAsset` id — stable, derived from the declaration,
   and what the packaging tool's `--module` maps. It is not shortened to
   `fixture`: no such mapping exists in the declarations, and inventing one
   in the compiler would break the asset-id contract. The packaging command
   names the full asset id.
2. **`ffi.memory` is wired, not renamed.** The component model rejects two
   imports with the same name, so dart:ffi's memory import cannot be
   renamed to the `libc.memory` the program already imports; the linker
   passes the runtime helpers' instance under the `ffi` name instead
   (`shared_memories` in the report).
3. **The fixture's out-parameter is now `int32_t`, not `size_t`.**
   `Pointer<Size>.value` goes through `_load/storeAbiSpecificInt`, which
   are VM natives with no dart2wasm implementation; a fixed-width
   `Pointer<Int32>` is the bounded subset the same declarations can use on
   both backends. `fixture.c`/`fixture.h` and the native test changed with
   it (the eight values are unchanged). ABI-specific integer pointers
   remain a remainder.
4. **`asTypedList` (and package:ffi's `toNativeUtf8`) remain unimplemented
   on dart2wasm.** `text.asTypedList(size).setAll(0, bytes)` needs a
   typed-data view over linear memory, and 3.14's typed data is WasmGC
   arrays: the call throws `NoSuchMethodError: method not found:
   '_asExternalTypedDataUint8'`. The fixture writes its bytes with
   `Pointer<Uint8>` stores instead (`text[i] = bytes[i]`), which works on
   both backends. dart_notcurses' `Plane.putStr` uses `toNativeUtf8`, so
   PR 3 will need a linear-memory-backed `asTypedList` (or an SDK-side
   rewrite of that construct) — the largest remainder of this PR.
5. **A non-constant `WasmI32(value)` now produces the unboxed value.**
   Resolved in the review pass (finding 2 below): the constructor
   allocator recognizes a class with an unboxed numeric representation and
   returns the value itself — no struct, no body call — with the same
   conversion `WasmI32.fromInt` performs. Case 1 round-trips a
   runtime-constructed `WasmI32` through `toIntSigned()`.
6. **Native AOT is `dart build cli`.** `dart compile exe` refuses packages
   with build hooks in 3.14 ("use 'dart build' instead"), so the native
   reference app is built with `dart build cli` and run from its bundle
   (`build/native/bundle/bin/fixture_native_app`).
7. **The fixture CI lives in the dart-embedder workflow**, not a separate
   workflow: it needs the patched dart2wasm, which only that workflow
   builds, and the artifact hand-off avoids a bootstrapping dependency on a
   release that a pull request cannot publish. A fixture-only pull request
   therefore builds the SDK (~16 min) before the fixture check; the
   workflow's `timeout-minutes: 90` covers it.
8. **The compile service is unchanged.** It compiles the plugin world
   (wasm_components), which does not use dart:ffi; the fixture pipeline is
   the proof of the patch. The bundle's patched snapshot reaches the
   compile service and the add-on through the existing bundle path.
9. **Branch.** `asb/dart2wasm-ffi-p2`, cut fresh from `origin/main` at
   `cb72ff9f`. Nothing pushed.

## Review fixes (PR #118 review)

Four findings, one commit each (`0a46e615`, `753cd53d`, `ec598c6a`,
`c7806eae`), plus `ea902519` for a pre-existing test failure found while
running the suite. Nothing pushed.

1. **CI action SHA (blocking).** The fixture job's `dtolnay/rust-toolchain`
   pin was a typo of the build job's (`...69c01...` for `...69d01...`); the
   job died before checkout (run 48919173211). Copied the working SHA.
2. **The `WasmI32` constructor must produce a usable value (high).** The
   constructor-body fix made the module valid, but the allocator still
   returned the class struct where instance members expect an unboxed
   `i32`, so using the value trapped on the unbox cast. The allocator
   (`ConstructorAllocatorCodeGenerator`) now recognizes an unboxed
   numeric class: it calls the initializer, converts the single field
   that yields with the `WasmI32.fromInt` / `WasmF32.fromDouble`
   conversions (`i32.wrap_i64` / `f32.demote_f64`), and returns the
   unboxed value — no `struct_new`, no body call (the body is empty; the
   field is set by the initializer). `_getConstructorAllocatorType`
   returns the unboxed type for those classes. The SDK patch grew by
   `pkg/dart2wasm/lib/functions.dart` and the allocator change in
   `code_generator.dart`; it still applies cleanly to a pristine
   `3.14.0` checkout. Case 1 is now the required test — the constructed
   value flows through `toIntSigned()` — and the pass output is:

   ```text
   {"type":"start","test":1}
   {"type":"int","value":5}
   {"type":"end","test":1}
   native AOT: 8 recorded values match the reference
   wasm: 8 recorded values match the native reference
   wasm: the WasmI32 constructor case recorded the value (the dart2wasm patch is in effect)
   PASS: native AOT and Dart/Wasm agree on the 8 recorded values
   ```

3. **No duplicate `ffi` instantiation argument (high).** The program
   instantiation pushed `("ffi", libc)` whenever the program imported
   `ffi.memory`, so an extra C module actually named `ffi` produced two
   arguments with that name and the component was rejected at load
   (`duplicate module instantiation argument named 'ffi'`, reproduced with
   `--module ffi=fixture.wasm`). `Linker::ffi_argument` now assembles ONE
   instance for the namespace: the runtime helpers' (`ffi.memory` only),
   the module named `ffi`'s (functions only), a synthetic merge of the
   runtime memory plus the module's function exports (memory import and a
   module named `ffi` without a memory export), or a clear rejection when
   the module named `ffi` exports its own memory — the namespace's
   `memory` cannot be both the runtime's and the module's. Five tests in
   `host/tests/componentize_test.rs` drive `ffi_argument` the way
   `assemble` does and require the component to load.
4. **SDK provenance without directory-wide exclusions (medium).** The
   drift check grepped `-v pkg/dart2wasm/lib/` out of the modification
   list, so any unrelated edit under that directory passed. It is now
   exact: staged/added/deleted/renamed paths are refused outright, and
   the working tree's tracked files must equal a pristine export of the
   tag (`git archive HEAD`) with both patches applied, compared file by
   file — content, executable bit, symlink targets — naming the file on
   any drift. Verified both ways (an in-progress edit failed by name; the
   regenerated patch brought back "the checkout is the tag plus the two
   patches, file for file").

**Also fixed (`ea902519`), pre-existing on main:** the
`the_embedded_abi_reads_the_standard_world` assertion still expected the
five-function plugin world; #115 added `on-input` (`component_2`) and
shifted the names after it. Updated to the six-function document.

## Reproduce

```sh
# toolchain (one-time):
#   official Dart 3.14.0 SDK on PATH (or DART=...), Rust stable,
#   clang (wasm32), the SDK source built by the recipe below
host/toolchain/build_dart_embedder.sh --dart-sdk <official-3.14.0-sdk>
(cd host/crates/tina_componentize && cargo build --release)
(cd host && cargo build -p tina-wasm-host --bin tina-case-runner)
export DART2WASM_SNAPSHOT=<bundle>/dart2wasm/dart2wasm_product.snapshot
export PLATFORM_DILL=<bundle>/dart2wasm/dart2wasm_standalone_platform.dill
host/testdata/c_fixture/dart/tool/wasm_test.sh
host/testdata/c_fixture/dart/tool/missing_export_test.sh
```

The bundle is `build/dart-embedder/libtina_dart_compiler-deps-3.14.0-<target>/`
(the tarball's contents). Without `DART2WASM_SNAPSHOT` the scripts use the
SDK's own unpatched snapshot, which fails as shown above.

## Files

- `host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch`
  — the SDK patch (step 4).
- `host/toolchain/build_dart_embedder.sh`,
  `host/toolchain/dart_embedder/assemble_bundle.sh`,
  `host/toolchain/dart_embedder/README.md` — both patches applied
  drift-fail; the dart2wasm snapshot built and shipped in the bundle.
- `host/src/componentize/mod.rs`, `host/crates/tina_componentize/src/main.rs`
  — `ffi.memory` wired to the runtime helpers' instance;
  `shared_memories` in the report.
- `host/testdata/c_fixture/` — the C fixture (`fix_count`'s out-parameter
  is `int32_t`), the single `@Native` binding file, the wasm app with the
  `WasmI32` constructor case, the native AOT app, `build_wasm.sh`
  (`--enable-experimental-ffi`, `DART2WASM_SNAPSHOT`/`PLATFORM_DILL`),
  `wasm_test.sh` (both backends compared), `missing_export_test.sh`.
- `.github/workflows/dart-embedder.yml` — the `fixture` job, the trigger
  paths, `publish` gated on it (step 5).
