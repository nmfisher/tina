#!/bin/sh
# Acceptance test for a Dart AOT embedder bundle: link it the way PR 3's
# libtina_dart_compiler will, and run real snapshots on it:
#
#   1. hello.aot — `dart compile aot-snapshot` of smoke/hello.dart under the
#      official SDK at the bundle's tag, through the executable linked
#      against the bundle: greet() returns a string the C side prints, main()
#      goes through dart:io's print (the bin natives).
#   2. the bundle's own dart2wasm_product.snapshot — `--help` must print the
#      usage and exit 64, exactly as `dartaotruntime dart2wasm_product.snapshot
#      --help` does. This is the workload PR 3 ships.
#   3. the bundle's dart2wasm_product.snapshot + dart2wasm_standalone_platform.dill
#      compile smoke/hello.dart `--standalone` to a core module — run THROUGH
#      THE ARCHIVE (the step-1 executable in main mode): a real frontend
#      workload, which a --mode=product runtime segfaults on while passing
#      --help; and the dill must be the STANDALONE summary (the SDK's
#      dart2wasm_platform.dill is the web/JS platform and fails here).
#   4. the bundle linked into a SHARED object and dlopen'd (the cdylib mode).
#
# Linux links the reference runtime's way — the SDK's clang against its Debian
# sysroot, libc++ and libunwind from the bundle by path — so the smoke
# binaries carry the reference runtime's GLIBC floor (2.18 for 3.14.0), not
# the runner's (Ubuntu 24.04 would make it 2.38), and depend on no libc++.so.1
# or libstdc++.so.6. The shared object must keep that floor, export only
# tina_smoke_greet (a version script, as a Rust cdylib's does — no Dart_* or
# std::__2 symbol may leak) and name no C++ runtime in DT_NEEDED. macOS links
# the same way — the SDK's clang against the macOS SDK, the toolchain's
# libc++.a by path, -nostdlib++ — because Apple's libc++ is std::__1 and
# leaves the archives' std::__2 symbols undefined.
#
# env:   CC, CXX override the compilers (both targets default to the SDK
#        toolchain in the bundle's MANIFEST).
# The smoke's embedder code (smoke/embedder.h) is the sequence
# dartaotruntime's main_impl.cc runs on the public API — dart::embedder::InitOnce,
# Dart_Initialize, Dart_CreateIsolateGroup, DartUtils::SetupCoreLibraries,
# _startMainIsolate + the message loop — the same one PR 3's add-on uses.
#
# usage: smoke_dart_embedder.sh <bundle-dir> <official-dart-sdk> <work-dir> <target>
set -eu
BUNDLE="$1"
DART_SDK="$2"
WORK="$3"
TARGET="$4"
HERE="$(cd "$(dirname "$0")" && pwd)"

fail() { echo "smoke: $*" >&2; exit 1; }
manifest() { sed -n "s/^$1=//p" "$BUNDLE/MANIFEST.txt"; }

FLAGS="$(manifest consumer_link_flags)"
[ -n "$FLAGS" ] || fail "no consumer_link_flags in $BUNDLE/MANIFEST.txt"
ARCHIVES="$BUNDLE/lib/libdart_aot_embedder.a $BUNDLE/lib/libdart_aot_embedder_third_party.a"
rm -rf "$WORK"
mkdir -p "$WORK"

