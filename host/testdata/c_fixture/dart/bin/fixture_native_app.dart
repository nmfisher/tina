/// The native AOT entry point: the same eight values the wasm case
/// records, emitted in the same `wasmdart:tests` result-collector shape
/// (one JSON object per line) so `tool/wasm_test.sh` can compare the two
/// backends' outputs with one checker.
///
/// Built with `dart compile exe` (the package's build hook compiles
/// `fixture.c` into the code asset the `@Native` externals resolve
/// through), so the native numbers come from an AOT binary and the
/// library's own allocator — the reference the wasm run must match.
library;

import 'dart:convert';
import 'dart:io';

import 'package:c_fixture/c_fixture.dart';

void main() {
  final count = fixture.count('héllo');
  final record = fixture.fill(6);
  final zero = fixture.fill(0);

  void emit(Object value) => stdout.writeln(jsonEncode(value));

  emit({'type': 'start', 'test': 0});
  emit({'type': 'int', 'value': count.codePoints});
  emit({'type': 'int', 'value': count.byteLength});
  emit({'type': 'int', 'value': record.count});
  emit({'type': 'double', 'value': record.ratio});
  emit({'type': 'bool', 'value': record.ok});
  emit({'type': 'int', 'value': zero.count});
  emit({'type': 'double', 'value': zero.ratio});
  emit({'type': 'bool', 'value': zero.ok});
  emit({'type': 'end', 'test': 0});
}
