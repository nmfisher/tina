/// The wasm entry point: two cases, run by the case runner's
/// `wasmdart:tests` protocol.
///
/// Case 0 calls the C fixture through the SAME `@Native` FFI declarations
/// the native reference test uses (dart2wasm lowers them to core imports
/// over the shared linear memory) and records the values the native
/// reference test asserts:
///
/// * `fixture.count('héllo')` → 5 code points, 6 bytes (the `é` is two
///   bytes in UTF-8);
/// * `fixture.fill(6)` → count 6, ratio 3.0, ok true;
/// * `fixture.fill(0)` → count 0, ratio 0.0, ok false.
///
/// Case 1 is the dart2wasm regression the SDK patch fixes: a
/// non-constant `WasmI32(value)` used to emit an invalid core module
/// (`local.get $preciseThis` where the struct reference was needed), which
/// PR 1 worked around with `WasmI32.fromInt`. The constructor is used here
/// on a value that comes back from C, so the module only validates with the
/// patched compiler.
///
/// The same public API (`package:c_fixture/c_fixture.dart`) the native
/// test uses; only the backend behind it differs.
///
/// `dart:_wasm` is imported deliberately: case 1 exercises the `WasmI32`
/// constructor, which is exactly the internal class the dart2wasm patch
/// fixes. The analyzer cannot see that; the ignore is for it alone.
// ignore_for_file: import_internal_library
library;

import 'package:c_fixture/c_fixture.dart';
import 'package:c_fixture/src/components/wasmdart_tests.dart' as tests;
import 'package:c_fixture/src/components/wasmdart_tests_fixture_app.dart'
    as root;

import 'dart:_wasm' as wasm;

void main() {
  root.fixtureAppComponent(_TestedModule.new);
}

final class _TestedModule implements tests.TestedModule {
  final root.FixtureAppImports _imports;

  _TestedModule(this._imports);

  @override
  int countTests() => 2;

  @override
  Future<void> invokeTest({required int number}) async {
    final collector = _imports.testsResultCollector;
    switch (number) {
      case 0:
        final count = fixture.count('héllo');
        final record = fixture.fill(6);
        final zero = fixture.fill(0);

        collector
          ..recordInt(e: count.codePoints)
          ..recordInt(e: count.byteLength)
          ..recordInt(e: record.count)
          ..recordDouble(e: record.ratio)
          ..recordBool(e: record.ok)
          ..recordInt(e: zero.count)
          ..recordDouble(e: zero.ratio)
          ..recordBool(e: zero.ok);
      case 1:
        // The value comes back from C, so the constructor's argument is a
        // runtime value: `const WasmI32(7)` is constant-folded and never
        // reaches the constructor body the bug miscompiled. The result is
        // dropped on purpose: a non-constant constructor still produces
        // the class struct where an unboxed `i32` is expected, so using
        // the value as a `WasmI32` (any instance member, even `identical`)
        // would unbox it and trap — a further change, see the PR 2
        // report. What this case proves is that the module is valid and
        // the constructor body runs to completion.
        final fromC = fixture.count('héllo').codePoints;
        wasm.WasmI32(fromC);
        collector.recordInt(e: fromC);
      default:
        throw StateError('only cases 0 and 1 exist, got $number');
    }
  }
}
