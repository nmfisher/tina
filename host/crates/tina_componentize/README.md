# tina-componentize

The packaging step that turns a dart2wasm core module into a WebAssembly
component, with the C modules linked in. It is the same componentizer the
host's compile service runs in-process (`host/src/componentize`), exposed
as a standalone binary so the build pipeline — and CI — can run it without
building the whole wasmtime host.

## What it does

```text
tina-componentize \
  --core app.dart2.wasm \
  --abi wasmdart_tests_fixture_app.json \
  --runtime-helpers runtime_helpers.wasm \
  --world fixture-app \
  --module fixture=fixture.wasm \
  --output app.component.wasm
```

`--core` is dart2wasm's output, `--abi` the witgen ABI json for the
world, `--runtime-helpers` the Dart toolchain's libc. `--module` is the
extension: an extra core module the program imports by name.

The symbol-to-module mapping is the import module name in the Dart
source. `@pragma('wasm:import', 'fixture.fix_count')` lowers to a core
import `fixture.fix_count`; the tool instantiates the module passed as
`--module fixture=...` and passes that instance to the program
instantiation under the name `fixture`. There is no hand-written glue and
no per-function host wrapper: the host never learns the fixture's
function names.

## The link is validated before anything is built

The whole link is checked first — the same checks for programmatic
callers of `host/src/componentize` and for this CLI — so an invalid link
is a packaging failure with a named cause, never a trap at
instantiation:

* **Module names.** Duplicate `--module` names are rejected, and so are
  the reserved namespaces the linker wires itself: `libc`, `component`,
  `dart` and `env` (the runtime helpers' alias).
* **Every import on every edge.** Each import of the program and of every
  extra module is checked against its provider — the runtime helpers
  under both `libc` and `env`, or the sibling module it names — for
  existence, kind and type: a function export must have the import's
  exact signature, a memory export must satisfy the import's limits, and
  table/global/tag imports are refused as unsupported. A provider that is
  valid for one import is checked again for the next: a missing second
  symbol from a valid provider is still a broken link.
* **Instantiation order.** Every extra module's imports must be
  satisfiable by the runtime helpers or by a sibling ordered before it;
  a graph where no module is ready in a round is a cycle, rejected with
  the modules in the message.
* **The shared-memory layout** (below).
* **The final artifact.** The assembled component is validated with a
  wasm validator whose feature set mirrors the host's compile profile
  (`host/src/compile_profile.rs`: GC, function references, exceptions,
  the component model with its async ABI and the more-async builtins), so
  "assembles" means "loads".

The outputs are rebuilt **atomically**. Whatever a previous run left at
the `--output` and `--report` paths is removed before the link is
attempted, and the new files are written whole (a temporary file renamed
into place). On any failure the process exits nonzero, names the cause
and leaves no component and no success report at those paths — so a
failed rebuild to the SAME paths never leaves the previous run's
artifacts behind, looking fresh. (`link_failure_cases.sh`'s `stale-path`
case is the proof: a real successful packaging, then a failing rebuild
over it, then neither file.)

## The shared-memory contract

The runtime helpers export one linear memory and the allocator; every
module instantiated against them shares that memory with the runtime and
with the other modules. Nothing coordinates placement between
independently linked modules, so the conservative contract rejects, in
any module that imports a memory:

* **an active data segment** — static data written at a fixed offset at
  instantiation; two such modules overwrite each other's data (the
  review's reproduction: two globals at the same byte, the second
  initializer winning);
* **a linear stack** — a mutable global the module's code reads or writes
  (the stack-pointer convention); two stacks grow through the same bytes.

Both checks read the actual module structure — the data section, the
globals and the code — so a stripped build is checked the same way; a
`-z,stack-size=0` flag, a symbol name or a count of modules proves
nothing. A module that defines its own memory (imports none) is not
shared and is not checked.

The supported subset is the stackless, data-free module on the caller's
buffers and the runtime allocator — the fixture as `build.sh` builds it
(`-ffreestanding -nostdlib -Wl,-z,stack-size=0`, explicit exports, no data
segments). Several C sources that need to share data or call each other
should be linked into ONE module with wasm-ld, which resolves the
C-to-C layout; that module must still satisfy the contract. Coordinated
placement — a relocating loader, or disjoint data/stack ranges reserved
through the runtime allocator — is outside this contract.

## How extra modules are instantiated

Each extra module is instantiated against the instances it names:

* an import module that names another extra module resolves to that
  module's instance (so a C module can import a second C module);
* `libc` and `env` both resolve to the runtime helpers — the Dart
  toolchain's libc owns the linear memory and the allocator, and
  freestanding C toolchains call that module `env` by convention;
* anything else is an error at componentize time, naming the import.

The modules are instantiated in dependency order (the order was validated
up front; `assemble` only resolves providers to instances). The program
module is instantiated last, with `libc`, the `component` instance (the
WIT imports' canon lowerings), and one instance per extra module under
its name.

## Building and testing

```sh
# from the repository root
cargo build --release --manifest-path host/crates/tina_componentize/Cargo.toml
cargo build --manifest-path host/Cargo.toml --bin tina-case-runner

# the packaging failure cases, through this CLI
host/testdata/c_fixture/dart/tool/link_failure_cases.sh

# the reverse-ordered sibling case, then the pass condition
host/testdata/c_fixture/dart/tool/sibling_order_test.sh
host/testdata/c_fixture/dart/tool/wasm_test.sh

# this crate's own tests (the CLI's failure behavior) and the shared
# componentizer's (the link checks, the memory contract)
cargo test --manifest-path host/crates/tina_componentize/Cargo.toml
cargo test --manifest-path host/Cargo.toml --test componentize_test
```

Overrides: `WASM_CC` (default `clang`, must target wasm32) for the C
build, `TINA_COMPONENTIZE`, `CASE_RUNNER` and `RUNTIME_HELPERS` for the
binaries and the runtime helpers, `CASE_RUNNER_TIMEOUT` (default 300 s)
for the case runner. The fixture test is the end-to-end check: it compiles
the C fixture to wasm32 from current source, compiles the Dart app to a
core module, componentizes with the C module linked in, runs the component
under the case runner and compares the recorded values with a native AOT
build of the same declarations.
