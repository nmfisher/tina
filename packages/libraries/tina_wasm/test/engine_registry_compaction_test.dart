/// The wasm engine mounts `tina/auto-compact` (#131's pre-ceiling
/// behavior, which native had and wasm lacked): the registry's definition
/// — built here from the portable file the registry imports, with a
/// `SessionPluginContext` whose window seam the wasm roots populate
/// through the same `SessionAssembly.start` — carries the two native
/// settings, and a request that projects past the window is compacted at
/// the model-call boundary and goes out compacted. Every wasm session
/// also mounts `tina/dynamic-context`, whose projection owns the request's view:
/// the first overflow is served through it (a working-context snapshot,
/// no CompactedEntry, the request rebuilt from the projection), and the
/// plugin then stands down for the session instead of asking for a
/// second summary the projection would refuse.
///
/// The registry file itself reaches `dart:_wasm` and loads under
/// dart2wasm only (that is what the `wasm-runtime` tag marks), so the
/// composition is pinned here by reading the three files that must name
/// the definition; the wasm build validates the baseline against the
/// registry at boot.
///
/// Run: dart test
library;

import 'dart:io';

import 'package:tina/src/session_context.dart';
import 'package:tina_compaction/tina_compaction.dart';
import 'package:tina_dynamic_context/tina_dynamic_context.dart'
    show
        ContextPlugin,
        defaultContextBudgetTokens,
        defaultContextResponseReserveTokens;
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart' show ProviderFactory;
import 'package:tina_session_controls/tina_session_controls.dart'
    show ModelCatalog;
import 'package:test/test.dart';
import 'package:tina_wasm/src/compaction_definition.dart';

final class _Terminal implements Terminal {
  final lines = <String>[];
  @override
  void writeln([String? line]) => lines.add(line ?? '');
  @override
  Future<String> ask(String prompt) => Future<String>.value('');
}

final class _NoTools extends AgentPlugin {
  const _NoTools();
  @override
  String get id => 'test/no-tools';
}

/// Seven earlier exchanges of ~10000 estimated tokens each, as a real
/// loop writes them (the compaction suite's fat history).
Future<List<SessionEntry>> fatHistory() async {
  final provider = ScriptedProvider([
    for (var i = 0; i < 7; i++) scriptedReply('answer $i ${'a' * 20000}')
  ]);
  final loop = AgentLoop(provider: provider, plugins: const []);
  for (var i = 0; i < 7; i++) {
    await loop.runTurn(Input('question $i ${'q' * 20000}', id: 'old-$i'));
  }
  return loop.log;
}

const window = 60000;

int chars(List<Message> messages) => messages.fold(
    0,
    (n, m) =>
        n + m.content.whereType<TextBlock>().fold(0, (k, b) => k + b.text.length));

String textOf(List<Message> messages) => messages
    .expand((m) => m.content.whereType<TextBlock>())
    .map((b) => b.text)
    .join();

