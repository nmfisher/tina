A wasm world (and Wasmtime implementation of it) to test WebAssembly components and collect
outputs.

We use this to compile test cases into small components to compare them against the Dart VM.

## The `tina:http` host import

The runner also serves the `tina:http/client@1.0.0` host import (see
`wit/tina_http.wit`), implemented in `src/tina_http.rs` with `reqwest`:
one async `send` call per request, returning the response head plus the
body as a component-model byte stream and a delivery future - the same
shape `wasi:cli/stdin.read-via-stream` uses. Components that do not
import the interface never reach the implementation. This is the host
side of the tina engine's HTTP port (`tina_core.HttpClientPort`); the
Dart-side binding lives in the tina repository (`tina_wasm` package).

## The `tina:process` host import

The runner also serves `tina:process/process@1.0.0` (spec:
`docs/tina_process.md`, WIT: `wit/deps/tina-process/`, implementation:
`src/tina_process.rs`): WASI has no process spawn, so the host runs real
processes for the engine. The engine's spawn request carries an access
profile (allow/deny/ask per command pattern, mirroring tina_mode's);
the host evaluates it before any process exists, refuses denies with the
rule, and returns `ask` outcomes to the engine as an approval request it
answers with `respond`. Child stdout/stderr stream to the guest through
the same machinery `tina:http` bodies use; `wait` reaps, `kill`
terminates. Spawn working directories are guest paths resolved against
the runner's preopens (an engine under this host has no other working
directory). Components that do not import the interface never reach the
implementation.

## Runner arguments

The packaged host is **embedded-only**: the engine component is compiled
into the binary (`TINA_WASM_HOST_ENGINE=<component>` at build time) and
there is no `--engine` flag and no positional engine path — engine
updates require rebuilding the host (`TINA_WASM_HOST_ENGINE=<engine.wasm>
cargo build -p tina-wasm-host`, about 2 minutes incremental). The
repository's case suite runs its components under `tina-case-runner`,
which keeps the old positional-component surface:

```
tina-wasm-host                                       # default discovery
tina-wasm-host [--capabilities=doc.json | --preopen=g=h]... [--env=NAME=VALUE]...
tina-case-runner <component.wasm> [--preopen=g=h]... [--env=NAME=VALUE]... [--no-stdin]
```

**Default discovery** (no `--capabilities`, no `--preopen`): boot a
working session like native tina — the current directory is the
read-write workspace, the user's `~/.tina/config` is the settings tree,
preopened read-only with symlinks resolved. With no tina config the host
fails with a friendly message pointing at the path (`run tina once to
create one, or pass --preopen=config=<dir>`). The flags only fill in
what is missing.

`tina-case-runner` shares the flags but not that requirement: a case
component may never read the config (the Dart-calls-C fixture does
not), and the case suite must run on a clean machine. Its config is
optional — `--config-file=<path>` still names one explicitly, a config
at the default location is mounted read-only as for the engine, and
when there is none the case runs without a config mount. A `--config-file`
that does not exist, or a config that does not parse, is an error for
both entry points.

`--preopen` exposes a host directory inside the guest as a WASI preopen
(read-write, yesterday's surface, still fully supported); `--env` sets a
WASI environment variable. `--capabilities` replaces the flag surface
with the engine's compiled capability document (see
`docs/capability_merger.md`): the host validates it fail-closed, derives
the preopen set from its directory grants (write grants rw, read grants
ro), enforces its command rules at `tina:process`, its network domain
allowlist at `tina:http`, its plugin grants at plugin admission, and
accepts `tina:policy.widen` escalations from the engine. Credentials
always arrive through `--env` from the caller's environment, never from
a file.

## Plugin dispose lifecycle

