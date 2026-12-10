#!/bin/sh
# Build the two catalog-managed components with the release toolchain.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
runner=${1:?expected runner, Dart executable, wasm.dart checkout and output directory}
dart=${2:?missing Dart executable}
wasm_home=${3:?missing wasm.dart checkout}
output_dir=${4:?missing component output directory}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' 0
# DART may be a Flutter launcher or a symlink to the SDK executable.
cat > "$scratch/sdk.dart" <<'DART'
import 'dart:io';
void main() => stdout.write(File(Platform.resolvedExecutable).parent.parent.path);
DART
sdk=$("$dart" "$scratch/sdk.dart")
build_plugin() {
  name=$1
  shared_source=$2
  wit=$3
  shift 3
  src="$scratch/$name"
  mkdir -p "$src/bin" "$src/lib" "$src/wit"
  cp "$ROOT/host/plugins/$name/bin/main.dart" "$src/bin/"
  cp "$ROOT/host/plugins/$name/pubspec.yaml" "$src/"
  cp "$shared_source" "$src/lib/"
  cp "$wit" "$src/wit/plugin.wit"
  filename=$(printf '%s' "$name" | tr '_' '-')
  "$runner" --internal-compile --dart-sdk "$sdk" --wasm-home "$wasm_home" \
    --source "$src" --output "$output_dir/$filename.component.wasm" \
    --result "$scratch/result.json" --work-root "$scratch/work" "$@"
  jq -e '.ok' "$scratch/result.json" >/dev/null || { cat "$scratch/result.json" >&2; exit 1; }
}

build_plugin system_instruction \
  "$ROOT/packages/plugins/tina_system_instruction/lib/instruction_text.dart" \
  "$ROOT/host/testdata/plugin_probe/plugin.wit"

# The input-hook world adds one optional export. The standard world and its
# embedded bindings stay usable by previously authored plugins.
wit="$ROOT/host/plugins/grok_guard/wit/plugin.wit"
bindings="$scratch/input-bindings"
mkdir -p "$bindings"
(cd "$ROOT/packages/libraries/tina_wasm" && "$dart" run wasm_tools witgen \
  -i "$wit" -w plugin-component -o "$bindings/generated")
shasum -a 256 "$wit" | cut -d' ' -f1 > "$bindings/world.sha256"
build_plugin grok_guard "$ROOT/packages/plugins/tina_grok_guard/lib/input_policy.dart" \
  "$wit" --bindings-dir "$bindings"
