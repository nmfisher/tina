/// The turn policy: one fixed notice at a model-call boundary when a turn
/// has run its budget of calls, a second behind a setting, a loud end at
/// the ceiling, steering preempts, and a short turn never notices any of
/// it. Run: dart test
library;

import 'package:tina_settings/tina_settings.dart';
import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_turn_policy/tina_turn_policy.dart';

final class Echo extends AgentPlugin {
  @override
  String get id => 'test/echo';
  @override
  List<ToolSchema> get tools => const [
        ToolSchema(name: 'echo', description: 'echo', inputSchema: {})
      ];
}

/// One tool-looping round: a single echo call, no text.
List<StreamEvent> round(int n) => scriptedReply('',
    calls: [ToolUseBlock(id: 'c$n', name: 'echo', input: {})]);

/// [looping] echo rounds, then a final text reply.
List<List<StreamEvent>> script(int looping) => [
      for (var i = 0; i < looping; i++) round(i),
      scriptedReply('done'),
    ];

/// A loop with the echo tool, [extra] plugins before the policy, and the
/// [policy]; the executor records which request each tool finished under.
final class _Rig {
  _Rig(int looping, {List<AgentPlugin> extra = const [], TurnPolicyPlugin? policy})
      : provider = ScriptedProvider(script(looping)) {
    final plugins = [Echo(), ...extra, policy ?? TurnPolicyPlugin()];
    loop = AgentLoop(provider: provider, plugins: plugins);
    for (final p in plugins) {
      loop.mountPlugin(p);
    }
    loop.registerExecutor('echo', (_) async {
      finished.add(provider.callCount);
      return const ToolResult('ok');
    });
  }
  late final AgentLoop loop;
  final ScriptedProvider provider;
  final finished = <int>[];
}

String texts(List<Message> messages) => messages
    .expand((m) => m.content.whereType<TextBlock>())
    .map((b) => b.text)
    .join('\n');

bool carriesNotice(Request request) => request.messages.any((m) =>
    m.isSynthetic &&
    m.content.whereType<TextBlock>().any((b) => b.text.contains('The turn has run')));

/// Stands in for `tina/steering`: at the boundary where [when] says so,
/// queues one input — the loop then ends the turn right after the phase.
final class SteeringLike extends AgentPlugin {
  SteeringLike(this.when);
  final bool Function(int requestAboutToBeSent) when;
  AgentLoop? _loop;
  var _fired = false;
  @override
  String get id => 'test/steer-like';
  @override
  int get order => -500;
  @override
  void mountOn(AgentLoop loop) => _loop = loop;
  @override
  void beforeModelCall(TurnContext c) {
    final loop = _loop!;
    final next = (loop.provider as ScriptedProvider).callCount + 1;
    if (!_fired && when(next)) {
      _fired = true;
      loop.offerInput(const Input('steer: use the other file', id: 's1'));
    }
  }
}

/// Stands in for the step limit: requests a stop at the boundary [when]
/// names.
final class StopLike extends AgentPlugin {
  StopLike(this.when);
  final bool Function(int requestAboutToBeSent) when;
  AgentLoop? _loop;
  @override
  String get id => 'test/stop-like';
  @override
  int get order => -1000;
  @override
  void mountOn(AgentLoop loop) => _loop = loop;
  @override
  void beforeModelCall(TurnContext c) {
    final loop = _loop!;
    final next = (loop.provider as ScriptedProvider).callCount + 1;
    if (when(next)) c.requestStop('step_limit', detail: 'allowance spent');
  }
}