Unloading a plugin instance is registry-driven, never GC-driven: wasm
handles have no finalizers. `tina_plugin.rs` keeps one registry entry per
lease — instance handle, plugin-id generation counter (one number per
plugin id, incremented on every reload) and an in-flight call refcount —
and drives the `Loaded -> Ready -> Draining -> Disposed` states. `close`
moves an instance to `Draining`; when the last in-flight call ends, the
host invokes the optional `release-plugin` export exactly once (the
additive member in `testdata/plugin_probe/plugin.wit`; artifacts without
it unload with a warning) under the drain deadline (default 5s,
`PluginLimits::drain_deadline`), then drops the Store. A trapped or
epoch-killed call forces the drop instead: the killed Store is no longer
enterable and forfeits the guest callback. Post-`Disposed` violations —
late dispatch, late close, a dispose with calls still in flight — are
loud: logged on the host debug surface (stderr) and kept in
`TinaPluginRuntime::diagnostics()`, always naming the plugin id and the
generation. `TinaPluginRuntime::stats()` (also printed under
`TINA_WASM_BOOT_TRACE=1`) exposes the counters: instances alive,
memories mapped, callbacks registered.

## Provenance

Extracted from `nmfisher/wasm.dart` (`pkg/tina_wasm_host`, branch
`asb/component-cache` @ 06aa009) so that wasm.dart stays a tina-agnostic
fork of upstream. Git history was preserved via `git filter-repo
--subdirectory-filter`. The case suite moved from `pkg/wasm_components/test`
(`component_test.dart`, `entity_decode_parity_test.dart`) into `case_suite/`.

## Plugin compile service

The trusted compile chain (`src/compile_service.rs`: a Dart plugin source
directory in, an embedder-ABI-stamped component out, no plugin hook ever
executed) has ONE external process left on its standard path: dart2wasm
(`bin/dartaotruntime` + `bin/snapshots/dart2wasm_product.snapshot`).

- **Package resolution is generated in-process** (`src/package_config.rs`):
  `.dart_tool/package_config.json` for the standard shape — the plugin,
  the configured checkout's `wasm_components`, and the `meta` package
  vendored under `toolchain/dart-packages/` and embedded in the binary.
  No `dart pub get`; a pubspec with dependencies beyond that shape (or
  YAML the reader does not model) falls back to `dart pub get --offline`.
