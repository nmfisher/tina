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
