#!/bin/sh
# The packaging boundary's failure cases, exercised through the public CLI
# (`tina-componentize`). Every case must FAIL the packaging step with a
# nonzero exit, name the offender in the error, and leave neither an
# output component nor a success report behind — and every case is a
# rebuild to the SAME paths a previous run used: the previous artifacts
# exist when the CLI starts and must be gone when it fails (the
# atomic-rebuild contract: a failed rebuild never leaves a stale artifact
# that looks fresh).
#
# Cases:
#   missing-export      the linked module lacks an export the program imports
#   unresolved-symbol   a module imports env.strlen, which the runtime
#                       helpers do not export (the "missing second import
#                       from a valid provider" case: the same module's
#                       env.memory import is valid)
#   duplicate-name      two --module arguments with the same name
#   reserved-name       a module named libc (or component, dart, env)
#   cycle               two modules importing each other
#   wrong-signature     an export with a different function signature
#   incompatible-memory an imported memory whose limits the provider's
#                       export does not satisfy
#   self-import         a module importing its own name
#   unsafe-layout       a module with static data in the shared memory
#                       (the shared-memory collision reproduction)
#   stale-path          a failed rebuild over a REAL previous run: the
#                       successful component and report at the same paths
#                       must be gone after the failure
#   private-memory      the fixture built WITHOUT --import-memory: the C
#                       module defines its own memory, so the pointers
#                       the Dart side passes (addresses in the shared
#                       runtime memory) would be out of bounds inside it
#
# The program is the real one (build_wasm.sh's core module): its FFI
# imports name the C module by the binding file's asset id, and the
# cases pass the fixture module under that name.
#
# Env: DART, DART2WASM_SNAPSHOT, PLATFORM_DILL, WASM_CC, TINA_COMPONENTIZE,
#      RUNTIME_HELPERS, WORK (defaults as in build_wasm.sh).
set -eu
cd "$(dirname "$0")/.."
package=$PWD
fixture_dir=$(cd .. && pwd)
host_dir=$(cd ../../.. && pwd)

DART=${DART:-$(command -v dart)}
WASM_CC=${WASM_CC:-clang}
COMPONENTIZE=${TINA_COMPONENTIZE:-$host_dir/crates/tina_componentize/target/release/tina-componentize}
RUNTIME_HELPERS=${RUNTIME_HELPERS:-$host_dir/toolchain/assets/runtime_helpers.wasm}
WORK=${WORK:-$fixture_dir/build/wasm}
CORE="$WORK/app.dart2.wasm"
ABI=lib/src/components/wasmdart_tests_fixture_app.json
CASES="$WORK/negative"
# The import module name of the FFI externals (the `@DefaultAsset` id of
# the binding file), exactly as dart2wasm emitted it into the core module.
ASSET_ID='package:c_fixture/src/c_fixture_native.dart'

[ -x "$COMPONENTIZE" ] || { echo "packaging tool not found: $COMPONENTIZE (cargo build --release -p tina-componentize)" >&2; exit 1; }
[ -f "$RUNTIME_HELPERS" ] || { echo "runtime_helpers.wasm not found: $RUNTIME_HELPERS" >&2; exit 1; }
# The core module carries the program's imports; build it when missing.
[ -f "$CORE" ] || "$package/tool/build_wasm.sh"
[ -f "$CORE" ] || { echo "core module not found: $CORE" >&2; exit 1; }

rm -rf "$CASES"
mkdir -p "$CASES"

# The real fixture module, built from current source.
"$fixture_dir/build.sh" >/dev/null
FIXTURE=$fixture_dir/build/wasm32-unknown-unknown/release/fixture.wasm

