---
id: pr1-dart-calls-c-wasm
status: closed
deps: []
links: []
created: 2026-12-11T00:00:00Z
type: report
priority: 1
assignee: Nick Fisher
tags: [wasm, dart2wasm, ffi, componentize, notcurses]
---

# PR 1 — Dart calls a bundled C/Wasm library (steps 1–3)

Branch: `asb/dart-calls-c-wasm-p1`, cut from `origin/main` (`d0be230f`,
Release v0.10.28). Nothing pushed. Commits are per step, plus this
report.

**Result: PASS.** The assembled Dart app runs under Wasmtime (the repo's
`tina-case-runner`), sends `héllo` to the C module, and reads back
`codePoints 5 / byteLength 6` and the expected struct fields. The native
reference test asserts the same values from the same public API.

## Step 1 — what the bindings use

Full survey: `docs/dart-calls-c-wasm-p1-binding-survey.md`. The two
constructs, verified against `packages/dart_notcurses` at `3096ccd`:

- **UTF-8 string into C** — `Plane.putStr` (`lib/src/plane.dart:406`):
  `value.toNativeUtf8()` (package:ffi, `malloc`, NUL-terminated UTF-8),
  `.cast<ffi.Char>()`, passed to a `@Native` external
  (`ncplane_putstr(Pointer<ncplane>, Pointer<Char>)`), then
  `allocator.free` (`calloc`, i.e. libc `free`). The pointer is borrowed
  for one synchronous call.
- **Fields out of a C struct** — `Notcurses.get` + `Key`
  (`lib/src/notcurses.dart:494`, `lib/src/key.dart:315`): the struct is
  caller-allocated with `calloc<ncinput>()` (zeroed), C fills it through
  `notcurses_get(..., Pointer<ncinput>)`, Dart reads `ptr.ref.id`,
  `ptr.ref.x`, `ptr.ref.utf8[i] & 0xff`, and cleanup is a
  `NativeFinalizer` backstop plus an explicit `destroy()` that detaches it
  and calls `allocator.free`.

The bindings load through `@DefaultAsset` + `@Native` with no
`DynamicLibrary.open`; the fixture copies that style.

The survey reduces this to five requirements for PR 2's dart2wasm patch:
stable `wasm:import` module names, one shared linear memory, raw
loads/stores at pointer offsets, allocation through the C module's
allocator, and synchronous scalar/pointer calls.

## Step 2 — C fixture and native reference

Files: `host/testdata/c_fixture/fixture.[ch]`, `build.sh`,
`dart/` (the `c_fixture` package).

`fix_count(const char *utf8, size_t *out_len)` counts UTF-8 code points
and writes the byte count back; `fix_fill(fix_record *out, int32_t count)`
writes an `int32` (count), a `double` (count / 2), and a `bool`
(count > 0) into a caller-allocated 24-byte struct. `fix_malloc` /
`fix_free` allocate in the module's linear memory (native: libc
`malloc`/`free`; wasm32: the runtime helpers' `dart_realloc`/`dart_free`).

Native reference (`dart test`, 3 tests, all pass):

```text
00:00 +0: test/fixture_native_test.dart: passes a UTF-8 string into C and reads the byte count back
00:00 +1: test/fixture_native_test.dart: reads mixed-type fields out of a caller-allocated struct
00:00 +2: test/fixture_native_test.dart: the struct layout is the one the wasm backend reads
00:00 +3: All tests passed!
```

The layout test pins `sizeof(fix_record) == 24` and the offsets
(count 0, ratio 8, ok 16) through the C ABI — the same offsets the wasm
backend reads.

## Step 3 — wiring the Wasm modules

### What the wasm32 build required

`clang --target=wasm32 -O2 -nostdlib -Wl,--no-entry -Wl,--export-all
-Wl,--import-memory -Wl,--allow-undefined`, output at
`build/wasm32-unknown-unknown/release/fixture.wasm` (the same target
triple and directory layout as the runtime helpers the component builds
link). No WASI, no libc, no `_start`; the module's only imports are:

```text
(import "env" "memory" (memory 2))
(import "env" "dart_realloc" (func (param i32 i32 i32 i32) (result i32)))
(import "env" "dart_free" (func (param i32 i32 i32)))
(export "fix_malloc" ...)
(export "fix_free" ...)
(export "fix_count" ...)
(export "fix_fill" ...)
```

`fix_malloc` therefore allocates from the same linear memory the Dart
module reads and writes; a pointer returned by C is meaningful on the
Dart side.

### What the packaging tool needed

The packaging tool is `host/src/componentize`, the in-process
componentizer the host's compile service runs. It was extended, and
exposed as a standalone binary `host/crates/tina_componentize` so the
build pipeline (and CI) can run it without building the whole wasmtime
host.

- `Inputs.extra_modules: &[ExtraModule]` — one core module per import
  module name. `patch_imports` keeps a program import whose module names
  an extra module, after checking that the module exports a function of
  that name with the same core signature (a missing export fails at
  componentize time, not at instantiation).
- `assemble` instantiates extra modules in dependency order, against the
  instances they name: another extra module by name, or `libc`/`env` for
  the runtime helpers. The program is instantiated last with `libc`, the
  `component` instance, and one instance per extra module under its name.
  The symbol-to-module mapping is the import module name in the Dart
  source; there is no hand-written glue and no per-function host wrapper.
