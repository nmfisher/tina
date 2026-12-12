# C fixture — Dart calls C through Wasm (PR 1, extended by PR 2)

A tiny C library with the two shapes the dart_notcurses bindings use
(`docs/dart-calls-c-wasm-p1-binding-survey.md`):

| Function | Shape it proves |
|---|---|
| `int32_t fix_count(const char *utf8, int32_t *out_len)` | a UTF-8 string into C, with an out-parameter C writes and Dart reads back |
| `int32_t fix_fill(fix_record *out, int32_t count)` | a caller-allocated struct with mixed-type fields (`int32`, `double`, `bool`) |
| `void *fix_malloc(size_t)` / `void fix_free(void *, size_t)` | allocation in the C module's linear memory |

## Build

```sh
./build.sh          # WASM_CC=clang CC=cc by default
```

Two outputs:

- `build/native/libfixture.so` — the native reference, linked by
  `dart/hook/build.dart` for `dart test` (the hook compiles its own
  library; this one is the script's reference build).
- `build/wasm32-unknown-unknown/release/fixture.wasm` — the wasm32 core
  module. Same target triple and directory layout as the runtime helpers
  the component builds link (`target/wasm32-unknown-unknown/release/`
  in the wasm.dart checkout).

The wasm32 module is freestanding C — `-ffreestanding -nostdlib`, no
WASI, no libc, no `_start`, and no stack (`-Wl,-z,stack-size=0`: the
fixture runs on the caller's buffers and the runtime allocator). Its
only imports are the runtime helpers' allocator and memory, which the
componentizer wires to the `libc` instance:

```
(import "env" "memory" (memory 1))
(import "env" "dart_realloc" (func ...))
(import "env" "dart_free" (func ...))
```

The link is pinned twice, and the script verifies the result:

- `-ffreestanding` keeps the compiler from emitting libc calls — a hosted
  build turns the byte-count loop into `strlen` at `-O2` on newer Clang,
  which then has no provider (Wasmtime: `env` lacks `strlen`);
- `-Wl,--allow-undefined-file=build/imports.allow` fails the link on any
  undefined symbol beyond the two allocator imports instead of leaving
  it for the componentizer;
- the four ABI functions are exported explicitly (`--export=fix_*`), so
  the export set is the ABI and nothing else;
- a python check parses the module and requires the import set to be
  exactly `env.memory`, `env.dart_realloc`, `env.dart_free` and all four
  ABI functions to be exported — a mismatch fails the build.

`fix_malloc` therefore allocates from the same linear memory the Dart
module reads and writes, which is what makes a pointer returned by C
meaningful on the Dart side.

## The Dart binding: one set of declarations, two backends

`dart/` is the `c_fixture` package. One public API (`fixture.count`,
`fixture.fill`) and ONE binding file — the same `@Native` FFI
declarations the native reference test uses:

- `lib/src/c_fixture_native.dart` — `dart:ffi` `@Native` externals over
  `fixture.c`, loaded through `@DefaultAsset` (the dart_notcurses style;
  no `DynamicLibrary.open`).

On a native build they resolve through the `@DefaultAsset` code asset.
Under dart2wasm they lower to core imports named
`<asset id>.<symbol>` (`package:c_fixture/src/c_fixture_native.dart.fix_count`,
...) with `Pointer<T>` passed as a wasm32 address in the shared linear
memory. That is what the dart2wasm patch is for:

- `host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch`
  — the FFI transform spells the import module/name as a pair
  (`wasm:import-module` / `wasm:import-name`) so a dotted asset id (the
  ffigen `package:x/x.dart` default) is not split at the wrong dot; and
  the `WasmI32` constructor body reads `this`'s fields off the struct
  instead of off the unboxed `i32` (an invalid core module — PR 1
  worked around it with `WasmI32.fromInt`).
- `--enable-experimental-ffi` — the dart2wasm flag that admits
  `dart:ffi` and runs the FFI transform. `dart/tool/build_wasm.sh`
  passes it.

The declarations allocate the string and the struct with `fix_malloc`
and free them with `fix_free`, so on wasm the allocations land in the C
module's linear memory — the same memory the dart:ffi loads and stores
read.

## Native reference test

```sh
cd dart
dart pub get
dart test
```

Expected values:

- `fixture.count('héllo')` → `CountResult(codePoints: 5, byteLength: 6)`
  (the `é` is two bytes in UTF-8);
- `fixture.fill(6)` → `RecordResult(count: 6, ratio: 3.0, ok: true)`;
- `fixture.fill(0)` → `RecordResult(count: 0, ratio: 0.0, ok: false)`.

The test also pins `sizeof(fix_record) == 24` and the field offsets
(count 0, ratio 8, ok 16) through the C ABI — the same offsets the
`Pointer<FixtureRecord>` field accesses read on wasm.

## The wasm pipeline (the pass condition)

`dart/tool/wasm_test.sh` is the single entry point. It builds the C
module from current source, builds the native AOT app
(`bin/fixture_native_app.dart`, `dart build cli` — the hook-built
library) and runs it, compiles the Dart component from the same
declarations, runs that under the case runner, and compares the records:

```sh
# from the repository root, with the pinned Dart 3.14 SDK on PATH:
cargo build --release --manifest-path host/crates/tina_componentize/Cargo.toml
cargo build --manifest-path host/Cargo.toml --bin tina-case-runner
host/testdata/c_fixture/dart/tool/wasm_test.sh
```

The wasm chain:

1. `build.sh` compiles `fixture.c` to the wasm32 core module
   (`build/wasm32-unknown-unknown/release/fixture.wasm`). It runs on
   every normal build — packaging consumes what the source says now, not
   an artifact an earlier build left behind — and its failure stops the
   script even when an old module exists. An explicitly supplied
   `C_MODULE=<file>` overrides it (a prebuilt module); `SKIP_BUILD=1` in
   `wasm_test.sh` is the explicit reuse of an already-packaged component.
2. `dart/tool/build_wasm.sh` runs dart2wasm on `bin/fixture_app.dart`
   with `--enable-experimental-ffi` and hands the core module to
   `tina-componentize` with
   `--module package:c_fixture/src/c_fixture_native.dart=...`.
3. `tina-componentize` (host/src/componentize, the packaging tool)
   validates the whole link first — module names, every import on every
   edge, the instantiation order, the shared-memory layout — then
   instantiates the C module against the runtime helpers' memory and
   allocator, and instantiates the Dart program with `libc`, the
   `component` instance, and the module named by the asset id — the
   Dart side's `@Native` import resolves to the C module's export of
   the same name. dart:ffi's `ffi.memory` import is wired to
   `libc.memory`, the same shared linear memory. An invalid link fails
   here, naming the cause, and leaves no output component behind. The
   outputs are rebuilt atomically: a previous component and report at
   the `--output`/`--report` paths are removed before the link is
   attempted, so a failed rebuild to the same paths leaves neither (the
   `stale-path` case, below).
4. `tina-case-runner` (Wasmtime) runs the component, under a timeout
   (`CASE_RUNNER_TIMEOUT`, default 300 s). The guest records the values
   through the `wasmdart:tests` result collector; its second case
   exercises the `WasmI32` constructor the SDK patch fixes. The case
   runner needs no Tina config — its HOME is an empty directory for the
   run, so the proof is the same on a clean CI machine and on a dev box
   with a `~/.tina/config` (a config that is there is mounted; none is
   required).
5. `wasm_test.sh` compares the wasm records with the native AOT
   records and the expected eight values.

Expected output ends with:

```text
native AOT: 8 recorded values match the reference
wasm: 8 recorded values match the native reference
wasm: the WasmI32 constructor case recorded the value (the dart2wasm patch is in effect)
PASS: native AOT and Dart/Wasm agree on the 8 recorded values
```

Overrides: `DART` (a full 3.14.x SDK), `WASM_CC` (default `clang`, must
target wasm32), `DART2WASM_SNAPSHOT` / `PLATFORM_DILL` (see below),
`TINA_COMPONENTIZE`, `CASE_RUNNER`, `CASE_RUNNER_TIMEOUT`,
`RUNTIME_HELPERS`, `OUT`, `NATIVE_DIR` and `WORK`.

## The packaging failure cases

```sh
host/testdata/c_fixture/dart/tool/link_failure_cases.sh
host/testdata/c_fixture/dart/tool/sibling_order_test.sh
```

`link_failure_cases.sh` runs eleven invalid links through the public CLI
and requires each to fail at the packaging boundary, name the offender
and leave neither an output component nor a report behind: a missing
export, an unresolved `env.strlen` (the missing second import from a
valid provider), a duplicate module name, a reserved name (`libc`), a
dependency cycle, a wrong signature, an incompatible memory type, a
self-import, and the shared-memory collision (below) — the pair and a
single unsafe module on its own. Every case is a rebuild to the same
paths a previous run used: stale files sit at the output paths before
the CLI runs and must be gone after it fails. The `stale-path` case is
the explicit one — a REAL successful packaging first (a component and a
success report), then the failing rebuild over them; both must be gone.

`sibling_order_test.sh` is the positive counterpart: a stateless sibling
and the stackless fixture, passed in REVERSE dependency order, package
and execute correctly (the same eight values, `6 / divisor() = 3.0`).

## The shared-memory layout

The runtime helpers export one linear memory and the allocator; every C
module is instantiated against them, so the modules share that memory.
Nothing coordinates placement between independently linked modules, and
the packaging step rejects the layouts that can collide — in any module
that imports a memory:

- **an active data segment** (static data written at a fixed offset at
  instantiation). The review's reproduction: `base.c` keeps
  `volatile int value = 2`, the fixture keeps `volatile int minimum = 3`
  and divides by the sibling's value — both data segments landed on byte
  1024, the second initializer overwrote the first, and the case runner
  recorded `6 / 3 = 2.0` instead of `3.0`;
- **a linear stack** (a mutable global the code reads or writes — the
  stack-pointer convention).

Both checks read the actual module structure (the data section, the
globals, the code), so a stripped build is checked the same way; the
`-z,stack-size=0` flag, a symbol name or a count of modules proves
nothing. A module that defines its own memory is not shared and is not
checked. The supported subset is the stackless, data-free module on the
caller's buffers and the runtime allocator — the fixture as `build.sh`
builds it. Several C sources that need to share data or call each other
should be linked into ONE module with wasm-ld, which resolves the
C-to-C layout; that module must still satisfy the contract. Coordinated
placement (a relocating loader, or disjoint data/stack ranges reserved
through the runtime allocator) is outside this contract.

`missing_export_test.sh` is the export check through the real pipeline:
it renames the C module's `fix_count` export (the packaging-regression
shape: a symbol the Dart side imports but the linked module no longer
provides) and requires the packaging step to fail naming the symbol:

```sh
host/testdata/c_fixture/dart/tool/missing_export_test.sh
```

```text
PASS: the missing export fails at componentize time and names the symbol
```

`DART2WASM_SNAPSHOT` and `PLATFORM_DILL` name the dart2wasm snapshot
`build_wasm.sh` runs and its platform dill. The SDK's own work for
everything except the two constructs the patch fixes (a dotted asset id
and the `WasmI32` constructor); the patched ones come from
`host/toolchain/build_dart_embedder.sh` (the bundle ships them under
`dart2wasm/`).
