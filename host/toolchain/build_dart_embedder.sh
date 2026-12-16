#!/bin/sh
# Build the version-pinned Dart AOT embedder bundle: the static archives PR 3
# links into libtina_dart_compiler (the Dart VM as a precompiled runtime +
# dart:io/bin natives), the embedder headers, and the dart2wasm snapshot +
# platform dill the compile service runs on top of it.
#
# Why this exists: PR 1 left the compile path with one external process
# (dartaotruntime + dart2wasm_product.snapshot). PR 3 replaces that process
# with the VM linked into the cdylib, which needs libdart built from the
# SAME Dart SDK tag as the snapshot it loads (the VM rejects snapshots whose
# version hash or feature string differs). Compiling the VM takes ~7 minutes
# on 4 cores and ~7 GB of depot_tools/cipd downloads, so it is NOT part of
# normal tina CI: .github/workflows/dart-embedder.yml runs this script
# natively per target and publishes the bundle as release assets under
# dart-embedder-<tag> (the durable copy; see dart_embedder/README.md) as
# libtina_dart_compiler-deps-<tag>-<target>.tar.gz (+ .sha256).
#
# What gets built — the configuration the SHIPPED bin/dartaotruntime has:
#   tools/gn.py --mode=release --arch=<x64|arm64>
#   ninja dartaotruntime_product
# The VM refuses snapshots whose feature string differs, and the official
# dart2wasm_product.snapshot (like every AOT snapshot the released SDK ships)
# was produced by a PRODUCT gen_snapshot: a plain --mode=release runtime (the
# `dartaotruntime` target) fails with "the snapshot requires 'product ...'
# but the VM has 'release ...'" (seen on the first linux-x64 build here).
# sdk/BUILD.gn ships runtime/bin:dartaotruntime_product as bin/dartaotruntime,
# and that target is PRODUCT in a --mode=release build too (dart_product_config)
# — so the recipe is exactly the SDK's own: release mode, the _product target.
# NOT --mode=product: that runtime passes --help but SEGFAULTS (si_addr=0x8)
# on dart2wasm's real compile. It defines DART_DISABLE_TIMELINE for the
# runtime — a configuration the SDK only builds for its offsets/regexp
# generator executables, never a runtime; release mode keeps the timeline +
# profiler the official binary has. The smoke's compile step (hello.dart
# --standalone through the archive) exists because --help did not catch it.
#   dartaotruntime_product links //runtime:libdart_aotruntime_product
#   (dart_api_impl, native_api_impl, analyze_snapshot_api_impl, version), the
#   libdart_vm / libdart_lib / libdart_platform source sets compiled as a
#   precompiled runtime, //runtime/bin:common_embedder_dart_io_product
#   (dart:io + io_natives + builtin), libdart_builtin_product,
#   shared_object_loaders_product (Dart_LoadELF), native_assets_api_product,
#   icudtl_cc, and the third_party source sets (boringssl, icu, zlib,
#   perfetto, double-conversion). dart_embedder/assemble_bundle.sh archives
#   exactly those link inputs, minus dartaotruntime_product's six CLI units.
#   An embedder starts the VM with dart::embedder::InitOnce (public header) and
#   dart::bin::DartUtils::SetupCoreLibraries (internal, but in the archive —
#   print does not work without it); the DartEngine_* helpers of
#   //runtime/engine are NOT included: they compile without PRODUCT in release
#   mode, and PRODUCT and non-PRODUCT VM objects must not be mixed.
# One patch to the checkout for the runtime (-fPIC instead of -fPIE, see
# below) and one for dart2wasm (FFI import module/name and the WasmI32
# constructor): the archive must link into a shared object, and PIE code's
# thread-local relocations cannot; the dart2wasm patch is what lets the same
# `@Native` FFI declarations that run natively compile to Wasm.
#
# --with-compiler: after the bundle (and its smoke), build PR 3's add-on from
# it — host/crates/tina_dart_compiler, `cargo build --release` with the
# bundle's toolchain as the linker — into
#   libtina_dart_compiler-<tag>-<target>.so|.dylib, + .gz + .gz.sha256
# and run the crate's tests against it (the real dart2wasm through the C ABI:
# a compile, a failing compile, a Dart exit() intercepted; one test at a
# time, so a crash in the VM names the test in the log — a --mode=product
# runtime passes --help and segfaults on the real compile). A
# `<name>.bake.env` records what the host build bakes in (the .gz's sha256 and
# size, the library's own sha256, the release URL, the tag). That is the asset the dart-embedder
# workflow publishes next to the bundle; the host downloads it on consent and
# dlopens it in an isolated child, so nothing of it links into tina-wasm-host.
#
# Usage:
#   host/toolchain/build_dart_embedder.sh [--sdk-version 3.14.0] [--tag 3.14.0-ffi1]
#       [--target linux-x64|macos-arm64] [--output-dir DIR] [--sdk-root DIR]
#       [--dart-sdk DIR] [--depot-tools DIR] [--jobs N] [--skip-sync]
#       [--skip-build] [--skip-smoke] [--with-compiler]
# Env (flags win): DART_SDK_VERSION, TINA_EMBEDDER_TAG, TINA_EMBEDDER_TARGET,
#   OUTPUT_DIR, DART_SDK_SOURCE_ROOT, DART_SDK_DIR, DEPOT_TOOLS_DIR, JOBS,
#   TINA_EMBEDDER_CACHE (default ~/.cache/tina/dart-embedder).
#
# --tag names the RECIPE, and with it the bundle, the add-on and the release
# they publish to (dart-embedder-<tag>). Default: the SDK tag. When the recipe
# changes for the same SDK - the dart2wasm FFI patch is why 3.14.0-ffi1 exists
# - the tag takes a suffix, so a publish never replaces the assets an older
# tina release built against (release.yml pins DART_EMBEDDER_TAG); it must be
# the SDK tag or the SDK tag plus "-<something>", and it moves with the SDK.
#
# --sdk-root is a gclient root (a .gclient beside an sdk/ checkout); it is
# created on first use and reused, so a second build only pays the ninja
# increment. --skip-sync reuses a synced root without touching the network.
# The bundle's snapshot and platform dill come from --dart-sdk: an OFFICIAL
# SDK at --sdk-version (default: the dart on PATH when its version matches,
# else ~/stable-sdk/dart-sdk). The script refuses any other version.
#
# Disk: the first sync pulls ~7 GB (clang, sysroots, third_party); the build
# adds ~3 GB of objects. The script checks 25 GB are free before starting.
set -eu
cd "$(dirname "$0")/../.."
ROOT="$PWD"
TOOLCHAIN="$ROOT/host/toolchain"
EMBEDDER="$TOOLCHAIN/dart_embedder"
CACHE="${TINA_EMBEDDER_CACHE:-$HOME/.cache/tina/dart-embedder}"

