import 'dart:async';

import 'package:test/test.dart';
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
      (inspectionInterface, 'on-input', 'test'),
    );
    inspections++;
    return await answer();
  }

  @override
  void close() => closes++;
}

void main() {
  test(
    'checks identity before sending input and reopens after an invalid reply',
    () async {
      final runtime = _Runtime();
      final guard = InstalledComponent(runtime, grokGuardArtifact);
      runtime.create = () => _Instance('wrong', () => {'none': true});
      await expectLater(guard.inspect('test'), throwsStateError);
      expect(runtime.instances.single.inspections, 0);
      expect(runtime.instances.single.closes, 1);

      runtime.create = () =>
          _Instance(grokGuardArtifact.id, () => 'untagged reply');
      await expectLater(guard.inspect('test'), throwsStateError);
      expect(runtime.instances.last.closes, 1);

      runtime.create = () =>
          _Instance(grokGuardArtifact.id, () => {'some': 'OK?'});
      expect(await guard.inspect('test'), 'OK?');
      expect(await guard.inspect('test'), 'OK?');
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
      final first = expectLater(guard.inspect('test'), throwsStateError);
      final second = expectLater(guard.inspect('test'), throwsStateError);
      await entered.future;
      guard.close();
      expect(runtime.instances.single.closes, 0);
      reply.complete({'none': true});
      await Future.wait([first, second]);
      expect(runtime.instances.single.inspections, 1);
      expect(runtime.instances.single.closes, 1);
    },
  );
}
