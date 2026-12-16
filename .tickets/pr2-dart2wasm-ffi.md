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
**Review round 2 rebased it onto #119** (`asb/dart-calls-c-wasm-p1-followup`,
after that branch's own round-2 fixes A1–A3) — the section below is the
current state of the pipeline, the CI and the decisions.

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

(As delivered on the fresh branch. Review round 2 moved the fixture job
and folded `missing_export_test.sh` into `link_failure_cases.sh` — see
below.)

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

## Review round 2 (Nick, B1–B4) — rebased onto #119: one pipeline, one fixture job

Nick's verdict on both PRs: merge #119 first, rebase #118 onto it and
integrate; the pass condition is the COMBINED pipeline green on CI. Done
on the rebased branch — 12 commits on `c947e044` (#119 after A1–A3): the
#118 commits rebased (ten, one became empty and was dropped, below) plus
`29890814` (B2), `c5c751e5` (B3/B4) and this report's update. Nothing
pushed; CI has the final word.

**Result: PASS locally, as the `fixture` job runs it.** From a clean
build directory, in the job's order: the 12 packaging failure cases
(`PASS: all packaging failure cases fail at the packaging boundary`),
the reverse-ordered sibling case, `dart test -r expanded` (3/3), the pass
condition (`PASS: native AOT and Dart/Wasm agree on the 8 recorded
values`, the constructor case included), 31 `componentize_test` tests,
6 CLI tests — and, from #119's A3, the 23 config/policy unit tests. The
case runner ran under an empty HOME throughout (no Tina config).

### B1 — the rebase: five files, four compile errors

- **Conflicts** in `build_wasm.sh`, `wasm_test.sh`, the fixture README,
  `componentize_test.rs` and `host/Cargo.toml` — all "both sides added
  to the same place": #119's build-from-current-source / empty-HOME /
  link-check tests and #118's snapshot overrides / native AOT comparison
  / ffi-namespace tests. Resolved by keeping both: the scripts take
  `DART2WASM_SNAPSHOT`/`PLATFORM_DILL` AND run `build.sh` first AND give
  the case runner an empty HOME; the test file keeps both appended
  sections with one set of shared helpers; the README was rewritten for
  the integrated pipeline.
- **Compile errors** in the auto-merged Rust: #119 turned
  `ImportKind::Memory` into `Memory(MemoryType)` (limits are checked
  now) — two pattern matches; #119's `assemble` takes the extras already
  parsed (`extras[index].core`), so #118's re-parse of the module went;
  and the test file's `Linker` import arrived one commit late (below).
- **#119's stricter validation kept in full** — every edge in
  `check_link`, the layout contract, the order, the final validation.
  The one place #118's code conflicted with it, `ffi.memory` having no
  provider, became B2's rule instead of an exemption.
- History note: the "six functions" test fix is identical on both
  branches, so that #118 commit became empty and was dropped; the
  ffi-namespace tests its snapshot carried (and that did not compile
  where they sat — `ffi_argument` arrives in the next commit) moved into
  the commit that adds `ffi_argument`. Every commit compiles.

### B2 (P1) — the memory provider resolves under any name; a module with its own memory is rejected

**The reproduction, here.** `fixture.c` linked without
`-Wl,--import-memory` (so the module defines a 64 KB memory of its own
and imports only the two allocator functions), packaged against the real
program with the memory-provider resolution in place but without the
address-space check:

```text
shared memories: ffi.memory
extra modules: package:c_fixture/src/c_fixture_native.dart
packaging exit: 0
...
Caused by:
    0: memory fault at wasm address 0x110110 in linear memory of size 0x10000
    1: wasm trap: out of bounds memory access
```

`fix_malloc` allocated in the runtime's memory (the allocator's), Dart
wrote the string there through `ffi.memory`, and the module read it in
ITS OWN memory. The check that existed handled a module literally named
`ffi` — but the binding names the C module by its asset id, and the
program's pointer memory is `ffi.memory`; nothing tied the two together.

**Decision 1 — the memory provider is a rule, not a name.** A memory the
program imports under any module name other than `libc` — dart:ffi's
`ffi` in 3.14; the name is the SDK's choice — resolves to the runtime
memory provider: the runtime helpers' memory, the one every C module is
instantiated against.

- `check_link` validates that import against the runtime helpers' `memory`
  export (limits, index type, sharedness — the existing memory
  diagnostics now apply to it); a function imported through the same
  name still needs a module of that name.
- `patch_imports` records it in `shared_memories` (`ffi.memory`).
- `assemble` passes ONE program argument per such name: the runtime
  helpers' instance, or — when an extra module has that name (an
  asset-less `@Native`) — a synthetic instance merging the runtime
  memory with that module's function exports (`Linker::memory_argument`,
  the renamed `ffi_argument`; the merge is unchanged). The one `ffi`
  left in the code is a doc comment.

