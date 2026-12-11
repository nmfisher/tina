import "dart:ffi";
import "package:ffi/ffi.dart";

import 'package:c_fixture/c_fixture.dart';
import 'package:c_fixture/src/c_fixture_native.dart' as native;
import 'package:test/test.dart';

/// The native reference test. The wasm run must produce the same values
/// from the same public API (`fixture.count`, `fixture.fill`); the layout
/// assertions below pin the offsets the wasm backend reads at.
void main() {
  test('passes a UTF-8 string into C and reads the byte count back', () {
    // 5 code points, 6 bytes: the é is two bytes in UTF-8.
    expect(fixture.count('héllo'), const CountResult(5, 6));
    expect(fixture.count('hello'), const CountResult(5, 5));
    expect(fixture.count(''), const CountResult(0, 0));
  });

  test('reads mixed-type fields out of a caller-allocated struct', () {
    expect(fixture.fill(6), const RecordResult(6, 3.0, true));
    expect(fixture.fill(0), const RecordResult(0, 0.0, false));
    expect(fixture.fill(-4), const RecordResult(-4, -2.0, false));
  });

  test('the struct layout is the one the wasm backend reads', () {
    expect(sizeOf<native.FixtureRecord>(), 24);
    expect(sizeOf<Size>(), 8); // native size_t; wasm32's is 4

    // Pin the field offsets through the C ABI: write each field and look
    // at the bytes in the shared buffer.
    final pointer = calloc<native.FixtureRecord>();
    addTearDown(() => calloc.free(pointer));
    final bytes = pointer.cast<Uint8>().asTypedList(sizeOf<native.FixtureRecord>());
    pointer.ref.count = 0x01020304;
    expect(bytes.sublist(0, 4), [0x04, 0x03, 0x02, 0x01]);
    pointer.ref.ratio = 1.0;
    expect(bytes.sublist(8, 16), [0, 0, 0, 0, 0, 0, 0xf0, 0x3f]);
    pointer.ref.ok = true;
    expect(bytes[16], 1);
  });
}
