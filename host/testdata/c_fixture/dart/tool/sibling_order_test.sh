#!/bin/sh
# The positive sibling case: valid dependencies passed in REVERSE order
# (the consumer before its provider) package and execute correctly.
#
# The provider is a stateless sibling — a pure function, no static data,
# no stack, only the shared memory import — and the consumer is the
# stackless fixture dividing by the sibling's value. The packaging step
# reorders the instantiation (provider first) and the case runner records
# the same values as the native reference (the fixture app's two cases):
# 6 / divisor() = 6 / 2 = 3.0, and the WasmI32 constructor's 5.
#
# This is the counterpart to link_failure_cases.sh's unsafe-layout case:
# the same graph shape (a consumer importing a sibling) is fine when the
# modules stay within the shared-memory contract.
#
# Env: DART, DART2WASM_SNAPSHOT, PLATFORM_DILL, WASM_CC, TINA_COMPONENTIZE,
#      RUNTIME_HELPERS, CASE_RUNNER, CASE_RUNNER_TIMEOUT, OUT, WORK
#      (defaults as in build_wasm.sh), SKIP_BUILD=1 to reuse an existing
#      core module.
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)
host_dir=$(cd ../../.. && pwd)

DART=${DART:-$(command -v dart)}
WASM_CC=${WASM_CC:-clang}
COMPONENTIZE=${TINA_COMPONENTIZE:-$host_dir/crates/tina_componentize/target/release/tina-componentize}
RUNTIME_HELPERS=${RUNTIME_HELPERS:-$host_dir/toolchain/assets/runtime_helpers.wasm}
CASE_RUNNER=${CASE_RUNNER:-$host_dir/target/debug/tina-case-runner}
CASE_RUNNER_TIMEOUT=${CASE_RUNNER_TIMEOUT:-300}
OUT=${OUT:-$fixture_dir/build/sibling-order.component.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}
CORE="$WORK/app.dart2.wasm"
# The import module name of the FFI externals (the binding file's asset
# id): the consumer is the fixture, linked under the name the program
# imports it by.
ASSET_ID='package:c_fixture/src/c_fixture_native.dart'

[ -x "$COMPONENTIZE" ] || { echo "packaging tool not found: $COMPONENTIZE (cargo build --release -p tina-componentize)" >&2; exit 1; }
[ -f "$RUNTIME_HELPERS" ] || { echo "runtime_helpers.wasm not found: $RUNTIME_HELPERS" >&2; exit 1; }
[ -x "$CASE_RUNNER" ] || { echo "case runner not found: $CASE_RUNNER (cargo build -p tina-wasm-host --bin tina-case-runner)" >&2; exit 1; }
# The program module carries the fixture imports; build it when missing.
[ -f "$CORE" ] || "$package/tool/build_wasm.sh"
[ -f "$CORE" ] || { echo "core module not found: $CORE" >&2; exit 1; }

mkdir -p "$WORK"

# 1. The stateless provider and the stackless consumer, from C.
cat > "$WORK/provider.c" <<'EOF'
// A stateless sibling: no static data, no stack, only the shared memory
// import. Its single export is a pure function.
int divisor(void) { return 2; }
EOF
python3 - "$fixture_dir/fixture.c" "$WORK/consumer.c" <<'PY'
import sys
source = open(sys.argv[1]).read()
source = source.replace('#include "fixture.h"', '''#include "fixture.h"
__attribute__((import_module("base"), import_name("divisor")))
extern int divisor(void);''')
source = source.replace('out->ratio = (double)count / 2.0;', 'out->ratio = (double)count / divisor();')
open(sys.argv[2], "w").write(source)
PY
printf '%s\n' > "$WORK/provider.allow"
printf '%s\n' dart_realloc dart_free divisor > "$WORK/consumer.allow"
"$WASM_CC" --target=wasm32 -O2 -Wall -Wextra -ffreestanding -nostdlib \
  -Wl,--no-entry -Wl,--import-memory -Wl,-z,stack-size=0 \
  -Wl,--allow-undefined-file="$WORK/provider.allow" \
  -Wl,--export=divisor -o "$WORK/provider.wasm" "$WORK/provider.c"
"$WASM_CC" --target=wasm32 -O2 -Wall -Wextra -ffreestanding -nostdlib \
  -Wl,--no-entry -Wl,--import-memory -Wl,-z,stack-size=0 \
  -Wl,--allow-undefined-file="$WORK/consumer.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -o "$WORK/consumer.wasm" "$WORK/consumer.c" -I "$fixture_dir"

# 2. Package with the CONSUMER FIRST: the provider is passed after the
#    module that imports it, so the linker must reorder the
#    instantiation. The packaging tool removes a previous run's output
#    and report at these paths before it links (the atomic-rebuild
#    contract), so a failed rebuild cannot leave an older component to
#    run.
"$COMPONENTIZE" \
  --core "$CORE" \
  --abi lib/src/components/wasmdart_tests_fixture_app.json \
  --runtime-helpers "$RUNTIME_HELPERS" \
  --world fixture-app \
  --module "$ASSET_ID=$WORK/consumer.wasm" \
  --module "base=$WORK/provider.wasm" \
  --output "$OUT" \
  --report "$WORK/sibling-order-report.json" | grep -E "extra modules|shared memories"

# 3. Run it and check the recorded values. The case runner's HOME is an
#    empty directory (as in wasm_test.sh): no Tina config is found, and
#    none is needed.
empty_home=$WORK/empty-home
rm -rf "$empty_home"
mkdir -p "$empty_home"
if command -v timeout >/dev/null 2>&1; then
  HOME=$empty_home timeout "$CASE_RUNNER_TIMEOUT" "$CASE_RUNNER" "$OUT" > "$WORK/sibling-order-output.jsonl"
else
  HOME=$empty_home "$CASE_RUNNER" "$OUT" > "$WORK/sibling-order-output.jsonl"
fi
cat "$WORK/sibling-order-output.jsonl"

python3 - "$WORK/sibling-order-output.jsonl" <<'PY'
import json
import sys

# The fixture app's two cases, as in wasm_test.sh: case 0 the eight
# values (here 6 / divisor() = 6 / 2 = 3.0), case 1 the WasmI32
# constructor value.
expected = [
    ("int", 5),
    ("int", 6),
    ("int", 6),
    ("double", 3.0),
    ("bool", True),
    ("int", 0),
    ("double", 0.0),
    ("bool", False),
]
ctor_expected = [("int", 5)]

records = {}
events = {}
current = None
with open(sys.argv[1]) as source:
    for line in source:
        line = line.strip()
        if not line.startswith("{"):
            continue
        event = json.loads(line)
        kind = event.get("type")
        test = event.get("test")
        if kind == "start":
            current = test
            events.setdefault(test, []).append("start")
        elif kind == "end":
            events.setdefault(test, []).append("end")
        elif kind in ("int", "double", "bool", "string"):
            records.setdefault(current, []).append((kind, event["value"]))
if events.get(0) != ["start", "end"] or events.get(1) != ["start", "end"]:
    raise SystemExit(f"expected one start/end pair for tests 0 and 1, got {events}")
if records.get(0) != expected:
    raise SystemExit(
        "the reverse-ordered pair recorded values that differ from the native reference:\n"
        f"  expected: {expected}\n"
        f"  recorded: {records.get(0)}"
    )
if records.get(1) != ctor_expected:
    raise SystemExit(
        "the WasmI32 constructor case did not record the constructor value:\n"
        f"  expected: {ctor_expected}\n"
        f"  recorded: {records.get(1)}"
    )
print("PASS: valid reverse-ordered dependencies package and execute correctly")
PY
