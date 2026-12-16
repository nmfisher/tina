#!/bin/sh
# Assemble the Dart AOT embedder bundle from a built SDK checkout. Called by
# host/toolchain/build_dart_embedder.sh (see its header for the why); the
# layout is the contract PR 3's libtina_dart_compiler build consumes:
#
#   lib/libdart_aot_embedder.a              Dart-owned objects: the VM as a
#                                           precompiled runtime (libdart_vm/
#                                           libdart_lib/libdart_platform
#                                           _aotruntime_product + libdart_aotruntime
#                                           _product: dart_api_impl ...), dart:io +
#                                           bin natives, loaders, the embedder
#                                           entry points (InitOnce, SetupCoreLibraries)
#   lib/libdart_aot_embedder_third_party.a  the third_party objects dartaotruntime
#                                           links (boringssl, icu, zlib, perfetto,
#                                           double-conversion)
#   lib/libc++.a, lib/libunwind.a          Linux: the toolchain's libc++ (libc++abi
#                                           merged in) and unwinder, linked
#                                           statically and hidden so the cdylib
#                                           needs no libc++.so.1
#   lib/libc++.a                           macOS: the same toolchain libc++ (the
#                                           archives are std::__2; Apple's
#                                           /usr/lib/libc++.dylib is std::__1 and
#                                           cannot resolve them)
#   include/**                              runtime/include (dart_api.h, dart_native_api.h,
#                                           dart_tools_api.h, dart_embedder_api.h,
#                                           dart_api_dl.*, bin/dart_io_api.h, ...)
#   dart2wasm/dart2wasm_product.snapshot    dart2wasm, from the official SDK at the same tag
#   dart2wasm/dart2wasm_standalone_platform.dill
#                                           the --standalone platform summary dart2wasm
#                                           takes as --platform (compile_service's
#                                           PLATFORM_DILL), same SDK. NOT the SDK's
#                                           dart2wasm_platform.dill: that is the
#                                           web/JS platform, without dart:io.
#   MANIFEST.txt                            provenance + the exact link flags
#   SHA256SUMS                              every file above
#
# Archive rule: libdart_aot_embedder*.a are EXACTLY the objects on
# <runtime-target>'s link line (ninja -t inputs, which already spans the static
# libraries libdart_aotruntime_product.a and libcrashpad.a), minus the
# runtime's own six CLI units (main, main_impl, main_options, loader, gzip,
# snapshot_empty: a cdylib has no main and PR 3 loads snapshots itself).
# Nothing is compiled outside gn — in particular nothing from
# //runtime/engine, whose DartEngine_* helpers are not PRODUCT in a release
# build and must not be mixed with the PRODUCT VM — so a future SDK that
# renames a unit fails the assertions below instead of silently shipping a
# different archive. Debug line info is stripped (the objects carry -g3);
# symbol tables stay.
#
# usage: assemble_bundle.sh <sdk-dir> <out-dir-rel> <runtime-target> <target> <official-dart-sdk> <bundle-dir> <standalone-dill-rel>
set -eu
SDK="$1"
OUT_DIR="$2"
RUNTIME_TARGET="$3"
TARGET="$4"
DART_SDK="$5"
BUNDLE="$6"
STANDALONE_DILL="$7"
NINJA="$SDK/buildtools/ninja/ninja"
cd "$SDK/$OUT_DIR"

CLI_UNITS="main main_impl main_options loader gzip snapshot_empty"
ARCHIVE_RULE="libdart_aot_embedder*.a are exactly the objects on $RUNTIME_TARGET's link line (ninja -t inputs, spanning the static libraries libdart_aotruntime_product.a and libcrashpad.a), minus the runtime's own six CLI units ($CLI_UNITS); nothing from //runtime/engine (not PRODUCT in a release build); see dart_embedder/README.md"

# --- the link inputs ---------------------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
"$NINJA" -t inputs "$RUNTIME_TARGET" | sort -u > "$WORK/inputs.txt"
grep '\.o$' "$WORK/inputs.txt" > "$WORK/objects.txt" || true
for lib in $(grep '\.a$' "$WORK/inputs.txt"); do
  "$NINJA" -t inputs "$lib" | grep '\.o$' >> "$WORK/objects.txt" || true
done
sort -u -o "$WORK/objects.txt" "$WORK/objects.txt"

