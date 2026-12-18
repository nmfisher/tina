/// A context overflow is terminal in every budget: the provider's typed
/// 400 is never failed over and never retried, and no notice announces a
/// retry that will not come.
library;

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_providers/tina_providers.dart';

final class Stub extends LlmProvider {
  Stub(this.reply) : super('stub');
  final Stream<StreamEvent> Function() reply;
  int calls = 0;
  @override
  Stream<StreamEvent> send(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) {
    calls++;
    return reply();
  }

  @override
  void close() {}
}

const answer = MessageComplete(
    content: [TextBlock('answer')], stopReason: 'end_turn');
const overflow = StreamError(
    "The session's context is full: the next request is 1232371 tokens and "
    "this model's context window is 1048576 [HTTP 400: Prompt 1232371 > "
    '1048576 maximum context length]',
    providerCode: 'context_overflow',
    requiresUserAction: true,
    statusCode: 400);

ProviderPolicyPlugin policy(List<ProviderTarget> targets) =>
    ProviderPolicyPlugin(
        targets: (_) => targets,
        transportWait: (delay, aborted) async => true,
        transportJitter: () => 1.0);


Future<List<StreamEvent>> run(LlmProvider p, {String system = 'sys'}) =>
    p.send(system: system, messages: const [], tools: const []).toList();

void main() {
  test('a provider\'s typed overflow 400 is terminal: emitted once, no '
      'failover, no notices, no budget touched', () async {
    final bad = Stub(() => Stream.value(overflow));
    final good = Stub(() => Stream.value(answer));
    final p = policy([ProviderTarget(id: 'bad', create: () => bad),
        ProviderTarget(id: 'good', create: () => good)]);
    addTearDown(p.closeSession);

    final events = await run(p.mainProvider('x'));

    expect(events, [overflow]);
    expect(bad.calls, 1);
    expect(good.calls, 0, reason: 'a full context is not the next member\'s problem');
    expect(events.whereType<StreamNotice>(), isEmpty);
  });

}
