// ignore_for_file: type=warning
import r'package:wasm_components/wasm_components.dart' as i0;

import r'wasmdart_tests.dart' as i1;

// ignore: import_internal_library
import r'dart:_wasm' as i2;

import r'tina_http.dart' as i3;

import r'dart:typed_data' as i4;

import r'tina_plugin_host.dart' as i5;
import r'tina_plugin_admin.dart' as i6;
import r'tina_component_runtime.dart' as i7;
import r'tina_policy.dart' as i8;
import r'tina_process.dart' as i9;
import r'wasi_cli.dart' as i10;
import r'wasi_clocks.dart' as i11;
import r'wasi_filesystem.dart' as i12;
import r'wasi_sockets.dart' as i13;
import r'wasi_random.dart' as i14;

import r'package:meta/meta.dart' as i15;

@pragma("wasm:import", r"component._import0")
external i2.WasmVoid _import0(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import1")
external i2.WasmVoid _import1(i2.WasmF64 p0);
@pragma("wasm:import", r"component._import2")
external i2.WasmVoid _import2(i2.WasmI64 p0);
@pragma("wasm:import", r"component._import3")
external i2.WasmVoid _import3(i2.WasmI32 p0);

final class _Imported$30 implements i1.ResultCollector {
  const _Imported$30();
  @override
  void recordString({required String e}) {
    final tmp0 = i0.AllocatedString.allocateUtf16(e);
    _import0(tmp0.ptr, tmp0.packedLength);
    tmp0.free();
  }

  @override
  void recordDouble({required double e}) {
    _import1(i2.WasmF64.fromDouble(e));
  }

  @override
  void recordInt({required int e}) {
    _import2(i2.WasmI64.fromInt(e));
  }

  @override
  void recordBool({required bool e}) {
    _import3(i2.WasmI32.fromBool(e));
  }
}

final class _Imported$1 implements i3.Types {
  const _Imported$1();
}

@pragma('wasm:import', 'component.stream15.new')
external i2.WasmI64 _streamNew15();
@pragma('wasm:import', 'component.stream15.read')
external i2.WasmI32 _streamRead15(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream15.write')
external i2.WasmI32 _streamWrite15(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream15.drop-readable')
external i2.WasmVoid _streamDropReadable15(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream15.drop-writable')
external i2.WasmVoid _streamDropWritable15(i2.WasmI32 stream);

final class _Vtable15 implements i0.StreamVtable<i4.Uint8List> {
  const _Vtable15();

  @override
  int get elementSize => 1;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(1), (size * 1).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 1).toWasmI32(),
      const i2.WasmI32(1),
    );
  }

  @override
  void writeToBuffer(int address, i4.Uint8List elements) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      i0.memory.storeInt8(
        wasmAddress.toIntUnsigned(),
        i2.WasmI32.uint8FromInt(element),
        offset: 0,
      );
    }
  }

  @override
  i4.Uint8List readFromBuffer(int address, int count) {
    final typedList = i4.Uint8List(count);
    for (var i = 0; i < count; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 1);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);

      typedList[i] = tmp0.toIntUnsigned();
    }
    return typedList;
  }

  @override
  int newStream() => _streamNew15().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable15(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable15(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead15(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite15(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma('wasm:import', 'component.future17.new')
external i2.WasmI64 _futureNew17();
@pragma('wasm:import', 'component.future17.write')
external i2.WasmI32 _futureWrite17(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future17.read')
external i2.WasmI32 _futureRead17(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future17.drop-readable')
external i2.WasmVoid _futureDropReadable17(i2.WasmI32 future);
@pragma('wasm:import', 'component.future17.drop-writable')
external i2.WasmVoid _futureDropWritable17(i2.WasmI32 future);

final class _Vtable17
    implements i0.FutureVtable<i0.Result<void, i3.TypesError>> {
  const _Vtable17();

  @override
  int newFuture() => _futureNew17().toInt();

  @override
  int read(int future, int buffer) {
    return _futureRead17(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  int write(int future, int buffer) {
    return _futureWrite17(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  void dropRead(int future) {
    _futureDropReadable17(i2.WasmI32.fromInt(future));
  }

  @override
  void dropWrite(int future) {
    _futureDropWritable17(i2.WasmI32.fromInt(future));
  }

  @override
  int allocateBuffer() {
    return i0
        .mallocAligned(const i2.WasmI32(4), const i2.WasmI32(16))
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, {required bool containsValue}) {
    if (containsValue) {
      final ptr = i2.WasmI32.fromInt(address);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);
      switch (tmp0) {
        case 0:
          break;
        case 1:
          final tmp1 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 4);
          switch (tmp1) {
            case 0:
              final tmp2 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 8);
              final tmp3 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 12);
              i0.AllocatedString(tmp2, tmp3).free();
              break;
          }
          break;
      }
    }
    i0.dartFree(address.toWasmI32(), const i2.WasmI32(16), const i2.WasmI32(4));
  }

  @override
  void store(int address, i0.Result<void, i3.TypesError> value) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    switch (value) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        switch (value) {
          case i3.TypesErrorMessage(payload: final value):
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(0),
              offset: 4,
            );
            final tmp0 = i0.AllocatedString.allocateUtf16(value);
            i0.memory.storeInt32(
              wasmAddress.toIntUnsigned(),
              tmp0.packedLength,
              offset: 12,
            );
            i0.memory.storeInt32(
              wasmAddress.toIntUnsigned(),
              tmp0.ptr,
              offset: 8,
            );
        }
    }
  }

  @override
  i0.Result<void, i3.TypesError> load(int address) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    final tmp0 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 0);
    final i0.Result<void, i3.TypesError> tmp5;
    if (tmp0.toBool()) {
      final tmp1 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 4);
      final i3.TypesError tmp4;
      switch (tmp1.toIntUnsigned()) {
        case 0:
          final tmp2 = i0.memory.loadInt32(
            wasmAddress.toIntUnsigned(),
            offset: 8,
          );
          final tmp3 = i0.memory.loadInt32(
            wasmAddress.toIntUnsigned(),
            offset: 12,
          );

          tmp4 = i3.TypesErrorMessage(i0.AllocatedString.read(tmp2, tmp3));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp5 = .error(tmp4);
    } else {
      tmp5 = .ok(null);
    }

    return tmp5;
  }
}

@pragma("wasm:import", r"component._import14")
external i2.WasmI32 _import14(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import15")
external i2.WasmI32 _import15(i2.WasmI64 p0, i2.WasmI32 p1, i2.WasmI32 p2);

final class _Imported$2 implements i3.Client {
  const _Imported$2();
  @override
  Future<i0.Result<i3.TypesOutcome, i3.TypesError>> send({
    required ({
      String method,
      String url,
      List<(String, String)> headers,
      i0.Option<List<int>> body,
    })
    req,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
    final tmp1 = i0.AllocatedString.allocateUtf16(req.method);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(req.url);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 12,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp2.ptr,
      offset: 8,
    );

    final tmp5 = i2.WasmI32.fromInt(16 * req.headers.length);
    final tmp6 = i0.mallocAligned(const i2.WasmI32(4), tmp5);
    var tmp7 = tmp6;
    for (final element in req.headers) {
      final elementPtr = tmp7;
      final tmp3 = i0.AllocatedString.allocateUtf16(element.$1);
      i0.memory.storeInt32(
        elementPtr.toIntUnsigned(),
        tmp3.packedLength,
        offset: 4,
      );
      i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp3.ptr, offset: 0);
      final tmp4 = i0.AllocatedString.allocateUtf16(element.$2);
      i0.memory.storeInt32(
        elementPtr.toIntUnsigned(),
        tmp4.packedLength,
        offset: 12,
      );
      i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp4.ptr, offset: 8);

      tmp7 += const i2.WasmI32(16);
    }

    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(req.headers.length),
      offset: 20,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp6,
      offset: 16,
    );
    final tmp11 = req.body;
    if (tmp11.hasValue) {
      final value = tmp11.requireValue();
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(1),
        offset: 24,
      );

      final tmp8 = i2.WasmI32.fromInt(1 * value.length);
      final tmp9 = i0.mallocAligned(const i2.WasmI32(1), tmp8);
      var tmp10 = tmp9;
      for (final element in value) {
        final elementPtr = tmp10;
        i0.memory.storeInt8(
          elementPtr.toIntUnsigned(),
          i2.WasmI32.uint8FromInt(element),
          offset: 0,
        );

        tmp10 += const i2.WasmI32(1);
      }

      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        i2.WasmI32.fromInt(value.length),
        offset: 32,
      );
      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        tmp9,
        offset: 28,
      );
    } else {
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(0),
        offset: 24,
      );
    }
    var tmp12 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(40));
    await i0.createSubtask(_import14(tmp0, tmp12)).completion;
    final tmp13 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 0);
    final i0.Result<i3.TypesOutcome, i3.TypesError> tmp44;
    if (tmp13.toBool()) {
      final tmp40 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 8);
      final i3.TypesError tmp43;
      switch (tmp40.toIntUnsigned()) {
        case 0:
          final tmp41 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 12);
          final tmp42 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 16);

          tmp43 = i3.TypesErrorMessage(i0.AllocatedString.read(tmp41, tmp42));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp44 = .error(tmp43);
    } else {
      final tmp14 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 8);
      final i3.TypesOutcome tmp39;
      switch (tmp14.toIntUnsigned()) {
        case 0:
          final tmp15 = i0.memory.loadUint16(tmp12.toIntUnsigned(), offset: 16);
          final tmp16 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 20);
          final tmp17 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 24);

          final tmp24 = tmp16.toIntUnsigned();
          final tmp23 = List.generate(tmp17.toIntUnsigned(), growable: false, (
            i,
          ) {
            final elementPtr = i2.WasmI32.fromInt(tmp24 + i * 16);
            final tmp18 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 0,
            );
            final tmp19 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 4,
            );
            final tmp20 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 8,
            );
            final tmp21 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 12,
            );
            final tmp22 = (
              i0.AllocatedString.read(tmp18, tmp19),
              i0.AllocatedString.read(tmp20, tmp21),
            );

            return tmp22;
          });

          final tmp25 = (status: tmp15.toIntUnsigned(), headers: tmp23);
          final tmp26 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 28);
          final tmp27 = i0.ReadableStream(
            tmp26.toIntUnsigned(),
            const _Vtable15(),
          );
          final tmp28 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 32);
          final tmp29 = i0.readFuture(const _Vtable17(), tmp28.toIntUnsigned());
          final tmp30 = (head: tmp25, body: tmp27, delivered: tmp29);

          tmp39 = i3.TypesOutcomeSent(tmp30);
        case 1:
          final tmp31 = i0.memory.loadInt64(tmp12.toIntUnsigned(), offset: 16);
          final tmp32 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 24);
          final tmp33 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 28);
          final tmp34 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 32);
          final tmp35 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 36);
          final tmp36 = (
            id: tmp31.toInt(),
            url: i0.AllocatedString.read(tmp32, tmp33),
            reason: i0.AllocatedString.read(tmp34, tmp35),
          );

          tmp39 = i3.TypesOutcomeApproval(tmp36);
        case 2:
          final tmp37 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 16);
          final tmp38 = i0.memory.loadInt32(tmp12.toIntUnsigned(), offset: 20);

          tmp39 = i3.TypesOutcomeDenied(i0.AllocatedString.read(tmp37, tmp38));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp44 = .ok(tmp39);
    }

    i0.dartFree(tmp0, const i2.WasmI32(36), const i2.WasmI32(4));
    i0.dartFree(tmp12, const i2.WasmI32(40), const i2.WasmI32(8));
    return tmp44;
  }

  @override
  Future<i0.Result<i3.TypesOutcome, i3.TypesError>> respond({
    required int approval,
    required bool allow,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(40));
    await i0
        .createSubtask(
          _import15(
            i2.WasmI64.fromInt(approval),
            i2.WasmI32.fromBool(allow),
            tmp0,
          ),
        )
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i3.TypesOutcome, i3.TypesError> tmp32;
    if (tmp1.toBool()) {
      final tmp28 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i3.TypesError tmp31;
      switch (tmp28.toIntUnsigned()) {
        case 0:
          final tmp29 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
          final tmp30 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

          tmp31 = i3.TypesErrorMessage(i0.AllocatedString.read(tmp29, tmp30));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp32 = .error(tmp31);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i3.TypesOutcome tmp27;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);
          final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 24);

          final tmp12 = tmp4.toIntUnsigned();
          final tmp11 = List.generate(tmp5.toIntUnsigned(), growable: false, (
            i,
          ) {
            final elementPtr = i2.WasmI32.fromInt(tmp12 + i * 16);
            final tmp6 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 0,
            );
            final tmp7 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 4,
            );
            final tmp8 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 8,
            );
            final tmp9 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 12,
            );
            final tmp10 = (
              i0.AllocatedString.read(tmp6, tmp7),
              i0.AllocatedString.read(tmp8, tmp9),
            );

            return tmp10;
          });

          final tmp13 = (status: tmp3.toIntUnsigned(), headers: tmp11);
          final tmp14 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 28);
          final tmp15 = i0.ReadableStream(
            tmp14.toIntUnsigned(),
            const _Vtable15(),
          );
          final tmp16 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp17 = i0.readFuture(const _Vtable17(), tmp16.toIntUnsigned());
          final tmp18 = (head: tmp13, body: tmp15, delivered: tmp17);

          tmp27 = i3.TypesOutcomeSent(tmp18);
        case 1:
          final tmp19 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 16);
          final tmp20 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 24);
          final tmp21 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 28);
          final tmp22 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp23 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 36);
          final tmp24 = (
            id: tmp19.toInt(),
            url: i0.AllocatedString.read(tmp20, tmp21),
            reason: i0.AllocatedString.read(tmp22, tmp23),
          );

          tmp27 = i3.TypesOutcomeApproval(tmp24);
        case 2:
          final tmp25 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
          final tmp26 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

          tmp27 = i3.TypesOutcomeDenied(i0.AllocatedString.read(tmp25, tmp26));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp32 = .ok(tmp27);
    }

    i0.dartFree(tmp0, const i2.WasmI32(40), const i2.WasmI32(8));
    return tmp32;
  }
}

@pragma("wasm:import", r"component._import16")
external i2.WasmVoid _import16(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import17")
external i2.WasmI32 _import17(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import18")
external i2.WasmVoid _import18(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);

final class _Imported$4 implements i5.Session {
  const _Imported$4();
  @override
  i0.Result<String, i5.SessionError> open() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    _import16(tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<String, i5.SessionError> tmp6;
    if (tmp1.toBool()) {
      final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i5.SessionError tmp5;
      switch (tmp4.toIntUnsigned()) {
        case 0:
          tmp5 = i5.SessionErrorDenied();
        case 1:
          tmp5 = i5.SessionErrorUnavailable();
        case 2:
          tmp5 = i5.SessionErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp6 = .error(tmp5);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

      tmp6 = .ok(i0.AllocatedString.read(tmp2, tmp3));
    }

    i0.dartFree(tmp0, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp6;
  }

  @override
  Future<i0.Result<String, i5.SessionError>> onPrompt({
    required String lease,
    required String sessionId,
    required String model,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(24));
    final tmp1 = i0.AllocatedString.allocateUtf16(lease);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(sessionId);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );
    final tmp3 = i0.AllocatedString.allocateUtf16(model);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp3.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp3.ptr,
      offset: 0,
    );
    var tmp4 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0.createSubtask(_import17(tmp0, tmp4)).completion;
    final tmp5 = i0.memory.loadUint8(tmp4.toIntUnsigned(), offset: 0);
    final i0.Result<String, i5.SessionError> tmp10;
    if (tmp5.toBool()) {
      final tmp8 = i0.memory.loadUint8(tmp4.toIntUnsigned(), offset: 4);
      final i5.SessionError tmp9;
      switch (tmp8.toIntUnsigned()) {
        case 0:
          tmp9 = i5.SessionErrorDenied();
        case 1:
          tmp9 = i5.SessionErrorUnavailable();
        case 2:
          tmp9 = i5.SessionErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp6 = i0.memory.loadInt32(tmp4.toIntUnsigned(), offset: 4);
      final tmp7 = i0.memory.loadInt32(tmp4.toIntUnsigned(), offset: 8);

      tmp10 = .ok(i0.AllocatedString.read(tmp6, tmp7));
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(4));
    i0.dartFree(tmp4, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  i0.Result<void, i5.SessionError> close({required String lease}) {
    final tmp0 = i0.AllocatedString.allocateUtf16(lease);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2));
    _import18(tmp0.ptr, tmp0.packedLength, tmp1);
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i5.SessionError> tmp5;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 1);
      final i5.SessionError tmp4;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp4 = i5.SessionErrorDenied();
        case 1:
          tmp4 = i5.SessionErrorUnavailable();
        case 2:
          tmp4 = i5.SessionErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp5 = .error(tmp4);
    } else {
      tmp5 = .ok(null);
    }

    tmp0.free();
    i0.dartFree(tmp1, const i2.WasmI32(2), const i2.WasmI32(1));
    return tmp5;
  }
}

@pragma("wasm:import", r"component._import19")
external i2.WasmI32 _import19(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import20")
external i2.WasmI32 _import20(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import21")
external i2.WasmI32 _import21(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import22")
external i2.WasmI32 _import22(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import23")
external i2.WasmI32 _import23(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import24")
external i2.WasmI32 _import24(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import25")
external i2.WasmI32 _import25(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import26")
external i2.WasmI32 _import26(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
);
@pragma("wasm:import", r"component._import27")
external i2.WasmI32 _import27(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import28")
external i2.WasmI32 _import28(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import29")
external i2.WasmVoid _import29(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import30")
external i2.WasmI32 _import30(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import31")
external i2.WasmI32 _import31(i2.WasmI32 p0);

final class _Imported$3 implements i6.Registry {
  const _Imported$3();
  @override
  Future<i0.Result<({String artifact, String sha256}), i6.RegistryError>>
  compile({required String sourceDir}) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(sourceDir);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import19(tmp0.ptr, tmp0.packedLength, tmp1))
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<({String artifact, String sha256}), i6.RegistryError> tmp10;
    if (tmp2.toBool()) {
      final tmp8 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i6.RegistryError tmp9;
      switch (tmp8.toIntUnsigned()) {
        case 0:
          tmp9 = i6.RegistryErrorDenied();
        case 1:
          tmp9 = i6.RegistryErrorUnavailable();
        case 2:
          tmp9 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp3 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp4 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 8);
      final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
      final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);
      final tmp7 = (
        artifact: i0.AllocatedString.read(tmp3, tmp4),
        sha256: i0.AllocatedString.read(tmp5, tmp6),
      );

      tmp10 = .ok(tmp7);
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  Future<i0.Result<({String artifact, String sha256}), i6.RegistryError>>
  compileCustom({required String sourceDir}) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(sourceDir);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import20(tmp0.ptr, tmp0.packedLength, tmp1))
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<({String artifact, String sha256}), i6.RegistryError> tmp10;
    if (tmp2.toBool()) {
      final tmp8 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i6.RegistryError tmp9;
      switch (tmp8.toIntUnsigned()) {
        case 0:
          tmp9 = i6.RegistryErrorDenied();
        case 1:
          tmp9 = i6.RegistryErrorUnavailable();
        case 2:
          tmp9 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp3 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp4 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 8);
      final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
      final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);
      final tmp7 = (
        artifact: i0.AllocatedString.read(tmp3, tmp4),
        sha256: i0.AllocatedString.read(tmp5, tmp6),
      );

      tmp10 = .ok(tmp7);
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  Future<i0.Result<void, i6.RegistryError>> load({
    required String id,
    required String artifact,
    required List<String> grants,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(24));
    final tmp1 = i0.AllocatedString.allocateUtf16(id);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(artifact);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );

    final tmp4 = i2.WasmI32.fromInt(8 * grants.length);
    final tmp5 = i0.mallocAligned(const i2.WasmI32(4), tmp4);
    var tmp6 = tmp5;
    for (final element in grants) {
      final elementPtr = tmp6;
      final tmp3 = i0.AllocatedString.allocateUtf16(element);
      i0.memory.storeInt32(
        elementPtr.toIntUnsigned(),
        tmp3.packedLength,
        offset: 4,
      );
      i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp3.ptr, offset: 0);

      tmp6 += const i2.WasmI32(8);
    }

    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      i2.WasmI32.fromInt(grants.length),
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp5,
      offset: 0,
    );
    var tmp7 = i0.mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2));
    await i0.createSubtask(_import21(tmp0, tmp7)).completion;
    final tmp8 = i0.memory.loadUint8(tmp7.toIntUnsigned(), offset: 0);
    final i0.Result<void, i6.RegistryError> tmp11;
    if (tmp8.toBool()) {
      final tmp9 = i0.memory.loadUint8(tmp7.toIntUnsigned(), offset: 1);
      final i6.RegistryError tmp10;
      switch (tmp9.toIntUnsigned()) {
        case 0:
          tmp10 = i6.RegistryErrorDenied();
        case 1:
          tmp10 = i6.RegistryErrorUnavailable();
        case 2:
          tmp10 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp11 = .error(tmp10);
    } else {
      tmp11 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(4));
    i0.dartFree(tmp7, const i2.WasmI32(2), const i2.WasmI32(1));
    return tmp11;
  }

  @override
  Future<i0.Result<void, i6.RegistryError>> unload({required String id}) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(id);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2));
    await i0
        .createSubtask(_import22(tmp0.ptr, tmp0.packedLength, tmp1))
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i6.RegistryError> tmp5;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 1);
      final i6.RegistryError tmp4;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp4 = i6.RegistryErrorDenied();
        case 1:
          tmp4 = i6.RegistryErrorUnavailable();
        case 2:
          tmp4 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp5 = .error(tmp4);
    } else {
      tmp5 = .ok(null);
    }

    i0.dartFree(tmp1, const i2.WasmI32(2), const i2.WasmI32(1));
    return tmp5;
  }

  @override
  Future<i0.Result<void, i6.RegistryError>> reload({required String id}) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(id);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2));
    await i0
        .createSubtask(_import23(tmp0.ptr, tmp0.packedLength, tmp1))
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i6.RegistryError> tmp5;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 1);
      final i6.RegistryError tmp4;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp4 = i6.RegistryErrorDenied();
        case 1:
          tmp4 = i6.RegistryErrorUnavailable();
        case 2:
          tmp4 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp5 = .error(tmp4);
    } else {
      tmp5 = .ok(null);
    }

    i0.dartFree(tmp1, const i2.WasmI32(2), const i2.WasmI32(1));
    return tmp5;
  }

  @override
  Future<
    i0.Result<
      List<
        ({
          String id,
          String pluginId,
          int generation,
          bool open,
          String origin,
          String artifactHash,
        })
      >,
      i6.RegistryError
    >
  >
  listPlugins() async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0.createSubtask(_import24(tmp0)).completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<
      List<
        ({
          String id,
          String pluginId,
          int generation,
          bool open,
          String origin,
          String artifactHash,
        })
      >,
      i6.RegistryError
    >
    tmp19;
    if (tmp1.toBool()) {
      final tmp17 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i6.RegistryError tmp18;
      switch (tmp17.toIntUnsigned()) {
        case 0:
          tmp18 = i6.RegistryErrorDenied();
        case 1:
          tmp18 = i6.RegistryErrorUnavailable();
        case 2:
          tmp18 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp19 = .error(tmp18);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

      final tmp16 = tmp2.toIntUnsigned();
      final tmp15 = List.generate(tmp3.toIntUnsigned(), growable: false, (i) {
        final elementPtr = i2.WasmI32.fromInt(tmp16 + i * 48);
        final tmp4 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
        final tmp5 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);
        final tmp6 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 8);
        final tmp7 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 12,
        );
        final tmp8 = i0.memory.loadInt64(
          elementPtr.toIntUnsigned(),
          offset: 16,
        );
        final tmp9 = i0.memory.loadUint8(
          elementPtr.toIntUnsigned(),
          offset: 24,
        );
        final tmp10 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 28,
        );
        final tmp11 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 32,
        );
        final tmp12 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 36,
        );
        final tmp13 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 40,
        );
        final tmp14 = (
          id: i0.AllocatedString.read(tmp4, tmp5),
          pluginId: i0.AllocatedString.read(tmp6, tmp7),
          generation: tmp8.toInt(),
          open: tmp9.toBool(),
          origin: i0.AllocatedString.read(tmp10, tmp11),
          artifactHash: i0.AllocatedString.read(tmp12, tmp13),
        );

        return tmp14;
      });

      tmp19 = .ok(tmp15);
    }

    i0.dartFree(tmp0, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp19;
  }

  @override
  Future<
    i0.Result<
      List<({String name, String description, String inputSchema})>,
      i6.RegistryError
    >
  >
  listTools() async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0.createSubtask(_import25(tmp0)).completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<
      List<({String name, String description, String inputSchema})>,
      i6.RegistryError
    >
    tmp15;
    if (tmp1.toBool()) {
      final tmp13 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i6.RegistryError tmp14;
      switch (tmp13.toIntUnsigned()) {
        case 0:
          tmp14 = i6.RegistryErrorDenied();
        case 1:
          tmp14 = i6.RegistryErrorUnavailable();
        case 2:
          tmp14 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp15 = .error(tmp14);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

      final tmp12 = tmp2.toIntUnsigned();
      final tmp11 = List.generate(tmp3.toIntUnsigned(), growable: false, (i) {
        final elementPtr = i2.WasmI32.fromInt(tmp12 + i * 24);
        final tmp4 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
        final tmp5 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);
        final tmp6 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 8);
        final tmp7 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 12,
        );
        final tmp8 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 16,
        );
        final tmp9 = i0.memory.loadInt32(
          elementPtr.toIntUnsigned(),
          offset: 20,
        );
        final tmp10 = (
          name: i0.AllocatedString.read(tmp4, tmp5),
          description: i0.AllocatedString.read(tmp6, tmp7),
          inputSchema: i0.AllocatedString.read(tmp8, tmp9),
        );

        return tmp10;
      });

      tmp15 = .ok(tmp11);
    }

    i0.dartFree(tmp0, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp15;
  }

  @override
  Future<i0.Result<String, i6.RegistryError>> executeTool({
    required String namespacedName,
    required String argsJson,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(namespacedName);
    final tmp1 = i0.AllocatedString.allocateUtf16(argsJson);
    var tmp2 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0
        .createSubtask(
          _import26(
            tmp0.ptr,
            tmp0.packedLength,
            tmp1.ptr,
            tmp1.packedLength,
            tmp2,
          ),
        )
        .completion;
    final tmp3 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 0);
    final i0.Result<String, i6.RegistryError> tmp8;
    if (tmp3.toBool()) {
      final tmp6 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 4);
      final i6.RegistryError tmp7;
      switch (tmp6.toIntUnsigned()) {
        case 0:
          tmp7 = i6.RegistryErrorDenied();
        case 1:
          tmp7 = i6.RegistryErrorUnavailable();
        case 2:
          tmp7 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      final tmp4 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 4);
      final tmp5 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 8);

      tmp8 = .ok(i0.AllocatedString.read(tmp4, tmp5));
    }

    i0.dartFree(tmp2, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  Future<i0.Result<String, i6.RegistryError>> prompt({
    required String id,
    required String sessionId,
    required String model,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(24));
    final tmp1 = i0.AllocatedString.allocateUtf16(id);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(sessionId);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );
    final tmp3 = i0.AllocatedString.allocateUtf16(model);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp3.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp3.ptr,
      offset: 0,
    );
    var tmp4 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0.createSubtask(_import27(tmp0, tmp4)).completion;
    final tmp5 = i0.memory.loadUint8(tmp4.toIntUnsigned(), offset: 0);
    final i0.Result<String, i6.RegistryError> tmp10;
    if (tmp5.toBool()) {
      final tmp8 = i0.memory.loadUint8(tmp4.toIntUnsigned(), offset: 4);
      final i6.RegistryError tmp9;
      switch (tmp8.toIntUnsigned()) {
        case 0:
          tmp9 = i6.RegistryErrorDenied();
        case 1:
          tmp9 = i6.RegistryErrorUnavailable();
        case 2:
          tmp9 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp6 = i0.memory.loadInt32(tmp4.toIntUnsigned(), offset: 4);
      final tmp7 = i0.memory.loadInt32(tmp4.toIntUnsigned(), offset: 8);

      tmp10 = .ok(i0.AllocatedString.read(tmp6, tmp7));
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(4));
    i0.dartFree(tmp4, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  bool consented({required String artifactHash}) {
    final tmp0 = i0.AllocatedString.allocateUtf16(artifactHash);
    final tmp1 = _import28(tmp0.ptr, tmp0.packedLength);
    tmp0.free();
    return tmp1.toBool();
  }

  @override
  void rememberConsent({required String artifactHash}) {
    final tmp0 = i0.AllocatedString.allocateUtf16(artifactHash);
    _import29(tmp0.ptr, tmp0.packedLength);
    tmp0.free();
  }

  @override
  Future<({bool installed, bool stale, String tag, int sizeBytes, String url})>
  compilerInstallInfo() async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(32));
    await i0.createSubtask(_import30(tmp0)).completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 1);
    final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
    final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);
    final tmp5 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 16);
    final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 24);
    final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 28);
    final tmp8 = (
      installed: tmp1.toBool(),
      stale: tmp2.toBool(),
      tag: i0.AllocatedString.read(tmp3, tmp4),
      sizeBytes: tmp5.toInt(),
      url: i0.AllocatedString.read(tmp6, tmp7),
    );
    i0.dartFree(tmp0, const i2.WasmI32(32), const i2.WasmI32(8));
    return tmp8;
  }

  @override
  Future<
    i0.Result<
      ({bool installed, bool stale, String tag, int sizeBytes, String url}),
      i6.RegistryError
    >
  >
  installCompiler() async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(40));
    await i0.createSubtask(_import31(tmp0)).completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<
      ({bool installed, bool stale, String tag, int sizeBytes, String url}),
      i6.RegistryError
    >
    tmp12;
    if (tmp1.toBool()) {
      final tmp10 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i6.RegistryError tmp11;
      switch (tmp10.toIntUnsigned()) {
        case 0:
          tmp11 = i6.RegistryErrorDenied();
        case 1:
          tmp11 = i6.RegistryErrorUnavailable();
        case 2:
          tmp11 = i6.RegistryErrorFailed();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp12 = .error(tmp11);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 9);
      final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
      final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
      final tmp6 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 24);
      final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
      final tmp8 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 36);
      final tmp9 = (
        installed: tmp2.toBool(),
        stale: tmp3.toBool(),
        tag: i0.AllocatedString.read(tmp4, tmp5),
        sizeBytes: tmp6.toInt(),
        url: i0.AllocatedString.read(tmp7, tmp8),
      );

      tmp12 = .ok(tmp9);
    }

    i0.dartFree(tmp0, const i2.WasmI32(40), const i2.WasmI32(8));
    return tmp12;
  }
}

