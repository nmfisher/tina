# Vendored Dart packages for the pub-free compile path

The standard-world compile path generates `.dart_tool/package_config.json`
in Rust (`host/src/package_config.rs`) instead of running `dart pub get`:
the only packages a standard plugin needs are the configured wasm.dart
checkout's `wasm_components` (the component runtime the generated bindings
import) and the packages that runtime itself imports. Everything that is
NOT a wasm.dart package lives here, verbatim, and is embedded into the host
binary (`EMBEDDED_PACKAGES` in `host/src/compile_service.rs`) so a shipped
host needs no repository checkout and no pub cache.

## meta 1.19.0

- Why: the pre-generated standard-world bindings annotate exported
  functions with `@RecordUse()` from `package:meta/meta.dart` (dart2wasm's
  `--recorded-uses` input), and `wasm_components` imports `meta` itself.
  Without a resolvable `meta`, dart2wasm cannot compile the bindings.
- Source: pub.dev archive `meta-1.19.0.tar.gz`
  (`https://pub.dev/api/archives/meta-1.19.0.tar.gz`), sha256
  `307249ce4ff29d58a18e97f6345f539382eb9c9c29ecda628900f31de0443dd9` —
  the exact version the wasm.dart workspace lockfile pins.
- License: BSD-3-Clause (`meta/LICENSE`, the Dart project authors).
- Contents: `lib/` (the package), `LICENSE`, `pubspec.yaml` (provenance
  only: the compiler reads the language version from the generated package
  config, never from this file), `README.md`.
- Pinned per file by `the_embedded_packages_are_pinned` in
  `host/tests/compile_service_test.rs`:

  | file                   | sha256                                                           |
  |------------------------|------------------------------------------------------------------|
  | `lib/meta.dart`        | `79968b49fd76625bf420b706d532354e05cedc578ffdded0413c5e7bc0411862` |
  | `lib/meta_meta.dart`   | `a0bc9324c61f02762f801c8aa8fea561c969e3567f010b0ea1897fe9b1eefb03` |
  | `lib/dart2js.dart`     | `68127bd7e767b17e5ab3ffa6c37ec5b5cfa3a374ec487e9e29ff4db9908a6935` |

To upgrade: download the new archive, verify its sha256 against the
pub.dev listing, copy `lib/`, update the table and the test constants.

## wasm_components 0.1.1-preview.0

- Why: every standard plugin's generated bindings import the component
  runtime `package:wasm_components/wasm_components.dart`, so dart2wasm needs
  its sources to compile anything. The dev path resolves them from the
  configured wasm.dart checkout; the compiler add-on path (no checkout, no
  SDK) resolves them from this copy, which `build.rs` embeds into the host
  (`EMBEDDED_WASM_COMPONENTS`, one `include_bytes!` per file, emitted as a
  table so the 38 files stay in sync with the directory) and
  `CompileService::wasm_components_root` materializes under the work root.
- Source: `pkg/wasm_components` of [nmfisher/wasm.dart](https://github.com/nmfisher/wasm.dart)
  `main` at `8b96d2a` (`lib/`, `pubspec.yaml`, `LICENSE`), paired with the
  release runner for linear-time concatenation of UTF-8 decoder chunks. Apache-2.0 (`wasm_components/LICENSE`, the
  Dart project authors).
- Not embedded: the package's own `dependencies` (`collection`, `meta`).
  `meta` is the vendored copy above; `collection` is not on the standard
  plugin's import graph (the generated bindings never reach it), so the
  generated package_config lists `wasm_components` and `meta` only — as
  before.
- Pinned as a whole by `the_embedded_wasm_components_are_pinned`
  (`host/tests/compile_service_test.rs`): the sha256 over the sorted
  `"<sha256 of file>  <relative path>"` lines of every file,
  `49d7931c859a95ab9f6a6ce30b66a10745d9bd9f03f068fee67106d53ff5680b`.

To upgrade: copy the new `lib/`, `pubspec.yaml` and `LICENSE` from the
checkout the bindings were generated against, recompute the tree digest
(`cd host/toolchain/dart-packages/wasm_components && find . -type f |
LC_ALL=C sort | while read f; do printf '%s  %s\n' "$(sha256sum "$f" |
cut -d' ' -f1)" "${f#./}"; done | sha256sum` — `LC_ALL=C`, the byte order
the test's `sort()` uses), update it here and in the test, and rerun the
gated compile tests (the generated bindings must still resolve against it).

## runtime_helpers.wasm (host/toolchain/assets/)

The componentizer's runtime module (`libc` for the component), from the same
checkout's `pkg/wasm_tools/assets/runtime_helpers.wasm` — built there on
nightly as `tool/build_wasm_runner.sh` describes (the release checkout does
not carry it). The dev path reads the checkout's copy; the add-on path
embeds this one (`EMBEDDED_RUNTIME_HELPERS`, 24 KB), pinned by sha256
`ba527d99755b34e96f2613437d11a22426a5376c1ccf09240fa42b988383f84d` in
`the_embedded_runtime_helpers_are_pinned`. The in-process componentizer's
A/B test (`host/tests/componentize_test.rs`) proves the embedded bytes
produce the component the Dart componentizer does.
