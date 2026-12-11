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

## How extra modules are instantiated

Each extra module is instantiated against the instances it names:

* an import module that names another extra module resolves to that
  module's instance (so a C module can import a second C module);
* `libc` and `env` both resolve to the runtime helpers — the Dart
  toolchain's libc owns the linear memory and the allocator, and
  freestanding C toolchains call that module `env` by convention;
* anything else is an error at componentize time, naming the import.

The modules are instantiated in dependency order (a module that imports a
not-yet-instantiated sibling is deferred one round; no progress in a round
is a cycle). The program module is instantiated last, with `libc`, the
`component` instance (the WIT imports' canon lowerings), and one instance
per extra module under its name.

## Building and testing

```sh
cargo build --release                              # in host/crates/tina_componentize
host/testdata/c_fixture/dart/tool/wasm_test.sh     # builds and runs the fixture
```

The fixture test is the end-to-end check: it compiles the C fixture to
wasm32, compiles the Dart app to a core module, componentizes with
`--module fixture=...`, runs the component under the case runner, and
compares the recorded values with the native reference test.