@pragma('wasm:import', r'component._drop$0')
external i2.WasmVoid _drop$0Raw(i2.WasmI32 handle);

void _drop$0(int handle) {
  _drop$0Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import32")
external i2.WasmI32 _import32(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import34")
external i2.WasmI32 _import34(i2.WasmI32 p0, i2.WasmI32 p1);

final class _Imported$0 implements i7.Runtime {
  const _Imported$0();
  @override
  Future<i0.Result<i0.Owned<i7.RuntimeInstance>, String>> open({
    required String artifact,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(artifact);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0
        .createSubtask(_import32(tmp0.ptr, tmp0.packedLength, tmp1))
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<i0.Owned<i7.RuntimeInstance>, String> tmp7;
    if (tmp2.toBool()) {
      final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 8);

      tmp7 = .error(i0.AllocatedString.read(tmp5, tmp6));
    } else {
      final tmp3 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp4 = i0.Owned<i7.RuntimeInstance>(tmp3.toIntUnsigned(), _drop$0);
      tmp7 = .ok(tmp4);
    }

    i0.dartFree(tmp1, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp7;
  }

  @override
  Future<i0.Result<String, String>> invoke({
    required i0.Borrowed<i7.RuntimeInstance> target,
    required String interfaceName,
    required String functionName,
    required List<i0.Option<String>> arguments,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(28));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(target.handle),
      offset: 0,
    );
    final tmp1 = i0.AllocatedString.allocateUtf16(interfaceName);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(functionName);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );

    final tmp5 = i2.WasmI32.fromInt(12 * arguments.length);
    final tmp6 = i0.mallocAligned(const i2.WasmI32(4), tmp5);
    var tmp7 = tmp6;
    for (final element in arguments) {
      final elementPtr = tmp7;
      final tmp4 = element;
      if (tmp4.hasValue) {
        final value = tmp4.requireValue();
        i0.memory.storeInt8(
          elementPtr.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        final tmp3 = i0.AllocatedString.allocateUtf16(value);
        i0.memory.storeInt32(
          elementPtr.toIntUnsigned(),
          tmp3.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp3.ptr, offset: 4);
      } else {
        i0.memory.storeInt8(
          elementPtr.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );
      }

      tmp7 += const i2.WasmI32(12);
    }

    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(20)).toIntUnsigned(),
      i2.WasmI32.fromInt(arguments.length),
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(20)).toIntUnsigned(),
      tmp6,
      offset: 0,
    );
    var tmp8 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0.createSubtask(_import34(tmp0, tmp8)).completion;
    final tmp9 = i0.memory.loadUint8(tmp8.toIntUnsigned(), offset: 0);
    final i0.Result<String, String> tmp14;
    if (tmp9.toBool()) {
      final tmp12 = i0.memory.loadInt32(tmp8.toIntUnsigned(), offset: 4);
      final tmp13 = i0.memory.loadInt32(tmp8.toIntUnsigned(), offset: 8);

      tmp14 = .error(i0.AllocatedString.read(tmp12, tmp13));
    } else {
      final tmp10 = i0.memory.loadInt32(tmp8.toIntUnsigned(), offset: 4);
      final tmp11 = i0.memory.loadInt32(tmp8.toIntUnsigned(), offset: 8);

      tmp14 = .ok(i0.AllocatedString.read(tmp10, tmp11));
    }

    i0.dartFree(tmp0, const i2.WasmI32(28), const i2.WasmI32(4));
    i0.dartFree(tmp8, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp14;
  }
}

final class _Imported$5 implements i8.Types {
  const _Imported$5();
}

@pragma("wasm:import", r"component._import35")
external i2.WasmI32 _import35(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import36")
external i2.WasmVoid _import36(i2.WasmI32 p0);

final class _Imported$6 implements i8.Policy {
  const _Imported$6();
  @override
  Future<i0.Result<void, String>> widen({
    required i8.TypesCapabilityEntry entry,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(28));
    switch (entry) {
      case i8.TypesCapabilityEntryDirectory(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );
        final tmp1 = i0.AllocatedString.allocateUtf16(value.path);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp1.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp1.ptr,
          offset: 4,
        );
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          value.access.index.toWasmI32(),
          offset: 12,
        );
        final tmp2 = i0.AllocatedString.allocateUtf16(value.origin);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp2.packedLength,
          offset: 20,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp2.ptr,
          offset: 16,
        );

      case i8.TypesCapabilityEntryDomain(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        final tmp3 = i0.AllocatedString.allocateUtf16(value.domain);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp3.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp3.ptr,
          offset: 4,
        );
        final tmp4 = i0.AllocatedString.allocateUtf16(value.origin);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp4.packedLength,
          offset: 16,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp4.ptr,
          offset: 12,
        );

      case i8.TypesCapabilityEntryCommand(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          const i2.WasmI32(2),
          offset: 0,
        );
        final tmp5 = i0.AllocatedString.allocateUtf16(value.pattern);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp5.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp5.ptr,
          offset: 4,
        );
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          value.verdict.index.toWasmI32(),
          offset: 12,
        );
        final tmp6 = i0.AllocatedString.allocateUtf16(value.origin);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp6.packedLength,
          offset: 20,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp6.ptr,
          offset: 16,
        );

      case i8.TypesCapabilityEntryPlugin(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          const i2.WasmI32(3),
          offset: 0,
        );
        final tmp7 = i0.AllocatedString.allocateUtf16(value.plugin);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp7.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp7.ptr,
          offset: 4,
        );

        final tmp9 = i2.WasmI32.fromInt(8 * value.grants.length);
        final tmp10 = i0.mallocAligned(const i2.WasmI32(4), tmp9);
        var tmp11 = tmp10;
        for (final element in value.grants) {
          final elementPtr = tmp11;
          final tmp8 = i0.AllocatedString.allocateUtf16(element);
          i0.memory.storeInt32(
            elementPtr.toIntUnsigned(),
            tmp8.packedLength,
            offset: 4,
          );
          i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp8.ptr, offset: 0);

          tmp11 += const i2.WasmI32(8);
        }

        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.grants.length),
          offset: 16,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp10,
          offset: 12,
        );
        final tmp12 = i0.AllocatedString.allocateUtf16(value.origin);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp12.packedLength,
          offset: 24,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp12.ptr,
          offset: 20,
        );

      case i8.TypesCapabilityEntryProtected(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          const i2.WasmI32(4),
          offset: 0,
        );
        final tmp13 = i0.AllocatedString.allocateUtf16(value);
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp13.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
          tmp13.ptr,
          offset: 4,
        );
    }
    var tmp14 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    await i0.createSubtask(_import35(tmp0, tmp14)).completion;
    final tmp15 = i0.memory.loadUint8(tmp14.toIntUnsigned(), offset: 0);
    final i0.Result<void, String> tmp18;
    if (tmp15.toBool()) {
      final tmp16 = i0.memory.loadInt32(tmp14.toIntUnsigned(), offset: 4);
      final tmp17 = i0.memory.loadInt32(tmp14.toIntUnsigned(), offset: 8);

      tmp18 = .error(i0.AllocatedString.read(tmp16, tmp17));
    } else {
      tmp18 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(28), const i2.WasmI32(4));
    i0.dartFree(tmp14, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp18;
  }

  @override
  ({
    String mode,
    List<i8.TypesCapabilityEntry> entries,
    List<String> protectedPaths,
  })
  snapshot() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(24));
    _import36(tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
    final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);
    final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);

    final tmp38 = tmp3.toIntUnsigned();
    final tmp37 = List.generate(tmp4.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp38 + i * 28);
      final tmp5 = i0.memory.loadUint8(elementPtr.toIntUnsigned(), offset: 0);
      final i8.TypesCapabilityEntry tmp36;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          final tmp6 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 4,
          );
          final tmp7 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 8,
          );
          final tmp8 = i0.memory.loadUint8(
            elementPtr.toIntUnsigned(),
            offset: 12,
          );
          final tmp9 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 16,
          );
          final tmp10 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 20,
          );
          final tmp11 = (
            path: i0.AllocatedString.read(tmp6, tmp7),
            access: i8.TypesDirectoryAccess.values[tmp8.toIntUnsigned()],
            origin: i0.AllocatedString.read(tmp9, tmp10),
          );

          tmp36 = i8.TypesCapabilityEntryDirectory(tmp11);
        case 1:
          final tmp12 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 4,
          );
          final tmp13 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 8,
          );
          final tmp14 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 12,
          );
          final tmp15 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 16,
          );
          final tmp16 = (
            domain: i0.AllocatedString.read(tmp12, tmp13),
            origin: i0.AllocatedString.read(tmp14, tmp15),
          );

          tmp36 = i8.TypesCapabilityEntryDomain(tmp16);
        case 2:
          final tmp17 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 4,
          );
          final tmp18 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 8,
          );
          final tmp19 = i0.memory.loadUint8(
            elementPtr.toIntUnsigned(),
            offset: 12,
          );
          final tmp20 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 16,
          );
          final tmp21 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 20,
          );
          final tmp22 = (
            pattern: i0.AllocatedString.read(tmp17, tmp18),
            verdict: i8.TypesVerdict.values[tmp19.toIntUnsigned()],
            origin: i0.AllocatedString.read(tmp20, tmp21),
          );

          tmp36 = i8.TypesCapabilityEntryCommand(tmp22);
        case 3:
          final tmp23 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 4,
          );
          final tmp24 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 8,
          );
          final tmp25 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 12,
          );
          final tmp26 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 16,
          );

          final tmp30 = tmp25.toIntUnsigned();
          final tmp29 = List.generate(tmp26.toIntUnsigned(), growable: false, (
            i,
          ) {
            final elementPtr = i2.WasmI32.fromInt(tmp30 + i * 8);
            final tmp27 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 0,
            );
            final tmp28 = i0.memory.loadInt32(
              elementPtr.toIntUnsigned(),
              offset: 4,
            );

            return i0.AllocatedString.read(tmp27, tmp28);
          });

          final tmp31 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 20,
          );
          final tmp32 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 24,
          );
          final tmp33 = (
            plugin: i0.AllocatedString.read(tmp23, tmp24),
            grants: tmp29,
            origin: i0.AllocatedString.read(tmp31, tmp32),
          );

          tmp36 = i8.TypesCapabilityEntryPlugin(tmp33);
        case 4:
          final tmp34 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 4,
          );
          final tmp35 = i0.memory.loadInt32(
            elementPtr.toIntUnsigned(),
            offset: 8,
          );

          tmp36 = i8.TypesCapabilityEntryProtected(
            i0.AllocatedString.read(tmp34, tmp35),
          );

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      return tmp36;
    });

    final tmp39 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
    final tmp40 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

    final tmp44 = tmp39.toIntUnsigned();
    final tmp43 = List.generate(tmp40.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp44 + i * 8);
      final tmp41 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
      final tmp42 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);

      return i0.AllocatedString.read(tmp41, tmp42);
    });

    final tmp45 = (
      mode: i0.AllocatedString.read(tmp1, tmp2),
      entries: tmp37,
      protectedPaths: tmp43,
    );
    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(4));
    return tmp45;
  }
}

final class _Imported$32 implements i9.Types {
  const _Imported$32();
}

@pragma('wasm:import', 'component.stream178.new')
external i2.WasmI64 _streamNew178();
@pragma('wasm:import', 'component.stream178.read')
external i2.WasmI32 _streamRead178(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream178.write')
external i2.WasmI32 _streamWrite178(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream178.drop-readable')
external i2.WasmVoid _streamDropReadable178(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream178.drop-writable')
external i2.WasmVoid _streamDropWritable178(i2.WasmI32 stream);

final class _Vtable178 implements i0.StreamVtable<i4.Uint8List> {
  const _Vtable178();

  @override
  int get elementSize => 1;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(1), (size * 1).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 1).toWasmI32(),
      const i2.WasmI32(1),
    );
  }

  @override
  void writeToBuffer(int address, i4.Uint8List elements) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      i0.memory.storeInt8(
        wasmAddress.toIntUnsigned(),
        i2.WasmI32.uint8FromInt(element),
        offset: 0,
      );
    }
  }

  @override
  i4.Uint8List readFromBuffer(int address, int count) {
    final typedList = i4.Uint8List(count);
    for (var i = 0; i < count; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 1);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);

      typedList[i] = tmp0.toIntUnsigned();
    }
    return typedList;
  }

  @override
  int newStream() => _streamNew178().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable178(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable178(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead178(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite178(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma("wasm:import", r"component._import42")
external i2.WasmI32 _import42(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import43")
external i2.WasmI32 _import43(i2.WasmI64 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import44")
external i2.WasmI32 _import44(i2.WasmI64 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import45")
external i2.WasmI32 _import45(i2.WasmI64 p0, i2.WasmI32 p1);

final class _Imported$33 implements i9.Process {
  const _Imported$33();
  @override
  Future<i0.Result<i9.TypesOutcome, i9.TypesError>> spawn({
    required ({
      List<String> argv,
      i0.Option<String> cwd,
      List<(String, String)> env,
      i0.Option<List<int>> stdin,
      i0.Option<({List<({String pattern, i9.TypesVerdict verdict})> rules})>
      profile,
    })
    req,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(52));

    final tmp2 = i2.WasmI32.fromInt(8 * req.argv.length);
    final tmp3 = i0.mallocAligned(const i2.WasmI32(4), tmp2);
    var tmp4 = tmp3;
    for (final element in req.argv) {
      final elementPtr = tmp4;
      final tmp1 = i0.AllocatedString.allocateUtf16(element);
      i0.memory.storeInt32(
        elementPtr.toIntUnsigned(),
        tmp1.packedLength,
        offset: 4,
      );
      i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp1.ptr, offset: 0);

      tmp4 += const i2.WasmI32(8);
    }

    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(req.argv.length),
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp3,
      offset: 0,
    );
    final tmp6 = req.cwd;
    if (tmp6.hasValue) {
      final value = tmp6.requireValue();
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(1),
        offset: 8,
      );
      final tmp5 = i0.AllocatedString.allocateUtf16(value);
      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        tmp5.packedLength,
        offset: 16,
      );
      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        tmp5.ptr,
        offset: 12,
      );
    } else {
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(0),
        offset: 8,
      );
    }

    final tmp9 = i2.WasmI32.fromInt(16 * req.env.length);
    final tmp10 = i0.mallocAligned(const i2.WasmI32(4), tmp9);
    var tmp11 = tmp10;
    for (final element in req.env) {
      final elementPtr = tmp11;
      final tmp7 = i0.AllocatedString.allocateUtf16(element.$1);
      i0.memory.storeInt32(
        elementPtr.toIntUnsigned(),
        tmp7.packedLength,
        offset: 4,
      );
      i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp7.ptr, offset: 0);
      final tmp8 = i0.AllocatedString.allocateUtf16(element.$2);
      i0.memory.storeInt32(
        elementPtr.toIntUnsigned(),
        tmp8.packedLength,
        offset: 12,
      );
      i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp8.ptr, offset: 8);

      tmp11 += const i2.WasmI32(16);
    }

    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(req.env.length),
      offset: 24,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      tmp10,
      offset: 20,
    );
    final tmp15 = req.stdin;
    if (tmp15.hasValue) {
      final value = tmp15.requireValue();
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(1),
        offset: 28,
      );

      final tmp12 = i2.WasmI32.fromInt(1 * value.length);
      final tmp13 = i0.mallocAligned(const i2.WasmI32(1), tmp12);
      var tmp14 = tmp13;
      for (final element in value) {
        final elementPtr = tmp14;
        i0.memory.storeInt8(
          elementPtr.toIntUnsigned(),
          i2.WasmI32.uint8FromInt(element),
          offset: 0,
        );

        tmp14 += const i2.WasmI32(1);
      }

      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        i2.WasmI32.fromInt(value.length),
        offset: 36,
      );
      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        tmp13,
        offset: 32,
      );
    } else {
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(0),
        offset: 28,
      );
    }
    final tmp20 = req.profile;
    if (tmp20.hasValue) {
      final value = tmp20.requireValue();
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(1),
        offset: 40,
      );

      final tmp17 = i2.WasmI32.fromInt(12 * value.rules.length);
      final tmp18 = i0.mallocAligned(const i2.WasmI32(4), tmp17);
      var tmp19 = tmp18;
      for (final element in value.rules) {
        final elementPtr = tmp19;
        final tmp16 = i0.AllocatedString.allocateUtf16(element.pattern);
        i0.memory.storeInt32(
          elementPtr.toIntUnsigned(),
          tmp16.packedLength,
          offset: 4,
        );
        i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp16.ptr, offset: 0);
        i0.memory.storeInt8(
          elementPtr.toIntUnsigned(),
          element.verdict.index.toWasmI32(),
          offset: 8,
        );

        tmp19 += const i2.WasmI32(12);
      }

      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        i2.WasmI32.fromInt(value.rules.length),
        offset: 48,
      );
      i0.memory.storeInt32(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        tmp18,
        offset: 44,
      );
    } else {
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
        const i2.WasmI32(0),
        offset: 40,
      );
    }
    var tmp21 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(40));
    await i0.createSubtask(_import42(tmp0, tmp21)).completion;
    final tmp22 = i0.memory.loadUint8(tmp21.toIntUnsigned(), offset: 0);
    final i0.Result<i9.TypesOutcome, i9.TypesError> tmp43;
    if (tmp22.toBool()) {
      final tmp39 = i0.memory.loadUint8(tmp21.toIntUnsigned(), offset: 8);
      final i9.TypesError tmp42;
      switch (tmp39.toIntUnsigned()) {
        case 0:
          final tmp40 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 12);
          final tmp41 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 16);

          tmp42 = i9.TypesErrorMessage(i0.AllocatedString.read(tmp40, tmp41));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp43 = .error(tmp42);
    } else {
      final tmp23 = i0.memory.loadUint8(tmp21.toIntUnsigned(), offset: 8);
      final i9.TypesOutcome tmp38;
      switch (tmp23.toIntUnsigned()) {
        case 0:
          final tmp24 = i0.memory.loadInt64(tmp21.toIntUnsigned(), offset: 16);
          final tmp25 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 24);
          final tmp26 = i0.ReadableStream(
            tmp25.toIntUnsigned(),
            const _Vtable178(),
          );
          final tmp27 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 28);
          final tmp28 = i0.ReadableStream(
            tmp27.toIntUnsigned(),
            const _Vtable178(),
          );
          final tmp29 = (id: tmp24.toInt(), stdout: tmp26, stderr: tmp28);

          tmp38 = i9.TypesOutcomeStarted(tmp29);
        case 1:
          final tmp30 = i0.memory.loadInt64(tmp21.toIntUnsigned(), offset: 16);
          final tmp31 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 24);
          final tmp32 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 28);
          final tmp33 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 32);
          final tmp34 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 36);
          final tmp35 = (
            id: tmp30.toInt(),
            command: i0.AllocatedString.read(tmp31, tmp32),
            reason: i0.AllocatedString.read(tmp33, tmp34),
          );

          tmp38 = i9.TypesOutcomeApproval(tmp35);
        case 2:
          final tmp36 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 16);
          final tmp37 = i0.memory.loadInt32(tmp21.toIntUnsigned(), offset: 20);

          tmp38 = i9.TypesOutcomeDenied(i0.AllocatedString.read(tmp36, tmp37));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp43 = .ok(tmp38);
    }

    i0.dartFree(tmp0, const i2.WasmI32(52), const i2.WasmI32(4));
    i0.dartFree(tmp21, const i2.WasmI32(40), const i2.WasmI32(8));
    return tmp43;
  }

  @override
  Future<i0.Result<i9.TypesOutcome, i9.TypesError>> respond({
    required int approval,
    required bool allow,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(40));
    await i0
        .createSubtask(
          _import43(
            i2.WasmI64.fromInt(approval),
            i2.WasmI32.fromBool(allow),
            tmp0,
          ),
        )
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i9.TypesOutcome, i9.TypesError> tmp22;
    if (tmp1.toBool()) {
      final tmp18 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i9.TypesError tmp21;
      switch (tmp18.toIntUnsigned()) {
        case 0:
          final tmp19 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
          final tmp20 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

          tmp21 = i9.TypesErrorMessage(i0.AllocatedString.read(tmp19, tmp20));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp22 = .error(tmp21);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i9.TypesOutcome tmp17;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 16);
          final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 24);
          final tmp5 = i0.ReadableStream(
            tmp4.toIntUnsigned(),
            const _Vtable178(),
          );
          final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 28);
          final tmp7 = i0.ReadableStream(
            tmp6.toIntUnsigned(),
            const _Vtable178(),
          );
          final tmp8 = (id: tmp3.toInt(), stdout: tmp5, stderr: tmp7);

          tmp17 = i9.TypesOutcomeStarted(tmp8);
        case 1:
          final tmp9 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 16);
          final tmp10 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 24);
          final tmp11 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 28);
          final tmp12 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp13 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 36);
          final tmp14 = (
            id: tmp9.toInt(),
            command: i0.AllocatedString.read(tmp10, tmp11),
            reason: i0.AllocatedString.read(tmp12, tmp13),
          );

          tmp17 = i9.TypesOutcomeApproval(tmp14);
        case 2:
          final tmp15 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
          final tmp16 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

          tmp17 = i9.TypesOutcomeDenied(i0.AllocatedString.read(tmp15, tmp16));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp22 = .ok(tmp17);
    }

    i0.dartFree(tmp0, const i2.WasmI32(40), const i2.WasmI32(8));
    return tmp22;
  }

  @override
  Future<i0.Result<i9.TypesExit, i9.TypesError>> wait({required int id}) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(16));
    await i0.createSubtask(_import44(i2.WasmI64.fromInt(id), tmp0)).completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i9.TypesExit, i9.TypesError> tmp10;
    if (tmp1.toBool()) {
      final tmp6 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i9.TypesError tmp9;
      switch (tmp6.toIntUnsigned()) {
        case 0:
          final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);
          final tmp8 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);

          tmp9 = i9.TypesErrorMessage(i0.AllocatedString.read(tmp7, tmp8));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i9.TypesExit tmp5;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

          tmp5 = i9.TypesExitCode(tmp3.toIntUnsigned());
        case 1:
          final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

          tmp5 = i9.TypesExitSignal(tmp4.toIntUnsigned());

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .ok(tmp5);
    }

    i0.dartFree(tmp0, const i2.WasmI32(16), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  Future<i0.Result<void, i9.TypesError>> kill({required int id}) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(16));
    await i0.createSubtask(_import45(i2.WasmI64.fromInt(id), tmp0)).completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i9.TypesError> tmp6;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i9.TypesError tmp5;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);
          final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);

          tmp5 = i9.TypesErrorMessage(i0.AllocatedString.read(tmp3, tmp4));

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp6 = .error(tmp5);
    } else {
      tmp6 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(16), const i2.WasmI32(4));
    return tmp6;
  }
}