**Decision 2 — the address-space contract.** The program's pointers are
addresses in that memory. A C module is usable behind them only if its
own loads and stores hit the same memory: it must import it from the
runtime helpers (`-Wl,--import-memory`, as `build.sh` builds the
fixture). A module that DEFINES a memory has its own address space, and
is rejected — naming the module, its memory and the pointer memory:

```text
tina-componentize: extra module package:c_fixture/src/c_fixture_native.dart defines its own linear memory (memory 0), but the program's pointers address the shared runtime memory (it imports ffi.memory, which the runtime helpers provide): the module's loads and stores would hit a different address space, so a pointer the runtime allocator returns is out of bounds or wrong inside it. Build the module against the shared memory (import it: -Wl,--import-memory, so it imports env.memory or libc.memory)
```

Scope: a program that imports NO memory passes no pointers into a
module, so for it a self-contained module stays fine (not a dart2wasm
program: it imports its own heap). A module that imports the shared
memory AND defines one is rejected too (deliberately: two memories, one
of them unaddressed). The check is structural like the layout checks
(the memory section), so stripped builds are checked the same way; a
module whose code writes a constant address is still not detected (the
pre-existing limit).

Proof: the trap above is the negative control (the check disabled);
enabled, the same module is rejected and no artifact is written. Nine
Rust tests pin it (the resolution under a name that is not `ffi`, at
instantiation and in the limits diagnosis; function imports through the
provider name; the merge; a module defining a memory behind the
pointers — alone, with the shared memory also imported, under the
provider's own name; `memory_argument`'s own refusal as defense in
depth; the no-memory-import program leaving such a module alone) plus a
CLI case, and `link_failure_cases.sh`'s **`private-memory`** case runs
the real `fixture.c` through it.

### B3 — #119's strict C build is the #118 fixture's build

After the rebase `build.sh` is #119's — freestanding
(`-ffreestanding -nostdlib`), the two allocator imports as the only
allowed undefined symbols, the four ABI functions exported explicitly,
`-z,stack-size=0`, and the python import/export-set check — and
`build_wasm.sh` runs it on every normal build before packaging (an
explicit `C_MODULE` still overrides). The #118 fixture (`fixture.c`
with `int32_t fix_count(const char *, int32_t *)`) builds under it
unchanged: imports `env.memory`, `env.dart_realloc`, `env.dart_free`;
exports the four ABI functions. Clang 18 here; the CI job installs
`clang lld`. Clang 23's `env.strlen` conversion cannot reappear:
`-ffreestanding` keeps the byte loop, the allow-list fails the link on
anything else, the import-set check fails the build, and
`unresolved-symbol` is a packaging failure case on top.

### B4 — the pipeline and CI: one fixture job, where the compiler is

- **The scripts** (`link_failure_cases.sh`, `sibling_order_test.sh`,
  `wasm_test.sh`, `build_wasm.sh`) pass the C module under the asset id
  the program imports it by (`package:c_fixture/src/c_fixture_native.dart`),
  take `DART2WASM_SNAPSHOT`/`PLATFORM_DILL` from the environment (the
  patched snapshot and its platform dill from the embedder bundle), and
  the generated C in the failure cases that imports the fixture module
  (the cycle, the self-import) names it the same way. The sibling
  script's checker reads the fixture app's two cases (the eight values
  and the constructor case), as `wasm_test.sh` does.
- **`missing_export_test.sh` is gone**: `link_failure_cases.sh`'s
  `missing-export` case is the same rename technique with the same
  assertion, against the real program's imports, plus the stale-artifact
  guarantee — one script owns the failure cases. Twelve now: the ten
  from #119 plus `private-memory` (B2) and `stale-path` (#119's A2),
  every one a rebuild over stale files at the same output paths.
- **The `fixture` job in `dart-embedder.yml` is the WHOLE pipeline**, in
  order: the failure cases, the sibling case, the native reference test,
  the pass condition, then the componentizer's Rust tests. It is the one
  place the fixture can run: the `@Native` declarations need the patched
  dart2wasm (on the stock snapshot the asset id splits at the wrong dot
  and the packaging step refuses the program), and
  the only patched snapshot is the one that workflow's `build` job makes
  and hands over as an artifact — never a stale release, and a
  cross-run artifact would be exactly that for a PR that changes the
  patch. Its trigger paths now cover the case runner, the policy, the
  compile profile, the host manifest and the componentizer's tests.
