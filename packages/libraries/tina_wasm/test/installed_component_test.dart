import 'dart:async';

import 'package:test/test.dart';
import 'package:tina_engine_2/component_hooks.dart';
import 'package:tina_wasm/src/installed_component.dart';

final class _Runtime implements ComponentRuntime {
  final instances = <_Instance>[];
  late _Instance Function() create;
  @override
  Future<ComponentInstance> open(String artifact) async {
    expect(artifact, grokGuardArtifact.filename);
    final instance = create();
    instances.add(instance);
    return instance;
  }
}

final class _Instance implements ComponentInstance {
  _Instance(this.id, this.answer);
  final String id;
  final FutureOr<Object?> Function() answer;
  int descriptions = 0;
  int inspections = 0;
  int closes = 0;
  @override
  Future<Object?> invoke(
    String interface,
    String function,
    List<String?> arguments,
  ) async {
    if (function == 'describe') {
      expect(interface, pluginInterface);
      descriptions++;
      return {'id': id};
    }
    expect(
      (interface, function, arguments.single),
      (pluginInterface, 'on-input', 'test'),
    );
    inspections++;
    return await answer();
  }

  @override
  void close() => closes++;
}

void main() {
  test(
    'standard input hook decodes unchanged, rewritten and cancelled input',
    () async {
      Object? answer = {'proceed': null};
      final runtime = _Runtime()
        ..create = () => _Instance(grokGuardArtifact.id, () => answer);
      final plugin = InstalledComponent(runtime, grokGuardArtifact);
      addTearDown(plugin.close);
      expect(await plugin.onInput('test'), isA<Proceed>());
      answer = {'rewrite': 'new'};
      expect(
        await plugin.onInput('test'),
        isA<RewriteInput>().having((a) => a.text, 'text', 'new'),
      );
      answer = {'cancel': 'blocked'};
      expect(
        await plugin.onInput('test'),
        isA<CancelInput>().having((a) => a.reason, 'reason', 'blocked'),
      );
    },
  );

  test(
    'checks identity before sending input and reopens after an invalid reply',
    () async {
      final runtime = _Runtime();
      final guard = InstalledComponent(runtime, grokGuardArtifact);
      runtime.create = () => _Instance('wrong', () => {'proceed': null});
      await expectLater(guard.onInput('test'), throwsStateError);
      expect(runtime.instances.single.inspections, 0);
      expect(runtime.instances.single.closes, 1);

      runtime.create = () =>
          _Instance(grokGuardArtifact.id, () => 'untagged reply');
      await expectLater(guard.onInput('test'), throwsStateError);
      expect(runtime.instances.last.closes, 1);

      runtime.create = () => _Instance(
        grokGuardArtifact.id,
        () => {
          'confirm': {
            'operation': 'Send?',
            'target': 'text',
            'reason': 'OK?',
            'if-denied': 'denied',
          },
        },
      );
      expect(
        await guard.onInput('test'),
        isA<ConfirmInput>().having((a) => a.reason, 'reason', 'OK?'),
      );
      expect(
        await guard.onInput('test'),
        isA<ConfirmInput>().having((a) => a.reason, 'reason', 'OK?'),
      );
      expect(runtime.instances.length, 3);
      expect(runtime.instances.last.descriptions, 1);
      guard.close();
      guard.close();
      expect(runtime.instances.last.closes, 1);
    },
  );

  test(
    'closing during a call drains the borrow and skips queued inputs',
    () async {
      final entered = Completer<void>();
      final reply = Completer<Object?>();
      final runtime = _Runtime()
        ..create = () => _Instance(grokGuardArtifact.id, () {
          entered.complete();
          return reply.future;
        });
      final guard = InstalledComponent(runtime, grokGuardArtifact);
      final first = expectLater(guard.onInput('test'), throwsStateError);
      final second = expectLater(guard.onInput('test'), throwsStateError);
      await entered.future;
      guard.close();
      expect(runtime.instances.single.closes, 0);
      reply.complete({'proceed': null});
      await Future.wait([first, second]);
      expect(runtime.instances.single.inspections, 1);
      expect(runtime.instances.single.closes, 1);
    },
  );
}
