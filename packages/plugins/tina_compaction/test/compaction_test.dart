// Size-triggered compaction: the plugin checks the derived request size
// at turn end, summarizes the older half over the session's own
// provider, and writes the Compacted entry the derive already knows how
// to splice. Tests pin the trigger arithmetic, the token-budgeted split
// (kept tail anchored on a turn start, so tool pairs stay whole), the
// summary request shape, failure handling, and the store round trip — a
// compacted session resumes as the summary plus the kept tail.
//
// Run: dart test
library;

import 'package:tina_persistence/tina_persistence.dart';
import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_compaction/tina_compaction.dart';

/// A short turn: one user message, one assistant reply. Four chars per
/// estimated token, so a reply of N chars costs about N/4 tokens.
List<StreamEvent> turn(String reply) => scriptedReply(reply);

/// Pump the event loop until the compaction plugin's one-shot summary
/// future has run: the summary rides the provider's async stream, and a
/// fixed double-microtask pump is not always enough.
Future<void> settle() async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

final class _PrefixProvider extends LlmProvider
    implements PrefixCompactionProvider {
  _PrefixProvider({required this.callsTool}) : super('deepseek-flash');

  final bool callsTool;
  final requests = ScriptedProvider([
    turn('first'),
    turn('second'),
    turn('standalone summary'),
  ]);
  Request? replayed;

  @override
  bool get canReuseCompactionPrefix => true;

  @override
  Stream<StreamEvent> send(
          {required String system,
          required List<Message> messages,
          required List<ToolSchema> tools}) =>
      requests.send(system: system, messages: messages, tools: tools);

  @override
  Stream<StreamEvent> sendCompactionWithPrefix(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) {
    replayed = Request(systemPrompt: system, messages: messages, tools: tools);
    return Stream.fromIterable(scriptedReply('replayed summary', calls: [
      if (callsTool) const ToolUseBlock(id: 'call', name: 'lookup', input: {}),
    ]));
  }
}

final class _CompactionFixture extends AgentPlugin {
  @override
  String get id => 'test/compaction-fixture';

  @override
  List<ToolSchema> get tools => [
        ToolSchema(name: 'lookup', description: 'Lookup', inputSchema: {}),
      ];

  @override
  void onPrompt(TurnContext context) =>
      context.promptSections.add('Stable head');
}

/// What the real assembly's prompt plugins do: the system prompt arrives
/// as prompt sections, and the tools carry schemas. ~40000 tokens of
/// prompt and one oversized tool schema are added on top of a transcript
/// that is only a few tokens long.
final class _BigPromptPlugin extends AgentPlugin {
  @override
  String get id => 'test/big-prompt';

  @override
  List<ToolSchema> get tools => [
        ToolSchema(
            name: 'big',
            description: 'B' * 40000,
            inputSchema: const {'type': 'object'}),
      ];

  @override
  void onPrompt(TurnContext context) =>
      context.promptSections.add('P' * 120000);
}