- **`ci.yml`'s `host_fixture` job becomes `host_rust`**: the host crate's
  Dart-free Rust tests (the componentizer's and the packaging CLI's),
  selected by the selector's `host_rust` output — #119's A1 made that job
  runnable, and on the integrated fixture it could only have failed on
  the stock compiler. The selector's path list follows, and
  `ci_selection_test.dart` keeps the A1 guard (every output a condition
  reads is declared) and adds: ci.yml has no `host_fixture` job, and
  dart-embedder's `fixture` job runs the three scripts.

### Decisions surfaced (round 2)

1. **By rule, not by name.** Nothing in the componentizer knows the
   string `ffi`; the resolution is "a memory import under a name that is
   not the runtime helpers' own". A future SDK that imports dart:ffi's
   memory under another name needs no change here.
2. **One memory, enforced.** The address-space contract rejects a module
   that defines a memory outright when the program imports one — rather
   than trying to validate two-memory modules or honoring a module's own
   memory export as the pointer memory. The runtime helpers' memory is
   the address space; the supported shape is the fixture's.
3. **The fixture job moved out of `ci.yml`.** #119's `host_fixture` job
   was correct for #119's fixture (the hand-written binding compiles on
   the stock compiler) and cannot run #118's; the Rust tests stay in
   `ci.yml` (`host_rust`, fast, every host change), the pipeline runs in
   `dart-embedder.yml` where the patched compiler is built.
4. **`missing_export_test.sh` folded** into the failure-case script
   (same technique, stronger guarantee); the dart-embedder job runs the
   whole set instead.
5. **Scope not changed:** the compile service (`extra_modules: &[]`) is
   untouched; the memory-provider resolution and the address-space check
   live in the shared componentizer, so programmatic callers get them.

### Remainders (unchanged from above)

`asTypedList` / `toNativeUtf8` on dart2wasm (PR 3); ABI-specific integer
pointers; constant-address writes undetected by the structural checks;
coordinated placement out of scope.

## Review round 3 (Nick) — request changes: two blocking, four should-fix, nits

**This branch's history was rewritten, as the brief expected.**
`git rebase --onto origin/main c947e044` dropped #119's ten commits (it
squash-merged as `3dc95f1d`); the twelve #118 commits were replayed onto
`7da301aa` (v0.10.32) with new hashes. One conflict, the `ci.yml` comment
block (`host_fixture` vs `host_rust`), resolved as main's file with this
PR's fixture move. `.tickets/pr117-followup.md` is out of the PR's diff: it
arrived with #119's squash and no commit of this branch ever touched it, so
the rebase makes it main's, where it stays as #119's record (say if you
want it deleted outright). Nothing pushed; the CI half of the test bar is
the push's.

| Finding | Commit | What changed | Test |
| --- | --- | --- | --- |
| **B1** workflow invalid, fixture never ran | `885572e7` | The `fixture` job's job-level `env` read `${{ env.DART_SDK_VERSION }}` (not allowed there); it now repeats the workflow-level expression. | actionlint 1.7.12, downloaded and checksum-verified: clean on `dart-embedder.yml`, `ci.yml`, `release.yml` — before the fix, exactly the two errors at `dart-embedder.yml:219-220`. The run on CI is the push's. |
| **B2** rebase onto main | (the rebase) | Above. | — |
| **S1** publish replaces `dart-embedder-3.14.0` | `d1157327` | A recipe tag. `build_dart_embedder.sh --tag` (default the SDK tag; refuses another SDK); `dart-embedder.yml` has a `release_tag` input (default `3.14.0-ffi1`) and a `BUNDLE_TAG` env for every *name*, `DART_SDK_VERSION` staying what setup-dart installs; `release.yml` pins `DART_EMBEDDER_TAG: 3.14.0-ffi1`; dry-run script default and the two READMEs. | The script's refusal path (`--tag 3.14.1`, `--tag ffi1` → exit 2 naming the SDK); actionlint clean. |
| **S2** half-written pragma pair crashes | `e40307a5` | `getWasmImportPragma` requires both pragmas for the pair: an `ArgumentError` naming the one present, the one missing, the procedure and its file. | `host/testdata/c_fixture/dart/tool/pragma_pair_test.sh` (new, in the fixture job): only `wasm:import-module` → named; only `wasm:import-name` → named; both → compiles. Against the pre-fix bundle snapshot the same script fails ("only_module.dart compiled"). |
| **S3** allocator checks are asserts | `e40307a5` | Both are `StateError`s with the cause, like `_convertBuiltinFieldValue`. | Cannot be unit-tested in product semantics; the checks are hard errors in every build, product snapshot included. |
| **S4** PR description | [comment](https://github.com/nmfisher/tina/pull/118#issuecomment-7773281150) | Posted as a comment (the brief allowed a comment or a body edit): the five patch files, the allocator change, the memory provider and `check_address_space`, the fixture move, the recipe tag, the history. | — |
| **Nits** | `7ca198be` | `check_link` names what the merge cannot carry: a memory under another name, a function named `memory`, a global/table export. `check_address_space`'s early return says why it cannot fire for a dart2wasm program. Upstreaming note in the toolchain README. | Three cases in `componentize_test.rs`; 34/34. The standalone CLI includes the same `mod.rs`; the 12 packaging cases and the sibling case still pass through it. |

**S1 — the choice.** A distinct tag, not a sha256 pin: a pin cannot name a
bundle that exists only after the merge's own publish (it would need a
second PR), and the tag carries the meaning — `3.14.0-ffi1` is "the
3.14.0 SDK's dart2wasm with the FFI/WasmI32 patch". The unpatched
`dart-embedder-3.14.0` assets stay as they were, and an older tina release
rebuilt from its own tag keeps its own pin and gets what it shipped with.
The suffix is bumped deliberately with the patch (the READMEs say so).

