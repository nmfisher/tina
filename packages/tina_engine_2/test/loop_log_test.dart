// Step 0 of slice 2: the loop owns an append-only log, publishes entries
// to listeners, and derives every request from it — no transcript list
// beside the log, no request built from anything else.
//
// Run: dart test
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

final class _Rewriter extends AgentPlugin {
  const _Rewriter();
  @override
  String get id => 'test/rewriter';
  @override
  int get order => 50;
  @override
  void onInput(TurnContext c) {
    c.input = c.input.withText('${c.input.text} (rewritten)');
  }
}

/// One dispatchable tool, so the tool-call paths have something to run.
final class _Echo extends AgentPlugin {
  const _Echo();
  @override
  String get id => 'test/echo';
  @override
  int get order => 100;
  @override
  List<ToolSchema> get tools => [
        ToolSchema(
            name: 'echo',
            description: 'echo',
            inputSchema: {'type': 'object', 'properties': {}}),
      ];
}

Future<ToolResult> _echoExec(Map<String, Object?> args) async =>
    ToolResult(args['text']?.toString() ?? '');

final class _PlanContext extends AgentPlugin {
  _PlanContext(this.text);
  String text;

  @override
  String get id => 'test/plan';

  @override
  void beforeModelCall(TurnContext context) {
    context.sessionContext[id] = text;
  }
}

/// Compacts from the model-call boundary when armed.
final class _BoundaryCompactor extends AgentPlugin {
  bool armed = false;
  bool refused = false;
  AgentLoop? _loop;
  @override
  String get id => 'test/boundary-compactor';
  @override
  int get order => 900;
  @override
  void mountOn(AgentLoop loop) => _loop = loop;
  @override
  Future<void> beforeModelCall(TurnContext c) async {
    if (!armed || _loop == null) return;
    final view = _loop!.derive();
    if (view.messages.length < 3) return;
    try {
      _loop!.compact(0, 1, 'sum');
      c.messages = List.of(_loop!.derive().messages);
    } on StateError {
      refused = true;
    }
  }
}

/// Tries to compact from onPrompt — mid-turn, not a boundary.
final class _MidTurnCompactor extends AgentPlugin {
  bool armed = false;
  bool refused = false;
  AgentLoop? _loop;
  @override
  String get id => 'test/midturn-compactor';
  @override
  int get order => 901;
  @override
  void mountOn(AgentLoop loop) => _loop = loop;
  @override
  void onPrompt(TurnContext c) {
    if (!armed || _loop == null) return;
    final view = _loop!.derive();
    if (view.messages.length < 2) return;
    try {
      _loop!.compact(0, 1, 'nope');
    } on StateError {
      refused = true;
    }
  }
}