# The runtime's CLI units: asserted present, then dropped.
for unit in $CLI_UNITS; do
  obj="obj/runtime/bin/${RUNTIME_TARGET}_set.$unit.o"
  grep -qx "$obj" "$WORK/objects.txt" ||
    { echo "assemble_bundle: $obj is not on $RUNTIME_TARGET's link line any more — the SDK moved the CLI units; re-check runtime/bin/BUILD.gn" >&2; exit 1; }
done
for unit in $CLI_UNITS; do
  grep -vx "obj/runtime/bin/${RUNTIME_TARGET}_set.$unit.o" "$WORK/objects.txt" > "$WORK/tmp" || true
  mv "$WORK/tmp" "$WORK/objects.txt"
done

# Partition: Dart-owned vs third_party. An object under neither prefix is a
# new build input the recipe has not seen — fail rather than guess.
: > "$WORK/dart.txt"
: > "$WORK/third_party.txt"
while read -r obj; do
  [ -f "$obj" ] || { echo "assemble_bundle: $obj is a link input but not a file" >&2; exit 1; }
  case "$obj" in
    obj/runtime/*|*gen/runtime/*) echo "$obj" >> "$WORK/dart.txt" ;;
    obj/third_party/*) echo "$obj" >> "$WORK/third_party.txt" ;;
    *) echo "assemble_bundle: unexpected link input $obj (neither runtime/ nor third_party/) — re-check the archive rule" >&2; exit 1 ;;
  esac
done < "$WORK/objects.txt"
DART_N="$(wc -l < "$WORK/dart.txt" | tr -d ' ')"
THIRD_N="$(wc -l < "$WORK/third_party.txt" | tr -d ' ')"
[ "$DART_N" -gt 300 ] && [ "$THIRD_N" -gt 100 ] ||
  { echo "assemble_bundle: implausibly few objects (dart=$DART_N third_party=$THIRD_N)" >&2; exit 1; }

# --- toolchain paths from the build itself ------------------------------------
CXX_LINE="$("$NINJA" -t commands "$RUNTIME_TARGET" | grep -m1 ' -c ../../runtime/vm/dart_api_impl.cc')"
# ninja spells the compiler relative to the out dir; the manifest and the
# smoke need absolute paths.
CXX_REL="$(printf '%s\n' "$CXX_LINE" | awk '{print $1}')"
CXX="$( cd "$(dirname "$CXX_REL")" && pwd -P )/$(basename "$CXX_REL")"
LLVM_STRIP="$(dirname "$CXX")/llvm-strip"
[ -x "$LLVM_STRIP" ] || LLVM_STRIP=""
# The SDK's own -isysroot and target flags, for the macOS consumers (the
# compile line names the macOS SDK relative to the out dir); Linux takes its
# sysroot from buildtools below. Consumers compile with the same clang
# against the same headers as the archives.
ISYSROOT="$(printf '%s\n' "$CXX_LINE" | tr ' ' '\n' | awk '$0 == "-isysroot" { getline; print; exit }')"
case "$ISYSROOT" in
  /*) ;;
  ?*) ISYSROOT="$( cd "$SDK/$OUT_DIR/$(dirname "$ISYSROOT")" 2>/dev/null && pwd -P )/$(basename "$ISYSROOT")" ;;
esac
TARGET_FLAGS="$(printf '%s\n' "$CXX_LINE" | tr ' ' '\n' | awk '/^--target=/ || /^-mmacosx-version-min=/ { printf "%s ", $0 }' | sed 's/ $//')"
if [ -n "$LLVM_STRIP" ]; then
  STRIP_NOTE="debug line info removed with $(basename "$LLVM_STRIP") --strip-debug; symbol tables kept"
else
  STRIP_NOTE="not stripped (llvm-strip not found beside the build's clang)"
fi
# The flags the objects were compiled with, in order, deduplicated. POSIX awk,
# not grep: `grep '^-fPIE$\|^-fPIC$\|…'` is GNU-only in EFFECT. macOS's
# regex(3) (TRE, Libc regex/TRE/lib/tre-parse.c) anchors `$` only at the end
# of the whole pattern or before `\)`, so inside a `\|` alternation every `$`
# but the last is a literal dollar and that branch never matches: the first
# macOS CI run read `-fvisibility=hidden -O2` off -fPIC/-DPRODUCT objects and
# refused a correct bundle ("the fpic patch is not in effect").
OBJECT_FLAGS="$(printf '%s\n' "$CXX_LINE" | tr ' ' '\n' | awk '
  /^-fPIE$/ || /^-fPIC$/ || /^-fvisibility=/ || /^-O/ ||
  /^-DPRODUCT$/ || /^-DNDEBUG$/ || /^-DDART_DISABLE_TIMELINE$/ {
    if (!seen[$0]++) printf "%s%s", (n++ ? " " : ""), $0
  }')"
# PIC is the point of the SDK patch (build_dart_embedder.sh): PIE objects
# cannot be linked into a shared object, and PR 3's cdylib is one.
case "$OBJECT_FLAGS" in
  *-fPIC*) ;;
  *) echo "assemble_bundle: the objects are not -fPIC ($OBJECT_FLAGS) — the fpic patch is not in effect" >&2; exit 1 ;;
esac
case "$OBJECT_FLAGS" in
  *-DPRODUCT*) ;;
  *) echo "assemble_bundle: the objects are not PRODUCT ($OBJECT_FLAGS) — the official snapshots will not load" >&2; exit 1 ;;
esac

# The exact link command the runtime used: PR 3's cdylib needs the same
# system libraries / frameworks, minus the executable-only flags.
LINK_CMD="$("$NINJA" -t commands "$RUNTIME_TARGET" | grep -m1 -- "-o \\./$RUNTIME_TARGET " | sed 's/ && .*//')"
[ -n "$LINK_CMD" ] || { echo "assemble_bundle: could not find $RUNTIME_TARGET's link command" >&2; exit 1; }
CONSUMER_FLAGS="$(printf '%s\n' "$LINK_CMD" | tr ' ' '\n' | awk '
  /^-l[a-zA-Z0-9_+.@-]+$/ { print; next }
  /^-framework$/ || /^-weak_framework$/ { getline fw; print $0 " " fw; next }
  /^-Wl,-U,/ { print; next }' | tr '\n' ' ' | sed 's/ $//')"

