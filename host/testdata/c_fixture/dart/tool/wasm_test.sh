#!/bin/sh
# The PR 2 pass condition, as one CI-able command:
#
#   1. build the native AOT app and run it — the eight values from the
#      reference backend (dart:ffi `@Native` over the hook-built library);
#   2. build the C fixture, the Dart component (same declarations, C module
#      linked in), run it under Wasmtime through the repo's case runner;
#   3. check that both backends recorded the same eight values, and that
#      the wasm run's second case recorded the `WasmI32` constructor value
#      (the dart2wasm bug the SDK patch fixes).
#
# Expected records, in order (both backends):
#   int 5    code points in "héllo"
#   int 6    bytes in "héllo" (the é is two bytes)
#   int 6    fix_fill(6).count
#   double 3 fix_fill(6).ratio
#   bool true fix_fill(6).ok
#   int 0    fix_fill(0).count
#   double 0 fix_fill(0).ratio
#   bool false fix_fill(0).ok
# and, wasm only (case 1): int 5 — `WasmI32(fromC).toIntSigned()`.
#
# Env: DART, DART2WASM_SNAPSHOT (the patched dart2wasm; default: the SDK's
#      own snapshot), PLATFORM_DILL, WASM_CC, WASM_DART, TINA_COMPONENTIZE,
#      RUNTIME_HELPERS, OUT,
#      CASE_RUNNER (default: <host>/target/debug/tina-case-runner),
#      CASE_RUNNER_TIMEOUT (seconds, default 300; `timeout` when present),
#      NATIVE_DIR (default: <fixture>/build/native),
#      SKIP_BUILD=1 to reuse an existing, already-packaged component and
#      native app — explicit reuse of a finished build, never a fallback
#      for a failed one (build_wasm.sh builds the C module from current
#      source first and its failure stops this script).
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)
host_dir=$(cd ../../.. && pwd)

DART=${DART:-$(command -v dart)}
[ -n "$DART" ] || { echo "no Dart SDK: set DART=/path/to/dart-sdk/bin/dart" >&2; exit 1; }

CASE_RUNNER=${CASE_RUNNER:-$host_dir/target/debug/tina-case-runner}
CASE_RUNNER_TIMEOUT=${CASE_RUNNER_TIMEOUT:-300}
OUT=${OUT:-$fixture_dir/build/app.component.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}
NATIVE_DIR=${NATIVE_DIR:-$fixture_dir/build/native}
NATIVE_EXE=${NATIVE_EXE:-$NATIVE_DIR/bundle/bin/fixture_native_app}

[ -x "$CASE_RUNNER" ] || { echo "case runner not found: $CASE_RUNNER (cargo build -p tina-wasm-host --bin tina-case-runner)" >&2; exit 1; }

if [ "${SKIP_BUILD:-0}" != 1 ]; then
  # Package resolution for both builds (offline when the lockfile is
  # current; a fresh checkout without a warm pub cache falls back to a
  # normal fetch).
  if [ ! -f .dart_tool/package_config.json ]; then
    "$DART" pub get --offline || "$DART" pub get
  fi

  # The wasm component: build_wasm.sh runs dart2wasm on the same binding
  # file with --enable-experimental-ffi and links the C module in.
  "$package/tool/build_wasm.sh"

  # The native AOT app. `dart build cli` runs the package's build hook,
  # which compiles fixture.c into the code asset the @Native externals
  # resolve through — the reference build for the same declarations.
  # (`dart compile exe` refuses packages with build hooks in 3.14.)
  rm -rf "$NATIVE_DIR"
  "$DART" build cli -t bin/fixture_native_app.dart -o "$NATIVE_DIR"
fi

mkdir -p "$WORK"
[ -f "$OUT" ] || { echo "component not found: $OUT" >&2; exit 1; }
[ -x "$NATIVE_EXE" ] || { echo "native app not found: $NATIVE_EXE" >&2; exit 1; }

"$NATIVE_EXE" > "$WORK/native-output.jsonl"
echo "=== native AOT records:"
cat "$WORK/native-output.jsonl"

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
echo "=== wasm records:"
cat "$WORK/case-output.jsonl"

python3 - "$WORK/native-output.jsonl" "$WORK/case-output.jsonl" <<'PY'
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
ctor_expected = [("int", 5)]


def parse(path):
    """-> {test number: [records]}, and the start/end events per test.

    Only the start/end events carry the test number; the records in
    between belong to the test that last started."""
    records = {}
    events = {}
    current = None
    with open(path) as source:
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
    return records, events


native_records, native_events = parse(sys.argv[1])
wasm_records, wasm_events = parse(sys.argv[2])

if native_events.get(0) != ["start", "end"]:
    raise SystemExit(f"native: expected one start/end pair for test 0, got {native_events}")
if native_records.get(0) != expected:
    raise SystemExit(
        "native AOT recorded values differ from the expected reference:\n"
        f"  expected: {expected}\n"
        f"  native:   {native_records.get(0)}"
    )
print(f"native AOT: {len(native_records[0])} recorded values match the reference")

if wasm_events.get(0) != ["start", "end"] or wasm_events.get(1) != ["start", "end"]:
    raise SystemExit(f"wasm: expected one start/end pair for tests 0 and 1, got {wasm_events}")
if wasm_records.get(0) != expected:
    raise SystemExit(
        "wasm recorded values differ from the native reference:\n"
        f"  expected: {expected}\n"
        f"  recorded: {wasm_records.get(0)}"
    )
print(f"wasm: {len(wasm_records[0])} recorded values match the native reference")

if wasm_records.get(1) != ctor_expected:
    raise SystemExit(
        "the WasmI32 constructor case did not record the constructor value:\n"
        f"  expected: {ctor_expected}\n"
        f"  recorded: {wasm_records.get(1)}"
    )
print("wasm: the WasmI32 constructor case recorded the value (the dart2wasm patch is in effect)")

if native_records.get(0) != wasm_records.get(0):
    raise SystemExit("the two backends disagree on the eight values")
print("PASS: native AOT and Dart/Wasm agree on the 8 recorded values")
PY
