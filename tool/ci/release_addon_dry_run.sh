#!/bin/sh
# The compiler add-on's release chain, run for real on one machine — the
# demo behind PR 4's section 4, and the way to re-run it before a release:
# the same steps .github/workflows/release.yml, install.sh and
# tool/ci/verify_wasm_compiler.py run, against a "release" served on
# loopback instead of GitHub.
#
#   addon   fetch the pinned embedder deps bundle (sha256-verified) and the
#           SDK toolchain (CIPD), build the crate the --with-compiler way
#   digest  gzip -n the library, write the asset .gz/.sha256 and a .bake.env
#           whose URL points at the loopback release
#   host    tool/build_wasm_runner.sh with the bake env exported (the
#           release job's invocation; ~30 min cold) — the host carries the
#           baked digests and the loopback URL
#   serve   python3 -m http.server on $PORT over the release dir (background)
#   install install.sh --wasm --with-compiler --insecure-checksum-only
#           (a loopback release has no minisign key; the manifest path is
#           still exercised) into $WORK/inst
#   verify  the clean-machine flow, default mode (PATH scrubbed by the
#           script), then --allow-download (the first-run experience)
#   tamper  the download side of fail-closed: a tampered .gz served where
#           the asset was → --install-compiler refuses it (size, then
#           sha256 at the same size), installs nothing; the intact asset
#           then installs through the same host
#   all     everything, in order (serve/tamper need the host built)
#
# Run on linux-x64 (2026-12-09, 4 cores): addon 5 s (40.9 MB, GLIBC_2.18
# floor, two exports), host 29 min, install + both verify modes 10/10 PASS
# each in ~10 s (dart2wasm 1096 ms in-process on the add-on), tamper refused
# both ways. macOS is CI-only (signing/notarization).
#
# usage: release_addon_dry_run.sh <step> [args]   env: WORK (scratch dir),
#        PORT (default 18080), DART_EMBEDDER_TAG (3.14.0-ffi1, release.yml's pin)
set -eu
STEP="${1:-all}"
WORK="${WORK:-/tmp/tina-release-dry-run}"
PORT="${PORT:-18080}"
TAG="${TAG:-v0.0.0-dryrun}"
EMBEDDER_TAG="${DART_EMBEDDER_TAG:-3.14.0-ffi1}"
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CLANG_REV=git_revision:3493720eca95cf844a8d7e58fdd12e0e5644e7d0   # the SDK DEPS pins
SYSROOT_REV=git_revision:fa7a5a9710540f30ff98ae48b62f2cdf72ed2acd
export PATH="$HOME/.cargo/bin:$HOME/stable-sdk/dart-sdk/bin:$PATH"
REL="$WORK/release/$TAG"
ASSET="libtina_dart_compiler-$TAG-linux-x64.so"
LIB="$WORK/dart-compiler/release/libtina_dart_compiler.so"
BUNDLE="$WORK/deps/libtina_dart_compiler-deps-$EMBEDDER_TAG-linux-x64"

addon() {
  mkdir -p "$WORK/deps" "$WORK/release"
  name="libtina_dart_compiler-deps-$EMBEDDER_TAG-linux-x64"
  base="https://github.com/${GITHUB_REPOSITORY:-nmfisher/tina}/releases/download/dart-embedder-$EMBEDDER_TAG"
  curl -fsSL "$base/$name.tar.gz" -o "$WORK/$name.tar.gz"
  curl -fsSL "$base/$name.tar.gz.sha256" -o "$WORK/$name.tar.gz.sha256"
  expected=$(awk '{print $1}' "$WORK/$name.tar.gz.sha256")
  actual=$(sha256sum "$WORK/$name.tar.gz" | awk '{print $1}')
  [ "$actual" = "$expected" ] || { echo "sha256 mismatch for $name.tar.gz" >&2; exit 1; }
  tar -xzf "$WORK/$name.tar.gz" -C "$WORK/deps"
  sh "$REPO/tool/ci/fetch_embedder_toolchain.sh" "$BUNDLE" "$CLANG_REV" "$SYSROOT_REV" "$WORK/toolchain"
  export TINA_DART_EMBEDDER_BUNDLE="$BUNDLE"
  export CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER="$(sed -n 's/^toolchain_cxx=//p' "$BUNDLE/MANIFEST.txt")"
  ( cd "$REPO/host/crates/tina_dart_compiler" && cargo build --release --target-dir "$WORK/dart-compiler" )
  ls -lh "$LIB"
}

