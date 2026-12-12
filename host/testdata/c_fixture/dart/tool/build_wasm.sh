#!/bin/sh
# Build the fixture app as a WebAssembly component with the C module
# linked in. This is the pipeline PR 2 proves:
#
#   fixture.c --clang--> fixture.wasm (wasm32 core module)
#   bin/fixture_app.dart --dart2wasm--> app.dart2.wasm (core module)
#   app.dart2.wasm + fixture.wasm + runtime_helpers.wasm
#       --tina-componentize--> app.component.wasm
#
# The Dart side is the SAME `@Native` FFI declaration file the native
# reference test uses (`lib/src/c_fixture_native.dart`): dart2wasm lowers
# `@Native<...>() external` to a core import `<asset id>.<symbol>` and
# passes `Pointer<T>` as an i32 address in the shared linear memory. That
# needs the patched dart2wasm — the `--enable-experimental-ffi` flag plus
# the SDK patch that resolves the import module/name when the asset id
# contains dots and fixes the `WasmI32` constructor:
#   host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch
# (built by host/toolchain/build_dart_embedder.sh; the bundle ships the
# patched snapshot under dart2wasm/).
#
# The packaging tool does the wiring: the program imports
# `package:c_fixture/src/c_fixture_native.dart.fix_count` etc. (the asset
# id is the import module name), the tool instantiates the module of that
# name and passes it to the program instantiation. The same tool resolves
# dart:ffi's `ffi.memory` import to the runtime helpers' memory — the one
# the C module is instantiated with, passed under the `ffi` name — so a
# pointer `fix_malloc` returns is valid where Dart reads it (one linear
# memory; a module with a memory of its own is rejected).
#
# Env:
#   DART                 Dart 3.14.x executable (default: dart on PATH)
#   WASM_CC              wasm32 C compiler + linker (default: clang)
#   DART2WASM_SNAPSHOT   the dart2wasm AOT snapshot to run (default: the
#                        SDK's own; pass the bundle's patched one for the
#                        FFI declarations to compile)
#   PLATFORM_DILL        the platform dill matching the snapshot (default:
#                        the SDK's own)
#   C_MODULE             an explicit prebuilt C module; when set, the C
#                        build is skipped and this file is packaged as-is
#   WASM_DART            wasm.dart checkout (for witgen; optional)
#   TINA_COMPONENTIZE    the packaging tool binary
#   RUNTIME_HELPERS      runtime_helpers.wasm
#   OUT                  output component
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)
host_dir=$(cd ../../.. && pwd)

DART=${DART:-$(command -v dart)}
if [ -z "$DART" ]; then
  echo "no Dart SDK: set DART=/path/to/dart-sdk/bin/dart" >&2
  exit 1
fi
case $("$DART" --version 2>&1) in
  *"3.14."*) ;;
  *) echo "refusing: $DART is not the pinned Dart 3.14.x SDK: $("$DART" --version 2>&1)" >&2
     exit 1 ;;
esac
sdk=$(cd "$(dirname "$DART")/.." && pwd)
if [ ! -x "$sdk/bin/dartaotruntime" ]; then
  echo "$sdk is not a full Dart SDK (no dartaotruntime)" >&2
  exit 1
fi

# The import module name of the FFI externals is the `@DefaultAsset` id of
# the binding file; the packaging tool links the C module under that name.
ASSET_ID='package:c_fixture/src/c_fixture_native.dart'

COMPONENTIZE=${TINA_COMPONENTIZE:-$host_dir/crates/tina_componentize/target/release/tina-componentize}
RUNTIME_HELPERS=${RUNTIME_HELPERS:-$host_dir/toolchain/assets/runtime_helpers.wasm}
OUT=${OUT:-$fixture_dir/build/app.component.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}
C_MODULE=${C_MODULE:-}
SNAPSHOT=${DART2WASM_SNAPSHOT:-$sdk/bin/snapshots/dart2wasm_product.snapshot}
PLATFORM_DILL=${PLATFORM_DILL:-$sdk/lib/_internal/dart2wasm_standalone_platform.dill}

