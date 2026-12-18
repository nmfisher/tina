/// Steering from `<store>.steer`, at every boundary kind: a turn's
/// start (idle, or between a goal run's turns), between tool calls,
/// before model requests, while an approval is waited on. A tool in
/// flight finishes; the steer takes effect at the next boundary; the file
/// is read once and consumed; a steer written but never read survives a
/// crash to the next process's first turn.
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/src/assembly_config.dart' show defaultPluginIds;
import 'package:tina/src/steering_plugin.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

final class _Tools extends AgentPlugin {
  const _Tools();
  @override
  String get id => 'test/tools';
  @override
  int get order => 100;
  @override
  List<ToolSchema> get tools => [
        for (final name in ['bash', 'edit'])
          ToolSchema(
              name: name,
              description: name,
              inputSchema: {'type': 'object', 'properties': {}}),
      ];
}

/// Writes the steering file when the first request is made — after the
/// turn's start and model-call boundaries, before the tool guard reads.
final class _WritesOnFirstRequest implements LlmProvider {
  _WritesOnFirstRequest(this.inner, this.write);
  final LlmProvider inner;
  final void Function() write;
  var _done = false;
  @override
  String get model => inner.model;
  @override
  Stream<StreamEvent> send(
          {required String system,
          required List<Message> messages,
          required List<ToolSchema> tools}) {
    if (!_done) {
      _done = true;
      write();
    }
    return inner.send(system: system, messages: messages, tools: tools);
  }

  @override
  void close() => inner.close();
}

/// A guard after the steering plugin that stands in for an approval
/// wait: `beforeToolCall` parks until [release] completes.
final class _ApprovalWait extends AgentPlugin {
  _ApprovalWait(this.release);
  final Completer<void> release;
  @override
  String get id => 'test/approval';
  @override
  int get order => 10;
  @override
  Future<void> beforeToolCall(TurnContext c) async {
    if (c.call?.name == 'bash') await release.future;
  }
}

List<ToolUseBlock> calls(int n) => [
      for (var i = 0; i < n; i++)
        ToolUseBlock(id: 'c$i', name: i == 0 ? 'bash' : 'edit', input: {})
    ];

/// The assembly mounts every plugin; so does the fixture, or the
/// steering plugin never receives the loop it queues input on.
AgentLoop loopWith(LlmProvider provider, List<AgentPlugin> plugins,
    {void Function(AgentLoop)? wire}) {
  final loop = AgentLoop(provider: provider, plugins: plugins);
  for (final plugin in plugins) {
    loop.mountPlugin(plugin);
  }
  wire?.call(loop);
  return loop;
}

String lastUserText(Request request) => request.messages
    .lastWhere((m) => m.role == Role.user)
    .content
    .whereType<TextBlock>()
    .map((b) => b.text)
    .join();

List<ToolResultBlock> results(AgentLoop loop) => loop.log
    .whereType<MessageAppendedEntry>()
    .expand((e) => e.message.content)
    .whereType<ToolResultBlock>()
    .toList();

