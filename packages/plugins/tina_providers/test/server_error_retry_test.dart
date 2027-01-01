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

  test('once every member failed with a 5xx, the LAST member is the one '
      'retried — not the rotation\'s next, which is the first again',
      () async {
    final a = Scripted([
      [const StreamError('HTTP 502', statusCode: 502)],
      [const StreamError('HTTP 502', statusCode: 502)],
    ]);
    final b = Scripted([
      [const StreamError('HTTP 502', statusCode: 502)],
      null, // recovers on the retry
    ]);
    final waits = <Duration>[];
    final policy = ProviderPolicyPlugin(
        targets: (_) => [
              ProviderTarget(id: 'a', create: () => a),
              ProviderTarget(id: 'b', create: () => b),
            ],
        limits: const RequestLimits(serverErrorRetries: 1),
        transportWait: (delay, aborted) async {
          waits.add(delay);
          return true;
        },
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = await run(policy.mainProvider('x'));

    expect([a.calls, b.calls], [1, 2],
        reason: 'docs/engine2-config.md: the last member is retried');
    expect(waits, [const Duration(seconds: 1)]);
    expect(events.last, answer);
    expect(events.whereType<StreamError>(), isEmpty);
  });

  test('with three members the retry stays on the third, not back to the first',
      () async {
    final members = [for (var i = 0; i < 3; i++) Scripted(
        List.filled(5, [const StreamError('HTTP 503', statusCode: 503)]))];
    final waits = <Duration>[];
    final policy = ProviderPolicyPlugin(
        targets: (_) => [
              for (var i = 0; i < members.length; i++)
                ProviderTarget(id: '${i}', create: () => members[i]),
            ],
        limits: const RequestLimits(serverErrorRetries: 2),
        transportWait: (delay, aborted) async {
          waits.add(delay);
          return true;
        },
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = await run(policy.mainProvider('x'));

    expect(members.map((m) => m.calls).toList(), [1, 1, 3],
        reason: 'c is tried once by failover, then twice more by the 5xx loop');
    expect(waits, hasLength(2));
    expect(events.whereType<StreamError>().single.statusCode, 503);
  });

  test('a 429 after a 5xx retry still rotates away from that member',
      () async {
    final a = Scripted([
      [const StreamError('HTTP 502', statusCode: 502)],
    ]);
    final b = Scripted([
      [const StreamError('HTTP 502', statusCode: 502)],
      [const StreamError('rate limited', statusCode: 429)],
    ]);
    final policy = ProviderPolicyPlugin(
        targets: (_) => [
              ProviderTarget(id: 'a', create: () => a),
              ProviderTarget(id: 'b', create: () => b),
            ],
        limits: const RequestLimits(
            serverErrorRetries: 1, rateLimitRetries: 1),
        transportWait: (_, __) async => true,
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = await run(policy.mainProvider('x'));

    expect([a.calls, b.calls], [2, 2],
        reason: '502 retries b, then its 429 retry rotates to a');
    expect(events.last, answer);
  });

  test('mixed retries never shrink the untried pool budget', () async {
    final a = Scripted([
      [const StreamError('rate limited', statusCode: 429)],
    ]);
    final b = Scripted(List.filled(5, [serverError]));
    final c = Scripted([null]);
    final policy = ProviderPolicyPlugin(
        targets: (_) => [
              ProviderTarget(id: 'a', create: () => a),
              ProviderTarget(id: 'b', create: () => b),
              ProviderTarget(id: 'c', create: () => c),
            ],
        limits: const RequestLimits(
            rateLimitRetries: 1, serverErrorRetries: 0),
        transportWait: (_, __) async => true,
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = await run(policy.mainProvider('x'));

    expect([a.calls, b.calls, c.calls], [1, 1, 1],
        reason: 'the early 429 must not cancel failover to the healthy member');
    expect(events.last, answer);
  });

  test('429, empty and 5xx failures still reach the fourth member', () async {
    final a = Scripted([
      [const StreamError('rate limited', statusCode: 429)],
    ]);
    final b = Scripted([
      [const MessageComplete(content: [], stopReason: 'end_turn')],
    ]);
    final c = Scripted(List.filled(5, [serverError]));
    final d = Scripted([null]);
    final policy = ProviderPolicyPlugin(
        targets: (_) => [
              ProviderTarget(id: 'a', create: () => a),
              ProviderTarget(id: 'b', create: () => b),
              ProviderTarget(id: 'c', create: () => c),
              ProviderTarget(id: 'd', create: () => d),
            ],
        transportWait: (_, __) async => true,
        transportJitter: () => 1.0);
    addTearDown(policy.closeSession);

    final events = await run(policy.mainProvider('x'));

    expect([a.calls, b.calls, c.calls, d.calls], [1, 1, 1, 1],
        reason: 'recovery attempts extend, rather than replace, the pool walk');
    expect(events.last, answer);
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