@pragma("wasm:import", r"component._import46")
external i2.WasmVoid _import46(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import47")
external i2.WasmVoid _import47(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import48")
external i2.WasmVoid _import48(i2.WasmI32 p0);

final class _Imported$18 implements i10.Environment {
  const _Imported$18();
  @override
  List<(String, String)> getEnvironment() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import46(tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);

    final tmp9 = tmp1.toIntUnsigned();
    final tmp8 = List.generate(tmp2.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp9 + i * 16);
      final tmp3 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
      final tmp4 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);
      final tmp5 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 8);
      final tmp6 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 12);
      final tmp7 = (
        i0.AllocatedString.read(tmp3, tmp4),
        i0.AllocatedString.read(tmp5, tmp6),
      );

      return tmp7;
    });

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  List<String> getArguments() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import47(tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);

    final tmp6 = tmp1.toIntUnsigned();
    final tmp5 = List.generate(tmp2.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp6 + i * 8);
      final tmp3 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
      final tmp4 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);

      return i0.AllocatedString.read(tmp3, tmp4);
    });

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp5;
  }

  @override
  i0.Option<String> getInitialCwd() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    _import48(tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Option<String> tmp4;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

      tmp4 = .some(i0.AllocatedString.read(tmp2, tmp3));
    } else {
      tmp4 = .none;
    }

    i0.dartFree(tmp0, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp4;
  }
}

@pragma("wasm:import", r"component._import49")
external i2.WasmVoid _import49(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import50")
external i2.WasmVoid _import50(i2.WasmI32 p0);

final class _Imported$19 implements i10.Exit {
  const _Imported$19();
  @override
  void exit({required i0.Result<void, void> status}) {
    i2.WasmI32 tmp0;
    switch (status) {
      case i0.OkResult(:final value):
        tmp0 = const i2.WasmI32(0);

      case i0.ErrorResult(:final value):
        tmp0 = const i2.WasmI32(1);
    }
    _import49(tmp0);
  }

  @override
  void exitWithCode({required int statusCode}) {
    _import50(i2.WasmI32.uint8FromInt(statusCode));
  }
}

final class _Imported$21 implements i10.Types {
  const _Imported$21();
}

@pragma('wasm:import', 'component.stream145.new')
external i2.WasmI64 _streamNew145();
@pragma('wasm:import', 'component.stream145.read')
external i2.WasmI32 _streamRead145(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream145.write')
external i2.WasmI32 _streamWrite145(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream145.drop-readable')
external i2.WasmVoid _streamDropReadable145(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream145.drop-writable')
external i2.WasmVoid _streamDropWritable145(i2.WasmI32 stream);

final class _Vtable145 implements i0.StreamVtable<i4.Uint8List> {
  const _Vtable145();

  @override
  int get elementSize => 1;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(1), (size * 1).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 1).toWasmI32(),
      const i2.WasmI32(1),
    );
  }

  @override
  void writeToBuffer(int address, i4.Uint8List elements) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      i0.memory.storeInt8(
        wasmAddress.toIntUnsigned(),
        i2.WasmI32.uint8FromInt(element),
        offset: 0,
      );
    }
  }

  @override
  i4.Uint8List readFromBuffer(int address, int count) {
    final typedList = i4.Uint8List(count);
    for (var i = 0; i < count; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 1);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);

      typedList[i] = tmp0.toIntUnsigned();
    }
    return typedList;
  }

  @override
  int newStream() => _streamNew145().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable145(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable145(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead145(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite145(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma('wasm:import', 'component.future147.new')
external i2.WasmI64 _futureNew147();
@pragma('wasm:import', 'component.future147.write')
external i2.WasmI32 _futureWrite147(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future147.read')
external i2.WasmI32 _futureRead147(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future147.drop-readable')
external i2.WasmVoid _futureDropReadable147(i2.WasmI32 future);
@pragma('wasm:import', 'component.future147.drop-writable')
external i2.WasmVoid _futureDropWritable147(i2.WasmI32 future);

final class _Vtable147
    implements i0.FutureVtable<i0.Result<void, i10.TypesErrorCode>> {
  const _Vtable147();

  @override
  int newFuture() => _futureNew147().toInt();

  @override
  int read(int future, int buffer) {
    return _futureRead147(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  int write(int future, int buffer) {
    return _futureWrite147(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  void dropRead(int future) {
    _futureDropReadable147(i2.WasmI32.fromInt(future));
  }

  @override
  void dropWrite(int future) {
    _futureDropWritable147(i2.WasmI32.fromInt(future));
  }

  @override
  int allocateBuffer() {
    return i0
        .mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2))
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, {required bool containsValue}) {
    i0.dartFree(address.toWasmI32(), const i2.WasmI32(2), const i2.WasmI32(1));
  }

  @override
  void store(int address, i0.Result<void, i10.TypesErrorCode> value) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    switch (value) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          value.index.toWasmI32(),
          offset: 1,
        );
    }
  }

  @override
  i0.Result<void, i10.TypesErrorCode> load(int address) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    final tmp0 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 0);
    final i0.Result<void, i10.TypesErrorCode> tmp2;
    if (tmp0.toBool()) {
      final tmp1 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 1);

      tmp2 = .error(i10.TypesErrorCode.values[tmp1.toIntUnsigned()]);
    } else {
      tmp2 = .ok(null);
    }

    return tmp2;
  }
}

@pragma("wasm:import", r"component._import61")
external i2.WasmVoid _import61(i2.WasmI32 p0);

final class _Imported$22 implements i10.Stdin {
  const _Imported$22();
  @override
  (Stream<i4.Uint8List>, Future<i0.Result<void, i10.TypesErrorCode>>)
  readViaStream() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import61(tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.ReadableStream(tmp1.toIntUnsigned(), const _Vtable145());
    final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
    final tmp4 = i0.readFuture(const _Vtable147(), tmp3.toIntUnsigned());
    final tmp5 = (tmp2, tmp4);
    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp5;
  }
}

@pragma('wasm:import', 'component.future151.new')
external i2.WasmI64 _futureNew151();
@pragma('wasm:import', 'component.future151.write')
external i2.WasmI32 _futureWrite151(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future151.read')
external i2.WasmI32 _futureRead151(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future151.drop-readable')
external i2.WasmVoid _futureDropReadable151(i2.WasmI32 future);
@pragma('wasm:import', 'component.future151.drop-writable')
external i2.WasmVoid _futureDropWritable151(i2.WasmI32 future);

final class _Vtable151
    implements i0.FutureVtable<i0.Result<void, i10.TypesErrorCode>> {
  const _Vtable151();

  @override
  int newFuture() => _futureNew151().toInt();

  @override
  int read(int future, int buffer) {
    return _futureRead151(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  int write(int future, int buffer) {
    return _futureWrite151(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  void dropRead(int future) {
    _futureDropReadable151(i2.WasmI32.fromInt(future));
  }

  @override
  void dropWrite(int future) {
    _futureDropWritable151(i2.WasmI32.fromInt(future));
  }

  @override
  int allocateBuffer() {
    return i0
        .mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2))
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, {required bool containsValue}) {
    i0.dartFree(address.toWasmI32(), const i2.WasmI32(2), const i2.WasmI32(1));
  }

  @override
  void store(int address, i0.Result<void, i10.TypesErrorCode> value) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    switch (value) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          value.index.toWasmI32(),
          offset: 1,
        );
    }
  }

  @override
  i0.Result<void, i10.TypesErrorCode> load(int address) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    final tmp0 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 0);
    final i0.Result<void, i10.TypesErrorCode> tmp2;
    if (tmp0.toBool()) {
      final tmp1 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 1);

      tmp2 = .error(i10.TypesErrorCode.values[tmp1.toIntUnsigned()]);
    } else {
      tmp2 = .ok(null);
    }

    return tmp2;
  }
}

@pragma("wasm:import", r"component._import67")
external i2.WasmI32 _import67(i2.WasmI32 p0);

final class _Imported$23 implements i10.Stdout {
  const _Imported$23();
  @override
  Future<i0.Result<void, i10.TypesErrorCode>> writeViaStream({
    required Stream<i4.Uint8List> data,
  }) {
    final tmp0 = i0.newReadableStream(const _Vtable145(), data).toWasmI32();
    final tmp1 = _import67(tmp0);
    final tmp2 = i0.readFuture(const _Vtable151(), tmp1.toIntUnsigned());
    return tmp2;
  }
}

@pragma('wasm:import', 'component.future154.new')
external i2.WasmI64 _futureNew154();
@pragma('wasm:import', 'component.future154.write')
external i2.WasmI32 _futureWrite154(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future154.read')
external i2.WasmI32 _futureRead154(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future154.drop-readable')
external i2.WasmVoid _futureDropReadable154(i2.WasmI32 future);
@pragma('wasm:import', 'component.future154.drop-writable')
external i2.WasmVoid _futureDropWritable154(i2.WasmI32 future);

final class _Vtable154
    implements i0.FutureVtable<i0.Result<void, i10.TypesErrorCode>> {
  const _Vtable154();

  @override
  int newFuture() => _futureNew154().toInt();

  @override
  int read(int future, int buffer) {
    return _futureRead154(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  int write(int future, int buffer) {
    return _futureWrite154(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  void dropRead(int future) {
    _futureDropReadable154(i2.WasmI32.fromInt(future));
  }

  @override
  void dropWrite(int future) {
    _futureDropWritable154(i2.WasmI32.fromInt(future));
  }

  @override
  int allocateBuffer() {
    return i0
        .mallocAligned(const i2.WasmI32(1), const i2.WasmI32(2))
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, {required bool containsValue}) {
    i0.dartFree(address.toWasmI32(), const i2.WasmI32(2), const i2.WasmI32(1));
  }

  @override
  void store(int address, i0.Result<void, i10.TypesErrorCode> value) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    switch (value) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          value.index.toWasmI32(),
          offset: 1,
        );
    }
  }

  @override
  i0.Result<void, i10.TypesErrorCode> load(int address) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    final tmp0 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 0);
    final i0.Result<void, i10.TypesErrorCode> tmp2;
    if (tmp0.toBool()) {
      final tmp1 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 1);

      tmp2 = .error(i10.TypesErrorCode.values[tmp1.toIntUnsigned()]);
    } else {
      tmp2 = .ok(null);
    }

    return tmp2;
  }
}

@pragma("wasm:import", r"component._import73")
external i2.WasmI32 _import73(i2.WasmI32 p0);

final class _Imported$24 implements i10.Stderr {
  const _Imported$24();
  @override
  Future<i0.Result<void, i10.TypesErrorCode>> writeViaStream({
    required Stream<i4.Uint8List> data,
  }) {
    final tmp0 = i0.newReadableStream(const _Vtable145(), data).toWasmI32();
    final tmp1 = _import73(tmp0);
    final tmp2 = i0.readFuture(const _Vtable154(), tmp1.toIntUnsigned());
    return tmp2;
  }
}

final class _Imported$25 implements i10.TerminalInput {
  const _Imported$25();
}

final class _Imported$26 implements i10.TerminalOutput {
  const _Imported$26();
}

@pragma('wasm:import', r'component._drop$157')
external i2.WasmVoid _drop$157Raw(i2.WasmI32 handle);

void _drop$157(int handle) {
  _drop$157Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import74")
external i2.WasmVoid _import74(i2.WasmI32 p0);

final class _Imported$27 implements i10.TerminalStdin {
  const _Imported$27();
  @override
  i0.Option<i0.Owned<i10.TerminalInputTerminalInput>> getTerminalStdin() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import74(tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Option<i0.Owned<i10.TerminalInputTerminalInput>> tmp4;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.Owned<i10.TerminalInputTerminalInput>(
        tmp2.toIntUnsigned(),
        _drop$157,
      );
      tmp4 = .some(tmp3);
    } else {
      tmp4 = .none;
    }

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp4;
  }
}

@pragma('wasm:import', r'component._drop$160')
external i2.WasmVoid _drop$160Raw(i2.WasmI32 handle);

void _drop$160(int handle) {
  _drop$160Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import76")
external i2.WasmVoid _import76(i2.WasmI32 p0);

final class _Imported$28 implements i10.TerminalStdout {
  const _Imported$28();
  @override
  i0.Option<i0.Owned<i10.TerminalOutputTerminalOutput>> getTerminalStdout() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import76(tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Option<i0.Owned<i10.TerminalOutputTerminalOutput>> tmp4;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.Owned<i10.TerminalOutputTerminalOutput>(
        tmp2.toIntUnsigned(),
        _drop$160,
      );
      tmp4 = .some(tmp3);
    } else {
      tmp4 = .none;
    }

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp4;
  }
}

@pragma('wasm:import', r'component._drop$163')
external i2.WasmVoid _drop$163Raw(i2.WasmI32 handle);

void _drop$163(int handle) {
  _drop$163Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import78")
external i2.WasmVoid _import78(i2.WasmI32 p0);

final class _Imported$29 implements i10.TerminalStderr {
  const _Imported$29();
  @override
  i0.Option<i0.Owned<i10.TerminalOutputTerminalOutput>> getTerminalStderr() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import78(tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Option<i0.Owned<i10.TerminalOutputTerminalOutput>> tmp4;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.Owned<i10.TerminalOutputTerminalOutput>(
        tmp2.toIntUnsigned(),
        _drop$163,
      );
      tmp4 = .some(tmp3);
    } else {
      tmp4 = .none;
    }

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp4;
  }
}

final class _Imported$7 implements i11.Types {
  const _Imported$7();
}

@pragma("wasm:import", r"component._import80")
external i2.WasmI64 _import80();
@pragma("wasm:import", r"component._import81")
external i2.WasmI64 _import81();
@pragma("wasm:import", r"component._import82")
external i2.WasmI32 _import82(i2.WasmI64 p0);
@pragma("wasm:import", r"component._import83")
external i2.WasmI32 _import83(i2.WasmI64 p0);

final class _Imported$8 implements i11.MonotonicClock {
  const _Imported$8();
  @override
  int now() {
    final tmp0 = _import80();
    return tmp0.toInt();
  }

  @override
  int getResolution() {
    final tmp0 = _import81();
    return tmp0.toInt();
  }

  @override
  Future<void> waitUntil({required int when}) async {
    await i0.createSubtask(_import82(i2.WasmI64.fromInt(when))).completion;
  }

  @override
  Future<void> waitFor({required int howLong}) async {
    await i0.createSubtask(_import83(i2.WasmI64.fromInt(howLong))).completion;
  }
}

@pragma("wasm:import", r"component._import84")
external i2.WasmVoid _import84(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import85")
external i2.WasmI64 _import85();

final class _Imported$9 implements i11.SystemClock {
  const _Imported$9();
  @override
  ({int seconds, int nanoseconds}) now() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(16));
    _import84(tmp0);
    final tmp1 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);
    final tmp3 = (seconds: tmp1.toInt(), nanoseconds: tmp2.toIntUnsigned());
    i0.dartFree(tmp0, const i2.WasmI32(16), const i2.WasmI32(8));
    return tmp3;
  }

  @override
  int getResolution() {
    final tmp0 = _import85();
    return tmp0.toInt();
  }
}

