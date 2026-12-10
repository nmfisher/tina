// ignore_for_file: type=warning
import r'package:wasm_components/wasm_components.dart' as i0;

import r'tina_plugin_probe.dart' as i1;

// ignore: import_internal_library
import r'dart:_wasm' as i2;

import r'package:meta/meta.dart' as i3;

final class _Imported$0 implements i1.ServiceTypes {
  const _Imported$0();
}

@pragma("wasm:import", r"component._import0")
external i2.WasmVoid _import0(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
);

final class _Imported$2 implements i1.EngineService {
  const _Imported$2();
  @override
  i0.Result<String, i1.EngineServiceServiceError> call({
    required i0.Borrowed<i1.ServiceTypesService> service,
    required String request,
  }) {
    final tmp0 = i0.AllocatedString.allocateUtf16(request);
    var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(12));
    _import0(
      i2.WasmI32.fromInt(service.handle),
      tmp0.ptr,
      tmp0.packedLength,
      tmp1,
    );
    final tmp2 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 0);
    final i0.Result<String, i1.EngineServiceServiceError> tmp7;
    if (tmp2.toBool()) {
      final tmp5 = i0.memory.loadUint8(tmp1.toIntUnsigned(), offset: 4);
      final i1.EngineServiceServiceError tmp6;
      switch (tmp5.toIntUnsigned()) {
        case 0:
          tmp6 = i1.EngineServiceServiceErrorDenied();
        case 1:
          tmp6 = i1.EngineServiceServiceErrorUnavailable();

        default:
          throw ArgumentError('Invalid discrimant value for variant');
      }

      tmp7 = .error(tmp6);
    } else {
      final tmp3 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 4);
      final tmp4 = i0.memory.loadInt32(tmp1.toIntUnsigned(), offset: 8);

      tmp7 = .ok(i0.AllocatedString.read(tmp3, tmp4));
    }

    tmp0.free();
    i0.dartFree(tmp1, const i2.WasmI32(12), const i2.WasmI32(4));
    return tmp7;
  }
}

late i1.Plugin _unnamedExport3;

final class PluginComponentImports {
  const PluginComponentImports._();

  i1.EngineService get pluginProbeEngineService => const _Imported$2();
}

@pragma('wasm:import', r'component._drop$6')
external i2.WasmVoid _drop$6Raw(i2.WasmI32 handle);

void _drop$6(int handle) {
  _drop$6Raw(i2.WasmI32.fromInt(handle));
}

@i3.RecordUse()
void pluginComponentComponent(
  i1.Plugin Function(PluginComponentImports) defineComponent,
) {
  final res = defineComponent(const PluginComponentImports._());
  _unnamedExport3 = res;
}

@pragma('wasm:export', r'component_0')
i2.WasmI32 _component_0(i2.WasmI32 p0, i2.WasmI32 p1, i2.WasmI32 p2) {
  final _borrowCleanups = <void Function()>[];
  try {
    final tmp0 = i0.Borrowed<i1.ServiceTypesService>(p0.toIntUnsigned());
    _borrowCleanups.add(() => _drop$6(tmp0.handle));
    final tmp1 = _unnamedExport3.run(
      service: tmp0,
      input: i0.AllocatedString.read(p1, p2),
    );
    var tmp2 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(16));
    switch (tmp1) {
      case i0.OkResult(:final value):
        i0.memory.storeInt8(
          tmp2.toIntUnsigned(),
          const i2.WasmI32(0),
          offset: 0,
        );
        final tmp3 = i0.AllocatedString.allocateUtf16(value);
        i0.memory.storeInt32(
          tmp2.toIntUnsigned(),
          tmp3.packedLength,
          offset: 8,
        );
        i0.memory.storeInt32(tmp2.toIntUnsigned(), tmp3.ptr, offset: 4);

      case i0.ErrorResult(:final value):
        i0.memory.storeInt8(
          tmp2.toIntUnsigned(),
          const i2.WasmI32(1),
          offset: 0,
        );
        switch (value) {
          case i1.PluginPluginErrorRejected(payload: final value):
            i0.memory.storeInt8(
              tmp2.toIntUnsigned(),
              const i2.WasmI32(0),
              offset: 4,
            );
            final tmp4 = i0.AllocatedString.allocateUtf16(value);
            i0.memory.storeInt32(
              tmp2.toIntUnsigned(),
              tmp4.packedLength,
              offset: 12,
            );
            i0.memory.storeInt32(tmp2.toIntUnsigned(), tmp4.ptr, offset: 8);

          case i1.PluginPluginErrorFailed(payload: final value):
            i0.memory.storeInt8(
              tmp2.toIntUnsigned(),
              const i2.WasmI32(1),
              offset: 4,
            );
            final tmp5 = i0.AllocatedString.allocateUtf16(value);
            i0.memory.storeInt32(
              tmp2.toIntUnsigned(),
              tmp5.packedLength,
              offset: 12,
            );
            i0.memory.storeInt32(tmp2.toIntUnsigned(), tmp5.ptr, offset: 8);

          case i1.PluginPluginErrorService(payload: final value):
            i0.memory.storeInt8(
              tmp2.toIntUnsigned(),
              const i2.WasmI32(2),
              offset: 4,
            );
            switch (value) {
              case i1.EngineServiceServiceErrorDenied():
                i0.memory.storeInt8(
                  tmp2.toIntUnsigned(),
                  const i2.WasmI32(0),
                  offset: 8,
                );

              case i1.EngineServiceServiceErrorUnavailable():
                i0.memory.storeInt8(
                  tmp2.toIntUnsigned(),
                  const i2.WasmI32(1),
                  offset: 8,
                );
            }
        }
    }
    return tmp2;
  } finally {
    for (final cleanup in _borrowCleanups.reversed) cleanup();
  }
}