- **Componentize is in-process** (`src/componentize.rs`): the Dart
  componentizer of wasm.dart's `wasm_tools` — its module transform
  (`dart.*` imports rewired to the embedder's own exports or to stubs,
  exports pruned, a start wrapper appended), its component assembly over
  the pinned ABI json (`toolchain/bindings/`, the witgen output the
  generated bindings came with) and `runtime_helpers.wasm` (the
  toolchain's `libc`, instantiated from the configured checkout). The
  transformed program module is byte-identical to the Dart
  componentizer's; the envelope differs only in section order. ~140 ms
  in a debug host build against ~17.5 s for the Dart JIT form.
- **The reference subprocess stays** as a dev path:
  `--plugin-compile-componentize-bin=<bundle>/bin/wasm_tools` invokes an
  AOT wasm_tools bundle's `componentize` (see `toolchain/
  build_componentize_aot.sh`; the checkout must carry the hook-free
  `componentize` command). The gated A/B test
  (`tests/componentize_test.rs`, `TINA_WASM_COMPONENTIZE_BIN`) compiles
  the greet fixture both ways and asserts both load and behave.

**The dart2wasm contract** (what an embedder must ship): `bin/dartaotruntime`
+ `bin/snapshots/dart2wasm_product.snapshot` invoked as
`dartaotruntime dart2wasm_product.snapshot --platform
<sdk>/lib/_internal/dart2wasm_standalone_platform.dill --standalone
--packages <package_config.json> --enable-experimental-wasm-interop
--no-minify --no-strip-wasm -O0 -Ddart.wasm.baseUri=<file uri of the
entry's dir>/ -Ddart.wasm.isWindows=<bool> <entry> <out.wasm>
--recorded-uses <uses.json>` — three files (5.7 + 26.7 + 7.8 MB), no
`lib/` sources and no `libraries.json` (verified: an SDK directory with
only those three compiles the greet fixture byte-identically to the full
SDK, `sourceMappingURL` aside). `--standalone` stays required (the dill
loader crashes without it); the dill must come from the same SDK as the
snapshot. Without the dill the service falls back to `--libraries-spec
lib/libraries.json` (compiles the SDK's 196 `lib/` sources every build:
~2.3 s vs ~1.0 s on the greet fixture).

The host admits no `wasi:clocks/*`, `wasi:random/random` or
`wasm:dart/timeline` import; the Dart toolchain would hand a plugin using
those a component the loader refuses, so the in-process componentizer
fails the compile with the reason instead.

## Standalone development

`wasm_components` and `wasm_tools` resolve via a gitignored
`pubspec_overrides.yaml` pointing at a wasm.dart checkout (same mechanism
tina's `tool/build_wasm_runner.sh` uses):

    cat > pubspec_overrides.yaml <<'OVR'
    dependency_overrides:
      wasm_components:
        path: /path/to/wasm.dart/pkg/wasm_components
      wasm_tools:
        path: /path/to/wasm.dart/pkg/wasm_tools
    OVR

Rust side is self-contained: `cargo test` needs nothing from wasm.dart.

## Dart embedder bundle (PR 2 of SDK bundling)

`toolchain/build_dart_embedder.sh` builds, from the Dart SDK source at a
pinned tag (3.14.0), the static archive of the Dart AOT runtime — the VM as
a precompiled runtime plus `dart:io`/`bin` natives — and packages it with the
embedder headers and the dart2wasm snapshot + platform dill as
`libtina_dart_compiler-deps-<tag>-<target>.tar.gz` (+ `.sha256`). PR 3 links
it into `libtina_dart_compiler`; `.github/workflows/dart-embedder.yml` runs
the script natively per target and publishes the bundles as release assets
under `dart-embedder-<tag>`, so normal tina CI never compiles the Dart VM.
Layout, link recipe and the things the build learned the hard way (the
runtime must be PRODUCT to load the SDK's snapshots; its objects must be
`-fPIC` to link into a cdylib; libc++ ships statically; the Linux link stays
on the SDK sysroot's GLIBC floor) are in `toolchain/dart_embedder/README.md`.

## The compiler add-on path (`--internal-compile`)

With no dev toolchain flags the standard compile path runs dart2wasm as the
add-on `libtina_dart_compiler` (`host/crates/tina_dart_compiler`: dart2wasm on
the Dart AOT runtime behind a two-function C ABI), in an ISOLATED CHILD:
`CompileService` re-execs this binary as `tina-wasm-host --internal-compile
--source <plugin> --output <component> --result <json> [--compiler-lib …]`
(`src/compiler_isolation.rs`; `main.rs` dispatches on the flag before the
logger, Tokio and Wasmtime exist), the child dlopens the library, runs the
same hook-free pipeline with the dart2wasm step in-process (`exit()` in
Dart is intercepted in the add-on: a failing compile returns an error, never
a dead process), componentizes in-process, stamps, writes the result file
and exits; the parent only spawns, waits under the step timeout and reads
the result. A hang, crash or runaway in the VM kills the child, never the
host — nothing of dart2wasm is ever mapped into the parent.

Two inputs the dev path took from the wasm.dart checkout are EMBEDDED in the
host for this path: the `wasm_components` package every plugin's generated
bindings import (`toolchain/dart-packages/wasm_components/`, 38 files,
`EMBEDDED_WASM_COMPONENTS`, +0.4 MB) and the componentizer's
`runtime_helpers.wasm` (`toolchain/assets/`, 24 KB) — both pinned by tests.
`dart pub get` and witgen (custom worlds) still need the dev flags; the
child refuses them with the way out. `--plugin-compile-lib=<path>` names an
add-on explicitly (a locally built one); discovery and the consented download
are `src/compiler_addon.rs`.

Tests: `tests/compiler_isolation_test.rs` drives the protocol with stub
children (a success, a failure with flags, a crash, a hang killed at the
timeout with the parent alive and compiling again, no spawn without a
library, dev precedence, the in-child refusals); `tests/
compiler_addon_e2e_test.rs` is the gated end-to-end with the real binary as
the child and a real add-on (`TINA_DART_COMPILER_LIB`): compile → load →
prompt → `greet__echo` → recompile → reload → unload with only the host and
the add-on, a byte-identical rebuild, and the parent never mapping the
library. Here: 1.15–1.25 s per compile (dart2wasm ~1.05–1.14 s in the
add-on, the SDK subprocess was ~1.0 s).

## Discovery, verification and the consented install (`src/compiler_addon.rs`)

The add-on is never linked into this binary and never runs before the user
said so. A host build BAKES IN what add-on it expects, from env at compile
time (`build.rs` passes them through; `build_dart_embedder.sh
--with-compiler` writes them to `<add-on>.bake.env` beside the library):

| env                               | meaning                                          |
|-----------------------------------|--------------------------------------------------|
| `TINA_DART_COMPILER_TAG`          | the Dart SDK tag the add-on was built from       |
| `TINA_DART_COMPILER_URL`          | the release asset `install` downloads (`.gz`)    |
| `TINA_DART_COMPILER_SHA256`       | sha256 of the downloaded `.gz`                   |
| `TINA_DART_COMPILER_LIB_SHA256`   | sha256 of the decompressed library (discovery)   |
| `TINA_DART_COMPILER_SIZE`         | the `.gz`'s size (the consent prompt's "~X MB")  |
| `TINA_DART_COMPILER_MINISIGN_PUB` | optional minisign public key file                |

Discovery: `<exe_dir>/../lib/libtina_dart_compiler.{so,dylib}` (the bundle
layout), then `~/.tina/lib/`; a library is used only if its sha256 equals
the baked `LIB_SHA256`. One that mismatches is "stale" — never loaded, and
replaced on the next build without a prompt (the user consented to having
the add-on when they installed it; a tina update changes the baked digest).
An absent one is `compiler-install-required` to the engine.

Install (`install-compiler`, `--install-compiler`): the `.gz` is fetched
with the host's reqwest client (rustls), its size and sha256 checked
BEFORE anything reads it as gzip, decompressed with `gzip -dc` into a
staging dir, the library's own sha256 checked against `LIB_SHA256`, moved
into place (a concurrent reader never sees a partial library) and made
executable. Every mismatch deletes the download and installs nothing. With
`MINISIGN_PUB` baked, the `.gz.minisig` sidecar must verify (`minisign -V`)
or the install fails closed; without it, sha256 is the whole check. The
install dir is the bundle's `lib/` when writable, else `~/.tina/lib/`.

The engine's consent flow rides two additive WIT functions on
`tina:plugin-admin/registry` (a new `error` variant case would change the
import type every shipped engine was built against, so "no toolchain" is a
`failed` compile + `compiler-install-info`): `compiler-install-info`
returns the `compiler-installation` record and is cheap (a file digest),
`install-compiler` does the download. (The record is not named
`compiler-install-info`: an interface's types and functions share one
name space, so a record and a function cannot share a name — the component
encoder rejects it, which the first rebuilt engine proved.) The engine's
`plugin_build` asks humanOnly with the download question (~size, release
tag, "verified before anything runs"), installs, and retries the compile
once; a stale add-on skips the ask. `tina compiler install` is the same
flow through `tina-wasm-host --install-compiler`, so the URL and the
verifying digest live only in the host.

`/update` lockstep: nothing here re-fetches on its own — after tina
updates, the next plugin build replaces the stale add-on (no prompt) and an
absent one still prompts. `/update` itself does not pre-fetch the add-on;
that is a PR 4 item.

Tests: `tests/compiler_addon_test.rs` drives discovery and install against
a loopback mock HTTP server (verified install, digest / same-length digest
/ size / 404 mismatches installing nothing, minisign-without-the-tool
failing closed, the read-only fallback, and the registry reporting →
installing → replacing a stale library).
