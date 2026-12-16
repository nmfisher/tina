#!/bin/sh
# Check a built bundle tarball against the layout its consumers rely on — on
# the tarball itself, before it is handed on.
#
# .github/workflows/dart-embedder.yml runs this in the build job, with the
# two dart2wasm paths its fixture job derives DART2WASM_SNAPSHOT and
# PLATFORM_DILL from (BUNDLE_DART2WASM_SNAPSHOT / BUNDLE_PLATFORM_DILL), so a
# bundle without either file at either path fails THERE. The first fixture
# run (49821120951, main) failed on two bundles that were fine: PLATFORM_DILL
# named the bundle's root, and the fixture job — two jobs later, after the
# ~7 GB SDK builds — was the first place that could say so.
# build_dart_embedder.sh runs it with the defaults (assemble_bundle.sh's
# layout) right after the tarball is written, so a local build fails the same
# way, before the sidecar exists.
#
# usage: check_bundle_layout.sh <tarball> <bundle-name> [<snapshot-rel> [<dill-rel>]]
#   <bundle-name>   the tarball's single top-level directory
#   <snapshot-rel>  dart2wasm_product.snapshot's path inside it
#   <dill-rel>      dart2wasm_standalone_platform.dill's path inside it
#                   (both default to assemble_bundle.sh's dart2wasm/ layout)
# Exit: 0 both present; 1 the layout is wrong (what is there is listed);
#       2 no tarball / no read permission.
set -eu
TARBALL="$1"
BUNDLE_NAME="$2"
SNAPSHOT_REL="${3:-dart2wasm/dart2wasm_product.snapshot}"
DILL_REL="${4:-dart2wasm/dart2wasm_standalone_platform.dill}"
[ -f "$TARBALL" ] || { echo "check_bundle_layout: no tarball at $TARBALL" >&2; exit 2; }
LISTING="$(tar -tzf "$TARBALL")" || { echo "check_bundle_layout: cannot list $TARBALL" >&2; exit 2; }

has() { printf '%s\n' "$LISTING" | awk -v e="$1" '$0 == e { found = 1 } END { exit !found }'; }

# Everything is under the one top-level directory: the fixture and publish
# jobs unpack beside other files.
STRAY="$(printf '%s\n' "$LISTING" | awk -v b="$BUNDLE_NAME" '$0 != b && $0 != b "/" && index($0, b "/") != 1')"
[ -z "$STRAY" ] || {
  echo "check_bundle_layout: $TARBALL has entries outside $BUNDLE_NAME/:" >&2
  printf '%s\n' "$STRAY" | sed 's/^/  /' >&2
  exit 1
}

MISSING=""
for rel in MANIFEST.txt SHA256SUMS lib/libdart_aot_embedder.a \
           lib/libdart_aot_embedder_third_party.a "$SNAPSHOT_REL" "$DILL_REL"; do
  has "$BUNDLE_NAME/$rel" || MISSING="${MISSING:+$MISSING
}$BUNDLE_NAME/$rel"
done
[ -z "$MISSING" ] || {
  echo "check_bundle_layout: $TARBALL lacks:" >&2
  printf '%s\n' "$MISSING" | sed 's/^/  /' >&2
  echo "  its dart2wasm files (.snapshot / .dill) are at:" >&2
  printf '%s\n' "$LISTING" | awk '/\.(snapshot|dill)$/ { print "    " $0 }' >&2
  exit 1
}
echo "=== bundle layout: $BUNDLE_NAME has $SNAPSHOT_REL and $DILL_REL, both archives, MANIFEST.txt and SHA256SUMS"
