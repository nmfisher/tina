# Wasm authoring vertical slice

The authoring verb proved end to end in this checkout: a Dart guest under
`plugin/` is compiled HERE by `tool/build_plugin.sh`, loaded into the real
plugin registry, unloaded through the dispose lifecycle, recompiled with a
changed greeting, reloaded, and the runtime's generation counter is asserted
to have advanced (`tests/wasm_author_slice.rs`).

The HOST's compile service (`src/compile_service.rs`) builds the same
guest with one process — dart2wasm — writing `package_config.json` and
assembling the component in-process; this script remains the all-Dart
reference chain (it executes the guest's hooks, so it is dev-only).

## The chain

`tool/build_plugin.sh <plugin-dir> <output.component.wasm>` — all Dart, no
cargo, no external wasm-tools binary:

1. materialize the package in a fixed scratch dir (`TINA_PLUGIN_BUILD_WORK`,
   default `/tmp/tina-plugin-build`) — the artifact embeds the entry point's
   absolute path, so a fixed scratch keeps rebuilds byte-reproducible
   (verified: identical sha256 across runs);
2. `dart pub get --offline` with path overrides pinning
   `wasm_components`/`wasm_tools` to the wasm.dart checkout;
3. `wasm_tools witgen` — `wit_bindgen_dart` bindings + the linker ABI JSON
   (precompiled bindgen asset; the script writes a fresh
   `.dart_tool/native_assets.yaml` mapping, because the checkout's own
   manifest can point into a cleaned dartdev temp dir);
4. `wasm_tools compile` — build hooks + `dart compile wasm` (pinned
   3.14.0) + module transform + component assembly;
5. `wasm_tools stamp-abi` — appends the `tina.embedder-abi` custom section
   (little-endian u32 version 1) the host preflights.

Environment: `TINA_STABLE_DART_SDK` (default `~/stable-sdk/dart-sdk`),
`TINA_WASM_DART_HOME` (default `~/wasm.dart`), `TINA_PLUGIN_ENTRY`
(default `bin/greet.dart`).

Wall-clock on the reference machine: ~0.3s pub get, ~18s witgen, ~23s
compile, ~18s stamp-abi — ≈59s for one full build.

## The guest

The probe world (`wit/plugin.wit`, same contract `plugin_probe` validates)
has exactly `{describe, descriptor, plugin-error, run}` plus the optional
`release-plugin`; greet rides `run` (the input IS the name). Unlike the
older fixtures (whose release-plugin export was added by WAT surgery), this
guest implements `releasePlugin()` in Dart — the generator now supports the
member — so the host's dispose lifecycle invokes a real guest export:
`release_calls` advances, `legacy_unloads` stays 0.

## The tests

* `committed_greet_fixture_loads_runs_and_releases` — ungated; loads the
  committed `greet.component.wasm` through the boundary, greets, disposes.
* `authored_plugin_writes_compiles_loads_unloads_recompiles_and_reloads` —
  gated on the toolchain (loud skip otherwise,
  `TINA_WASM_AUTHOR_SLICE=require` to force); compiles HERE, greets,
  disposes, recompiles with a changed greeting, reloads on the same
  boundary and asserts the NEW answer.
* `runtime_registry_generations_advance_across_a_rebuild` — gated; drives
  `TinaPluginRuntime::watching_artifact` and asserts
  `generation2 == generation1 + 1` across the rebuild, the old lease
  denied post-dispose, and both generations torn down.

Rebuild the committed fixture:

```sh
host/tool/build_plugin.sh host/testdata/wasm_author_slice/plugin \
  host/testdata/wasm_author_slice/greet.component.wasm
```