case "$TARGET" in
  linux-x64)
    # -nostdlib++: the driver must not add its own libc++ next to the bundle's
    # copy; -static-libgcc: the builtins, statically, as the reference links.
    TCC="${CC:-$(manifest toolchain_cc)}"
    TCXX="${CXX:-$(manifest toolchain_cxx)}"
    SYSROOT="$(manifest toolchain_sysroot)"
    [ -x "$TCC" ] && [ -x "$TCXX" ] && [ -d "$SYSROOT" ] ||
      fail "the SDK toolchain paths in MANIFEST are not valid here; set CC/CXX for a system-compiler smoke"
    CFLAGS="--sysroot=$SYSROOT"
    CXXFLAGS="--sysroot=$SYSROOT -std=c++17 -fno-exceptions -fno-rtti"
    LFLAGS="--sysroot=$SYSROOT -nostdlib++ -static-libgcc"
    STDLIB="$BUNDLE/lib/libc++.a $BUNDLE/lib/libunwind.a"
    HIDE="-Wl,--exclude-libs=libc++.a -Wl,--exclude-libs=libunwind.a"
    SO_FLAGS="-shared -fPIC"
    SONAME="libsmoke.so"
    HOST_LIBS="-ldl"
    printf '{ global: tina_smoke_greet; local: *; };\n' > "$WORK/version.script"
    EXPORTS="-Wl,--version-script=$WORK/version.script"
    DEFINED="nm -D --defined-only"
    READELF="$(dirname "$TCXX")/llvm-readelf"
    OBJDUMP="$(dirname "$TCXX")/llvm-objdump"
    ;;
  macos-arm64)
    # The SDK's own clang against the macOS SDK it compiled the archives
    # with, and the toolchain's libc++ by path with -nostdlib++: Apple's
    # c++ is a different libc++ ABI (std::__1) and cannot resolve the
    # archives' std::__2 — the first macOS CI run failed exactly there.
    TCC="${CC:-$(manifest toolchain_cc)}"
    TCXX="${CXX:-$(manifest toolchain_cxx)}"
    SYSROOT="$(manifest toolchain_sysroot)"
    TARGET_FLAGS="$(manifest toolchain_target_flags)"
    [ -x "$TCC" ] && [ -x "$TCXX" ] && [ -d "$SYSROOT" ] ||
      fail "the SDK toolchain paths in MANIFEST are not valid here; set CC/CXX for a system-compiler smoke"
    # -isysroot as a SEPARATE argument, as the SDK's own compile lines spell
    # it: this clang's option is Separate-only, so `-isysroot=<path>` is
    # parsed with the '=' inside the value ("no such sysroot directory:
    # '=/…'"), the macOS SDK's C headers are not found, and libc++'s own
    # headers fail for lack of mbstate_t — the third macOS CI run.
    CFLAGS="-isysroot $SYSROOT $TARGET_FLAGS"
    CXXFLAGS="-isysroot $SYSROOT $TARGET_FLAGS -std=c++17 -fno-exceptions -fno-rtti"
    LFLAGS="-isysroot $SYSROOT -nostdlib++"
    STDLIB="$BUNDLE/lib/libc++.a"
    HIDE=""
    SO_FLAGS="-dynamiclib"
    SONAME="libsmoke.dylib"
    HOST_LIBS=""
    printf '_tina_smoke_greet\n' > "$WORK/exports.txt"
    EXPORTS="-Wl,-exported_symbols_list,$WORK/exports.txt"
    DEFINED="nm -gU"
    ;;
  *) fail "unknown target $TARGET" ;;
esac

echo "=== dart compile aot-snapshot hello.dart ($DART_SDK)"
"$DART_SDK/bin/dart" compile aot-snapshot -o "$WORK/hello.aot" "$HERE/smoke/hello.dart"

echo "=== link the smoke executable against the bundle ($TCXX; flags: $FLAGS)"
"$TCXX" $CXXFLAGS -c -I"$BUNDLE" -I"$HERE/smoke" -o "$WORK/dart_aot_embedder_smoke.o" \
  "$HERE/smoke/dart_aot_embedder_smoke.cc"
# shellcheck disable=SC2086
"$TCXX" $LFLAGS $HIDE -o "$WORK/dart_aot_embedder_smoke" "$WORK/dart_aot_embedder_smoke.o" \
  $ARCHIVES $STDLIB $FLAGS

echo "=== greet() through the executable"
GREETING="$("$WORK/dart_aot_embedder_smoke" --greet embedder "$WORK/hello.aot")"
echo "$GREETING"
case "$GREETING" in
  *"hello from Dart AOT, embedder!"*) ;;
  *) fail "unexpected greeting" ;;
esac

echo "=== main() through dart:io print (bin natives registered)"
"$WORK/dart_aot_embedder_smoke" "$WORK/hello.aot" embedder > "$WORK/main.out" 2>&1
cat "$WORK/main.out"
grep -q "hello from Dart AOT, embedder!" "$WORK/main.out" ||
  fail "main()'s print did not reach the output"

echo "=== dart2wasm_product.snapshot from the bundle: --help must exit 64 with the usage"
set +e
"$WORK/dart_aot_embedder_smoke" "$BUNDLE/dart2wasm/dart2wasm_product.snapshot" --help \
  > "$WORK/dart2wasm.out" 2>&1
RC=$?
set -e
head -n 3 "$WORK/dart2wasm.out"
[ "$RC" -eq 64 ] || fail "dart2wasm --help exited $RC, expected 64"
grep -q "Usage: dart2wasm" "$WORK/dart2wasm.out" || fail "dart2wasm --help printed no usage"

# A REAL dart2wasm compile THROUGH THE ARCHIVE (the smoke executable in main
# mode, dart2wasm's snapshot as the AOT snapshot) — not just --help: a
# --mode=product runtime passes --help and segfaults on this compile. Two
# more things it pins: the bundled dill must be the STANDALONE platform
# summary (the SDK's web/JS dart2wasm_platform.dill fails exactly here — no
# dart:io under --standalone — which is how the first bundle shipped the
# wrong dill), and dart2wasm's `exitCode = 0` path leaves the output behind.
echo "=== dart2wasm --standalone through the archive, with the bundle's platform dill, on hello.dart"
set +e
"$WORK/dart_aot_embedder_smoke" "$BUNDLE/dart2wasm/dart2wasm_product.snapshot" \
  --platform "$BUNDLE/dart2wasm/dart2wasm_standalone_platform.dill" --standalone \
  --enable-experimental-wasm-interop --no-minify --no-strip-wasm -O0 \
  "$HERE/smoke/hello.dart" "$WORK/hello.core.wasm" > "$WORK/dart2wasm-compile.out" 2>&1