digest() {
  mkdir -p "$REL"
  gzip -n -9 -c "$LIB" > "$REL/$ASSET.gz"
  lib_sha=$(sha256sum "$LIB" | awk '{print $1}')
  gz_sha=$(sha256sum "$REL/$ASSET.gz" | awk '{print $1}')
  size=$(wc -c < "$REL/$ASSET.gz" | tr -d ' ')
  printf '%s  %s\n' "$gz_sha" "$ASSET.gz" > "$REL/$ASSET.gz.sha256"
  {
    echo "TINA_DART_COMPILER_TAG=$EMBEDDER_TAG"
    echo "TINA_DART_COMPILER_URL=http://127.0.0.1:$PORT/$TAG/$ASSET.gz"
    echo "TINA_DART_COMPILER_SHA256=$gz_sha"
    echo "TINA_DART_COMPILER_SIZE=$size"
    echo "TINA_DART_COMPILER_LIB_SHA256=$lib_sha"
  } > "$REL/$ASSET.bake.env"
  cat "$REL/$ASSET.bake.env"
}

host() {
  set -a; . "$REL/$ASSET.bake.env"; set +a
  export CARGO_TARGET_DIR="$WORK/cargo-target"
  "$REPO/tool/build_wasm_runner.sh" --out "$REL" --wasm-dart "${WASM_DART:-$HOME/wasm.dart}" --host "$REPO/host"
  strings "$REL/tina-wasm-host" | grep -q "127.0.0.1:$PORT/$TAG/$ASSET.gz" &&
    echo "baked: the URL is in the binary"
  ( cd "$REPO" && git checkout -- packages/libraries/tina_wasm/pubspec.lock )
}

serve() { ( cd "$WORK/release" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 & ); }

install() {
  mkdir -p "$WORK/pkg/wasm-host"
  cp "$REL/tina-wasm-host" "$REL/system-instruction.component.wasm" "$REL/grok-guard.component.wasm" "$WORK/pkg/wasm-host/"
  tar -czf "$REL/tina-wasm-host-$TAG-linux-x64.tar.gz" -C "$WORK/pkg" wasm-host
  ( cd "$REL" && sha256sum -- *.tar.gz libtina_dart_compiler-*.gz > sha256sums.txt )
  sed "s#https://github.com/\$REPO/releases/download/\$VERSION#http://127.0.0.1:$PORT/\$VERSION#" \
    "$REPO/install.sh" > "$WORK/install-local.sh"
  rm -rf "$WORK/inst"; mkdir -p "$WORK/inst"
  sh "$WORK/install-local.sh" --dir "$WORK/inst/bin" --bundle-dir "$WORK/inst/tina-wasm-host" \
    --version "$TAG" --wasm --with-compiler --insecure-checksum-only
}

verify() {
  fixture="$REPO/host/testdata/wasm_author_slice/plugin"
  ( cd "$REL" && python3 "$REPO/tool/ci/verify_wasm_compiler.py" --host "$REL/tina-wasm-host" \
      --tag "$TAG" --target linux-x64 --fixture "$fixture" )
  rm -rf "$WORK/consent"; mkdir -p "$WORK/consent/bin"
  cp "$REL/tina-wasm-host" "$REL/system-instruction.component.wasm" "$REL/grok-guard.component.wasm" "$WORK/consent/bin/"
  ( cd "$REL" && python3 "$REPO/tool/ci/verify_wasm_compiler.py" --host "$WORK/consent/bin/tina-wasm-host" \
      --tag "$TAG" --target linux-x64 --fixture "$fixture" --allow-download )
}

tamper() {
  mkdir -p "$WORK/tamper/bin"; cp "$REL/tina-wasm-host" "$WORK/tamper/bin/"; rm -rf "$WORK/tamper/lib"
  cp "$REL/$ASSET.gz" "$WORK/asset.gz.orig"
  printf 'tampered' >> "$REL/$ASSET.gz"                      # size: refused first
  "$WORK/tamper/bin/tina-wasm-host" --install-compiler && exit 1 || true
  cp "$WORK/asset.gz.orig" "$REL/$ASSET.gz"
  printf '\0' | dd of="$REL/$ASSET.gz" bs=1 seek=1000 conv=notrunc 2>/dev/null   # same size: the digest
  "$WORK/tamper/bin/tina-wasm-host" --install-compiler && exit 1 || true
  [ "$(ls "$WORK/tamper/lib" 2>/dev/null | wc -l)" = 0 ] && echo "nothing installed after both refusals"
  cp "$WORK/asset.gz.orig" "$REL/$ASSET.gz"
  "$WORK/tamper/bin/tina-wasm-host" --install-compiler
}

case "$STEP" in
  addon) addon ;; digest) digest ;; host) host ;; serve) serve ;;
  install) install ;; verify) verify ;; tamper) tamper ;;
  all) addon; digest; host; serve; install; verify; tamper ;;
  *) echo "usage: $0 addon|digest|host|serve|install|verify|tamper|all" >&2; exit 2 ;;
esac
