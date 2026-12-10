# tina_wasm

Wasm implementations of the `tina_core` I/O ports for the engine-on-wasm
program: the HTTP port over the `tina:http` host import (served by the
Rust host in [wasm.dart]), the filesystem and environment ports over WASI
preopens, the process port over the `tina:process` host import (profile
enforced host-side, approval requests crossing back to the engine), and
the clock/random ports as the dart:core defaults the host's WASI
clocks/random back. A native build injects `tina_io` instead; the engine
packages never know which one they hold.

[wasm.dart]: https://github.com/nmfisher/wasm.dart (branch `asb/wasm-stage4-process`)

## Layout

- `lib/src/wasm_http_endpoint.dart` - `HttpClientPort` over `tina:http`
  (streamed bodies: chunks arrive as the network delivers them).
- `lib/src/wasm_file_system_port.dart` - `FileSystemPort` over
  `wasi:filesystem/preopens`; paths resolve against the preopened
  directories and everything else is refused.
- `lib/src/wasm_environment_port.dart` - `EnvironmentPort` over
  `wasi:cli/environment`.
- `lib/src/wasm_process_port.dart` - `ProcessPort` over `tina:process`:
  the access profile travels with every spawn, refusals surface as
  `ProcessRefusedException`, and `ask` verdicts round-trip through the
  configured `ProcessApprover` before the host spawns anything.
- `lib/src/probe_body.dart` + `bin/probe.dart` + `bin/native_probe.dart` -
  the stage-3 exit probe: read a config TOML, write a file, make one
  streaming provider-style call. The wasm and native runs record the same
  lines; their equality is the exit test.
- `lib/src/process_probe_body.dart` + `bin/process_probe.dart` +
  `bin/native_process_probe.dart` - the stage-4 process exit probe:
  `git status` through the host, stdin/env on approved spawns, a denial
  blocked before any process exists.

## Regenerating bindings

    ./tool/generate.sh

The world (`wit/world.wit`) is `wasi:cli/command` plus `tina:http` and the
case-runner protocol. See `wit/README.md` for where the vendored
interfaces come from.

## Running the exit probe

Start the fake provider (a fixed Anthropic-wire SSE stream):

    python3 tool/fake_anthropic_server.py &

Native:

    TINA_LLM_ENDPOINT=http://127.0.0.1:8730 \
    TINA_LLM_TOKEN=probe-token \
      dart run tina_wasm:native_probe

Under wasmtime (compile with `dart run wasm_tools compile
bin/probe.dart` from this package, then run the wasm.dart test_runner):

    target/debug/test_runner bin/probe.wasm \
      --preopen=.<workspace> --env=TINA_LLM_ENDPOINT=http://127.0.0.1:8730 \
      --env=TINA_LLM_TOKEN=probe-token

The recorded lines of the two runs must be identical.

The stage-4 process exit test (`tool/process_exit_test.sh`) follows the
same shape with `bin/process_probe.dart` / `bin/native_process_probe.dart`
in a throwaway git repository: process output, approval round-trips and
denials must record identically under the host and natively.

## The engine component (stage 5)

`bin/engine.dart` is the real headless engine as a component: the same
`SessionAssembly` + `--pipes` protocol the native CLI runs, over the
wasm ports (HTTP via `tina:http`, files via preopens, the portable
tools, config preloaded from the config preopen). Build with
`dart run wasm_tools compile bin/engine.dart`; run with the wasm.dart
`test_runner`, two preopens (`.` = workspace, `config` = config tree)
and `--env` provider credentials. `tool/engine_exit_test.sh` drives one
full agent turn (provider call, `write` tool call, file edit) against
both engines and requires PASS on both.

## Plugin source packages

`packages/plugins/tina_system_instruction` and `packages/plugins/tina_grok_guard`
each ship from one Dart package. Each package owns its pubspec, native plugin
class, and portable hooks in `lib/component.dart`. The native class calls the
hooks directly. For a Wasm build the component compiler supplies the WIT
bindings and entry point in its temporary build directory. Both targets share the Dart hook declarations in
`package:tina_engine_2/component_hooks.dart`. Packages that provide
`wit/plugin.wit` use their explicit component entry point in `bin/`. The release script
and `tina plugin build <package-dir>` both take the original package directory.

