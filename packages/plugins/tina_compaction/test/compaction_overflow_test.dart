/// Compaction before the ceiling: when the next request would not fit the
/// model's window, the plugin compacts at the model-call boundary and the
/// request goes out compacted — inside the turn, where the turn-end
/// trigger never runs. Off, or with nothing to summarize, or against an
/// unknown window, it stands down and the policy's guard is what fails
/// the request.
library;

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_compaction/tina_compaction.dart';

/// Seven earlier exchanges of ~10000 estimated tokens each (~70000
/// total), as a real loop writes them — proper seqs, the shape a resume
/// derives from.
Future<List<SessionEntry>> fatHistory() async {
  final provider = ScriptedProvider([
    for (var i = 0; i < 7; i++)
      scriptedReply('answer $i ${'a' * 20000}')
  ]);
  final loop = AgentLoop(provider: provider, plugins: const []);
  for (var i = 0; i < 7; i++) {
    await loop.runTurn(Input('question $i ${'q' * 20000}', id: 'old-$i'));
  }
  return loop.log;
}

/// Window 60000: the 70000-token history projects past it, the kept tail
/// is the newest exchange (the 15000 floor), and the old half (60000)
/// exceeds the summary budget (48000) — so the boundary compaction
/// summarizes the oldest four exchanges and the request goes out with
/// the summary and the two latest exchanges (~20000), well under the
/// window, and under the turn-end trigger (48000) too.
const window = 60000;

Future<({AgentLoop loop, ScriptedProvider provider, CompactionPlugin plugin})>
    build({
  int? contextWindow = window,
  bool enabled = true,
  bool canCompact = true,
  int? thresholdOverride,
}) async {
  final provider = ScriptedProvider([
    scriptedReply('SUMMARY: the earlier work'),
    scriptedReply('done'),
  ]);
  final plugin = CompactionPlugin(
      readContextWindow: () => contextWindow,
      readOverflowEnabled: () => enabled,
      readThresholdOverride: () => thresholdOverride,
      canCompact: () => canCompact);
  final loop =
      AgentLoop(provider: provider, plugins: [plugin], seedLog: await fatHistory());
  loop.mountPlugin(plugin);
  return (loop: loop, provider: provider, plugin: plugin);
}

int chars(List<Message> messages) => messages
    .fold(0, (n, m) => n + m.content.whereType<TextBlock>().fold(0, (k, b) => k + b.text.length));

/// Stands in for the working-context projection (`tina/dynamic-context`): owns
/// the view the request is built from, serves every splice itself, and
/// rebuilds the request from its view in its own `beforeModelCall`. The
/// splice's positions address the core derive, which only grows by
/// appending, so the view is the derive with the range replaced.
final class _Projection extends AgentPlugin implements MessageProjection {
  @override
  String get id => 'test/projection';
  @override
  int get order => 800;
  AgentLoop? _loop;
  final splices = <MessageSplice>[];
  @override
  void mountOn(AgentLoop loop) => _loop = loop;
  @override
  void beforeModelCall(TurnContext c) {
    final derive = _loop!.derive().messages;
    final splice = splices.lastOrNull;
    if (splice == null) return;
    c.messages = [
      ...derive.sublist(0, splice.from),
      Message(role: Role.user, content: [TextBlock(splice.summary)], isSynthetic: true),
      ...derive.sublist(splice.to + 1),
    ];
  }

  @override
  bool applyCompaction(MessageSplice splice) {
    splices.add(splice);
    return true;
  }
}

final class _Interrupt extends AgentPlugin {
  _Interrupt(this.stop);
  final bool stop;
  late AgentLoop loop;
  var boundaries = 0;

  @override
  String get id => 'test/interrupt';
  @override
  int get order => -500;
  @override
  void mountOn(AgentLoop value) => loop = value;
  @override
  void beforeModelCall(TurnContext c) {
    if (++boundaries != 1) return;
    if (stop) {
      c.requestStop('test-stop');
    } else {
      loop.offerInput(const Input('steered', id: 'next'));
    }
  }
}

