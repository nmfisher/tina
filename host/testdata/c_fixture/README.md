# C fixture — Dart calls C through Wasm (PR 1, extended by PR 2 and its follow-up)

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
declarations, runs that under the case runner, and compares the records.
It needs the patched dart2wasm (below):

```sh
# from the repository root, with the pinned Dart 3.14 SDK on PATH and the
# embedder bundle's dart2wasm/ directory (DART2WASM_SNAPSHOT, PLATFORM_DILL):
cargo build --release --manifest-path host/crates/tina_componentize/Cargo.toml
cargo build --manifest-path host/Cargo.toml --bin tina-case-runner
host/testdata/c_fixture/dart/tool/wasm_test.sh
```

The chain:

1. `build.sh` compiles `fixture.c` to the wasm32 core module
   (`build/wasm32-unknown-unknown/release/fixture.wasm`), freestanding
   (above). It runs on every normal build — packaging consumes what the
   source says now, not an artifact an earlier build left behind — and its
   failure stops the script even when an old module exists. An explicitly
   supplied `C_MODULE=<file>` overrides it (a prebuilt module);
   `SKIP_BUILD=1` in `wasm_test.sh` is the explicit reuse of an
   already-packaged component.
2. `dart/tool/build_wasm.sh` runs dart2wasm — the patched snapshot — on
   `bin/fixture_app.dart` with `--enable-experimental-ffi` and hands the
   core module to `tina-componentize` with
   `--module package:c_fixture/src/c_fixture_native.dart=...` (the asset
   id, exactly as the core module imports it).
3. `tina-componentize` (host/src/componentize, the packaging tool)
   validates the whole link first — module names, every import on every
   edge, the instantiation order, the address space (below), the
   shared-memory layout — then instantiates the C module against the
   runtime helpers' memory and allocator, and instantiates the Dart
   program with `libc`, the `component` instance, the module named by the
   asset id, and `ffi` — dart:ffi's `ffi.memory` import is passed the
   runtime helpers' instance, the same shared linear memory the C module
   was instantiated with. An invalid link fails here, naming the cause,
   and leaves no output component behind. The outputs are rebuilt
   atomically: a previous component and report at the `--output`/
   `--report` paths are removed before the link is attempted, so a failed
   rebuild to the same paths leaves neither (the `stale-path` case,
   below).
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

`DART2WASM_SNAPSHOT` and `PLATFORM_DILL` name the dart2wasm snapshot
`build_wasm.sh` runs and its platform dill. The SDK's own work for
everything except the two constructs the patch fixes (a dotted asset id
and the `WasmI32` constructor) — with the stock snapshot the packaging
step fails on `ffi.memory`'s provider or on the split asset id, never
silently; the patched ones come from
`host/toolchain/build_dart_embedder.sh` (the bundle ships them under
`dart2wasm/`).

Other overrides: `DART` (a full 3.14.x SDK), `WASM_CC` (default `clang`,
must target wasm32), `TINA_COMPONENTIZE`, `CASE_RUNNER`,
`CASE_RUNNER_TIMEOUT`, `RUNTIME_HELPERS`, `OUT`, `NATIVE_DIR` and `WORK`.

## The packaging failure cases

```sh
host/testdata/c_fixture/dart/tool/link_failure_cases.sh
host/testdata/c_fixture/dart/tool/sibling_order_test.sh
```

`link_failure_cases.sh` runs twelve invalid links through the public CLI,
against the real program's imports, and requires each to fail at the
packaging boundary, name the offender and leave neither an output
component nor a report behind: a missing export, an unresolved
`env.strlen` (the missing second import from a valid provider), a
duplicate module name, a reserved name (`libc`), a dependency cycle, a
wrong signature, an incompatible memory type, a self-import, and the
shared-memory collision (below) — the pair and a single unsafe module on
its own — plus the two review-round cases: **`private-memory`** (the
fixture built without `--import-memory`: the module defines its own
memory, so the pointers Dart passes would be out of bounds inside it —
the address space, below) and **`stale-path`** (a failed rebuild over a
REAL previous run: the successful component and report at the same paths
must be gone after the failure). Every case is a rebuild to the same
paths a previous run used: stale files sit at the output paths before
the CLI runs and must be gone after it fails.

`sibling_order_test.sh` is the positive counterpart: a stateless sibling
and the stackless fixture, passed in REVERSE dependency order, package
and execute correctly (the same values as the native reference: `6 /
divisor() = 3.0`, and the constructor case).

## The import pragma pair

```sh
host/testdata/c_fixture/dart/tool/pragma_pair_test.sh
```

The compile side of the same boundary. dart2wasm spells a Wasm import
either as the one-string `wasm:import` `'<module>.<name>'` or as the pair
`wasm:import-module` / `wasm:import-name` — the form the FFI transform
emits for `@Native`, whose module name (the asset id) contains dots. A
member carrying only one of the pair used to read as an import with no
name and crash the compiler later on a null; the patched dart2wasm now
refuses it by name. Three compiles with the patched snapshot, the flag set
`build_wasm.sh` uses: only `wasm:import-module` fails naming
`wasm:import-name` as missing and the procedure; only `wasm:import-name`
is the mirror image; both compile (review round 3, S2).

## The address space

The program's pointers — dart:ffi `Pointer<T>` values, i32 addresses —
are addresses in the memory its FFI loads and stores go through:
`ffi.memory`, which the packaging step resolves to the runtime helpers'
memory, the one memory every C module is instantiated against. That
resolution does not depend on the name `ffi`: a memory the program
imports under any module name other than the runtime helpers' own
(`libc`/`env`) resolves to the runtime memory provider, and the import
is validated against it.

A C module is only usable behind those pointers if its own loads and
stores hit the SAME memory: it must import it from the runtime helpers
(`-Wl,--import-memory`, as `build.sh` builds the fixture). A module that
defines a memory of its own has a different address space — a pointer
`fix_malloc` returns from the runtime allocator is out of bounds or
wrong inside it. The review's reproduction: the fixture rebuilt without
`--import-memory` packaged fine, reported the shared `ffi.memory`, and
the case runner trapped (`memory fault at wasm address 0x110110 in
linear memory of size 0x10000`) in `fix_count`. It is now a packaging
failure naming the module, its memory and the pointer memory:
`extra module ... defines its own linear memory (memory 0), but the
program's pointers address the shared runtime memory (it imports
ffi.memory ...)`. The `private-memory` case is the proof.

A program that imports no memory (not a dart2wasm program: it imports
its own heap) passes no pointers into a module, so for it a
self-contained module is fine.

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
nothing. A module that defines its own memory is outside this contract
(it is not shared) — and behind a program that imports a memory it is
rejected by the address-space check instead. The supported subset is the
stackless, data-free module on the caller's buffers and the runtime
allocator — the fixture as `build.sh` builds it. Several C sources that
need to share data or call each other should be linked into ONE module
with wasm-ld, which resolves the C-to-C layout; that module must still
satisfy the contract. Coordinated placement (a relocating loader, or
disjoint data/stack ranges reserved through the runtime allocator) is
outside this contract.

## CI

The whole pipeline runs in `.github/workflows/dart-embedder.yml`'s
`fixture` job, the one place it can: the `@Native` declarations need the
patched dart2wasm, which that workflow's `build` job makes and hands
over as an artifact (never a stale release). In its order: the failure
cases, the sibling case, the native reference test, the pass condition,
then the componentizer's Rust tests. `ci.yml` keeps the host crate's
Dart-free Rust tests in `host_rust`; a `host_fixture` job there could
only run the stock compiler, which the fixture cannot use.
