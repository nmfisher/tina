import 'support/session_connection.dart';
import 'dart:io';
import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_persistence/tina_persistence.dart';
import 'package:tina/session.dart';
import 'package:tina/src/console_catalog.dart';
import 'package:tina_cwd_tui/tina_cwd_tui.dart';
import 'package:tina_dynamic_context/tina_dynamic_context.dart';

void main() {
  test('legacy system-instruction selections retain their enabled state', () {
    expect(pluginBaseline(['tina/persona'], selectionVersion: 2),
        ['tina/system-instruction']);
    expect(
        parsePluginOverrides({
          'overrides': {'tina/persona': false}
        }),
        {'tina/system-instruction': false});
    expect(
        parsePluginOverrides({
          'overrides': {'tina/system-instruction': true, 'tina/persona': false}
        }),
        {'tina/system-instruction': true});
  });

  test('legacy context-plugin selections (pre-rename) keep their state', () {
    expect(
        pluginBaseline(['tina/context', 'tina/context-tui'],
            selectionVersion: 2),
        ['tina/dynamic-context', 'tina/dynamic-context-tui']);
    expect(
        parsePluginOverrides({
          'overrides': {'tina/context': false}
        }),
        {'tina/dynamic-context': false});
    expect(
        parsePluginOverrides({
          'overrides': {'tina/dynamic-context': true, 'tina/context': false}
        }),
        {'tina/dynamic-context': true});
  });

  late Directory workspace;
  late File config;
  setUp(() {
    workspace = Directory.systemTemp.createTempSync('tina-plugin-config-');
    config = File('${workspace.path}/config');
  });
  tearDown(() => workspace.deleteSync(recursive: true));

  SessionAssembly assemble({String? sessionId}) => SessionAssembly.start(
        options: AssemblyOptions(
            configPath: config.path,
            workingDirectory: workspace.path,
            sessionId: sessionId),
        providerFactory: (_) => ScriptedProvider([scriptedReply('done')]),
      );

  test('an old config naming tina/context mounts both current plugins '
      'and reports neither legacy id as skipped', () {
    config.writeAsStringSync(
      '[default]\nmodel="scripted"\n[plugins.overrides]\n'
      '"tina/context"=true\n"tina/context-tui"=true\n',
    );
    final assembly = assemble();
    addTearDown(assembly.close);

    expect(assembly.host.plugins.whereType<ContextPlugin>(), hasLength(1),
        reason: 'Skipped ${assembly.pluginSettings.skippedPluginIds}');
    expect(
      assembly.host.plugins
          .where((plugin) => plugin.id == 'tina/dynamic-context-tui'),
      hasLength(1),
    );
    expect(assembly.pluginSettings.skippedPluginIds,
        isNot(contains('tina/context')));
    expect(assembly.pluginSettings.skippedPluginIds,
        isNot(contains('tina/context-tui')));
  });

  test('raw enabled baselines canonicalize legacy ids without skip notices',
      () {
    config.writeAsStringSync('''
[default]
model = "scripted"
[plugins]
enabled = [
  "tina/tools",
  "tina/persistence",
  "tina/context",
  "tina/context-tui",
]
''');
    final assembly = assemble();
    addTearDown(assembly.close);

    expect(assembly.host.plugins.whereType<ContextPlugin>(), hasLength(1));
    expect(
      assembly.host.plugins
          .any((plugin) => plugin.id == 'tina/dynamic-context-tui'),
      isTrue,
    );
    expect(assembly.pluginSettings.skippedPluginIds, isEmpty);
  });

  test('SQLite resume restores legacy plugin override keys', () async {
    final initial = assemble();
    await initial.host.send('create session');
    final sessionId = initial.host.session.id;
    initial.close();

    final storePath = defaultSessionStorePath(workspace.path);
    final store = SessionStore.open(storePath);
    store.append(sessionId, [
      PluginStateEntry.snapshot(
        pluginId: 'tina/persistence',
        stateKey: 'settings',
        schemaVersion: 1,
        value: {
          'overrides': {
            'tina/context/enabled': false,
            'tina/dynamic-context/enabled': true,
            'tina/context-tui/enabled': true,
          },
        },
        at: DateTime.now().toUtc().toIso8601String(),
      ).withSeq(store.readEntries(sessionId).length),
    ]);
    store.close();

    final resumed = assemble(sessionId: sessionId);
    addTearDown(resumed.close);
    expect(resumed.pluginSettings.sessionOverrides, {
      'tina/dynamic-context': true,
      'tina/dynamic-context-tui': true,
    });
    expect(resumed.pluginSettings.skippedPluginIds, isEmpty);
    expect(resumed.host.plugins.whereType<ContextPlugin>(), hasLength(1));
    expect(
      resumed.host.plugins
          .any((plugin) => plugin.id == 'tina/dynamic-context-tui'),
      isTrue,
    );
  });

  test('CWD plugin uses the session workspace and supports live toggling', () {
    final assembly = assemble();
    addTearDown(assembly.close);
    CwdView view() => createConsoleView(
        assembly.host.plugins
            .singleWhere((plugin) => plugin.id == 'tina/cwd-tui'),
        connection: testConnection(host: assembly.host)) as CwdView;
    expect(view().workingDirectory, workspace.absolute.path);
    expect(view(), isNot(same(view())));
    assembly.pluginSettings.apply(
        'tina/cwd-tui', false, PluginScope.session, assembly.pluginManager);
    expect(assembly.host.plugins.any((plugin) => plugin.id == 'tina/cwd-tui'),
        isFalse);
    assembly.pluginSettings.apply(
        'tina/cwd-tui', true, PluginScope.session, assembly.pluginManager);
    expect(view().workingDirectory, workspace.absolute.path);
  });

  test('defaults mount the selected first-party plugins and persist a turn',
      () async {
    final assembly = assemble();
    addTearDown(assembly.close);
    expect(
        assembly.host.config.plugins
            .whereType<PersistencePlugin>()
            .single
            .store
            .list(),
        isEmpty,
        reason: 'startup alone is not session activity');
    expect(assembly.host.config.plugins.map((p) => p.id),
        containsAll(defaultPluginIds));
    expect(
        assembly.commands.all.map((c) => c.name),
        containsAll([
          'plan',
          'goal',
          'mode',
          'model',
          'compact',
          'clear',
          'settings',
          'quit'
        ]));
    for (final legacy in ['session', 'sessions', 'resume', 'save']) {
      expect(assembly.commands[legacy], isNull,
          reason: 'session command ports are explicitly deferred');
    }
    expect(
        assembly.host.config.plugins.expand((p) => p.tools).map((t) => t.name),
        containsAll(['update_plan', 'launch_subagent', 'subagent']));
    await assembly.host.send('hello');
    final persistence =
        assembly.host.config.plugins.whereType<PersistencePlugin>().single;
    expect(persistence.store.readEntries(assembly.host.session.id), isNotEmpty);
    expect(persistence.store.list(), hasLength(1));
    expect(File(defaultSessionStorePath(workspace.path)).existsSync(), isTrue);
    expect(assembly.host.config.plugins.any((p) => p.id == 'tina/workflows'),
        isFalse);
  });

  test('an explicit empty list disables feature plugins and all store I/O',
      () async {
    config
        .writeAsStringSync('[default]\nmodel="test"\n[plugins]\nenabled=[]\n');
    final assembly = assemble();
    addTearDown(assembly.close);
    expect(
        assembly.host.config.plugins.map((p) => p.id),
        unorderedEquals([
          'tina/system-instruction',
          'tina/providers',
          'tina/mode',
          'tina/approvals-tui',
          'tina/approvals',
          'tina/tools'
        ]));
    await assembly.host.send('hello');
    expect(assembly.commands['plan'], isNull);
    expect(assembly.commands['goal'], isNull);
    expect(File(defaultSessionStorePath(workspace.path)).existsSync(), isFalse);
  });

  test('multiline TOML and comments select exactly the named feature plugins',
      () {
    config.writeAsStringSync('''
[default]
model = "test"
[plugins]
enabled = [
  "tina/plans", # opt in to just plans
]
''');
    final assembly = assemble();
    addTearDown(assembly.close);
    expect(assembly.commands['plan'], isNotNull);
    expect(assembly.commands['goal'], isNull);
    expect(File(defaultSessionStorePath(workspace.path)).existsSync(), isFalse);
  });

  test('malformed plugin selections fail without creating a store or provider',
      () {
    for (final setting in [
      'enabled=["plans"]',
      'enabled=["tina/plans", "tina/plans"]',
      'enabled=true',
      'enabled=[42]',
      'enabld=[]',
      'enabled=[',
    ]) {
      config
          .writeAsStringSync('[default]\nmodel="test"\n[plugins]\n$setting\n');
      var built = false;
      expect(
          () => SessionAssembly.start(
                options: AssemblyOptions(
                    configPath: config.path, workingDirectory: workspace.path),
                providerFactory: (_) {
                  built = true;
                  return ScriptedProvider([]);
                },
              ),
          throwsA(anyOf(isA<FormatException>(), isA<ArgumentError>())));
      expect(built, isFalse);
      expect(
          File(defaultSessionStorePath(workspace.path)).existsSync(), isFalse);
    }
  });

  // Unknown plugin IDS are not malformed selections: a packaged binary's
  // registry is a subset of what a native checkout may know, so boot
  // degrades gracefully - the id is skipped, recorded on the settings and
  // the snapshot, and the session still builds. Malformed SHAPES above
  // keep failing closed.
  test('unknown plugin ids skip and boot without a store', () {
    for (final setting in [
      'enabled=["acme/missing"]',
      'enabled=["tina/workflows"]',
    ]) {
      config
          .writeAsStringSync('[default]\nmodel="test"\n[plugins]\n$setting\n');
      var built = false;
      final assembly = SessionAssembly.start(
        options: AssemblyOptions(
            configPath: config.path, workingDirectory: workspace.path),
        providerFactory: (_) {
          built = true;
          return ScriptedProvider([]);
        },
      );
      addTearDown(assembly.close);
      expect(built, isTrue, reason: '$setting degrades gracefully');
      expect(assembly.pluginSettings.skippedPluginIds, isNotEmpty,
          reason: setting);
      expect(assembly.host.config.skippedPlugins,
          assembly.pluginSettings.skippedPluginIds);
      expect(
          File(defaultSessionStorePath(workspace.path)).existsSync(), isFalse,
          reason: 'persistence was never enabled');
    }
  });

  test('resume cannot silently bypass disabled persistence', () {
    config
        .writeAsStringSync('[default]\nmodel="test"\n[plugins]\nenabled=[]\n');
    expect(
        () => SessionAssembly.start(
              options: AssemblyOptions(
                  configPath: config.path,
                  workingDirectory: workspace.path,
                  sessionId: 'old'),
              providerFactory: (_) => ScriptedProvider([]),
            ),
        throwsArgumentError);
  });

  test('the global config path honors the supplied home', () {
    final global = File('${workspace.path}/.tina/config');
    global.parent.createSync();
    global
        .writeAsStringSync('[default]\nmodel="test"\n[plugins]\nenabled=[]\n');
    final result = loadTinaConfig(environment: {'HOME': workspace.path});
    expect(result.config.plugins, legacyProfilePlugins);
  });
}