void main() {
  for (final stop in [false, true]) {
    test('a boundary interrupt preempts the summary send (stop=$stop)', () async {
      final interrupt = _Interrupt(stop);
      final provider = ScriptedProvider([scriptedReply('done')]);
      final plugin = CompactionPlugin(
          readContextWindow: () => window,
          // Isolate the first boundary. The steered turn needs no summary.
          canCompact: () => interrupt.boundaries == 1);
      final loop = AgentLoop(provider: provider, plugins: [interrupt, plugin],
          seedLog: await fatHistory());
      loop.mountPlugin(interrupt);
      loop.mountPlugin(plugin);
      await loop.runTurn(const Input('original', id: 'now'));
      expect(interrupt.boundaries, stop ? 1 : 2);
      expect(provider.callCount, stop ? 0 : 1);
      if (!stop) {
        expect((provider.requests.single.messages.last.content.single as TextBlock).text,
            'steered');
      }
      expect(loop.log.whereType<CompactedEntry>(), isEmpty);
      expect(loop.hookFailures, isEmpty);
    });
  }

  test('uncached measured usage compacts early and keeps a closed recent batch',
      () async {
    final provider = ScriptedProvider([
      scriptedReply('',
          calls: [const ToolUseBlock(id: 'a', name: 'read', input: {})]),
      scriptedReply('',
          calls: [const ToolUseBlock(id: 'b', name: 'read', input: {})]),
      scriptedReply('handoff'),
      scriptedReply('done'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => 1000000);
    final loop = AgentLoop(provider: provider, plugins: [plugin]);
    loop.mountPlugin(plugin);
    var count = 0;
    loop.registerExecutor('read', (_) async {
      count++;
      loop.recordUsage(UsageRecordedEntry(
          turnId: 't1',
          model: provider.model,
          purpose: 'agent',
          usage: EntryUsage(inputTokens: count == 1 ? 50000 : 130000)));
      return ToolResult('x' * 100000);
    });
    await loop.runTurn(const Input('read two files', id: 't1'));
    expect(provider.requests, hasLength(4));
    final finalRequest = provider.requests.last;
    expect((finalRequest.messages.first.content.single as TextBlock).text,
        'read two files');
    expect(finalRequest.messages[1].isSynthetic, isTrue);
    final calls = finalRequest.messages
        .expand((m) => m.content)
        .whereType<ToolUseBlock>();
    final results = finalRequest.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>();
    expect(calls.map((call) => call.id), ['b']);
    expect(results.map((result) => result.toolUseId), ['b']);
  });

  test(
    'first turn overflow includes completed tool pairs from the turn',
    () async {
      final p = ScriptedProvider([
        scriptedReply(
          '',
          calls: [const ToolUseBlock(id: 'a', name: 'read', input: {})],
        ),
        scriptedReply(
          'reasoning' * 490,
          calls: [const ToolUseBlock(id: 'b', name: 'read', input: {})],
        ),
        scriptedReply('summary'),
        scriptedReply('final'),
      ]);
      final plugin = CompactionPlugin(readContextWindow: () => 4000);
      final loop = AgentLoop(provider: p, plugins: [plugin]);
      loop.mountPlugin(plugin);
      loop.registerExecutor('read', (_) async => ToolResult('x' * 9000));
      await loop.runTurn(const Input('read a file', id: 't1'));
      expect((p.requests[3].messages.first.content.single as TextBlock).text,
          'read a file');
      expect(p.requests[3].messages[1].isSynthetic, isTrue);
    },
  );
  test('a short earlier turn does not displace the batch needed for overflow',
      () async {
    final seed = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]), plugins: []);
    await seed.runTurn(const Input('hello', id: 'old'));
    final provider = ScriptedProvider([
      for (final id in ['a', 'b'])
        scriptedReply('', calls: [ToolUseBlock(id: id, name: 'read', input: {})]),
      scriptedReply('handoff'),
      scriptedReply('done'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => 4000);
    final loop = AgentLoop(
        provider: provider, plugins: [plugin], seedLog: seed.log);
    loop.mountPlugin(plugin);
    loop.registerExecutor('read', (_) async => ToolResult('x' * 9000));
    await loop.runTurn(const Input('read both', id: 'now'));

    final splice = loop.log.whereType<CompactedEntry>().single;
    expect([splice.replacedFrom, splice.replacedTo], [3, 4]);
    final sent = provider.requests.last;
    expect((sent.messages[2].content.single as TextBlock).text, 'read both');
    expect(sent.messages[3].isSynthetic, isTrue);
    expect(estimateInputTokens(system: sent.systemPrompt,
        messages: sent.messages, tools: sent.tools), lessThan(4000));
  });

  test('overflow selection counts the summary inserted into the window',
      () async {
    // Window 1000, boundary 800, request 815. The older range 0..1 frees
    // 32 raw tokens, but its 800-char summary checkpoints 230 tokens back:
    // replacing it leaves 1013, past the window. The active tool batch
    // 3..4 frees 772 and leaves 273. Selection must weigh the net recovery.
    final seed = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]), plugins: const []);
    await seed.runTurn(const Input('hi', id: 'old'));
    final provider = ScriptedProvider([
      scriptedReply('',
          calls: [const ToolUseBlock(id: 'a', name: 'read', input: {})]),
      scriptedReply('s' * 800),
      scriptedReply('done'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => 1000);
    final loop = AgentLoop(
        provider: provider, plugins: [plugin], seedLog: seed.log);
    loop.mountPlugin(plugin);
    loop.registerExecutor('read', (_) async => ToolResult('x' * 2860));
    await loop.runTurn(const Input('q', id: 'now'));

    final splice = loop.log.whereType<CompactedEntry>().single;
    expect([splice.replacedFrom, splice.replacedTo], [3, 4]);
    final sent = provider.requests.last;
    expect((sent.messages[2].content.single as TextBlock).text, 'q');
    expect(sent.messages[3].isSynthetic, isTrue);
    expect(estimateInputTokens(system: sent.systemPrompt,
        messages: sent.messages, tools: sent.tools),
        lessThanOrEqualTo((1000 * compactionBoundaryFraction).floor()));
  });

  test('boundary selection never starts a summary range on a tool result',
      () async {
    const call = Message(
        role: Role.assistant,
        content: [ToolUseBlock(id: 'a', name: 'read', input: {})]);
    const input = Message(role: Role.user, content: [TextBlock('active')]);
    const result = Message(
        role: Role.user,
        content: [ToolResultBlock(toolUseId: 'a', content: 'r')]);
    const tail = Message(role: Role.assistant, content: [TextBlock('after')]);
    final plugin = CompactionPlugin(readContextWindow: () => 100000);

    // call at 0, active input at 1, result at 2: range 2..2 would keep the
    // call verbatim and summarize its result away.
    expect(plugin.fitSummaryBudgetForTest([call, input, result], 2, 2),
        isNull);
    // A wider range advances past the result instead of taking it.
    expect(plugin.fitSummaryBudgetForTest([call, input, result, tail], 2, 3),
        (from: 3, to: 3));
  });

  test('summary does not split tool pairs in completed turn', () async {
    final seed = AgentLoop(
      provider: ScriptedProvider([
        scriptedReply(
          '',
          calls: [const ToolUseBlock(id: 'a', name: 'read', input: {})],
        ),
        scriptedReply('done'),
      ]),
      plugins: [],
    );
    seed.registerExecutor('read', (_) async => ToolResult('x' * 6000));
    await seed.runTurn(Input('y' * 8000, id: 'old'));
    final p = ScriptedProvider([
      scriptedReply('summary'),
      scriptedReply('answer'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => 4000);
    final loop = AgentLoop(provider: p, plugins: [plugin], seedLog: seed.log);
    loop.mountPlugin(plugin);
    await loop.runTurn(Input('z' * 3000, id: 'new'));
    final sent = p.requests[1].messages.expand((m) => m.content);
    expect(
      sent.whereType<ToolResultBlock>().length,
      sent.whereType<ToolUseBlock>().length,
    );
  });
  test('a request that would not fit the window is compacted at the '
      'boundary and goes out compacted; the turn completes', () async {
    // Window 5000 tokens: the fat history (~4500) plus the new input and
    // prompt projects past it only with the new exchange — set it so.
    final h = await build();
    await h.loop.runTurn(const Input('continue', id: 'now'));

    // The summary request, then the real one.
    expect(h.provider.callCount, 2);
    expect(h.provider.requests.first.messages.last.content
        .whereType<TextBlock>().map((b) => b.text).join(),
        contains('Summarize the conversation above'));
    // The real request carried the spliced view: the summary of the
    // oldest four exchanges and the three latest ones — under the
    // window, where the raw history was not.
    final sent = h.provider.requests.last.messages;
    // ~25000 estimated tokens: under the window (60000) and the turn-end
    // trigger (48000), where the raw history (~70000) was not.
    expect(chars(sent), lessThan(130000), reason: 'compacted: ${chars(sent)} chars');
    expect(sent.expand((m) => m.content.whereType<TextBlock>().map((b) => b.text)).join(),
        contains('SUMMARY: the earlier work'));
    expect(sent.expand((m) => m.content.whereType<TextBlock>().map((b) => b.text)).join(),
        contains('question 6'));
    final compacted = h.loop.log.whereType<CompactedEntry>().single;
    expect(compacted.replacedFrom, 0);
    expect(compacted.replacedTo, 7, reason: 'the oldest four exchanges');
    // Eight history messages (four exchanges) plus the closing prompt.
    expect(h.provider.requests.first.messages.length, 9,
        reason: 'the summary request carried only what fits');
    expect(h.loop.log.whereType<TurnEndedEntry>().last.reason,
        TurnStopReason.complete);
  });

  test('under the window nothing compacts; the request carries the history',
      () async {
    final h = await build(contextWindow: 1000000);
    await h.loop.runTurn(const Input('continue', id: 'now'));
    expect(h.provider.callCount, 1);
    expect(h.loop.log.whereType<CompactedEntry>(), isEmpty);
    expect(chars(h.provider.requests.single.messages), greaterThan(15000));
  });

  test('off, paused, automatic compaction disabled, or an unknown window: '
      'the boundary stands down and the request goes out first, as it stands',
      () async {
    for (final h in [
      await build(enabled: false),
      await build(canCompact: false),
      await build(contextWindow: null),
      await build(thresholdOverride: 0),
    ]) {
      await h.loop.runTurn(const Input('continue', id: 'now'));
      // The FIRST request was the real one, uncompacted: nothing ran at
      // the boundary. (The turn-end trigger is separate and may run
      // after the turn at this tiny window, as it always did.)
      expect(h.provider.requests.first.systemPrompt, isNot(contains('summarizing')));
      expect(chars(h.provider.requests.first.messages), greaterThan(15000),
          reason: 'the policy is what refuses it from here');
    }
  });

  test('a failed summary leaves the request as it stands', () async {
    // The summary attempt dies on the transport: nothing is spliced and
    // the real request still goes out, uncompacted. (The turn-end trigger
    // then runs at this tiny window, as it always did.)
    final provider = ScriptedProvider([
      [const StreamError('summary transport failed', transient: true)],
      scriptedReply('done'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => 15000);
    final loop =
        AgentLoop(provider: provider, plugins: [plugin], seedLog: await fatHistory());
    loop.mountPlugin(plugin);
    await loop.runTurn(const Input('continue', id: 'now'));
    expect(provider.requests.first.systemPrompt, contains('summarizing'));
    final real = provider.requests[1].messages;
    expect(chars(real), greaterThan(15000));
    expect(real.expand((m) => m.content.whereType<TextBlock>().map((b) => b.text)).join(),
        contains('question 0'));
  });

  test('the summary budget: a history past the budget is summarized in '
      'portions, never whole', () {
    expect(summaryHistoryBudget(null), isNull);
    expect(summaryHistoryBudget(0), isNull);
    expect(summaryHistoryBudget(60000), 48000);
  });

  test(
      'a projection that serves the splice keeps the request on its own '
      'view: compaction runs before it and never overwrites with the '
      'core derive', () async {
    // The wasm composition's shape: tina/dynamic-context (order 800) owns the
    // request's view and serves every splice itself; compaction must
    // run before it, so its post-splice view is what the request is
    // built from — the core derive still holds the uncompacted history.
    final projection = _Projection();
    final provider = ScriptedProvider([
      scriptedReply('SUMMARY: the earlier work'),
      scriptedReply('done'),
      scriptedReply('done again'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => window);
    expect(plugin.order, lessThan(projection.order),
        reason: 'the order contract: a projection that serves boundary '
            'compactions runs after the compaction plugin');
    final loop = AgentLoop(provider: provider, plugins: [plugin, projection],
        seedLog: await fatHistory());
    loop.mountPlugin(plugin);
    loop.mountPlugin(projection);
    await loop.runTurn(const Input('continue', id: 'now'));

    expect(provider.callCount, 2, reason: 'the summary request, then the real one');
    expect(projection.splices, hasLength(1), reason: 'the projection served it');
    expect(loop.log.whereType<CompactedEntry>(), isEmpty,
        reason: 'the loop appended nothing: the projection recorded it');
    final sent = provider.requests.last.messages;
    expect(chars(sent), lessThan(130000),
        reason: 'built from the projection — its compacted view, not the '
            'raw derive (${chars(sent)} chars)');
    expect(sent.expand((m) => m.content.whereType<TextBlock>().map((b) => b.text)).join(),
        contains('SUMMARY: the earlier work'));
    expect(sent.expand((m) => m.content.whereType<TextBlock>().map((b) => b.text)).join(),
        contains('question 6'));
    expect(loop.log.whereType<TurnEndedEntry>().last.reason, TurnStopReason.complete);

    // From here the plugin stands down for the session: a projection
    // that served one splice refuses the next (its view has diverged),
    // and the between-turns trigger would address positions it no
    // longer holds — so neither trigger asks for a summary again; the
    // policy is what refuses a request that cannot fit.
    await loop.runTurn(const Input('more', id: 'again'));
    expect(provider.callCount, 3, reason: 'the real request only');
    expect(projection.splices, hasLength(1));
    expect(loop.hookFailures, isEmpty);
  });

  test('the setting: on by default, toggle kind, next request', () {
    expect(compactionOverflowSetting.id, 'tina/auto-compact/compact_on_overflow');
    expect(compactionOverflowSetting.defaultValue, isTrue);
  });

  test('the boundary fires at the window fraction, not the ceiling: a '
      'request under the window but over the fraction compacts first',
      () async {
    // The fat history is ~72K serialized tokens. Window 85000: the
    // boundary fraction is 0.8 → 68000. The request sits between them.
    final seed = await fatHistory();
    final seedLoop = AgentLoop(
        provider: ScriptedProvider(const []), plugins: const [], seedLog: seed);
    final serialized = estimateRequestTokensUtf8For(
        system: '', messages: seedLoop.derive().messages, tools: const []);
    expect(serialized, greaterThan(68000));
    expect(serialized, lessThan(85000),
        reason: 'under the window, over the boundary fraction');

    final p = ScriptedProvider([
      scriptedReply('SUMMARY'),
      scriptedReply('done'),
    ]);
    final plugin = CompactionPlugin(readContextWindow: () => 85000);
    final loop = AgentLoop(provider: p, plugins: [plugin], seedLog: seed);
    loop.mountPlugin(plugin);
    await loop.runTurn(const Input('continue', id: 'now'));
    expect(loop.log.whereType<CompactedEntry>(), hasLength(1),
        reason: 'the boundary trigger has headroom below the ceiling');
    expect(p.requests.first.messages.last.content
        .whereType<TextBlock>().map((b) => b.text).join(),
        contains('Summarize the conversation above'));
  });

  test('summary fits the serialized UTF-8 budget and preserves active input', () async {
    final seed = AgentLoop(provider: ScriptedProvider([
      for (var i = 0; i < 3; i++) scriptedReply('好' * 2000),
    ]), plugins: const []);
    for (var i = 0; i < 3; i++) {
      await seed.runTurn(Input('問' * 2000, id: 'old-$i'));
    }
    final p = ScriptedProvider([scriptedReply('handoff'), scriptedReply('done')]);
    final plugin = CompactionPlugin(readContextWindow: () => 6000);
    final loop = AgentLoop(provider: p, plugins: [plugin], seedLog: seed.log);
    loop.mountPlugin(plugin);
    final input = 'active' * 2000;
    await loop.runTurn(Input(input, id: 'now'));
    final request = p.requests.first;
    expect(request.systemPrompt, contains('summarizing'));
    expect(estimateInputTokens(system: request.systemPrompt,
        messages: request.messages, tools: request.tools), lessThanOrEqualTo(6000));
    expect(request.messages, hasLength(3));
    expect((p.requests[1].messages.last.content.single as TextBlock).text, input);
  });

  test('an oversized tool input cannot be sent for summary',
      () async {
    // A turn whose request bulk is a file-writing tool call: its input is
    // 40000 characters, none of them transcript text.
    final provider = ScriptedProvider([
      [
        const ToolCallStart(id: 'w1', name: 'write'),
        MessageComplete(content: [
          const TextBlock('writing'),
          ToolUseBlock(id: 'w1', name: 'write', input: {'body': 'z' * 40000}),
        ], stopReason: 'tool_use'),
      ],
      scriptedReply('done'),
    ]);
    // Window 2000 tokens (boundary 1600): the tool-call input alone is
    // ~10000 serialized tokens, though the transcript-text gauge says ~10.
    final plugin = CompactionPlugin(readContextWindow: () => 2000);
    final loop = AgentLoop(provider: provider, plugins: [plugin]);
    loop.mountPlugin(plugin);
    loop.registerExecutor('write', (_) async => const ToolResult('ok'));
    await loop.runTurn(const Input('write it', id: 't1'));
    expect(
        provider.requests.any((r) => r.systemPrompt.contains('summarizing')),
        isFalse);
    expect(estimateTranscriptTokensChars(
            '', loop.derive().messages),
        lessThan(1000),
        reason: 'the text gauge never saw the bulk the serialized gauge did');
  });
}
