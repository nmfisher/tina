/// Dedicated 5xx retry loop: a pre-publication server error (Cloudflare
/// 520, 502, 503, …) retries with backoff on its OWN per-request budget
/// — separate from the 429 budget, the empty-completion budget and the
/// shared recovery — once the pool is exhausted (failover to another
/// member is tried first). Exhausted or disabled, the error surfaces
/// unchanged. Nothing here sleeps: the waits ride a recording fake and
/// the jitter is pinned.
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_providers/tina_providers.dart';

final class Scripted extends LlmProvider {
  Scripted(this.behavior) : super('scripted');
  final List<List<StreamEvent>?> behavior;
  int calls = 0;

  @override
  Stream<StreamEvent> send(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) {
    final index = calls++;
    if (index >= behavior.length) return Stream.value(answer);
    final entry = behavior[index];
    if (entry == null) return Stream.value(answer);
    return Stream.fromIterable(entry);
  }

  @override
  void close() {}
}

const answer = MessageComplete(
    content: [TextBlock('answer')],
    stopReason: 'end_turn',
    usage: TokenUsage(inputTokens: 3, outputTokens: 2));

const serverError = StreamError('HTTP 520', statusCode: 520);

({
  ProviderPolicyPlugin policy,
  Scripted member,
  List<Duration> waits,
}) harness(
  Scripted member, {
  RequestLimits limits = const RequestLimits(),
  double jitter = 1.0,
  Future<bool> Function(Duration, Future<void>)? wait,
  List<ProviderTarget>? pool,
}) {
  final waits = <Duration>[];
  final policy = ProviderPolicyPlugin(
      targets: (_) => pool ?? [ProviderTarget(id: 'a', create: () => member)],
      limits: limits,
      transportWait: wait ??
          (delay, aborted) async {
            waits.add(delay);
            return true;
          },
      transportJitter: () => jitter);
  return (policy: policy, member: member, waits: waits);
}

Future<List<StreamEvent>> run(LlmProvider provider) =>
    provider.send(system: '', messages: const [], tools: const []).toList();