# package <case> <expected-error-substring> [--module <name>=<file>]...
# A previous run's artifacts are put at the output paths (unless the case
# put real ones there), then the packaging step runs against those SAME
# paths and must fail with the message and leave neither file behind.
package() {
  case_name=$1
  expected=$2
  shift 2
  out=$CASES/$case_name/app.component.wasm
  report=$CASES/$case_name/app.report.json
  mkdir -p "$CASES/$case_name"
  [ -e "$out" ] || echo "the previous run's component" > "$out"
  [ -e "$report" ] || echo '{"stale": true}' > "$report"
  if "$COMPONENTIZE" \
      --core "$CORE" \
      --abi "$ABI" \
      --runtime-helpers "$RUNTIME_HELPERS" \
      --world fixture-app \
      "$@" \
      --output "$out" \
      --report "$report" > "$CASES/$case_name/stdout.log" 2> "$CASES/$case_name/stderr.log"; then
    echo "FAIL: $case_name: the packaging step accepted an invalid link" >&2
    cat "$CASES/$case_name/stdout.log" >&2
    exit 1
  fi
  cat "$CASES/$case_name/stderr.log"
  grep -q -- "$expected" "$CASES/$case_name/stderr.log" || {
    echo "FAIL: $case_name: the error does not contain '$expected':" >&2
    cat "$CASES/$case_name/stderr.log" >&2
    exit 1
  }
  [ ! -f "$out" ] || { echo "FAIL: $case_name: the failed rebuild left the previous run's component at the same path" >&2; exit 1; }
  [ ! -f "$report" ] || { echo "FAIL: $case_name: the failed rebuild left the previous run's report at the same path" >&2; exit 1; }
  echo "PASS: $case_name"
}

# compile <output> <source> <allow-file> <extra flags...>
compile() {
  out=$1
  src=$2
  allow=$3
  shift 3
  "$WASM_CC" --target=wasm32 -O2 -Wall -Wextra -ffreestanding -nostdlib \
    -Wl,--no-entry -Wl,--import-memory -Wl,-z,stack-size=0 \
    -Wl,--allow-undefined-file="$allow" "$@" -o "$out" "$src"
}

# --- missing-export: the packaging regression ---------------------------------
# Rename the export (same byte length, so the module stays well-formed).
python3 - "$FIXTURE" "$CASES/missing-export.wasm" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
if b"fix_count" not in data:
    raise SystemExit("no fix_count in the fixture module")
open(sys.argv[2], "wb").write(data.replace(b"fix_count", b"fix_counT"))
PY
package missing-export "no function export named fix_count" \
  --module "$ASSET_ID=$CASES/missing-export.wasm"

# --- stale-path: a failed rebuild over a REAL previous run --------------------
# First a successful packaging with the real fixture module, to the paths
# the failing rebuild then uses: a component that loads and a success
# report exist. The rebuild with the renamed-export module must fail —
# and the previous component and report must be GONE, not left looking
# fresh (the review's finding: before the fix both survived, and a later
# step would have run the old artifact).
stale_out=$CASES/stale-path/app.component.wasm
stale_report=$CASES/stale-path/app.report.json
mkdir -p "$CASES/stale-path"
"$COMPONENTIZE" \
  --core "$CORE" \
  --abi "$ABI" \
  --runtime-helpers "$RUNTIME_HELPERS" \
  --world fixture-app \
  --module "$ASSET_ID=$FIXTURE" \
  --output "$stale_out" \
  --report "$stale_report" > "$CASES/stale-path/previous-run.log"
[ -s "$stale_out" ] || { echo "FAIL: stale-path: the previous run left no component" >&2; exit 1; }
grep -q '"extra_modules"' "$stale_report" || { echo "FAIL: stale-path: the previous run left no success report" >&2; exit 1; }
echo "previous run: $(ls -l "$stale_out" | awk '{print $5}') bytes at $stale_out, report at $stale_report"
package stale-path "no function export named fix_count" \
  --module "$ASSET_ID=$CASES/missing-export.wasm"

# --- unresolved-symbol: env.strlen has no provider ---------------------------
# The module is otherwise valid (it exports the four ABI functions and its
# env.memory import is satisfied): the failure is the SECOND import from a
# valid provider, which a "seen this provider once" check would skip.
python3 - "$fixture_dir/fixture.c" "$CASES/strlen.c" <<'PY'
import sys
source = open(sys.argv[1]).read()
source = source.replace('#include "fixture.h"', '''#include "fixture.h"
#include <stddef.h>
__attribute__((import_module("env"), import_name("strlen")))
extern size_t strlen(const char *);
int32_t fix_len(const char *s) { return (int32_t)strlen(s); }''')
open(sys.argv[2], "w").write(source)
PY
printf '%s\n' dart_realloc dart_free strlen > "$CASES/strlen.allow"
compile "$CASES/strlen.wasm" "$CASES/strlen.c" "$CASES/strlen.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -Wl,--export=fix_len -I "$fixture_dir"
package unresolved-symbol "no function export named strlen" \
  --module "$ASSET_ID=$CASES/strlen.wasm"

