/// The turn policy at the assembly: on by default, its three settings in
/// the catalog, and the real composition — settings read at the turn's
/// start, the plugin mounted on the session's loop — ending a runaway
/// turn with the diagnostic, or standing aside when the budget is 0.
///
/// Run: dart test
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/session.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_settings/tina_settings.dart';
import 'package:tina_turn_policy/tina_turn_policy.dart';

final class Echo extends AgentPlugin {
  @override
  String get id => 'test/echo';
  @override
  List<ToolSchema> get tools => const [
        ToolSchema(name: 'echo', description: 'echo', inputSchema: {})
      ];
}

/// [looping] echo rounds, then a final text reply.
ScriptedProvider looper(int looping) => ScriptedProvider([
      for (var i = 0; i < looping; i++)
        scriptedReply('',
            calls: [ToolUseBlock(id: 'c$i', name: 'echo', input: {})]),
      scriptedReply('done'),
    ]);

void main() {
  late Directory root;
  late File config;

  setUp(() {
    root = Directory.systemTemp.createTempSync('tina-turn-policy-');
    config = File('${root.path}/config')
      ..writeAsStringSync('[default]\n'
          'provider = "glm"\n'
          'model = "glm-5.3"\n');
  });
  tearDown(() => root.deleteSync(recursive: true));

  SessionAssembly open(ScriptedProvider provider, {List<String>? plugins}) =>
      SessionAssembly.start(
        providerFactory: (_) => provider,
        options: AssemblyOptions(
          configPath: config.path,
          workingDirectory: root.path,
          plugins: plugins,
        ),
      );

  test('on by default; the catalog carries the three settings; the '
      'assembled session carries the plugin', () {
    expect(defaultPluginIds, contains('tina/turn-policy'));
    final app = open(ScriptedProvider([]));
    addTearDown(app.close);
    for (final setting in [
      turnPolicyBudgetSetting,
      turnPolicySecondNudgeSetting,
      turnPolicyAggressiveSetting,
    ]) {
      expect(app.settings.catalog[setting.id], same(setting));
    }
    expect(app.host.plugins.whereType<TurnPolicyPlugin>(), hasLength(1));
    // No written value: the default budget, from the built-in defaults.
    final read = app.settings.read(turnPolicyBudgetSetting);
    expect(read.source, isNull);
    expect(read.value, defaultTurnPolicyBudgetCalls);
  });

  test('a session budget reaches the real plugin: a tool-looping turn ends '
      'with the turn policy diagnostic, the notice went out first', () async {
    final provider = looper(8);
    final app = open(provider);
    addTearDown(app.close);
    app.settings.set(turnPolicyBudgetSetting, 2, SettingScope.session);
    final loop = app.host.session.loop;
    final echo = Echo();
    loop.addPlugin(echo);
    loop.mountPlugin(echo);
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));

    final outcome = await app.host.send('go');
    expect(endedByTurnPolicy(outcome), isTrue);
    expect(outcome.detail, startsWith('ended by turn policy: the turn made '
        '6 model calls over'));
    expect(outcome.detail, contains('budget 2, ceiling 6'));
    expect(provider.callCount, 6);
    // The notice: request 3 (two calls made), after that round's tool
    // result, and nowhere else.
    final notices = provider.requests
        .where((r) => r.messages.any((m) =>
            m.isSynthetic &&
            m.content.whereType<TextBlock>().any(
                (b) => b.text.contains('The turn has run 2 model calls'))))
        .toList();
    expect(notices, hasLength(1));
    expect(notices.single, same(provider.requests[2]));
    // The log: the turn ended as an error with the stop attributed to
    // the plugin and marked as its failure — what the status view and
    // the event stream read.
    final ended = loop.log.whereType<TurnEndedEntry>().single;
    expect(ended.reason, TurnStopReason.error);
    expect(ended.stop!['plugin_id'], 'tina/turn-policy');
    expect(ended.stop!['code'], 'turn_policy');
    expect(ended.stop!['failure'], isTrue);
    expect(ended.detail, startsWith('ended by turn policy'));
  });

  test('a written 0 turns the policy off: the same turn runs to its end',
      () async {
    final provider = looper(8);
    final app = open(provider);
    addTearDown(app.close);
    app.settings.set(turnPolicyBudgetSetting, 0, SettingScope.session);
    final loop = app.host.session.loop;
    final echo = Echo();
    loop.addPlugin(echo);
    loop.mountPlugin(echo);
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));
    final outcome = await app.host.send('go');
    expect(outcome.stopReason, StopReason.complete);
    expect(provider.callCount, 9);
    expect(loop.log.whereType<TurnEndedEntry>().single.stop, isNull);
  });

  test('an explicit enabled list must name it, like every default plugin',
      () async {
    final provider = looper(8);
    final app = open(provider, plugins: ['tina/turn-policy']);
    addTearDown(app.close);
    app.settings.set(turnPolicyBudgetSetting, 1, SettingScope.session);
    app.settings.set(turnPolicyAggressiveSetting, true, SettingScope.session);
    final loop = app.host.session.loop;
    final echo = Echo();
    loop.addPlugin(echo);
    loop.mountPlugin(echo);
    loop.registerExecutor('echo', (_) async => const ToolResult('ok'));
    final outcome = await app.host.send('go');
    expect(endedByTurnPolicy(outcome), isTrue);
    expect(provider.callCount, 1);
    expect(outcome.detail, contains('no notice was sent (aggressive)'));
  });
}
