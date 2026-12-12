#!/bin/sh
# The step-3 pass condition, as one CI-able command:
#
#   build the C fixture, the Dart component (C module linked in), run it
#   under Wasmtime through the repo's case runner, and check the values
#   the guest recorded against the native reference test.
#
# Expected output (one JSON line per result-collector record):
#   int 5    code points in "héllo"
#   int 6    bytes in "héllo" (the é is two bytes)
#   int 6    fix_fill(6).count
#   double 3 fix_fill(6).ratio
#   bool true fix_fill(6).ok
#   int 0    fix_fill(0).count
#   double 0 fix_fill(0).ratio
#   bool false fix_fill(0).ok
#
# Env: DART, WASM_CC, TINA_COMPONENTIZE, RUNTIME_HELPERS, OUT,
#      CASE_RUNNER (default: <host>/target/debug/tina-case-runner),
#      CASE_RUNNER_TIMEOUT (seconds, default 300; `timeout` when present),
#      SKIP_BUILD=1 to reuse an existing, already-packaged component —
#      explicit reuse of a finished build, never a fallback for a failed
#      one (build_wasm.sh builds the C module from current source first
#      and its failure stops this script).
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)
host_dir=$(cd ../../.. && pwd)

if [ "${SKIP_BUILD:-0}" != 1 ]; then
  "$package/tool/build_wasm.sh"
fi

CASE_RUNNER=${CASE_RUNNER:-$host_dir/target/debug/tina-case-runner}
CASE_RUNNER_TIMEOUT=${CASE_RUNNER_TIMEOUT:-300}
OUT=${OUT:-$fixture_dir/build/app.component.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}

[ -x "$CASE_RUNNER" ] || { echo "case runner not found: $CASE_RUNNER (cargo build -p tina-wasm-host --bin tina-case-runner)" >&2; exit 1; }
[ -f "$OUT" ] || { echo "component not found: $OUT" >&2; exit 1; }

mkdir -p "$WORK"
# The case runner needs no Tina config (it must run on a clean CI
# machine). The proof is made explicit here: the runner's HOME is an
# empty directory, so on a dev box WITH ~/.tina/config the run is the
# clean machine's — no config found, none needed. A wedged guest must
# fail the run, not hang CI. `timeout` is not on every macOS, so it is
# used when present and the CI job carries its own step timeout.
empty_home=$WORK/empty-home
rm -rf "$empty_home"
mkdir -p "$empty_home"
if command -v timeout >/dev/null 2>&1; then
  HOME=$empty_home timeout "$CASE_RUNNER_TIMEOUT" "$CASE_RUNNER" "$OUT" > "$WORK/case-output.jsonl"
else
  HOME=$empty_home "$CASE_RUNNER" "$OUT" > "$WORK/case-output.jsonl"
fi
cat "$WORK/case-output.jsonl"

python3 - "$WORK/case-output.jsonl" <<'PY'
import json
import sys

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
records = []
events = []
with open(sys.argv[1]) as source:
    for line in source:
        line = line.strip()
        if not line.startswith("{"):
            continue
        event = json.loads(line)
        kind = event.get("type")
        if kind == "start":
            events.append(kind)
        elif kind == "end":
            events.append(kind)
        elif kind in ("int", "double", "bool", "string"):
            records.append((kind, event["value"]))
if events != ["start", "end"]:
    raise SystemExit(f"expected one start/end pair, got {events}")
if records != expected:
    raise SystemExit(
        "recorded values differ from the native reference:\n"
        f"  expected: {expected}\n"
        f"  recorded: {records}"
    )
print(f"PASS: {len(records)} recorded values match the native reference")
PY