# The C++ standard library. The SDK's objects are compiled against libc++
# (the Fuchsia clang's default; the symbols are std::__2::*), and the
# reference link adds it statically from the toolchain's own lib dir
# (-static-libstdc++ = -Bstatic -lc++, hidden with --exclude-libs). A system
# g++ cannot provide that, and libtina_dart_compiler.so must not grow a
# libc++.so.1 dependency, so the Linux bundle ships the toolchain's libc++
# statically: libc++.a (which in this toolchain already contains libc++abi —
# asserted below, there is no separate libc++abi.a for this triple) and
# libunwind.a, the unwinder libc++abi's exception paths call and the reference
# link takes statically in place of libgcc_s. Consumers link them by path
# after the two archives and hide them with -Wl,--exclude-libs (or a version
# script with `local: *`, which a Rust cdylib already is). macOS is the same
# story with one file: the reference link passes -nostdlib++ and the
# toolchain's own lib/libc++.a by path (buildtools/mac-arm64/clang/lib, the
# archives' std::__2 — Apple's /usr/lib/libc++.dylib is std::__1 and leaves
# every std::__2 symbol undefined, which is how the first macOS CI run failed
# at the smoke link); the unwinder is libSystem's there, so no libunwind.a.
STDLIB_NOTE=""
if [ "$TARGET" = linux-x64 ]; then
  CLANG_LIB="$(dirname "$CXX")/../lib/x86_64-unknown-linux-gnu"
  for lib in libc++.a libunwind.a; do
    [ -f "$CLANG_LIB/$lib" ] ||
      { echo "assemble_bundle: $CLANG_LIB/$lib missing — the toolchain's libc++ location moved" >&2; exit 1; }
  done
  nm "$CLANG_LIB/libc++.a" 2>/dev/null | grep -Eq ' T _?__cxa_throw$' ||
    { echo "assemble_bundle: $CLANG_LIB/libc++.a does not define __cxa_throw — libc++abi is no longer merged into it; ship libc++abi.a too" >&2; exit 1; }
  mkdir -p "$BUNDLE/lib"
  cp "$CLANG_LIB/libc++.a" "$BUNDLE/lib/libc++.a"
  cp "$CLANG_LIB/libunwind.a" "$BUNDLE/lib/libunwind.a"
  CONSUMER_FLAGS="$CONSUMER_FLAGS -lm"
  STDLIB_NOTE="libc++, static and hidden: link lib/libc++.a (the SDK toolchain's own, copied verbatim; libc++abi is merged into it) then lib/libunwind.a (the unwinder libc++abi calls) after the two archives, with -Wl,--exclude-libs=libc++.a --exclude-libs=libunwind.a — or a version script with local: *; no libc++.so.1 / libstdc++.so.6 dependency, as the reference runtime"
  RECIPE="$CXX --sysroot=$SDK/buildtools/sysroot/linux -nostdlib++ -static-libgcc -o <out> <objs> <bundle>/lib/libdart_aot_embedder.a <bundle>/lib/libdart_aot_embedder_third_party.a <bundle>/lib/libc++.a <bundle>/lib/libunwind.a -ldl -lpthread -lm -Wl,--exclude-libs=libc++.a -Wl,--exclude-libs=libunwind.a"
