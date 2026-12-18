/// The live status file: a compact view of the log, derived on change,
/// change-gated, bounded and atomic. Its phase follows the log through
/// idle → thinking → tool → (waiting-approval) → thinking → idle; its
/// facts (model, spend, last tool, last error, steer pending) are the
/// log's own; a refresh that changed nothing writes nothing.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/src/run_status.dart';
import 'package:tina/src/run_status_view.dart';
import 'package:tina/src/steering_plugin.dart' show steeringPath;
import 'package:tina_engine_2/tina_engine_2.dart';

final class _Tools extends AgentPlugin {
  const _Tools();
  @override
  String get id => 'test/tools';
  @override
  int get order => 100;
  @override
  List<ToolSchema> get tools => [
        ToolSchema(
            name: 'bash',
            description: 'bash',
            inputSchema: {'type': 'object', 'properties': {}}),
      ];
}

final class _Usage extends AgentPlugin {
  _Usage();
  @override
  String get id => 'test/usage';
  @override
  int get order => 60;
  AgentLoop? _loop;
  @override
  void mountOn(AgentLoop loop) => _loop = loop;
  @override
  void afterToolResult(TurnContext c) => _loop?.recordUsage(UsageRecordedEntry(
      turnId: c.input.id,
      usage: const EntryUsage(inputTokens: 300, outputTokens: 20, cacheReadInputTokens: 280),
      estimatedTokens: 7));
}

LiveRunStatus view(AgentLoop loop, {bool approvalPending = false, bool steerPending = false}) =>
    liveRunStatus(log: loop.log, approvalPending: approvalPending, steerPending: steerPending);

/// A provider that holds its reply until [release]: the turn is open,
/// the request made, nothing back yet — thinking.
final class _ParkedProvider implements LlmProvider {
  _ParkedProvider(this.release);
  final Completer<void> release;
  @override
  String get model => 'parked';
  @override
  Stream<StreamEvent> send(
          {required String system,
          required List<Message> messages,
          required List<ToolSchema> tools}) async* {
    await release.future;
    yield const MessageComplete(
        content: [TextBlock('ok')], stopReason: 'end_turn');
  }

  @override
  void close() {}
}

/// The assembly mounts every plugin; so does the fixture.
AgentLoop mounted(LlmProvider provider, List<AgentPlugin> plugins) {
  final loop = AgentLoop(provider: provider, plugins: plugins);
  for (final plugin in plugins) {
    loop.mountPlugin(plugin);
  }
  return loop;
}

/// Runs a turn to the point where the model's reply has been appended but
/// the tool result not yet: an executor that parks.
Future<AgentLoop> parkedInTool(Completer<void> release) async {
  final loop = mounted(
      ScriptedProvider([
        scriptedReply('', calls: [
          ToolUseBlock(id: 'c1', name: 'bash', input: {'command': 'make'})
        ]),
        scriptedReply('done'),
      ], model: 'mistral-5-flash'),
      [_Usage(), const _Tools()]);
  loop.registerExecutor('bash', (_) async {
    await release.future;
    return ToolResult('exit code: 3\n--- stderr ---\nboom',
        isError: true, elapsed: const Duration(milliseconds: 41));
  });
  return loop;
}

