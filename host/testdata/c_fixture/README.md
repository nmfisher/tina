# C fixture — Dart calls C through Wasm (PR 1)

A tiny C library with the two shapes the dart_notcurses bindings use
(`docs/dart-calls-c-wasm-p1-binding-survey.md`):

| Function | Shape it proves |
|---|---|
| `int32_t fix_count(const char *utf8, size_t *out_len)` | a UTF-8 string into C, with an out-parameter C writes and Dart reads back |
| `int32_t fix_fill(fix_record *out, int32_t count)` | a caller-allocated struct with mixed-type fields (`int32`, `double`, `bool`) |
| `void *fix_malloc(size_t)` / `void fix_free(void *, size_t)` | allocation in the C module's linear memory |

## Build

```sh
./build.sh
```

Two outputs:

- `build/native/libfixture.so` — the native reference, linked by
  `dart/hook/build.dart` for `dart test`.
- `build/wasm32-unknown-unknown/release/fixture.wasm` — the wasm32 core
  module. Same target triple and directory layout as the runtime helpers
  the component builds link (`target/wasm32-unknown-unknown/release/`
  in the wasm.dart checkout).

The wasm32 module is freestanding: no WASI, no libc, no `_start`. Its
only imports are the runtime helpers' allocator and memory, which the
componentizer wires to the `libc` instance:

```
(import "env" "memory" (memory 2))
(import "env" "dart_realloc" (func ...))
(import "env" "dart_free" (func ...))
```

`fix_malloc` therefore allocates from the same linear memory the Dart
module reads and writes, which is what makes a pointer returned by C
meaningful on the Dart side.

## The Dart binding

`dart/` is the `c_fixture` package. One public API (`fixture.count`,
`fixture.fill`), two backends selected by a conditional import:

- `lib/src/c_fixture_native.dart` — `dart:ffi` `@Native` externals over
  the shared library, loaded through `@DefaultAsset` (the dart_notcurses
  style; no `DynamicLibrary.open`).
- `lib/src/c_fixture_wasm.dart` — `@pragma('wasm:import', 'fixture.*')`
  externals over the wasm32 module, with raw reads and writes through
  `package:wasm_components`'s `memory` (the runtime helpers' memory).

Both backends allocate the string and the struct with `fix_malloc` and
free them with `fix_free`; the wasm backend allocates in the C module's
linear memory.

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
(count 0, ratio 8, ok 16) through the C ABI — the same offsets the wasm
backend reads.

## The wasm pipeline (step 3)

`dart/tool/wasm_test.sh` is the CI-able invocation. It runs the whole
chain and checks the recorded values:

```sh
# from the repository root, with the pinned Dart 3.14 SDK on PATH:
(cd host/crates/tina_componentize && cargo build --release)
(cd host && cargo build -p tina-wasm-host --bin tina-case-runner)
host/testdata/c_fixture/dart/tool/wasm_test.sh
```

The chain:

1. `build.sh` compiles `fixture.c` to the wasm32 core module
   (`build/wasm32-unknown-unknown/release/fixture.wasm`).
2. `dart/tool/build_wasm.sh` runs dart2wasm on `bin/fixture_app.dart`
   (the same flag set `wasm_tools`' compiler uses) and hands the core
   module to `tina-componentize` with `--module fixture=...`.
3. `tina-componentize` (host/src/componentize, the packaging tool)
   instantiates the C module against the runtime helpers' memory and
   allocator, then instantiates the Dart program with `libc`, the
   `component` instance, and `fixture` — the Dart side's
   `@pragma('wasm:import', 'fixture.fix_count')` resolves to the C
   module's export.
4. `tina-case-runner` (Wasmtime) runs the component. The guest records
   the values through the `wasmdart:tests` result collector and
   `wasm_test.sh` compares them with the native reference.

Expected output ends with:

```text
PASS: 8 recorded values match the native reference
```

