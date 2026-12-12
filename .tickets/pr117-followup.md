---
id: pr117-followup
status: closed
deps: [pr1-dart-calls-c-wasm]
links: []
created: 2026-12-12T00:00:00Z
type: report
priority: 1
assignee: Nick Fisher
tags: [wasm, dart, c, componentize, ci, memory-safety]
---

# PR #117 follow-up — the Dart-to-C/Wasm proof is reliable

Branch: `asb/dart-calls-c-wasm-p1-followup`, cut fresh from `origin/main`
at `cb72ff9f` (PR #117's merge). Nothing pushed. An isolated worktree was
used; the PR #118 review fixes landed first, on their own branch.

**Result: PASS.** From a clean checkout the single entry point builds the
current C source and the current Dart source, packages, runs the component
under Wasmtime and records the eight values; a stale source cannot survive
a rebuild (native or Wasm); every malformed or unsafe link the review
identified — including the shared-memory collision — fails at the
packaging boundary with a named cause and no artifact; and CI covers both
paths with Dart 3.14.0.

## Verified first: the baseline on `cb72ff9f`

- `host/testdata/c_fixture/dart/tool/wasm_test.sh` from a fresh checkout
  fails with `C module not found` — the C module was never built by the
  script, so a clean clone could not run the proof.
- After `WASM_CC=clang host/testdata/c_fixture/build.sh`, the module's
  import set depends on the compiler: clang 18 keeps the byte-count loop
  (the run passes), Clang 23 at `-O2` converts it to `env.strlen`
  (Wasmtime: `env` lacks `strlen`) — the handoff's finding, and the reason
  the build is now pinned (`-ffreestanding` + an undefined-symbol
  allow-list + an import-set check).
- `instantiation_args` skipped every import after the first from a
  provider already seen, so a missing *second* symbol from a valid
  provider passed the packaging step.
- The shared-memory collision reproduced exactly as described (below).

## 1. Both builds consume current sources

- **`build.sh`**: freestanding C (`-ffreestanding -nostdlib`), the two
  allocator imports as the only allowed undefined symbols
  (`-Wl,--allow-undefined-file=build/imports.allow`), the four ABI
  functions exported explicitly (no `--export-all`), `-Wl,-z,stack-size=0`
  (the stackless fixture), and a python check that parses the result and
  requires the import set to be exactly `env.memory`, `env.dart_realloc`,
  `env.dart_free` and all four ABI functions exported. The native build
  and the output path are unchanged.
- **`dart/hook/build.dart`**: registers `fixture.c` and `fixture.h` as the
  hook's dependencies (`output.dependencies.addAll`), so `dart test` and
  `dart build` re-run the hook when either changes.
- **`build_wasm.sh`**: runs `build.sh` on every normal build before
  packaging; an explicitly supplied `C_MODULE` overrides it; a build
  failure stops the script even when an old module exists (`set -e`);
  `SKIP_BUILD=1` in `wasm_test.sh` remains the explicit reuse of an
  already-packaged component. The single entry point is unchanged.

**Incremental mutation results** (a disposable copy, caches warm):

| Mutation | Native `dart test` | Wasm `wasm_test.sh` |
| --- | --- | --- |
| `fixture.c` ratio `/2` → `/3` | FAIL — `Expected: RecordResult(count: 6, ratio: 3.0, ok: true)` / `Actual: RecordResult(count: 6, ratio: 2.0, ok: true)` | FAIL — `recorded: [... ('double', 2.0) ...]` vs expected 3.0 |
| restored | 3/3 pass | PASS, 8 values |
| `fixture.h` + `#error` | FAIL — `fixture.h:56:2: error: #error fixture header mutated for the incremental test` (via "Running build hooks failed.") | FAIL — the same `#error` from `build.sh`; the old component is not run |
| restored | 3/3 pass | PASS, 8 values |

And the negative control: with the hook's dependency registration
removed, the ratio mutation leaves `dart test` GREEN — the cached library
hides the change. The registration is what makes the native build
consume current source.

## 2. The whole link is validated before anything is built

In `host/src/componentize/{mod.rs,core.rs}` (the shared componentizer, so
programmatic callers get the same checks) and the standalone CLI:

- Each extra module is parsed **once**; duplicate names and the reserved
  namespaces (`libc`, `component`, `dart`, `env`) are rejected.
- **Every import on every edge** is validated against its provider — the
  program's and each extra module's, with the runtime helpers reachable
  as `libc` and as `env`: export existence, kind, an exact function
  signature, or memory limits that satisfy the import. Table/global/tag
  imports are refused as unsupported. Instantiation arguments are
  deduplicated only after the symbols are checked. Diagnostics name the
  consumer, provider, symbol and mismatch (signatures print as
  `[i32, i32] -> [i32]`, memory as `memory 17` vs `memory 100`).
- **Instantiation order** is checked up front: a graph where no module is
  ready in a round is a cycle, rejected with the modules in the message.
- **The final artifact** is validated with `wasmparser` (the same version
  the host's wasmtime embeds) with the feature set of
  `host/src/compile_profile.rs` — GC, function references, exceptions,
  the component model, its async ABI and the more-async builtins — so
  "assembles" means "loads". The standalone crate stays wasmtime-free;
  both manifests build.
- An invalid link exits nonzero and writes **neither** the output
  component nor the success report; with fresh output paths neither
  exists afterwards, so a failed rebuild never runs an older artifact.

## 3. The shared-memory contract

The runtime helpers export one linear memory and the allocator; every C
module is instantiated against them. Nothing coordinates placement between
independently linked modules, so the packaging step rejects, in any module
that imports a memory:

- **an active data segment** — static data written at a fixed offset at
  instantiation;
- **a linear stack** — a mutable global the module's code reads or writes
  (the stack-pointer convention).

Both checks read the actual module structure (data section, globals,
code), so stripped builds are checked the same way; a `-z,stack-size=0`
flag, a symbol name or a module count proves nothing. A module that
defines its own memory is not shared and is not checked.

**Collision test outcome.** The reproduction: `base.c` keeps
`volatile int value = 2`; the fixture keeps `volatile int minimum = 3` and
computes `count / divisor()` and `count > minimum`; both compiled
independently with imported memory and retained data, packaged with
`--module fixture=... --module base=...`.

- Before the fix: both data segments landed on byte 1024, `base`
  instantiated first, the fixture's initializer overwrote `2` with `3`,
  and the case runner recorded **2.0** for input 6 (`6/3`) instead of
  `3.0`.
- After: `tina-componentize: extra module fixture writes static data into
  the shared memory (an active data segment targets memory 0, which it
  imports): its placement is not coordinated with the runtime allocator or
  the other modules, so another module's data can occupy the same bytes.
  ...` — nonzero exit, no output component, no report. The same layout is
  rejected when the module is passed alone. The valid counterpart (a
  stateless sibling and the stackless fixture, passed in REVERSE
  dependency order) packages and records the same eight values
  (`6 / divisor() = 3.0`).

**Supported subset and limits.** The stackless, data-free module on the
caller's buffers and the runtime allocator (the fixture as built).
Several C sources that need to share data or call each other should be
linked into ONE module with wasm-ld, which resolves the C-to-C layout;
that module must still satisfy the contract. Coordinated placement — a
relocating loader, or disjoint data/stack ranges reserved through the
runtime allocator — is outside this fix. Code that writes a constant
address (rather than a data segment or a stack) is not detected.

## 4. Tests and CI

| Case | Outcome |
| --- | --- |
| Clean native `dart test` (`pub get --enforce-lockfile`, `-r expanded`) | 3/3 pass |
| Clean `wasm_test.sh` from scratch | compiles C and Dart, packages, runs the Wasmtime case runner: `PASS: 8 recorded values match the native reference` |
| Valid component | one start/end pair, `5, 6, 6, 3.0, true, 0, 0.0, false` |
| Missing or wrong-signature direct C export | packaging failure naming the symbol (`missing-export`, `wrong-signature`) |
| Missing sibling export, wrong kind, unresolved `env.strlen`, incompatible memory | each fails at packaging (`unresolved-symbol` is the missing second import from a valid provider) |
| Duplicate or reserved module name, self-import, cycle | clear deterministic errors |
| Valid reverse-ordered dependencies | `sibling_order_test.sh`: packages and executes, eight values |
| Shared-memory collision | rejected before execution (`unsafe-layout`, `single-unsafe-layout`) |
| Incremental C and header edits | both tests detect the change without cleaning caches (above) |
| Existing plugin path | `compile_service.rs` untouched (`extra_modules: &[]`, `admit_clocks: false`); all 20 `componentize_test` tests pass |

- `host/tests/componentize_test.rs`: the link checks, the namespace
  rules, the cycle, the memory contract, the validator features — 20
  tests, all ungated except the two pre-existing greet-fixture tests
  (`Toolchain::present()`; they ran here because this container has the
  SDK and the wasm.dart checkout, and skip where it does not).
- `host/crates/tina_componentize/tests/cli.rs`: five failure cases through
  the public CLI, each requiring a nonzero exit, the message and no
  artifacts.
- `host/testdata/c_fixture/dart/tool/link_failure_cases.sh`: the ten
  packaging failure cases through the CLI, from source-built modules.
- `.github/workflows/ci.yml`: a dedicated `host_fixture` job — Dart
  3.14.0, Rust, the system cc, python3, `clang lld` for wasm32 — gated on
  the paths it exercises (fixture, shared componentizer, standalone crate,
  runtime helpers, its tests, the job itself; the selection lives in
  `tool/repository/bin/select_packages.dart` as `host_fixture`). It builds
  the two binaries, runs the failure cases, the reverse-ordered sibling
  case, `dart pub get --enforce-lockfile` + `dart test -r expanded`,
  `wasm_test.sh`, then both cargo test commands. The case runner has its
  own timeout (`CASE_RUNNER_TIMEOUT`, default 300 s) on top of the job's.

**Which CI jobs actually ran:** none — nothing was pushed. Every command
the job runs was executed here with the container's toolchain; the
workflow is submitted for the PR's own CI run.

## Tool versions (this container)

- Dart 3.14.0 (stable), linux_x64 — `/tmp/dart314/dart-sdk`
- rustc 1.100.1 (2026-11-25), cargo stable
- clang 18.1.3 (Ubuntu) + wasm-ld 18 (the wasm32 backend and linker)
- Python 3.12.3; wasmtime 47.0.4 (the host crate's dependency)
- macOS (Nick's): `/Users/nickfisher/Downloads/flutter/bin/cache/dart-sdk/bin/dart`
  for `DART`, `/Volumes/T7/projects/emsdk/upstream/bin/clang` (Clang 23)
  for `WASM_CC` — the committed scripts take both as overrides and
  default to portable discovery (`dart`, `clang` on `PATH`).

## Reproduce

```sh
# from the repository root, with Dart 3.14.0 on PATH (or DART=...):
cargo build --release --manifest-path host/crates/tina_componentize/Cargo.toml
cargo build --manifest-path host/Cargo.toml --bin tina-case-runner
host/testdata/c_fixture/dart/tool/wasm_test.sh          # the pass condition
host/testdata/c_fixture/dart/tool/link_failure_cases.sh # the failure cases
host/testdata/c_fixture/dart/tool/sibling_order_test.sh # reverse order
(cd host/testdata/c_fixture/dart && dart pub get --enforce-lockfile && dart test -r expanded)
cargo test --manifest-path host/Cargo.toml --test componentize_test
cargo test --manifest-path host/crates/tina_componentize/Cargo.toml
```

## Files

- `host/testdata/c_fixture/build.sh`, `dart/hook/build.dart`,
  `dart/tool/build_wasm.sh`, `dart/tool/wasm_test.sh` — current sources
  on both paths, the overrides, the case-runner timeout.
- `host/src/componentize/{mod.rs,core.rs,component.rs}` — the link
  validation, the shared-memory contract, the final validation.
- `host/tests/componentize_test.rs`,
  `host/crates/tina_componentize/tests/cli.rs`,
  `host/testdata/c_fixture/dart/tool/{link_failure_cases,sibling_order_test}.sh`
  — the tests.
- `.github/workflows/ci.yml`, `tool/repository/bin/select_packages.dart`
  — the `host_fixture` job and its path selection.
- `host/testdata/c_fixture/README.md`,
  `host/crates/tina_componentize/README.md` — the tested commands, the
  overrides, the supported memory layout and the failure behavior.
