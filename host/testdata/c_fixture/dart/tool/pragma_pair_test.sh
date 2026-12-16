#!/bin/sh
# The dart2wasm import-pragma pair, refused by name when half-written
# (PR #118 review round 3, S2). The patched dart2wasm accepts an import
# spelled two ways: the one-string `wasm:import` '<module>.<name>', or the
# pair `wasm:import-module` / `wasm:import-name` — the FFI transform's form,
# for asset ids that contain dots (see build_wasm.sh). A member carrying
# only one of the pair used to read as an import with no name and crash
# later on a null; it must instead fail the compile, naming the pragma that
# is missing and the member. Three compiles with the patched snapshot, the
# flag set build_wasm.sh uses:
#
#   1. only `wasm:import-module`  -> fails; the message names
#      'wasm:import-name' as missing, and the procedure
#   2. only `wasm:import-name`    -> the mirror image
#   3. both                       -> compiles: the pair form still works
#
# Env: DART (a full 3.14.x SDK), DART2WASM_SNAPSHOT (the patched dart2wasm;
#      default: the SDK's own), PLATFORM_DILL, WORK (default: build/pragma).
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)

DART=${DART:-$(command -v dart)}
[ -n "$DART" ] || { echo "no Dart SDK: set DART=/path/to/dart-sdk/bin/dart" >&2; exit 1; }
sdk=$(cd "$(dirname "$DART")/.." && pwd)
[ -x "$sdk/bin/dartaotruntime" ] || { echo "$sdk is not a full Dart SDK (no dartaotruntime)" >&2; exit 1; }

SNAPSHOT=${DART2WASM_SNAPSHOT:-$sdk/bin/snapshots/dart2wasm_product.snapshot}
PLATFORM_DILL=${PLATFORM_DILL:-$sdk/lib/_internal/dart2wasm_standalone_platform.dill}
WORK=${WORK:-$fixture_dir/build/pragma}
[ -f "$SNAPSHOT" ] || { echo "dart2wasm snapshot not found: $SNAPSHOT (set DART2WASM_SNAPSHOT)" >&2; exit 1; }
[ -f "$PLATFORM_DILL" ] || { echo "platform dill not found: $PLATFORM_DILL (set PLATFORM_DILL)" >&2; exit 1; }

rm -rf "$WORK"
mkdir -p "$WORK"

compile() {
  # compile <name> -> dart2wasm's exit status; its output is $WORK/<name>.log
  "$sdk/bin/dartaotruntime" "$SNAPSHOT" \
    --platform "$PLATFORM_DILL" \
    --standalone \
    --enable-experimental-wasm-interop \
    --enable-experimental-ffi \
    --no-strip-wasm \
    -O0 \
    "$WORK/$1.dart" "$WORK/$1.wasm" > "$WORK/$1.log" 2>&1
}

expect_failure() {
  # expect_failure <name> <present> <missing>
  if compile "$1"; then
    echo "FAIL: $1.dart compiled: a member with only '$2' must be refused" >&2
    return 1
  fi
  if ! grep -q "has the pragma '$2' but not '$3'" "$WORK/$1.log"; then
    echo "FAIL: $1.dart failed without naming the missing pragma '$3':" >&2
    sed 's/^/  | /' "$WORK/$1.log" >&2
    return 1
  fi
  if ! grep -q "Wasm import 'half'" "$WORK/$1.log"; then
    echo "FAIL: $1.dart failed without naming the procedure:" >&2
    sed 's/^/  | /' "$WORK/$1.log" >&2
    return 1
  fi
  echo "PASS: $1.dart refused by name ($(grep -o "has the pragma '[^']*' but not '[^']*'" "$WORK/$1.log"))"
}

cat > "$WORK/only_module.dart" <<'EOF'
@pragma("wasm:import-module", "env")
external int half();
void main() {
  print(half());
}
EOF
cat > "$WORK/only_name.dart" <<'EOF'
@pragma("wasm:import-name", "half")
external int half();
void main() {
  print(half());
}
EOF
cat > "$WORK/both.dart" <<'EOF'
@pragma("wasm:import-module", "env")
@pragma("wasm:import-name", "half")
external int half();
void main() {
  print(half());
}
EOF

expect_failure only_module wasm:import-module wasm:import-name
expect_failure only_name wasm:import-name wasm:import-module

if compile both; then
  [ -f "$WORK/both.wasm" ] || { echo "FAIL: both.dart compiled but no module was written" >&2; exit 1; }
  echo "PASS: both.dart (the pair form) compiles"
else
  echo "FAIL: both.dart did not compile:" >&2
  sed 's/^/  | /' "$WORK/both.log" >&2
  exit 1
fi
echo "PASS: the import pragma pair is refused by name when half-written, and compiles whole"