void main() {
  test('the settings: names, defaults, kinds, next request', () {
    expect(turnPolicyBudgetSetting.id, 'tina/turn-policy/model_calls_per_turn');
    expect(turnPolicyBudgetSetting.defaultValue, 60);
    expect(turnPolicyBudgetSetting.kind, SettingKind.integer);
    expect(turnPolicyBudgetSetting.minimum, 0);
    expect(turnPolicyBudgetSetting.applyAt, ApplyAt.nextRequest);
    expect(turnPolicySecondNudgeSetting.id, 'tina/turn-policy/second_nudge');
    expect(turnPolicySecondNudgeSetting.defaultValue, isFalse);
    expect(turnPolicySecondNudgeSetting.kind, SettingKind.toggle);
    expect(turnPolicyAggressiveSetting.id, 'tina/turn-policy/aggressive');
    expect(turnPolicyAggressiveSetting.defaultValue, isFalse);
    expect(turnPolicyAggressiveSetting.kind, SettingKind.toggle);
    // No settings: the defaults; a bad value is refused, not coerced.
    final plugin = TurnPolicyPlugin.configured();
    final ctx = TurnContext(CancelToken(),
        input: const Input('go', id: 't'),
        messages: const [],
        promptSections: [],
        pinnedTools: const []);
    plugin.onInput(ctx);
    expect(plugin.budget, 60);
    expect(() => validateTurnPolicyBudget(-1), throwsFormatException);
    expect(() => validateTurnPolicyBudget('60'), throwsFormatException);
  });

  test('a short turn is untouched: no notice, no stop, the same requests',
      () async {
    final rig = _Rig(3, policy: TurnPolicyPlugin(budgetCalls: 10));
    final outcome = await rig.loop.runTurn(const Input('go', id: 't'));
    expect(outcome.stopReason, StopReason.complete);
    expect(rig.provider.callCount, 4);
    expect(rig.provider.requests.any(carriesNotice), isFalse);
    expect(rig.loop.log.whereType<TurnEndedEntry>().single.stop, isNull);
  });

  test('the notice lands at the boundary after the budget: the tool in '
      'flight finishes first, the notice follows the tool results, and it '
      'is one request long', () async {
    final rig = _Rig(5, policy: TurnPolicyPlugin(budgetCalls: 2));
    await rig.loop.runTurn(const Input('go', id: 't'));
    // Calls 1..5 are echo rounds, call 6 the final reply.
    expect(rig.provider.callCount, 6);
    expect(rig.finished, [1, 2, 3, 4, 5],
        reason: 'every tool finished and was recorded before the next '
            'boundary; nothing was cut short');
    // No notice before the budget is spent.
    expect(carriesNotice(rig.provider.requests[0]), isFalse);
    expect(carriesNotice(rig.provider.requests[1]), isFalse,
        reason: 'request 2 is the second call: two calls have not been made yet');
    // The third request (two calls made) carries it, after the history
    // and the second round's tool result.
    final third = rig.provider.requests[2];
    expect(carriesNotice(third), isTrue);
    expect(third.messages.last.isSynthetic, isTrue);
    expect(third.messages.last.role, Role.user);
    expect(third.messages[third.messages.length - 2].content.single,
        isA<ToolResultBlock>());
    expect(texts(third.messages), contains('run 2 model calls without completing'));
    expect(texts(third.messages), contains(firstNudge(2)));
    expect(firstNudge(2), contains('original task and its permissions still apply'));
    expect(firstNudge(2), isNot(matches(RegExp(
        r'commit|write|plan file', caseSensitive: false))));
    // One request long: the fourth request does not carry it, and the
    // log holds no message for it.
    expect(carriesNotice(rig.provider.requests[3]), isFalse);
    expect(
        rig.loop.log
            .whereType<MessageAppendedEntry>()
            .any((e) => e.message.isSynthetic),
        isFalse);
  });

  test('once per turn by default: no second notice before the ceiling, '
      'and a new turn starts a fresh budget', () async {
    final rig = _Rig(8, policy: TurnPolicyPlugin(budgetCalls: 2));
    final outcome = await rig.loop.runTurn(const Input('go', id: 't'));
    // Ceiling at 6: the seventh request is refused.
    expect(outcome.stopReason, StopReason.error);
    expect(rig.provider.callCount, 6);
    expect(rig.provider.requests.where(carriesNotice), hasLength(1));
    expect(rig.provider.requests.where(carriesNotice).single,
        same(rig.provider.requests[2]));

    // Two turns of three rounds each under a budget of four: neither
    // reaches it, and the second does not inherit the first's count.
    final provider = ScriptedProvider([...script(3), ...script(3)]);
    final loop = AgentLoop(
        provider: provider,
        plugins: [Echo(), TurnPolicyPlugin(budgetCalls: 4)]);
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));
    await loop.runTurn(const Input('one', id: 't1'));
    await loop.runTurn(const Input('two', id: 't2'));
    expect(provider.callCount, 8);
    expect(provider.requests.any(carriesNotice), isFalse);
  });

  test('the ceiling ends the turn as a failure with the diagnostic: calls, '
      'time, what the notice said — attributed and recorded', () async {
    var clock = DateTime.utc(2026, 12, 19, 12);
    final policy = TurnPolicyPlugin(budgetCalls: 2, now: () => clock);
    final rig = _Rig(8, policy: policy);
    // Each tool call "takes" ten minutes.
    rig.loop.registerExecutor('echo', (_) async {
      clock = clock.add(const Duration(minutes: 10));
      rig.finished.add(rig.provider.callCount);
      return const ToolResult('ok');
    });
    final outcome = await rig.loop.runTurn(const Input('go', id: 't'));
    expect(endedByTurnPolicy(outcome), isTrue);
    expect(outcome.stopReason, StopReason.error);
    expect(outcome.stopRequest!.pluginId, turnPolicyPluginId);
    expect(outcome.stopRequest!.code, 'turn_policy');
    expect(outcome.stopRequest!.failure, isTrue);
    expect(outcome.detail, startsWith('ended by turn policy: the turn made '
        '6 model calls over 1h 00m without completing (budget 2, ceiling 6); '
        'one notice was sent: "The turn has run 2 model calls'));
    expect(outcome.detail, contains('nothing was truncated'));
    expect(outcome.detail, contains('tina/turn-policy/model_calls_per_turn'));
    // The seventh request was never sent; the sixth round's tool is
    // paired and recorded.
    expect(rig.provider.callCount, 6);
    expect(rig.finished, hasLength(6));
    final ended = rig.loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.reason, TurnStopReason.error);
    expect(ended.stop!['failure'], isTrue);
    expect(ended.detail, outcome.detail);
    expect(policy.nudgedAt, [2]);
  });

  test('the second notice, behind its setting: at twice the budget, and '
      'the diagnostic names both', () async {
    final rig = _Rig(8,
        policy: TurnPolicyPlugin(budgetCalls: 2, secondNudge: true));
    final outcome = await rig.loop.runTurn(const Input('go', id: 't'));
    expect(endedByTurnPolicy(outcome), isTrue);
    final notices = rig.provider.requests.where(carriesNotice).toList();
    expect(notices, hasLength(2));
    expect(texts(notices[0].messages), contains('run 2 model calls'));
    expect(texts(notices[1].messages),
        contains('last notice before the turn policy ends the turn at 6 calls'));
    expect(notices[1], same(rig.provider.requests[4]));
    expect(outcome.detail, contains('two notices were sent'));
    expect(outcome.detail, contains('— then "The turn has run 4 model calls'));
  });

  test('the aggressive variant: no notices, the failure lands at the budget',
      () async {
    final rig = _Rig(8,
        policy: TurnPolicyPlugin(budgetCalls: 2, aggressive: true));
    final outcome = await rig.loop.runTurn(const Input('go', id: 't'));
    expect(endedByTurnPolicy(outcome), isTrue);
    expect(rig.provider.callCount, 2);
    expect(rig.provider.requests.any(carriesNotice), isFalse);
    expect(outcome.detail, contains('budget 2, ceiling 2, aggressive variant'));
    expect(outcome.detail, contains('no notice was sent'));
  });

  test('budget 0 is off', () async {
    final rig = _Rig(8, policy: TurnPolicyPlugin(budgetCalls: 0));
    final first = await rig.loop.runTurn(const Input('go', id: 't'));
    expect(first.stopReason, StopReason.complete);
    expect(rig.provider.callCount, 9);
    expect(rig.provider.requests.any(carriesNotice), isFalse);
  });

  test('an invalid budget fails the turn before any request', () async {
    final rig = _Rig(1, policy: TurnPolicyPlugin(readBudgetCalls: () => -1));
    final outcome = await rig.loop.runTurn(const Input('go', id: 't'));
    expect(outcome.stopReason, StopReason.error);
    expect(rig.provider.callCount, 0);
  });

  test('steering preempts: a steer queued at the same boundary ends the '
      'turn uncounted, the notice is not spent, and the steered turn has '
      'a fresh budget', () async {
    // The steering plugin's shape: order -500, queues input at the
    // boundary where the budget would be spent (the third request).
    final queued = SteeringLike((next) => next == 3);
    final provider = ScriptedProvider(script(3));
    final policy = TurnPolicyPlugin(budgetCalls: 2);
    final loop =
        AgentLoop(provider: provider, plugins: [Echo(), queued, policy]);
    for (final p in [Echo(), queued, policy]) {
      loop.mountPlugin(p);
    }
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));
    final outcome = await loop.runTurn(const Input('go', id: 't'));
    // The first turn yielded to the steer at the boundary before its
    // third request; the steer ran as its own turn inside the same send,
    // and the outcome is that turn's.
    expect(outcome.stopReason, StopReason.complete);
    expect(provider.callCount, 4, reason: 'two rounds, then the steered turn');
    expect(loop.log.whereType<TurnEndedEntry>().first.detail,
        'continuing with new input');
    expect(loop.log.whereType<InputRecordedEntry>().map((e) => e.text),
        ['go', 'steer: use the other file']);
    expect(provider.requests.any(carriesNotice), isFalse,
        reason: 'the request the steer ended was never sent; no notice '
            'was spent on it and the steered turn starts at zero');
    expect(policy.nudgedAt, isEmpty);
  });

  test('a stop requested at the boundary by an earlier plugin preempts too',
      () async {
    final stopping = StopLike((next) => next == 3);
    final provider = ScriptedProvider(script(3));
    final policy = TurnPolicyPlugin(budgetCalls: 2);
    final loop =
        AgentLoop(provider: provider, plugins: [Echo(), stopping, policy]);
    for (final p in [Echo(), stopping, policy]) {
      loop.mountPlugin(p);
    }
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));
    final outcome = await loop.runTurn(const Input('go', id: 't'));
    expect(outcome.stopReason, StopReason.cancelled);
    expect(outcome.stopRequest!.pluginId, 'test/stop-like');
    expect(policy.nudgedAt, isEmpty);
  });

  test('durations read as a human would', () {
    expect(formatDuration(const Duration(hours: 2, minutes: 14)), '2h 14m');
    expect(formatDuration(const Duration(minutes: 14, seconds: 3)), '14m 03s');
    expect(formatDuration(const Duration(seconds: 42)), '42s');
  });
}
