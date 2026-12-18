/// Empty-completion recovery: a response that ends cleanly (stop / DONE)
/// with no text, no reasoning and no tool call is NOT an empty turn — the
/// policy resends the same request on its own per-request budget
/// (`empty_response_retries`, default 2), then FAILS the turn with the
/// wire's diagnostic so a headless loop can tell it from a reply.
///
/// Budgets never stack on one attempt: an attempt is classified once —
/// reasoning observed is reasoning-only (the shared recovery's),
/// finish_reason=length/max_tokens is an output limit — and no budget
/// re-arms another. Nothing here sleeps: the waits ride a fake.
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_providers/tina_providers.dart';
import 'package:tina_settings/tina_settings.dart' show ApplyAt;

/// One entry per send call: a list of events to publish, or null for the
/// standard answer. Records each attempt's system prompt.
final class Scripted extends LlmProvider {
  Scripted(this.behavior) : super('scripted');
  final List<List<StreamEvent>?> behavior;
  final systems = <String>[];
  int calls = 0;

  @override
  Stream<StreamEvent> send(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) {
    systems.add(system);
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

/// The OpenAI-compatible wire's diagnostic for Nick's headless deepseek
/// run, verbatim in shape: stop + DONE, 303,967 in, 586 out, no
/// reasoning, nothing usable (`ChatCompletionsBuilder.endError`).
const nicksEmpty = StreamError(
    'deepseek-ai/DeepSeek-V4.1-Flash returned an empty response '
    '(finish_reason=stop, DONE=true, requested max_output=32768, '
    'usage input=303967 output=586, reasoning chars=0).',
    providerCode: 'empty_completion',
    transient: true,
    usage: TokenUsage(inputTokens: 303967, outputTokens: 586));

/// The same failure on a wire that delivers its empty reply as a
/// completion with no blocks (Anthropic `end_turn` with no content).
const emptyCompletion = MessageComplete(
    content: [],
    stopReason: 'end_turn',
    usage: TokenUsage(inputTokens: 7, outputTokens: 5));

/// The wire's classification when reasoning WAS observed: not empty. The
/// wire streams the reasoning first (`ReasoningDelta`), then its
/// diagnostic — the policy's `reasoned` flag routes this to the shared
/// recovery, as before.
const reasoningOnly = StreamError(
    'test-model finished reasoning without an answer or tool call '
    '(finish_reason=stop, DONE=true, reasoning chars=8).',
    providerCode: 'reasoning_only',
    transient: true);
const reasoningThenOnly = [
  ReasoningDelta('thinking', startsBlock: true),
  reasoningOnly,
];

const rateLimited = StreamError('rate limited', statusCode: 429);

({ProviderPolicyPlugin policy, Scripted member, List<Duration> waits})
    harness(Scripted member, {RequestLimits limits = const RequestLimits()}) {
  final waits = <Duration>[];
  final policy = ProviderPolicyPlugin(
      targets: (_) => [ProviderTarget(id: 'a', create: () => member)],
      limits: limits,
      transportWait: (delay, aborted) async {
        waits.add(delay);
        return true;
      },
      transportJitter: () => 1.0);
  return (policy: policy, member: member, waits: waits);
}

Future<List<StreamEvent>> run(LlmProvider provider) =>
    provider.send(system: 'sys', messages: const [], tools: const []).toList();

Iterable<String> notices(List<StreamEvent> events) =>
    events.whereType<StreamNotice>().map((n) => n.text);

/// Runs one turn through the engine so the test sees what the turn
/// actually became — the boundary a headless loop reads.
Future<Outcome> turn(ProviderPolicyPlugin policy) async {
  final loop = AgentLoop(provider: policy.mainProvider('x'), plugins: [policy]);
  loop.mountPlugin(policy);
  return loop.runTurn(const Input('do the thing', id: '1'));
}

void main() {
  group('the brief', () {
    test('empty stop → retry → second attempt has content → the turn proceeds',
        () async {
      final h = harness(Scripted([
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 2);
      expect(events.whereType<StreamError>(), isEmpty,
          reason: 'no failure is published once a retry answers');
      expect(events.whereType<MessageComplete>().single, answer);
      expect(notices(events), [
        'empty response - attempt 2/3: the model stopped without text, '
            'reasoning or a tool call; resending the same request.'
      ]);
      // Same body: the retry's system prompt is the first attempt's,
      // byte for byte — no instruction, no "continue" nudge.
      expect(h.member.systems, ['sys', 'sys']);
      // Both attempts booked, each once.
      expect(h.policy.sessionTokens, 303967 + 586 + 3 + 2);
    });

    test('empty stop × (budget+1) → a loud failure with the diagnostic',
        () async {
      final h = harness(Scripted(List.filled(5, [nicksEmpty])));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 3, reason: 'the default budget is 2 retries');
      final error = events.whereType<StreamError>().single;
      // The wire's diagnostic rides verbatim: model, finish reason,
      // requested max_output, usage in/out, reasoning chars.
      expect(error.error, startsWith('deepseek-ai/DeepSeek-V4.1-Flash '
          'returned an empty response (finish_reason=stop, DONE=true, '
          'requested max_output=32768, usage input=303967 output=586, '
          'reasoning chars=0).'));
      expect(error.error, contains('Empty response on 3 of 3 attempts '
          '(empty_response_retries=2)'));
      expect(error.error, contains('instead of ending as a blank reply'));
      expect(error.providerCode, 'empty_completion');
      expect(error.requiresUserAction, false);
      expect(events.whereType<MessageComplete>(), isEmpty,
          reason: 'a blank reply is never published');
      expect(events.whereType<TextDelta>(), isEmpty);
      expect(notices(events), hasLength(2));
      expect(notices(events).last, startsWith('empty response - attempt 3/3'));
      // Three attempts, booked once each; the terminal error carries no
      // usage of its own, so nothing downstream can book a fourth time.
      expect(h.policy.sessionTokens, 3 * (303967 + 586));
      expect(error.usage, isNull);
    });

    test('a 429 then empty does not exhaust the empty budget', () async {
      // 429 (its budget) → empty → empty → answer: the two empty retries
      // the default allows were both still available after the 429.
      final h = harness(Scripted([
        [rateLimited],
        [nicksEmpty],
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 4);
      expect(events.last, answer);
      expect(events.whereType<StreamError>(), isEmpty);
      expect(h.waits, [const Duration(seconds: 1)],
          reason: 'only the 429 waited; an empty retry has no backoff');
      // The 429's gate cooldown also announces its slot wait; the
      // empty-retry notices are the two the default budget allows.
      expect(notices(events), contains('rate limited - attempt 2/6, next in ~1s'));
      expect(notices(events).where((t) => t.startsWith('empty response')), [
        startsWith('empty response - attempt 2/3'),
        startsWith('empty response - attempt 3/3'),
      ]);
    });

    test('the reverse holds: empty retries leave the 429 budget intact',
        () async {
      final h = harness(Scripted([
        [nicksEmpty],
        [nicksEmpty],
        [rateLimited],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 4);
      expect(events.last, answer);
      expect(h.waits, [const Duration(seconds: 1)]);
    });
  });

  group('the wire that delivers an empty reply as a completion', () {
    test('a completion with no blocks is held, retried, never published',
        () async {
      final h = harness(Scripted([
        [emptyCompletion],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 2);
      expect(events.whereType<MessageComplete>(), [answer],
          reason: 'the empty completion itself is not published');
      expect(h.policy.sessionTokens, 7 + 5 + 3 + 2);
    });

    test('blank text with a clean stop is an empty completion too', () async {
      final h = harness(Scripted([
        [
          const MessageComplete(
              content: [TextBlock('  \n')],
              stopReason: 'stop',
              usage: TokenUsage(inputTokens: 1, outputTokens: 1))
        ],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 2);
      expect(events.last, answer);
    });

    test('exhausted → the failure carries the diagnostic in the same shape',
        () async {
      final h = harness(Scripted(List.filled(5, [emptyCompletion])));
      addTearDown(h.policy.closeSession);

      final error = (await run(h.policy.mainProvider('x')))
          .whereType<StreamError>()
          .single;

      expect(h.member.calls, 3);
      expect(error.error, startsWith('x returned an empty response '
          '(finish_reason=end_turn, requested max_output=unknown, '
          'usage input=7 output=5, reasoning chars=0).'));
      expect(error.error, contains('Empty response on 3 of 3 attempts'));
      expect(error.providerCode, 'empty_completion');
    });
  });

  group('what the turn becomes (the headless boundary)', () {
    for (final (name, empty) in [
      ('stop+DONE error', nicksEmpty),
      ('no-block completion', emptyCompletion),
    ]) {
      test('budget spent on a $name ends the turn as an error, not a blank '
          'complete reply', () async {
        final h = harness(Scripted(List.filled(5, [empty])));
        addTearDown(h.policy.closeSession);

        final outcome = await turn(h.policy);

        expect(h.member.calls, 3);
        expect(outcome.stopReason, StopReason.error);
        expect(outcome.detail, startsWith('provider error: '));
        expect(outcome.detail, contains('returned an empty response'));
        expect(outcome.detail, contains('finish_reason='));
        expect(outcome.detail, contains('usage input='));
        expect(outcome.detail, contains('Empty response on 3 of 3 attempts'));
        // No blank assistant message reaches the transcript.
        expect(outcome.messages.where((m) => m.role == Role.assistant),
            isEmpty);
      });
    }

    test('a retry that answers completes the turn with that answer',
        () async {
      final h = harness(Scripted([
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final outcome = await turn(h.policy);

      expect(outcome.stopReason, StopReason.complete);
      expect(outcome.detail, 'answer');
      final replies =
          outcome.messages.where((m) => m.role == Role.assistant).toList();
      expect(replies, hasLength(1));
      expect(replies.single.content.map((b) => (b as TextBlock).text),
          ['answer']);
    });

    test('the turn log records the failure as an error turn', () async {
      final h = harness(Scripted(List.filled(5, [nicksEmpty])));
      addTearDown(h.policy.closeSession);
      final loop = AgentLoop(provider: h.policy.mainProvider('x'), plugins: [h.policy]);
      loop.mountPlugin(h.policy);

      await loop.runTurn(const Input('do the thing', id: '1'));

      final ended = loop.log.whereType<TurnEndedEntry>().single;
      expect(ended.reason, TurnStopReason.error);
      expect(loop.log.whereType<MessageAppendedEntry>()
          .where((e) => e.message.role == Role.assistant), isEmpty);
    });
  });

  group('precedence with the existing policies', () {
    test('reasoning observed is reasoning-only: the shared recovery, never '
        'the empty budget', () async {
      final h = harness(Scripted([
        reasoningThenOnly,
        reasoningThenOnly,
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      // One shared recovery; the second reasoning-only is terminal — the
      // empty budget never engages for it.
      expect(h.member.calls, 2);
      expect(events.last, isA<StreamError>());
      expect(notices(events), contains(contains('Retrying once')));
      expect(notices(events), isNot(contains(contains('empty response'))));
    });

    test('an empty stop after a reasoning-only recovery uses the empty '
        'budget; the recovery is not re-armed', () async {
      // reasoning-only → shared recovery → empty → empty retry → answer.
      final h = harness(Scripted([
        reasoningThenOnly,
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 3);
      expect(events.last, answer);
      expect(notices(events), [
        contains('Retrying once'),
        startsWith('empty response - attempt 2/3'),
      ]);
    });

    test('reasoning-only after an empty retry finds the recovery spent: '
        'terminal, no loop', () async {
      // reasoning-only → recovery → empty → empty retry → reasoning-only
      // again. The recovery fired once already; no third budget exists.
      final h = harness(Scripted([
        reasoningThenOnly,
        [nicksEmpty],
        reasoningThenOnly,
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 3);
      final error = events.whereType<StreamError>().single;
      expect(error.providerCode, 'reasoning_only',
          reason: 'the last failure surfaces as itself');
      expect(notices(events), [
        contains('Retrying once'),
        startsWith('empty response - attempt 2/3'),
      ]);
    });

    test('an empty retry does not spend the shared recovery', () async {
      // empty → empty retry → reasoning-only → shared recovery → answer.
      final h = harness(Scripted([
        [nicksEmpty],
        reasoningThenOnly,
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 3);
      expect(events.last, answer);
      expect(notices(events), [
        startsWith('empty response - attempt 2/3'),
        contains('Retrying once'),
      ]);
    });

    test('an empty stop after an output-limit recovery uses the empty '
        'budget; the retry adds no instruction of its own', () async {
      final h = harness(Scripted([
        [
          const ReasoningDelta('thinking', startsBlock: true),
          const StreamError('test hit max_output=8192; finish_reason=length',
              providerCode: 'output_limit')
        ],
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 3);
      expect(events.last, answer);
      expect(notices(events), [
        contains('Retrying once'),
        startsWith('empty response - attempt 2/3'),
      ]);
      // Attempt 2 carried the output-limit instruction; attempt 3 — the
      // empty retry — sent exactly the same prompt, nothing added.
      expect(h.member.systems[1], contains('Keep reasoning brief'));
      expect(h.member.systems[2], h.member.systems[1]);
      expect(h.member.systems[2], isNot(contains('continue')));
    });

    test('finish_reason=length with nothing usable is an output limit, '
        'not an empty completion', () async {
      // Unchanged: the output-limit path without reasoning never retried
      // on a single member, and a length-stop completion is forwarded.
      final asError = harness(Scripted([
        const [
          StreamError('test hit max_output=8192; finish_reason=length',
              providerCode: 'output_limit')
        ],
        null,
      ]));
      addTearDown(asError.policy.closeSession);
      final events = await run(asError.policy.mainProvider('x'));
      expect(asError.member.calls, 1);
      expect(events.whereType<StreamError>().single.providerCode,
          'output_limit');
      expect(notices(events), isEmpty);

      final lengthStop = const MessageComplete(
          content: [], stopReason: 'length', usage: TokenUsage.zero);
      final asCompletion = harness(Scripted([
        [lengthStop],
        null,
      ]));
      addTearDown(asCompletion.policy.closeSession);
      final forwarded = await run(asCompletion.policy.mainProvider('x'));
      expect(asCompletion.member.calls, 1);
      expect(forwarded, [lengthStop],
          reason: 'an output-limit completion is not held as empty');
    });

    test('a filtered response is neither: terminal, no empty retry',
        () async {
      final h = harness(Scripted([
        const [
          StreamError('test-model filtered the response',
              providerCode: 'content_filter', requiresUserAction: true)
        ],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 1);
      expect(events.whereType<StreamError>().single.providerCode,
          'content_filter');
    });

    test('whitespace text already published is never replayed', () async {
      // The wire streams blank text deltas, then says empty: the deltas
      // were published, so the empty budget must not resend.
      final h = harness(Scripted([
        const [TextDelta('  '), nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 1);
      expect(events.whereType<TextDelta>().single.text, '  ');
      expect(events.whereType<StreamError>().single.providerCode,
          'empty_completion');
      expect(notices(events), isEmpty);
    });
  });

  group('the budget', () {
    test('empty_response_retries = 0: the first empty response is terminal, '
        'still loud', () async {
      final h = harness(Scripted(List.filled(5, [nicksEmpty])),
          limits: const RequestLimits(emptyResponseRetries: 0));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 1);
      expect(events.whereType<StreamNotice>(), isEmpty);
      final error = events.whereType<StreamError>().single;
      expect(error.providerCode, 'empty_completion');
      expect(error.error, contains('Empty response on 1 of 1 attempts '
          '(empty_response_retries=0)'));
      expect(error.error, contains('finish_reason=stop'));
    });

    test('a larger budget retries up to it, then fails', () async {
      final h = harness(Scripted(List.filled(9, [nicksEmpty])),
          limits: const RequestLimits(emptyResponseRetries: 4));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 5);
      expect(events.whereType<StreamError>().single.error,
          contains('Empty response on 5 of 5 attempts '
              '(empty_response_retries=4)'));
    });

    test('the setting parses from the limits table and reaches the policy',
        () {
      expect(RequestLimits.fromMap({'empty_response_retries': 3})
          .emptyResponseRetries, 3);
      // Absent: the default budget.
      expect(RequestLimits.fromMap(const {}).emptyResponseRetries,
          emptyResponseRetryLimit);
      expect(emptyResponseRetryLimit, 2);
      // Bad values reject like every other limit.
      expect(() => RequestLimits.fromMap({'empty_response_retries': -1}),
          throwsFormatException);
      expect(() => RequestLimits.fromMap({'empty_response_retries': 'many'}),
          throwsFormatException);
      // The setting definition is registered with the provider limits.
      final setting = providerLimitSettings
          .firstWhere((s) => s.id == 'tina/providers/empty_response_retries');
      expect(setting.defaultValue, emptyResponseRetryLimit);
      expect(setting.minimum, 0);
      expect(setting.configPath, ['limits', 'empty_response_retries']);
      expect(setting.applyAt, ApplyAt.nextRequest);
    });

    test('updateLimits changes the budget live', () async {
      final h = harness(Scripted(List.filled(5, [nicksEmpty])));
      addTearDown(h.policy.closeSession);

      h.policy.updateLimits(const RequestLimits(emptyResponseRetries: 1));
      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 2);
      expect(events.whereType<StreamError>().single.error,
          contains('Empty response on 2 of 2 attempts '
              '(empty_response_retries=1)'));
    });

    test('the budget is per request: the next send starts with it whole',
        () async {
      final h = harness(Scripted([
        [nicksEmpty],
        [nicksEmpty],
        [nicksEmpty],
        [nicksEmpty],
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);
      final provider = h.policy.mainProvider('x');

      final first = await run(provider);
      expect(h.member.calls, 3);
      expect(first.whereType<StreamError>().single.providerCode,
          'empty_completion');
      final second = await run(provider);
      expect(h.member.calls, 6);
      expect(second.last, answer,
          reason: 'the second request had both retries again');
    });

    test('in a pool, the empty retry follows the rotation like a 429 retry',
        () async {
      final first = Scripted([
        [nicksEmpty],
      ]);
      final second = Scripted([null]);
      final policy = ProviderPolicyPlugin(
          targets: (_) => [
                ProviderTarget(id: 'first', create: () => first),
                ProviderTarget(id: 'second', create: () => second),
              ],
          transportWait: (delay, aborted) async => true,
          transportJitter: () => 1.0);
      addTearDown(policy.closeSession);

      final events = await run(policy.mainProvider('x'));

      expect(first.calls, 1);
      expect(second.calls, 1, reason: 'rotation reached the second member');
      expect(events.last, answer);
      expect(notices(events), hasLength(1));
    });

    test('cancellation after the retry notice never re-requests', () async {
      final h = harness(Scripted([
        [nicksEmpty],
        null,
      ]));
      addTearDown(h.policy.closeSession);

      final events = <StreamEvent>[];
      final seenRetry = Completer<void>();
      final subscription = h.policy
          .mainProvider('x')
          .send(system: '', messages: const [], tools: const [])
          .listen((event) {
        events.add(event);
        if (event is StreamNotice &&
            event.text.startsWith('empty response')) {
          if (!seenRetry.isCompleted) seenRetry.complete();
        }
      });

      await seenRetry.future.timeout(const Duration(seconds: 5));
      await subscription.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(h.member.calls, 1, reason: 'a cancelled turn never re-requests');
      expect(events.whereType<StreamError>(), isEmpty);
      expect(events.whereType<MessageComplete>(), isEmpty);
    });

    test('the spend cap is checked before an empty retry, like every '
        'retry', () async {
      // Attempt 1 books 303,967 + 586 — over a 1-token session cap; the
      // retry is refused by the preflight, never sent.
      final h = harness(Scripted([
        [nicksEmpty],
        null,
      ]), limits: const RequestLimits(sessionTokens: 1));
      addTearDown(h.policy.closeSession);

      final events = await run(h.policy.mainProvider('x'));

      expect(h.member.calls, 1);
      final error = events.whereType<StreamError>().single;
      expect(error.error, contains('session token budget exhausted'));
      expect(error.requiresUserAction, true);
    });
  });
}
