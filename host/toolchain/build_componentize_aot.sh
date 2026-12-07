#!/bin/bash
# Build the reference AOT wasm_tools bundle: the compile service's DEV
# componentize subprocess path (--plugin-compile-componentize-bin), kept
# for A/B against the in-process componentizer (host/src/componentize.rs)
# and for regression. The standard path never uses it.
#
# The checkout must carry the hook-free `wasm_tools componentize` command
# (the second half of `compile`, driven by --module/--abi/
# --runtime-helpers files). Upstream wasm.dart lost it with the 0c5aecd
# container; the reconstructed form lives in the tina toolchain notes
# (host/README.md, "Componentize").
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
if ! grep -rq "ComponentizeCommand" "$repo/pkg/wasm_tools/lib/src/"; then
  echo "wasm_tools at $repo has no 'componentize' command (the hook-free assembler);" >&2
  echo "this bundle would not serve --plugin-compile-componentize-bin." >&2
  exit 1
fi
if [[ ! -x "$sdk/bin/dart" ]]; then
  echo "Dart SDK not found at $sdk" >&2
  exit 1
fi

cd "$repo/pkg/wasm_tools"
PATH="$sdk/bin:$PATH" "$sdk/bin/dart" build cli -o "$output/wt-aot"
echo "AOT wasm_tools bundle: $output/wt-aot/bundle/bin/wasm_tools"
