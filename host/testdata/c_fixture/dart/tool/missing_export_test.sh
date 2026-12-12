#!/bin/sh
# The missing-export case: a packaging regression must FAIL AT BUILD TIME
# with the missing symbol's name in the error.
#
# The componentizer's export check (host/src/componentize/mod.rs,
# validate_extra_import) is the hook: for every program import whose
# module names an extra module, the module must export a function of that
# name with the same core signature. This script proves it fires:
#
#   1. take the real wasm32 fixture module and rename its `fix_count`
#      export (same byte length, so the binary stays well-formed — the
#      shape of a typo or a stale/packaging regression);
#   2. run the packaging step with that module in place of the real one;
#   3. require the failure and require the error to name `fix_count`.
#
# Env: TINA_COMPONENTIZE, RUNTIME_HELPERS, C_MODULE, WORK (defaults as in
#      build_wasm.sh).
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)
host_dir=$(cd ../../.. && pwd)

COMPONENTIZE=${TINA_COMPONENTIZE:-$host_dir/crates/tina_componentize/target/release/tina-componentize}
RUNTIME_HELPERS=${RUNTIME_HELPERS:-$host_dir/toolchain/assets/runtime_helpers.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}
C_MODULE=${C_MODULE:-$fixture_dir/build/wasm32-unknown-unknown/release/fixture.wasm}
ASSET_ID='package:c_fixture/src/c_fixture_native.dart'

CORE="$WORK/app.dart2.wasm"
ABI="lib/src/components/wasmdart_tests_fixture_app.json"
MISSING="$WORK/fixture-missing-export.wasm"
LOG="$WORK/missing-export.log"

[ -x "$COMPONENTIZE" ] || { echo "packaging tool not found: $COMPONENTIZE (cargo build --release -p tina-componentize)" >&2; exit 1; }
[ -f "$RUNTIME_HELPERS" ] || { echo "runtime_helpers.wasm not found: $RUNTIME_HELPERS" >&2; exit 1; }
[ -f "$C_MODULE" ] || { echo "C module not found: $C_MODULE (run ../build.sh)" >&2; exit 1; }
# The core module carries the imports the export check is driven by; build
# it (and the component) when it is not there yet.
[ -f "$CORE" ] || "$package/tool/build_wasm.sh"
[ -f "$CORE" ] || { echo "core module not found: $CORE" >&2; exit 1; }

mkdir -p "$WORK"

# 1. Rename the export. `fix_count` -> `fix_counT`: same length, so the
#    export section stays well-formed and the module still validates; the
#    Dart program's import of `fix_count` now names an export that is not
#    there.
python3 - "$C_MODULE" "$MISSING" <<'PY'
import sys

source, target = sys.argv[1], sys.argv[2]
data = open(source, "rb").read()
old, new = b"fix_count", b"fix_counT"
occurrences = data.count(old)
if occurrences == 0:
    raise SystemExit(f"no {old!r} in {source}: the fixture module changed")
data = data.replace(old, new)
open(target, "wb").write(data)
print(f"renamed {occurrences} occurrence(s) of fix_count to fix_counT in {target}")
PY

# 2. The packaging step must fail, and the error must name the symbol.
echo "=== componentize with the renamed export (must fail)"
if "$COMPONENTIZE" \
    --core "$CORE" \
    --abi "$ABI" \
    --runtime-helpers "$RUNTIME_HELPERS" \
    --world fixture-app \
    --module "$ASSET_ID=$MISSING" \
    --output "$WORK/should-not-exist.component.wasm" \
    > "$LOG" 2>&1; then
  echo "FAIL: the packaging step accepted a module without the fix_count export" >&2
  cat "$LOG" >&2
  exit 1
fi
cat "$LOG"

grep -q "fix_count" "$LOG" || {
  echo "FAIL: the error does not name the missing symbol (fix_count):" >&2
  cat "$LOG" >&2
  exit 1
}
grep -q "has no function export named" "$LOG" || {
  echo "FAIL: the error is not the export check's:" >&2
  cat "$LOG" >&2
  exit 1
}
[ ! -f "$WORK/should-not-exist.component.wasm" ] || {
  echo "FAIL: the failed packaging step left an output behind" >&2
  exit 1
}

echo "PASS: the missing export fails at componentize time and names the symbol"