@pragma('wasm:export', r'component_0_postreturn')
i2.WasmVoid _component_0$postreturn(i2.WasmI32 p0) {
  final tmp0 = i0.memory.loadUint8(p0.toIntUnsigned(), offset: 0);
  switch (tmp0) {
    case 0:
      final tmp1 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);
      final tmp2 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
      i0.AllocatedString(tmp1, tmp2).free();
      break;
    case 1:
      final tmp3 = i0.memory.loadUint8(p0.toIntUnsigned(), offset: 4);
      switch (tmp3) {
        case 0:
          final tmp4 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
          final tmp5 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 12);
          i0.AllocatedString(tmp4, tmp5).free();
          break;
        case 1:
          final tmp6 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
          final tmp7 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 12);
          i0.AllocatedString(tmp6, tmp7).free();
          break;
        case 2:
          break;
      }
      break;
  }
  i0.dartFree(p0, const i2.WasmI32(16), const i2.WasmI32(4));
  return i2.WasmVoid();
}

@pragma('wasm:export', r'component_1')
i2.WasmI32 _component_1() {
  final tmp0 = _unnamedExport3.describe();
  var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(16));
  final tmp2 = i0.AllocatedString.allocateUtf16(tmp0.id);
  i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp2.packedLength, offset: 4);
  i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp2.ptr, offset: 0);
  final tmp3 = i0.AllocatedString.allocateUtf16(tmp0.description);
  i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp3.packedLength, offset: 12);
  i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp3.ptr, offset: 8);
  return tmp1;
}

@pragma('wasm:export', r'component_1_postreturn')
i2.WasmVoid _component_1$postreturn(i2.WasmI32 p0) {
  final tmp0 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 0);
  final tmp1 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);
  i0.AllocatedString(tmp0, tmp1).free();
  final tmp2 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
  final tmp3 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 12);
  i0.AllocatedString(tmp2, tmp3).free();
  i0.dartFree(p0, const i2.WasmI32(16), const i2.WasmI32(4));
  return i2.WasmVoid();
}

@pragma('wasm:export', r'component_2')
i2.WasmI32 _component_2(i2.WasmI32 p0, i2.WasmI32 p1) {
  final tmp0 = _unnamedExport3.onInput(text: i0.AllocatedString.read(p0, p1));
  var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(36));
  switch (tmp0) {
    case i1.PluginInputActionProceed():
      i0.memory.storeInt8(tmp1.toIntUnsigned(), const i2.WasmI32(0), offset: 0);

    case i1.PluginInputActionRewrite(payload: final value):
      i0.memory.storeInt8(tmp1.toIntUnsigned(), const i2.WasmI32(1), offset: 0);
      final tmp2 = i0.AllocatedString.allocateUtf16(value);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp2.packedLength, offset: 8);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp2.ptr, offset: 4);

    case i1.PluginInputActionCancel(payload: final value):
      i0.memory.storeInt8(tmp1.toIntUnsigned(), const i2.WasmI32(2), offset: 0);
      final tmp3 = i0.AllocatedString.allocateUtf16(value);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp3.packedLength, offset: 8);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp3.ptr, offset: 4);

    case i1.PluginInputActionConfirm(payload: final value):
      i0.memory.storeInt8(tmp1.toIntUnsigned(), const i2.WasmI32(3), offset: 0);
      final tmp4 = i0.AllocatedString.allocateUtf16(value.operation);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp4.packedLength, offset: 8);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp4.ptr, offset: 4);
      final tmp5 = i0.AllocatedString.allocateUtf16(value.target);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp5.packedLength, offset: 16);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp5.ptr, offset: 12);
      final tmp6 = i0.AllocatedString.allocateUtf16(value.reason);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp6.packedLength, offset: 24);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp6.ptr, offset: 20);
      final tmp7 = i0.AllocatedString.allocateUtf16(value.ifDenied);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp7.packedLength, offset: 32);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp7.ptr, offset: 28);
  }
  return tmp1;
}