SDK_VERSION="${DART_SDK_VERSION:-3.14.0}"
TAG="${TINA_EMBEDDER_TAG:-}"
TARGET="${TINA_EMBEDDER_TARGET:-}"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT/build/dart-embedder}"
SDK_ROOT="${DART_SDK_SOURCE_ROOT:-$CACHE/dart-$SDK_VERSION}"
DART_SDK="${DART_SDK_DIR:-}"
DEPOT_TOOLS="${DEPOT_TOOLS_DIR:-$CACHE/depot_tools}"
JOBS="${JOBS:-}"
SKIP_SYNC=0
SKIP_BUILD=0
SKIP_SMOKE=0
WITH_COMPILER=0
while [ $# -gt 0 ]; do
  case "$1" in
    --sdk-version) SDK_VERSION="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --target) TARGET="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --sdk-root) SDK_ROOT="$2"; shift 2 ;;
    --dart-sdk) DART_SDK="$2"; shift 2 ;;
    --depot-tools) DEPOT_TOOLS="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --skip-sync) SKIP_SYNC=1; shift ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --skip-smoke) SKIP_SMOKE=1; shift ;;
    --with-compiler) WITH_COMPILER=1; shift ;;
    *) echo "unknown flag: $1" >&2; exit 2 ;;
  esac
done
case "$SDK_VERSION" in
  [0-9].[0-9]*.[0-9]) ;;
  *) echo "--sdk-version must be MAJOR.MINOR.PATCH (got '$SDK_VERSION')" >&2; exit 2 ;;
esac
case "$SDK_VERSION" in
  3.14.*) ;;
  *) echo "refusing: this recipe is validated against Dart 3.14.x only (got $SDK_VERSION);" \
        "re-check the gn targets in runtime/bin/BUILD.gn and runtime/engine/BUILD.gn first" >&2
     exit 2 ;;
