/// The headless event projection: a pure function of the session log.
/// The same log projects to the same events, every event carries its
/// source entry's seq, tool results find their calls' names, and a
/// `kinds` filter admits exactly what it names.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina/src/session_events.dart';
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
            name: 'bash',
            description: 'run',
            inputSchema: {'type': 'object', 'properties': {}}),
      ];
}

final class _Hooks extends AgentPlugin {
  _Hooks();
  @override
  String get id => 'test/hooks';
  @override
  int get order => 60;
  AgentLoop? _loop;
  @override
  void mountOn(AgentLoop loop) {
    _loop = loop;
    loop.stateWriter(id)(PluginStateEntry.snapshot(
        pluginId: id,
        stateKey: 'note',
        schemaVersion: 1,
        value: {'big': 'x' * 1000}));
  }

  /// The provider policy records usage per attempt through the loop's
  /// single writer; this stands in for it.
  @override
  void afterToolResult(TurnContext c) {
    _loop?.recordUsage(UsageRecordedEntry(
        turnId: c.input.id,
        usage: const EntryUsage(inputTokens: 3, outputTokens: 2)));
  }
}

List<Map<String, dynamic>> entriesOf(AgentLoop loop) =>
    [for (final e in loop.log) e.toJson()];

/// One projector per log: the projection is a function of the whole log,
/// not entry by entry (the previous turn's model, each call's name).
List<SessionEvent> projectAll(List<Map<String, dynamic>> entries) {
  final projector = SessionEventProjector();
  return [for (final entry in entries) ...projector.project(entry)];
}