void main() {
  for (final callsTool in [false, true]) {
    test(
        'replays the prefix for compaction, with attempted tool call: $callsTool',
        () async {
      final provider = _PrefixProvider(callsTool: callsTool);
      final compaction = CompactionPlugin(
          config: const CompactionConfig(
              thresholdTokens: 0, keepRecentTokens: 100));
      final loop = AgentLoop(
          provider: provider, plugins: [compaction, _CompactionFixture()]);
      loop.mountPlugin(compaction);
      addTearDown(compaction.closeSession);
      var executed = false;
      loop.registerExecutor('lookup', (_) async {
        executed = true;
        return const ToolResult('unexpected');
      });
      await loop.runTurn(const Input('one', id: 'first'));
      await loop.runTurn(const Input('two', id: 'second'));
      final previous = provider.requests.requests.last;
      await compaction.commands.single.handler('');

      final replayed = provider.replayed!;
      expect(replayed.systemPrompt, previous.systemPrompt);
      expect(replayed.tools.map((tool) => tool.name), ['lookup']);
      expect(replayed.messages.take(2), previous.messages.take(2));
      expect((replayed.messages.last.content.single as TextBlock).text,
          contains('Do not call tools'));
      expect(executed, isFalse);
      expect(provider.requests.callCount, callsTool ? 3 : 2);
      expect(loop.log.whereType<CompactedEntry>().single.summary,
          endsWith(callsTool ? 'standalone summary' : 'replayed summary'));
    });
  }

  test('host policy pauses automatic and manual compaction until released',
      () async {
    var enabled = false;
    final provider = ScriptedProvider([
      turn('x' * 400),
      turn('y' * 400),
      scriptedReply('summary'),
    ]);
    final plugin = CompactionPlugin(
        canCompact: () => enabled,
        config: const CompactionConfig(
            thresholdTokens: 100, keepRecentTokens: 100));
    final host = Host.start(HostConfig(
        providerFactory: (_) => provider,
        workingDirectory: Directory.systemTemp.path,
        plugins: [plugin]));
    addTearDown(host.close);
    await host.send('one');
    await host.send('two');
    await host.commands['compact']!.handler('');
    expect(provider.callCount, 2);
    expect(host.session.loop.log.whereType<CompactedEntry>(), isEmpty);
    enabled = true;
    await host.commands['compact']!.handler('');
    expect(provider.callCount, 3);
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1));
  });

  late Directory ws;

  setUp(() async {
    ws = await Directory.systemTemp.createTemp('tina_compact_ws_');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
  });

  test('under the threshold nothing fires and no summary is requested',
      () async {
    final provider = ScriptedProvider([turn('one'), turn('two')]);
    final plugin = CompactionPlugin(
      config: const CompactionConfig(thresholdTokens: 100000),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('hi', id: 't1'));
    await host.session.loop.runTurn(const Input('again', id: 't2'));
    expect(provider.callCount, 2, reason: 'two turns, no summary request');
    expect(
      provider.requests.any(
        (r) => r.systemPrompt == compactionSummarySystemPrompt(),
      ),
      isFalse,
    );
    expect(
      host.session.loop.log.whereType<CompactedEntry>(),
      isEmpty,
    );
    host.close();
  });

  test('an errored request can still compact earlier history', () async {
    final provider = ScriptedProvider([
      turn('x' * 400),
      [const StreamError('request failed')],
      scriptedReply('earlier history'),
    ]);
    final host = Host.start(HostConfig(
        workingDirectory: ws.path,
        providerFactory: (_) => provider,
        plugins: [
          CompactionPlugin(
              config: const CompactionConfig(
                  thresholdTokens: 100,
                  keepRecentTokens: 100,
                  minMessagesToCompact: 3)),
        ]));
    addTearDown(host.shutdown);
    await host.send('first');
    expect((await host.send('second')).stopReason, StopReason.error);
    expect(provider.callCount, 3);
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1));
  });

  test(
      'over the threshold: summary requested, Compacted entry written, '
      'derive shows summary + kept tail', () async {
    // Turn replies of ~100 tokens each: the second turn-end crosses the
    // 100-token threshold with two turns in the log. keepRecentTokens:
    // 101 keeps the newest turn verbatim, summarizes turn one.
    final big = 'x' * 400; // ~100 tokens
    final provider = ScriptedProvider([
      turn(big),
      turn(big),
      // The summary request's reply:
      scriptedReply('the user said hi and got a big reply'),
    ]);
    final plugin = CompactionPlugin(
      config:
          const CompactionConfig(thresholdTokens: 100, keepRecentTokens: 101),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('hi there', id: 't1'));
    await host.session.loop.runTurn(const Input('more', id: 't2'));
    await settle();

    final compacted =
        host.session.loop.log.whereType<CompactedEntry>().toList();
    expect(compacted, hasLength(1));
    expect(compacted.single.summary,
        contains('the user said hi and got a big reply'));

    // The summary request carried the fixed prompt and turn one's two
    // messages plus the instruction, no tools.
    final summaryRequests = provider.requests
        .where((r) => r.systemPrompt == compactionSummarySystemPrompt())
        .toList();
    expect(summaryRequests, hasLength(1));
    expect(summaryRequests.single.tools, isEmpty);
    expect(summaryRequests.single.messages.length, 3);
    expect(
        summaryRequests.single.messages.last.content.single, isA<TextBlock>());

    // Derive: turn one's two messages are replaced by the synthetic
    // summary; turn two stays verbatim.
    final view = host.session.loop.derive();
    expect(view.messages.length, 3);
    expect(view.messages.first.isSynthetic, isTrue);
    expect(
      (view.messages.first.content.single as TextBlock).text,
      contains('[earlier conversation summarized]'),
    );
    host.close();
  });

  test('serialized tool calls cannot replace history; prose retry is retained',
      () async {
    final provider = ScriptedProvider([
      turn('a' * 400),
      turn('b' * 400),
      scriptedReply('<｜DSML｜ calls><｜DSML｜ invoke name="bash">'),
      scriptedReply('Retained the audit plan and pending tests.'),
    ]);
    final host = Host.start(HostConfig(
        providerFactory: (_) => provider,
        workingDirectory: ws.path,
        plugins: [
          CompactionPlugin(
              config: const CompactionConfig(
                  thresholdTokens: 100, keepRecentTokens: 101))
        ]));
    addTearDown(host.shutdown);
    await host.session.loop.runTurn(const Input('first', id: 'first'));
    await host.session.loop.runTurn(const Input('second', id: 'second'));
    await settle();
    final summaries =
        host.session.loop.log.whereType<CompactedEntry>().toList();
    expect(summaries, hasLength(1));
    expect(summaries.single.summary, contains('Retained the audit plan'));
    expect(summaries.single.summary, isNot(contains('DSML')));
  });

  test('the split keeps recent turns and never severs a tool pair', () async {
    // A turn with a tool call: ToolCallStart + completion with a
    // tool_use block, then the tool result, then the closing reply.
    final toolCall = [
      const ToolCallStart(id: 'c1', name: 'write'),
      const MessageComplete(
        content: [
          TextBlock('writing'),
          ToolUseBlock(id: 'c1', name: 'write', input: {'path': 'a.txt'}),
        ],
        stopReason: 'tool_use',
      ),
    ];
    final big = 'x' * 400;
    final provider = ScriptedProvider([
      toolCall,
      // The loop's second step after the tool result closes the turn.
      scriptedReply('done writing'),
      turn(big),
      turn(big),
      scriptedReply('summary of the old half'),
    ]);
    final plugin = CompactionPlugin(
      config: const CompactionConfig(
          // The trigger is the serialized-request gauge: turns one and two
          // together are ~220 estimated tokens, the full transcript ~350.
          // 300 fires only after turn three.
          thresholdTokens: 300,
          // The split arithmetic is the transcript-text gauge: ~205
          // tokens for the full transcript (tool-call inputs are not
          // transcript text). 201 breaks the walk inside turn one, and
          // the snap anchors the tail on turn two's user message — never
          // severing the tool pair.
          keepRecentTokens: 201,
          minMessagesToCompact: 4),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('use the tool', id: 't1'));
    await host.session.loop.runTurn(const Input('two', id: 't2'));
    await host.session.loop.runTurn(const Input('three', id: 't3'));
    await settle();

    final compacted =
        host.session.loop.log.whereType<CompactedEntry>().toList();
    expect(compacted, hasLength(1));
    // keepRecentTokens: 200 — the last two turns (~100 tokens each)
    // spend the budget, so the kept tail starts at turn two's user
    // message and no tool pair can ever be severed; turn one (with its
    // tool call) is what the summary replaced.
    final view = host.session.loop.derive();
    final summaryAt = view.messages.indexWhere((m) => m.isSynthetic);
    expect(summaryAt, 0);
    expect(view.messages[1].role, Role.user,
        reason: 'the kept tail starts on turn two\'s user message');
    expect(view.messages.length, 5,
        reason: 'summary + turn two (2 msgs) + turn three (2 msgs); '
            'turn one ran to four with the closing reply, all replaced');
    host.close();
  });

  test('the turn-end trigger measures the REAL request: plugin prompt '
      'sections and tool schemas, not the empty settings prompt', () async {
    // The real assembly supplies the system prompt as plugin sections
    // (SessionSettings.systemPrompt stays empty) and advertises tool
    // schemas. A request whose bulk is the prompt + tools, not the
    // transcript, must still cross the trigger.
    final provider = ScriptedProvider([
      turn('a'),
      turn('b'),
      scriptedReply('summary'),
    ]);
    final plugin = CompactionPlugin(
      config: const CompactionConfig(
          thresholdTokens: 1000, keepRecentTokens: 100),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin, _BigPromptPlugin()],
    ));
    addTearDown(host.close);
    await host.session.loop.runTurn(const Input('one', id: 't1'));
    await host.session.loop.runTurn(const Input('two', id: 't2'));
    await settle();
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1),
        reason: 'the ~40000-token prompt section alone crosses the 1000-token '
            'trigger — a transcript-only estimate would have seen ~0');
  });

  test('a failed summary leaves the trigger level where it was', () async {
    // Margin 1.5: the old code raised the level to estimate × 1.5 BEFORE
    // the summary attempt, so a failed summary put the next firing out of
    // reach until the history grew 50% larger. The level moves only when
    // history was actually replaced.
    final provider = ScriptedProvider([
      turn('x' * 400),
      turn('x' * 400),
      [const StreamError('boom')],
      turn('x' * 400),
      scriptedReply('late summary'),
    ]);
    final plugin = CompactionPlugin(
      config: const CompactionConfig(
          // The trigger level starts at 30 × 2.0 = 60. Two short turns
          // (~70 serialized tokens) cross it; the old code then raised
          // the level to 70 × 2 = 140 before trying the summary, and a
          // third turn (~105) never reached it again.
          thresholdTokens: 30,
          overThresholdMargin: 2.0,
          keepRecentTokens: 100),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    addTearDown(host.close);
    await host.session.loop.runTurn(const Input('one', id: 't1'));
    await host.session.loop.runTurn(const Input('two', id: 't2'));
    await settle();
    expect(host.session.loop.log.whereType<CompactedEntry>(), isEmpty);
    await host.session.loop.runTurn(const Input('three', id: 't3'));
    await settle();
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1),
        reason: 'the next turn end re-checks the same history and succeeds');
  });

  test(
      'a summary request that errors or returns nothing compacts nothing '
      'and the next turn re-checks', () async {
    final big = 'x' * 400;
    final provider = ScriptedProvider([
      turn(big),
      turn(big),
      [const StreamError('boom')],
      turn(big),
      scriptedReply('late summary'),
    ]);
    final plugin = CompactionPlugin(
      config:
          const CompactionConfig(thresholdTokens: 100, keepRecentTokens: 100),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('one', id: 't1'));
    await host.session.loop.runTurn(const Input('two', id: 't2'));
    await settle();
    expect(
      host.session.loop.log.whereType<CompactedEntry>(),
      isEmpty,
      reason: 'the failed summary skips; the trigger is re-armed',
    );
    await host.session.loop.runTurn(const Input('three', id: 't3'));
    await settle();
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1),
        reason: 'the next crossing summarizes successfully');
    host.close();
  });

  test(
      'the old summary merges into the next compaction — the synthetic '
      'message is never a turn boundary', () async {
    // keepRecentTokens: 101, three big turns. Turn one compacts; then
    // the view is summary + turn two + turn three, still over the
    // threshold: the next compaction folds the old summary and turn two
    // into a new summary — the synthetic spends budget like any message
    // but never anchors the tail — and the kept tail anchors on turn
    // three's real user message.
    final big = 'x' * 400;
    final provider = ScriptedProvider([
      turn(big),
      turn(big),
      scriptedReply('first summary'),
      turn(big),
      scriptedReply('second summary'),
    ]);
    final plugin = CompactionPlugin(
      config:
          const CompactionConfig(thresholdTokens: 100, keepRecentTokens: 101),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('one', id: 't1'));
    await host.session.loop.runTurn(const Input('two', id: 't2'));
    await settle();
    final first = host.session.loop.derive().messages;
    expect(first.first.isSynthetic, isTrue);
    expect((first.first.content.single as TextBlock).text,
        contains('first summary'));
    await host.session.loop.runTurn(const Input('three', id: 't3'));
    await settle();
    final compacted =
        host.session.loop.log.whereType<CompactedEntry>().toList();
    expect(compacted, hasLength(2), reason: 'the merge compaction fired');
    final view = host.session.loop.derive().messages;
    expect(view.first.isSynthetic, isTrue);
    expect((view.first.content.single as TextBlock).text,
        contains('second summary'),
        reason: 'the old summary was folded in');
    expect(view[1].role, Role.user);
    expect(view[1].isSynthetic, isFalse,
        reason: 'the kept tail anchors on a real turn, not the summary');
    host.close();
  });

  for (final automatic in [false, true]) {
    for (final keepTokens in [0, 100]) {
      test(
          'an oversized newest exchange is summarized: '
          'automatic=$automatic, keepTokens=$keepTokens', () async {
        final hugeReply = 'x' * 8000;
        final provider = ScriptedProvider([
          turn('first reply'),
          turn(hugeReply),
          scriptedReply('short summary'),
        ]);
        final host = Host.start(HostConfig(
            providerFactory: (_) => provider,
            workingDirectory: ws.path,
            plugins: [
              CompactionPlugin(
                  config: CompactionConfig(
                      thresholdTokens: automatic ? 100 : 0,
                      keepRecentTokens: keepTokens)),
            ]));
        addTearDown(host.close);
        await host.send('first');
        await host.send('latest');
        if (!automatic) await host.commands['compact']!.handler('');
        await settle();
        final summaryRequest = provider.requests.singleWhere((request) =>
            request.systemPrompt == compactionSummarySystemPrompt());
        expect(
            summaryRequest.messages.any((message) => message.content
                .whereType<TextBlock>()
                .any((block) => block.text == hugeReply)),
            isTrue);
        final messages = host.session.loop.derive().messages;
        expect(messages, hasLength(1));
        expect(messages.single.isSynthetic, isTrue);
      });
    }
  }

  test('a newest exchange that exactly fits the budget stays verbatim',
      () async {
    final reply = 'x' * 400;
    final provider = ScriptedProvider([
      turn('first reply'),
      turn(reply),
      scriptedReply('short summary'),
    ]);
    final host = Host.start(HostConfig(
        providerFactory: (_) => provider,
        workingDirectory: ws.path,
        plugins: [
          CompactionPlugin(
              config: const CompactionConfig(
                  thresholdTokens: 0, keepRecentTokens: 101)),
        ]));
    addTearDown(host.close);
    await host.send('first');
    await host.send('latest');
    await host.commands['compact']!.handler('');
    final messages = host.session.loop.derive().messages;
    expect(messages, hasLength(3));
    expect(messages.first.isSynthetic, isTrue);
    expect((messages.last.content.single as TextBlock).text, reply);
  });

  test('a single exchange summarizes everything and keeps nothing verbatim',
      () async {
    final provider = ScriptedProvider([
      turn('the only reply'),
      scriptedReply('summary of the one exchange'),
    ]);
    final plugin = CompactionPlugin(
      config: const CompactionConfig(
          thresholdTokens: 1, keepRecentTokens: 5000, minMessagesToCompact: 2),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('hello', id: 't1'));
    await settle();

    final compacted =
        host.session.loop.log.whereType<CompactedEntry>().toList();
    expect(compacted, hasLength(1));
    final view = host.session.loop.derive().messages;
    expect(view, hasLength(1),
        reason: 'the whole exchange was summarized; only the synthetic '
            'message remains');
    expect(view.single.isSynthetic, isTrue);
    host.close();
  });

  test(
      'one real turn after an earlier compaction can compact again — '
      'the dead end is gone', () async {
    // The case /compact used to decline on: the view is one synthetic
    // summary plus one real exchange. The synthetic spends budget but
    // never anchors the tail; the newest exchange is the only
    // fallback candidate older than nothing, so the split summarizes
    // the old summary and keeps the newest exchange verbatim.
    final provider = ScriptedProvider([
      turn('first reply'),
      scriptedReply('first summary'),
      turn('second reply'),
      scriptedReply('second summary'),
    ]);
    final plugin = CompactionPlugin(
      config: const CompactionConfig(
          thresholdTokens: 1, keepRecentTokens: 5000, minMessagesToCompact: 2),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    await host.session.loop.runTurn(const Input('one', id: 't1'));
    await settle();
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1));

    // Turn two arrives; the view is [checkpoint, user 'two',
    // assistant]. The fallback anchors on the newest real user message
    // — turn two's — so the split summarizes the checkpoint alone and
    // keeps turn two's exchange verbatim: exactly what /compact used
    // to decline with "fewer than 2 messages come before them".
    await host.session.loop.runTurn(const Input('two', id: 't2'));
    await settle();
    final compacted =
        host.session.loop.log.whereType<CompactedEntry>().toList();
    expect(compacted, hasLength(2),
        reason: 'the summary plus one exchange is compactable');
    final view = host.session.loop.derive().messages;
    expect(view, hasLength(3),
        reason: 'the new checkpoint plus the kept exchange '
            '(user and assistant)');
    expect(view.first.isSynthetic, isTrue);
    expect((view.first.content.single as TextBlock).text,
        contains('second summary'),
        reason: 'the old summary was folded into the new one');
    expect(view[1].role, Role.user);
    expect(view[1].isSynthetic, isFalse,
        reason: 'the kept tail anchors on the newest real exchange');
    host.close();
  });

  test('/compact with an empty transcript declines and says why', () async {
    final provider = ScriptedProvider([]);
    final terminal = _RecordingTerminal();
    final plugin = CompactionPlugin(
      terminal: terminal,
      config: const CompactionConfig(
          thresholdTokens: 1, keepRecentTokens: 5000, minMessagesToCompact: 2),
    );
    final host = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      plugins: [plugin],
    ));
    // No turns have run: the derive holds no text-bearing messages, so
    // there is nothing to summarize — and the message says that, rather
    // than blaming a turn count.
    await host.commands['compact']!.handler('');
    expect(terminal.lines, isNotEmpty);
    expect(terminal.lines.single, contains('Nothing to compact'));
    expect(provider.callCount, 0, reason: 'no summary request was spent');
    host.close();
  });

  test(
      'a compacted session survives the store round trip: the resume '
      'derives the summary and the kept tail', () async {
    final big = 'x' * 400;
    final storePath = '${ws.path}/session.db';
    final provider = ScriptedProvider([
      turn(big),
      turn(big),
      scriptedReply('the whole story so far'),
      // The resumed session's first turn:
      turn('after resume'),
    ]);
    final plugin = CompactionPlugin(
      config:
          const CompactionConfig(thresholdTokens: 100, keepRecentTokens: 100),
    );
    final started = Host.start(HostConfig(
      providerFactory: (_) => provider,
      workingDirectory: ws.path,
      sessionTitle: 'compacted',
      plugins: [
        plugin,
        PersistencePlugin(openStore: () => SessionStore.open(storePath)),
      ],
    ));
    await started.session.loop.runTurn(const Input('one', id: 't1'));
    await started.session.loop.runTurn(const Input('two', id: 't2'));
    await settle();
    expect(started.session.loop.log.whereType<CompactedEntry>(), hasLength(1));
    final sessionId = started.session.id;
    started.close();

    // A fresh host over the same store: the log replays, the derive
    // splices the summary in, and the next request carries it.
    // The resumed session is still over the threshold, so its first
    // turn ends with another compaction — the old summary and the kept
    // turn merge into one new summary.
    final provider2 = ScriptedProvider([
      turn('after resume'),
      scriptedReply('the merged story'),
    ]);
    final resumed = Host.resume(
      HostConfig(
        providerFactory: (_) => provider2,
        workingDirectory: ws.path,
        plugins: [
          plugin,
          PersistencePlugin(openStore: () => SessionStore.open(storePath)),
        ],
      ),
      sessionId,
    );
    final view = resumed.session.loop.derive();
    expect(view.messages.first.isSynthetic, isTrue);
    expect((view.messages.first.content.single as TextBlock).text,
        contains('the whole story so far'));
    expect(view.messages.length, 3);

    await resumed.session.loop.runTurn(const Input('back', id: 't4'));
    // The resumed session's first real request carries the summary.
    final first = provider2.requests.first;
    expect(first.messages.first.isSynthetic, isTrue);
    expect((first.messages.first.content.single as TextBlock).text,
        contains('the whole story so far'));
    await settle();
    // Still over the threshold, the resumed session compacts once more:
    // the old summary rides in the merged prefix like any other message,
    // and a second Compacted entry lands in the same store slice.
    expect(
      resumed.session.loop.log.whereType<CompactedEntry>(),
      hasLength(2),
      reason: 'the seeded entry plus one more on the resumed session',
    );
    final merged = resumed.session.loop.derive().messages;
    expect(merged.length, 3);
    expect(merged.first.isSynthetic, isTrue);
    expect((merged.first.content.single as TextBlock).text,
        contains('the merged story'));
    expect(
        resumed.config.plugins
            .whereType<PersistencePlugin>()
            .single
            .store
            .checkGaps(sessionId),
        isEmpty,
        reason: 'both hosts appended to one continuous slice');
    resumed.close();
  });

  test(
      'switching models during /compact keeps the summary on its own provider '
      'and still bypasses the size trigger', () async {
    // `/compact` compacts on demand: the threshold above is never reached,
    // the command still summarizes.
    final original = ScriptedProvider([
      turn('x' * 400),
      turn('y' * 400),
      scriptedReply('summary'),
    ]);
    final held = _HeldProvider(original, holdAt: 2);
    final next = ScriptedProvider([turn('after the switch')]);
    final host = Host.start(HostConfig(
      providerFactory: (model) => model == 'next-model' ? next : held,
      workingDirectory: ws.path,
      plugins: [
        CompactionPlugin(
            config: const CompactionConfig(
                thresholdTokens: 100000, keepRecentTokens: 100)),
      ],
    ));
    addTearDown(host.shutdown);
    await host.send('one');
    await host.send('two');
    final compacting = host.commands['compact']!.handler('');
    await held.started.future; // the summary request is in flight
    host.switchModel('next-model'); // must succeed mid-compaction
    expect(host.model, 'next-model');
    expect(held.closed, isFalse,
        reason: 'the in-flight summary keeps the provider it started with');
    held.release();
    await compacting;
    expect(original.callCount, 3, reason: 'the summary rode the old provider');
    expect(next.callCount, 0);
    expect(held.closed, isTrue, reason: 'retired when the compaction ended');
    expect(host.session.loop.provider, same(next));
    expect(host.session.loop.log.whereType<CompactedEntry>(), hasLength(1));
    await host.send('three'); // the next main request uses the new model
    expect(next.callCount, 1);
    expect(original.callCount, 3);
  });
}

/// Wraps a scripted provider and holds one designated reply mid-stream so
/// a test can act while the loop owns an in-flight request.
final class _HeldProvider implements LlmProvider {
  _HeldProvider(this.inner, {required this.holdAt});

  final ScriptedProvider inner;
  final int holdAt;
  final started = Completer<void>();
  Completer<void>? _release;
  bool closed = false;

  @override
  String get model => inner.model;

  @override
  Stream<StreamEvent> send(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) async* {
    if (inner.requests.length == holdAt) {
      _release = Completer<void>();
      started.complete();
      await _release!.future;
    }
    yield* inner.send(system: system, messages: messages, tools: tools);
  }

  void release() => _release?.complete();

  @override
  void close() {
    closed = true;
    inner.close();
  }
}

/// A terminal that records what the plugin writes, for decline-path
/// assertions.
final class _RecordingTerminal implements Terminal {
  final lines = <String>[];

  @override
  void writeln([String? message]) {
    lines.add('$message');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
