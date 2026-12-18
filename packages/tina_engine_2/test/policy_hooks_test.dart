import 'dart:async';
import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

class Hook extends AgentPlugin {
  Hook(this.id, {this.input, this.before, this.guard, this.end});
  @override
  final String id;
  final FutureOr<void> Function(TurnContext)? input, before, guard, end;
  @override
  FutureOr<void> onInput(TurnContext c) => input?.call(c);
  @override
  FutureOr<void> beforeModelCall(TurnContext c) => before?.call(c);
  @override
  FutureOr<void> beforeToolCall(TurnContext c) => guard?.call(c);
  @override
  FutureOr<void> onTurnEnd(TurnContext c) => end?.call(c);
  @override
  List<ToolSchema> get tools => id == 'test/a'
      ? [const ToolSchema(name: 'echo', description: '', inputSchema: {})]
      : [];
}

void main() {
  test('stop attribution comes from invoking plugin and survives JSON replay',
      () async {
    final provider = ScriptedProvider([]);
    final loop = AgentLoop(provider: provider, plugins: [
      Hook('test/a', before: (c) {
        c.requestStop('quota', detail: 'done for now');
      })
    ]);
    final outcome = await loop.runTurn(const Input('go', id: 'one'));
    expect(provider.callCount, 0);
    expect(outcome.stopReason, StopReason.cancelled);
    expect(outcome.detail, 'done for now');
    expect(outcome.stopRequest!.pluginId, 'test/a');
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    final decoded = SessionEntry.fromJson(ended.toJson()) as TurnEndedEntry;
    expect(decoded, ended);
    expect(decoded.stop,
        {'plugin_id': 'test/a', 'code': 'quota', 'detail': 'done for now'});
    final legacy = Map<String, dynamic>.from(ended.toJson())..remove('stop');
    expect((SessionEntry.fromJson(legacy) as TurnEndedEntry).stop, isNull);
  });

  test(
      'a stop marked as the turn\'s failure ends the turn as an error, '
      'attributed, recorded and replayed', () async {
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(id: 'a', name: 'echo', input: {}),
      ]),
      scriptedReply('never sent'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [
      Hook('test/a', before: (c) {
        if (provider.callCount == 1) {
          c.requestStop('ceiling', detail: 'ran 60 calls', failure: true);
        }
      })
    ]);
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));
    final outcome = await loop.runTurn(const Input('go', id: 'one'));
    // The first request went out and its tool paired; the boundary after
    // it stopped the turn before the second request was built.
    expect(provider.callCount, 1);
    expect(outcome.messages.expand((m) => m.content).whereType<ToolResultBlock>(),
        hasLength(1));
    expect(outcome.stopReason, StopReason.error,
        reason: 'a failure, not a cancellation: the status view and the '
            'event stream key the loud-failure shape on the reason');
    expect(outcome.detail, 'ran 60 calls');
    expect(outcome.stopRequest!.pluginId, 'test/a');
    expect(outcome.stopRequest!.failure, isTrue);
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.reason, TurnStopReason.error);
    expect(ended.detail, 'ran 60 calls');
    expect(ended.stop, {
      'plugin_id': 'test/a',
      'code': 'ceiling',
      'detail': 'ran 60 calls',
      'failure': true,
    });
    final decoded = SessionEntry.fromJson(ended.toJson()) as TurnEndedEntry;
    expect(decoded.stop!['failure'], isTrue);
    // A stop recorded before the flag reads as a plain stop.
    final legacy = Map<String, dynamic>.from(ended.stop!)..remove('failure');
    expect(StopRequest.fromJson(legacy)!.failure, isFalse);
  });

  test('async guard failure prevents the entire tool batch', () async {
    var executed = 0;
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('', calls: [
            for (final id in ['a', 'b'])
              ToolUseBlock(id: id, name: 'echo', input: {})
          ]),
          scriptedReply('done')
        ]),
        plugins: [
          Hook('test/a', guard: (_) async {
            await Future<void>.delayed(Duration.zero);
            throw StateError('private payload');
          })
        ]);
    loop.registerExecutor('echo', (_) async {
      executed++;
      return const ToolResult('ok');
    });
    final outcome = await loop.runTurn(const Input('go', id: 'one'));
    expect(executed, 0);
    final results =
        outcome.messages.expand((m) => m.content).whereType<ToolResultBlock>();
    expect(results.map((r) => r.toolUseId), ['a', 'b']);
    expect(results.every((r) => r.isError), isTrue);
    expect(results.map((r) => r.content).join(),
        isNot(contains('private payload')));
  });

  test(
      'cancellation interrupts a pending guard, closes batch, observes late error',
      () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    var executed = 0;
    var cleanedUp = false;
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('', calls: [
            for (final id in ['a', 'b'])
              ToolUseBlock(id: id, name: 'echo', input: {})
          ])
        ]),
        plugins: [
          Hook('test/a', guard: (_) async {
            entered.complete();
            await release.future;
            throw StateError('late');
          }, end: (_) async {
            await Future<void>.delayed(Duration.zero);
            cleanedUp = true;
          })
        ]);
    loop.registerExecutor('echo', (_) async {
      executed++;
      return const ToolResult('ok');
    });
    final turn = loop.runTurn(const Input('go', id: 'one'));
    await entered.future;
    loop.cancel('escape');
    final outcome = await turn.timeout(const Duration(seconds: 2));
    expect(outcome.stopReason, StopReason.cancelled);
    expect(executed, 0);
    expect(cleanedUp, isTrue);
    expect(
        outcome.messages.expand((m) => m.content).whereType<ToolResultBlock>(),
        hasLength(2));
    release.complete();
    await Future<void>.delayed(Duration.zero);
  });

  test('stop in guard blocks executor and remaining calls with paired results',
      () async {
    var executed = 0;
    final loop = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('', calls: [
            for (final id in ['a', 'b'])
              ToolUseBlock(id: id, name: 'echo', input: {})
          ])
        ]),
        plugins: [Hook('test/a', guard: (c) => c.requestStop('blocked'))]);
    loop.registerExecutor('echo', (_) async {
      executed++;
      return const ToolResult('ok');
    });
    final outcome = await loop.runTurn(const Input('go', id: 'one'));
    expect(executed, 0);
    expect(outcome.stopRequest!.code, 'blocked');
    expect(
        outcome.messages.expand((m) => m.content).whereType<ToolResultBlock>(),
        hasLength(2));
  });
}