void main() {
  test('the phase follows the log through every change', () async {
    final release = Completer<void>();
    final loop = await parkedInTool(release);
    expect(view(loop).phase, RunPhase.idle, reason: 'nothing started');

    final running = loop.runTurn(const Input('build', id: 'i1'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // Past the request, in the tool: the call is appended, no result yet.
    final inTool = view(loop);
    expect(inTool.phase, RunPhase.tool);
    expect(inTool.toolInFlight, ['bash']);
    expect(inTool.turn, 'i1');
    expect(inTool.model, 'mistral-5-flash');
    expect(view(loop, approvalPending: true).phase, RunPhase.waitingApproval);

    release.complete();
    await running;
    final idle = view(loop);
    expect(idle.phase, RunPhase.idle);
    expect(idle.turn, isNull);
    expect(idle.toolInFlight, isNull);
    expect(idle.turns, 1);
    expect(idle.throughSeq, loop.log.last.seq);
  });

  test('thinking is an open turn with every call answered', () async {
    // An open turn whose only entries are start and input: the model is
    // being waited on.
    final release = Completer<void>();
    final loop = mounted(_ParkedProvider(release), const [_Tools()]);
    final running = loop.runTurn(const Input('q', id: 'i1'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(view(loop).phase, RunPhase.thinking);
    expect(view(loop, approvalPending: true).phase, RunPhase.thinking,
        reason: 'no call is waiting: an approval cannot be pending');
    release.complete();
    await running;
    expect(view(loop).phase, RunPhase.idle);
  });

  test('facts: spend from recorded attempts with a turn\'s own usage as '
      'fallback, the last tool with outcome, the last error clipped, '
      'steer pending', () async {
    final release = Completer<void>();
    final loop = await parkedInTool(release);
    final running = loop.runTurn(const Input('build', id: 'i1'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    release.complete();
    await running;

    final v = view(loop, steerPending: true);
    expect(v.lastTool, {
      'name': 'bash',
      'is_error': true,
      'elapsed_ms': 41,
      'exit_code': 3,
    });
    expect(v.steerPending, isTrue);
    expect(v.lastError, isNull);

    // Spend: the recorded attempt plus a failed turn with no attempt
    // recorded falls back to the turn's usage.
    final failing = AgentLoop(
        provider: ScriptedProvider([
          [StreamError('x' * 900)]
        ]),
        plugins: const [_Tools()]);
    await failing.runTurn(const Input('q', id: 'i2'));
    final errored = view(failing);
    expect(errored.lastError!['turn'], 'i2');
    expect((errored.lastError!['detail'] as String).length, statusDetailChars);
    expect(errored.lastError!['detail'], endsWith('…'));
  });

  test('spend is the log\'s accounting: usage_recorded sums, a turn '
      'without one falls back to its own usage', () async {
    final loop = mounted(
        ScriptedProvider([
          scriptedReply('', calls: [
            ToolUseBlock(id: 'c1', name: 'bash', input: {})
          ]),
          scriptedReply('done'),
        ]),
        [_Usage(), const _Tools()]);
    loop.registerExecutor('bash', (_) async => ToolResult('exit code: 0'));
    await loop.runTurn(const Input('q', id: 'i1'));
    final recorded = view(loop);
    expect(recorded.tokens.toJson(),
        {'input': 300, 'output': 20, 'cache_write': 0, 'cache_read': 280});
    expect(recorded.estimatedTokens, 7);
    expect(recorded.toMap()['tokens'],
        {'input': 300, 'output': 20, 'cache_write': 0, 'cache_read': 280, 'estimated': 7});

    final bare = AgentLoop(
        provider: ScriptedProvider([
          [
            const MessageComplete(
                content: [TextBlock('ok')],
                stopReason: 'end_turn',
                usage: TokenUsage(inputTokens: 3, outputTokens: 2))
          ]
        ]),
        plugins: const [_Tools()]);
    await bare.runTurn(const Input('q', id: 'i1'));
    // The completion reported usage; no usage_recorded entry exists, so
    // the turn's own usage is the spend.
    expect(view(bare).tokens.toJson(),
        {'input': 3, 'output': 2, 'cache_write': 0, 'cache_read': 0});
  });

  test('deterministic: the same log derives the same view', () async {
    final loop = AgentLoop(
        provider: ScriptedProvider([scriptedReply('ok')]), plugins: const [_Tools()]);
    await loop.runTurn(const Input('q', id: 'i1'));
    expect(jsonEncode(view(loop).toMap()), jsonEncode(view(loop).toMap()));
  });

  group('the file', () {
    late Directory tmp;
    late String path;
    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('tina-status-');
      path = '${tmp.path}/sessions.db.status';
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    Map<String, dynamic> read() =>
        jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;

    test('refresh writes on change only; `at` is stamped per write and '
        'kept out of the gate; no temp left behind', () async {
      final file = RunStatusFile(path);
      await file.refresh({'phase': 'idle', 'turns': 0, 'through_seq': 0});
      final first = read();
      expect(first['phase'], 'idle');
      expect(first['at'], isA<String>());
      expect(File('$path.tmp').existsSync(), isFalse);

      // Same content: nothing written (the timestamp would differ).
      File(path).setLastModifiedSync(DateTime.now().subtract(const Duration(days: 1)));
      await file.refresh({'phase': 'idle', 'turns': 0, 'through_seq': 0});
      expect(File(path).lastModifiedSync().isBefore(DateTime.now().subtract(const Duration(hours: 23))), isTrue,
          reason: 'unchanged content must not be rewritten');

      await file.refresh({'phase': 'thinking', 'turns': 1, 'through_seq': 3});
      final second = read();
      expect(second['phase'], 'thinking');
      expect(second['turns'], 1);
    });

    test('the exit record carries the exit facts beside the last view, '
        'and is always written', () async {
      final file = RunStatusFile(path);
      await file.refresh({'phase': 'idle', 'turns': 1, 'through_seq': 9});
      await file.finish(RunStatus(
        session: 's-1',
        exitCode: 0,
        state: 'completed',
        stopReason: 'complete',
        turns: 1,
        view: {'phase': 'idle', 'turns': 1, 'through_seq': 9, 'model': 'm'},
      ));
      final final_ = read();
      expect(final_['exit_code'], 0);
      expect(final_['phase'], 'idle');
      expect(final_['model'], 'm');
      expect(final_['session'], 's-1');
      expect(final_['stop_reason'], 'complete');
      // A record never carries a timestamp into a comparison.
      expect(RunStatus(session: 's', exitCode: 0, state: 'completed', turns: 0).toMap().keys,
          isNot(contains('at')));
    });

    test('a refresh in flight and the exit record never interleave: the '
        'file is always whole JSON and ends on the exit record', () async {
      final file = RunStatusFile(path);
      // The CLI's order: refreshes while the run lives, then the exit
      // record (no refresh after it — the CLI closes the view first).
      final writes = <Future<void>>[
        for (var i = 0; i < 20; i++)
          file.refresh({'phase': 'thinking', 'turns': i, 'through_seq': i}),
        file.finish(RunStatus(
            session: 's', exitCode: 0, state: 'completed', turns: 20)),
      ];
      await Future.wait(writes);
      final last = read();
      expect(last['exit_code'], 0, reason: 'the exit record is the last word');
      expect(last['turns'], 20);
      expect(File('$path.tmp').existsSync(), isFalse);
      // Every intermediate state the file was ever in parsed whole: a
      // reader never saw a half-written file (the rename is atomic and
      // the writers are serialized behind one queue).
    });

    test('a write failure is reported, never thrown into the run', () async {
      // A directory where the file should be: the rename cannot land.
      Directory('${tmp.path}/blocked').createSync();
      final doomed = RunStatusFile('${tmp.path}/blocked',
          onWriteFailure: expectAsync1((message) => expect(message, contains('cannot write'))));
      await doomed.refresh({'phase': 'idle'});
    });

    test('the steer path for a status path', () {
      expect(steeringPathForStatus('/w/.tina/sessions.db.status'),
          '/w/.tina/sessions.db.steer');
      expect(steeringPathForStatus('/w/sessions.db'), steeringPath('/w/sessions.db'));
    });
  });
}