elif [ "$TARGET" = macos-arm64 ]; then
  # Where the reference link takes it: `clang/bin/../lib/libc++.a`.
  CLANG_LIB="$(dirname "$CXX")/../lib"
  [ -f "$CLANG_LIB/libc++.a" ] ||
    { echo "assemble_bundle: $CLANG_LIB/libc++.a missing — the toolchain's libc++ location moved" >&2; exit 1; }
  nm "$CLANG_LIB/libc++.a" 2>/dev/null | grep -Eq ' T _?__cxa_throw$' ||
    { echo "assemble_bundle: $CLANG_LIB/libc++.a does not define __cxa_throw — libc++abi is no longer merged into it; ship libc++abi.a too" >&2; exit 1; }
  # The archives' ABI namespace: Apple's libc++ would not do (see above).
  nm "$CLANG_LIB/libc++.a" 2>/dev/null | grep -Eq '__ZNSt3__2' ||
    { echo "assemble_bundle: $CLANG_LIB/libc++.a is not the std::__2 libc++ the archives were compiled against" >&2; exit 1; }
  [ -n "$ISYSROOT" ] && [ -d "$ISYSROOT" ] ||
    { echo "assemble_bundle: no macOS SDK (-isysroot) on the compile line: '$ISYSROOT'" >&2; exit 1; }
  mkdir -p "$BUNDLE/lib"
  cp "$CLANG_LIB/libc++.a" "$BUNDLE/lib/libc++.a"
  STDLIB_NOTE="libc++, static: lib/libc++.a is the SDK toolchain's own (std::__2, the ABI the archives were compiled against; libc++abi is merged into it), linked by path with -nostdlib++ so the driver adds no system libc++ (Apple's is std::__1); the unwinder is libSystem's"
  RECIPE="$CXX -isysroot $ISYSROOT $TARGET_FLAGS -nostdlib++ -o <out> <objs> <bundle>/lib/libdart_aot_embedder.a <bundle>/lib/libdart_aot_embedder_third_party.a <bundle>/lib/libc++.a $CONSUMER_FLAGS"
fi

# --- archives -----------------------------------------------------------------
# Member names carry their obj/ path (runtime/vm/x.o -> runtime__vm__x.o): gn
# names objects <target>.<source>.o, unique within a directory only.
make_archive() {
  out="$1"; list="$2"; stage="$3"
  rm -rf "$stage"; mkdir -p "$stage"
  while read -r obj; do
    member="$(printf '%s' "$obj" | sed -e 's#^obj/##' -e 's#/#__#g')"
    if [ -n "$LLVM_STRIP" ]; then
      "$LLVM_STRIP" --strip-debug -o "$stage/$member" "$obj"
    else
      cp "$obj" "$stage/$member"
    fi
  done < "$list"
  rm -f "$out"
  # ar resolves members against its cwd: run it inside the staging dir.
  # shellcheck disable=SC2046
  ( cd "$stage" && ar rcs "$out" $(ls | sort) )
  [ -z "$(ar t "$out" | sort | uniq -d)" ] || { echo "assemble_bundle: duplicate archive members in $out" >&2; exit 1; }
}
mkdir -p "$BUNDLE/lib"
echo "=== archiving $DART_N Dart objects -> lib/libdart_aot_embedder.a"
make_archive "$BUNDLE/lib/libdart_aot_embedder.a" "$WORK/dart.txt" "$WORK/stage-dart"
echo "=== archiving $THIRD_N third_party objects -> lib/libdart_aot_embedder_third_party.a"
make_archive "$BUNDLE/lib/libdart_aot_embedder_third_party.a" "$WORK/third_party.txt" "$WORK/stage-third"
# The archive must not carry an entry point, and must carry what an embedder
# needs to start the VM: the public API, the ELF loader, dart::embedder::InitOnce
# (public header) and DartUtils::SetupCoreLibraries (internal; print depends on
# it). Mach-O symbols carry a leading underscore; `-E _?` covers both formats.
if ar t "$BUNDLE/lib/libdart_aot_embedder.a" | grep -q "${RUNTIME_TARGET}_set\\.main"; then
  echo "assemble_bundle: a CLI unit leaked into the archive" >&2; exit 1