@pragma('wasm:import', 'component.stream81.new')
external i2.WasmI64 _streamNew81();
@pragma('wasm:import', 'component.stream81.read')
external i2.WasmI32 _streamRead81(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream81.write')
external i2.WasmI32 _streamWrite81(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream81.drop-readable')
external i2.WasmVoid _streamDropReadable81(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream81.drop-writable')
external i2.WasmVoid _streamDropWritable81(i2.WasmI32 stream);

final class _Vtable81 implements i0.StreamVtable<i4.Uint8List> {
  const _Vtable81();

  @override
  int get elementSize => 1;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(1), (size * 1).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 1).toWasmI32(),
      const i2.WasmI32(1),
    );
  }

  @override
  void writeToBuffer(int address, i4.Uint8List elements) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      i0.memory.storeInt8(
        wasmAddress.toIntUnsigned(),
        i2.WasmI32.uint8FromInt(element),
        offset: 0,
      );
    }
  }

  @override
  i4.Uint8List readFromBuffer(int address, int count) {
    final typedList = i4.Uint8List(count);
    for (var i = 0; i < count; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 1);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);

      typedList[i] = tmp0.toIntUnsigned();
    }
    return typedList;
  }

  @override
  int newStream() => _streamNew81().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable81(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable81(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead81(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite81(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma('wasm:import', 'component.future83.new')
external i2.WasmI64 _futureNew83();
@pragma('wasm:import', 'component.future83.write')
external i2.WasmI32 _futureWrite83(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future83.read')
external i2.WasmI32 _futureRead83(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future83.drop-readable')
external i2.WasmVoid _futureDropReadable83(i2.WasmI32 future);
@pragma('wasm:import', 'component.future83.drop-writable')
external i2.WasmVoid _futureDropWritable83(i2.WasmI32 future);

final class _Vtable83
    implements i0.FutureVtable<i0.Result<void, i12.TypesErrorCode>> {
  const _Vtable83();

  @override
  int newFuture() => _futureNew83().toInt();

  @override
  int read(int future, int buffer) {
    return _futureRead83(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  int write(int future, int buffer) {
    return _futureWrite83(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  void dropRead(int future) {
    _futureDropReadable83(i2.WasmI32.fromInt(future));
  }

  @override
  void dropWrite(int future) {
    _futureDropWritable83(i2.WasmI32.fromInt(future));
  }

  @override
  int allocateBuffer() {
    return i0
        .mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20))
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, {required bool containsValue}) {
    if (containsValue) {
      final ptr = i2.WasmI32.fromInt(address);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);
      switch (tmp0) {
        case 0:
          break;
        case 1:
          final tmp1 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 4);
          switch (tmp1) {
            case 0:
              break;
            case 1:
              break;
            case 2:
              break;
            case 3:
              break;
            case 4:
              break;
            case 5:
              break;
            case 6:
              break;
            case 7:
              break;
            case 8:
              break;
            case 9:
              break;
            case 10:
              break;
            case 11:
              break;
            case 12:
              break;
            case 13:
              break;
            case 14:
              break;
            case 15:
              break;
            case 16:
              break;
            case 17:
              break;
            case 18:
              break;
            case 19:
              break;
            case 20:
              break;
            case 21:
              break;
            case 22:
              break;
            case 23:
              break;
            case 24:
              break;
            case 25:
              break;
            case 26:
              break;
            case 27:
              break;
            case 28:
              break;
            case 29:
              break;
            case 30:
              break;
            case 31:
              break;
            case 32:
              break;
            case 33:
              break;
            case 34:
              break;
            case 35:
              break;
            case 36:
              final tmp2 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 8);
              switch (tmp2) {
                case 0:
                  break;
                case 1:
                  final tmp3 = i0.memory.loadInt32(
                    ptr.toIntUnsigned(),
                    offset: 12,
                  );
                  final tmp4 = i0.memory.loadInt32(
                    ptr.toIntUnsigned(),
                    offset: 16,
                  );
                  i0.AllocatedString(tmp3, tmp4).free();
                  break;
              }
              break;
          }
          break;
      }
    }
    i0.dartFree(address.toWasmI32(), const i2.WasmI32(20), const i2.WasmI32(4));
  }

  @override
  void store(int address, i0.Result<void, i12.TypesErrorCode> value) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    switch (value) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        switch (value) {
          case i12.TypesErrorCodeAccess():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(0),
              offset: 4,
            );

          case i12.TypesErrorCodeAlready():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(1),
              offset: 4,
            );

          case i12.TypesErrorCodeBadDescriptor():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(2),
              offset: 4,
            );

          case i12.TypesErrorCodeBusy():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(3),
              offset: 4,
            );

          case i12.TypesErrorCodeDeadlock():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(4),
              offset: 4,
            );

          case i12.TypesErrorCodeQuota():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(5),
              offset: 4,
            );

          case i12.TypesErrorCodeExist():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(6),
              offset: 4,
            );

          case i12.TypesErrorCodeFileTooLarge():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(7),
              offset: 4,
            );

          case i12.TypesErrorCodeIllegalByteSequence():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(8),
              offset: 4,
            );

          case i12.TypesErrorCodeInProgress():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(9),
              offset: 4,
            );

          case i12.TypesErrorCodeInterrupted():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(10),
              offset: 4,
            );

          case i12.TypesErrorCodeInvalid():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(11),
              offset: 4,
            );

          case i12.TypesErrorCodeIo():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(12),
              offset: 4,
            );

          case i12.TypesErrorCodeIsDirectory():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(13),
              offset: 4,
            );

          case i12.TypesErrorCodeLoop():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(14),
              offset: 4,
            );

          case i12.TypesErrorCodeTooManyLinks():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(15),
              offset: 4,
            );

          case i12.TypesErrorCodeMessageSize():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(16),
              offset: 4,
            );

          case i12.TypesErrorCodeNameTooLong():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(17),
              offset: 4,
            );

          case i12.TypesErrorCodeNoDevice():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(18),
              offset: 4,
            );

          case i12.TypesErrorCodeNoEntry():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(19),
              offset: 4,
            );

          case i12.TypesErrorCodeNoLock():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(20),
              offset: 4,
            );

          case i12.TypesErrorCodeInsufficientMemory():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(21),
              offset: 4,
            );

          case i12.TypesErrorCodeInsufficientSpace():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(22),
              offset: 4,
            );

          case i12.TypesErrorCodeNotDirectory():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(23),
              offset: 4,
            );

          case i12.TypesErrorCodeNotEmpty():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(24),
              offset: 4,
            );

          case i12.TypesErrorCodeNotRecoverable():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(25),
              offset: 4,
            );

          case i12.TypesErrorCodeUnsupported():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(26),
              offset: 4,
            );

          case i12.TypesErrorCodeNoTty():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(27),
              offset: 4,
            );

          case i12.TypesErrorCodeNoSuchDevice():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(28),
              offset: 4,
            );

          case i12.TypesErrorCodeOverflow():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(29),
              offset: 4,
            );

          case i12.TypesErrorCodeNotPermitted():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(30),
              offset: 4,
            );

          case i12.TypesErrorCodePipe():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(31),
              offset: 4,
            );

          case i12.TypesErrorCodeReadOnly():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(32),
              offset: 4,
            );

          case i12.TypesErrorCodeInvalidSeek():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(33),
              offset: 4,
            );

          case i12.TypesErrorCodeTextFileBusy():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(34),
              offset: 4,
            );

          case i12.TypesErrorCodeCrossDevice():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(35),
              offset: 4,
            );

          case i12.TypesErrorCodeOther(payload: final value):
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(36),
              offset: 4,
            );
            final tmp1 = value;
            if (tmp1.hasValue) {
              final value = tmp1.requireValue();
              i0.memory.storeInt8(
                wasmAddress.toIntUnsigned(),
                const i2.WasmI32(1),
                offset: 8,
              );
              final tmp0 = i0.AllocatedString.allocateUtf16(value);
              i0.memory.storeInt32(
                wasmAddress.toIntUnsigned(),
                tmp0.packedLength,
                offset: 16,
              );
              i0.memory.storeInt32(
                wasmAddress.toIntUnsigned(),
                tmp0.ptr,
                offset: 12,
              );
            } else {
              i0.memory.storeInt8(
                wasmAddress.toIntUnsigned(),
                const i2.WasmI32(0),
                offset: 8,
              );
            }
        }
    }
  }

  @override
  i0.Result<void, i12.TypesErrorCode> load(int address) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    final tmp0 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp7;
    if (tmp0.toBool()) {
      final tmp1 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp6;
      switch (tmp1.toIntUnsigned()) {
        case 0:
          tmp6 = i12.TypesErrorCodeAccess();
        case 1:
          tmp6 = i12.TypesErrorCodeAlready();
        case 2:
          tmp6 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp6 = i12.TypesErrorCodeBusy();
        case 4:
          tmp6 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp6 = i12.TypesErrorCodeQuota();
        case 6:
          tmp6 = i12.TypesErrorCodeExist();
        case 7:
          tmp6 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp6 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp6 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp6 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp6 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp6 = i12.TypesErrorCodeIo();
        case 13:
          tmp6 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp6 = i12.TypesErrorCodeLoop();
        case 15:
          tmp6 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp6 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp6 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp6 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp6 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp6 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp6 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp6 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp6 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp6 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp6 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp6 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp6 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp6 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp6 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp6 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp6 = i12.TypesErrorCodePipe();
        case 32:
          tmp6 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp6 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp6 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp6 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp2 = i0.memory.loadUint8(
            wasmAddress.toIntUnsigned(),
            offset: 8,
          );
          final i0.Option<String> tmp5;
          if (tmp2.toBool()) {
            final tmp3 = i0.memory.loadInt32(
              wasmAddress.toIntUnsigned(),
              offset: 12,
            );
            final tmp4 = i0.memory.loadInt32(
              wasmAddress.toIntUnsigned(),
              offset: 16,
            );

            tmp5 = .some(i0.AllocatedString.read(tmp3, tmp4));
          } else {
            tmp5 = .none;
          }

          tmp6 = i12.TypesErrorCodeOther(tmp5);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp7 = .error(tmp6);
    } else {
      tmp7 = .ok(null);
    }

    return tmp7;
  }
}