rc=$?
set -e
if [ "$rc" -ne 0 ] || [ ! -s "$WORK/hello.core.wasm" ]; then
  cat "$WORK/dart2wasm-compile.out"
  # The exit status is the executable's own (reading $? after cat reported 0
  # for a process that had died). 128+n is a death by signal n: the
  # --mode=product runtime ends here with 139 (SIGSEGV) and prints nothing —
  # rejected flags would print the usage and exit 64 instead.
  if [ "$rc" -ge 128 ]; then
    fail "dart2wasm --standalone through the archive died on signal $((rc - 128)) (no compile, no usage); a runtime problem, not a flag problem"
  fi
  fail "dart2wasm --standalone through the archive did not compile hello.dart (exit $rc)"
fi
[ -s "$WORK/hello.core.wasm" ] || fail "dart2wasm --standalone wrote no module"
[ "$(head -c 4 "$WORK/hello.core.wasm" | od -An -tx1 | tr -d ' \n')" = "0061736d" ] ||
  fail "the module has no wasm header (\0asm)"
echo "core module: $(wc -c < "$WORK/hello.core.wasm") bytes"

echo "=== the bundle as a shared object, dlopen'd (PR 3's cdylib link)"
"$TCXX" $CXXFLAGS -c -fPIC -I"$BUNDLE" -I"$HERE/smoke" -o "$WORK/dart_aot_embedder_dylib.o" \
  "$HERE/smoke/dart_aot_embedder_dylib.cc"
# shellcheck disable=SC2086
"$TCXX" $SO_FLAGS $LFLAGS $HIDE $EXPORTS -o "$WORK/$SONAME" "$WORK/dart_aot_embedder_dylib.o" \
  $ARCHIVES $STDLIB $FLAGS
# Only the smoke's entry point may be exported: no Dart_* API, no libc++
# (its ABI namespace is __1 on Apple's libc++, __2 in the SDK's clang on
# Linux). Mach-O nm lists a leading underscore on every defined symbol.
# shellcheck disable=SC2086
$DEFINED "$WORK/$SONAME" > "$WORK/exports.out"
grep -q 'tina_smoke_greet' "$WORK/exports.out" || fail "$SONAME does not export tina_smoke_greet"
if grep -Eq ' _?(Dart_|_ZNSt3__1|_ZNSt3__2|__cxa_)' "$WORK/exports.out"; then
  echo "--- exported symbols that must not be:" >&2
  grep -E ' _?(Dart_|_ZNSt3__1|_ZNSt3__2|__cxa_)' "$WORK/exports.out" | head >&2
  fail "$SONAME exports Dart_* / libc++ symbols — the export list did not take"
fi
if [ "$TARGET" = linux-x64 ]; then
  "$READELF" -d "$WORK/$SONAME" > "$WORK/dynamic.out"
  if grep -Eq 'NEEDED.*(libc\+\+|libc\+\+abi|libstdc\+\+|libgcc_s)' "$WORK/dynamic.out"; then
    fail "$SONAME depends on a C++ runtime shared library:" "$(grep NEEDED "$WORK/dynamic.out")"
  fi
  echo "NEEDED: $(grep NEEDED "$WORK/dynamic.out" | sed 's/.*\[//; s/\]//' | tr '\n' ' ')"
  # The floor must be the reference runtime's, not the runner's.
  SO_FLOOR="$("$OBJDUMP" -T "$WORK/$SONAME" | grep -o 'GLIBC_[0-9.]*' | sort -t. -k2,2n -u | tail -1)"
  REF_FLOOR="$(manifest reference_runtime_glibc)"
  [ "$(printf '%s\n%s\n' "$SO_FLOOR" "$REF_FLOOR" | sort -t. -k2,2n | tail -1)" = "$REF_FLOOR" ] ||
    fail "$SONAME needs $SO_FLOOR, above the reference runtime's $REF_FLOOR"
  echo "glibc floor: $SO_FLOOR (reference runtime: $REF_FLOOR)"
fi
"$TCC" $CFLAGS -o "$WORK/dylib_host" "$HERE/smoke/dylib_host.c" $HOST_LIBS
"$WORK/dylib_host" "$WORK/$SONAME" "$WORK/hello.aot" embedder

echo "=== smoke ok"