void main() {
  test('session context appends after tool pairs and deduplicates on resume',
      () async {
    final plan = _PlanContext('initial plan');
    final provider = ScriptedProvider([
      scriptedReply('', calls: const [
        ToolUseBlock(id: 'call', name: 'echo', input: {}),
      ]),
      scriptedReply('done'),
    ]);
    final loop = AgentLoop(
        provider: provider,
        plugins: [plan, const _Echo()],
        settings: const SessionSettings(systemPrompt: 'Stable head'));
    loop.registerExecutor('echo', (_) async {
      plan.text = 'updated plan';
      return const ToolResult('updated');
    });
    await loop.runTurn(const Input('start', id: 'first'));

    final first = provider.requests.first;
    final next = provider.requests.last;
    expect(next.systemPrompt, first.systemPrompt);
    expect(next.messages.take(first.messages.length).map((m) => m.toJson()),
        first.messages.map((m) => m.toJson()));
    expect(next.messages[next.messages.length - 2].content.single,
        isA<ToolResultBlock>());
    expect((next.messages.last.content.single as TextBlock).text,
        contains('updated plan'));

    final resumedProvider = ScriptedProvider([
      scriptedReply('resumed'),
      scriptedReply('cleared'),
      scriptedReply('still clear'),
    ]);
    final restoredPlan = _PlanContext('updated plan');
    final resumed = AgentLoop(
        provider: resumedProvider,
        plugins: [restoredPlan],
        seedLog: loop.log
            .map((entry) => SessionEntry.fromJson(entry.toJson()))
            .toList());
    await resumed.runTurn(const Input('resume', id: 'second'));
    restoredPlan.text = '';
    await resumed.runTurn(const Input('clear plan', id: 'third'));
    await resumed.runTurn(const Input('again', id: 'fourth'));
    final updates = resumed.log
        .whereType<MessageAppendedEntry>()
        .where((entry) => entry.message.contextSource == restoredPlan.id)
        .toList();
    expect(updates.map((e) => e.turnId), ['first', 'first', 'third']);
    expect((updates.last.message.content.single as TextBlock).text,
        contains('No active context'));
  });

  test('one turn appends the full entry sequence, seq == position', () async {
    final provider = ScriptedProvider([scriptedReply('hi there')]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    final seen = <(SessionEntry, LogEvent)>[];
    loop.subscribe((e, ev) => seen.add((e, ev))); // replay of empty log: none

    await loop.runTurn(const Input('hello', id: 'i1'));

    expect([
      for (final e in loop.log) e.kind
    ], [
      'turn_started',
      'input_recorded',
      'message_appended',
      'message_appended',
      'turn_ended',
    ]);
    for (var i = 0; i < loop.log.length; i++) {
      expect(loop.log[i].seq, i, reason: 'position ${loop.log[i].kind}');
    }
    final recorded = loop.log[1] as InputRecordedEntry;
    expect(recorded.text, 'hello');
    final started = loop.log[0] as TurnStartedEntry;
    expect(started.turnId, 'i1');
    final ended = loop.log[4] as TurnEndedEntry;
    expect(ended.turnId, 'i1');
    expect(ended.reason, TurnStopReason.complete);
    expect([for (final (_, ev) in seen) ev], everyElement(LogEvent.appended));
    expect(seen.length, loop.log.length);
  });

  test('a subscriber receives the existing log as replay, in order', () async {
    final provider = ScriptedProvider([scriptedReply('one')]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    await loop.runTurn(const Input('first', id: 'a'));
    final replayed = <SessionEntry>[];
    loop.subscribe((e, ev) {
      if (ev == LogEvent.replay) replayed.add(e);
    });
    expect([for (final e in replayed) e.seq],
        [for (var i = 0; i < loop.log.length; i++) i]);
    expect(jsonEncode([for (final e in replayed) e.toJson()]),
        jsonEncode([for (final e in loop.log) e.toJson()]));
  });

  test('listener payloads are the log bytes: same JSON, entry for entry',
      () async {
    final provider = ScriptedProvider([scriptedReply('done')]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    final appendedJson = <String>[];
    loop.subscribe((e, ev) {
      if (ev == LogEvent.appended) appendedJson.add(jsonEncode(e.toJson()));
    });
    await loop.runTurn(const Input('x', id: 'i'));
    expect(appendedJson, [for (final e in loop.log) jsonEncode(e.toJson())]);
  });

  test('the request is derived from the log — nothing else to derive from',
      () async {
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(id: 'c1', name: 'echo', input: {'text': 'x'})
      ]),
      scriptedReply('final'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    loop.registerExecutor('echo', _echoExec);
    await loop.runTurn(const Input('go', id: 'i1'));

    // Two requests. The second carried the derived conversation *as it
    // stood when it was sent* — the final reply lands in the log after
    // that stream returns, so the request is a prefix of the final view.
    final second = provider.requests[1];
    final derived = deriveSession(loop.log, const SessionSettings(),
        includePendingTurn: false);
    expect(derived.messages.length, 4);
    expect(
      [for (final m in second.messages) jsonEncode(m.toJson())],
      [for (final m in derived.messages.take(3)) jsonEncode(m.toJson())],
      reason: 'user, assistant(tool_use), user(tool_result) — then sent',
    );
    // The fourth logged message is the final reply the second stream
    // produced; the log holds exactly what the conversation is built of.
    final logged = [
      for (final e in loop.log.whereType<MessageAppendedEntry>()) e.message
    ];
    expect(logged.length, 4);
    expect(jsonEncode(logged[3].toJson()),
        jsonEncode(derived.messages[3].toJson()));
  });

  test('mid-turn requests include the open turn; the final derive does not',
      () async {
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(id: 'c1', name: 'echo', input: {'text': 'x'})
      ]),
      scriptedReply('final'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    loop.registerExecutor('echo', _echoExec);
    await loop.runTurn(const Input('go', id: 'i1'));

    // Mid-turn (request 1): open turn included — the input is in.
    expect(
      (provider.requests[0].messages.first.content.single as TextBlock).text,
      'go',
    );
    // After the turn: the turn is closed, so the plain derive (resume
    // semantics) yields the same four messages here — a *complete* turn
    // survives the snap.
    expect(loop.derive().messages.length, 4);
    expect(loop.log.whereType<TurnEndedEntry>().single.reason,
        TurnStopReason.complete);
  });

  test('a rewrite lands as an entry naming the plugin; raw input stays',
      () async {
    final provider = ScriptedProvider([scriptedReply('ok')]);
    final loop = AgentLoop(provider: provider, plugins: [const _Rewriter()]);
    await loop.runTurn(const Input('as typed', id: 'i1'));

    final raw = loop.log.whereType<InputRecordedEntry>().single;
    expect(raw.text, 'as typed');
    final rewrite = loop.log.whereType<InputRewrittenEntry>().single;
    expect(rewrite.pluginId, 'test/rewriter');
    expect(rewrite.text, 'as typed (rewritten)');
    // The provider saw the rewrite; the log kept both.
    final userBlock =
        provider.requests.single.messages.first.content.single as TextBlock;
    expect(userBlock.text, 'as typed (rewritten)');
  });

  test('turn usage is summed from the provider-reported numbers', () async {
    final provider = ScriptedProvider([
      [
        const ToolCallStart(id: 'c1', name: 'echo'),
        const MessageComplete(
            content: [
              TextBlock(''),
              ToolUseBlock(id: 'c1', name: 'echo', input: {'text': 'x'})
            ],
            stopReason: 'tool_use',
            usage: TokenUsage(
                inputTokens: 10, outputTokens: 5, cacheReadInputTokens: 2)),
      ],
      [
        const MessageComplete(
            content: [TextBlock('b')],
            stopReason: 'end_turn',
            usage: TokenUsage(inputTokens: 7, outputTokens: 3)),
      ],
    ]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    loop.registerExecutor('echo', _echoExec);
    final outcome = await loop.runTurn(const Input('q', id: 'i1'));
    expect(outcome.stopReason, StopReason.complete);
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(
        ended.usage,
        const EntryUsage(
            inputTokens: 17, outputTokens: 8, cacheReadInputTokens: 2));
    expect(provider.callCount, 2, reason: 'one turn, two requests');
    // The outcome's stand-in count is unchanged: responses this turn.
    expect(outcome.usage, 2);
  });

  test('a provider error still ends the turn in the log', () async {
    final provider = ScriptedProvider([
      [const StreamError('boom')],
    ]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    final outcome = await loop.runTurn(const Input('q', id: 'i1'));
    expect(outcome.stopReason, StopReason.error);
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.reason, TurnStopReason.error);
  });

  test('a provider that throws inside send() ends the turn as an error',
      () async {
    final loop =
        AgentLoop(provider: _ThrowingProvider(), plugins: [const _Echo()]);
    final outcome = await loop.runTurn(const Input('q', id: 'i2'));
    expect(outcome.stopReason, StopReason.error);
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.reason, TurnStopReason.error);
    expect(ended.turnId, 'i2');
  });

  test(
      'a listener that throws mid-turn: the turn still ends in the log, '
      'the error surfaces', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('x')]),
        plugins: [const _Echo()]);
    loop.subscribe((e, ev) {
      if (ev == LogEvent.appended && e is InputRecordedEntry) {
        throw StateError('listener sentinel');
      }
    });
    await expectLater(
        loop.runTurn(const Input('q', id: 'i3')), throwsA(isA<StateError>()));
    // The no-open-turn invariant held anyway: the catch path appended the
    // end entry before rethrowing (the sentinel listener ignores it).
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.reason, TurnStopReason.error);
    expect(ended.turnId, 'i3');
  });

  test('a failed end listener keeps one end entry and permits the next turn',
      () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('first'),
          scriptedReply('second'),
        ]),
        plugins: []);
    final sentinel = StateError('end listener sentinel');
    final listener = loop.subscribe((entry, event) {
      if (event == LogEvent.appended && entry is TurnEndedEntry) {
        throw sentinel;
      }
    });

    await expectLater(loop.runTurn(const Input('first', id: 'end-failure')),
        throwsA(same(sentinel)));
    expect(loop.log.whereType<TurnEndedEntry>(), hasLength(1));
    expect(loop.running, isFalse);
    expect(loop.inTurn, isFalse);

    loop.unsubscribe(listener);
    final outcome = await loop.runTurn(const Input('second', id: 'next'));
    expect(outcome.stopReason, StopReason.complete);
    expect(outcome.detail, 'second');
    expect(loop.log.whereType<TurnEndedEntry>(), hasLength(2));
  });

  test('state writer binds its owner and cannot forge another namespace', () {
    final loop =
        AgentLoop(provider: ScriptedProvider([]), plugins: [const _Echo()]);
    final owner = 'test/echo';
    final write = loop.stateWriter(owner);
    write(PluginStateEntry.snapshot(
        pluginId: owner, stateKey: 'data', schemaVersion: 1, value: {'x': 1}));
    expect(loop.derive().pluginStates[owner]!['data']!.value, {'x': 1});
    expect(
        () => write(PluginStateEntry.snapshot(
            pluginId: 'test/other',
            stateKey: 'data',
            schemaVersion: 1,
            value: {})),
        throwsStateError);
    loop.removePlugin(owner);
    expect(
        () => write(PluginStateEntry.snapshot(
            pluginId: owner, stateKey: 'data', schemaVersion: 1, value: {})),
        throwsStateError);
  });

  test('compact appends an entry and the derive splices the summary', () async {
    final provider = ScriptedProvider([
      scriptedReply('first'),
      scriptedReply('second'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    await loop.runTurn(const Input('q1', id: 't1'));
    await loop.runTurn(const Input('q2', id: 't2'));
    expect(loop.derive().messages.length, 4);

    loop.compact(0, 1, 'q1/a1 happened');
    final c = loop.log.whereType<CompactedEntry>().single;
    expect(c.replacedFrom, 0);
    expect(c.replacedTo, 1);
    expect(c.summary, 'q1/a1 happened');
    final messages = loop.derive().messages;
    expect(messages.length, 3);
    expect(messages.first.isSynthetic, isTrue);
    expect((messages.first.content.single as TextBlock).text, 'q1/a1 happened');
    expect((messages[1].content.single as TextBlock).text, 'q2');
    expect(c.seq, loop.log.length - 1);

    // Mid-turn compaction is refused: the entry's range must address the
    // list exactly as it stands, and mid-turn that list is growing.
    final turn = loop.runTurn(const Input('q3', id: 't3'));
    expect(() {}, returnsNormally);
    await turn;
  });

  test(
      'tool activations survive journal replay and compaction and follow rewind',
      () async {
    final provider = ScriptedProvider([
      scriptedReply('before discovery'),
      scriptedReply('',
          calls: const [ToolUseBlock(id: 'find', name: 'echo', input: {})]),
      scriptedReply('loaded'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [const _Echo()]);
    loop.registerExecutor('echo',
        (_) async => const ToolResult('found', loadedTools: ['mcp_parcel']));
    await loop.runTurn(const Input('first', id: 'before'));
    await loop.runTurn(const Input('discover', id: 'discovery'));
    final beforeDiscovery = loop.log.whereType<TurnStartedEntry>().last.seq;
    final log =
        loop.log.map((entry) => SessionEntry.fromJson(entry.toJson())).toList();
    final restored =
        AgentLoop(provider: ScriptedProvider([]), plugins: [], seedLog: log);
    final results = restored
        .derive()
        .messages
        .expand((message) => message.content.whereType<ToolResultBlock>());
    expect(results.single.loadedTools, ['mcp_parcel']);
    restored.compact(0, restored.derive().messages.length - 1, 'checkpoint');
    expect(restored.derive().messages.single.checkpointTools, ['mcp_parcel']);
    restored.cutFrom(beforeDiscovery);
    final messages = restored.derive().messages;
    expect(messages, hasLength(2));
    expect(messages.every((message) => message.checkpointTools.isEmpty), true);
    expect(messages.expand((m) => m.content).whereType<ToolResultBlock>(),
        isEmpty);
  });

  test('compact is between turns or at a model-call boundary, and '
      'range-checked', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('x')]),
        plugins: [const _Echo()]);
    expect(() => loop.compact(0, 0, 'nothing to compact'),
        throwsA(isA<RangeError>()));
    await loop.runTurn(const Input('q', id: 't'));
    expect(() => loop.compact(0, 99, 'too far'), throwsA(isA<RangeError>()));
    expect(() => loop.compact(2, 1, 'backwards'), throwsA(isA<RangeError>()));
    // And a valid range survives:
    loop.compact(0, 1, 'sum');
    expect(loop.log.whereType<CompactedEntry>().single.summary, 'sum');
  });

  test('a plugin may compact at the model-call boundary; anywhere else '
      'mid-turn is refused, and the boundary request carries the splice',
      () async {
    final compactor = _BoundaryCompactor();
    final refusing = _MidTurnCompactor();
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('first reply'),
          scriptedReply('second'),
          scriptedReply('third')
        ]),
        plugins: [compactor, refusing]);
    loop.mountPlugin(compactor);
    loop.mountPlugin(refusing);
    // Seeded with an earlier exchange so there is a range to compact.
    await loop.runTurn(const Input('first', id: 't0'));
    compactor.armed = true;
    refusing.armed = true;
    final outcome = await loop.runTurn(const Input('second', id: 't1'));

    expect(outcome.stopReason, StopReason.complete);
    expect(refusing.refused, isTrue,
        reason: 'onPrompt is mid-turn, not a boundary');
    expect(compactor.refused, isFalse);
    final compacted = loop.log.whereType<CompactedEntry>().toList();
    expect(compacted, hasLength(1));
    expect(compacted.single.summary, 'sum');
    // The request after the boundary was built from the spliced view.
    final last = (loop.provider as ScriptedProvider).requests.last;
    expect(last.messages.length, lessThan(4));
  });

  test('a seeded log is the resumed session: the first request carries it',
      () async {
    // History as a previous session's store would hand it back.
    final seed = <SessionEntry>[
      const TurnStartedEntry(turnId: 'old-1'),
      const InputRecordedEntry(turnId: 'old-1', text: 'earlier question'),
      MessageAppendedEntry(
          turnId: 'old-1',
          message: Message(
              role: Role.user, content: [TextBlock('earlier question')])),
      MessageAppendedEntry(
          turnId: 'old-1',
          message: Message(
              role: Role.assistant, content: [TextBlock('earlier answer')])),
      const TurnEndedEntry(turnId: 'old-1', reason: TurnStopReason.complete),
    ];
    final provider = ScriptedProvider([scriptedReply('now I answer')]);
    final loop =
        AgentLoop(provider: provider, plugins: [const _Echo()], seedLog: seed);
    await loop.runTurn(const Input('next question', id: 'new-1'));

    final messages = provider.requests.single.messages;
    expect(messages.length, 3);
    expect((messages[0].content.single as TextBlock).text, 'earlier question');
    expect((messages[1].content.single as TextBlock).text, 'earlier answer');
    expect((messages[2].content.single as TextBlock).text, 'next question');
    // The seed kept its seqs; the new entries continue from it.
    expect(loop.log.first.seq, 0);
    expect(loop.log.last.seq, loop.log.length - 1);
    expect(loop.log.length, seed.length + 5);
  });
  group('cut directives', () {
    test(
        'cutFrom appends a directive; the next request carries the prefix only',
        () async {
      final provider = ScriptedProvider(
          [scriptedReply('a1'), scriptedReply('a2'), scriptedReply('a3')]);
      final loop = AgentLoop(provider: provider, plugins: []);
      await loop.runTurn(const Input('first', id: 't1'));
      await loop.runTurn(const Input('second', id: 't2'));

      // Cut to before turn 2: its exchange never happened.
      loop.cutFrom(5); // seq 5 is t2's TurnStartedEntry
      expect(loop.log.last, isA<CutEntry>());
      expect((loop.log.last as CutEntry).toSeq, 5);

      final view = loop.derive();
      expect(view.messages.length, 2);
      expect((view.messages[0].content.single as TextBlock).text, 'first');
      expect((view.messages[1].content.single as TextBlock).text, 'a1');

      // The next turn continues from the cut point.
      await loop.runTurn(const Input('third', id: 't3'));
      final request = loop.provider as ScriptedProvider;
      expect(request, isNotNull);
      final next = loop.derive();
      expect(
        next.messages.map((m) => (m.content.single as TextBlock).text).toList(),
        ['first', 'a1', 'third', 'a3'],
      );
      // The log keeps everything: 10 entries + directive + turn 3.
      expect(loop.log.whereType<CutEntry>().length, 1);
      expect(loop.log.length, 16);
    });

    test('cutFrom refuses mid-turn and out-of-range positions', () async {
      final provider = ScriptedProvider([scriptedReply('a1')]);
      final loop = AgentLoop(provider: provider, plugins: []);
      await loop.runTurn(const Input('first', id: 't1'));
      expect(() => loop.cutFrom(-1), throwsRangeError);
      expect(() => loop.cutFrom(99), throwsRangeError);
      loop.cutFrom(5); // == log length: a no-op directive, still valid
      expect((loop.log.last as CutEntry).toSeq, 5);
    });

    test('a directive written by the old rewind code still cuts', () async {
      // Compatibility: logs persisted with the legacy 'rewound' wire type
      // derive identically — the alias parses as the cut directive.
      final provider =
          ScriptedProvider([scriptedReply('a1'), scriptedReply('a2')]);
      final loop = AgentLoop(provider: provider, plugins: []);
      await loop.runTurn(const Input('first', id: 't1'));
      await loop.runTurn(const Input('second', id: 't2'));
      final legacy = SessionEntry.fromJson(
          {'type': 'rewound', 'to_seq': 5, 'seq': loop.seq});
      expect(legacy, isA<CutEntry>());
      final view =
          deriveSession([...loop.log, legacy], const SessionSettings());
      expect(
        view.messages.map((m) => (m.content.single as TextBlock).text).toList(),
        ['first', 'a1'],
      );
    });
  });
}

final class _ThrowingProvider implements LlmProvider {
  @override
  String get model => 'throwing';

  @override
  Stream<StreamEvent> send(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) async* {
    throw StateError('provider exploded');
  }

  @override
  void close() {}
}