# --- duplicate-name -----------------------------------------------------------
package duplicate-name "duplicate extra module name" \
  --module "$ASSET_ID=$FIXTURE" --module "$ASSET_ID=$CASES/strlen.wasm"

# --- reserved-name ------------------------------------------------------------
package reserved-name "is reserved" --module "libc=$FIXTURE"

# --- cycle --------------------------------------------------------------------
cat > "$CASES/cycle-a.c" <<'EOF'
#include "fixture.h"
__attribute__((import_module("b"), import_name("tick")))
extern void tick(void);
void fix_fill_hook(void) { tick(); }
EOF
cat > "$CASES/cycle-b.c" <<EOF
__attribute__((import_module("$ASSET_ID"), import_name("fix_malloc")))
extern void *fix_malloc(unsigned long);
void tick(void) { (void)fix_malloc(1); }
EOF
python3 - "$fixture_dir/fixture.c" "$CASES/cycle-a.c" "$CASES/cycle-a-full.c" <<'PY'
import sys
source = open(sys.argv[1]).read()
hook = open(sys.argv[2]).read().split('#include "fixture.h"')[1]
source = source.replace('#include "fixture.h"', '#include "fixture.h"' + hook)
source = source.replace('out->ok = count > 0;', 'out->ok = count > 0;\n    fix_fill_hook();')
open(sys.argv[3], "w").write(source)
PY
printf '%s\n' dart_realloc dart_free tick > "$CASES/cycle-a.allow"
printf '%s\n' > "$CASES/cycle-b.allow"
compile "$CASES/cycle-a.wasm" "$CASES/cycle-a-full.c" "$CASES/cycle-a.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -I "$fixture_dir"
compile "$CASES/cycle-b.wasm" "$CASES/cycle-b.c" "$CASES/cycle-b.allow" \
  -Wl,--export=tick
package cycle "dependency cycle" \
  --module "$ASSET_ID=$CASES/cycle-a.wasm" --module "b=$CASES/cycle-b.wasm"

# --- wrong-signature ----------------------------------------------------------
cat > "$CASES/signature.c" <<'EOF'
#include <stddef.h>
#include <stdint.h>
// The ABI's fix_count takes (const char *, int32_t *); this one takes a
// single int32_t, so the export's signature cannot satisfy the import.
int32_t fix_count(int32_t only_one_argument) { return only_one_argument; }
void *fix_malloc(size_t size) { return (void *)(size_t)size; }
void fix_free(void *ptr, size_t size) { (void)ptr; (void)size; }
struct fix_record { int32_t count; double ratio; _Bool ok; };
int32_t fix_fill(struct fix_record *out, int32_t count) { (void)out; return count; }
EOF
printf '%s\n' > "$CASES/signature.allow"
compile "$CASES/signature.wasm" "$CASES/signature.c" "$CASES/signature.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill
package wrong-signature "has signature" --module "$ASSET_ID=$CASES/signature.wasm"

# --- incompatible-memory: the import wants 100 pages, the runtime has 17 ----
compile "$CASES/big-memory.wasm" "$fixture_dir/fixture.c" "$CASES/strlen.allow" \
  -Wl,--initial-memory=6553600 -Wl,--export=fix_malloc -Wl,--export=fix_free \
  -Wl,--export=fix_count -Wl,--export=fix_fill -I "$fixture_dir"
package incompatible-memory "does not satisfy the import" \
  --module "$ASSET_ID=$CASES/big-memory.wasm"

# --- self-import --------------------------------------------------------------
cat > "$CASES/self.c" <<EOF
#include "fixture.h"
__attribute__((import_module("$ASSET_ID"), import_name("ghost")))
extern void ghost(void);
void fix_ghost_hook(void) { ghost(); }
EOF
python3 - "$fixture_dir/fixture.c" "$CASES/self.c" "$CASES/self-full.c" <<'PY'
import sys
source = open(sys.argv[1]).read()
hook = open(sys.argv[2]).read().split('#include "fixture.h"')[1]
source = source.replace('#include "fixture.h"', '#include "fixture.h"' + hook)
source = source.replace('out->ok = count > 0;', 'out->ok = count > 0;\n    fix_ghost_hook();')
open(sys.argv[3], "w").write(source)
PY
printf '%s\n' dart_realloc dart_free ghost > "$CASES/self.allow"
compile "$CASES/self.wasm" "$CASES/self-full.c" "$CASES/self.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -I "$fixture_dir"
package self-import "imports itself" --module "$ASSET_ID=$CASES/self.wasm"

