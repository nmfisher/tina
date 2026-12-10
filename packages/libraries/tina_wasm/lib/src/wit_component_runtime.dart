import 'dart:convert';

import 'package:wasm_components/wasm_components.dart';

import 'components/tina_component_runtime.dart' as wit;
import 'installed_component.dart';

final class WitComponentRuntime implements ComponentRuntime {
  const WitComponentRuntime(this.runtime);
  final wit.Runtime runtime;

  @override
  Future<ComponentInstance> open(String artifact) async =>
      switch (await runtime.open(artifact: artifact)) {
        OkResult(:final value) => _Instance(runtime, value),
        ErrorResult(:final value) => throw StateError(
          'Could not open $artifact: $value',
        ),
      };
}

final class _Instance implements ComponentInstance {
  _Instance(this.runtime, this.handle);
  final wit.Runtime runtime;
  final Owned<wit.RuntimeInstance> handle;

  @override
  Future<Object?> invoke(
    String interface,
    String function,
    List<String?> arguments,
  ) async {
    final result = await runtime.invoke(
      target: handle.borrow(),
      interfaceName: interface,
      functionName: function,
      arguments: [
        for (final arg in arguments)
          arg == null ? Option.none : Option.some(arg),
      ],
    );
    return switch (result) {
      OkResult(:final value) => jsonDecode(value),
      ErrorResult(:final value) => throw StateError(
        '$interface#$function: $value',
      ),
    };
  }

  @override
  void close() => handle.drop();
}