esac
# The tag names the recipe (see the header): the SDK tag, or the SDK tag plus
# a suffix when the recipe differs for the same SDK - never another SDK.
TAG="${TAG:-$SDK_VERSION}"
case "$TAG" in
  "$SDK_VERSION" | "$SDK_VERSION"-*) ;;
  *) echo "--tag must be $SDK_VERSION or $SDK_VERSION-<suffix> (got '$TAG'): the bundle is built from $SDK_VERSION" >&2
     exit 2 ;;
esac
case "$OUTPUT_DIR" in /*) ;; *) OUTPUT_DIR="$ROOT/$OUTPUT_DIR" ;; esac
case "$SDK_ROOT" in /*) ;; *) SDK_ROOT="$ROOT/$SDK_ROOT" ;; esac
case "$DEPOT_TOOLS" in /*) ;; *) DEPOT_TOOLS="$ROOT/$DEPOT_TOOLS" ;; esac

# --- target: native only (no cross builds; the gn config for the Mac runner
# is the Linux one with --arch=arm64 and an xcodebuild/ output root) --------
OS="$(uname -s)"
MACHINE="$(uname -m)"
case "$MACHINE" in
  x86_64|amd64) MACHINE=x86_64 ;;
  aarch64|arm64) MACHINE=aarch64 ;;
esac
if [ -z "$TARGET" ]; then
  case "$OS:$MACHINE" in
    Linux:x86_64) TARGET=linux-x64 ;;
    Darwin:aarch64) TARGET=macos-arm64 ;;
    *) echo "cannot infer --target from $OS/$MACHINE; pass --target" >&2; exit 2 ;;
  esac
fi
case "$TARGET" in
  linux-x64)
    ARCH=x64
    [ "$OS" = Linux ] && [ "$MACHINE" = x86_64 ] ||
      { echo "--target linux-x64 needs a Linux x86_64 host (here: $OS $MACHINE)" >&2; exit 2; }
    ;;
  macos-arm64)
    ARCH=arm64
    [ "$OS" = Darwin ] && [ "$MACHINE" = aarch64 ] ||
      { echo "--target macos-arm64 needs an Apple-silicon Mac (here: $OS $MACHINE)" >&2; exit 2; }
    ;;
  *) echo "unknown --target '$TARGET' (linux-x64 | macos-arm64)" >&2; exit 2 ;;
esac
if [ -z "$JOBS" ]; then
  if command -v nproc >/dev/null 2>&1; then JOBS="$(nproc)"
  else JOBS="$(sysctl -n hw.ncpu)"; fi
fi
command -v python3 >/dev/null 2>&1 || { echo "python3 is required (gclient, gn.py)" >&2; exit 1; }
command -v git >/dev/null 2>&1 || { echo "git is required" >&2; exit 1; }
command -v ar >/dev/null 2>&1 || { echo "ar is required" >&2; exit 1; }

TAG="${TAG:-$SDK_VERSION}"                     # the recipe's tag (header): SDK tag, or SDK tag + suffix
BUNDLE_NAME="libtina_dart_compiler-deps-$TAG-$TARGET"
BUNDLE="$OUTPUT_DIR/$BUNDLE_NAME"

echo "=== Dart embedder bundle: $BUNDLE_NAME"
echo "=== sdk root: $SDK_ROOT   dart sdk: ${DART_SDK:-<detect>}   jobs: $JOBS"

# --- disk guard --------------------------------------------------------------
free_gb() {
  df -Pk "$1" | awk 'NR == 2 { printf "%d", $4 / 1024 / 1024 }'
}
mkdir -p "$(dirname "$SDK_ROOT")"
FREE="$(free_gb "$(dirname "$SDK_ROOT")")"
echo "=== free space under $(dirname "$SDK_ROOT"): ${FREE} GB"
if [ "$SKIP_SYNC" = 0 ] && [ "$FREE" -lt 25 ]; then
  echo "refusing: the first sync pulls ~7 GB and the build adds ~3 GB; need 25 GB free, have $FREE GB." \
       "Free space or point --sdk-root at a roomier disk." >&2
  exit 1
fi

# --- depot_tools (gclient): build-time only, never shipped -------------------
if [ ! -x "$DEPOT_TOOLS/gclient" ]; then
  echo "=== cloning depot_tools -> $DEPOT_TOOLS"
  mkdir -p "$(dirname "$DEPOT_TOOLS")"
  git clone --depth 1 https://chromium.googlesource.com/chromium/tools/depot_tools.git \
    "$DEPOT_TOOLS"
fi
PATH="$DEPOT_TOOLS:$PATH"
export PATH
# depot_tools' wrapper scripts must not try to self-update under a read-only
# HOME on CI runners.
export DEPOT_TOOLS_UPDATE=0
command -v gclient >/dev/null 2>&1 || { echo "gclient not runnable from $DEPOT_TOOLS" >&2; exit 1; }

# --- SDK source at the tag ----------------------------------------------------
# A gclient root is <root>/.gclient + <root>/sdk. DEPS names the checkout
# "sdk" (Var("dart_root")), so the directory name is not optional.
SDK="$SDK_ROOT/sdk"
mkdir -p "$SDK_ROOT"
if [ ! -d "$SDK/.git" ]; then
  echo "=== cloning dart-lang/sdk @ $SDK_VERSION -> $SDK"
  git clone --depth 1 --branch "$SDK_VERSION" https://github.com/dart-lang/sdk.git "$SDK"
fi
SDK_HEAD="$(git -C "$SDK" rev-parse HEAD)"
SDK_TAG_COMMIT="$(git -C "$SDK" rev-parse "$SDK_VERSION^{commit}" 2>/dev/null || true)"
if [ -z "$SDK_TAG_COMMIT" ]; then
  git -C "$SDK" fetch --depth 1 origin "refs/tags/$SDK_VERSION:refs/tags/$SDK_VERSION"
  SDK_TAG_COMMIT="$(git -C "$SDK" rev-parse "$SDK_VERSION^{commit}")"
fi
if [ "$SDK_HEAD" != "$SDK_TAG_COMMIT" ]; then
  echo "refusing: $SDK is at $SDK_HEAD, not the $SDK_VERSION tag commit $SDK_TAG_COMMIT" >&2
  exit 1
fi
# tools/VERSION is what the build bakes into the VM; the tag alone is not
# proof the checkout is the release (a moved tag would be).
CHANNEL="$(sed -n 's/^CHANNEL //p' "$SDK/tools/VERSION")"
SDK_TOOLS_VERSION="$(sed -n 's/^MAJOR //p' "$SDK/tools/VERSION").$(sed -n 's/^MINOR //p' "$SDK/tools/VERSION").$(sed -n 's/^PATCH //p' "$SDK/tools/VERSION")"
if [ "$CHANNEL:$SDK_TOOLS_VERSION" != "stable:$SDK_VERSION" ]; then
  echo "refusing: $SDK/tools/VERSION is $CHANNEL $SDK_TOOLS_VERSION, expected stable $SDK_VERSION" >&2
  exit 1
fi
echo "=== sdk: $SDK @ $SDK_HEAD (tag $SDK_VERSION, $CHANNEL)"

if [ ! -f "$SDK_ROOT/.gclient" ]; then
  cat > "$SDK_ROOT/.gclient" <<EOF
# Written by tina's host/toolchain/build_dart_embedder.sh. managed: False keeps
# the tagged checkout above; gclient only fills third_party/ and buildtools/.
solutions = [
  {
    "name": "sdk",
    "url": "https://github.com/dart-lang/sdk.git@$SDK_VERSION",
    "deps_file": "DEPS",
    "managed": False,
  },
]
EOF
fi

if [ "$SKIP_SYNC" = 0 ]; then
  echo "=== gclient sync (clang, sysroots, gn, ninja, third_party) — several GB, minutes"
  SYNC_START="$(date +%s)"
  ( cd "$SDK_ROOT" && gclient sync --no-history --shallow --jobs 4 )
  echo "=== gclient sync done in $(( $(date +%s) - SYNC_START )) s"
fi
[ -x "$SDK/buildtools/gn" ] || { echo "$SDK/buildtools/gn missing — run without --skip-sync" >&2; exit 1; }
[ -x "$SDK/buildtools/ninja/ninja" ] || { echo "ninja missing under $SDK/buildtools — run without --skip-sync" >&2; exit 1; }

# --- the SDK patches ---------------------------------------------------------
# Two patches to the checkout, both checked in under dart_embedder/patches
# and applied against the pinned tag. Each must either apply cleanly or be
# already applied; anything else is drift and fails the build.
#   dart-sdk-<tag>-fpic.patch       -fPIC instead of -fPIE in
#                                    build/config/compiler/BUILD.gn (above)
#   dart-sdk-<tag>-dart2wasm-ffi.patch
#                                    pkg/dart2wasm: FFI `@Native` externals
#                                    resolve their import module/name with a
#                                    dot-containing asset id (the ffigen
#                                    `package:x/x.dart` default), and the
#                                    WasmI32 constructor body reads `this`'s
#                                    fields off the struct, not off the
#                                    unboxed i32 (an invalid core module).
apply_patch() {
  PATCH="$1"
  [ -f "$PATCH" ] || { echo "no patch $(basename "$PATCH") under $EMBEDDER/patches" >&2; exit 1; }
  if git -C "$SDK" apply --check "$PATCH" 2>/dev/null; then
    git -C "$SDK" apply "$PATCH"
    echo "=== applied $(basename "$PATCH")"
  elif git -C "$SDK" apply --reverse --check "$PATCH" 2>/dev/null; then
    echo "=== $(basename "$PATCH") already applied"
  else
    echo "refusing: $PATCH neither applies nor is already applied — the SDK's sources changed" >&2
    exit 1
  fi
}
apply_patch "$EMBEDDER/patches/dart-sdk-$SDK_VERSION-fpic.patch"
apply_patch "$EMBEDDER/patches/dart-sdk-$SDK_VERSION-dart2wasm-ffi.patch"
# Nothing else may differ from the tag, and the check is exact: the two
# patches modify existing files only, so any staged, added, deleted or
# renamed path is drift already ...
OTHER="$(git -C "$SDK" status --porcelain --untracked-files=no | grep -v '^ M ' || true)"
[ -z "$OTHER" ] || {
  echo "refusing: $SDK has tracked changes beyond the two SDK patches (staged, added, deleted or renamed):" >&2
  echo "$OTHER" >&2
  exit 1
}
# ... and the working tree's tracked files must equal a pristine export of
# the tag with both patches applied, compared file by file (content and
# executable bit). A directory-wide exclusion used to let ANY unrelated
# edit under pkg/dart2wasm/lib/ through; this fails naming the file.
PRISTINE="$(mktemp -d "$SDK_ROOT/pristine.XXXXXX")"
trap 'rm -rf "$PRISTINE"' EXIT
git -C "$SDK" archive HEAD | tar -x -C "$PRISTINE"
git -C "$PRISTINE" apply --whitespace=nowarn "$EMBEDDER/patches/dart-sdk-$SDK_VERSION-fpic.patch"
git -C "$PRISTINE" apply --whitespace=nowarn "$EMBEDDER/patches/dart-sdk-$SDK_VERSION-dart2wasm-ffi.patch"
python3 - "$PRISTINE" "$SDK" <<'PY'
import hashlib
import os
import sys

pristine, sdk = sys.argv[1], sys.argv[2]


def digest(path):
    value = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            value.update(chunk)
    return value.hexdigest()


drift = []
for root, dirs, files in os.walk(pristine):
    dirs[:] = [entry for entry in dirs if entry != ".git"]
    for name in files:
        path = os.path.join(root, name)
        relative = os.path.relpath(path, pristine)
        built = os.path.join(sdk, relative)
        if os.path.islink(path):
            if not os.path.islink(built) or os.readlink(path) != os.readlink(built):
                drift.append(f"{relative}: symlink differs")
            continue
        if not os.path.exists(built):
            drift.append(f"{relative}: missing from the checkout")
        elif digest(path) != digest(built):
            drift.append(f"{relative}: differs from the tag plus the two patches")
        elif (os.stat(path).st_mode & 0o111) != (os.stat(built).st_mode & 0o111):
            drift.append(f"{relative}: executable bit differs")
if drift:
    raise SystemExit(
        "the checkout differs from the pinned tag beyond the two SDK patches:\n  "
        + "\n  ".join(drift)
    )
print("=== the checkout is the tag plus the two patches, file for file")
PY

# --- configure + build --------------------------------------------------------
GN_MODE=release
RUNTIME_TARGET=dartaotruntime_product
# The dart2wasm AOT snapshot is built from the patched pkg/dart2wasm
# sources (the patch above), with the same SDK's gen_snapshot: the bundle
# ships this snapshot, not the official SDK's, so the compile service — and
# anything else that runs the bundle's dart2wasm — compiles with the patch.
# The output file name is the ninja target (the gn label lives in
# utils/dart2wasm/BUILD.gn; the file name is the stable contract).
NINJA_TARGETS="$RUNTIME_TARGET dart2wasm_product.snapshot"
# out dir naming is gn.py's (out/ProductX64 on Linux, xcodebuild/ProductARM64
# on macOS), so ask it rather than guess.
OUT_DIR="$( cd "$SDK" && python3 -c '
import sys; sys.path.insert(0, "tools")
import gn
print(gn.GetOutDir(sys.argv[2], sys.argv[1], "host", "none"))' "$ARCH" "$GN_MODE" )"
echo "=== gn gen --mode=$GN_MODE --arch=$ARCH -> $OUT_DIR"
( cd "$SDK" && python3 tools/gn.py --mode="$GN_MODE" --arch="$ARCH" )
# Release mode, and only release mode (see the header). gn.py also takes its
# args from DART_GN_ARGS and --gn-args, so this checks what gn generated
# rather than GN_MODE: a --mode=product runtime passes --help and segfaults
# on dart2wasm's real compile — in the add-on's tests, not here.
for want in 'is_debug = false' 'is_release = true' 'is_product = false' 'dart_runtime_mode = "develop"'; do
  grep -qxF "$want" "$SDK/$OUT_DIR/args.gn" || {
    echo "refusing: $OUT_DIR/args.gn has no line '$want' — not the release-mode recipe this bundle is validated for" >&2
    exit 1
  }
done

if [ "$SKIP_BUILD" = 0 ]; then
  echo "=== ninja -j$JOBS $NINJA_TARGETS  (~1100 translation units; 8 min on 4 cores)"
  BUILD_START="$(date +%s)"
  # shellcheck disable=SC2086
  "$SDK/buildtools/ninja/ninja" -C "$SDK/$OUT_DIR" -j "$JOBS" $NINJA_TARGETS
  echo "=== ninja done in $(( $(date +%s) - BUILD_START )) s"
fi
# The dart2wasm snapshot the bundle ships: built from the patched sources
# above (or left in place by --skip-build). It must be there before the
# bundle is assembled; assemble_bundle.sh refuses to fall back to the
# official SDK's unpatched snapshot.
[ -f "$SDK/$OUT_DIR/dart2wasm_product.snapshot" ] || {
  echo "refusing: $SDK/$OUT_DIR/dart2wasm_product.snapshot is missing — the dart2wasm target did not build" >&2
  exit 1
}
echo "=== dart2wasm_product.snapshot: $(ls -l "$SDK/$OUT_DIR/dart2wasm_product.snapshot" | awk '{print $5}') bytes (patched pkg/dart2wasm)"

# The archive must load the official SDK's snapshots: the VM refuses a snapshot
# whose version hash (md5 over the snapshot-format sources) or feature string
# (mode, arch, os, sanitizer flags) differs. Both are pinned by the tag, so
# the locally built runtime's banner must equal the official one's.
LOCAL_BANNER="$("$SDK/$OUT_DIR/$RUNTIME_TARGET" --version)"
echo "=== built $RUNTIME_TARGET: $LOCAL_BANNER"

# --- the official SDK: snapshots + smoke compiler ---------------------------
if [ -z "$DART_SDK" ]; then
  if command -v dart >/dev/null 2>&1 && \
     [ "$(cat "$(dirname "$(dirname "$(command -v dart)")")/version" 2>/dev/null || true)" = "$SDK_VERSION" ]; then
    DART_SDK="$(dirname "$(dirname "$(command -v dart)")")"
  else
    DART_SDK="$HOME/stable-sdk/dart-sdk"
  fi
fi
case "$DART_SDK" in /*) ;; *) DART_SDK="$ROOT/$DART_SDK" ;; esac
# The platform dill is the STANDALONE summary — what dart2wasm takes with
# --standalone (PR 1's compile_service::PLATFORM_DILL) — not the SDK's
# dart2wasm_platform.dill, which is the web/JS platform: with --standalone
# that one has no dart:io and a plugin using print() does not compile.
STANDALONE_DILL="lib/_internal/dart2wasm_standalone_platform.dill"
[ -f "$DART_SDK/bin/snapshots/dart2wasm_product.snapshot" ] &&
[ -f "$DART_SDK/$STANDALONE_DILL" ] || {
  echo "no official Dart SDK at $DART_SDK (needs bin/snapshots/dart2wasm_product.snapshot and" \
       "$STANDALONE_DILL); install $SDK_VERSION and pass --dart-sdk" >&2; exit 1; }
[ "$(cat "$DART_SDK/version")" = "$SDK_VERSION" ] || {
  echo "refusing: $DART_SDK is $(cat "$DART_SDK/version"), the archive is built from $SDK_VERSION" >&2; exit 1; }
OFFICIAL_BANNER="$("$DART_SDK/bin/dartaotruntime" --version)"
echo "=== official SDK: $DART_SDK ($OFFICIAL_BANNER)"
case "$LOCAL_BANNER" in
  "$OFFICIAL_BANNER") ;;
  *) echo "refusing: the built runtime reports '$LOCAL_BANNER' but the official $SDK_VERSION SDK reports" \
             "'$OFFICIAL_BANNER' — snapshots from one will not load in the other" >&2; exit 1 ;;
esac

# --- bundle ------------------------------------------------------------------
echo "=== assembling $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE"
"$EMBEDDER/assemble_bundle.sh" "$SDK" "$OUT_DIR" "$RUNTIME_TARGET" "$TARGET" "$DART_SDK" "$BUNDLE" "$STANDALONE_DILL"

# --- smoke: the real acceptance test ----------------------------------------
if [ "$SKIP_SMOKE" = 0 ]; then
  "$EMBEDDER/smoke_dart_embedder.sh" "$BUNDLE" "$DART_SDK" "$OUTPUT_DIR/smoke-$TARGET" "$TARGET"
fi

# --- tarball + sha256 ----------------------------------------------------------
cd "$OUTPUT_DIR"
rm -f "$BUNDLE_NAME.tar.gz" "$BUNDLE_NAME.tar.gz.sha256"
# A deterministic tarball (sorted entries, uid/gid 0, fixed mtime, no gzip
# timestamp): the bundle's contents are byte-identical across runs of the same
# tag here (the inner SHA256SUMS proves it), so the tarball can be too — mtime
# is the SDK commit's epoch. python3's tarfile writes it on every platform
# (bsdtar has no GNU tar's --sort/--mtime/--uid/--gid, which the macOS job
# can only discover after the whole SDK build).
SDK_EPOCH="$(git -C "$SDK" log -1 --format=%ct)"
python3 "$EMBEDDER/deterministic_tar.py" "$BUNDLE_NAME.tar.gz" "$SDK_EPOCH" "$BUNDLE_NAME"
# The layout its consumers rely on, on the tarball itself — before the
# sidecar exists and before the workflow hands it on: both dart2wasm files
# (the fixture job's DART2WASM_SNAPSHOT / PLATFORM_DILL, tina_dart_compiler's
# include_bytes!), the archives, MANIFEST.txt, SHA256SUMS.
"$EMBEDDER/check_bundle_layout.sh" "$OUTPUT_DIR/$BUNDLE_NAME.tar.gz" "$BUNDLE_NAME"
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$BUNDLE_NAME.tar.gz" > "$BUNDLE_NAME.tar.gz.sha256"
else
  shasum -a 256 "$BUNDLE_NAME.tar.gz" > "$BUNDLE_NAME.tar.gz.sha256"
fi
echo "=== bundle: $OUTPUT_DIR/$BUNDLE_NAME.tar.gz ($(du -h "$BUNDLE_NAME.tar.gz" | cut -f1))"
cat "$BUNDLE_NAME.tar.gz.sha256"

# --- the compiler add-on (PR 3) ---------------------------------------------
if [ "$WITH_COMPILER" = 1 ]; then
  command -v cargo >/dev/null 2>&1 ||
    { echo "--with-compiler needs cargo on PATH (rustup's stable toolchain)" >&2; exit 1; }
  CRATE="$ROOT/host/crates/tina_dart_compiler"
  [ -f "$CRATE/Cargo.toml" ] ||
    { echo "--with-compiler: no crate at $CRATE (this branch predates PR 3)" >&2; exit 1; }
  case "$TARGET" in
    linux-x64) ADDON_EXT=so ;;
    macos-arm64) ADDON_EXT=dylib ;;
  esac
  ADDON_NAME="libtina_dart_compiler-$TAG-$TARGET"
  ADDON="$OUTPUT_DIR/$ADDON_NAME.$ADDON_EXT"
  # The bundle's MANIFEST names the compiler the archives were built with;
  # the crate's build.rs insists the SDK clang++ drives the Linux link (the
  # sysroot floor, PR 2 ruling 4) and takes the sysroot from the same file.
  TOOLCHAIN_CXX="$(sed -n 's/^toolchain_cxx=//p' "$BUNDLE/MANIFEST.txt")"
  ADDON_ENV=""
  if [ "$TARGET" = linux-x64 ]; then
    export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER="$TOOLCHAIN_CXX"
    ADDON_ENV="CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=$TOOLCHAIN_CXX"
  fi
  export TINA_DART_EMBEDDER_BUNDLE="$BUNDLE"
  echo "=== cargo build --release (tina_dart_compiler) -> $ADDON"
  ADDON_START="$(date +%s)"
  ( cd "$CRATE" && cargo build --release --target-dir "$OUTPUT_DIR/cargo" ) || {
    echo "the add-on build failed (env: TINA_DART_EMBEDDER_BUNDLE=$BUNDLE $ADDON_ENV)" >&2; exit 1; }
  cp "$OUTPUT_DIR/cargo/release/libtina_dart_compiler.$ADDON_EXT" "$ADDON"
  if [ "$SKIP_SMOKE" = 0 ]; then
    # One test at a time: the VM runs inside the test binary, so a crash
    # (the --mode=product runtime's SIGSEGV on dart2wasm's real compile, for
    # one) takes the runner down with no result line. libtest prints a
    # test's name before running it only when it is not multithreaded — the
    # last `test … …` line in the log then names the test that died. The
    # tests are not written for concurrent compiles in one process anyway.
    echo "=== the add-on's tests (dart2wasm through the C ABI, in-process; one at a time)"
    ( cd "$CRATE" && cargo test --release --target-dir "$OUTPUT_DIR/cargo" -- --test-threads=1 ) ||
      { echo "the add-on's tests failed" >&2; exit 1; }
  fi
  gzip -n -9 < "$ADDON" > "$ADDON.gz"
  if command -v sha256sum >/dev/null 2>&1; then
    ADDON_SHA256="$(sha256sum "$ADDON.gz" | cut -d' ' -f1)"
  else
    ADDON_SHA256="$(shasum -a 256 "$ADDON.gz" | cut -d' ' -f1)"
  fi
  printf '%s  %s\n' "$ADDON_SHA256" "$ADDON_NAME.$ADDON_EXT.gz" > "$ADDON.gz.sha256"
  ADDON_SIZE="$(wc -c < "$ADDON.gz" | tr -d ' ')"
  if command -v sha256sum >/dev/null 2>&1; then
    ADDON_LIB_SHA256="$(sha256sum "$ADDON" | cut -d' ' -f1)"
  else
    ADDON_LIB_SHA256="$(shasum -a 256 "$ADDON" | cut -d' ' -f1)"
  fi
  ADDON_URL="https://github.com/nmfisher/tina/releases/download/dart-embedder-$TAG/$ADDON_NAME.$ADDON_EXT.gz"
  # What the host build bakes in (host/build.rs reads these as env; see
  # host/src/compiler_addon.rs): the .gz's digest verifies the download
  # BEFORE it is decompressed; the library's own digest verifies what
  # discovery finds on disk before it is ever dlopen'd.
  {
    echo "# The Dart compiler add-on built from this bundle — bake into tina-wasm-host:"
    echo "TINA_DART_COMPILER_TAG=$TAG"
    echo "TINA_DART_COMPILER_URL=$ADDON_URL"
    echo "TINA_DART_COMPILER_SHA256=$ADDON_SHA256"
    echo "TINA_DART_COMPILER_SIZE=$ADDON_SIZE"
    echo "TINA_DART_COMPILER_LIB_SHA256=$ADDON_LIB_SHA256"
  } > "$OUTPUT_DIR/$ADDON_NAME.bake.env"
  echo "=== add-on: $ADDON ($(du -h "$ADDON" | cut -f1)); $ADDON.gz ($(du -h "$ADDON.gz" | cut -f1))"
  echo "=== add-on build + tests: $(( $(date +%s) - ADDON_START )) s"
  cat "$OUTPUT_DIR/$ADDON_NAME.bake.env"
fi
