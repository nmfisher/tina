#!/bin/sh
# The Dart SDK's build toolchain for a consumer of the embedder DEPS bundle:
# the Fuchsia clang (and, on Linux, the Debian sysroot the reference runtime
# was linked against), fetched as the exact CIPD packages the SDK's DEPS pins
# at the bundle's tag — without the SDK checkout (gclient sync) that
# .github/workflows/dart-embedder.yml pays for. The deps bundle carries the
# archives, headers, libc++.a and dart2wasm but NOT these (build-time only,
# ~2 GB); its MANIFEST names them by the BUILD machine's paths, which this
# script rewrites to where it put them.
#
# usage: fetch_embedder_toolchain.sh <bundle-dir> <clang-git-revision> <sysroot-git-revision|-> <dest-dir>
# env:   none; the platform is the host's (Linux x86_64 or macOS arm64)
# Writes, in <dest-dir>: clang/ (the CIPD package root), sysroot/linux/ (Linux),
# cipd (the client). Rewrites <bundle-dir>/MANIFEST.txt's toolchain_cc,
# toolchain_cxx and toolchain_sysroot to these locations.
#
# Status: run for real on linux-x64 (the published bundle + the SDK's pins →
# the same clang instance the SDK checkout has, 1.9 GB + the 293 MB sysroot;
# the crate then builds in 5 s). The macOS branch is written against the
# published macos-arm64 bundle (its MANIFEST carries the same three keys; its
# toolchain_sysroot is the dart-embedder runner's Xcode SDK path, replaced
# here by this host's `xcrun --show-sdk-path`; toolchain_target_flags and the
# link flags stay) and the mac-arm64 clang pin resolves to the instance the
# SDK's DEPS names — but it has run only in CI (the dart-embedder job built
# the add-on with this recipe on 2f2680f4; the release job's relocation of it
# is the part a macOS runner proves first).
set -eu
BUNDLE="$1"; CLANG_REV="$2"; SYSROOT_REV="$3"; DEST="$4"
# Absolute: the script changes directory, and the MANIFEST rewrite must land
# in the bundle wherever the caller found it (install.sh canonicalizes the
# same way).
BUNDLE="$(cd "$(dirname "$BUNDLE")" && pwd -P)/$(basename "$BUNDLE")"
case "$DEST" in /*) ;; *) DEST="$(pwd -P)/$DEST" ;; esac
[ -f "$BUNDLE/MANIFEST.txt" ] || { echo "no MANIFEST.txt under $BUNDLE" >&2; exit 2; }
case "$CLANG_REV" in git_revision:*) ;; *) echo "clang revision must be git_revision:<sha> (got $CLANG_REV)" >&2; exit 2 ;; esac
# macOS reports `arm64` (uname -m), Linux `aarch64`: both name the same host.
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)            PLAT=linux-amd64; CLANG_PKG=fuchsia/third_party/clang/linux-amd64 ;;
  Darwin-arm64|Darwin-aarch64) PLAT=mac-arm64;   CLANG_PKG=fuchsia/third_party/clang/mac-arm64 ;;
  *) echo "unsupported host $(uname -s)/$(uname -m): the deps bundle is published for linux-x64 and macos-arm64" >&2; exit 2 ;;
esac
mkdir -p "$DEST"
cd "$DEST"
# The CIPD client, the way depot_tools bootstraps it (cipd_bin_setup.sh).
if [ ! -x ./cipd ]; then
  curl -fsSL "https://chrome-infra-packages.appspot.com/client?platform=$PLAT&version=latest" -o cipd
  chmod +x cipd
fi
./cipd --version
echo "=== clang: $CLANG_PKG @ $CLANG_REV"
./cipd install "$CLANG_PKG" "$CLANG_REV" -root "$DEST/clang"
[ -x "$DEST/clang/bin/clang++" ] || { echo "no clang++ under $DEST/clang/bin — the CIPD package layout changed" >&2; exit 1; }
if [ "$SYSROOT_REV" != "-" ]; then
  case "$SYSROOT_REV" in git_revision:*) ;; *) echo "sysroot revision must be git_revision:<sha> or - (got $SYSROOT_REV)" >&2; exit 2 ;; esac
  echo "=== sysroot: fuchsia/third_party/sysroot/linux @ $SYSROOT_REV"
  ./cipd install fuchsia/third_party/sysroot/linux "$SYSROOT_REV" -root "$DEST/sysroot/linux"
  SYSROOT="$DEST/sysroot/linux"
else
  # macOS: the Xcode SDK, as the SDK's own macOS build uses (-isysroot).
  command -v xcrun >/dev/null 2>&1 || { echo "xcrun is needed for the macOS SDK path" >&2; exit 1; }
  SYSROOT="$(xcrun --show-sdk-path)"
  [ -d "$SYSROOT" ] || { echo "no macOS SDK at '$SYSROOT'" >&2; exit 1; }
fi
# The MANIFEST's build-machine paths → this machine's. Everything else in it
# (the link flags, the target flags, the digests) is location-free.
# (A re-run replaces the provenance note rather than accumulating them.)
sed \
  -e "s|^toolchain_cc=.*|toolchain_cc=$DEST/clang/bin/clang|" \
  -e "s|^toolchain_cxx=.*|toolchain_cxx=$DEST/clang/bin/clang++|" \
  -e "s|^toolchain_sysroot=.*|toolchain_sysroot=$SYSROOT|" \
  -e '/^toolchain_relocated_by=/d' \
  "$BUNDLE/MANIFEST.txt" > "$BUNDLE/MANIFEST.txt.relocated"
mv "$BUNDLE/MANIFEST.txt.relocated" "$BUNDLE/MANIFEST.txt"
echo "toolchain_relocated_by=release.yml: clang $CLANG_PKG@$CLANG_REV, sysroot $SYSROOT" >> "$BUNDLE/MANIFEST.txt"
grep -E '^(toolchain_cc|toolchain_cxx|toolchain_sysroot|toolchain_relocated_by)=' "$BUNDLE/MANIFEST.txt"
du -sh "$DEST/clang" "$SYSROOT" 2>/dev/null || true
