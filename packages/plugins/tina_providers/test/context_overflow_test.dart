/// A context overflow is terminal in every budget: the provider's typed
/// 400 is never failed over and never retried, and a request the policy
/// projects past the model's window is refused before any round-trip —
/// with the same actionable message. Normal-size requests are untouched.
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

ProviderPolicyPlugin policy(List<ProviderTarget> targets,
        {int? Function(String)? window, RequestLimits limits = const RequestLimits()}) =>
    ProviderPolicyPlugin(
        targets: (_) => targets,
        limits: limits,
        contextWindowOf: window,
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

  test('a request projected past the window is refused before any '
      'round-trip, with the numbers and what to do', () async {
    final member = Stub(() => Stream.value(answer));
    final p = policy([ProviderTarget(id: 'a', create: () => member)],
        window: (_) => 1000);
    addTearDown(p.closeSession);

    final events = await run(p.mainProvider('x'),
        system: 'x' * 8000 // ~2000 estimated tokens
        );

    final error = events.whereType<StreamError>().single;
    expect(error.providerCode, 'context_overflow');
    expect(error.requiresUserAction, isTrue);
    expect(error.error, contains("The session's context is full"));
    expect(error.error, contains('projected at about'));
    expect(error.error, contains('context window is 1000'));
    expect(error.error, contains('Start a new session'));
    expect(error.error, contains('nothing was sent'));
    expect(member.calls, 0, reason: 'no provider round-trip');
    expect(p.sessionEstimatedTokens, 0, reason: 'a request never sent books nothing');
  });

  test('normal-size requests are untouched by the guard; an unknown window '
      'leaves it off', () async {
    final member = Stub(() => Stream.value(answer));
    final guarded = policy([ProviderTarget(id: 'a', create: () => member)],
        window: (_) => 100000);
    addTearDown(guarded.closeSession);
    expect(await run(guarded.mainProvider('x')), [answer]);
    expect(member.calls, 1);

    final unknown = policy([ProviderTarget(id: 'a', create: () => member)],
        window: (_) => null);
    addTearDown(unknown.closeSession);
    expect(await run(unknown.mainProvider('x'), system: 'x' * 8000), [answer]);
    expect(member.calls, 2);
  });

  test('the window follows the model it is asked about', () async {
    final member = Stub(() => Stream.value(answer));
    final p = policy([ProviderTarget(id: 'a', create: () => member)],
        window: (model) => model == 'small' ? 500 : 100000);
    addTearDown(p.closeSession);
    final provider = p.mainProvider('small');
    final events = await provider
        .send(system: 'x' * 4000, messages: const [], tools: const [])
        .toList();
    expect(events.whereType<StreamError>().single.providerCode, 'context_overflow');
    expect(member.calls, 0);
  });
}
