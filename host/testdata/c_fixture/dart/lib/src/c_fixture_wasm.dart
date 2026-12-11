// The wasm backend: explicit `wasm:import` declarations that lower to core
// imports named `fixture.<symbol>`. The packaging tool wires them to the C
// module's exports; nothing here knows how the linking happens.
//
// Reads and writes in the C module's linear memory go through
// `package:wasm_components`'s `memory` — the runtime helpers' memory, the
// same instance the C module is instantiated with, so a pointer returned
// by `fix_malloc` is valid on this side.
// ignore_for_file: import_internal_library

import 'dart:convert';

import 'package:wasm_components/wasm_components.dart' as cm;
import 'dart:_wasm' as wasm;

import 'c_fixture.dart';

@pragma('wasm:import', 'fixture.fix_malloc')
external wasm.WasmI32 _fixMalloc(wasm.WasmI32 size);

@pragma('wasm:import', 'fixture.fix_free')
external wasm.WasmVoid _fixFree(wasm.WasmI32 ptr, wasm.WasmI32 size);

@pragma('wasm:import', 'fixture.fix_count')
external wasm.WasmI32 _fixCount(wasm.WasmI32 utf8, wasm.WasmI32 outLen);

@pragma('wasm:import', 'fixture.fix_fill')
external wasm.WasmI32 _fixFill(wasm.WasmI32 out, wasm.WasmI32 count);

/// `sizeof(fix_record)`: int32 at 0, double at 8, bool at 16.
const int _recordSize = 24;
const int _countOffset = 0;
const int _ratioOffset = 8;
const int _okOffset = 16;

/// The wasm backend. Same public contract as [NativeFixture]; the
/// allocations and the struct are in the shared linear memory.
final class WasmFixture implements CFixture {
  const WasmFixture();

  @override
  CountResult count(String input) {
    final bytes = utf8.encode(input);
    final size = bytes.length + 1;
    final text = _fixMalloc(wasm.WasmI32.fromInt(size)).toIntUnsigned();
    for (var i = 0; i < bytes.length; i++) {
      cm.memory.storeInt8(text + i, wasm.WasmI32.fromInt(bytes[i]));
    }
    cm.memory.storeInt8(text + bytes.length, const wasm.WasmI32(0));

    final outLen = _fixMalloc(const wasm.WasmI32(4)).toIntUnsigned();
    cm.memory.storeInt32(outLen, const wasm.WasmI32(0));
    final codePoints = _fixCount(
      wasm.WasmI32.fromInt(text),
      wasm.WasmI32.fromInt(outLen),
    ).toIntSigned();
    final byteLength = cm.memory.loadUint32(outLen).toIntUnsigned();

    _fixFree(wasm.WasmI32.fromInt(outLen), const wasm.WasmI32(4));
    _fixFree(wasm.WasmI32.fromInt(text), wasm.WasmI32.fromInt(size));
    return CountResult(codePoints, byteLength);
  }

  @override
  RecordResult fill(int count) {
    final record = _fixMalloc(const wasm.WasmI32(_recordSize)).toIntUnsigned();
    for (var i = 0; i < _recordSize; i++) {
      cm.memory.storeInt8(record + i, const wasm.WasmI32(0));
    }
    final rc = _fixFill(
      wasm.WasmI32.fromInt(record),
      wasm.WasmI32.fromInt(count),
    ).toIntSigned();
    if (rc != 0) {
      throw StateError('fix_fill returned $rc');
    }
    final result = RecordResult(
      cm.memory.loadInt32(record + _countOffset).toIntSigned(),
      cm.memory.loadFloat64(record + _ratioOffset).toDouble(),
      cm.memory.loadUint8(record + _okOffset).toIntUnsigned() != 0,
    );
    _fixFree(wasm.WasmI32.fromInt(record), const wasm.WasmI32(_recordSize));
    return result;
  }
}

const CFixture fixture = WasmFixture();