# --- unsafe-layout: the shared-memory collision reproduction -----------------
# `base` keeps `volatile int value = 2`; the fixture keeps
# `volatile int minimum = 3` and divides by the sibling's value. Both
# active data segments land on the same byte of the shared memory, so the
# second initializer overwrites the first and the case runner records
# 6/3 = 2.0 instead of 3.0 (observed with the pre-fix packaging step).
cat > "$CASES/base.c" <<'EOF'
volatile int value = 2;
int divisor(void) { return value; }
EOF
python3 - "$fixture_dir/fixture.c" "$CASES/collide.c" <<'PY'
import sys
source = open(sys.argv[1]).read()
source = source.replace('#include "fixture.h"', '''#include "fixture.h"
__attribute__((import_module("base"), import_name("divisor")))
extern int divisor(void);
volatile int minimum = 3;''')
source = source.replace('out->ratio = (double)count / 2.0;', 'out->ratio = (double)count / divisor();')
source = source.replace('out->ok = count > 0;', 'out->ok = count > minimum;')
open(sys.argv[2], "w").write(source)
PY
python3 - "$fixture_dir/fixture.c" "$CASES/unsafe-single.c" <<'PY'
import sys
source = open(sys.argv[1]).read()
source = source.replace('#include "fixture.h"', '#include "fixture.h"\nvolatile int minimum = 3;')
source = source.replace('out->ok = count > 0;', 'out->ok = count > minimum;')
open(sys.argv[2], "w").write(source)
PY
printf '%s\n' > "$CASES/base.allow"
printf '%s\n' dart_realloc dart_free divisor > "$CASES/collide.allow"
printf '%s\n' dart_realloc dart_free > "$CASES/unsafe-single.allow"
compile "$CASES/base.wasm" "$CASES/base.c" "$CASES/base.allow" -Wl,--export=divisor
compile "$CASES/collide.wasm" "$CASES/collide.c" "$CASES/collide.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -I "$fixture_dir"
compile "$CASES/unsafe-single.wasm" "$CASES/unsafe-single.c" "$CASES/unsafe-single.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -I "$fixture_dir"
package unsafe-layout "writes static data into the shared memory" \
  --module "$ASSET_ID=$CASES/collide.wasm" --module "base=$CASES/base.wasm"

# --- a single module with an unsafe layout is rejected on its own ------------
package single-unsafe-layout "writes static data into the shared memory" \
  --module "$ASSET_ID=$CASES/unsafe-single.wasm"

# --- private-memory: the review's out-of-bounds trap, made a packaging failure
# The same fixture.c, linked WITHOUT --import-memory: the module defines
# its own memory (64 KB of its own) while importing the runtime
# allocator. Packaged, it reported the shared ffi.memory and then trapped
# in fix_count — dart:ffi's pointers are addresses in the RUNTIME's
# memory (where fix_malloc allocated), which the module read and wrote
# in ITS OWN. The address-space check rejects the module, naming it and
# the memory the program's pointers address.
"$WASM_CC" --target=wasm32 -O2 -Wall -Wextra -ffreestanding -nostdlib \
  -Wl,--no-entry -Wl,-z,stack-size=0 \
  -Wl,--allow-undefined-file="$CASES/unsafe-single.allow" \
  -Wl,--export=fix_malloc -Wl,--export=fix_free -Wl,--export=fix_count \
  -Wl,--export=fix_fill -o "$CASES/private-memory.wasm" "$fixture_dir/fixture.c"
package private-memory "defines its own linear memory (memory 0), but the program's pointers address the shared runtime memory (it imports ffi.memory" \
  --module "$ASSET_ID=$CASES/private-memory.wasm"

echo "PASS: all packaging failure cases fail at the packaging boundary"
