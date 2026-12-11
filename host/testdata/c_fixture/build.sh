#!/bin/sh
# Build the C fixture two ways:
#
#   build/native/libfixture.so                       native reference
#   build/wasm32-unknown-unknown/release/fixture.wasm wasm32 core module
#
# The wasm32 output uses the same target triple and directory layout as
# the runtime helpers the component builds link (`target/wasm32-unknown-
# unknown/release/runtime_helpers.wasm` in the wasm.dart checkout). It is
# freestanding: no WASI, no libc, no `_start`. The only imports are the
# runtime helpers' allocator and memory, which the componentizer wires to
# the `libc` instance:
#
#   env.memory        (the shared linear memory)
#   env.dart_realloc  (allocation)
#   env.dart_free     (free)
#
# Env:
#   CC       native C compiler (default cc)
#   WASM_CC  wasm32 C compiler (default clang; must target wasm32)
set -eu
cd "$(dirname "$0")"

CC=${CC:-cc}
WASM_CC=${WASM_CC:-clang}

native=build/native/libfixture.so
wasm=build/wasm32-unknown-unknown/release/fixture.wasm

mkdir -p "$(dirname "$native")" "$(dirname "$wasm")"

echo "== native: $native"
"$CC" -shared -fPIC -O2 -Wall -Wextra -o "$native" fixture.c

echo "== wasm32: $wasm"
"$WASM_CC" --target=wasm32 -O2 -Wall -Wextra -nostdlib \
  -Wl,--no-entry \
  -Wl,--export-all \
  -Wl,--import-memory \
  -Wl,--allow-undefined \
  -o "$wasm" fixture.c

if command -v wasm-tools >/dev/null 2>&1; then
  echo "== wasm32 exports/imports"
  wasm-tools print "$wasm" | grep -E '^\s*\((import|export) ' || true
fi

ls -l "$native" "$wasm"
