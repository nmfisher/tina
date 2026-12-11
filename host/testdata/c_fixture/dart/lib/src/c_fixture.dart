/// The platform-independent half of the fixture binding.
library;

// The wasm backend is the default (dart2wasm has no dart:ffi); the native
// backend is selected wherever dart:ffi exists. `dart.library.io` cannot
// be used: dart:io is absent on wasm too, but the wasm backend must not be
// selected for a VM build that happens to lack dart:io.
import 'c_fixture_wasm.dart' if (dart.library.ffi) 'c_fixture_native.dart' as impl;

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