@pragma('wasm:export', r'component_2_postreturn')
i2.WasmVoid _component_2$postreturn(i2.WasmI32 p0) {
  final tmp0 = i0.memory.loadUint8(p0.toIntUnsigned(), offset: 0);
  switch (tmp0) {
    case 0:
      break;
    case 1:
      final tmp1 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);
      final tmp2 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
      i0.AllocatedString(tmp1, tmp2).free();
      break;
    case 2:
      final tmp3 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);
      final tmp4 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
      i0.AllocatedString(tmp3, tmp4).free();
      break;
    case 3:
      final tmp5 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);
      final tmp6 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
      i0.AllocatedString(tmp5, tmp6).free();
      final tmp7 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 12);
      final tmp8 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 16);
      i0.AllocatedString(tmp7, tmp8).free();
      final tmp9 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 20);
      final tmp10 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 24);
      i0.AllocatedString(tmp9, tmp10).free();
      final tmp11 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 28);
      final tmp12 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 32);
      i0.AllocatedString(tmp11, tmp12).free();
      break;
  }
  i0.dartFree(p0, const i2.WasmI32(36), const i2.WasmI32(4));
  return i2.WasmVoid();
}

@pragma('wasm:export', r'component_3')
i2.WasmVoid _component_3() {
  _unnamedExport3.releasePlugin();
  return i2.WasmVoid();
}

@pragma('wasm:export', r'component_4')
i2.WasmI32 _component_4() {
  final tmp0 = _unnamedExport3.listTools();
  var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(8));

  final tmp5 = i2.WasmI32.fromInt(24 * tmp0.length);
  final tmp6 = i0.mallocAligned(const i2.WasmI32(4), tmp5);
  var tmp7 = tmp6;
  for (final element in tmp0) {
    final elementPtr = tmp7;
    final tmp2 = i0.AllocatedString.allocateUtf16(element.name);
    i0.memory.storeInt32(
      elementPtr.toIntUnsigned(),
      tmp2.packedLength,
      offset: 4,
    );
    i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp2.ptr, offset: 0);
    final tmp3 = i0.AllocatedString.allocateUtf16(element.description);
    i0.memory.storeInt32(
      elementPtr.toIntUnsigned(),
      tmp3.packedLength,
      offset: 12,
    );
    i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp3.ptr, offset: 8);
    final tmp4 = i0.AllocatedString.allocateUtf16(element.inputSchema);
    i0.memory.storeInt32(
      elementPtr.toIntUnsigned(),
      tmp4.packedLength,
      offset: 20,
    );
    i0.memory.storeInt32(elementPtr.toIntUnsigned(), tmp4.ptr, offset: 16);

    tmp7 += const i2.WasmI32(24);
  }

  i0.memory.storeInt32(
    tmp1.toIntUnsigned(),
    i2.WasmI32.fromInt(tmp0.length),
    offset: 4,
  );
  i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp6, offset: 0);
  return tmp1;
}

