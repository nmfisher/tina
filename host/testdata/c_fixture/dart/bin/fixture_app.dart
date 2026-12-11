/// The wasm entry point: one case, run by the case runner's
/// `wasmdart:tests` protocol. It calls the C fixture through the
/// `@pragma('wasm:import', 'fixture.*')` declarations and records the
/// values the native reference test asserts:
///
/// * `fixture.count('héllo')` → 5 code points, 6 bytes (the `é` is two
///   bytes in UTF-8);
/// * `fixture.fill(6)` → count 6, ratio 3.0, ok true;
/// * `fixture.fill(0)` → count 0, ratio 0.0, ok false.
///
/// The same public API (`package:c_fixture/c_fixture.dart`) the native
/// test uses; only the backend behind the conditional import differs.
library;

import 'package:c_fixture/c_fixture.dart';
import 'package:c_fixture/src/components/wasmdart_tests.dart' as tests;
import 'package:c_fixture/src/components/wasmdart_tests_fixture_app.dart'
    as root;

void main() {
  root.fixtureAppComponent(_TestedModule.new);
}

final class _TestedModule implements tests.TestedModule {
  final root.FixtureAppImports _imports;

  _TestedModule(this._imports);

  @override
  int countTests() => 1;

  @override
  Future<void> invokeTest({required int number}) async {
    if (number != 0) {
      throw StateError('only case 0 exists, got $number');
    }
    final count = fixture.count('héllo');
    final record = fixture.fill(6);
    final zero = fixture.fill(0);

    final collector = _imports.testsResultCollector;
    collector
      ..recordInt(e: count.codePoints)
      ..recordInt(e: count.byteLength)
      ..recordInt(e: record.count)
      ..recordDouble(e: record.ratio)
      ..recordBool(e: record.ok)
      ..recordInt(e: zero.count)
      ..recordDouble(e: zero.ratio)
      ..recordBool(e: zero.ok);
  }
}
