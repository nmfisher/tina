#!/bin/sh
# Build the fixture app as a WebAssembly component with the C module
# linked in. This is the step-3 pipeline:
#
#   fixture.c --clang--> fixture.wasm (wasm32 core module)
#   bin/fixture_app.dart --dart2wasm--> app.dart2.wasm (core module)
#   app.dart2.wasm + fixture.wasm + runtime_helpers.wasm
#       --tina-componentize--> app.component.wasm
#
# The packaging tool does the wiring: the program imports
# `fixture.fix_count` etc., the tool instantiates the module named
# `fixture` and passes it to the program instantiation. No hand-written
# glue, no per-function host wrapper.
#
# Env:
#   DART                 Dart 3.14.x executable (default: dart on PATH)
#   WASM_CC              wasm32 C compiler + linker (default: clang)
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
if [ ! -x "$sdk/bin/dartaotruntime" ] || [ ! -f "$sdk/bin/snapshots/dart2wasm_product.snapshot" ]; then
  echo "$sdk is not a full Dart SDK (no dartaotruntime / dart2wasm snapshot)" >&2
  exit 1
fi

COMPONENTIZE=${TINA_COMPONENTIZE:-$host_dir/crates/tina_componentize/target/release/tina-componentize}
RUNTIME_HELPERS=${RUNTIME_HELPERS:-$host_dir/toolchain/assets/runtime_helpers.wasm}
OUT=${OUT:-$fixture_dir/build/app.component.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}
C_MODULE=${C_MODULE:-}

[ -x "$COMPONENTIZE" ] || { echo "packaging tool not found: $COMPONENTIZE (cargo build --release -p tina-componentize)" >&2; exit 1; }
[ -f "$RUNTIME_HELPERS" ] || { echo "runtime_helpers.wasm not found: $RUNTIME_HELPERS" >&2; exit 1; }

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

# 3. dart2wasm: the same flag set wasm_tools' compiler uses (compiler.dart).
"$sdk/bin/dartaotruntime" "$sdk/bin/snapshots/dart2wasm_product.snapshot" \
  --libraries-spec "$sdk/lib/libraries.json" \
  --packages .dart_tool/package_config.json \
  --standalone \
  --enable-experimental-wasm-interop \
  --no-minify \
  --no-strip-wasm \
  -O0 \
  -Ddart.wasm.baseUri=file://$package/bin/ \
  -Ddart.wasm.isWindows=false \
  bin/fixture_app.dart "$WORK/app.dart2.wasm" \
  --recorded-uses "$WORK/recorded_uses.json"

# 4. Componentize with the C module linked in.
"$COMPONENTIZE" \
  --core "$WORK/app.dart2.wasm" \
  --abi lib/src/components/wasmdart_tests_fixture_app.json \
  --runtime-helpers "$RUNTIME_HELPERS" \
  --world fixture-app \
  --module "fixture=$C_MODULE" \
  --output "$OUT" \
  --report "$WORK/componentize-report.json"

echo "component: $OUT"