void main() {
  test('a 520 retries with backoff and the answer is served', () async {
    final member = Scripted([
      [serverError],
      [serverError],
      null,
    ]);
    final h = harness(member);
    addTearDown(h.policy.closeSession);

    final events = await run(h.policy.mainProvider('x'));

    expect(h.member.calls, 3);
    expect(h.waits, [const Duration(seconds: 1), const Duration(seconds: 2)]);
    expect(events.last, answer);
    expect(events.whereType<StreamError>(), isEmpty);
    final notices = events
        .whereType<StreamNotice>()
        .map((n) => n.text)
        .where((t) => t.startsWith('server error (HTTP 520) - attempt'))
        .toList();
    expect(notices, [
      'server error (HTTP 520) - attempt 2/3, next in ~1s',
      'server error (HTTP 520) - attempt 3/3, next in ~2s',
    ]);
  });

  test('the default budget is 2 extra attempts then surfaces', () async {
    final member = Scripted(List.filled(10, [serverError]));
    final h = harness(member);
    addTearDown(h.policy.closeSession);

    final events = await run(h.policy.mainProvider('x'));

    expect(h.member.calls, serverErrorRetryLimit + 1);
    expect(h.waits, [const Duration(seconds: 1), const Duration(seconds: 2)]);
    final error = events.whereType<StreamError>().single;
    expect(error.statusCode, 520);
  });

  test('server_error_retries = 0: a 5xx surfaces immediately', () async {
    final member = Scripted(List.filled(5, [serverError]));
    final h = harness(member,
        limits: const RequestLimits(serverErrorRetries: 0));
    addTearDown(h.policy.closeSession);

    final events = await run(h.policy.mainProvider('x'));

    expect(h.member.calls, 1);
    expect(h.waits, isEmpty);
    expect(events.whereType<StreamError>().single.statusCode, 520);
    expect(events.whereType<StreamNotice>(), isEmpty);
  });

  test('a pool member is still tried first; the retry stays on the last',
      () async {
    final bad = Scripted(List.filled(5, [serverError]));
    final good = Scripted([null]);
    final waits = <Duration>[];
    final policy = ProviderPolicyPlugin(
        targets: (_) => [
              ProviderTarget(id: 'bad', create: () => bad),
              ProviderTarget(id: 'good', create: () => good),
            ],
        transportWait: (delay, aborted) async {
          waits.add(delay);
          return true;
        },
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = await run(policy.mainProvider('x'));

    expect(events.last, answer);
    expect(bad.calls, 1);
    expect(good.calls, 1, reason: 'failover reached the healthy member');
    expect(waits, isEmpty, reason: 'no backoff when another member answers');
  });

  test('a published (mid-stream) 520 stays terminal', () async {
    final member = Scripted([
      [const TextDelta('partial'), serverError],
    ]);
    final h = harness(member);
    addTearDown(h.policy.closeSession);

    final events = await run(h.policy.mainProvider('x'));

    expect(events.whereType<TextDelta>().single.text, 'partial');
    expect(events.whereType<StreamError>().single.statusCode, 520);
    expect(h.member.calls, 1);
    expect(h.waits, isEmpty);
  });

  test('a 5xx requiring user action is terminal, no retry', () async {
    final member = Scripted([
      [
        const StreamError('account suspended',
            statusCode: 520, requiresUserAction: true),
      ],
    ]);
    final h = harness(member);
    addTearDown(h.policy.closeSession);

    final events = await run(h.policy.mainProvider('x'));

    expect(h.member.calls, 1);
    expect(h.waits, isEmpty);
    expect(events.whereType<StreamError>().single.requiresUserAction, true);
  });

  test('cancellation during a backoff wait aborts cleanly', () async {
    final member = Scripted(List.filled(10, [serverError]));
    var waitAborted = false;
    final policy = ProviderPolicyPlugin(
        targets: (_) => [ProviderTarget(id: 'a', create: () => member)],
        transportWait: (delay, aborted) async {
          waitAborted = true;
          return false;
        },
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = <StreamEvent>[];
    final done = Completer<void>();
    final subscription = policy
        .mainProvider('x')
        .send(system: '', messages: const [], tools: const [])
        .listen(events.add, onDone: done.complete);
    await done.future;
    await subscription.cancel();

    expect(waitAborted, isTrue);
    expect(member.calls, 1);
    expect(events.whereType<StreamError>(), isEmpty);
  });

  test('the setting parses from the limits table and reaches the policy', () {
    final limits = RequestLimits.fromMap({'server_error_retries': 3});
    expect(limits.serverErrorRetries, 3);
    expect(RequestLimits.fromMap(const {}).serverErrorRetries,
        serverErrorRetryLimit);
    expect(() => RequestLimits.fromMap({'server_error_retries': -1}),
        throwsFormatException);
    expect(() => RequestLimits.fromMap({'server_error_retries': 'many'}),
        throwsFormatException);
    final setting = providerLimitSettings
        .firstWhere((s) => s.id == 'tina/providers/server_error_retries');
    expect(setting.defaultValue, serverErrorRetryLimit);
    expect(setting.minimum, 0);
    expect(setting.configPath, ['limits', 'server_error_retries']);
  });

  test('updateLimits changes the budget live', () async {
    final member = Scripted(List.filled(10, [serverError]));
    final h = harness(member);
    addTearDown(h.policy.closeSession);

    h.policy.updateLimits(const RequestLimits(serverErrorRetries: 1));
    final events = await run(h.policy.mainProvider('x'));
    expect(h.member.calls, 2);
    expect(h.waits, [const Duration(seconds: 1)]);
    expect(events.whereType<StreamError>().single.statusCode, 520);
  });
}