**The patch.** Regenerated from the SDK checkout (tag 3.14.0 + patch + the
S2/S3 edits): only the `util.dart` and `code_generator.dart` hunks differ
from the previous patch, and it applies cleanly to the pristine tag files
(`git apply --check` after reverting them). The product snapshot was
rebuilt incrementally (`ninja dart2wasm_product.snapshot`, seven steps) and
the whole fixture job run against it, in the job's order: 12 packaging
failure cases PASS, pragma pair PASS, sibling case PASS, native `dart test`
3/3, pass condition — native AOT and Wasm agree on the 8 values, the
`WasmI32` constructor case included — componentizer 34/34, standalone CLI
6/6.

**Upstreaming.** No dart-lang/sdk issue covers these fixes; the nearest are
#53570 (import pragma parsing) and #64255 (shared-memory imports), both
closed — the toolchain README says **open one** and links both.

**Remainders.** As above, plus: the upstream issue to open.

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
# the `fixture` job's steps, in order:
host/testdata/c_fixture/dart/tool/link_failure_cases.sh   # 12 failure cases
host/testdata/c_fixture/dart/tool/pragma_pair_test.sh     # the half-written import pair
host/testdata/c_fixture/dart/tool/sibling_order_test.sh
(cd host/testdata/c_fixture/dart && dart pub get --enforce-lockfile && dart test -r expanded)
host/testdata/c_fixture/dart/tool/wasm_test.sh            # the pass condition
cargo test --manifest-path host/Cargo.toml --test componentize_test
cargo test --manifest-path host/crates/tina_componentize/Cargo.toml
```

The bundle is `build/dart-embedder/libtina_dart_compiler-deps-3.14.0-<target>/`
(the tarball's contents). Without `DART2WASM_SNAPSHOT` the scripts use the
SDK's own unpatched snapshot, whose FFI transform splits the asset id at
the wrong dot (module `package:c_fixture/src/c_fixture_native`, name
`dart.fix_free`); the packaging step refuses it — `the program imports
package:c_fixture/src/c_fixture_native.dart.fix_free, which no module
provides: pass the providing module with --module <name>=<file>` — never
silently.

## Files

- `host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch`
  — the SDK patch (step 4).
- `host/toolchain/build_dart_embedder.sh`,
  `host/toolchain/dart_embedder/assemble_bundle.sh`,
  `host/toolchain/dart_embedder/README.md` — both patches applied
  drift-fail; the dart2wasm snapshot built and shipped in the bundle.
- `host/src/componentize/{mod.rs,core.rs,component.rs}` — the memory
  provider resolved by rule (`memory_providers`, `check_link`,
  `patch_imports`, `assemble`), the address-space check
  (`check_address_space`), `Linker::memory_argument`; `shared_memories`
  in the report.
- `host/testdata/c_fixture/` — the C fixture (`fix_count`'s out-parameter
  is `int32_t`), the single `@Native` binding file, the wasm app with the
  `WasmI32` constructor case, the native AOT app, `build.sh` (#119's
  strict build), `build_wasm.sh` (`--enable-experimental-ffi`,
  `DART2WASM_SNAPSHOT`/`PLATFORM_DILL`, builds the C module first),
  `wasm_test.sh` (both backends compared), `link_failure_cases.sh`
  (twelve, on the asset-id module name), `pragma_pair_test.sh` (the
  half-written import pair, refused by name), `sibling_order_test.sh`.
- `host/tests/componentize_test.rs` (34), `host/crates/tina_componentize/
  tests/cli.rs` (6) — the link checks, the memory provider, the address
  space, the merge's three refusals, the CLI's failure behavior over
  stale artifacts.
- `.github/workflows/dart-embedder.yml` — the `fixture` job (the whole
  pipeline), the trigger paths, `publish` gated on it;
  `.github/workflows/ci.yml` — `host_rust` (the host crate's Rust tests);
  `tool/repository/bin/select_packages.dart` — its selection.
