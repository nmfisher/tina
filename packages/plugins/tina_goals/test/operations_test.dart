import 'dart:async';
import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_goals/tina_goals.dart';
import 'package:tina_host/tina_host.dart';

final class _Provider extends LlmProvider {
  _Provider() : super('controlled');
  final calls = <StreamController<StreamEvent>>[];
  final cancelled = <int>[];
  Future<void> Function(int)? cleanup;
  bool closed = false;
  @override
  Stream<StreamEvent> send(
      {required String system,
      required List<Message> messages,
      required List<ToolSchema> tools}) {
    final index = calls.length;
    final call = StreamController<StreamEvent>(onCancel: () {
      cancelled.add(index);
      return cleanup?.call(index);
    });
    calls.add(call);
    return call.stream;
  }

  void answer(String text) {
    calls.last.add(
        MessageComplete(content: [TextBlock(text)], stopReason: 'end_turn'));
    unawaited(calls.last.close());
  }

  /// Ends the current turn the way a dead provider does: one error event.
  void fail() {
    calls.last.add(const StreamError('provider down', statusCode: 503));
    unawaited(calls.last.close());
  }

  @override
  void close() {
    closed = true;
    for (final call in calls) unawaited(call.close());
  }
}

Future<void> _until(bool Function() ready) async {
  final end = DateTime.now().add(const Duration(seconds: 3));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) fail('condition not reached');
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late _Provider provider;
  late GoalsPlugin goals;
  late Host host;
  late SessionConnection client;
  setUp(() {
    provider = _Provider();
    goals = GoalsPlugin();
    host = Host.start(HostConfig(
        workingDirectory: '.',
        providerFactory: (_) => provider,
        plugins: [goals],
        operationsFor: (_) => goalsOperations));
    client = host.connect();
  });
  tearDown(() async {
    client.close();
    await host.shutdown();
  });

  SessionRequest run(String key) => client.submitOperation('tina/goals', 'run',
      arguments: {'text': 'finish'}, id: client.requestWindow.id(key));

  test(
      'goal stays busy while judging and detached execution continues to success',
      () async {
    final observer = host.connect(role: SessionRole.observer);
    addTearDown(observer.close);
    final request = run('goal');
    await _until(() => provider.calls.length == 1);
    provider.answer('first reply');
    await _until(() => provider.calls.length == 2 && !observer.status.running);
    final snapshot = observer.attach().initial;
    expect(snapshot.status.busy, isTrue);
    expect(snapshot.status.acceptsInput, isFalse);
    expect(snapshot.activeWork.single.kind, 'operation');
    expect(snapshot.activeWork.single.id, request.snapshot.workId);
    expect(observer.output(request.snapshot.id).entries.single.text,
        'first reply');
    client.close();
    provider.answer('VERDICT: no — one more step');
    await _until(() => provider.calls.length == 3);
    provider.answer('second reply');
    await _until(() => provider.calls.length == 4);
    provider.answer('VERDICT: yes — finished');
    final done = await request.completed;
    expect(done.state, SessionRequestState.completed);
    expect(done.result!.stopReason, StopReason.complete);
    expect(done.result!.reason, isNull);
    expect(done.result!.detail, '');
    expect(goals.goal!.verdict, GoalVerdict.achieved);
    expect(observer.status.busy, isFalse);
    expect(observer.output(request.snapshot.id).entries.map((e) => e.text),
        ['first reply', 'second reply']);
  });

  for (final phase in ['turn', 'judge']) {
    for (final shutdown in [false, true]) {
      test(
          '${shutdown ? 'shutdown' : 'cancel'} during $phase stops provider and prevents continuation',
          () async {
        final request = run('cancel-$phase');
        await _until(() => provider.calls.length == 1);
        if (phase == 'judge') {
          provider.answer('work');
          await _until(
              () => provider.calls.length == 2 && !client.status.running);
        }
        final currentCall = provider.calls.length - 1;
        if (shutdown) {
          await host.shutdown().timeout(const Duration(seconds: 3));
        } else {
          expect(client.cancel([request.snapshot.workId!]), isTrue);
        }
        final stopped =
            await request.completed.timeout(const Duration(seconds: 3));
        expect(stopped.state, SessionRequestState.cancelled);
        expect(stopped.result?.reason, isNull);
        expect(provider.cancelled, contains(currentCall));
        expect(provider.calls.length, currentCall + 1);
        expect(goals.goal!.verdict, GoalVerdict.none);
        expect(provider.closed, shutdown);
      });
    }
  }

  test('a cancelled judge cannot record a late verdict for identical goal text',
      () async {
    await host.shutdown();
    final judging = Completer<void>(), release = Completer<void>();
    goals = GoalsPlugin(judge: (
        {required provider,
        required goalText,
        required digest,
        required cancel}) async {
      judging.complete();
      await cancel.whenCancelled;
      await release.future;
      return (verdict: GoalVerdict.achieved, evidence: 'late');
    });
    provider = _Provider();
    host = Host.start(HostConfig(
        workingDirectory: '.',
        providerFactory: (_) => provider,
        plugins: [goals],
        operationsFor: (_) => goalsOperations));
    client.close();
    client = host.connect();
    final request = run('late');
    await _until(() => provider.calls.length == 1);
    provider.answer('work');
    await judging.future;
    client.cancel([request.snapshot.workId!]);
    expect(request.snapshot.terminal, isFalse); // cancellation still drains
    release.complete();
    expect((await request.completed).state, SessionRequestState.cancelled);
    expect(goals.goal!.verdict, GoalVerdict.none);
    expect(provider.calls, hasLength(1));
  });

  test('runtime validates goal arguments independently of CLI parsing',
      () async {
    for (final args in [
      {'text': ''},
      {'text': 'x' * 501},
      {'text': 'work', 'max_turns': 0},
      {'text': 'work', 'max_turns': '2'},
      {'text': 'work', 'unknown': true},
    ]) {
      final request = client.submitOperation('tina/goals', 'run',
          arguments: args,
          id: client.requestWindow.id('invalid-${args.hashCode}'));
      final done = await request.completed;
      expect(done.state, SessionRequestState.failed);
      // Typed, not thrown: a caller can tell a bad goal from a crash.
      expect(done.result!.reason, 'goal/invalid');
      expect(done.result!.detail, 'Invalid goal or turn bound.');
      expect(goalExitCodes[done.result!.reason], 65);
    }
    expect(provider.calls, isEmpty);
  });

  test('cancellation wins over a queued judge response', () async {
    await host.shutdown();
    final entered = Completer<void>();
    final verdict = Completer<({GoalVerdict verdict, String evidence})?>();
    goals = GoalsPlugin(judge: (
        {required provider,
        required goalText,
        required digest,
        required cancel}) {
      entered.complete();
      return verdict.future;
    });
    provider = _Provider();
    host = Host.start(HostConfig(
        workingDirectory: '.',
        providerFactory: (_) => provider,
        plugins: [goals],
        operationsFor: (_) => goalsOperations));
    client.close();
    client = host.connect();
    final request = run('queued-verdict');
    await _until(() => provider.calls.length == 1);
    provider.answer('work');
    await entered.future;
    verdict.complete((verdict: GoalVerdict.achieved, evidence: 'done'));
    client.cancel([request.snapshot.workId!]);
    expect((await request.completed).state, SessionRequestState.cancelled);
    expect(goals.goal!.verdict, GoalVerdict.none);
  });

  test('cancellation at turn completion does not wait for transport cleanup',
      () async {
    final cleaning = Completer<void>(), release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    provider.cleanup = (index) async {
      if (index != 1) return;
      cleaning.complete();
      await release.future;
    };
    final request = run('boundary');
    host.session.loop.subscribe((entry, event) {
      if (entry is TurnEndedEntry && event == LogEvent.appended) {
        client.cancel([request.snapshot.workId!]);
      }
    });
    await _until(() => provider.calls.length == 1);
    provider.answer('work');
    await cleaning.future.timeout(const Duration(seconds: 3));
    expect((await request.completed.timeout(const Duration(seconds: 3))).state,
        SessionRequestState.cancelled);
    expect(client.status.busy, isFalse);
    expect(provider.calls[1].hasListener, isFalse);
    expect(release.isCompleted, isFalse);
    expect(goals.goal!.verdict, GoalVerdict.none);
    // Provider cleanup may finish later, but no longer owns a session turn or
    // a callback that could publish a late verdict.
    provider.answer('VERDICT: yes — late response');
    await host.shutdown().timeout(const Duration(seconds: 3));
    expect(provider.closed, isTrue);
    expect(goals.goal!.verdict, GoalVerdict.none);
    release.complete();
  });

  /// One run against the scripted provider: [turn] is the model's reply,
  /// [verdict] the judge's. Completes only for runs that end after one turn.
  Future<SessionRequestSnapshot> runScripted(String key,
      {String turn = 'work', String? verdict}) async {
    final request = run(key);
    await _until(() => provider.calls.length == 1);
    provider.answer(turn);
    if (verdict != null) {
      await _until(() => provider.calls.length == 2);
      provider.answer(verdict);
    }
    return await request.completed.timeout(const Duration(seconds: 3));
  }

  test('an unclear verdict is a genuine not-achieved, in the judge\'s words',
      () async {
    final done = await runScripted('unclear',
        verdict: 'VERDICT: unclear — the digest shows no test run');
    expect(done.state, SessionRequestState.failed);
    expect(done.result!.stopReason, StopReason.error);
    expect(done.result!.reason, 'goal/not-achieved');
    expect(done.result!.detail,
        allOf(contains('unclear'), contains('no test run')));
    expect(goalExitCodes[done.result!.reason], 70);
    expect(goals.goal!.verdict, GoalVerdict.uncertain);
  });

  test('an unparsable verdict is judge-failed, never "not achieved"',
      () async {
    final done =
        await runScripted('unparsable', verdict: 'sure, looks fine to me');
    expect(done.state, SessionRequestState.failed);
    expect(done.result!.reason, 'goal/judge-failed');
    expect(done.result!.detail, contains('nothing was judged'));
    expect(done.result!.detail, isNot(contains('not verified')));
    expect(goalExitCodes[done.result!.reason], 75);
    expect(goals.goal!.verdict, GoalVerdict.none);
  });

  test('a judge call that throws is judge-failed too', () async {
    await host.shutdown();
    goals = GoalsPlugin(judge: (
        {required provider,
        required goalText,
        required digest,
        required cancel}) async => throw StateError('quota exceeded'));
    provider = _Provider();
    host = Host.start(HostConfig(
        workingDirectory: '.',
        providerFactory: (_) => provider,
        plugins: [goals],
        operationsFor: (_) => goalsOperations));
    client.close();
    client = host.connect();
    final done = await runScripted('thrown');
    expect(done.result!.reason, 'goal/judge-failed');
    expect(goalExitCodes[done.result!.reason], 75);
  });

  test('a turn that dies mid-work is turn-failed and is never judged',
      () async {
    final request = run('dead-turn');
    await _until(() => provider.calls.length == 1);
    provider.fail();
    final done = await request.completed.timeout(const Duration(seconds: 3));
    expect(done.state, SessionRequestState.failed);
    expect(done.result!.reason, 'goal/turn-failed');
    expect(done.result!.detail,
        allOf(contains('stop reason error'), contains('not judged')));
    expect(goalExitCodes[done.result!.reason], 69);
    expect(provider.calls, hasLength(1));
    expect(goals.goal!.verdict, GoalVerdict.none);
  });

  test('the turn bound reached while in progress is max-turns, not a verdict',
      () async {
    final request = client.submitOperation('tina/goals', 'run',
        arguments: {'text': 'finish', 'max_turns': 2},
        id: client.requestWindow.id('bound'));
    for (var turn = 0; turn < 2; turn++) {
      await _until(() => provider.calls.length == 2 * turn + 1);
      provider.answer('work $turn');
      await _until(() => provider.calls.length == 2 * turn + 2);
      provider.answer('VERDICT: no — step $turn done');
    }
    final done = await request.completed.timeout(const Duration(seconds: 3));
    expect(done.state, SessionRequestState.failed);
    expect(done.result!.reason, 'goal/max-turns');
    expect(done.result!.detail,
        allOf(contains('turn bound (2)'), contains('step 1 done')));
    expect(goalExitCodes[done.result!.reason], 70);
    expect(goals.goal!.verdict, GoalVerdict.inProgress);
  });

  test('a turn that starts no judge is the run\'s cancellation, never a stale '
      'judgment', () async {
    // Run 1 ends with a judge that failed; its judgment stays in the field.
    final stale = await runScripted('stale', verdict: 'not a verdict');
    expect(stale.result!.reason, 'goal/judge-failed');
    // Run 2: the goal is cleared while the turn is in flight, so the
    // completed turn starts no judge. The previous run's failed judgment
    // must not be read as this turn's (review N1).
    final request = run('cleared-mid-turn');
    await _until(() => provider.calls.length == 3);
    host.session.loop
        .stateWriter('tina/goals')(const GoalChangedEntry(text: ''));
    provider.answer('work for nothing');
    final done = await request.completed.timeout(const Duration(seconds: 3));
    expect(done.state, SessionRequestState.cancelled);
    expect(done.result!.stopReason, StopReason.cancelled);
    expect(done.result!.reason, isNull);
    expect(provider.calls, hasLength(3), reason: 'no judge was called');
  });

  test('an empty turn gets one explicit "act now" continuation before any '
      'verdict is read; the turn after it is judged', () async {
    final request = run('empty-once');
    await _until(() => provider.calls.length == 1);
    provider.answer(''); // turn 1: no reply, no tool
    await _until(() => provider.calls.length == 2);
    // A verdict that would end the run as not-achieved — unread for an
    // empty turn, which gave the judge nothing to see.
    provider.answer('VERDICT: unclear — the turn shows no work');
    await _until(() => provider.calls.length == 3);
    provider.answer('ran the tests; they pass');
    await _until(() => provider.calls.length == 4);
    provider.answer('VERDICT: yes — the tests pass');
    final done = await request.completed.timeout(const Duration(seconds: 3));
    expect(done.state, SessionRequestState.completed);
    expect(goals.goal!.verdict, GoalVerdict.achieved);
    expect(
        host.session.loop.log
            .whereType<InputRecordedEntry>()
            .map((e) => e.text)
            .toList(),
        ['finish', emptyTurnContinuation],
        reason: 'the continuation is the next input, in the log like any '
            'other; not a side channel');
  });

  test('two empty turns in a row: the second is judged and the verdict '
      'decides; one continuation only', () async {
    final request = run('empty-twice');
    for (var i = 0; i < 2; i++) {
      await _until(() => provider.calls.length == 2 * i + 1);
      provider.answer('');
      await _until(() => provider.calls.length == 2 * i + 2);
      provider.answer(i == 0
          ? 'VERDICT: no — nothing was done'
          : 'VERDICT: unclear — still nothing');
    }
    final done = await request.completed.timeout(const Duration(seconds: 3));
    expect(done.state, SessionRequestState.failed);
    expect(done.result!.reason, 'goal/not-achieved');
    expect(provider.calls, hasLength(4), reason: 'no third turn');
    expect(
        host.session.loop.log
            .whereType<InputRecordedEntry>()
            .map((e) => e.text)
            .toList(),
        ['finish', emptyTurnContinuation]);
  });
}