void main() {
  late Directory tmp;
  late String file;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('tina-steer-');
    file = steeringPath('${tmp.path}/sessions.db');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('the plugin is on by default and the file lives beside the store',
      () {
    expect(defaultPluginIds, contains('tina/steering'));
    expect(file, endsWith('/sessions.db.steer'));
  });

  test('parse: one directive per line, quotes, comments, blanks, unknown '
      'lines; the first stop wins', () {
    final d = parseSteering('''
# operator notes
steer: use the other file

stop: "enough for today"
steer: 'and then run the tests'
stop: a later stop is ignored
nonsense: true
steer:
''');
    expect(d.steers, ['use the other file', 'and then run the tests']);
    expect(d.stop, 'enough for today');
    expect(parseSteering('').isEmpty, isTrue);
    expect(parseSteering('# nothing').isEmpty, isTrue);
  });

  test('a steer written before a turn applies to that turn\'s input as a '
      'logged rewrite, and the file is consumed', () async {
    File(file).writeAsStringSync('steer: "Focus on the failing test only."\n');
    final provider = ScriptedProvider([scriptedReply('ok')]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()]);
    await loop.runTurn(const Input('fix the build', id: 'i1'));

    final text = lastUserText(provider.requests.single);
    expect(text, 'Focus on the failing test only.\n\nfix the build');
    final rewrite = loop.log.whereType<InputRewrittenEntry>().single;
    expect(rewrite.pluginId, 'tina/steering');
    expect(rewrite.text, text);
    // Only the steering plugin is logged as the author (the attribution
    // fix in the loop), never the tools plugin that merely saw the text.
    expect(loop.log.whereType<InputRewrittenEntry>(), hasLength(1));
    expect(File(file).existsSync(), isFalse, reason: 'consumed');
  });

  test('between turns (the goal loop\'s shape): a steer written after one '
      'turn is read at the next turn\'s start', () async {
    final provider = ScriptedProvider([scriptedReply('one'), scriptedReply('two')]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()]);
    await loop.runTurn(const Input('work toward the goal', id: 'g1'));
    File(file).writeAsStringSync('steer: Skip the docs; ship the fix.\n');
    await loop.runTurn(
        const Input('Continue working toward the current goal.', id: 'g2'));

    expect(lastUserText(provider.requests[0]), 'work toward the goal');
    expect(lastUserText(provider.requests[1]),
        'Skip the docs; ship the fix.\n\nContinue working toward the current goal.');
    expect(File(file).existsSync(), isFalse);
  });

  test('a steer written while a tool runs: the tool finishes, the turn '
      'yields at the next boundary, the steer runs as its own human turn',
      () async {
    final provider = ScriptedProvider([
      scriptedReply('', calls: [calls(1).first]),
      scriptedReply('steered answer'),
    ]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()],
        wire: (loop) => loop.registerExecutor('bash', (_) async {
      File(file).writeAsStringSync('steer: Also update the changelog.\n');
      return ToolResult('exit code: 0', elapsed: const Duration(milliseconds: 5));
    }));

    final outcome = await loop.runTurn(const Input('do the thing', id: 'i1'));

    // The tool in flight finished and its result is in the log.
    expect(results(loop).single.content, 'exit code: 0');
    // The first turn yielded to the steer; the steer ran as the next turn
    // inside the same runTurn, so the outcome is the steered turn's.
    expect(outcome.stopReason, StopReason.complete);
    final ends = loop.log.whereType<TurnEndedEntry>().toList();
    expect(ends.first.reason, TurnStopReason.cancelled);
    expect(ends.first.detail, 'continuing with new input');
    final steerInput = loop.log
        .whereType<InputRecordedEntry>()
        .where((e) => e.turnId.startsWith('steer-'))
        .single;
    expect(steerInput.text, 'Also update the changelog.');
    expect(steerInput.human, isTrue);
    // The yielding turn made no request after the steer; the steered
    // turn made the second.
    expect(provider.requests, hasLength(2));
    expect(lastUserText(provider.requests.last), 'Also update the changelog.');
    expect(File(file).existsSync(), isFalse);
  });

  test('between tool calls in one batch: a steer written by the first '
      'tool is read before the second, which is then not executed', () async {
    final provider = ScriptedProvider([
      scriptedReply('', calls: calls(2)),
      scriptedReply('after steer'),
    ]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()],
        wire: (loop) {
      loop.registerExecutor('bash', (_) async {
        File(file).writeAsStringSync('steer: Stop editing; summarize instead.\n');
        return ToolResult('exit code: 0');
      });
      loop.registerExecutor('edit', (_) async => ToolResult('edited'));
    });

    await loop.runTurn(const Input('go', id: 'i1'));

    expect(results(loop).map((r) => r.content), [
      'exit code: 0',
      'not executed: new user input received',
    ]);
    expect(lastUserText(provider.requests.last), 'Stop editing; summarize instead.');
  });

  test('stop while a tool runs: the tool finishes, the turn ends at the '
      'boundary with the reason, attributed and logged; no further request',
      () async {
    final provider = ScriptedProvider([
      scriptedReply('', calls: [calls(1).first]),
      scriptedReply('never requested'),
    ]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()],
        wire: (loop) => loop.registerExecutor('bash', (_) async {
      File(file).writeAsStringSync('stop: enough for today\n');
      return ToolResult('exit code: 0');
    }));

    final outcome = await loop.runTurn(const Input('go', id: 'i1'));

    expect(results(loop).single.content, 'exit code: 0', reason: 'finished');
    expect(outcome.stopReason, StopReason.cancelled);
    expect(outcome.detail, 'enough for today');
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.detail, 'enough for today');
    expect(ended.stop, {
      'plugin_id': 'tina/steering',
      'code': 'steering',
      'detail': 'enough for today',
    });
    expect(provider.callCount, 1, reason: 'no request after the stop');
    expect(File(file).existsSync(), isFalse);
  });

  test('while an approval is waited on the file is left alone; the steer '
      'applies at the boundary after the wait resolves', () async {
    final release = Completer<void>();
    final provider = ScriptedProvider([
      scriptedReply('', calls: [calls(1).first]),
      scriptedReply('steered'),
    ]);
    final loop = loopWith(
        provider,
        [SteeringPlugin(file: file), _ApprovalWait(release), const _Tools()],
        wire: (loop) =>
            loop.registerExecutor('bash', (_) async => ToolResult('exit code: 0')));

    final running = loop.runTurn(const Input('go', id: 'i1'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    File(file).writeAsStringSync('steer: Deny that and use read-only instead.\n');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(File(file).existsSync(), isTrue,
        reason: 'a wait is not a boundary; nothing is read mid-wait');
    release.complete();
    await running;

    expect(results(loop).single.content, 'exit code: 0');
    expect(provider.requests, hasLength(2), reason: 'the tool request, then the steered turn');
    expect(lastUserText(provider.requests.last),
        'Deny that and use read-only instead.');
    expect(File(file).existsSync(), isFalse);
  });

  test('a stop at a tool boundary prevents the approval wait for that '
      'call entirely', () async {
    final release = Completer<void>();
    final provider = ScriptedProvider([
      scriptedReply('', calls: [calls(1).first]),
      scriptedReply('never'),
    ]);
    // Written when the first request goes out — past the turn's start
    // and model-call boundaries — so the call's guard is the boundary
    // that reads it, and the phase ends before the approval wait parks.
    final writer = _WritesOnFirstRequest(
        provider, () => File(file).writeAsStringSync('stop: hold everything\n'));
    final loop = loopWith(
        writer,
        [SteeringPlugin(file: file), _ApprovalWait(release), const _Tools()]);
    final outcome = await loop.runTurn(const Input('go', id: 'i1'));

    expect(outcome.detail, 'hold everything');
    expect(results(loop).single.content, startsWith('cancelled:'));
    expect(provider.callCount, 1);
    expect(release.isCompleted, isFalse, reason: 'the guard was never reached');
  });

  test('stop and steer in one file: the stop wins, the steer is kept for '
      'the next turn', () async {
    final provider = ScriptedProvider([scriptedReply('a'), scriptedReply('b')]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()]);
    File(file).writeAsStringSync('steer: then write the report\nstop: pause now\n');
    final outcome = await loop.runTurn(const Input('go', id: 'i1'));
    expect(outcome.detail, 'pause now');
    expect(File(file).readAsStringSync(), 'steer: then write the report');

    await loop.runTurn(const Input('resume', id: 'i2'));
    expect(lastUserText(provider.requests.last),
        'then write the report\n\nresume');
    expect(File(file).existsSync(), isFalse);
  });

  test('crash-mid-steer: a steer written but never read survives to the '
      'next process\'s first turn', () async {
    File(file).writeAsStringSync('steer: Pick up at step 3.\n');
    // The run that was meant to read it dies before any boundary.
    AgentLoop(
        provider: ScriptedProvider([]),
        plugins: [SteeringPlugin(file: file), const _Tools()]);
    expect(File(file).existsSync(), isTrue);

    // The next process, resumed on the same store path.
    final provider = ScriptedProvider([scriptedReply('ok')]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()]);
    await loop.runTurn(const Input('Continue working toward the current goal.', id: 'i2'));
    expect(lastUserText(provider.requests.single),
        'Pick up at step 3.\n\nContinue working toward the current goal.');
  });

  test('nothing written: the plugin is invisible — no entries, same request',
      () async {
    final provider = ScriptedProvider([scriptedReply('ok')]);
    final loop = loopWith(provider, [SteeringPlugin(file: file), const _Tools()]);
    await loop.runTurn(const Input('go', id: 'i1'));
    expect(loop.log.whereType<InputRewrittenEntry>(), isEmpty);
    expect(lastUserText(provider.requests.single), 'go');
  });
}