@pragma('wasm:import', 'component.stream87.new')
external i2.WasmI64 _streamNew87();
@pragma('wasm:import', 'component.stream87.read')
external i2.WasmI32 _streamRead87(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream87.write')
external i2.WasmI32 _streamWrite87(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream87.drop-readable')
external i2.WasmVoid _streamDropReadable87(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream87.drop-writable')
external i2.WasmVoid _streamDropWritable87(i2.WasmI32 stream);

final class _Vtable87
    implements
        i0.StreamVtable<List<({i12.TypesDescriptorType type, String name})>> {
  const _Vtable87();

  @override
  int get elementSize => 24;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(4), (size * 24).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    for (var i = start; i < end; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 24);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);
      switch (tmp0) {
        case 0:
          break;
        case 1:
          break;
        case 2:
          break;
        case 3:
          break;
        case 4:
          break;
        case 5:
          break;
        case 6:
          break;
        case 7:
          final tmp1 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 4);
          switch (tmp1) {
            case 0:
              break;
            case 1:
              final tmp2 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 8);
              final tmp3 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 12);
              i0.AllocatedString(tmp2, tmp3).free();
              break;
          }
          break;
      }
      final tmp4 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 16);
      final tmp5 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 20);
      i0.AllocatedString(tmp4, tmp5).free();
    }

    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 24).toWasmI32(),
      const i2.WasmI32(4),
    );
  }

  @override
  void writeToBuffer(
    int address,
    List<({i12.TypesDescriptorType type, String name})> elements,
  ) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      switch (element.type) {
        case i12.TypesDescriptorTypeBlockDevice():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(0),
            offset: 0,
          );

        case i12.TypesDescriptorTypeCharacterDevice():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(1),
            offset: 0,
          );

        case i12.TypesDescriptorTypeDirectory():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(2),
            offset: 0,
          );

        case i12.TypesDescriptorTypeFifo():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(3),
            offset: 0,
          );

        case i12.TypesDescriptorTypeSymbolicLink():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(4),
            offset: 0,
          );

        case i12.TypesDescriptorTypeRegularFile():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(5),
            offset: 0,
          );

        case i12.TypesDescriptorTypeSocket():
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(6),
            offset: 0,
          );

        case i12.TypesDescriptorTypeOther(payload: final value):
          i0.memory.storeInt8(
            wasmAddress.toIntUnsigned(),
            const i2.WasmI32(7),
            offset: 0,
          );
          final tmp1 = value;
          if (tmp1.hasValue) {
            final value = tmp1.requireValue();
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(1),
              offset: 4,
            );
            final tmp0 = i0.AllocatedString.allocateUtf16(value);
            i0.memory.storeInt32(
              wasmAddress.toIntUnsigned(),
              tmp0.packedLength,
              offset: 12,
            );
            i0.memory.storeInt32(
              wasmAddress.toIntUnsigned(),
              tmp0.ptr,
              offset: 8,
            );
          } else {
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(0),
              offset: 4,
            );
          }
      }
      final tmp2 = i0.AllocatedString.allocateUtf16(element.name);
      i0.memory.storeInt32(
        wasmAddress.toIntUnsigned(),
        tmp2.packedLength,
        offset: 20,
      );
      i0.memory.storeInt32(wasmAddress.toIntUnsigned(), tmp2.ptr, offset: 16);
    }
  }

  @override
  List<({i12.TypesDescriptorType type, String name})> readFromBuffer(
    int address,
    int count,
  ) {
    return List.generate(count, (i) {
      final ptr = i2.WasmI32.fromInt(address + i * 24);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);
      final i12.TypesDescriptorType tmp5;
      switch (tmp0.toIntUnsigned()) {
        case 0:
          tmp5 = i12.TypesDescriptorTypeBlockDevice();
        case 1:
          tmp5 = i12.TypesDescriptorTypeCharacterDevice();
        case 2:
          tmp5 = i12.TypesDescriptorTypeDirectory();
        case 3:
          tmp5 = i12.TypesDescriptorTypeFifo();
        case 4:
          tmp5 = i12.TypesDescriptorTypeSymbolicLink();
        case 5:
          tmp5 = i12.TypesDescriptorTypeRegularFile();
        case 6:
          tmp5 = i12.TypesDescriptorTypeSocket();
        case 7:
          final tmp1 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 4);
          final i0.Option<String> tmp4;
          if (tmp1.toBool()) {
            final tmp2 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 8);
            final tmp3 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 12);

            tmp4 = .some(i0.AllocatedString.read(tmp2, tmp3));
          } else {
            tmp4 = .none;
          }

          tmp5 = i12.TypesDescriptorTypeOther(tmp4);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }
      final tmp6 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 16);
      final tmp7 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 20);
      final tmp8 = (type: tmp5, name: i0.AllocatedString.read(tmp6, tmp7));

      return tmp8;
    });
  }

  @override
  int newStream() => _streamNew87().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable87(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable87(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead87(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite87(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma("wasm:import", r"component._import101")
external i2.WasmVoid _import101(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import102")
external i2.WasmI32 _import102(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI64 p2);
@pragma("wasm:import", r"component._import103")
external i2.WasmI32 _import103(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import104")
external i2.WasmI32 _import104(
  i2.WasmI32 p0,
  i2.WasmI64 p1,
  i2.WasmI64 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
);
@pragma("wasm:import", r"component._import105")
external i2.WasmI32 _import105(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import106")
external i2.WasmI32 _import106(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import107")
external i2.WasmI32 _import107(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import108")
external i2.WasmI32 _import108(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import109")
external i2.WasmI32 _import109(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import110")
external i2.WasmVoid _import110(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import111")
external i2.WasmI32 _import111(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import112")
external i2.WasmI32 _import112(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
);
@pragma("wasm:import", r"component._import113")
external i2.WasmI32 _import113(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import114")
external i2.WasmI32 _import114(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
);
@pragma("wasm:import", r"component._import115")
external i2.WasmI32 _import115(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import116")
external i2.WasmI32 _import116(i2.WasmI32 p0, i2.WasmI32 p1);

@pragma('wasm:import', r'component._drop$79')
external i2.WasmVoid _drop$79Raw(i2.WasmI32 handle);

void _drop$79(int handle) {
  _drop$79Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import117")
external i2.WasmI32 _import117(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import119")
external i2.WasmI32 _import119(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
);
@pragma("wasm:import", r"component._import120")
external i2.WasmI32 _import120(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
);
@pragma("wasm:import", r"component._import121")
external i2.WasmI32 _import121(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import122")
external i2.WasmI32 _import122(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import123")
external i2.WasmI32 _import123(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
);
@pragma("wasm:import", r"component._import124")
external i2.WasmI32 _import124(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import125")
external i2.WasmI32 _import125(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import126")
external i2.WasmI32 _import126(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
);

final class _Imported$11 implements i12.Types {
  const _Imported$11();
  @override
  (Stream<i4.Uint8List>, Future<i0.Result<void, i12.TypesErrorCode>>)
  methodDescriptorReadViaStream({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required int offset,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import101(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(offset),
      tmp0,
    );
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.ReadableStream(tmp1.toIntUnsigned(), const _Vtable81());
    final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
    final tmp4 = i0.readFuture(const _Vtable83(), tmp3.toIntUnsigned());
    final tmp5 = (tmp2, tmp4);
    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp5;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorWriteViaStream({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required Stream<i4.Uint8List> data,
    required int offset,
  }) {
    final tmp0 = i0.newReadableStream(const _Vtable81(), data).toWasmI32();
    final tmp1 = _import102(
      i2.WasmI32.fromInt(self.handle),
      tmp0,
      i2.WasmI64.fromInt(offset),
    );
    final tmp2 = i0.readFuture(const _Vtable83(), tmp1.toIntUnsigned());
    return tmp2;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorAppendViaStream({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required Stream<i4.Uint8List> data,
  }) {
    final tmp0 = i0.newReadableStream(const _Vtable81(), data).toWasmI32();
    final tmp1 = _import103(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp2 = i0.readFuture(const _Vtable83(), tmp1.toIntUnsigned());
    return tmp2;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorAdvise({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required int offset,
    required int length,
    required i12.TypesAdvice advice,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(
          _import104(
            i2.WasmI32.fromInt(self.handle),
            i2.WasmI64.fromInt(offset),
            i2.WasmI64.fromInt(length),
            advice.index.toWasmI32(),
            tmp0,
          ),
        )
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i12.TypesErrorCodeAccess();
        case 1:
          tmp7 = i12.TypesErrorCodeAlready();
        case 2:
          tmp7 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp7 = i12.TypesErrorCodeBusy();
        case 4:
          tmp7 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp7 = i12.TypesErrorCodeQuota();
        case 6:
          tmp7 = i12.TypesErrorCodeExist();
        case 7:
          tmp7 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp7 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp7 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp7 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp7 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp7 = i12.TypesErrorCodeIo();
        case 13:
          tmp7 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp7 = i12.TypesErrorCodeLoop();
        case 15:
          tmp7 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp7 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp7 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp7 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp7 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp7 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp7 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp7 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp7 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp7 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp7 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp7 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp7 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp7 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp7 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp7 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp7 = i12.TypesErrorCodePipe();
        case 32:
          tmp7 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp7 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp7 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp7 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i12.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorSyncData({
    required i0.Borrowed<i12.TypesDescriptor> self,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import105(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i12.TypesErrorCodeAccess();
        case 1:
          tmp7 = i12.TypesErrorCodeAlready();
        case 2:
          tmp7 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp7 = i12.TypesErrorCodeBusy();
        case 4:
          tmp7 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp7 = i12.TypesErrorCodeQuota();
        case 6:
          tmp7 = i12.TypesErrorCodeExist();
        case 7:
          tmp7 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp7 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp7 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp7 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp7 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp7 = i12.TypesErrorCodeIo();
        case 13:
          tmp7 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp7 = i12.TypesErrorCodeLoop();
        case 15:
          tmp7 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp7 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp7 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp7 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp7 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp7 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp7 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp7 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp7 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp7 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp7 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp7 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp7 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp7 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp7 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp7 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp7 = i12.TypesErrorCodePipe();
        case 32:
          tmp7 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp7 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp7 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp7 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i12.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  Future<i0.Result<i12.TypesDescriptorFlags, i12.TypesErrorCode>>
  methodDescriptorGetFlags({
    required i0.Borrowed<i12.TypesDescriptor> self,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import106(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i12.TypesDescriptorFlags, i12.TypesErrorCode> tmp10;
    if (tmp1.toBool()) {
      final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp9;
      switch (tmp4.toIntUnsigned()) {
        case 0:
          tmp9 = i12.TypesErrorCodeAccess();
        case 1:
          tmp9 = i12.TypesErrorCodeAlready();
        case 2:
          tmp9 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp9 = i12.TypesErrorCodeBusy();
        case 4:
          tmp9 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp9 = i12.TypesErrorCodeQuota();
        case 6:
          tmp9 = i12.TypesErrorCodeExist();
        case 7:
          tmp9 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp9 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp9 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp9 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp9 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp9 = i12.TypesErrorCodeIo();
        case 13:
          tmp9 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp9 = i12.TypesErrorCodeLoop();
        case 15:
          tmp9 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp9 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp9 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp9 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp9 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp9 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp9 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp9 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp9 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp9 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp9 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp9 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp9 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp9 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp9 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp9 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp9 = i12.TypesErrorCodePipe();
        case 32:
          tmp9 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp9 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp9 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp9 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp8;
          if (tmp5.toBool()) {
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp8 = .some(i0.AllocatedString.read(tmp6, tmp7));
          } else {
            tmp8 = .none;
          }

          tmp9 = i12.TypesErrorCodeOther(tmp8);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i12.TypesDescriptorFlags(tmp2.toIntUnsigned());

      tmp10 = .ok(tmp3);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  Future<i0.Result<i12.TypesDescriptorType, i12.TypesErrorCode>>
  methodDescriptorGetType({
    required i0.Borrowed<i12.TypesDescriptor> self,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import107(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i12.TypesDescriptorType, i12.TypesErrorCode> tmp14;
    if (tmp1.toBool()) {
      final tmp8 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp13;
      switch (tmp8.toIntUnsigned()) {
        case 0:
          tmp13 = i12.TypesErrorCodeAccess();
        case 1:
          tmp13 = i12.TypesErrorCodeAlready();
        case 2:
          tmp13 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp13 = i12.TypesErrorCodeBusy();
        case 4:
          tmp13 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp13 = i12.TypesErrorCodeQuota();
        case 6:
          tmp13 = i12.TypesErrorCodeExist();
        case 7:
          tmp13 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp13 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp13 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp13 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp13 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp13 = i12.TypesErrorCodeIo();
        case 13:
          tmp13 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp13 = i12.TypesErrorCodeLoop();
        case 15:
          tmp13 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp13 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp13 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp13 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp13 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp13 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp13 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp13 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp13 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp13 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp13 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp13 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp13 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp13 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp13 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp13 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp13 = i12.TypesErrorCodePipe();
        case 32:
          tmp13 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp13 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp13 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp13 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp9 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp12;
          if (tmp9.toBool()) {
            final tmp10 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp11 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp12 = .some(i0.AllocatedString.read(tmp10, tmp11));
          } else {
            tmp12 = .none;
          }

          tmp13 = i12.TypesErrorCodeOther(tmp12);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp14 = .error(tmp13);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesDescriptorType tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i12.TypesDescriptorTypeBlockDevice();
        case 1:
          tmp7 = i12.TypesDescriptorTypeCharacterDevice();
        case 2:
          tmp7 = i12.TypesDescriptorTypeDirectory();
        case 3:
          tmp7 = i12.TypesDescriptorTypeFifo();
        case 4:
          tmp7 = i12.TypesDescriptorTypeSymbolicLink();
        case 5:
          tmp7 = i12.TypesDescriptorTypeRegularFile();
        case 6:
          tmp7 = i12.TypesDescriptorTypeSocket();
        case 7:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i12.TypesDescriptorTypeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp14 = .ok(tmp7);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp14;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorSetSize({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required int size,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(
          _import108(
            i2.WasmI32.fromInt(self.handle),
            i2.WasmI64.fromInt(size),
            tmp0,
          ),
        )
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i12.TypesErrorCodeAccess();
        case 1:
          tmp7 = i12.TypesErrorCodeAlready();
        case 2:
          tmp7 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp7 = i12.TypesErrorCodeBusy();
        case 4:
          tmp7 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp7 = i12.TypesErrorCodeQuota();
        case 6:
          tmp7 = i12.TypesErrorCodeExist();
        case 7:
          tmp7 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp7 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp7 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp7 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp7 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp7 = i12.TypesErrorCodeIo();
        case 13:
          tmp7 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp7 = i12.TypesErrorCodeLoop();
        case 15:
          tmp7 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp7 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp7 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp7 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp7 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp7 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp7 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp7 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp7 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp7 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp7 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp7 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp7 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp7 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp7 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp7 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp7 = i12.TypesErrorCodePipe();
        case 32:
          tmp7 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp7 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp7 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp7 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i12.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorSetTimes({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i12.TypesNewTimestamp dataAccessTimestamp,
    required i12.TypesNewTimestamp dataModificationTimestamp,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(56));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    switch (dataAccessTimestamp) {
      case i12.TypesNewTimestampNoChange():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i12.TypesNewTimestampNow():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );

      case i12.TypesNewTimestampTimestamp(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
          const i2.WasmI32(2),
          offset: 0,
        );
        i0.memory.storeInt64(
          (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
          i2.WasmI64.fromInt(value.seconds),
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.nanoseconds),
          offset: 16,
        );
    }
    switch (dataModificationTimestamp) {
      case i12.TypesNewTimestampNoChange():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(32)).toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i12.TypesNewTimestampNow():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(32)).toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );

      case i12.TypesNewTimestampTimestamp(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(32)).toIntUnsigned(),
          const i2.WasmI32(2),
          offset: 0,
        );
        i0.memory.storeInt64(
          (tmp0 + const i2.WasmI32(32)).toIntUnsigned(),
          i2.WasmI64.fromInt(value.seconds),
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(32)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.nanoseconds),
          offset: 16,
        );
    }
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import109(tmp0, tmp1)).completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp9;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i12.TypesErrorCodeAccess();
        case 1:
          tmp8 = i12.TypesErrorCodeAlready();
        case 2:
          tmp8 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp8 = i12.TypesErrorCodeBusy();
        case 4:
          tmp8 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp8 = i12.TypesErrorCodeQuota();
        case 6:
          tmp8 = i12.TypesErrorCodeExist();
        case 7:
          tmp8 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp8 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp8 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp8 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp8 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp8 = i12.TypesErrorCodeIo();
        case 13:
          tmp8 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp8 = i12.TypesErrorCodeLoop();
        case 15:
          tmp8 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp8 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp8 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp8 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp8 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp8 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp8 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp8 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp8 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp8 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp8 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp8 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp8 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp8 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp8 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp8 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp8 = i12.TypesErrorCodePipe();
        case 32:
          tmp8 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp8 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp8 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp8 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp4 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i12.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      tmp9 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(56), const i2.WasmI32(8));
    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  (
    Stream<List<({i12.TypesDescriptorType type, String name})>>,
    Future<i0.Result<void, i12.TypesErrorCode>>,
  )
  methodDescriptorReadDirectory({
    required i0.Borrowed<i12.TypesDescriptor> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import110(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.ReadableStream(tmp1.toIntUnsigned(), const _Vtable87());
    final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
    final tmp4 = i0.readFuture(const _Vtable83(), tmp3.toIntUnsigned());
    final tmp5 = (tmp2, tmp4);
    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp5;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorSync({
    required i0.Borrowed<i12.TypesDescriptor> self,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import111(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i12.TypesErrorCodeAccess();
        case 1:
          tmp7 = i12.TypesErrorCodeAlready();
        case 2:
          tmp7 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp7 = i12.TypesErrorCodeBusy();
        case 4:
          tmp7 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp7 = i12.TypesErrorCodeQuota();
        case 6:
          tmp7 = i12.TypesErrorCodeExist();
        case 7:
          tmp7 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp7 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp7 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp7 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp7 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp7 = i12.TypesErrorCodeIo();
        case 13:
          tmp7 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp7 = i12.TypesErrorCodeLoop();
        case 15:
          tmp7 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp7 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp7 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp7 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp7 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp7 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp7 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp7 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp7 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp7 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp7 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp7 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp7 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp7 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp7 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp7 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp7 = i12.TypesErrorCodePipe();
        case 32:
          tmp7 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp7 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp7 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp7 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i12.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>>
  methodDescriptorCreateDirectoryAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required String path,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(path);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(
          _import112(
            i2.WasmI32.fromInt(self.handle),
            tmp0.ptr,
            tmp0.packedLength,
            tmp1,
          ),
        )
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp9;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i12.TypesErrorCodeAccess();
        case 1:
          tmp8 = i12.TypesErrorCodeAlready();
        case 2:
          tmp8 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp8 = i12.TypesErrorCodeBusy();
        case 4:
          tmp8 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp8 = i12.TypesErrorCodeQuota();
        case 6:
          tmp8 = i12.TypesErrorCodeExist();
        case 7:
          tmp8 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp8 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp8 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp8 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp8 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp8 = i12.TypesErrorCodeIo();
        case 13:
          tmp8 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp8 = i12.TypesErrorCodeLoop();
        case 15:
          tmp8 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp8 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp8 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp8 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp8 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp8 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp8 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp8 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp8 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp8 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp8 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp8 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp8 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp8 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp8 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp8 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp8 = i12.TypesErrorCodePipe();
        case 32:
          tmp8 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp8 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp8 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp8 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp4 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i12.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      tmp9 = .ok(null);
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  Future<
    i0.Result<
      ({
        i12.TypesDescriptorType type,
        int linkCount,
        int size,
        i0.Option<({int seconds, int nanoseconds})> dataAccessTimestamp,
        i0.Option<({int seconds, int nanoseconds})> dataModificationTimestamp,
        i0.Option<({int seconds, int nanoseconds})> statusChangeTimestamp,
      }),
      i12.TypesErrorCode
    >
  >
  methodDescriptorStat({required i0.Borrowed<i12.TypesDescriptor> self}) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(112));
    await i0
        .createSubtask(_import113(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<
      ({
        i12.TypesDescriptorType type,
        int linkCount,
        int size,
        i0.Option<({int seconds, int nanoseconds})> dataAccessTimestamp,
        i0.Option<({int seconds, int nanoseconds})> dataModificationTimestamp,
        i0.Option<({int seconds, int nanoseconds})> statusChangeTimestamp,
      }),
      i12.TypesErrorCode
    >
    tmp32;
    if (tmp1.toBool()) {
      final tmp26 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i12.TypesErrorCode tmp31;
      switch (tmp26.toIntUnsigned()) {
        case 0:
          tmp31 = i12.TypesErrorCodeAccess();
        case 1:
          tmp31 = i12.TypesErrorCodeAlready();
        case 2:
          tmp31 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp31 = i12.TypesErrorCodeBusy();
        case 4:
          tmp31 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp31 = i12.TypesErrorCodeQuota();
        case 6:
          tmp31 = i12.TypesErrorCodeExist();
        case 7:
          tmp31 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp31 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp31 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp31 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp31 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp31 = i12.TypesErrorCodeIo();
        case 13:
          tmp31 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp31 = i12.TypesErrorCodeLoop();
        case 15:
          tmp31 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp31 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp31 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp31 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp31 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp31 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp31 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp31 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp31 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp31 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp31 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp31 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp31 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp31 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp31 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp31 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp31 = i12.TypesErrorCodePipe();
        case 32:
          tmp31 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp31 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp31 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp31 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp27 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp30;
          if (tmp27.toBool()) {
            final tmp28 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp29 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp30 = .some(i0.AllocatedString.read(tmp28, tmp29));
          } else {
            tmp30 = .none;
          }

          tmp31 = i12.TypesErrorCodeOther(tmp30);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp32 = .error(tmp31);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i12.TypesDescriptorType tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i12.TypesDescriptorTypeBlockDevice();
        case 1:
          tmp7 = i12.TypesDescriptorTypeCharacterDevice();
        case 2:
          tmp7 = i12.TypesDescriptorTypeDirectory();
        case 3:
          tmp7 = i12.TypesDescriptorTypeFifo();
        case 4:
          tmp7 = i12.TypesDescriptorTypeSymbolicLink();
        case 5:
          tmp7 = i12.TypesDescriptorTypeRegularFile();
        case 6:
          tmp7 = i12.TypesDescriptorTypeSocket();
        case 7:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i12.TypesDescriptorTypeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }
      final tmp8 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 24);
      final tmp9 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 32);
      final tmp10 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 40);
      final i0.Option<({int seconds, int nanoseconds})> tmp14;
      if (tmp10.toBool()) {
        final tmp11 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 48);
        final tmp12 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 56);
        final tmp13 = (
          seconds: tmp11.toInt(),
          nanoseconds: tmp12.toIntUnsigned(),
        );

        tmp14 = .some(tmp13);
      } else {
        tmp14 = .none;
      }

      final tmp15 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 64);
      final i0.Option<({int seconds, int nanoseconds})> tmp19;
      if (tmp15.toBool()) {
        final tmp16 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 72);
        final tmp17 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 80);
        final tmp18 = (
          seconds: tmp16.toInt(),
          nanoseconds: tmp17.toIntUnsigned(),
        );

        tmp19 = .some(tmp18);
      } else {
        tmp19 = .none;
      }

      final tmp20 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 88);
      final i0.Option<({int seconds, int nanoseconds})> tmp24;
      if (tmp20.toBool()) {
        final tmp21 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 96);
        final tmp22 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 104);
        final tmp23 = (
          seconds: tmp21.toInt(),
          nanoseconds: tmp22.toIntUnsigned(),
        );

        tmp24 = .some(tmp23);
      } else {
        tmp24 = .none;
      }

      final tmp25 = (
        type: tmp7,
        linkCount: tmp8.toInt(),
        size: tmp9.toInt(),
        dataAccessTimestamp: tmp14,
        dataModificationTimestamp: tmp19,
        statusChangeTimestamp: tmp24,
      );

      tmp32 = .ok(tmp25);
    }

    i0.dartFree(tmp0, const i2.WasmI32(112), const i2.WasmI32(8));
    return tmp32;
  }

  @override
  Future<
    i0.Result<
      ({
        i12.TypesDescriptorType type,
        int linkCount,
        int size,
        i0.Option<({int seconds, int nanoseconds})> dataAccessTimestamp,
        i0.Option<({int seconds, int nanoseconds})> dataModificationTimestamp,
        i0.Option<({int seconds, int nanoseconds})> statusChangeTimestamp,
      }),
      i12.TypesErrorCode
    >
  >
  methodDescriptorStatAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i12.TypesPathFlags pathFlags,
    required String path,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(path);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(112));
    await i0
        .createSubtask(
          _import114(
            i2.WasmI32.fromInt(self.handle),
            pathFlags.toWasmI32(),
            tmp0.ptr,
            tmp0.packedLength,
            tmp1,
          ),
        )
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<
      ({
        i12.TypesDescriptorType type,
        int linkCount,
        int size,
        i0.Option<({int seconds, int nanoseconds})> dataAccessTimestamp,
        i0.Option<({int seconds, int nanoseconds})> dataModificationTimestamp,
        i0.Option<({int seconds, int nanoseconds})> statusChangeTimestamp,
      }),
      i12.TypesErrorCode
    >
    tmp33;
    if (tmp2.toBool()) {
      final tmp27 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
      final i12.TypesErrorCode tmp32;
      switch (tmp27.toIntUnsigned()) {
        case 0:
          tmp32 = i12.TypesErrorCodeAccess();
        case 1:
          tmp32 = i12.TypesErrorCodeAlready();
        case 2:
          tmp32 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp32 = i12.TypesErrorCodeBusy();
        case 4:
          tmp32 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp32 = i12.TypesErrorCodeQuota();
        case 6:
          tmp32 = i12.TypesErrorCodeExist();
        case 7:
          tmp32 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp32 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp32 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp32 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp32 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp32 = i12.TypesErrorCodeIo();
        case 13:
          tmp32 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp32 = i12.TypesErrorCodeLoop();
        case 15:
          tmp32 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp32 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp32 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp32 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp32 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp32 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp32 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp32 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp32 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp32 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp32 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp32 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp32 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp32 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp32 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp32 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp32 = i12.TypesErrorCodePipe();
        case 32:
          tmp32 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp32 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp32 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp32 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp28 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp31;
          if (tmp28.toBool()) {
            final tmp29 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);
            final tmp30 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 20);

            tmp31 = .some(i0.AllocatedString.read(tmp29, tmp30));
          } else {
            tmp31 = .none;
          }

          tmp32 = i12.TypesErrorCodeOther(tmp31);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp33 = .error(tmp32);
    } else {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
      final i12.TypesDescriptorType tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i12.TypesDescriptorTypeBlockDevice();
        case 1:
          tmp8 = i12.TypesDescriptorTypeCharacterDevice();
        case 2:
          tmp8 = i12.TypesDescriptorTypeDirectory();
        case 3:
          tmp8 = i12.TypesDescriptorTypeFifo();
        case 4:
          tmp8 = i12.TypesDescriptorTypeSymbolicLink();
        case 5:
          tmp8 = i12.TypesDescriptorTypeRegularFile();
        case 6:
          tmp8 = i12.TypesDescriptorTypeSocket();
        case 7:
          final tmp4 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i12.TypesDescriptorTypeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }
      final tmp9 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 24);
      final tmp10 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 32);
      final tmp11 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 40);
      final i0.Option<({int seconds, int nanoseconds})> tmp15;
      if (tmp11.toBool()) {
        final tmp12 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 48);
        final tmp13 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 56);
        final tmp14 = (
          seconds: tmp12.toInt(),
          nanoseconds: tmp13.toIntUnsigned(),
        );

        tmp15 = .some(tmp14);
      } else {
        tmp15 = .none;
      }

      final tmp16 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 64);
      final i0.Option<({int seconds, int nanoseconds})> tmp20;
      if (tmp16.toBool()) {
        final tmp17 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 72);
        final tmp18 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 80);
        final tmp19 = (
          seconds: tmp17.toInt(),
          nanoseconds: tmp18.toIntUnsigned(),
        );

        tmp20 = .some(tmp19);
      } else {
        tmp20 = .none;
      }

      final tmp21 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 88);
      final i0.Option<({int seconds, int nanoseconds})> tmp25;
      if (tmp21.toBool()) {
        final tmp22 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 96);
        final tmp23 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 104);
        final tmp24 = (
          seconds: tmp22.toInt(),
          nanoseconds: tmp23.toIntUnsigned(),
        );

        tmp25 = .some(tmp24);
      } else {
        tmp25 = .none;
      }

      final tmp26 = (
        type: tmp8,
        linkCount: tmp9.toInt(),
        size: tmp10.toInt(),
        dataAccessTimestamp: tmp15,
        dataModificationTimestamp: tmp20,
        statusChangeTimestamp: tmp25,
      );

      tmp33 = .ok(tmp26);
    }

    i0.dartFree(tmp1, const i2.WasmI32(112), const i2.WasmI32(8));
    return tmp33;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorSetTimesAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i12.TypesPathFlags pathFlags,
    required String path,
    required i12.TypesNewTimestamp dataAccessTimestamp,
    required i12.TypesNewTimestamp dataModificationTimestamp,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(64));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    i0.memory.storeInt8(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      pathFlags.toWasmI32(),
      offset: 0,
    );
    final tmp1 = i0.AllocatedString.allocateUtf16(path);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    switch (dataAccessTimestamp) {
      case i12.TypesNewTimestampNoChange():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i12.TypesNewTimestampNow():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );

      case i12.TypesNewTimestampTimestamp(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
          const i2.WasmI32(2),
          offset: 0,
        );
        i0.memory.storeInt64(
          (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
          i2.WasmI64.fromInt(value.seconds),
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.nanoseconds),
          offset: 16,
        );
    }
    switch (dataModificationTimestamp) {
      case i12.TypesNewTimestampNoChange():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(40)).toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i12.TypesNewTimestampNow():
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(40)).toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );

      case i12.TypesNewTimestampTimestamp(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(40)).toIntUnsigned(),
          const i2.WasmI32(2),
          offset: 0,
        );
        i0.memory.storeInt64(
          (tmp0 + const i2.WasmI32(40)).toIntUnsigned(),
          i2.WasmI64.fromInt(value.seconds),
          offset: 8,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(40)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.nanoseconds),
          offset: 16,
        );
    }
    var tmp2 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import115(tmp0, tmp2)).completion;
    final tmp3 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp10;
    if (tmp3.toBool()) {
      final tmp4 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp9;
      switch (tmp4.toIntUnsigned()) {
        case 0:
          tmp9 = i12.TypesErrorCodeAccess();
        case 1:
          tmp9 = i12.TypesErrorCodeAlready();
        case 2:
          tmp9 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp9 = i12.TypesErrorCodeBusy();
        case 4:
          tmp9 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp9 = i12.TypesErrorCodeQuota();
        case 6:
          tmp9 = i12.TypesErrorCodeExist();
        case 7:
          tmp9 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp9 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp9 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp9 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp9 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp9 = i12.TypesErrorCodeIo();
        case 13:
          tmp9 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp9 = i12.TypesErrorCodeLoop();
        case 15:
          tmp9 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp9 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp9 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp9 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp9 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp9 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp9 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp9 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp9 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp9 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp9 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp9 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp9 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp9 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp9 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp9 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp9 = i12.TypesErrorCodePipe();
        case 32:
          tmp9 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp9 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp9 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp9 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp5 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp8;
          if (tmp5.toBool()) {
            final tmp6 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 12);
            final tmp7 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 16);

            tmp8 = .some(i0.AllocatedString.read(tmp6, tmp7));
          } else {
            tmp8 = .none;
          }

          tmp9 = i12.TypesErrorCodeOther(tmp8);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      tmp10 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(64), const i2.WasmI32(8));
    i0.dartFree(tmp2, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorLinkAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i12.TypesPathFlags oldPathFlags,
    required String oldPath,
    required i0.Borrowed<i12.TypesDescriptor> newDescriptor,
    required String newPath,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(28));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    i0.memory.storeInt8(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      oldPathFlags.toWasmI32(),
      offset: 0,
    );
    final tmp1 = i0.AllocatedString.allocateUtf16(oldPath);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      i2.WasmI32.fromInt(newDescriptor.handle),
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(newPath);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(20)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(20)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );
    var tmp3 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import116(tmp0, tmp3)).completion;
    final tmp4 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp11;
    if (tmp4.toBool()) {
      final tmp5 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp10;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          tmp10 = i12.TypesErrorCodeAccess();
        case 1:
          tmp10 = i12.TypesErrorCodeAlready();
        case 2:
          tmp10 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp10 = i12.TypesErrorCodeBusy();
        case 4:
          tmp10 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp10 = i12.TypesErrorCodeQuota();
        case 6:
          tmp10 = i12.TypesErrorCodeExist();
        case 7:
          tmp10 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp10 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp10 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp10 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp10 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp10 = i12.TypesErrorCodeIo();
        case 13:
          tmp10 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp10 = i12.TypesErrorCodeLoop();
        case 15:
          tmp10 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp10 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp10 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp10 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp10 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp10 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp10 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp10 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp10 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp10 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp10 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp10 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp10 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp10 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp10 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp10 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp10 = i12.TypesErrorCodePipe();
        case 32:
          tmp10 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp10 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp10 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp10 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp6 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp9;
          if (tmp6.toBool()) {
            final tmp7 = i0.memory.loadInt32(tmp3.toIntUnsigned(), offset: 12);
            final tmp8 = i0.memory.loadInt32(tmp3.toIntUnsigned(), offset: 16);

            tmp9 = .some(i0.AllocatedString.read(tmp7, tmp8));
          } else {
            tmp9 = .none;
          }

          tmp10 = i12.TypesErrorCodeOther(tmp9);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp11 = .error(tmp10);
    } else {
      tmp11 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(28), const i2.WasmI32(4));
    i0.dartFree(tmp3, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp11;
  }

  @override
  Future<i0.Result<i0.Owned<i12.TypesDescriptor>, i12.TypesErrorCode>>
  methodDescriptorOpenAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i12.TypesPathFlags pathFlags,
    required String path,
    required i12.TypesOpenFlags openFlags,
    required i12.TypesDescriptorFlags flags,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    i0.memory.storeInt8(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      pathFlags.toWasmI32(),
      offset: 0,
    );
    final tmp1 = i0.AllocatedString.allocateUtf16(path);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(8)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    i0.memory.storeInt8(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      openFlags.toWasmI32(),
      offset: 0,
    );
    i0.memory.storeInt8(
      (tmp0 + const i2.WasmI32(17)).toIntUnsigned(),
      flags.toWasmI32(),
      offset: 0,
    );
    var tmp2 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import117(tmp0, tmp2)).completion;
    final tmp3 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 0);
    final i0.Result<i0.Owned<i12.TypesDescriptor>, i12.TypesErrorCode> tmp12;
    if (tmp3.toBool()) {
      final tmp6 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp11;
      switch (tmp6.toIntUnsigned()) {
        case 0:
          tmp11 = i12.TypesErrorCodeAccess();
        case 1:
          tmp11 = i12.TypesErrorCodeAlready();
        case 2:
          tmp11 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp11 = i12.TypesErrorCodeBusy();
        case 4:
          tmp11 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp11 = i12.TypesErrorCodeQuota();
        case 6:
          tmp11 = i12.TypesErrorCodeExist();
        case 7:
          tmp11 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp11 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp11 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp11 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp11 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp11 = i12.TypesErrorCodeIo();
        case 13:
          tmp11 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp11 = i12.TypesErrorCodeLoop();
        case 15:
          tmp11 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp11 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp11 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp11 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp11 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp11 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp11 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp11 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp11 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp11 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp11 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp11 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp11 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp11 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp11 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp11 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp11 = i12.TypesErrorCodePipe();
        case 32:
          tmp11 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp11 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp11 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp11 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp7 = i0.memory.loadUint8(tmp2.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp10;
          if (tmp7.toBool()) {
            final tmp8 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 12);
            final tmp9 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 16);

            tmp10 = .some(i0.AllocatedString.read(tmp8, tmp9));
          } else {
            tmp10 = .none;
          }

          tmp11 = i12.TypesErrorCodeOther(tmp10);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp12 = .error(tmp11);
    } else {
      final tmp4 = i0.memory.loadInt32(tmp2.toIntUnsigned(), offset: 4);
      final tmp5 = i0.Owned<i12.TypesDescriptor>(
        tmp4.toIntUnsigned(),
        _drop$79,
      );
      tmp12 = .ok(tmp5);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    i0.dartFree(tmp2, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp12;
  }

  @override
  Future<i0.Result<String, i12.TypesErrorCode>> methodDescriptorReadlinkAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required String path,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(path);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(
          _import119(
            i2.WasmI32.fromInt(self.handle),
            tmp0.ptr,
            tmp0.packedLength,
            tmp1,
          ),
        )
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<String, i12.TypesErrorCode> tmp11;
    if (tmp2.toBool()) {
      final tmp5 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp10;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          tmp10 = i12.TypesErrorCodeAccess();
        case 1:
          tmp10 = i12.TypesErrorCodeAlready();
        case 2:
          tmp10 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp10 = i12.TypesErrorCodeBusy();
        case 4:
          tmp10 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp10 = i12.TypesErrorCodeQuota();
        case 6:
          tmp10 = i12.TypesErrorCodeExist();
        case 7:
          tmp10 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp10 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp10 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp10 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp10 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp10 = i12.TypesErrorCodeIo();
        case 13:
          tmp10 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp10 = i12.TypesErrorCodeLoop();
        case 15:
          tmp10 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp10 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp10 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp10 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp10 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp10 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp10 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp10 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp10 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp10 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp10 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp10 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp10 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp10 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp10 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp10 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp10 = i12.TypesErrorCodePipe();
        case 32:
          tmp10 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp10 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp10 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp10 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp6 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp9;
          if (tmp6.toBool()) {
            final tmp7 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp8 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp9 = .some(i0.AllocatedString.read(tmp7, tmp8));
          } else {
            tmp9 = .none;
          }

          tmp10 = i12.TypesErrorCodeOther(tmp9);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp11 = .error(tmp10);
    } else {
      final tmp3 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp4 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 8);

      tmp11 = .ok(i0.AllocatedString.read(tmp3, tmp4));
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp11;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>>
  methodDescriptorRemoveDirectoryAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required String path,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(path);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(
          _import120(
            i2.WasmI32.fromInt(self.handle),
            tmp0.ptr,
            tmp0.packedLength,
            tmp1,
          ),
        )
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp9;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i12.TypesErrorCodeAccess();
        case 1:
          tmp8 = i12.TypesErrorCodeAlready();
        case 2:
          tmp8 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp8 = i12.TypesErrorCodeBusy();
        case 4:
          tmp8 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp8 = i12.TypesErrorCodeQuota();
        case 6:
          tmp8 = i12.TypesErrorCodeExist();
        case 7:
          tmp8 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp8 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp8 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp8 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp8 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp8 = i12.TypesErrorCodeIo();
        case 13:
          tmp8 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp8 = i12.TypesErrorCodeLoop();
        case 15:
          tmp8 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp8 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp8 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp8 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp8 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp8 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp8 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp8 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp8 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp8 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp8 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp8 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp8 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp8 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp8 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp8 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp8 = i12.TypesErrorCodePipe();
        case 32:
          tmp8 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp8 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp8 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp8 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp4 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i12.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      tmp9 = .ok(null);
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorRenameAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required String oldPath,
    required i0.Borrowed<i12.TypesDescriptor> newDescriptor,
    required String newPath,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(24));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    final tmp1 = i0.AllocatedString.allocateUtf16(oldPath);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
      i2.WasmI32.fromInt(newDescriptor.handle),
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(newPath);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(16)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );
    var tmp3 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import121(tmp0, tmp3)).completion;
    final tmp4 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp11;
    if (tmp4.toBool()) {
      final tmp5 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp10;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          tmp10 = i12.TypesErrorCodeAccess();
        case 1:
          tmp10 = i12.TypesErrorCodeAlready();
        case 2:
          tmp10 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp10 = i12.TypesErrorCodeBusy();
        case 4:
          tmp10 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp10 = i12.TypesErrorCodeQuota();
        case 6:
          tmp10 = i12.TypesErrorCodeExist();
        case 7:
          tmp10 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp10 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp10 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp10 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp10 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp10 = i12.TypesErrorCodeIo();
        case 13:
          tmp10 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp10 = i12.TypesErrorCodeLoop();
        case 15:
          tmp10 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp10 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp10 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp10 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp10 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp10 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp10 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp10 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp10 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp10 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp10 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp10 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp10 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp10 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp10 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp10 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp10 = i12.TypesErrorCodePipe();
        case 32:
          tmp10 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp10 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp10 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp10 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp6 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp9;
          if (tmp6.toBool()) {
            final tmp7 = i0.memory.loadInt32(tmp3.toIntUnsigned(), offset: 12);
            final tmp8 = i0.memory.loadInt32(tmp3.toIntUnsigned(), offset: 16);

            tmp9 = .some(i0.AllocatedString.read(tmp7, tmp8));
          } else {
            tmp9 = .none;
          }

          tmp10 = i12.TypesErrorCodeOther(tmp9);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp11 = .error(tmp10);
    } else {
      tmp11 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(4));
    i0.dartFree(tmp3, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp11;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorSymlinkAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required String oldPath,
    required String newPath,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    final tmp1 = i0.AllocatedString.allocateUtf16(oldPath);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp1.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp1.ptr,
      offset: 0,
    );
    final tmp2 = i0.AllocatedString.allocateUtf16(newPath);
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
      tmp2.ptr,
      offset: 0,
    );
    var tmp3 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import122(tmp0, tmp3)).completion;
    final tmp4 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp11;
    if (tmp4.toBool()) {
      final tmp5 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp10;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          tmp10 = i12.TypesErrorCodeAccess();
        case 1:
          tmp10 = i12.TypesErrorCodeAlready();
        case 2:
          tmp10 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp10 = i12.TypesErrorCodeBusy();
        case 4:
          tmp10 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp10 = i12.TypesErrorCodeQuota();
        case 6:
          tmp10 = i12.TypesErrorCodeExist();
        case 7:
          tmp10 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp10 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp10 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp10 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp10 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp10 = i12.TypesErrorCodeIo();
        case 13:
          tmp10 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp10 = i12.TypesErrorCodeLoop();
        case 15:
          tmp10 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp10 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp10 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp10 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp10 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp10 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp10 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp10 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp10 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp10 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp10 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp10 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp10 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp10 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp10 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp10 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp10 = i12.TypesErrorCodePipe();
        case 32:
          tmp10 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp10 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp10 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp10 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp6 = i0.memory.loadUint8(tmp3.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp9;
          if (tmp6.toBool()) {
            final tmp7 = i0.memory.loadInt32(tmp3.toIntUnsigned(), offset: 12);
            final tmp8 = i0.memory.loadInt32(tmp3.toIntUnsigned(), offset: 16);

            tmp9 = .some(i0.AllocatedString.read(tmp7, tmp8));
          } else {
            tmp9 = .none;
          }

          tmp10 = i12.TypesErrorCodeOther(tmp9);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp11 = .error(tmp10);
    } else {
      tmp11 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    i0.dartFree(tmp3, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp11;
  }

  @override
  Future<i0.Result<void, i12.TypesErrorCode>> methodDescriptorUnlinkFileAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required String path,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(path);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(
          _import123(
            i2.WasmI32.fromInt(self.handle),
            tmp0.ptr,
            tmp0.packedLength,
            tmp1,
          ),
        )
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i12.TypesErrorCode> tmp9;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i12.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i12.TypesErrorCodeAccess();
        case 1:
          tmp8 = i12.TypesErrorCodeAlready();
        case 2:
          tmp8 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp8 = i12.TypesErrorCodeBusy();
        case 4:
          tmp8 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp8 = i12.TypesErrorCodeQuota();
        case 6:
          tmp8 = i12.TypesErrorCodeExist();
        case 7:
          tmp8 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp8 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp8 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp8 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp8 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp8 = i12.TypesErrorCodeIo();
        case 13:
          tmp8 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp8 = i12.TypesErrorCodeLoop();
        case 15:
          tmp8 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp8 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp8 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp8 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp8 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp8 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp8 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp8 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp8 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp8 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp8 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp8 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp8 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp8 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp8 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp8 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp8 = i12.TypesErrorCodePipe();
        case 32:
          tmp8 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp8 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp8 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp8 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp4 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i12.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      tmp9 = .ok(null);
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  Future<bool> methodDescriptorIsSameObject({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i0.Borrowed<i12.TypesDescriptor> other,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(1), const i2.WasmI32(1));
    await i0
        .createSubtask(
          _import124(
            i2.WasmI32.fromInt(self.handle),
            i2.WasmI32.fromInt(other.handle),
            tmp0,
          ),
        )
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    i0.dartFree(tmp0, const i2.WasmI32(1), const i2.WasmI32(1));
    return tmp1.toBool();
  }

  @override
  Future<i0.Result<({int lower, int upper}), i12.TypesErrorCode>>
  methodDescriptorMetadataHash({
    required i0.Borrowed<i12.TypesDescriptor> self,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    await i0
        .createSubtask(_import125(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<({int lower, int upper}), i12.TypesErrorCode> tmp11;
    if (tmp1.toBool()) {
      final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i12.TypesErrorCode tmp10;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          tmp10 = i12.TypesErrorCodeAccess();
        case 1:
          tmp10 = i12.TypesErrorCodeAlready();
        case 2:
          tmp10 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp10 = i12.TypesErrorCodeBusy();
        case 4:
          tmp10 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp10 = i12.TypesErrorCodeQuota();
        case 6:
          tmp10 = i12.TypesErrorCodeExist();
        case 7:
          tmp10 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp10 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp10 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp10 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp10 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp10 = i12.TypesErrorCodeIo();
        case 13:
          tmp10 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp10 = i12.TypesErrorCodeLoop();
        case 15:
          tmp10 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp10 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp10 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp10 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp10 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp10 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp10 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp10 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp10 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp10 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp10 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp10 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp10 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp10 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp10 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp10 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp10 = i12.TypesErrorCodePipe();
        case 32:
          tmp10 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp10 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp10 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp10 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp6 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp9;
          if (tmp6.toBool()) {
            final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp8 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp9 = .some(i0.AllocatedString.read(tmp7, tmp8));
          } else {
            tmp9 = .none;
          }

          tmp10 = i12.TypesErrorCodeOther(tmp9);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp11 = .error(tmp10);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);
      final tmp3 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 16);
      final tmp4 = (lower: tmp2.toInt(), upper: tmp3.toInt());

      tmp11 = .ok(tmp4);
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp11;
  }

  @override
  Future<i0.Result<({int lower, int upper}), i12.TypesErrorCode>>
  methodDescriptorMetadataHashAt({
    required i0.Borrowed<i12.TypesDescriptor> self,
    required i12.TypesPathFlags pathFlags,
    required String path,
  }) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(path);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    await i0
        .createSubtask(
          _import126(
            i2.WasmI32.fromInt(self.handle),
            pathFlags.toWasmI32(),
            tmp0.ptr,
            tmp0.packedLength,
            tmp1,
          ),
        )
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<({int lower, int upper}), i12.TypesErrorCode> tmp12;
    if (tmp2.toBool()) {
      final tmp6 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
      final i12.TypesErrorCode tmp11;
      switch (tmp6.toIntUnsigned()) {
        case 0:
          tmp11 = i12.TypesErrorCodeAccess();
        case 1:
          tmp11 = i12.TypesErrorCodeAlready();
        case 2:
          tmp11 = i12.TypesErrorCodeBadDescriptor();
        case 3:
          tmp11 = i12.TypesErrorCodeBusy();
        case 4:
          tmp11 = i12.TypesErrorCodeDeadlock();
        case 5:
          tmp11 = i12.TypesErrorCodeQuota();
        case 6:
          tmp11 = i12.TypesErrorCodeExist();
        case 7:
          tmp11 = i12.TypesErrorCodeFileTooLarge();
        case 8:
          tmp11 = i12.TypesErrorCodeIllegalByteSequence();
        case 9:
          tmp11 = i12.TypesErrorCodeInProgress();
        case 10:
          tmp11 = i12.TypesErrorCodeInterrupted();
        case 11:
          tmp11 = i12.TypesErrorCodeInvalid();
        case 12:
          tmp11 = i12.TypesErrorCodeIo();
        case 13:
          tmp11 = i12.TypesErrorCodeIsDirectory();
        case 14:
          tmp11 = i12.TypesErrorCodeLoop();
        case 15:
          tmp11 = i12.TypesErrorCodeTooManyLinks();
        case 16:
          tmp11 = i12.TypesErrorCodeMessageSize();
        case 17:
          tmp11 = i12.TypesErrorCodeNameTooLong();
        case 18:
          tmp11 = i12.TypesErrorCodeNoDevice();
        case 19:
          tmp11 = i12.TypesErrorCodeNoEntry();
        case 20:
          tmp11 = i12.TypesErrorCodeNoLock();
        case 21:
          tmp11 = i12.TypesErrorCodeInsufficientMemory();
        case 22:
          tmp11 = i12.TypesErrorCodeInsufficientSpace();
        case 23:
          tmp11 = i12.TypesErrorCodeNotDirectory();
        case 24:
          tmp11 = i12.TypesErrorCodeNotEmpty();
        case 25:
          tmp11 = i12.TypesErrorCodeNotRecoverable();
        case 26:
          tmp11 = i12.TypesErrorCodeUnsupported();
        case 27:
          tmp11 = i12.TypesErrorCodeNoTty();
        case 28:
          tmp11 = i12.TypesErrorCodeNoSuchDevice();
        case 29:
          tmp11 = i12.TypesErrorCodeOverflow();
        case 30:
          tmp11 = i12.TypesErrorCodeNotPermitted();
        case 31:
          tmp11 = i12.TypesErrorCodePipe();
        case 32:
          tmp11 = i12.TypesErrorCodeReadOnly();
        case 33:
          tmp11 = i12.TypesErrorCodeInvalidSeek();
        case 34:
          tmp11 = i12.TypesErrorCodeTextFileBusy();
        case 35:
          tmp11 = i12.TypesErrorCodeCrossDevice();
        case 36:
          final tmp7 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp10;
          if (tmp7.toBool()) {
            final tmp8 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);
            final tmp9 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 20);

            tmp10 = .some(i0.AllocatedString.read(tmp8, tmp9));
          } else {
            tmp10 = .none;
          }

          tmp11 = i12.TypesErrorCodeOther(tmp10);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp12 = .error(tmp11);
    } else {
      final tmp3 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 8);
      final tmp4 = i0.memory.loadInt64(tmp1.toIntUnsigned(), offset: 16);
      final tmp5 = (lower: tmp3.toInt(), upper: tmp4.toInt());

      tmp12 = .ok(tmp5);
    }

    i0.dartFree(tmp1, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp12;
  }
}

@pragma('wasm:import', r'component._drop$94')
external i2.WasmVoid _drop$94Raw(i2.WasmI32 handle);

void _drop$94(int handle) {
  _drop$94Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import127")
external i2.WasmVoid _import127(i2.WasmI32 p0);

final class _Imported$12 implements i12.Preopens {
  const _Imported$12();
  @override
  List<(i0.Owned<i12.TypesDescriptor>, String)> getDirectories() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import127(tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);

    final tmp9 = tmp1.toIntUnsigned();
    final tmp8 = List.generate(tmp2.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp9 + i * 12);
      final tmp3 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
      final tmp4 = i0.Owned<i12.TypesDescriptor>(
        tmp3.toIntUnsigned(),
        _drop$94,
      );
      final tmp5 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);
      final tmp6 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 8);
      final tmp7 = (tmp4, i0.AllocatedString.read(tmp5, tmp6));

      return tmp7;
    });

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp8;
  }
}

