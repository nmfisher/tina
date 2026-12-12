// The native reference backend: dart:ffi `@Native` externals over the
// shared library built by `hook/build.dart`, in the style the
// dart_notcurses bindings use (`@DefaultAsset` + generated-looking
// external declarations, no `DynamicLibrary.open`).
@DefaultAsset('package:c_fixture/src/c_fixture_native.dart')
library;

import 'dart:convert';
import 'dart:ffi';

import 'c_fixture.dart';

/// `struct fix_record` from fixture.h. The field order and types are the
/// ABI contract; `sizeof == 24` on x86-64 and on wasm32.
final class FixtureRecord extends Struct {
  @Int32()
  external int count;

  @Double()
  external double ratio;

  @Bool()
  external bool ok;
}

@Native<Pointer<Void> Function(Size)>()
external Pointer<Void> fix_malloc(int size);

@Native<Void Function(Pointer<Void>, Size)>()
external void fix_free(Pointer<Void> ptr, int size);

@Native<Int32 Function(Pointer<Char>, Pointer<Int32>)>()
external int fix_count(Pointer<Char> utf8, Pointer<Int32> outLen);

@Native<Int32 Function(Pointer<FixtureRecord>, Int32)>()
external int fix_fill(Pointer<FixtureRecord> out, int count);

/// The native backend: allocations come from the fixture library's
/// `fix_malloc`, exactly like the wasm backend's allocations come from
/// the same function in the wasm module.
final class NativeFixture implements CFixture {
  const NativeFixture();

  @override
  CountResult count(String input) {
    final bytes = utf8.encode(input);
    final size = bytes.length + 1;
    final text = fix_malloc(size).cast<Uint8>();
    // Byte-wise stores, not `text.asTypedList(size).setAll(0, bytes)`:
    // `asTypedList` is a typed-data view over linear memory, which
    // dart2wasm 3.14 does not implement (its typed data is WasmGC arrays).
    // The same file compiles for both backends this way; a
    // linear-memory-backed `asTypedList` (and with it package:ffi's
    // `toNativeUtf8`) is a surfaced remainder for PR 3.
    for (var i = 0; i < bytes.length; i++) {
      text[i] = bytes[i];
    }
    (text + size - 1).value = 0;

    final outLen = fix_malloc(sizeOf<Int32>()).cast<Int32>();
    outLen.value = 0;
    final codePoints = fix_count(text.cast<Char>(), outLen);
    final byteLength = outLen.value;

    fix_free(outLen.cast<Void>(), sizeOf<Int32>());
    fix_free(text.cast<Void>(), size);
    return CountResult(codePoints, byteLength);
  }

  @override
  RecordResult fill(int count) {
    final size = sizeOf<FixtureRecord>();
    final record = fix_malloc(size).cast<FixtureRecord>();
    record.ref.count = 0;
    record.ref.ratio = 0;
    record.ref.ok = false;
    final rc = fix_fill(record, count);
    if (rc != 0) {
      throw StateError('fix_fill returned $rc');
    }
    final result = RecordResult(record.ref.count, record.ref.ratio, record.ref.ok);
    fix_free(record.cast<Void>(), size);
    return result;
  }
}

const CFixture fixture = NativeFixture();
