import 'dart:async';

import 'package:tina_engine_2/component_hooks.dart';

abstract interface class ComponentRuntime {
  Future<ComponentInstance> open(String artifact);
}

abstract interface class ComponentInstance {
  Future<Object?> invoke(
    String interface,
    String function,
    List<String?> arguments,
  );
  void close();
}

const pluginInterface = 'tina:plugin-probe/plugin@0.1.0';

typedef ComponentArtifact = ({String id, String filename});
const systemInstructionArtifact = (
  id: 'tina/system-instruction',
  filename: 'system-instruction.component.wasm',
);
const grokGuardArtifact = (
  id: 'tina/grok-guard',
  filename: 'grok-guard.component.wasm',
);

/// One mounted Dart plugin owns one lazy instance. Serializing calls keeps a
/// cancelled turn and its successor from closing each other's borrowed handle.
final class InstalledComponent {
  InstalledComponent(this.runtime, this.artifact);
  final ComponentRuntime runtime;
  final ComponentArtifact artifact;
  ComponentInstance? _instance;
  Future<void> _tail = Future.value();
  int _pending = 0;
  bool _closed = false;

  Future<T> call<T>(
    String interface,
    String function,
    List<String?> args,
    T Function(Object?) decode,
  ) {
    if (_closed) return Future.error(StateError('${artifact.id} is closed'));
    _pending++;
    final result = _tail.then((_) async {
      try {
        if (_closed) throw StateError('${artifact.id} is closed');
        var instance = _instance;
        if (instance == null) {
          instance = _instance = await runtime.open(artifact.filename);
          final descriptor = await instance.invoke(
            pluginInterface,
            'describe',
            [],
          );
          if (descriptor is! Map || descriptor['id'] != artifact.id) {
            throw StateError(
              '${artifact.filename} must declare ${artifact.id}',
            );
          }
        }
        if (_closed) throw StateError('${artifact.id} is closed');
        final value = await instance.invoke(interface, function, args);
        if (_closed) throw StateError('${artifact.id} is closed');
        return decode(value);
      } catch (_) {
        _drop();
        rethrow;
      } finally {
        _pending--;
        if (_closed && _pending == 0) _drop();
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<InputAction> onInput(String text) =>
      call(pluginInterface, 'on-input', [text], (value) {
        return switch (value) {
          {'proceed': null} => const Proceed(),
          {'rewrite': final String text} => RewriteInput(text),
          {'cancel': final String reason} => CancelInput(reason),
          {
            'confirm': {
              'operation': final String operation,
              'target': final String target,
              'reason': final String reason,
              'if-denied': final String ifDenied,
            },
          }
              when reason.trim().isNotEmpty =>
            ConfirmInput(
              operation: operation,
              target: target,
              reason: reason,
              ifDenied: ifDenied,
            ),
          _ => throw StateError('Invalid on-input result from ${artifact.id}'),
        };
      });

  Future<String> prompt() =>
      call(pluginInterface, 'run', [null, 'prompt'], (value) {
        if (value case {'ok': final String section}) return section;
        throw StateError('${artifact.id} failed to supply its prompt: $value');
      });

  void close() {
    _closed = true;
    if (_pending == 0) _drop();
  }

  void _drop() {
    final instance = _instance;
    _instance = null;
    instance?.close();
  }
}