The system instruction supplies the prompt hook. The guard supplies the input
hook. Both compile against the standard `plugin-component` world.
Approval and message delivery belong to the session.

## Bundled system instruction

`tool/build_wasm_runner.sh` builds `system-instruction.component.wasm` and
`grok-guard.component.wasm` alongside `tina-wasm-host`. Copy all three files
when moving the runner. The default
`tina/system-instruction` catalog entry opens the component on its first prompt
and reuses the instance on subsequent turns. It runs with no grants and supplies
the same first prompt section as the native plugin.

## Bundled input guard

The catalog calls `tina/grok-guard` before sending each input to the provider.
Its standard `plugin.on-input(text)` hook requests confirmation for a
case-insensitive match on “grok” and otherwise returns `proceed`. Tina delivers that question through the
selected approval channel. A denial, cancellation, or component failure stops
the turn before a provider request. A headless client can answer over the pipes
protocol. The Dart adapter chooses the artifact and export, verifies the component's
descriptor, and holds its instance until the plugin closes. Only the configured
guard receives message text. Both Wasm front ends use the same adapter.

The shell provides `tina:component-runtime/runtime` to open an installed artifact
and invoke a named export on an owned instance. Each instance has its own limited
Wasmtime Store. The dynamic plugin admin handles user mounts separately.

Plugin authors use the shared [plugin WIT](../../../host/testdata/plugin_probe/plugin.wit).
The default `plugin-component` world exports the lifecycle interface.
The standard plugin interface includes `on-input(text) -> input-action`.
The session applies the returned action to the current turn. A rewrite preserves
the input ID and origin. Cancellation stops the turn. A confirmation uses the
session approval channel and carries the reason to use if declined. Components
built against the released ABI can still load without this hook.
Implementing the interface alone does not grant access to messages.

## Opt-in Wasm prompt plugin

The engine can mount `tina/wasm-prompt`, a live `AgentPlugin` adapter for one host-selected component. Add these flags to the normal engine runner arguments:

```text
--plugin-component=/absolute/path/to/plugin.component.wasm
--plugin-grant=session.read-context
```

The artifact path selects the component. The separate grant allows it to read only the current session ID and model. The runner enables the adapter through the engine environment. Without an artifact, the default plugin set stays unchanged. The sample context-reading plugin fails its prompt hook without this grant, before a provider request or tool execution.

The versioned engine import is `tina:plugin-host/session@0.1.0`. `open` issues a lease. Async `on-prompt` sends a session/model snapshot to the host. The host runs the plugin in its own Store, and the plugin can read that immutable frame through `session.read-context`. The adapter appends the returned section to Tina's actual `TurnContext.promptSections`. The host never calls back into the suspended engine Store. `closeSession` revokes the lease and retires that Store. Reload creates a new adapter, lease and Store.

A newly built engine component requires the updated wasm.dart runner, including when no plugin is configured. The runner keeps the existing Stage 0–6 imports and tested-module protocol. Apply the paired repository changes together.

`bin/plugin_lifecycle_probe.dart` runs inside Wasm with the production adapter, `Host`, `PluginManager`, and `ScriptedProvider`. It checks completed turns, unload with the same session and transcript continuing, stale lease refusal, fresh reload, and repeated close of an old adapter. Its checks throw in product builds. Build it through the same hook as `bin/engine.dart`, then run with `--no-stdin` and the two plugin flags above. It needs no provider server or filesystem preopens.

The engine's owner API supports live plugin selection. New pipes/TUI plugin-management controls and compile-on-load are not part of this slice. Epoch interruption, memory budgets and cancellation of active guest execution remain open. The current async import offloads synchronous plugin execution to Tokio's blocking pool; synchronous open/close can still wait for that execution.