[ -x "$COMPONENTIZE" ] || { echo "packaging tool not found: $COMPONENTIZE (cargo build --release -p tina-componentize)" >&2; exit 1; }
[ -f "$RUNTIME_HELPERS" ] || { echo "runtime_helpers.wasm not found: $RUNTIME_HELPERS" >&2; exit 1; }
[ -f "$SNAPSHOT" ] || { echo "dart2wasm snapshot not found: $SNAPSHOT (set DART2WASM_SNAPSHOT)" >&2; exit 1; }
[ -f "$PLATFORM_DILL" ] || { echo "platform dill not found: $PLATFORM_DILL (set PLATFORM_DILL)" >&2; exit 1; }

# 0. The C module. On a normal build it is compiled from the current
#    `fixture.c` first: packaging must consume what the source says now,
#    not an artifact an earlier build left behind. A build failure is
#    fatal even when an old module exists (`set -e` stops here), so a
#    failed rebuild never packages the old artifact. An explicitly
#    supplied C_MODULE is an override (a prebuilt module) and skips the
#    build.
if [ -z "$C_MODULE" ]; then
  "$fixture_dir/build.sh"
  C_MODULE=$fixture_dir/build/wasm32-unknown-unknown/release/fixture.wasm
fi
[ -f "$C_MODULE" ] || { echo "C module not found: $C_MODULE" >&2; exit 1; }

mkdir -p "$WORK"

# 1. Package resolution (offline when the lockfile is current; a fresh
#    checkout without a warm pub cache falls back to a normal fetch).
if [ ! -f .dart_tool/package_config.json ]; then
  "$DART" pub get --offline || "$DART" pub get
fi

# 2. The generated WIT bindings and the ABI json. Regenerate when asked;
#    the committed files are the ones the build uses by default.
if [ "${REGENERATE:-0}" = 1 ]; then
  [ -n "${WASM_DART:-}" ] || { echo "REGENERATE=1 needs WASM_DART=<wasm.dart checkout>" >&2; exit 1; }
  generated=$WORK/generated
  rm -rf "$generated"
  "$DART" --packages="$WASM_DART/.dart_tool/package_config.json" \
    run "$WASM_DART/pkg/wasm_tools/bin/wasm_tools.dart" witgen \
    --input wit/fixture.wit --output "$generated" --world fixture-app
  mkdir -p lib/src/components
  cp "$generated"/*.dart "$generated"/*.json lib/src/components/
fi

# 3. dart2wasm: the flag set wasm_tools' compiler uses (compiler.dart),
#    plus `--enable-experimental-ffi` — the declarations are dart:ffi.
#    The snapshot is the patched one when DART2WASM_SNAPSHOT names it.
"$sdk/bin/dartaotruntime" "$SNAPSHOT" \
  --platform "$PLATFORM_DILL" \
  --packages .dart_tool/package_config.json \
  --standalone \
  --enable-experimental-wasm-interop \
  --enable-experimental-ffi \
  --no-minify \
  --no-strip-wasm \
  -O0 \
  -Ddart.wasm.baseUri=file://$package/bin/ \
  -Ddart.wasm.isWindows=false \
  bin/fixture_app.dart "$WORK/app.dart2.wasm" \
  --recorded-uses "$WORK/recorded_uses.json"

# 4. Componentize with the C module linked in. The module name is the
#    binding file's asset id, exactly as dart2wasm emitted it.
"$COMPONENTIZE" \
  --core "$WORK/app.dart2.wasm" \
  --abi lib/src/components/wasmdart_tests_fixture_app.json \
  --runtime-helpers "$RUNTIME_HELPERS" \
  --world fixture-app \
  --module "$ASSET_ID=$C_MODULE" \
  --output "$OUT" \
  --report "$WORK/componentize-report.json"

echo "component: $OUT"
