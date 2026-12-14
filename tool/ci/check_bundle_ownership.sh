#!/bin/sh
# Exercise install.sh's owned_bundle() against a real extracted bundle.
# Usage: tool/ci/check_bundle_ownership.sh <install.sh> <bundle-dir>
# Exit 0 when the installer would accept the bundle, 1 when it would refuse.
# Used to prove the Dart 3.14 layout (lib/libdart<target>.so) is accepted.
set -e
script="$1"
bundle="$2"
[ -f "$script" ] && [ -d "$bundle" ] || {
  echo "usage: $0 <install.sh> <bundle-dir>" >&2; exit 2; }
# Extract just the function definitions; the script's main body must not run.
eval "$(sed -n '/^owned_bundle() {/,/^}/p' "$script")"
if owned_bundle "$bundle"; then
  echo "ACCEPT: $bundle"
  exit 0
fi
echo "REJECT: $bundle"
exit 1
