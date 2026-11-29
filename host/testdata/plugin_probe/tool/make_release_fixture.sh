#!/usr/bin/env bash
# Derive the release-plugin fixtures from a checked-in probe component by
# WAT surgery, the same provenance approach as make_admission_fixtures.py:
# wasm-tools print -> insert a release-plugin core module + canon lift +
# interface export -> wasm-tools parse -> validate. The Dart guest source
# does not know the member; a dedicated core module supplies it (a no-op
# for the positive fixture, `unreachable` for the trapping one), which is
# exactly what the host-side lifecycle needs to prove: export resolution,
# exactly-once invocation, and a forced drop when the callback traps.
#
# The tina.embedder-abi custom section survives the WAT roundtrip; the
# stamp_abi.py checker (and the host's verify_embedder_abi at load) rejects
# any result without it.
set -euo pipefail
base=${1:?base component (stateful_proof.component.wasm)}
mode=${2:?ok|trap}
out=${3:?output component}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

wasm-tools print "$base" > "$work/base.wat"
python3 - "$work/base.wat" "$mode" <<'PY'
import sys
path, mode = sys.argv[1:3]
text = open(path).read()
marker = '  (instance (;6;)\n'
assert text.count(marker) == 1, 'plugin instance marker not unique'
body = 'unreachable' if mode == 'trap' else 'nop'
insert = f'''  (core module $release_module
    (func (export "release_plugin") {body})
  )
  (core instance $release_instance (instantiate $release_module))
  (alias core export $release_instance "release_plugin" (core func $release_core))
  (func $release_plugin_func (canon lift (core func $release_core)))
'''
export_marker = '    (export "run" (func 5))\n'
assert text.count(export_marker) == 1, 'run export marker not unique'
replacement = export_marker + '    (export "release-plugin" (func $release_plugin_func))\n'
text = text.replace(export_marker, replacement)
open(path, 'w').write(text.replace(marker, insert + marker))
PY

wasm-tools parse "$work/base.wat" -o "$work/component.wasm"
wasm-tools validate "$work/component.wasm"
cp "$work/component.wasm" "$out"
echo "built $out"
