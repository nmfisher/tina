#!/usr/bin/env bash
# DEV-ONLY compile chain (human-driven local builds).
#
# This script runs the plugin package's build/link hooks (hooks_runner
# executes the guest's hook/*.dart), so it must NEVER be driven by the
# agent or the host on untrusted plugin sources: the trusted path is the
# host compile service (host/src/compile_service.rs), which runs the same
# pipeline (witgen -> dart2wasm -> wasm_tools componentize -> stamp-abi)
# as subprocesses with plugin input treated strictly as data — plugin
# hook code never executes. The host assembles the component IN-PROCESS
# (host/src/componentize.rs, a port of wasm_tools' componentizer); this
# dev script still uses the wasm.dart tooling end to end.
#
# The wasm authoring vertical slice compile chain: a Dart guest package in,
# a tina.embedder-abi-stamped component out.
#
#   usage: build_plugin.sh <plugin-dir> <output.component.wasm>
#
# Chain (all Dart, no cargo, no external wasm-tools binary):
#   1. materialize the plugin package in a FIXED scratch directory
#      (byte-reproducible output: dart2wasm embeds the entry point's
#      absolute path, so a random temp suffix would leak into the artifact)
#   2. dart pub get --offline (path overrides pin wasm_components/wasm_tools
#      to the wasm.dart checkout; hosted deps come from the local pub cache)
#   3. wasm_tools witgen   — wit_bindgen_dart bindings + linker ABI JSON
#   4. wasm_tools compile  — build hooks + dart compile wasm (3.14.0) +
#                            module transform + component assembly
#   5. wasm_tools stamp-abi — append the tina.embedder-abi custom section
#                            (little-endian u32 version) the host preflights
#
# Environment:
#   TINA_STABLE_DART_SDK   Dart 3.14.0 SDK for every compile step
#                          (default ~/stable-sdk/dart-sdk)
#   TINA_WASM_DART_HOME    wasm.dart checkout providing pkg/wasm_tools and
#                          pkg/wasm_components (default ~/wasm.dart)
#   TINA_PLUGIN_ENTRY      guest entry point, relative to the plugin dir
#                          (default bin/greet.dart)
#   TINA_PLUGIN_BUILD_WORK scratch directory (default /tmp/tina-plugin-build;
#                          wiped at the start, single-writer)
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 <plugin-dir> <output.component.wasm>" >&2
  exit 2
fi
plugin_dir=$(cd "$1" && pwd)
output_dir=$(mkdir -p "$(dirname "$2")" && cd "$(dirname "$2")" && pwd)
output="$output_dir/$(basename "$2")"

sdk=${TINA_STABLE_DART_SDK:-$HOME/stable-sdk/dart-sdk}
wasm_home=${TINA_WASM_DART_HOME:-$HOME/wasm.dart}
entry=${TINA_PLUGIN_ENTRY:-bin/greet.dart}

if [[ ! -x "$sdk/bin/dart" || ! -x "$sdk/bin/dartaotruntime" ]]; then
  echo "pinned Dart SDK not found at $sdk (set TINA_STABLE_DART_SDK)" >&2
  exit 1
fi
sdk_version=$("$sdk/bin/dart" --version 2>&1)
if [[ "$sdk_version" != *"3.14.0"* ]]; then
  echo "wrong Dart SDK: $sdk_version (tina pins 3.14.0)" >&2
  exit 1
fi
if [[ ! -f "$wasm_home/pkg/wasm_tools/bin/wasm_tools.dart" ]]; then
  echo "wasm.dart checkout missing pkg/wasm_tools (set TINA_WASM_DART_HOME)" >&2
  exit 1
fi
if [[ -d "$wasm_home/pkg/wasm_tools/lib/src/wit_gen/precompiled" ]]; then
  precompiled=yes
else
  precompiled=no
fi
if [[ ! -f "$wasm_home/pkg/wasm_tools/assets/runtime_helpers.wasm" ]]; then
  echo "runtime_helpers.wasm missing under $wasm_home/pkg/wasm_tools/assets" >&2
  exit 1
fi
if [[ ! -f "$plugin_dir/pubspec.yaml" || ! -f "$plugin_dir/hook/link.dart" ]]; then
  echo "plugin dir must carry pubspec.yaml and hook/link.dart: $plugin_dir" >&2
  exit 1
fi

work=${TINA_PLUGIN_BUILD_WORK:-/tmp/tina-plugin-build}
rm -rf "$work"
mkdir -p "$work/package/lib/src/generated"
cp -R "$plugin_dir"/. "$work/package/"
cat > "$work/package/pubspec_overrides.yaml" <<EOF
# Written by build_plugin.sh: pin the tool packages to the wasm.dart
# checkout this slice builds against.
dependency_overrides:
  wasm_components:
    path: $wasm_home/pkg/wasm_components
  wasm_tools:
    path: $wasm_home/pkg/wasm_tools
EOF

export PATH="$sdk/bin:$PATH"
tool="$wasm_home/pkg/wasm_tools/bin/wasm_tools.dart"
step() {
  local name=$1
  shift
  local started ended
  started=$(date +%s%N)
  "$@"
  ended=$(date +%s%N)
  printf '%s: %d ms\n' "$name" "$(( (ended - started) / 1000000 ))"
}

cd "$work/package"
echo "precompiled bindgen assets: $precompiled"
step "pub get" dart pub get --offline
if [[ "$precompiled" == yes ]]; then
  # The precompiled-bindgen branch serves wit_bindgen_dart through native
  # assets. The checkout's own manifest may point into a cleaned dartdev
  # temp dir, so write a fresh one mapping the asset id to the real .so.
  case "$(uname -m)" in
    aarch64|arm64) abi_key=linux_arm64 ;;
    *) abi_key=linux_x64 ;;
  esac
  precompiled_so=$(ls "$wasm_home"/pkg/wasm_tools/lib/src/wit_gen/precompiled/libwit_bindgen_dart.*.so 2>/dev/null | head -1)
  if [[ -z "$precompiled_so" ]]; then
    echo "no precompiled libwit_bindgen_dart under $wasm_home/pkg/wasm_tools/lib/src/wit_gen/precompiled" >&2
    exit 1
  fi
  cat > .dart_tool/native_assets.yaml <<EOF
# Native assets mapping for host OS in JIT mode.
# Written by build_plugin.sh: the precompiled bindgen library.
{
  "format-version": [
    1,
    0,
    0
  ],
  "native-assets": {
    "$abi_key": {
      "package:wasm_tools/src/wit_gen/native.dart": [
        "absolute",
        "$precompiled_so"
      ]
    }
  }
}
EOF
fi
world=plugin-component
if [[ -f wit/world ]]; then
  world=$(<wit/world)
fi
step "witgen" dart --packages=.dart_tool/package_config.json run "$tool" \
  witgen --input wit/plugin.wit --output generated --world "$world"
cp generated/*.dart lib/src/generated/
step "compile" dart --packages=.dart_tool/package_config.json run "$tool" \
  compile --output "$work/plugin.component.wasm" --hooks-include-dev-dependencies \
  "$entry"
step "stamp-abi" dart --packages=.dart_tool/package_config.json run "$tool" \
  stamp-abi "$work/plugin.component.wasm" --output "$output"

printf 'component: %s\nsha256: ' "$output"
sha256sum "$output" | cut -d' ' -f1