fi
for sym in Dart_Initialize Dart_CreateIsolateGroup Dart_LoadELF Dart_HandleMessage; do
  nm "$BUNDLE/lib/libdart_aot_embedder.a" 2>/dev/null | grep -Eq " T _?$sym\$" ||
    { echo "assemble_bundle: $sym is not defined by libdart_aot_embedder.a" >&2; exit 1; }
done
# Written to a file once and grepped from there: `printf | grep -q` closes
# the pipe at the first match, and a BSD shell reports the writer's SIGPIPE
# as "printf: write error: Broken pipe" (harmless, but noise in every macOS
# log).
nm "$BUNDLE/lib/libdart_aot_embedder.a" 2>/dev/null | c++filt > "$WORK/nm-dart.txt"
# (ERE: the parentheses and stars of the signatures are literals.)
for sym in 'dart::embedder::InitOnce\(char\*\*\)' 'dart::bin::DartUtils::SetupCoreLibraries\(bool, bool, bool, dart::bin::DartIoSettings const&\)'; do
  grep -Eq " [Tt] _?$sym\$" "$WORK/nm-dart.txt" ||
    { echo "assemble_bundle: $sym is not defined by libdart_aot_embedder.a" >&2; exit 1; }
done

# --- headers ------------------------------------------------------------------
mkdir -p "$BUNDLE/include"
cp -R "$SDK/runtime/include/." "$BUNDLE/include/"
rm -f "$BUNDLE/include/BUILD.gn"
for h in dart_api.h dart_native_api.h dart_tools_api.h dart_embedder_api.h dart_version.h \
         dart_api_dl.h dart_api_dl.c bin/dart_io_api.h; do
  [ -f "$BUNDLE/include/$h" ] || { echo "assemble_bundle: header $h missing from runtime/include" >&2; exit 1; }
done

# --- dart2wasm built from this checkout --------------------------------------
# The dart2wasm AOT snapshot comes from the patched pkg/dart2wasm sources
# (dart_embedder/patches/dart-sdk-<tag>-dart2wasm-ffi.patch, applied by
# build_dart_embedder.sh), built by the same checkout's gen_snapshot: FFI
# `@Native` externals resolve their import module/name correctly for a
# dot-containing asset id, and the WasmI32 constructor body no longer emits
# an invalid core module. Never fall back to the official SDK's unpatched
# snapshot.
#
# The STANDALONE platform dill (the caller names it) comes from the official
# SDK at the same tag: dart2wasm's --platform input for --standalone, the
# file PR 1's compile_service::PLATFORM_DILL names. The dill is unchanged by
# the patch, so the official one is what this checkout would produce. The
# SDK's dart2wasm_platform.dill is the web/JS platform; with --standalone it
# has no dart:io and a plugin using print() fails to compile.
mkdir -p "$BUNDLE/dart2wasm"
[ "$(basename "$STANDALONE_DILL")" = dart2wasm_standalone_platform.dill ] ||
  { echo "assemble_bundle: expected the standalone platform dill, got $STANDALONE_DILL" >&2; exit 1; }
[ -f "$SDK/$OUT_DIR/dart2wasm_product.snapshot" ] ||
  { echo "assemble_bundle: no built dart2wasm_product.snapshot in $SDK/$OUT_DIR" >&2; exit 1; }
cp "$SDK/$OUT_DIR/dart2wasm_product.snapshot" "$BUNDLE/dart2wasm/"
cp "$DART_SDK/$STANDALONE_DILL" "$BUNDLE/dart2wasm/dart2wasm_standalone_platform.dill"

