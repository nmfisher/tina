#!/bin/sh
# Build the C fixture two ways:
#
#   build/native/libfixture.so                       native reference
#   build/wasm32-unknown-unknown/release/fixture.wasm wasm32 core module
#
# The wasm32 output uses the same target triple and directory layout as
# the runtime helpers the component builds link (`target/wasm32-unknown-
# unknown/release/runtime_helpers.wasm` in the wasm.dart checkout). It is
# freestanding C: no WASI, no libc, no `_start`, and no stack
# (`-z,stack-size=0` - the fixture runs on the caller's buffers and the
# runtime allocator). Its only imports are the runtime helpers' allocator
# and memory, which the componentizer wires to the `libc` instance:
#
#   env.memory        (the shared linear memory)
#   env.dart_realloc  (allocation)
#   env.dart_free     (free)
#
# The link is pinned twice: `-ffreestanding` keeps the compiler from
# emitting libc calls (a hosted build turns the byte-count loop into
# `strlen` at -O2 on newer Clang, which then has no provider), and
# `--allow-undefined-file` fails the link on any undefined symbol beyond
# the two allocator imports instead of leaving it for the componentizer.
# The four ABI functions are exported explicitly, so the module's export
# set is the ABI and nothing else.
#
# The script verifies the resulting import and export sets before
# reporting success: the packaging step's provider checks assume exactly
# these, and a mismatch here is a build failure, not a packaging surprise.
#
# Env:
#   CC       native C compiler (default cc)
#   WASM_CC  wasm32 C compiler + linker (default clang; must target wasm32)
set -eu
cd "$(dirname "$0")"

CC=${CC:-cc}
WASM_CC=${WASM_CC:-clang}

native=build/native/libfixture.so
wasm=build/wasm32-unknown-unknown/release/fixture.wasm
allow=build/imports.allow

mkdir -p "$(dirname "$native")" "$(dirname "$wasm")"

echo "== native: $native"
"$CC" -shared -fPIC -O2 -Wall -Wextra -o "$native" fixture.c

echo "== wasm32: $wasm"
printf '%s\n' dart_realloc dart_free > "$allow"
"$WASM_CC" --target=wasm32 -O2 -Wall -Wextra -ffreestanding -nostdlib \
  -Wl,--no-entry \
  -Wl,--import-memory \
  -Wl,-z,stack-size=0 \
  -Wl,--allow-undefined-file="$allow" \
  -Wl,--export=fix_malloc \
  -Wl,--export=fix_free \
  -Wl,--export=fix_count \
  -Wl,--export=fix_fill \
  -o "$wasm" fixture.c

# The module's import set is the packaging contract: the runtime helpers
# provide exactly these three, and the componentizer refuses to link
# anything else. Parse the binary here so the failure names the build.
python3 - "$wasm" <<'PY'
import sys

EXPECTED_IMPORTS = {
    ("env", "memory", "memory"),
    ("env", "dart_realloc", "func"),
    ("env", "dart_free", "func"),
}
EXPECTED_EXPORTS = {"fix_malloc", "fix_free", "fix_count", "fix_fill"}


def uleb(data, pos):
    value = shift = 0
    while True:
        byte = data[pos]
        pos += 1
        value |= (byte & 0x7F) << shift
        if byte < 0x80:
            return value, pos
        shift += 7


def skip_limits(data, pos):
    flags, pos = uleb(data, pos)
    _, pos = uleb(data, pos)  # minimum
    if flags & 1:
        _, pos = uleb(data, pos)  # maximum
    return pos


data = open(sys.argv[1], "rb").read()
if data[:8] != b"\0asm\x01\0\0\0":
    raise SystemExit(f"{sys.argv[1]}: not a wasm 1.0 core module")

imports = set()
exports = set()
pos = 8
while pos < len(data):
    section = data[pos]
    pos += 1
    size, pos = uleb(data, pos)
    end = pos + size
    if section == 2:  # import
        count, pos = uleb(data, pos)
        for _ in range(count):
            length, pos = uleb(data, pos)
            module = data[pos : pos + length].decode()
            pos += length
            length, pos = uleb(data, pos)
            name = data[pos : pos + length].decode()
            pos += length
            kind = data[pos]
            pos += 1
            if kind == 0:  # function: type index
                _, pos = uleb(data, pos)
                imports.add((module, name, "func"))
            elif kind == 1:  # table: element type + limits
                if data[pos] not in (0x70, 0x6F):
                    raise SystemExit(
                        f"{sys.argv[1]}: table import {module}.{name} has an "
                        "unsupported element type (the fixture has none)"
                    )
                pos += 1
                pos = skip_limits(data, pos)
                imports.add((module, name, "table"))
            elif kind == 2:  # memory: limits
                pos = skip_limits(data, pos)
                imports.add((module, name, "memory"))
            elif kind == 3:  # global: value type + mutability
                if data[pos] in (0x63, 0x64):
                    raise SystemExit(
                        f"{sys.argv[1]}: global import {module}.{name} has a "
                        "typed reference (the fixture has none)"
                    )
                pos += 2
                imports.add((module, name, "global"))
            elif kind == 4:  # tag: attribute + type index
                pos += 1
                _, pos = uleb(data, pos)
                imports.add((module, name, "tag"))
            else:
                raise SystemExit(f"{sys.argv[1]}: unknown import kind {kind}")
    elif section == 7:  # export
        count, pos = uleb(data, pos)
        for _ in range(count):
            length, pos = uleb(data, pos)
            name = data[pos : pos + length].decode()
            pos += length
            kind = data[pos]
            pos += 1
            _, pos = uleb(data, pos)
            if kind == 0:
                exports.add(name)
    if end > len(data):
        raise SystemExit(f"{sys.argv[1]}: section overruns the module")
    pos = end

unexpected = imports - EXPECTED_IMPORTS
missing = EXPECTED_IMPORTS - imports
if unexpected or missing:
    raise SystemExit(
        f"{sys.argv[1]}: the import set is not the packaging contract\n"
        f"  expected exactly: {sorted(EXPECTED_IMPORTS)}\n"
        f"  unexpected: {sorted(unexpected)}\n"
        f"  missing:    {sorted(missing)}"
    )
absent = EXPECTED_EXPORTS - exports
if absent:
    raise SystemExit(
        f"{sys.argv[1]}: the ABI functions are not all exported: missing {sorted(absent)}"
    )
print(f"imports: {', '.join(f'{m}.{n}' for m, n, _ in sorted(imports))}")
print(f"exports: {', '.join(sorted(exports & EXPECTED_EXPORTS))}")
PY

ls -l "$native" "$wasm"