void main() {
  test('a working turn projects to the schema, each event on its entry\'s '
      'seq, tool results matched to their calls', () async {
    final hooks = _Hooks();
    final echo = const _Echo();
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('', calls: [
            ToolUseBlock(id: 'c1', name: 'bash', input: {'command': 'make'})
          ]),
          scriptedReply('done'),
        ], model: 'mistral-5-flash'),
        plugins: [hooks, echo]);
    loop.mountPlugin(hooks);
    loop.mountPlugin(echo);
    loop.registerExecutor('bash', (_) async => ToolResult(
        'exit code: 0\n--- stdout ---\nok',
        elapsed: const Duration(milliseconds: 17)));
    await loop.runTurn(const Input('build it', id: 'i1'));

    final events = projectAll(entriesOf(loop));
    final kinds = [for (final e in events) e.kind];
    // The hooks plugin wrote its snapshot at mount, before the turn;
    // the plain user message is the input, already an event.
    expect(kinds, [
      'state',
      'turn_started',
      'input',
      'tool_call',
      'model_response',
      'tool_result',
      'reply',
      'turn_ended',
    ]);

    final started = events[1];
    expect(started.seq, 1);
    expect(started.data['model'], 'mistral-5-flash');
    expect(started.data['model_changed'], isNull);

    expect(events[2].data, containsPair('text', 'build it'));

    final call = events[3];
    final calls = call.data['calls'] as List;
    expect(calls.single['name'], 'bash');
    expect(calls.single['args_digest'], hasLength(16));
    expect(calls.single['args_head'], contains('make'));

    // The hooks record usage in afterToolResult, before the loop appends
    // the result message (step 5) — the projection keeps log order.
    final usage = events[4];
    expect(usage.kind, 'model_response');
    final result = events[5];
    final results = result.data['results'] as List;
    expect(results.single['name'], 'bash',
        reason: 'matched by id to the call that asked for it');
    expect(results.single['is_error'], false);
    expect(results.single['elapsed_ms'], 17);
    expect(results.single['exit_code'], 0);
    expect(results.single['head'], startsWith('exit code: 0'));
    // The result sits on a later entry than its call, and says so.
    expect(result.seq, greaterThan(call.seq));

    expect(usage.data['usage'], {'input': 3, 'output': 2, 'cache_write': 0, 'cache_read': 0});
    expect(events[6].data['head'], 'done');
    expect(events[7].data['reason'], 'complete');
    expect(events[7].data['detail'], isNull);

    // Every event's seq is a real entry's seq.
    final seqs = {for (final e in loop.log) e.seq};
    expect(events.map((e) => e.seq), everyElement(isIn(seqs)));
  });

  test('deterministic: two projectors, one log, identical JSON', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]),
        plugins: const [_Echo()]);
    await loop.runTurn(const Input('q', id: 'i1'));
    final entries = entriesOf(loop);
    final once = [for (final e in projectAll(entries)) jsonEncode(e.toJson())];
    final twice = [for (final e in projectAll(entries)) jsonEncode(e.toJson())];
    expect(twice, once);
  });

  test('a failed turn emits turn_ended and error on the same seq, with the '
      'loud-failure diagnostic; a model change is flagged', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([
          [const StreamError('deepseek returned an empty response (finish_reason=stop)')]
        ], model: 'deepseek-v4'),
        plugins: const [_Echo()]);
    await loop.runTurn(const Input('q', id: 'i1'));
    final events = projectAll(entriesOf(loop));
    final failed = events.where((e) => e.kind == 'error').single;
    expect(failed.data['detail'],
        'provider error: deepseek returned an empty response (finish_reason=stop)');
    expect(failed.seq, events.last.seq, reason: 'the turn_ended entry');
    expect(events.where((e) => e.kind == 'turn_ended').single.data['reason'], 'error');

    // A second process, resumed on the log, switching model: the next
    // turn's start says so.
    final resumed = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')], model: 'mistral-5-flash'),
        plugins: const [_Echo()],
        seedLog: loop.log);
    await resumed.runTurn(const Input('q2', id: 'i2'));
    final started = projectAll(entriesOf(resumed))
        .where((e) => e.kind == 'turn_started')
        .last;
    expect(started.data['model'], 'mistral-5-flash');
    expect(started.data['model_changed'], isTrue);
  });

  test('recoveries, goals and modes surface; other plugin state is named, '
      'its value elided; heads are bounded', () async {
    final projector = SessionEventProjector();
    Map<String, dynamic> state(String plugin, String key, Object? value) => {
          'type': 'plugin_state',
          'seq': 1,
          'at': 'a',
          'plugin_id': plugin,
          'state_key': key,
          'schema_version': 1,
          'value': value,
        };
    final recovery = projector.project(state('tina/persistence', 'recovery', {
      'kind': 'slice_recovered',
      'dropped': 4,
    })).single;
    expect(recovery.kind, 'recovery');
    expect(recovery.data['dropped'], 4);

    final goal = projector.project(state('tina/goals', 'goal', {
      'text': 'ship it',
      'verdict': 'inProgress',
    })).single;
    expect(goal.kind, 'goal');
    expect(goal.data['text'], 'ship it');

    final mode = projector
        .project(state('tina/mode', 'permission-mode', {'mode': 'yolo'}))
        .single;
    expect(mode.kind, 'mode');
    expect(mode.data['mode'], 'yolo');

    final other = projector
        .project(state('tina/plans', 'plan', {'steps': List.filled(500, 'x')}))
        .single;
    expect(other.kind, 'state');
    expect(other.data, containsPair('plugin', 'tina/plans'));
    expect(other.data, containsPair('key', 'plan'));
    expect(other.data['value'], isNull, reason: 'the state body stays in the log');

    final long = SessionEventProjector().project({
      'type': 'input_recorded',
      'seq': 2,
      'turn_id': 't',
      'text': 'y' * 1000,
    }).single;
    expect((long.data['text'] as String).length, eventHeadChars);
    expect(long.data['text'], endsWith('…'));
  });

  test('a kinds filter admits exactly what it names; empty or null is all',
      () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]),
        plugins: const [_Echo()]);
    await loop.runTurn(const Input('q', id: 'i1'));
    final events = projectAll(entriesOf(loop));
    final only = [
      for (final e in events)
        if (eventKindAdmitted(e.kind, {'turn_started', 'turn_ended'})) e.kind
    ];
    expect(only, ['turn_started', 'turn_ended']);
    expect(events.where((e) => eventKindAdmitted(e.kind, {})).length,
        events.length);
    expect(events.where((e) => eventKindAdmitted(e.kind, null)).length,
        events.length);
  });
}