# --- provenance ---------------------------------------------------------------
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
SDK_COMMIT="$(git -C "$SDK" rev-parse HEAD)"
SDK_TAG="$(git -C "$SDK" describe --tags --exact-match 2>/dev/null || echo unknown)"
BANNER="$(./"$RUNTIME_TARGET" --version)"
BUNDLE_NAME="$(basename "$BUNDLE")"
{
  echo "bundle=$BUNDLE_NAME"
  echo "dart_sdk_tag=$SDK_TAG"
  echo "dart_sdk_commit=$SDK_COMMIT"
  echo "dart_sdk_version=$(sed -n 's/^MAJOR //p' "$SDK/tools/VERSION").$(sed -n 's/^MINOR //p' "$SDK/tools/VERSION").$(sed -n 's/^PATCH //p' "$SDK/tools/VERSION")"
  echo "dart_sdk_channel=$(sed -n 's/^CHANNEL //p' "$SDK/tools/VERSION")"
  echo "target=$TARGET"
  echo "runtime_banner=$BANNER"
  echo "gn_args=$(tr '\n' ' ' < args.gn)"
  echo "sdk_patches=patches/dart-sdk-$SDK_TAG-fpic.patch (-fPIC instead of -fPIE in build/config/compiler/BUILD.gn), patches/dart-sdk-$SDK_TAG-dart2wasm-ffi.patch (pkg/dart2wasm: FFI import module/name, WasmI32 constructor)"
  echo "ninja_targets=$RUNTIME_TARGET dart2wasm_product.snapshot"
  echo "archive_rule=$ARCHIVE_RULE"
  echo "dart_archive_objects=$DART_N"
  echo "third_party_archive_objects=$THIRD_N"
  echo "object_flags=$OBJECT_FLAGS ($STRIP_NOTE)"
  echo "stdlib=$STDLIB_NOTE"
  echo "# The consumer link the smoke runs (build-machine paths; libtina_dart_compiler"
  echo "# copies the shape — the SDK clang on both targets, with the Debian sysroot on"
  echo "# Linux and the macOS SDK (-isysroot) on macOS):"
  echo "toolchain_cc=$(dirname "$CXX")/clang"
  echo "toolchain_cxx=$CXX"
  echo "consumer_link_recipe=$RECIPE"
  if [ "$TARGET" = linux-x64 ]; then
    echo "toolchain_sysroot=$SDK/buildtools/sysroot/linux"
    echo "sysroot_cipd=fuchsia/third_party/sysroot/linux@$(grep -A2 '"package": "fuchsia/third_party/sysroot/linux"' "$SDK/DEPS" | grep -o 'git_revision:[0-9a-f]*')"
    echo "# The reference runtime was linked against that sysroot; a consumer linking"
    echo "# with a system linker inherits THAT glibc's floor instead (Ubuntu 24.04: 2.38)."
    echo "reference_runtime_glibc=$("$(dirname "$CXX")/llvm-objdump" -T "./$RUNTIME_TARGET" | grep -o 'GLIBC_[0-9.]*' | sort -t. -k2,2n -u | tail -1)"
  elif [ "$TARGET" = macos-arm64 ]; then
    # The macOS SDK the compile line names (-isysroot), absolute; and the
    # target / deployment-target flags the archives carry, so a consumer's
    # objects match them.
    echo "toolchain_sysroot=$ISYSROOT"
    echo "toolchain_target_flags=$TARGET_FLAGS"
  fi
  echo "# Link the two archives in this order, then these flags (what $RUNTIME_TARGET's"
  echo "# own link used, minus its executable-only flags; see stdlib= for libc++):"
  echo "consumer_link_flags=$CONSUMER_FLAGS"
  echo "runtime_link_command=$LINK_CMD"
  echo "dart2wasm_product_snapshot_sha256=$(sha "$BUNDLE/dart2wasm/dart2wasm_product.snapshot")"
  echo "dart2wasm_standalone_platform_dill=$STANDALONE_DILL"
  echo "dart2wasm_standalone_platform_dill_sha256=$(sha "$BUNDLE/dart2wasm/dart2wasm_standalone_platform.dill")"
} > "$BUNDLE/MANIFEST.txt"

# --- checksums ----------------------------------------------------------------
( cd "$BUNDLE" && find . -type f ! -name SHA256SUMS | sort | \
    xargs sh -c 'if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi' _ ) > "$BUNDLE/SHA256SUMS"
echo "=== bundle: $BUNDLE"
du -sh "$BUNDLE"/lib/*.a "$BUNDLE" | awk '{ printf "===   %s %s\n", $1, $2 }'
