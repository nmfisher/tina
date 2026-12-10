#!/bin/sh
# Build the bundled prompt with Tina's standard plugin compiler and pinned WIT.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
runner=${1:?expected runner, Dart executable, wasm.dart checkout and output path}
dart=${2:?missing Dart executable}
wasm_home=${3:?missing wasm.dart checkout}
output=${4:?missing component output path}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' 0
src="$scratch/plugin"
mkdir -p "$src/bin" "$src/lib" "$src/wit"
cp "$ROOT/host/plugins/system_instruction/bin/main.dart" "$src/bin/"
cp "$ROOT/host/plugins/system_instruction/pubspec.yaml" "$src/"
cp "$ROOT/packages/plugins/tina_system_instruction/lib/instruction_text.dart" "$src/lib/"
cp "$ROOT/host/testdata/plugin_probe/plugin.wit" "$src/wit/"
# DART may be a Flutter launcher or a symlink to the SDK executable.
cat > "$scratch/sdk.dart" <<'DART'
import 'dart:io';
void main() => stdout.write(File(Platform.resolvedExecutable).parent.parent.path);
DART
sdk=$("$dart" "$scratch/sdk.dart")
"$runner" --internal-compile --dart-sdk "$sdk" --wasm-home "$wasm_home" \
  --source "$src" --output "$output" \
  --result "$scratch/result.json" --work-root "$scratch/work"
jq -e '.ok' "$scratch/result.json" >/dev/null || { cat "$scratch/result.json" >&2; exit 1; }