@pragma('wasm:import', r'component._drop$108')
external i2.WasmVoid _drop$108Raw(i2.WasmI32 handle);

void _drop$108(int handle) {
  _drop$108Raw(i2.WasmI32.fromInt(handle));
}

@pragma('wasm:import', 'component.stream114.new')
external i2.WasmI64 _streamNew114();
@pragma('wasm:import', 'component.stream114.read')
external i2.WasmI32 _streamRead114(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream114.write')
external i2.WasmI32 _streamWrite114(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream114.drop-readable')
external i2.WasmVoid _streamDropReadable114(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream114.drop-writable')
external i2.WasmVoid _streamDropWritable114(i2.WasmI32 stream);

final class _Vtable114
    implements i0.StreamVtable<List<i0.Owned<i13.TypesTcpSocket>>> {
  const _Vtable114();

  @override
  int get elementSize => 4;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(4), (size * 4).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    for (var i = start; i < end; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 4);
      final tmp0 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 0);
      final tmp1 = i0.Owned<i13.TypesTcpSocket>(
        tmp0.toIntUnsigned(),
        _drop$108,
      );
      tmp1.drop();
    }

    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 4).toWasmI32(),
      const i2.WasmI32(4),
    );
  }

  @override
  void writeToBuffer(int address, List<i0.Owned<i13.TypesTcpSocket>> elements) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      i0.memory.storeInt32(
        wasmAddress.toIntUnsigned(),
        i2.WasmI32.fromInt(element.handle),
        offset: 0,
      );
    }
  }

  @override
  List<i0.Owned<i13.TypesTcpSocket>> readFromBuffer(int address, int count) {
    return List.generate(count, (i) {
      final ptr = i2.WasmI32.fromInt(address + i * 4);
      final tmp0 = i0.memory.loadInt32(ptr.toIntUnsigned(), offset: 0);
      final tmp1 = i0.Owned<i13.TypesTcpSocket>(
        tmp0.toIntUnsigned(),
        _drop$108,
      );
      return tmp1;
    });
  }

  @override
  int newStream() => _streamNew114().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable114(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable114(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead114(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite114(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma('wasm:import', 'component.stream116.new')
external i2.WasmI64 _streamNew116();
@pragma('wasm:import', 'component.stream116.read')
external i2.WasmI32 _streamRead116(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream116.write')
external i2.WasmI32 _streamWrite116(
  i2.WasmI32 stream,
  i2.WasmI32 ptr,
  i2.WasmI32 n,
);
@pragma('wasm:import', 'component.stream116.drop-readable')
external i2.WasmVoid _streamDropReadable116(i2.WasmI32 stream);
@pragma('wasm:import', 'component.stream116.drop-writable')
external i2.WasmVoid _streamDropWritable116(i2.WasmI32 stream);

final class _Vtable116 implements i0.StreamVtable<i4.Uint8List> {
  const _Vtable116();

  @override
  int get elementSize => 1;
  @override
  int allocateBuffer(int size) {
    return i0
        .mallocAligned(const i2.WasmI32(1), (size * 1).toWasmI32())
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, int totalSize, int start, int end) {
    i0.dartFree(
      address.toWasmI32(),
      (totalSize * 1).toWasmI32(),
      const i2.WasmI32(1),
    );
  }

  @override
  void writeToBuffer(int address, i4.Uint8List elements) {
    for (final (i, element) in elements.indexed) {
      final wasmAddress = i2.WasmI32.fromInt(address + i);

      i0.memory.storeInt8(
        wasmAddress.toIntUnsigned(),
        i2.WasmI32.uint8FromInt(element),
        offset: 0,
      );
    }
  }

  @override
  i4.Uint8List readFromBuffer(int address, int count) {
    final typedList = i4.Uint8List(count);
    for (var i = 0; i < count; i++) {
      final ptr = i2.WasmI32.fromInt(address + i * 1);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);

      typedList[i] = tmp0.toIntUnsigned();
    }
    return typedList;
  }

  @override
  int newStream() => _streamNew116().toInt();
  @override
  void dropReadable(int stream) {
    _streamDropReadable116(i2.WasmI32.fromInt(stream));
  }

  @override
  void dropWritable(int stream) {
    _streamDropWritable116(i2.WasmI32.fromInt(stream));
  }

  @override
  int read(int stream, int ptr, int n) {
    return _streamRead116(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }

  @override
  int write(int stream, int ptr, int n) {
    return _streamWrite116(
      i2.WasmI32.fromInt(stream),
      i2.WasmI32.fromInt(ptr),
      i2.WasmI32.fromInt(n),
    ).toIntUnsigned();
  }
}

@pragma('wasm:import', 'component.future117.new')
external i2.WasmI64 _futureNew117();
@pragma('wasm:import', 'component.future117.write')
external i2.WasmI32 _futureWrite117(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future117.read')
external i2.WasmI32 _futureRead117(i2.WasmI32 future, i2.WasmI32 ptr);
@pragma('wasm:import', 'component.future117.drop-readable')
external i2.WasmVoid _futureDropReadable117(i2.WasmI32 future);
@pragma('wasm:import', 'component.future117.drop-writable')
external i2.WasmVoid _futureDropWritable117(i2.WasmI32 future);

final class _Vtable117
    implements i0.FutureVtable<i0.Result<void, i13.TypesErrorCode>> {
  const _Vtable117();

  @override
  int newFuture() => _futureNew117().toInt();

  @override
  int read(int future, int buffer) {
    return _futureRead117(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  int write(int future, int buffer) {
    return _futureWrite117(
      i2.WasmI32.fromInt(future),
      i2.WasmI32.fromInt(buffer),
    ).toIntUnsigned();
  }

  @override
  void dropRead(int future) {
    _futureDropReadable117(i2.WasmI32.fromInt(future));
  }

  @override
  void dropWrite(int future) {
    _futureDropWritable117(i2.WasmI32.fromInt(future));
  }

  @override
  int allocateBuffer() {
    return i0
        .mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20))
        .toIntUnsigned();
  }

  @override
  void freeBuffer(int address, {required bool containsValue}) {
    if (containsValue) {
      final ptr = i2.WasmI32.fromInt(address);
      final tmp0 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 0);
      switch (tmp0) {
        case 0:
          break;
        case 1:
          final tmp1 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 4);
          switch (tmp1) {
            case 0:
              break;
            case 1:
              break;
            case 2:
              break;
            case 3:
              break;
            case 4:
              break;
            case 5:
              break;
            case 6:
              break;
            case 7:
              break;
            case 8:
              break;
            case 9:
              break;
            case 10:
              break;
            case 11:
              break;
            case 12:
              break;
            case 13:
              break;
            case 14:
              final tmp2 = i0.memory.loadUint8(ptr.toIntUnsigned(), offset: 8);
              switch (tmp2) {
                case 0:
                  break;
                case 1:
                  final tmp3 = i0.memory.loadInt32(
                    ptr.toIntUnsigned(),
                    offset: 12,
                  );
                  final tmp4 = i0.memory.loadInt32(
                    ptr.toIntUnsigned(),
                    offset: 16,
                  );
                  i0.AllocatedString(tmp3, tmp4).free();
                  break;
              }
              break;
          }
          break;
      }
    }
    i0.dartFree(address.toWasmI32(), const i2.WasmI32(20), const i2.WasmI32(4));
  }

  @override
  void store(int address, i0.Result<void, i13.TypesErrorCode> value) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    switch (value) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          wasmAddress.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        switch (value) {
          case i13.TypesErrorCodeAccessDenied():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(0),
              offset: 4,
            );

          case i13.TypesErrorCodeNotSupported():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(1),
              offset: 4,
            );

          case i13.TypesErrorCodeInvalidArgument():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(2),
              offset: 4,
            );

          case i13.TypesErrorCodeOutOfMemory():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(3),
              offset: 4,
            );

          case i13.TypesErrorCodeTimeout():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(4),
              offset: 4,
            );

          case i13.TypesErrorCodeInvalidState():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(5),
              offset: 4,
            );

          case i13.TypesErrorCodeAddressNotBindable():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(6),
              offset: 4,
            );

          case i13.TypesErrorCodeAddressInUse():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(7),
              offset: 4,
            );

          case i13.TypesErrorCodeRemoteUnreachable():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(8),
              offset: 4,
            );

          case i13.TypesErrorCodeConnectionRefused():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(9),
              offset: 4,
            );

          case i13.TypesErrorCodeConnectionBroken():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(10),
              offset: 4,
            );

          case i13.TypesErrorCodeConnectionReset():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(11),
              offset: 4,
            );

          case i13.TypesErrorCodeConnectionAborted():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(12),
              offset: 4,
            );

          case i13.TypesErrorCodeDatagramTooLarge():
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(13),
              offset: 4,
            );

          case i13.TypesErrorCodeOther(payload: final value):
            i0.memory.storeInt8(
              wasmAddress.toIntUnsigned(),
              const i2.WasmI32(14),
              offset: 4,
            );
            final tmp1 = value;
            if (tmp1.hasValue) {
              final value = tmp1.requireValue();
              i0.memory.storeInt8(
                wasmAddress.toIntUnsigned(),
                const i2.WasmI32(1),
                offset: 8,
              );
              final tmp0 = i0.AllocatedString.allocateUtf16(value);
              i0.memory.storeInt32(
                wasmAddress.toIntUnsigned(),
                tmp0.packedLength,
                offset: 16,
              );
              i0.memory.storeInt32(
                wasmAddress.toIntUnsigned(),
                tmp0.ptr,
                offset: 12,
              );
            } else {
              i0.memory.storeInt8(
                wasmAddress.toIntUnsigned(),
                const i2.WasmI32(0),
                offset: 8,
              );
            }
        }
    }
  }

  @override
  i0.Result<void, i13.TypesErrorCode> load(int address) {
    final wasmAddress = i2.WasmI32.fromInt(address);

    final tmp0 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp7;
    if (tmp0.toBool()) {
      final tmp1 = i0.memory.loadUint8(wasmAddress.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp6;
      switch (tmp1.toIntUnsigned()) {
        case 0:
          tmp6 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp6 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp6 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp6 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp6 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp6 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp6 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp6 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp6 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp6 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp6 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp6 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp6 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp6 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp2 = i0.memory.loadUint8(
            wasmAddress.toIntUnsigned(),
            offset: 8,
          );
          final i0.Option<String> tmp5;
          if (tmp2.toBool()) {
            final tmp3 = i0.memory.loadInt32(
              wasmAddress.toIntUnsigned(),
              offset: 12,
            );
            final tmp4 = i0.memory.loadInt32(
              wasmAddress.toIntUnsigned(),
              offset: 16,
            );

            tmp5 = .some(i0.AllocatedString.read(tmp3, tmp4));
          } else {
            tmp5 = .none;
          }

          tmp6 = i13.TypesErrorCodeOther(tmp5);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp7 = .error(tmp6);
    } else {
      tmp7 = .ok(null);
    }

    return tmp7;
  }
}

@pragma("wasm:import", r"component._import145")
external i2.WasmVoid _import145(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import146")
external i2.WasmVoid _import146(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
  i2.WasmI32 p5,
  i2.WasmI32 p6,
  i2.WasmI32 p7,
  i2.WasmI32 p8,
  i2.WasmI32 p9,
  i2.WasmI32 p10,
  i2.WasmI32 p11,
  i2.WasmI32 p12,
  i2.WasmI32 p13,
);
@pragma("wasm:import", r"component._import147")
external i2.WasmI32 _import147(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import148")
external i2.WasmVoid _import148(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import149")
external i2.WasmI32 _import149(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import150")
external i2.WasmVoid _import150(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import151")
external i2.WasmVoid _import151(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import152")
external i2.WasmVoid _import152(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import153")
external i2.WasmI32 _import153(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import154")
external i2.WasmI32 _import154(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import155")
external i2.WasmVoid _import155(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import156")
external i2.WasmVoid _import156(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import157")
external i2.WasmVoid _import157(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import158")
external i2.WasmVoid _import158(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import159")
external i2.WasmVoid _import159(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import160")
external i2.WasmVoid _import160(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import161")
external i2.WasmVoid _import161(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import162")
external i2.WasmVoid _import162(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import163")
external i2.WasmVoid _import163(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import164")
external i2.WasmVoid _import164(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import165")
external i2.WasmVoid _import165(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import166")
external i2.WasmVoid _import166(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import167")
external i2.WasmVoid _import167(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import168")
external i2.WasmVoid _import168(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import169")
external i2.WasmVoid _import169(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);

@pragma('wasm:import', r'component._drop$109')
external i2.WasmVoid _drop$109Raw(i2.WasmI32 handle);

void _drop$109(int handle) {
  _drop$109Raw(i2.WasmI32.fromInt(handle));
}

@pragma("wasm:import", r"component._import170")
external i2.WasmVoid _import170(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import172")
external i2.WasmVoid _import172(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
  i2.WasmI32 p5,
  i2.WasmI32 p6,
  i2.WasmI32 p7,
  i2.WasmI32 p8,
  i2.WasmI32 p9,
  i2.WasmI32 p10,
  i2.WasmI32 p11,
  i2.WasmI32 p12,
  i2.WasmI32 p13,
);
@pragma("wasm:import", r"component._import173")
external i2.WasmVoid _import173(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
  i2.WasmI32 p4,
  i2.WasmI32 p5,
  i2.WasmI32 p6,
  i2.WasmI32 p7,
  i2.WasmI32 p8,
  i2.WasmI32 p9,
  i2.WasmI32 p10,
  i2.WasmI32 p11,
  i2.WasmI32 p12,
  i2.WasmI32 p13,
);
@pragma("wasm:import", r"component._import174")
external i2.WasmVoid _import174(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import175")
external i2.WasmI32 _import175(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import176")
external i2.WasmI32 _import176(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import177")
external i2.WasmVoid _import177(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import178")
external i2.WasmVoid _import178(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import179")
external i2.WasmI32 _import179(i2.WasmI32 p0);
@pragma("wasm:import", r"component._import180")
external i2.WasmVoid _import180(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import181")
external i2.WasmVoid _import181(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import182")
external i2.WasmVoid _import182(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import183")
external i2.WasmVoid _import183(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);
@pragma("wasm:import", r"component._import184")
external i2.WasmVoid _import184(i2.WasmI32 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import185")
external i2.WasmVoid _import185(i2.WasmI32 p0, i2.WasmI64 p1, i2.WasmI32 p2);

final class _Imported$13 implements i13.Types {
  const _Imported$13();
  @override
  i0.Result<i0.Owned<i13.TypesTcpSocket>, i13.TypesErrorCode>
  staticTcpSocketCreate({required i13.TypesIpAddressFamily addressFamily}) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import145(addressFamily.index.toWasmI32(), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i0.Owned<i13.TypesTcpSocket>, i13.TypesErrorCode> tmp10;
    if (tmp1.toBool()) {
      final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp9;
      switch (tmp4.toIntUnsigned()) {
        case 0:
          tmp9 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp9 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp9 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp9 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp9 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp9 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp9 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp9 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp9 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp9 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp9 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp9 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp9 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp9 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp8;
          if (tmp5.toBool()) {
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp8 = .some(i0.AllocatedString.read(tmp6, tmp7));
          } else {
            tmp8 = .none;
          }

          tmp9 = i13.TypesErrorCodeOther(tmp8);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.Owned<i13.TypesTcpSocket>(
        tmp2.toIntUnsigned(),
        _drop$108,
      );
      tmp10 = .ok(tmp3);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketBind({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required i13.TypesIpSocketAddress localAddress,
  }) {
    i2.WasmI32 tmp0;
    i2.WasmI32 tmp1;
    i2.WasmI32 tmp2;
    i2.WasmI32 tmp3;
    i2.WasmI32 tmp4;
    i2.WasmI32 tmp5;
    i2.WasmI32 tmp6;
    i2.WasmI32 tmp7;
    i2.WasmI32 tmp8;
    i2.WasmI32 tmp9;
    i2.WasmI32 tmp10;
    i2.WasmI32 tmp11;
    switch (localAddress) {
      case i13.TypesIpSocketAddressIpv4(payload: final value):
        tmp0 = const i2.WasmI32(0);
        tmp1 = i2.WasmI32.uint16FromInt(value.port);
        tmp2 = i2.WasmI32.uint8FromInt(value.address.$1);
        tmp3 = i2.WasmI32.uint8FromInt(value.address.$2);
        tmp4 = i2.WasmI32.uint8FromInt(value.address.$3);
        tmp5 = i2.WasmI32.uint8FromInt(value.address.$4);
        tmp6 = const i2.WasmI32(0);
        tmp7 = const i2.WasmI32(0);
        tmp8 = const i2.WasmI32(0);
        tmp9 = const i2.WasmI32(0);
        tmp10 = const i2.WasmI32(0);
        tmp11 = const i2.WasmI32(0);

      case i13.TypesIpSocketAddressIpv6(payload: final value):
        tmp0 = const i2.WasmI32(1);
        tmp1 = i2.WasmI32.uint16FromInt(value.port);
        tmp2 = i2.WasmI32.fromInt(value.flowInfo);
        tmp3 = i2.WasmI32.uint16FromInt(value.address.$1);
        tmp4 = i2.WasmI32.uint16FromInt(value.address.$2);
        tmp5 = i2.WasmI32.uint16FromInt(value.address.$3);
        tmp6 = i2.WasmI32.uint16FromInt(value.address.$4);
        tmp7 = i2.WasmI32.uint16FromInt(value.address.$5);
        tmp8 = i2.WasmI32.uint16FromInt(value.address.$6);
        tmp9 = i2.WasmI32.uint16FromInt(value.address.$7);
        tmp10 = i2.WasmI32.uint16FromInt(value.address.$8);
        tmp11 = i2.WasmI32.fromInt(value.scopeId);
    }
    var tmp12 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import146(
      i2.WasmI32.fromInt(self.handle),
      tmp0,
      tmp1,
      tmp2,
      tmp3,
      tmp4,
      tmp5,
      tmp6,
      tmp7,
      tmp8,
      tmp9,
      tmp10,
      tmp11,
      tmp12,
    );
    final tmp13 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp20;
    if (tmp13.toBool()) {
      final tmp14 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp19;
      switch (tmp14.toIntUnsigned()) {
        case 0:
          tmp19 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp19 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp19 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp19 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp19 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp19 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp19 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp19 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp19 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp19 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp19 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp19 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp19 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp19 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp15 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp18;
          if (tmp15.toBool()) {
            final tmp16 = i0.memory.loadInt32(
              tmp12.toIntUnsigned(),
              offset: 12,
            );
            final tmp17 = i0.memory.loadInt32(
              tmp12.toIntUnsigned(),
              offset: 16,
            );

            tmp18 = .some(i0.AllocatedString.read(tmp16, tmp17));
          } else {
            tmp18 = .none;
          }

          tmp19 = i13.TypesErrorCodeOther(tmp18);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp20 = .error(tmp19);
    } else {
      tmp20 = .ok(null);
    }

    i0.dartFree(tmp12, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp20;
  }

  @override
  Future<i0.Result<void, i13.TypesErrorCode>> methodTcpSocketConnect({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required i13.TypesIpSocketAddress remoteAddress,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );
    switch (remoteAddress) {
      case i13.TypesIpSocketAddressIpv4(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.port),
          offset: 4,
        );
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint8FromInt(value.address.$1),
          offset: 6,
        );
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint8FromInt(value.address.$2),
          offset: 7,
        );
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint8FromInt(value.address.$3),
          offset: 8,
        );
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint8FromInt(value.address.$4),
          offset: 9,
        );

      case i13.TypesIpSocketAddressIpv6(payload: final value):
        i0.memory.storeInt8(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.port),
          offset: 4,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.flowInfo),
          offset: 8,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$1),
          offset: 12,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$2),
          offset: 14,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$3),
          offset: 16,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$4),
          offset: 18,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$5),
          offset: 20,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$6),
          offset: 22,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$7),
          offset: 24,
        );
        i0.memory.storeInt16(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.uint16FromInt(value.address.$8),
          offset: 26,
        );
        i0.memory.storeInt32(
          (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
          i2.WasmI32.fromInt(value.scopeId),
          offset: 28,
        );
    }
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import147(tmp0, tmp1)).completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp9;
    if (tmp2.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      tmp9 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(36), const i2.WasmI32(4));
    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  i0.Result<Stream<List<i0.Owned<i13.TypesTcpSocket>>>, i13.TypesErrorCode>
  methodTcpSocketListen({required i0.Borrowed<i13.TypesTcpSocket> self}) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import148(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<
      Stream<List<i0.Owned<i13.TypesTcpSocket>>>,
      i13.TypesErrorCode
    >
    tmp10;
    if (tmp1.toBool()) {
      final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp9;
      switch (tmp4.toIntUnsigned()) {
        case 0:
          tmp9 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp9 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp9 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp9 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp9 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp9 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp9 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp9 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp9 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp9 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp9 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp9 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp9 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp9 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp8;
          if (tmp5.toBool()) {
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp8 = .some(i0.AllocatedString.read(tmp6, tmp7));
          } else {
            tmp8 = .none;
          }

          tmp9 = i13.TypesErrorCodeOther(tmp8);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.ReadableStream(tmp2.toIntUnsigned(), const _Vtable114());

      tmp10 = .ok(tmp3);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  Future<i0.Result<void, i13.TypesErrorCode>> methodTcpSocketSend({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required Stream<i4.Uint8List> data,
  }) {
    final tmp0 = i0.newReadableStream(const _Vtable116(), data).toWasmI32();
    final tmp1 = _import149(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp2 = i0.readFuture(const _Vtable117(), tmp1.toIntUnsigned());
    return tmp2;
  }

  @override
  (Stream<i4.Uint8List>, Future<i0.Result<void, i13.TypesErrorCode>>)
  methodTcpSocketReceive({required i0.Borrowed<i13.TypesTcpSocket> self}) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import150(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.ReadableStream(tmp1.toIntUnsigned(), const _Vtable116());
    final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
    final tmp4 = i0.readFuture(const _Vtable117(), tmp3.toIntUnsigned());
    final tmp5 = (tmp2, tmp4);
    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp5;
  }

  @override
  i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode>
  methodTcpSocketGetLocalAddress({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
    _import151(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode> tmp30;
    if (tmp1.toBool()) {
      final tmp24 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp29;
      switch (tmp24.toIntUnsigned()) {
        case 0:
          tmp29 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp29 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp29 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp29 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp29 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp29 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp29 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp29 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp29 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp29 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp29 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp29 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp29 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp29 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp25 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp28;
          if (tmp25.toBool()) {
            final tmp26 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp27 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp28 = .some(i0.AllocatedString.read(tmp26, tmp27));
          } else {
            tmp28 = .none;
          }

          tmp29 = i13.TypesErrorCodeOther(tmp28);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .error(tmp29);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesIpSocketAddress tmp23;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 10);
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 11);
          final tmp6 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final tmp7 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 13);
          final tmp8 = (
            tmp4.toIntUnsigned(),
            tmp5.toIntUnsigned(),
            tmp6.toIntUnsigned(),
            tmp7.toIntUnsigned(),
          );
          final tmp9 = (port: tmp3.toIntUnsigned(), address: tmp8);

          tmp23 = i13.TypesIpSocketAddressIpv4(tmp9);
        case 1:
          final tmp10 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp11 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
          final tmp12 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp13 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 18);
          final tmp14 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 20);
          final tmp15 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 22);
          final tmp16 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 24);
          final tmp17 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 26);
          final tmp18 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 28);
          final tmp19 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 30);
          final tmp20 = (
            tmp12.toIntUnsigned(),
            tmp13.toIntUnsigned(),
            tmp14.toIntUnsigned(),
            tmp15.toIntUnsigned(),
            tmp16.toIntUnsigned(),
            tmp17.toIntUnsigned(),
            tmp18.toIntUnsigned(),
            tmp19.toIntUnsigned(),
          );
          final tmp21 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp22 = (
            port: tmp10.toIntUnsigned(),
            flowInfo: tmp11.toIntUnsigned(),
            address: tmp20,
            scopeId: tmp21.toIntUnsigned(),
          );

          tmp23 = i13.TypesIpSocketAddressIpv6(tmp22);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .ok(tmp23);
    }

    i0.dartFree(tmp0, const i2.WasmI32(36), const i2.WasmI32(4));
    return tmp30;
  }

  @override
  i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode>
  methodTcpSocketGetRemoteAddress({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
    _import152(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode> tmp30;
    if (tmp1.toBool()) {
      final tmp24 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp29;
      switch (tmp24.toIntUnsigned()) {
        case 0:
          tmp29 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp29 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp29 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp29 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp29 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp29 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp29 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp29 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp29 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp29 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp29 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp29 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp29 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp29 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp25 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp28;
          if (tmp25.toBool()) {
            final tmp26 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp27 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp28 = .some(i0.AllocatedString.read(tmp26, tmp27));
          } else {
            tmp28 = .none;
          }

          tmp29 = i13.TypesErrorCodeOther(tmp28);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .error(tmp29);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesIpSocketAddress tmp23;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 10);
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 11);
          final tmp6 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final tmp7 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 13);
          final tmp8 = (
            tmp4.toIntUnsigned(),
            tmp5.toIntUnsigned(),
            tmp6.toIntUnsigned(),
            tmp7.toIntUnsigned(),
          );
          final tmp9 = (port: tmp3.toIntUnsigned(), address: tmp8);

          tmp23 = i13.TypesIpSocketAddressIpv4(tmp9);
        case 1:
          final tmp10 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp11 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
          final tmp12 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp13 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 18);
          final tmp14 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 20);
          final tmp15 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 22);
          final tmp16 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 24);
          final tmp17 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 26);
          final tmp18 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 28);
          final tmp19 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 30);
          final tmp20 = (
            tmp12.toIntUnsigned(),
            tmp13.toIntUnsigned(),
            tmp14.toIntUnsigned(),
            tmp15.toIntUnsigned(),
            tmp16.toIntUnsigned(),
            tmp17.toIntUnsigned(),
            tmp18.toIntUnsigned(),
            tmp19.toIntUnsigned(),
          );
          final tmp21 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp22 = (
            port: tmp10.toIntUnsigned(),
            flowInfo: tmp11.toIntUnsigned(),
            address: tmp20,
            scopeId: tmp21.toIntUnsigned(),
          );

          tmp23 = i13.TypesIpSocketAddressIpv6(tmp22);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .ok(tmp23);
    }

    i0.dartFree(tmp0, const i2.WasmI32(36), const i2.WasmI32(4));
    return tmp30;
  }

  @override
  bool methodTcpSocketGetIsListening({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    final tmp0 = _import153(i2.WasmI32.fromInt(self.handle));
    return tmp0.toBool();
  }

  @override
  i13.TypesIpAddressFamily methodTcpSocketGetAddressFamily({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    final tmp0 = _import154(i2.WasmI32.fromInt(self.handle));
    return i13.TypesIpAddressFamily.values[tmp0.toIntUnsigned()];
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetListenBacklogSize({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import155(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<bool, i13.TypesErrorCode> methodTcpSocketGetKeepAliveEnabled({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import156(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<bool, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);

      tmp9 = .ok(tmp2.toBool());
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetKeepAliveEnabled({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required bool value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import157(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI32.fromBool(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodTcpSocketGetKeepAliveIdleTime({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    _import158(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);

      tmp9 = .ok(tmp2.toInt());
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetKeepAliveIdleTime({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import159(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodTcpSocketGetKeepAliveInterval({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    _import160(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);

      tmp9 = .ok(tmp2.toInt());
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetKeepAliveInterval({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import161(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodTcpSocketGetKeepAliveCount({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import162(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);

      tmp9 = .ok(tmp2.toIntUnsigned());
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetKeepAliveCount({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import163(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI32.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodTcpSocketGetHopLimit({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import164(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);

      tmp9 = .ok(tmp2.toIntUnsigned());
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetHopLimit({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import165(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI32.uint8FromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodTcpSocketGetReceiveBufferSize({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    _import166(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);

      tmp9 = .ok(tmp2.toInt());
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetReceiveBufferSize({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import167(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodTcpSocketGetSendBufferSize({
    required i0.Borrowed<i13.TypesTcpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    _import168(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);

      tmp9 = .ok(tmp2.toInt());
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodTcpSocketSetSendBufferSize({
    required i0.Borrowed<i13.TypesTcpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import169(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<i0.Owned<i13.TypesUdpSocket>, i13.TypesErrorCode>
  staticUdpSocketCreate({required i13.TypesIpAddressFamily addressFamily}) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import170(addressFamily.index.toWasmI32(), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i0.Owned<i13.TypesUdpSocket>, i13.TypesErrorCode> tmp10;
    if (tmp1.toBool()) {
      final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp9;
      switch (tmp4.toIntUnsigned()) {
        case 0:
          tmp9 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp9 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp9 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp9 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp9 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp9 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp9 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp9 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp9 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp9 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp9 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp9 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp9 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp9 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp8;
          if (tmp5.toBool()) {
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp7 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp8 = .some(i0.AllocatedString.read(tmp6, tmp7));
          } else {
            tmp8 = .none;
          }

          tmp9 = i13.TypesErrorCodeOther(tmp8);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp10 = .error(tmp9);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.Owned<i13.TypesUdpSocket>(
        tmp2.toIntUnsigned(),
        _drop$109,
      );
      tmp10 = .ok(tmp3);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp10;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodUdpSocketBind({
    required i0.Borrowed<i13.TypesUdpSocket> self,
    required i13.TypesIpSocketAddress localAddress,
  }) {
    i2.WasmI32 tmp0;
    i2.WasmI32 tmp1;
    i2.WasmI32 tmp2;
    i2.WasmI32 tmp3;
    i2.WasmI32 tmp4;
    i2.WasmI32 tmp5;
    i2.WasmI32 tmp6;
    i2.WasmI32 tmp7;
    i2.WasmI32 tmp8;
    i2.WasmI32 tmp9;
    i2.WasmI32 tmp10;
    i2.WasmI32 tmp11;
    switch (localAddress) {
      case i13.TypesIpSocketAddressIpv4(payload: final value):
        tmp0 = const i2.WasmI32(0);
        tmp1 = i2.WasmI32.uint16FromInt(value.port);
        tmp2 = i2.WasmI32.uint8FromInt(value.address.$1);
        tmp3 = i2.WasmI32.uint8FromInt(value.address.$2);
        tmp4 = i2.WasmI32.uint8FromInt(value.address.$3);
        tmp5 = i2.WasmI32.uint8FromInt(value.address.$4);
        tmp6 = const i2.WasmI32(0);
        tmp7 = const i2.WasmI32(0);
        tmp8 = const i2.WasmI32(0);
        tmp9 = const i2.WasmI32(0);
        tmp10 = const i2.WasmI32(0);
        tmp11 = const i2.WasmI32(0);

      case i13.TypesIpSocketAddressIpv6(payload: final value):
        tmp0 = const i2.WasmI32(1);
        tmp1 = i2.WasmI32.uint16FromInt(value.port);
        tmp2 = i2.WasmI32.fromInt(value.flowInfo);
        tmp3 = i2.WasmI32.uint16FromInt(value.address.$1);
        tmp4 = i2.WasmI32.uint16FromInt(value.address.$2);
        tmp5 = i2.WasmI32.uint16FromInt(value.address.$3);
        tmp6 = i2.WasmI32.uint16FromInt(value.address.$4);
        tmp7 = i2.WasmI32.uint16FromInt(value.address.$5);
        tmp8 = i2.WasmI32.uint16FromInt(value.address.$6);
        tmp9 = i2.WasmI32.uint16FromInt(value.address.$7);
        tmp10 = i2.WasmI32.uint16FromInt(value.address.$8);
        tmp11 = i2.WasmI32.fromInt(value.scopeId);
    }
    var tmp12 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import172(
      i2.WasmI32.fromInt(self.handle),
      tmp0,
      tmp1,
      tmp2,
      tmp3,
      tmp4,
      tmp5,
      tmp6,
      tmp7,
      tmp8,
      tmp9,
      tmp10,
      tmp11,
      tmp12,
    );
    final tmp13 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp20;
    if (tmp13.toBool()) {
      final tmp14 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp19;
      switch (tmp14.toIntUnsigned()) {
        case 0:
          tmp19 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp19 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp19 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp19 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp19 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp19 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp19 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp19 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp19 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp19 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp19 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp19 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp19 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp19 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp15 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp18;
          if (tmp15.toBool()) {
            final tmp16 = i0.memory.loadInt32(
              tmp12.toIntUnsigned(),
              offset: 12,
            );
            final tmp17 = i0.memory.loadInt32(
              tmp12.toIntUnsigned(),
              offset: 16,
            );

            tmp18 = .some(i0.AllocatedString.read(tmp16, tmp17));
          } else {
            tmp18 = .none;
          }

          tmp19 = i13.TypesErrorCodeOther(tmp18);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp20 = .error(tmp19);
    } else {
      tmp20 = .ok(null);
    }

    i0.dartFree(tmp12, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp20;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodUdpSocketConnect({
    required i0.Borrowed<i13.TypesUdpSocket> self,
    required i13.TypesIpSocketAddress remoteAddress,
  }) {
    i2.WasmI32 tmp0;
    i2.WasmI32 tmp1;
    i2.WasmI32 tmp2;
    i2.WasmI32 tmp3;
    i2.WasmI32 tmp4;
    i2.WasmI32 tmp5;
    i2.WasmI32 tmp6;
    i2.WasmI32 tmp7;
    i2.WasmI32 tmp8;
    i2.WasmI32 tmp9;
    i2.WasmI32 tmp10;
    i2.WasmI32 tmp11;
    switch (remoteAddress) {
      case i13.TypesIpSocketAddressIpv4(payload: final value):
        tmp0 = const i2.WasmI32(0);
        tmp1 = i2.WasmI32.uint16FromInt(value.port);
        tmp2 = i2.WasmI32.uint8FromInt(value.address.$1);
        tmp3 = i2.WasmI32.uint8FromInt(value.address.$2);
        tmp4 = i2.WasmI32.uint8FromInt(value.address.$3);
        tmp5 = i2.WasmI32.uint8FromInt(value.address.$4);
        tmp6 = const i2.WasmI32(0);
        tmp7 = const i2.WasmI32(0);
        tmp8 = const i2.WasmI32(0);
        tmp9 = const i2.WasmI32(0);
        tmp10 = const i2.WasmI32(0);
        tmp11 = const i2.WasmI32(0);

      case i13.TypesIpSocketAddressIpv6(payload: final value):
        tmp0 = const i2.WasmI32(1);
        tmp1 = i2.WasmI32.uint16FromInt(value.port);
        tmp2 = i2.WasmI32.fromInt(value.flowInfo);
        tmp3 = i2.WasmI32.uint16FromInt(value.address.$1);
        tmp4 = i2.WasmI32.uint16FromInt(value.address.$2);
        tmp5 = i2.WasmI32.uint16FromInt(value.address.$3);
        tmp6 = i2.WasmI32.uint16FromInt(value.address.$4);
        tmp7 = i2.WasmI32.uint16FromInt(value.address.$5);
        tmp8 = i2.WasmI32.uint16FromInt(value.address.$6);
        tmp9 = i2.WasmI32.uint16FromInt(value.address.$7);
        tmp10 = i2.WasmI32.uint16FromInt(value.address.$8);
        tmp11 = i2.WasmI32.fromInt(value.scopeId);
    }
    var tmp12 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import173(
      i2.WasmI32.fromInt(self.handle),
      tmp0,
      tmp1,
      tmp2,
      tmp3,
      tmp4,
      tmp5,
      tmp6,
      tmp7,
      tmp8,
      tmp9,
      tmp10,
      tmp11,
      tmp12,
    );
    final tmp13 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp20;
    if (tmp13.toBool()) {
      final tmp14 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp19;
      switch (tmp14.toIntUnsigned()) {
        case 0:
          tmp19 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp19 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp19 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp19 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp19 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp19 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp19 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp19 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp19 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp19 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp19 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp19 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp19 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp19 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp15 = i0.memory.loadUint8(tmp12.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp18;
          if (tmp15.toBool()) {
            final tmp16 = i0.memory.loadInt32(
              tmp12.toIntUnsigned(),
              offset: 12,
            );
            final tmp17 = i0.memory.loadInt32(
              tmp12.toIntUnsigned(),
              offset: 16,
            );

            tmp18 = .some(i0.AllocatedString.read(tmp16, tmp17));
          } else {
            tmp18 = .none;
          }

          tmp19 = i13.TypesErrorCodeOther(tmp18);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp20 = .error(tmp19);
    } else {
      tmp20 = .ok(null);
    }

    i0.dartFree(tmp12, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp20;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodUdpSocketDisconnect({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import174(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  Future<i0.Result<void, i13.TypesErrorCode>> methodUdpSocketSend({
    required i0.Borrowed<i13.TypesUdpSocket> self,
    required List<int> data,
    required i0.Option<i13.TypesIpSocketAddress> remoteAddress,
  }) async {
    final tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(48));
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(0)).toIntUnsigned(),
      i2.WasmI32.fromInt(self.handle),
      offset: 0,
    );

    final tmp1 = i2.WasmI32.fromInt(1 * data.length);
    final tmp2 = i0.mallocAligned(const i2.WasmI32(1), tmp1);
    var tmp3 = tmp2;
    for (final element in data) {
      final elementPtr = tmp3;
      i0.memory.storeInt8(
        elementPtr.toIntUnsigned(),
        i2.WasmI32.uint8FromInt(element),
        offset: 0,
      );

      tmp3 += const i2.WasmI32(1);
    }

    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      i2.WasmI32.fromInt(data.length),
      offset: 4,
    );
    i0.memory.storeInt32(
      (tmp0 + const i2.WasmI32(4)).toIntUnsigned(),
      tmp2,
      offset: 0,
    );
    final tmp4 = remoteAddress;
    if (tmp4.hasValue) {
      final value = tmp4.requireValue();
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
        const i2.WasmI32(1),
        offset: 0,
      );
      switch (value) {
        case i13.TypesIpSocketAddressIpv4(payload: final value):
          i0.memory.storeInt8(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            const i2.WasmI32(0),
            offset: 4,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.port),
            offset: 8,
          );
          i0.memory.storeInt8(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint8FromInt(value.address.$1),
            offset: 10,
          );
          i0.memory.storeInt8(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint8FromInt(value.address.$2),
            offset: 11,
          );
          i0.memory.storeInt8(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint8FromInt(value.address.$3),
            offset: 12,
          );
          i0.memory.storeInt8(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint8FromInt(value.address.$4),
            offset: 13,
          );

        case i13.TypesIpSocketAddressIpv6(payload: final value):
          i0.memory.storeInt8(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            const i2.WasmI32(1),
            offset: 4,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.port),
            offset: 8,
          );
          i0.memory.storeInt32(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.fromInt(value.flowInfo),
            offset: 12,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$1),
            offset: 16,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$2),
            offset: 18,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$3),
            offset: 20,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$4),
            offset: 22,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$5),
            offset: 24,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$6),
            offset: 26,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$7),
            offset: 28,
          );
          i0.memory.storeInt16(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.uint16FromInt(value.address.$8),
            offset: 30,
          );
          i0.memory.storeInt32(
            (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
            i2.WasmI32.fromInt(value.scopeId),
            offset: 32,
          );
      }
    } else {
      i0.memory.storeInt8(
        (tmp0 + const i2.WasmI32(12)).toIntUnsigned(),
        const i2.WasmI32(0),
        offset: 0,
      );
    }
    var tmp5 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0.createSubtask(_import175(tmp0, tmp5)).completion;
    final tmp6 = i0.memory.loadUint8(tmp5.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp13;
    if (tmp6.toBool()) {
      final tmp7 = i0.memory.loadUint8(tmp5.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp12;
      switch (tmp7.toIntUnsigned()) {
        case 0:
          tmp12 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp12 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp12 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp12 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp12 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp12 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp12 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp12 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp12 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp12 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp12 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp12 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp12 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp12 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp8 = i0.memory.loadUint8(tmp5.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp11;
          if (tmp8.toBool()) {
            final tmp9 = i0.memory.loadInt32(tmp5.toIntUnsigned(), offset: 12);
            final tmp10 = i0.memory.loadInt32(tmp5.toIntUnsigned(), offset: 16);

            tmp11 = .some(i0.AllocatedString.read(tmp9, tmp10));
          } else {
            tmp11 = .none;
          }

          tmp12 = i13.TypesErrorCodeOther(tmp11);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp13 = .error(tmp12);
    } else {
      tmp13 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(48), const i2.WasmI32(4));
    i0.dartFree(tmp5, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp13;
  }

  @override
  Future<i0.Result<(List<int>, i13.TypesIpSocketAddress), i13.TypesErrorCode>>
  methodUdpSocketReceive({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) async {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(44));
    await i0
        .createSubtask(_import176(i2.WasmI32.fromInt(self.handle), tmp0))
        .completion;
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<(List<int>, i13.TypesIpSocketAddress), i13.TypesErrorCode>
    tmp36;
    if (tmp1.toBool()) {
      final tmp30 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp35;
      switch (tmp30.toIntUnsigned()) {
        case 0:
          tmp35 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp35 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp35 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp35 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp35 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp35 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp35 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp35 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp35 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp35 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp35 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp35 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp35 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp35 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp31 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp34;
          if (tmp31.toBool()) {
            final tmp32 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp33 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp34 = .some(i0.AllocatedString.read(tmp32, tmp33));
          } else {
            tmp34 = .none;
          }

          tmp35 = i13.TypesErrorCodeOther(tmp34);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp36 = .error(tmp35);
    } else {
      final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);
      final tmp3 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 8);

      final tmp6 = tmp2.toIntUnsigned();
      final tmp5 = List.generate(tmp3.toIntUnsigned(), growable: false, (i) {
        final elementPtr = i2.WasmI32.fromInt(tmp6 + i * 1);
        final tmp4 = i0.memory.loadUint8(elementPtr.toIntUnsigned(), offset: 0);

        return tmp4.toIntUnsigned();
      });

      final tmp7 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
      final i13.TypesIpSocketAddress tmp28;
      switch (tmp7.toIntUnsigned()) {
        case 0:
          final tmp8 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp9 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 18);
          final tmp10 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 19);
          final tmp11 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 20);
          final tmp12 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 21);
          final tmp13 = (
            tmp9.toIntUnsigned(),
            tmp10.toIntUnsigned(),
            tmp11.toIntUnsigned(),
            tmp12.toIntUnsigned(),
          );
          final tmp14 = (port: tmp8.toIntUnsigned(), address: tmp13);

          tmp28 = i13.TypesIpSocketAddressIpv4(tmp14);
        case 1:
          final tmp15 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp16 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);
          final tmp17 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 24);
          final tmp18 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 26);
          final tmp19 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 28);
          final tmp20 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 30);
          final tmp21 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 32);
          final tmp22 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 34);
          final tmp23 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 36);
          final tmp24 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 38);
          final tmp25 = (
            tmp17.toIntUnsigned(),
            tmp18.toIntUnsigned(),
            tmp19.toIntUnsigned(),
            tmp20.toIntUnsigned(),
            tmp21.toIntUnsigned(),
            tmp22.toIntUnsigned(),
            tmp23.toIntUnsigned(),
            tmp24.toIntUnsigned(),
          );
          final tmp26 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 40);
          final tmp27 = (
            port: tmp15.toIntUnsigned(),
            flowInfo: tmp16.toIntUnsigned(),
            address: tmp25,
            scopeId: tmp26.toIntUnsigned(),
          );

          tmp28 = i13.TypesIpSocketAddressIpv6(tmp27);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }
      final tmp29 = (tmp5, tmp28);

      tmp36 = .ok(tmp29);
    }

    i0.dartFree(tmp0, const i2.WasmI32(44), const i2.WasmI32(4));
    return tmp36;
  }

  @override
  i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode>
  methodUdpSocketGetLocalAddress({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
    _import177(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode> tmp30;
    if (tmp1.toBool()) {
      final tmp24 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp29;
      switch (tmp24.toIntUnsigned()) {
        case 0:
          tmp29 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp29 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp29 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp29 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp29 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp29 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp29 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp29 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp29 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp29 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp29 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp29 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp29 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp29 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp25 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp28;
          if (tmp25.toBool()) {
            final tmp26 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp27 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp28 = .some(i0.AllocatedString.read(tmp26, tmp27));
          } else {
            tmp28 = .none;
          }

          tmp29 = i13.TypesErrorCodeOther(tmp28);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .error(tmp29);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesIpSocketAddress tmp23;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 10);
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 11);
          final tmp6 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final tmp7 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 13);
          final tmp8 = (
            tmp4.toIntUnsigned(),
            tmp5.toIntUnsigned(),
            tmp6.toIntUnsigned(),
            tmp7.toIntUnsigned(),
          );
          final tmp9 = (port: tmp3.toIntUnsigned(), address: tmp8);

          tmp23 = i13.TypesIpSocketAddressIpv4(tmp9);
        case 1:
          final tmp10 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp11 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
          final tmp12 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp13 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 18);
          final tmp14 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 20);
          final tmp15 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 22);
          final tmp16 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 24);
          final tmp17 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 26);
          final tmp18 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 28);
          final tmp19 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 30);
          final tmp20 = (
            tmp12.toIntUnsigned(),
            tmp13.toIntUnsigned(),
            tmp14.toIntUnsigned(),
            tmp15.toIntUnsigned(),
            tmp16.toIntUnsigned(),
            tmp17.toIntUnsigned(),
            tmp18.toIntUnsigned(),
            tmp19.toIntUnsigned(),
          );
          final tmp21 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp22 = (
            port: tmp10.toIntUnsigned(),
            flowInfo: tmp11.toIntUnsigned(),
            address: tmp20,
            scopeId: tmp21.toIntUnsigned(),
          );

          tmp23 = i13.TypesIpSocketAddressIpv6(tmp22);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .ok(tmp23);
    }

    i0.dartFree(tmp0, const i2.WasmI32(36), const i2.WasmI32(4));
    return tmp30;
  }

  @override
  i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode>
  methodUdpSocketGetRemoteAddress({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
    _import178(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<i13.TypesIpSocketAddress, i13.TypesErrorCode> tmp30;
    if (tmp1.toBool()) {
      final tmp24 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp29;
      switch (tmp24.toIntUnsigned()) {
        case 0:
          tmp29 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp29 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp29 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp29 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp29 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp29 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp29 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp29 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp29 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp29 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp29 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp29 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp29 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp29 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp25 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp28;
          if (tmp25.toBool()) {
            final tmp26 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp27 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp28 = .some(i0.AllocatedString.read(tmp26, tmp27));
          } else {
            tmp28 = .none;
          }

          tmp29 = i13.TypesErrorCodeOther(tmp28);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .error(tmp29);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesIpSocketAddress tmp23;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          final tmp3 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 10);
          final tmp5 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 11);
          final tmp6 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final tmp7 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 13);
          final tmp8 = (
            tmp4.toIntUnsigned(),
            tmp5.toIntUnsigned(),
            tmp6.toIntUnsigned(),
            tmp7.toIntUnsigned(),
          );
          final tmp9 = (port: tmp3.toIntUnsigned(), address: tmp8);

          tmp23 = i13.TypesIpSocketAddressIpv4(tmp9);
        case 1:
          final tmp10 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 8);
          final tmp11 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
          final tmp12 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 16);
          final tmp13 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 18);
          final tmp14 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 20);
          final tmp15 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 22);
          final tmp16 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 24);
          final tmp17 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 26);
          final tmp18 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 28);
          final tmp19 = i0.memory.loadUint16(tmp0.toIntUnsigned(), offset: 30);
          final tmp20 = (
            tmp12.toIntUnsigned(),
            tmp13.toIntUnsigned(),
            tmp14.toIntUnsigned(),
            tmp15.toIntUnsigned(),
            tmp16.toIntUnsigned(),
            tmp17.toIntUnsigned(),
            tmp18.toIntUnsigned(),
            tmp19.toIntUnsigned(),
          );
          final tmp21 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 32);
          final tmp22 = (
            port: tmp10.toIntUnsigned(),
            flowInfo: tmp11.toIntUnsigned(),
            address: tmp20,
            scopeId: tmp21.toIntUnsigned(),
          );

          tmp23 = i13.TypesIpSocketAddressIpv6(tmp22);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp30 = .ok(tmp23);
    }

    i0.dartFree(tmp0, const i2.WasmI32(36), const i2.WasmI32(4));
    return tmp30;
  }

  @override
  i13.TypesIpAddressFamily methodUdpSocketGetAddressFamily({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    final tmp0 = _import179(i2.WasmI32.fromInt(self.handle));
    return i13.TypesIpAddressFamily.values[tmp0.toIntUnsigned()];
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodUdpSocketGetUnicastHopLimit({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import180(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);

      tmp9 = .ok(tmp2.toIntUnsigned());
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodUdpSocketSetUnicastHopLimit({
    required i0.Borrowed<i13.TypesUdpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import181(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI32.uint8FromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodUdpSocketGetReceiveBufferSize({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    _import182(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);

      tmp9 = .ok(tmp2.toInt());
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodUdpSocketSetReceiveBufferSize({
    required i0.Borrowed<i13.TypesUdpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import183(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }

  @override
  i0.Result<int, i13.TypesErrorCode> methodUdpSocketGetSendBufferSize({
    required i0.Borrowed<i13.TypesUdpSocket> self,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(24));
    _import184(i2.WasmI32.fromInt(self.handle), tmp0);
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<int, i13.TypesErrorCode> tmp9;
    if (tmp1.toBool()) {
      final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
      final i13.TypesErrorCode tmp8;
      switch (tmp3.toIntUnsigned()) {
        case 0:
          tmp8 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp8 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp8 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp8 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp8 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp8 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp8 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp8 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp8 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp8 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp8 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp8 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp8 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp8 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp4 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 12);
          final i0.Option<String> tmp7;
          if (tmp4.toBool()) {
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);
            final tmp6 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 20);

            tmp7 = .some(i0.AllocatedString.read(tmp5, tmp6));
          } else {
            tmp7 = .none;
          }

          tmp8 = i13.TypesErrorCodeOther(tmp7);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp9 = .error(tmp8);
    } else {
      final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);

      tmp9 = .ok(tmp2.toInt());
    }

    i0.dartFree(tmp0, const i2.WasmI32(24), const i2.WasmI32(8));
    return tmp9;
  }

  @override
  i0.Result<void, i13.TypesErrorCode> methodUdpSocketSetSendBufferSize({
    required i0.Borrowed<i13.TypesUdpSocket> self,
    required int value,
  }) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    _import185(
      i2.WasmI32.fromInt(self.handle),
      i2.WasmI64.fromInt(value),
      tmp0,
    );
    final tmp1 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 0);
    final i0.Result<void, i13.TypesErrorCode> tmp8;
    if (tmp1.toBool()) {
      final tmp2 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 4);
      final i13.TypesErrorCode tmp7;
      switch (tmp2.toIntUnsigned()) {
        case 0:
          tmp7 = i13.TypesErrorCodeAccessDenied();
        case 1:
          tmp7 = i13.TypesErrorCodeNotSupported();
        case 2:
          tmp7 = i13.TypesErrorCodeInvalidArgument();
        case 3:
          tmp7 = i13.TypesErrorCodeOutOfMemory();
        case 4:
          tmp7 = i13.TypesErrorCodeTimeout();
        case 5:
          tmp7 = i13.TypesErrorCodeInvalidState();
        case 6:
          tmp7 = i13.TypesErrorCodeAddressNotBindable();
        case 7:
          tmp7 = i13.TypesErrorCodeAddressInUse();
        case 8:
          tmp7 = i13.TypesErrorCodeRemoteUnreachable();
        case 9:
          tmp7 = i13.TypesErrorCodeConnectionRefused();
        case 10:
          tmp7 = i13.TypesErrorCodeConnectionBroken();
        case 11:
          tmp7 = i13.TypesErrorCodeConnectionReset();
        case 12:
          tmp7 = i13.TypesErrorCodeConnectionAborted();
        case 13:
          tmp7 = i13.TypesErrorCodeDatagramTooLarge();
        case 14:
          final tmp3 = i0.memory.loadUint8(tmp0.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp6;
          if (tmp3.toBool()) {
            final tmp4 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 12);
            final tmp5 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 16);

            tmp6 = .some(i0.AllocatedString.read(tmp4, tmp5));
          } else {
            tmp6 = .none;
          }

          tmp7 = i13.TypesErrorCodeOther(tmp6);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp8 = .error(tmp7);
    } else {
      tmp8 = .ok(null);
    }

    i0.dartFree(tmp0, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp8;
  }
}

@pragma("wasm:import", r"component._import186")
external i2.WasmI32 _import186(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2);

final class _Imported$14 implements i13.IpNameLookup {
  const _Imported$14();
  @override
  Future<i0.Result<List<i13.TypesIpAddress>, i13.IpNameLookupErrorCode>>
  resolveAddresses({required String name}) async {
    final tmp0 = i0.AllocatedString.allocateUtf16(name);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(20));
    await i0
        .createSubtask(_import186(tmp0.ptr, tmp0.packedLength, tmp1))
        .completion;
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<List<i13.TypesIpAddress>, i13.IpNameLookupErrorCode> tmp29;
    if (tmp2.toBool()) {
      final tmp23 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i13.IpNameLookupErrorCode tmp28;
      switch (tmp23.toIntUnsigned()) {
        case 0:
          tmp28 = i13.IpNameLookupErrorCodeAccessDenied();
        case 1:
          tmp28 = i13.IpNameLookupErrorCodeInvalidArgument();
        case 2:
          tmp28 = i13.IpNameLookupErrorCodeNameUnresolvable();
        case 3:
          tmp28 = i13.IpNameLookupErrorCodeTemporaryResolverFailure();
        case 4:
          tmp28 = i13.IpNameLookupErrorCodePermanentResolverFailure();
        case 5:
          final tmp24 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 8);
          final i0.Option<String> tmp27;
          if (tmp24.toBool()) {
            final tmp25 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 12);
            final tmp26 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 16);

            tmp27 = .some(i0.AllocatedString.read(tmp25, tmp26));
          } else {
            tmp27 = .none;
          }

          tmp28 = i13.IpNameLookupErrorCodeOther(tmp27);

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp29 = .error(tmp28);
    } else {
      final tmp3 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp4 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 8);

      final tmp22 = tmp3.toIntUnsigned();
      final tmp21 = List.generate(tmp4.toIntUnsigned(), growable: false, (i) {
        final elementPtr = i2.WasmI32.fromInt(tmp22 + i * 18);
        final tmp5 = i0.memory.loadUint8(elementPtr.toIntUnsigned(), offset: 0);
        final i13.TypesIpAddress tmp20;
        switch (tmp5.toIntUnsigned()) {
          case 0:
            final tmp6 = i0.memory.loadUint8(
              elementPtr.toIntUnsigned(),
              offset: 2,
            );
            final tmp7 = i0.memory.loadUint8(
              elementPtr.toIntUnsigned(),
              offset: 3,
            );
            final tmp8 = i0.memory.loadUint8(
              elementPtr.toIntUnsigned(),
              offset: 4,
            );
            final tmp9 = i0.memory.loadUint8(
              elementPtr.toIntUnsigned(),
              offset: 5,
            );
            final tmp10 = (
              tmp6.toIntUnsigned(),
              tmp7.toIntUnsigned(),
              tmp8.toIntUnsigned(),
              tmp9.toIntUnsigned(),
            );

            tmp20 = i13.TypesIpAddressIpv4(tmp10);
          case 1:
            final tmp11 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 2,
            );
            final tmp12 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 4,
            );
            final tmp13 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 6,
            );
            final tmp14 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 8,
            );
            final tmp15 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 10,
            );
            final tmp16 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 12,
            );
            final tmp17 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 14,
            );
            final tmp18 = i0.memory.loadUint16(
              elementPtr.toIntUnsigned(),
              offset: 16,
            );
            final tmp19 = (
              tmp11.toIntUnsigned(),
              tmp12.toIntUnsigned(),
              tmp13.toIntUnsigned(),
              tmp14.toIntUnsigned(),
              tmp15.toIntUnsigned(),
              tmp16.toIntUnsigned(),
              tmp17.toIntUnsigned(),
              tmp18.toIntUnsigned(),
            );

            tmp20 = i13.TypesIpAddressIpv6(tmp19);

          default:
            throw ArgumentError('Invalid discrimant value for variant');
        }

        return tmp20;
      });

      tmp29 = .ok(tmp21);
    }

    i0.dartFree(tmp1, const i2.WasmI32(20), const i2.WasmI32(4));
    return tmp29;
  }
}

@pragma("wasm:import", r"component._import187")
external i2.WasmVoid _import187(i2.WasmI64 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import188")
external i2.WasmI64 _import188();

final class _Imported$15 implements i14.Random {
  const _Imported$15();
  @override
  List<int> getRandomBytes({required int maxLen}) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import187(i2.WasmI64.fromInt(maxLen), tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);

    final tmp5 = tmp1.toIntUnsigned();
    final tmp4 = List.generate(tmp2.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp5 + i * 1);
      final tmp3 = i0.memory.loadUint8(elementPtr.toIntUnsigned(), offset: 0);

      return tmp3.toIntUnsigned();
    });

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp4;
  }

  @override
  int getRandomU64() {
    final tmp0 = _import188();
    return tmp0.toInt();
  }
}

@pragma("wasm:import", r"component._import189")
external i2.WasmVoid _import189(i2.WasmI64 p0, i2.WasmI32 p1);
@pragma("wasm:import", r"component._import190")
external i2.WasmI64 _import190();

final class _Imported$16 implements i14.Insecure {
  const _Imported$16();
  @override
  List<int> getInsecureRandomBytes({required int maxLen}) {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));
    _import189(i2.WasmI64.fromInt(maxLen), tmp0);
    final tmp1 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt32(tmp0.toIntUnsigned(), offset: 4);

    final tmp5 = tmp1.toIntUnsigned();
    final tmp4 = List.generate(tmp2.toIntUnsigned(), growable: false, (i) {
      final elementPtr = i2.WasmI32.fromInt(tmp5 + i * 1);
      final tmp3 = i0.memory.loadUint8(elementPtr.toIntUnsigned(), offset: 0);

      return tmp3.toIntUnsigned();
    });

    i0.dartFree(tmp0, const i2.WasmI32(8), const i2.WasmI32(4));
    return tmp4;
  }

  @override
  int getInsecureRandomU64() {
    final tmp0 = _import190();
    return tmp0.toInt();
  }
}

@pragma("wasm:import", r"component._import191")
external i2.WasmVoid _import191(i2.WasmI32 p0);

final class _Imported$17 implements i14.InsecureSeed {
  const _Imported$17();
  @override
  (int, int) getInsecureSeed() {
    var tmp0 = i0.mallocAligned(const i2.WasmI32(8), const i2.WasmI32(16));
    _import191(tmp0);
    final tmp1 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 0);
    final tmp2 = i0.memory.loadInt64(tmp0.toIntUnsigned(), offset: 8);
    final tmp3 = (tmp1.toInt(), tmp2.toInt());
    i0.dartFree(tmp0, const i2.WasmI32(16), const i2.WasmI32(8));
    return tmp3;
  }
}

late i1.TestedModule _unnamedExport31;
late i10.Run _unnamedExport20;

final class EngineProbeImports {
  const EngineProbeImports._();

  i1.ResultCollector get testsResultCollector => const _Imported$30();
  i3.Client get httpClient => const _Imported$2();
  i5.Session get pluginHostSession => const _Imported$4();
  i6.Registry get pluginAdminRegistry => const _Imported$3();
  i7.Runtime get componentRuntimeRuntime => const _Imported$0();
  i8.Policy get policyPolicy => const _Imported$6();
  i9.Process get processProcess => const _Imported$33();
  i10.Environment get cliEnvironment => const _Imported$18();
  i10.Exit get cliExit => const _Imported$19();
  i10.Stdin get cliStdin => const _Imported$22();
  i10.Stdout get cliStdout => const _Imported$23();
  i10.Stderr get cliStderr => const _Imported$24();
  i10.TerminalStdin get cliTerminalStdin => const _Imported$27();
  i10.TerminalStdout get cliTerminalStdout => const _Imported$28();
  i10.TerminalStderr get cliTerminalStderr => const _Imported$29();
  i11.MonotonicClock get clocksMonotonicClock => const _Imported$8();
  i11.SystemClock get clocksSystemClock => const _Imported$9();
  i12.Types get filesystemTypes => const _Imported$11();
  i12.Preopens get filesystemPreopens => const _Imported$12();
  i13.Types get socketsTypes => const _Imported$13();
  i13.IpNameLookup get socketsIpNameLookup => const _Imported$14();
  i14.Random get randomRandom => const _Imported$15();
  i14.Insecure get randomInsecure => const _Imported$16();
  i14.InsecureSeed get randomInsecureSeed => const _Imported$17();
}

@i15.RecordUse()
void engineProbeComponent(
  ({i1.TestedModule unnamedExport31, i10.Run unnamedExport20}) Function(
    EngineProbeImports,
  )
  defineComponent,
) {
  final res = defineComponent(const EngineProbeImports._());
  _unnamedExport31 = res.unnamedExport31;
  _unnamedExport20 = res.unnamedExport20;
}

@pragma('wasm:export', r'component_0')
i2.WasmI32 _component_0() {
  final tmp0 = _unnamedExport31.countTests();
  return i2.WasmI32.fromInt(tmp0);
}

@pragma('wasm:export', r'component_1')
i2.WasmI32 _component_1(i2.WasmI32 p0) {
  final asyncExitCode = i0.spawnTask(
    run: () async {
      await _unnamedExport31.invokeTest(number: p0.toIntUnsigned());
      _component_1taskReturn();
    },
    debugName: 'invoke-test',
  );
  return asyncExitCode.toWasmI32();
}

@pragma('wasm:import', 'component._component_1taskReturn')
external i2.WasmVoid _component_1taskReturn();
@pragma('wasm:export', r'component_2')
i2.WasmI32 _component_2() {
  final asyncExitCode = i0.spawnTask(
    run: () async {
      final tmp0 = await _unnamedExport20.run();
      i2.WasmI32 tmp1;
      switch (tmp0) {
        case i0.OkResult(:final value):
          tmp1 = const i2.WasmI32(0);

        case i0.ErrorResult(:final value):
          tmp1 = const i2.WasmI32(1);
      }
      _component_2taskReturn(tmp1);
    },
    debugName: 'run',
  );
  return asyncExitCode.toWasmI32();
}

@pragma('wasm:import', 'component._component_2taskReturn')
external i2.WasmVoid _component_2taskReturn(i2.WasmI32 p0);
