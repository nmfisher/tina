#!/bin/sh
# Build the CLI AOT binary with a specific Dart SDK and run the --configure
# probe against it. Used to compare compiler versions against the same
# sources (the v0.10.29 release crash was a Dart 3.12.2-only miscompile).
#
# Usage: tool/ci/build_and_probe.sh <dart-binary> <output-dir>
# Example:
#   tool/ci/build_and_probe.sh /tmp/dart312/dart-sdk/bin/dart build/cli/aot-312
set -e
cd "$(dirname "$0")/../.."
DART="$1"
OUT="$2"
[ -x "$DART" ] || { echo "usage: $0 <dart-binary> <output-dir>" >&2; exit 2; }
echo "=== $("$DART" --version 2>&1)"
( cd apps/tina_cli && "$DART" build cli -t bin/tina.dart -o "../../$OUT" ) >/dev/null
python3 tool/ci/configure_probe.py "$OUT/bundle/bin/tina"