void main() {
  late _Terminal terminal;
  setUp(() => terminal = _Terminal());

  SessionPluginContext context(ProviderFactory providerFactory) =>
      SessionPluginContext(
        workingDirectory: '.',
        terminal: terminal,
        tools: const _NoTools(),
        providerFactory: providerFactory,
        model: 'scripted',
        currentModel: () => 'scripted',
        switchModel: (_) {},
        modelCatalog: () => const ModelCatalog(),
        configPath: 'config',
        currentContextWindow: () => window,
      );

  CompactionPlugin build(SessionPluginContext c) =>
      wasmCompactionDefinition().build(c, []) as CompactionPlugin;

  test('the definition carries the native settings, live, with the '
      'plugin order contract', () {
    final definition = wasmCompactionDefinition();
    expect(definition.id, 'tina/auto-compact');
    expect(definition.settings,
        [compactionThresholdSetting, compactionOverflowSetting]);
    expect(definition.live, isTrue);
    final plugin = build(context((_) => ScriptedProvider([])));
    expect(plugin.order, lessThan(800),
        reason: 'before the context projection, by the order contract');
  });

  test('the registry and both wasm baselines name it', () {
    final registry = File('lib/src/engine_registry.dart').readAsStringSync();
    expect(registry, contains('wasmCompactionDefinition(),'));
    for (final root in ['bin/engine.dart', 'bin/tui.dart']) {
      final source = File(root).readAsStringSync();
      expect(source, contains("'tina/auto-compact'"),
          reason: '$root must mount it, as the native default set does');
    }
  });

  test('built with the window seam, a request past the window is compacted '
      'at the boundary and goes out compacted', () async {
    final provider = ScriptedProvider([
      scriptedReply('SUMMARY: the earlier work'),
      scriptedReply('done'),
      scriptedReply('done again'),
    ]);
    final plugin = build(context((_) => provider));
    final loop = AgentLoop(
        provider: provider, plugins: [plugin], seedLog: await fatHistory());
    loop.mountPlugin(plugin);

    await loop.runTurn(const Input('continue', id: 'now'));
    expect(provider.callCount, 2, reason: 'the summary request, then the real one');
    expect(textOf(provider.requests.first.messages),
        contains('Summarize the conversation above'));
    final sent = provider.requests.last.messages;
    expect(chars(sent), lessThan(130000), reason: 'compacted: ${chars(sent)}');
    expect(textOf(sent), contains('SUMMARY: the earlier work'));
    expect(textOf(sent), contains('question 6'));
    final compacted = loop.log.whereType<CompactedEntry>().single;
    expect(compacted.replacedFrom, 0);
    expect(compacted.replacedTo, 7, reason: 'the oldest four exchanges');
    expect(loop.log.whereType<TurnEndedEntry>().last.reason,
        TurnStopReason.complete);
    // Without a projection owner nothing stands down: the second turn
    // runs as before and the record shows no failure.
    await loop.runTurn(const Input('more', id: 'again'));
    expect(provider.callCount, 3);
    expect(loop.hookFailures, isEmpty);
  });

  test('with tina/dynamic-context mounted (every wasm session), the first overflow '
      'is served through its projection; the plugin then stands down', () async {
    final provider = ScriptedProvider([
      scriptedReply('SUMMARY: the earlier work'),
      scriptedReply('done'),
      scriptedReply('done again'),
    ]);
    final compaction = build(context((_) => provider));
    final contextPlugin = ContextPlugin(
      readBudgetTokens: () => defaultContextBudgetTokens,
      readResponseReserveTokens: () => defaultContextResponseReserveTokens,
    );
    final loop = AgentLoop(provider: provider,
        plugins: [compaction, contextPlugin], seedLog: await fatHistory());
    loop.mountPlugin(compaction);
    loop.mountPlugin(contextPlugin);

    await loop.runTurn(const Input('continue', id: 'now'));
    expect(provider.callCount, 2);
    // Served by the projection: a working-context snapshot, no
    // CompactedEntry, and the request rebuilt from the projection's view
    // — not the raw derive the splice positions address.
    expect(loop.log.whereType<CompactedEntry>(), isEmpty);
    final snapshots = loop.log
        .whereType<PluginStateEntry>()
        .where((e) => e.pluginId == 'tina/dynamic-context')
        .toList();
    expect(snapshots, hasLength(1));
    final sent = provider.requests.last.messages;
    expect(chars(sent), lessThan(130000), reason: 'compacted: ${chars(sent)}');
    expect(textOf(sent), contains('SUMMARY: the earlier work'));
    expect(textOf(sent), contains('question 6'));
    expect(loop.hookFailures, isEmpty);

    // The next overflow stands down: no second summary request, no
    // hook failure from a splice the projection would refuse — the
    // provider policy's typed failure is what an unfittable request gets.
    await loop.runTurn(const Input('more', id: 'again'));
    expect(provider.callCount, 3, reason: 'the real request only');
    expect(loop.hookFailures, isEmpty);
    expect(
        loop.log
            .whereType<PluginStateEntry>()
            .where((e) => e.pluginId == 'tina/dynamic-context'),
        hasLength(1),
        reason: 'one snapshot, not two');
    // /compact says why it stands down rather than failing oddly.
    final command = compaction.commands.single;
    await command.handler('');
    expect(terminal.lines.single, contains('stands down'));
  });

  test('manual splice stands down on the same mount and after resume', () async {
    final provider = ScriptedProvider([
      scriptedReply('manual handoff'),
      scriptedReply('done'),
      scriptedReply('resumed'),
    ]);
    var log = await fatHistory();
    for (final id in ['initial', 'resume']) {
      final compaction = build(context((_) => provider));
      final projection = ContextPlugin(
        readBudgetTokens: () => defaultContextBudgetTokens,
        readResponseReserveTokens: () => defaultContextResponseReserveTokens,
      );
      final loop = AgentLoop(provider: provider,
          plugins: [compaction, projection], seedLog: log);
      loop.mountPlugin(compaction);
      loop.mountPlugin(projection);
      final command = compaction.commands.single;
      if (id == 'initial') {
        await command.handler('');
        expect(terminal.lines.last, contains('Conversation compacted'));
        expect(loop.log.whereType<CompactedEntry>(), isEmpty);
      }
      terminal.lines.clear();
      await command.handler('');
      expect(terminal.lines.single, contains('stands down'));
      await loop.runTurn(Input('continue', id: id));
      expect(loop.hookFailures, isEmpty);
      expect(textOf(provider.requests.last.messages), contains('manual handoff'));
      log = loop.log;
    }
    expect(provider.callCount, 3);
    expect(log.whereType<PluginStateEntry>()
        .where((e) => e.pluginId == 'tina/dynamic-context'), hasLength(1));
  });
}
