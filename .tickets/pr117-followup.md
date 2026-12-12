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

**Review round 2 (below):** the CI job could never run (its selector
output was not exposed), a failed rebuild over the same output paths
left the previous artifacts, and the case runner required a config no
CI machine has. All three fixed, one commit each, with negative
controls; the job's steps run green locally in its order.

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
workflow is submitted for the PR's own CI run. (Review round 2 found the
job could not have run even once pushed — A1 below.)

## Review round 2 (Nick, A1–A3) — the job runs, a failed rebuild leaves nothing, the runner needs no config

Three findings, one commit each (`f157425d`, `d72f449d`, `3f12080a`),
all on this branch. Every `host_fixture` job step was then run locally
in the job's order: the eleven packaging failure cases, the reverse-
ordered sibling case, `dart test -r expanded` (3/3), `wasm_test.sh`
(`PASS: 8 recorded values match the native reference`), the 20
`componentize_test` tests, the crate's 5 CLI tests and the 23
config/policy unit tests. Nothing pushed; CI has the final word.

### A1 — the new CI job never ran (P1)

The selector wrote `host_fixture=true|false` to `$GITHUB_OUTPUT` from
the start, but the `changes` job declared only `packages`, `interactive`
and `full` as outputs. A dependent job sees only declared outputs, so
`needs.changes.outputs.host_fixture` was empty and the fixture job was
skipped on every run — the whole CI section above was never exercised.

- `ci.yml`: `host_fixture: ${{ steps.select.outputs.host_fixture }}`.
- `select_packages.dart`: the fixture job's path list and its selection
  are now `hostFixturePaths` / `needsHostFixture` (tested like
  `needsInteractiveChecks`).
- `ci_selection_test.dart`: the guard that would have caught it — every
  `needs.changes.outputs.<name>` a job condition reads must be declared
  by the `changes` job. Negative control: on the previous `ci.yml` the
  test fails naming `host_fixture`. Plus the fixture job's own
  `needs`/`if`, and the selection (each exercised path selects; a
  `packages/core`, `tool/repository/test` or `README.md` change does
  not; a full run does).

### A2 — failed rebuilds left stale artifacts (P2)

A failed packaging with the SAME `--output`/`--report` paths as a
previous success left the old component and the old success report in
place, looking fresh. The negative tests only ever used fresh paths.

**Decision: atomic rebuild, removed first.** The CLI removes whatever
sits at the two output paths before the link is attempted (after the
arguments are validated) and writes the new files whole (a sibling
temporary file renamed into place). A failed run exits nonzero, names
the cause and leaves no component and no report at those paths; a crash
mid-write leaves no truncated file either. Removing first rather than
on failure: a failure path that itself dies (a panic, a kill, a full
disk) must not be able to leave the stale pair behind. The shared
`componentize()` is pure — bytes in, bytes out, nothing written until
it succeeds — so the contract lives in the CLI, the one place the
packaging step writes files. (The compile service's output slot is the
plugin registry's: a failed plugin rebuild must leave the loaded
artifact alone, and it does; unchanged.)

Proof, both layers, each with a negative control:

- `tests/cli.rs`: every failure case plants a previous run's component
  and report at the output paths before the CLI runs and requires both
  gone after it fails. With the removal disabled, all five fail with
  "the failed rebuild left the previous run's output component at the
  same path behind".
- `link_failure_cases.sh`: every case is a rebuild over stale files at
  the same paths, and the new **`stale-path`** case is the explicit one
  — a REAL successful packaging first (502 106-byte component and a
  success report), then the failing rebuild (the renamed-export module)
  over both:

  ```text
  previous run: 502106 bytes at .../negative/stale-path/app.component.wasm, report at .../negative/stale-path/app.report.json
  tina-componentize: the program imports fixture.fix_count: no function export named fix_count in extra module fixture
  PASS: stale-path
  ```

  On the previous binary the script stops at its first case with
  `FAIL: missing-export: the failed rebuild left the previous run's
  component at the same path`. Eleven cases now.
- `sibling_order_test.sh` no longer `rm -f`s the outputs itself: the
  tool owns the contract.

### A3 — the case runner needed `~/.tina/config` (P1, shared with #118)

`tina-case-runner` shared the packaged host's default discovery, which
requires the user's config: with no `~/.tina/config` it died with
`no tina config found at ... - run tina once to create one, or pass
--config-file=<path>` before the component ran. A CI machine has none,
so once A1 let the job run it would have failed here — and this is the
root cause of #118's fixture-job failure too.

**The runner's config contract (`ConfigRequirement`):**

| Entry point | Requirement | default location has a config | no config / no HOME |
| --- | --- | --- | --- |
| `tina-wasm-host`, the TUI leg | `Required` | mounted read-only as before | the old launch error, unchanged |
| `tina-case-runner` | `Optional` | mounted read-only as before (an engine case that reads the config still finds it) | no config mount; the session runs (`CapabilityPolicy::from_workspace`: the workspace read-write, no `/tina-config`) |

`--config-file=<path>` names one explicitly for both. A named file that
is missing, and a config that exists but does not parse, are errors for
both: silently ignoring a broken config would hide the problem on
exactly the machines that have one. `resolve_config` is the one place
the decision is made; six unit tests pin the table above, and
`from_workspace` its preopen set (one: the workspace).

The fixture scripts make the proof explicit rather than relying on the
machine being clean: `wasm_test.sh` and `sibling_order_test.sh` run the
case runner with `HOME=<empty directory>`, so on a dev box WITH a
`~/.tina/config` the run is the CI machine's. Both pass that way here
(eight values; `6 / divisor() = 3.0`).

### Decisions surfaced

1. **A2 is remove-first, not delete-on-failure** — the failure path is
   not trusted to run. Temp-and-rename covers the crash-mid-write case.
2. **A2 lives in the CLI, not in `componentize()`** — the shared
   componentizer writes nothing; the compile service's artifact slot has
   the opposite, intended semantics (above).
3. **A3 changes the case runner, not the scripts' environment alone** —
   a script-created minimal config would have hidden the dependency; a
   case run now needs nothing but the component. The empty HOME in the
   scripts is the proof, not the fix. The packaged host's behavior is
   byte-for-byte unchanged.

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
- Review round 2: `host/crates/tina_componentize/src/main.rs` (the
  atomic rebuild), `host/src/runner.rs`, `host/src/policy.rs`,
  `host/src/bin/case_runner.rs` (the config contract),
  `tool/repository/test/ci_selection_test.dart` (the outputs guard),
  `host/README.md` (both entry points' config behavior).