- The Rust port also needed the pieces the async `wasmdart:tests` world
  uses that the plugin path never exercised: `TaskReturn`, the
  `canon waitable-set.*`, `canon subtask.*`, `canon context.set`, and the
  `canon future<void>.*` primitives; the wasi:clocks imports
  (`monotonic-clock.wait-for`, plus `now`/`get-resolution`/system clock/
  timezone when used); and versionless WIT package names
  (`wasmdart:tests` in `host/world.wit`). Clock admission is gated by
  `Inputs.admit_clocks`: the compile service keeps the old refusal (the
  packaged host does not admit `wasi:clocks`), the standalone tool admits
  them because the case runner serves them through WASI p3.

The Dart side gives the fixture explicit declarations:
`@pragma('wasm:import', 'fixture.fix_count')`, `...fix_fill`,
`...fix_malloc`, `...fix_free`. The wasm backend reads and writes the
shared memory through `package:wasm_components`'s `memory`
(`libc.memory`), allocating the string and the struct with `fix_malloc`.

### dart2wasm 3.14.0 finding (relevant to PR 2)

`dart2wasm` miscompiles the `WasmI32` **constructor body**: a program
that calls `WasmI32(runtimeValue)` emits

```wat
(func $"new WasmI32 (constructor body)" (param $this (ref 40))
  (local $preciseThis i32) (local i64)
  local.get $this
  ref.cast (ref 4)
  struct.get 4 1
  local.set $preciseThis
  local.get $preciseThis   ;; should be $this
  struct.get 40 2           ;; type mismatch: expected ref, found i32
  ...
)
```

and the core module fails validation (`wasm-tools validate` and wasmtime
both reject it). The workaround is the style the generated bindings
already use: `WasmI32.fromInt(runtimeValue)` instead of the constructor.
With that change the core module validates and the component runs. This
is a dart2wasm bug PR 2 will have to account for when patching the
compiler.

## Pass/fail against the step-3 condition

Command (CI-able, one script):

```sh
host/testdata/c_fixture/dart/tool/wasm_test.sh
```

Actual output:

```text
component: /workspace/host/testdata/c_fixture/build/app.component.wasm
core module: 481737 bytes
component: 502306 bytes
imports: wasmdart:tests/result-collector, wasi:random/insecure@0.3.0, wasi:cli/types@0.3.0, wasi:cli/stdout@0.3.0, wasi:clocks/monotonic-clock@0.3.0, wasm:dart/trace@1.0.0
...
extra modules: fixture
wasm boot: compiled from embedded bytes (0.144s)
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
PASS: 8 recorded values match the native reference
```

The eight values are, in order: `count('héllo').codePoints = 5`,
`.byteLength = 6` (the `é` is two bytes), `fill(6).count = 6`,
`.ratio = 3.0`, `.ok = true`, `fill(0).count = 0`, `.ratio = 0.0`,
`.ok = false` — the same values the native test asserts.

## Surfaced decisions and gaps

1. **Branch name.** The brief names `asb/dart-calls-c-wasm-p1`; the
   workspace had `asb/asb-dart-calls-c-wasm-p1` checked out at the same
   commit. Work is committed on the branch the brief names, cut fresh
   from `origin/main`; the pre-existing branch was fast-forwarded to the
   same commits so either name resolves to the work. Nothing was pushed.
2. **Runtime.** "Under Wasmtime" is the repo's `tina-case-runner`, not the
   stock `wasmtime` CLI: the component imports `wasm:dart/trace` and uses
   `future.write`, which the stock CLI cannot host (the latter needs the
   component-model more-async-builtins feature the host's compile profile
   enables). The case runner serves both.
3. **Rust port gaps.** The in-process componentizer had not exercised the
   async tests world (`TaskReturn`, the waitable/subtask/future canon
   primitives, clocks, versionless packages). Those were ported from the
   Dart componentizer; plugin admission keeps its clock refusal through
   `admit_clocks: false`.
4. **dart2wasm `WasmI32` constructor bug** (above). Not worked around in
   the compiler; the fixture uses `WasmI32.fromInt`, which is also the
   generated-bindings style.
5. **No missing-export test** was added, per the brief: that failure case
   is PR 2's job.

## Reproduce

```sh
# toolchain (one-time):
#   Dart 3.14.0 stable SDK on PATH (or DART=...)
#   rustup + cargo; the pinned wasm.dart checkout (for witgen, optional)
#   wasm-tools (inspection only)

(cd host/crates/tina_componentize && cargo build --release)
(cd host && cargo build -p tina-wasm-host --bin tina-case-runner)
host/testdata/c_fixture/dart/tool/wasm_test.sh
```

## Files

- `docs/dart-calls-c-wasm-p1-binding-survey.md` — step 1.
- `host/testdata/c_fixture/` — the C fixture, both build rules, the Dart
  package (native + wasm backends), the WIT world, the generated
  bindings/ABI, the wasm pipeline scripts, and the native test.
- `host/src/componentize/` — the packaging-tool extension.
- `host/crates/tina_componentize/` — the standalone packaging tool.
- `host/src/compile_service.rs` — passes the new `Inputs` fields
  (`extra_modules: &[]`, `admit_clocks: false`), unchanged behavior for
  plugin builds.
