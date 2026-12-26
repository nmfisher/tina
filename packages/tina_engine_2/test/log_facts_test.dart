/// The log is the single source of truth for what a headless consumer
/// needs to know, so it records three facts it used to drop at its edge:
/// the model each turn's requests went to, why a turn that did not
/// complete ended (the loud-failure diagnostic), and how long a tool took.
/// Every field is optional and additive: a log written before it still
/// reads, and the derived transcript is unchanged.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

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

void main() {
  rewriteAttributionTests();

  test('turn_started names the model the turn went to', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('hi')], model: 'mistral-5-flash'),
        plugins: const [_Echo()]);
    await loop.runTurn(const Input('hello', id: 'i1'));
    expect((loop.log[0] as TurnStartedEntry).model, 'mistral-5-flash');
  });

  test('a turn that ends in error records why; a complete turn does not '
      'repeat its reply', () async {
    final failed = AgentLoop(
        provider: ScriptedProvider([
          [const StreamError('deepseek returned an empty response (finish_reason=stop)')]
        ]),
        plugins: const [_Echo()]);
    await failed.runTurn(const Input('q', id: 'i1'));
    final ended = failed.log.whereType<TurnEndedEntry>().single;
    expect(ended.detail, 'provider error: deepseek returned an empty response '
        '(finish_reason=stop)');

    final done = AgentLoop(
        provider: ScriptedProvider([scriptedReply('the answer')]),
        plugins: const [_Echo()]);
    await done.runTurn(const Input('q', id: 'i2'));
    final complete = done.log.whereType<TurnEndedEntry>().single;
    expect(complete.reason, TurnStopReason.complete);
    expect(complete.detail, isNull,
        reason: 'the reply is the message; turn_ended carries no copy');
  });

  test('a steered turn records that it continued with new input', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]),
        plugins: const [_Echo()]);
    final running = loop.runTurn(const Input('q', id: 'i1'));
    loop.offerInput(const Input('steer', id: 'i2'));
    await running;
    final ended = loop.log.whereType<TurnEndedEntry>().first;
    expect(ended.reason, TurnStopReason.cancelled);
    expect(ended.detail, 'continuing with new input');
  });

  test('a tool result records how long the tool took', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('', calls: [
            ToolUseBlock(id: 'c1', name: 'echo', input: {'text': 'x'})
          ]),
          scriptedReply('done'),
        ]),
        plugins: const [_Echo()]);
    loop.registerExecutor('echo', (_) async =>
        ToolResult('x', elapsed: const Duration(milliseconds: 42)));
    await loop.runTurn(const Input('q', id: 'i1'));
    final results = loop.log
        .whereType<MessageAppendedEntry>()
        .expand((e) => e.message.content)
        .whereType<ToolResultBlock>()
        .toList();
    expect(results, hasLength(1));
    expect(results.single.elapsedMs, 42);
  });

  test('the new fields survive the JSON round trip; logs written before '
      'them still read', () {
    final ended = TurnEndedEntry(
        turnId: 't',
        reason: TurnStopReason.error,
        detail: 'provider error: boom',
        at: '2026-12-18T00:00:00Z');
    final json = ended.toJson();
    expect(json['detail'], 'provider error: boom');
    final back = SessionEntry.fromJson(jsonDecode(jsonEncode(json))
        as Map<String, dynamic>) as TurnEndedEntry;
    expect(back.detail, 'provider error: boom');
    expect(back, ended);

    final started = const TurnStartedEntry(turnId: 't', model: 'm')
        .toJson();
    expect((SessionEntry.fromJson(started) as TurnStartedEntry).model, 'm');

    final block = const ToolResultBlock(
        toolUseId: 'c', content: 'ok', elapsedMs: 7,
        timingsMs: {'approval': 3, 'spawn': 1, 'subprocess': 2});
    final blockJson = Message(role: Role.user, content: [block]).toJson();
    final restored = Message.fromJson(
            jsonDecode(jsonEncode(blockJson)) as Map<String, dynamic>)
        .content
        .single as ToolResultBlock;
    expect(restored.elapsedMs, 7);
    expect(restored.timingsMs, block.timingsMs);

    // Before the fields: no key, null value, same entries as ever.
    final oldEnded = SessionEntry.fromJson({
      'type': 'turn_ended',
      'turn_id': 't',
      'reason': 'error',
      'usage': {'input_tokens': 1, 'output_tokens': 2},
    }) as TurnEndedEntry;
    expect(oldEnded.detail, isNull);
    final oldStarted = SessionEntry.fromJson({'type': 'turn_started', 'turn_id': 't'})
        as TurnStartedEntry;
    expect(oldStarted.model, isNull);
    final oldBlock = ContentBlock.fromJson({
      'type': 'tool_result',
      'tool_use_id': 'c',
      'content': 'ok',
    }) as ToolResultBlock;
    expect(oldBlock.elapsedMs, isNull);
    expect(oldBlock.timingsMs, isEmpty);
  });

  test('a failure detail is bounded in the log', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([
          [StreamError('x' * (turnDetailLimit + 1))]
        ]),
        plugins: const [_Echo()]);
    await loop.runTurn(const Input('q', id: 'i1'));
    final detail = loop.log.whereType<TurnEndedEntry>().single.detail!;
    expect(detail.length, turnDetailLimit);
    expect(detail, endsWith('…'));
    expect(loop.log.last, isA<TurnEndedEntry>());
  });
}

/// One rewriter, two bystanders: only the rewriter is logged as the
/// author of the rewrite. (The phase used to compare every plugin's copy
/// against the phase's starting input, so each bystander's copy — which
/// carried the rewritten text — read as a second rewrite.)
final class _Bystander extends AgentPlugin {
  const _Bystander(this.id);
  @override
  final String id;
  @override
  int get order => 200;
}

final class _Rewriter extends AgentPlugin {
  const _Rewriter();
  @override
  String get id => 'test/rewriter';
  @override
  int get order => 150;
  @override
  void onInput(TurnContext c) {
    c.input = c.input.withText('${c.input.text} (rewritten)');
  }
}

void rewriteAttributionTests() {
  test('input_rewritten names the plugin that rewrote, and only it',
      () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]),
        plugins: const [_Rewriter(), _Bystander('test/a'), _Bystander('test/b')]);
    await loop.runTurn(const Input('hello', id: 'i1'));
    final rewrites = loop.log.whereType<InputRewrittenEntry>().toList();
    expect(rewrites.map((e) => e.pluginId), ['test/rewriter']);
    expect(rewrites.single.text, 'hello (rewritten)');
  });
}
