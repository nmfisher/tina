/// The platform-independent half of the fixture binding.
///
/// There is one backend for every platform: `c_fixture_native.dart`, the
/// `@Native` FFI declarations over `dart:ffi`. On a native build they
/// resolve through the `@DefaultAsset` code asset; under dart2wasm (built
/// with `--enable-experimental-ffi`) the same declarations lower to core
/// imports named `<asset id>.<symbol>`, and `Pointer<T>` is a wasm32
/// address in the shared linear memory. The patched dart2wasm
/// (`host/toolchain/dart_embedder/patches/dart-sdk-3.14.0-dart2wasm-ffi.patch`)
/// is what makes the second half true: it resolves an import module whose
/// asset id contains dots, and fixes the `WasmI32` constructor.
library;

import 'c_fixture_native.dart' as impl;

/// What `fix_count` returns: the number of code points it counted, and
/// the byte length it wrote through its `size_t *` out-parameter.
final class CountResult {
  final int codePoints;
  final int byteLength;

  const CountResult(this.codePoints, this.byteLength);

  @override
  bool operator ==(Object other) =>
      other is CountResult &&
      other.codePoints == codePoints &&
      other.byteLength == byteLength;

  @override
  int get hashCode => Object.hash(codePoints, byteLength);

  @override
  String toString() =>
      'CountResult(codePoints: $codePoints, byteLength: $byteLength)';
}

/// What `fix_fill` wrote into the caller-allocated struct.
final class RecordResult {
  final int count;
  final double ratio;
  final bool ok;

  const RecordResult(this.count, this.ratio, this.ok);

  @override
  bool operator ==(Object other) =>
      other is RecordResult &&
      other.count == count &&
      other.ratio == ratio &&
      other.ok == ok;

  @override
  int get hashCode => Object.hash(count, ratio, ok);

  @override
  String toString() => 'RecordResult(count: $count, ratio: $ratio, ok: $ok)';
}

/// The fixture's C ABI, as two synchronous calls with plain Dart values.
abstract interface class CFixture {
  /// Allocates the UTF-8 bytes of [utf8] (plus a NUL) in the fixture's
  /// linear memory, calls `fix_count`, reads the byte count back, and
  /// frees both allocations.
  CountResult count(String utf8);

  /// Allocates a zeroed `fix_record` in the fixture's linear memory,
  /// calls `fix_fill`, reads the three fields back, and frees it.
  RecordResult fill(int count);
}

/// The fixture binding for the current platform.
const CFixture fixture = impl.fixture;
