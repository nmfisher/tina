#!/bin/bash
# Build the AOT wasm_tools bundle the compile service uses for
# componentize: turns the ~18s Dart-JIT startup into a ~25ms AOT
# invocation. Run once per toolchain; point the host at the output with
# --plugin-compile-componentize-bin=<output>/bundle/bin/wasm_tools.
#
# usage: build_componentize_aot.sh <wasm.dart-checkout> <dart-sdk> <output-dir>
set -euo pipefail
repo=$(cd "$1" && pwd)
sdk=${2:-$HOME/stable-sdk/dart-sdk}
output=$(mkdir -p "$3" && cd "$3" && pwd)

if [[ ! -f "$repo/pkg/wasm_tools/bin/wasm_tools.dart" ]]; then
  echo "wasm_tools package not found under $repo/pkg/wasm_tools" >&2
  exit 1
fi
if [[ ! -x "$sdk/bin/dart" ]]; then
  echo "Dart SDK not found at $sdk" >&2
  exit 1
fi

cd "$repo/pkg/wasm_tools"
PATH="$sdk/bin:$PATH" "$sdk/bin/dart" build cli -o "$output/wt-aot"
echo "AOT wasm_tools bundle: $output/wt-aot/bundle/bin/wasm_tools"