@pragma('wasm:export', r'component_4_postreturn')
i2.WasmVoid _component_4$postreturn(i2.WasmI32 p0) {
  final tmp0 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 0);
  final tmp1 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);

  final tmp8 = tmp0.toIntUnsigned();
  for (var tmp9 = 0; tmp9 < tmp1.toIntUnsigned(); tmp9++) {
    final elementPtr = i2.WasmI32.fromInt(tmp8 + tmp9 * 24);
    final tmp2 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 0);
    final tmp3 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 4);
    i0.AllocatedString(tmp2, tmp3).free();
    final tmp4 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 8);
    final tmp5 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 12);
    i0.AllocatedString(tmp4, tmp5).free();
    final tmp6 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 16);
    final tmp7 = i0.memory.loadInt32(elementPtr.toIntUnsigned(), offset: 20);
    i0.AllocatedString(tmp6, tmp7).free();
  }
  i0.dartFree(
    tmp0,
    i2.WasmI32.fromInt(tmp1.toIntUnsigned() * 24),
    const i2.WasmI32(4),
  );

  i0.dartFree(p0, const i2.WasmI32(8), const i2.WasmI32(4));
  return i2.WasmVoid();
}

@pragma('wasm:export', r'component_5')
i2.WasmI32 _component_5(
  i2.WasmI32 p0,
  i2.WasmI32 p1,
  i2.WasmI32 p2,
  i2.WasmI32 p3,
) {
  final tmp0 = _unnamedExport3.executeTool(
    name: i0.AllocatedString.read(p0, p1),
    argsJson: i0.AllocatedString.read(p2, p3),
  );
  var tmp1 = i0.mallocAligned(const i2.WasmI32(4), const i2.WasmI32(16));
  switch (tmp0) {
    case i0.OkResult(:final value):
      i0.memory.storeInt8(tmp1.toIntUnsigned(), const i2.WasmI32(0), offset: 0);
      final tmp2 = i0.AllocatedString.allocateUtf16(value);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp2.packedLength, offset: 8);
      i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp2.ptr, offset: 4);

    case i0.ErrorResult(:final value):
      i0.memory.storeInt8(tmp1.toIntUnsigned(), const i2.WasmI32(1), offset: 0);
      switch (value) {
        case i1.PluginPluginErrorRejected(payload: final value):
          i0.memory.storeInt8(
            tmp1.toIntUnsigned(),
            const i2.WasmI32(0),
            offset: 4,
          );
          final tmp3 = i0.AllocatedString.allocateUtf16(value);
          i0.memory.storeInt32(
            tmp1.toIntUnsigned(),
            tmp3.packedLength,
            offset: 12,
          );
          i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp3.ptr, offset: 8);

        case i1.PluginPluginErrorFailed(payload: final value):
          i0.memory.storeInt8(
            tmp1.toIntUnsigned(),
            const i2.WasmI32(1),
            offset: 4,
          );
          final tmp4 = i0.AllocatedString.allocateUtf16(value);
          i0.memory.storeInt32(
            tmp1.toIntUnsigned(),
            tmp4.packedLength,
            offset: 12,
          );
          i0.memory.storeInt32(tmp1.toIntUnsigned(), tmp4.ptr, offset: 8);

        case i1.PluginPluginErrorService(payload: final value):
          i0.memory.storeInt8(
            tmp1.toIntUnsigned(),
            const i2.WasmI32(2),
            offset: 4,
          );
          switch (value) {
            case i1.EngineServiceServiceErrorDenied():
              i0.memory.storeInt8(
                tmp1.toIntUnsigned(),
                const i2.WasmI32(0),
                offset: 8,
              );

            case i1.EngineServiceServiceErrorUnavailable():
              i0.memory.storeInt8(
                tmp1.toIntUnsigned(),
                const i2.WasmI32(1),
                offset: 8,
              );
          }
      }
  }
  return tmp1;
}

@pragma('wasm:export', r'component_5_postreturn')
i2.WasmVoid _component_5$postreturn(i2.WasmI32 p0) {
  final tmp0 = i0.memory.loadUint8(p0.toIntUnsigned(), offset: 0);
  switch (tmp0) {
    case 0:
      final tmp1 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 4);
      final tmp2 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
      i0.AllocatedString(tmp1, tmp2).free();
      break;
    case 1:
      final tmp3 = i0.memory.loadUint8(p0.toIntUnsigned(), offset: 4);
      switch (tmp3) {
        case 0:
          final tmp4 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
          final tmp5 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 12);
          i0.AllocatedString(tmp4, tmp5).free();
          break;
        case 1:
          final tmp6 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 8);
          final tmp7 = i0.memory.loadInt32(p0.toIntUnsigned(), offset: 12);
          i0.AllocatedString(tmp6, tmp7).free();
          break;
        case 2:
          break;
      }
      break;
  }
  i0.dartFree(p0, const i2.WasmI32(16), const i2.WasmI32(4));
  return i2.WasmVoid();
}
