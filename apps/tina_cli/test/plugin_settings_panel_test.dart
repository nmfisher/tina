import 'package:tina/src/config_settings_management.dart';
import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina_console/testing.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_settings/tina_settings.dart';
import 'package:tina_tui/tina_tui.dart';
import 'package:tina/session.dart';
import 'package:tina/src/plugin_catalog.dart' show pluginDescriptions;
import 'app_test.dart' show FakeIo;

class _TrackingBackend extends AnsiBackend {
  _TrackingBackend(Stdio io) : super(io: io, ansi: AnsiCapable.yes);
  final surfaces = <BackendSurface>[];
  @override
  BackendSurface createSurface(Rect bounds) {
    final surface = super.createSurface(bounds);
    surfaces.add(surface);
    return surface;
  }
}

void main() {
  late Directory root;
  late Directory project;
  late File config;
  late SessionAssembly app;
  setUp(() {
    root = Directory.systemTemp.createTempSync('plugin-checkboxes-');
    project = Directory('${root.path}/project')..createSync();
    config = File('${root.path}/global')
      ..writeAsStringSync(
          '[default]\nmodel="scripted"\n[plugins]\nenabled=["tina/session-controls", "tina/chat-tui"]\n');
    app = SessionAssembly.start(
        options: AssemblyOptions(
            configPath: config.path, workingDirectory: project.path),
        providerFactory: (_) => ScriptedProvider([]),
        registerPlugins: (registry) => registry.register(
            'acme/notes',
            (_) =>
                throw StateError('Viewing metadata must not load this plugin'),
            description:
                'Summarizes release notes from recent commits and groups changes for the next release.'));
  });
  tearDown(() {
    app.close();
    root.deleteSync(recursive: true);
  });
  final enter = ControlKey(ControlCode.enter);
  final escape = EscapeKey();
  final clearFilter = EscapeKey(); // Local filter, before leaving the grid.
  final space = CharInput(' ');
  final reset = ControlKey(ControlCode.ctrlR);
  final down = ArrowKey(ArrowDirection.down);

  Future<String> drive(List<Object> steps,
      {bool resizeEachKey = true,
      bool scoped = false,
      void Function(Screen, _TrackingBackend)? onReady}) async {
    final io = FakeIo();
    final backend = _TrackingBackend(io);
    final screen = Screen.withBackend(
        io: io,
        backend: backend,
        layout: ScreenLayout.fromSize(100, 24, split: false));
    onReady?.call(screen, backend);
    final editor = LineEditor(screen: screen);
    var index = 0;
    // Former global-editor scenarios now select Global in the shared stack.
    var scopeTabs = scoped ? 0 : 2;
    late SettingsPanel panel;
    panel = SettingsPanel(screen, editor, readEvent: () async {
      if (scopeTabs > 0) {
        scopeTabs--;
        return ControlKey(ControlCode.tab);
      }
      while (index < steps.length && steps[index] is void Function()) {
        (steps[index++] as void Function())();
      }
      if (index >= steps.length) fail('unexpected key read');
      if (resizeEachKey) {
        screen.resize(
            ScreenLayout.fromSize(index.isEven ? 40 : 100, 8, split: false));
      }
      panel.repaint();
      return steps[index++] as InputEvent;
    });
    try {
      await panel.run(
          management: ConfigSettingsManagement(
              pluginDescriptions:
                  pluginDescriptions(app.pluginSettings.registry),
              pluginSettings: app.pluginSettings,
              pluginManager: app.pluginManager,
              scopedSettings: app.settings,
              backend: app.settingsBackend));
      expect(index, steps.length);
      return io.written.toString();
    } finally {
      editor.close();
      screen.dispose();
      io.closeInput();
    }
  }

  for (final scoped in [true]) {
    test(
        'workspace context can be promoted to All while its viewer requires it ($scoped)',
        () async {
      app.pluginSettings.apply(
          'tina/dynamic-context', true, PluginScope.workspace, app.pluginManager);
      app.pluginSettings.apply(
          'tina/dynamic-context-tui', true, PluginScope.session, app.pluginManager);
      app.settings.reload();
      // Use the production settings path for its session override too.
      if (scoped)
        app.settings.set(app.settings.catalog['tina/dynamic-context-tui/enabled'], true,
            PluginScope.session);
      await drive([
        CharInput('Plugin scopes'),
        enter,
        CharInput('tina/dynamic-context'),
        scoped ? ArrowKey(ArrowDirection.left) : ArrowKey(ArrowDirection.right),
        space,
        if (!scoped) escape, // live viewer awaits the context plugin's restart
        clearFilter, escape,
        escape, escape,
      ], resizeEachKey: false, scoped: scoped);
      expect(
          app.pluginSettings.overrideValue('tina/dynamic-context', PluginScope.global),
          true);
      await drive([
        CharInput('Plugin scopes'),
        enter,
        CharInput('tina/dynamic-context-tui'),
        scoped ? ArrowKey(ArrowDirection.left) : ArrowKey(ArrowDirection.right),
        space,
        if (!scoped) escape,
        clearFilter, escape,
        escape, escape,
      ], resizeEachKey: false, scoped: scoped);
      for (final id in ['tina/dynamic-context', 'tina/dynamic-context-tui']) {
        for (final scope in PluginScope.values) {
          expect(app.pluginSettings.overrideValue(id, scope), true,
              reason: '$id ${scope.name}');
        }
      }
      app.close();
      app = SessionAssembly.start(
          options: AssemblyOptions(
              configPath: config.path, workingDirectory: project.path),
          providerFactory: (_) => ScriptedProvider([]),
          registerPlugins: (registry) => registry.register(
              'acme/notes',
              (_) => throw StateError(
                  'Viewing metadata must not load this plugin'),
              description: 'Release notes'));
      for (final id in ['tina/dynamic-context', 'tina/dynamic-context-tui']) {
        expect(app.host.plugins.any((p) => p.id == id), true, reason: id);
        expect(app.pluginSettings.scopedState(id, PluginScope.global).enabled,
            true);
        expect(
            app.pluginSettings.scopedState(id, PluginScope.workspace).enabled,
            true);
        expect(app.pluginSettings.scopedState(id, PluginScope.session).enabled,
            true);
      }
      expect(app.commands['context'], isNotNull);
      final other = Directory('${root.path}/other-workspace')..createSync();
      final independent = SessionAssembly.start(
          options: AssemblyOptions(
              configPath: config.path, workingDirectory: other.path),
          providerFactory: (_) => ScriptedProvider([]),
          registerPlugins: (registry) => registry.register(
              'acme/notes', (_) => throw StateError('Disabled'),
              description: 'Release notes'));
      try {
        expect(independent.commands['context'], isNotNull);
        expect(
            independent.host.plugins.any((p) => p.id == 'tina/dynamic-context'), true);
      } finally {
        independent.close();
      }
    });

    test(
        'All enables mixed overrides even when every scope inherits on ($scoped)',
        () async {
      final goals = app.settings.catalog['tina/goals/enabled'];
      if (scoped) {
        app.settings.set(goals, true, PluginScope.global);
      } else {
        app.pluginSettings
            .apply('tina/goals', true, PluginScope.global, app.pluginManager);
      }
      await drive([
        CharInput('Plugin scopes'),
        enter,
        CharInput('tina/goals'),
        scoped ? ArrowKey(ArrowDirection.left) : ArrowKey(ArrowDirection.right),
        space,
        clearFilter, escape,
        escape, escape,
      ], resizeEachKey: false, scoped: scoped);
      for (final scope in PluginScope.values) {
        expect(
            scoped
                ? app.settings.override(goals, scope)
                : app.pluginSettings.overrideValue('tina/goals', scope),
            true);
      }
    });

    test('narrow plugin grid retains all four columns ($scoped)', () async {
      final output = await drive([
        CharInput('Plugin scopes'),
        enter,
        CharInput('tina/goals'),
        if (scoped)
          ArrowKey(ArrowDirection.left)
        else
          ArrowKey(ArrowDirection.right),
        space,
        clearFilter, escape,
        escape, escape,
      ], resizeEachKey: false, scoped: scoped, onReady: (screen, _) {
        screen.resize(ScreenLayout.fromSize(40, 8, split: false));
      });
      expect(output, matches(RegExp(r'Sess\s+Work\s+Glob\s+All')));
      expect(output, contains('>[✓]'));
      expect(app.pluginSettings.state('tina/goals').enabled, true);
    });

    test('four plugin columns edit individual layers and All ($scoped)',
        () async {
      bool? override(PluginScope scope) => scoped
          ? app.settings.override(
              app.settings.catalog['tina/goals/enabled'], scope) as bool?
          : app.pluginSettings.overrideValue('tina/goals', scope);
      final right = ArrowKey(ArrowDirection.right);
      final output = await drive([
        CharInput('Plugin scopes'),
        enter,
        if (!scoped) ...[
          ArrowKey(ArrowDirection.left),
          ArrowKey(ArrowDirection.left)
        ],
        CharInput('tina/goals'),
        space,
        () {
          expect(override(PluginScope.session), true);
          expect(override(PluginScope.workspace), null);
          expect(override(PluginScope.global), false);
        },
        right,
        space,
        () {
          expect(override(PluginScope.workspace), true);
          expect(override(PluginScope.global), false);
        },
        right,
        space,
        () => expect(PluginScope.values.map(override), [true, true, true]),
        right,
        space,
        () {
          expect(PluginScope.values.map(override), [false, false, false]);
          expect(app.commands['goal'], isNull);
        },
        space,
        () {
          expect(PluginScope.values.map(override), [true, true, true]);
          expect(app.commands['goal'], isNotNull);
        },
        reset,
        () {
          expect(override(PluginScope.session), null);
          expect(override(PluginScope.workspace), null);
          expect(config.readAsStringSync(), isNot(contains("'tina/goals' =")));
          expect(File('${project.path}/.tina/config').readAsStringSync(),
              isNot(contains('enabled =')));
        },
        clearFilter, escape,
        escape, escape,
      ], resizeEachKey: false, scoped: scoped);
      expect(output, matches(RegExp(r'Session\s+Workspace\s+Global\s+All')));
      expect(output, contains('[~]'));
      expect(output, isNot(contains('[-]')));
    });

    for (final narrow in [false, true]) {
      test(
          'selected plugin description is visible without help ($scoped, $narrow)',
          () async {
        final output = await drive([
          CharInput('Plugin scopes'),
          enter,
          CharInput('acme/notes'),
          clearFilter, escape,
          escape, escape,
        ], resizeEachKey: narrow, scoped: scoped);
        expect(output, contains('Summarizes release notes'));
        expect(output, isNot(contains('About acme/notes')));
        expect(app.host.plugins.any((p) => p.id == 'acme/notes'), false);
        if (!narrow) expect(output, contains('release.'));
      });
    }

    test(
        'plugin menu keeps its bounds across toggles, filtering and scopes ($scoped)',
        () async {
      late _TrackingBackend backend;
      late Screen screen;
      late String original;
      late int creations;
      void stable() {
        expect(backend.surfaces.last.bounds.toString(), original);
        expect(backend.surfaces.length, creations,
            reason: 'content changes must retain the menu surface');
      }

      await drive([
        CharInput('Plugin scopes'), enter,
        () {
          original = backend.surfaces.last.bounds.toString();
          creations = backend.surfaces.length;
        },
        down, stable, // selection changes description
        CharInput('tina/goals'), stable,
        space, stable,
        space, stable,
        reset, stable,
        if (scoped) ...[ControlKey(ControlCode.tab), stable],
        CharInput('no-such-plugin'), stable,
        for (var i = 0; i < 'no-such-plugin'.length; i++)
          ControlKey(ControlCode.backspace),
        stable,
        () => screen.resize(ScreenLayout.fromSize(40, 8, split: false)),
        down,
        () {
          final bounds = backend.surfaces.last.bounds;
          final area = dialogArea(screen.layout);
          expect(bounds.width, lessThanOrEqualTo(area.width));
          expect(bounds.height, lessThanOrEqualTo(area.height));
          expect(bounds.right, lessThanOrEqualTo(area.right));
          expect(bounds.bottom, lessThanOrEqualTo(area.bottom));
          expect(bounds.toString(), isNot(original));
          original = bounds.toString();
          creations = backend.surfaces.length;
        },
        space, stable, clearFilter, escape, escape, escape,
      ], resizeEachKey: false, scoped: scoped, onReady: (s, b) {
        screen = s;
        backend = b;
      });
    });
  }

  test('categories, pickers, inline fields and help share one frame', () async {
    late _TrackingBackend backend;
    late Screen screen;
    void stable() {
      final area = dialogArea(screen.layout);
      final expected = dialogBounds(screen.layout,
          preferredWidth: (area.width - 6).clamp(80, 116),
          preferredHeight: (area.height - 2).clamp(22, 32));
      expect(backend.surfaces.last.bounds.toString(), expected.toString());
    }

    final output = await drive([
      stable,
      CharInput('Default model'), enter, stable, escape, stable, escape,
      CharInput('Providers and models'), enter, stable,
      ArrowKey(ArrowDirection.right), down, stable,
      escape, stable, escape, escape,
      CharInput('Model profiles'), enter, stable, escape, stable, escape,
      CharInput('Generation'), enter, stable, escape, stable, escape,
      CharInput('Theme'), enter, stable, down, escape, stable, escape,
      CharInput('Plugin scopes'), enter, stable,
      CharInput('acme/notes'), CharInput('?'), stable,
      () => screen.resize(ScreenLayout.fromSize(40, 8, split: false)),
      down, stable,
      () => screen.resize(ScreenLayout.fromSize(100, 24, split: false)),
      down, stable,
      escape, stable, clearFilter, escape, stable, escape, stable, escape,
    ], resizeEachKey: false, onReady: (s, b) {
      screen = s;
      backend = b;
    });
    for (final category in [
      'Limits',
      'Models',
      'Appearance',
      'Permissions',
      'Plugins'
    ]) {
      expect(output, contains(category));
    }
    expect(output, contains('Settings › Models'));
    expect(output, contains('Choose default model'));
    expect(output, contains('Providers & models'));
    expect(output, contains('Model profiles'));
    expect(output, contains('Model presets · Global'));
    expect(output, contains('Generation · anthropic'));
    expect(output, contains('About acme/notes'));
  });

  test('the presets table writes [profiles] to the config', () async {
    final output = await drive([
      CharInput('Model profiles'), enter, // Models → the table
      CharInput('a'), // add a profile
      CharInput('budget'), enter, // its name, back in the table
      enter, // main cell → the searchable model picker
      CharInput('sonnet'), enter, // pick anthropic/claude-sonnet-4-6
      ControlKey(ControlCode.ctrlS), // save the profile table
      escape, escape, // settings root
    ], resizeEachKey: false);
    // The four-column table rendered.
    expect(output, contains('SUBAGENT'));
    expect(output, contains('APPROVER'));
    final saved = config.readAsStringSync();
    expect(saved, contains('[profiles.budget]'));
    expect(saved, contains('claude-sonnet-4-6'));
    final loaded = loadTinaConfig(path: config.path);
    expect(loaded, isA<TinaConfigOk>());
    expect(loaded.config.profiles['budget']!.main!.model,
        'claude-sonnet-4-6');
    expect(loaded.config.profilesTable, isTrue);
  });

  test('Remembered permissions edits the project instructions field',
      () async {
    final permissions = File('${project.path}/.tina/permissions.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({
        'version': 1,
        'grants': [
          {'path': '/data/ref.pdf', 'access': 'read', 'kind': 'file'}
        ],
      }));
    final output = await drive([
      CharInput('Remembered permissions'), enter,
      enter, // the Project permission instructions row
      CharInput('Deploys read .env; never print values.'), enter,
      escape, // back out of the manager
      escape, escape, // settings root
    ], resizeEachKey: false);
    expect(output, contains('Project permission instructions'));
    final document = jsonDecode(permissions.readAsStringSync()) as Map;
    expect(document.containsKey('instructions'), isFalse);
    expect(app.settings.override(
        app.settings.catalog['tina/mode/classifier_instruction'],
        SettingScope.workspace), 'Deploys read .env; never print values.');
    expect(document['version'], 1);
    expect((document['grants'] as List).single['path'], '/data/ref.pdf',
        reason: 'the grants survive the instructions edit');
  });

  test(
      'disabled plugin descriptions come from registration and open fully on narrow screens',
      () async {
    final output = await drive([
      CharInput('Plugin scopes'),
      enter,
      CharInput('acme/notes'),
      CharInput('?'),
      down,
      down,
      escape,
      clearFilter, escape,
      escape, escape,
    ]);
    expect(output, contains('Summarizes release notes'));
    expect(output, contains('About acme/notes'));
    expect(app.host.plugins.any((p) => p.id == 'acme/notes'), false);
    final metadata = pluginDescriptions(app.pluginSettings.registry);
    for (final id in {
      ...app.pluginSettings.registry.ids,
      ...app.pluginSettings.requiredIds
    }) {
      expect(metadata[id], isNotEmpty, reason: id);
    }
  });

  test('About wraps the full plugin description within the menu width',
      () async {
    final output = await drive([
      CharInput('Plugin scopes'),
      enter,
      CharInput('acme/notes'),
      CharInput('?'),
      escape,
      clearFilter, escape,
      escape, escape,
    ], resizeEachKey: false);
    expect(output, contains('About acme/notes'));
    expect(output, contains('Summarizes release notes'));
    expect(output, contains('next release.'));
  });

  test(
      'checkboxes save globally, load live, retain selection and reset inheritance',
      () async {
    final output = await drive([
      CharInput('Plugin scopes'),
      enter,
      CharInput('tina/goals'),
      space,
      () {
        expect(app.commands['goal'], isNotNull);
        expect(config.readAsStringSync(), contains("'tina/goals' = true"));
      },
      space,
      () => expect(app.commands['goal'], isNull),
      enter,
      () => expect(app.commands['goal'], isNotNull),
      reset,
      () {
        expect(
            app.settings.override(
                app.settings.catalog['tina/goals/enabled'], PluginScope.global),
            isNull);
      },
      clearFilter, escape,
      escape, escape,
    ]);
    expect(output, matches(RegExp(r'tina/goals[^\n]*\[✓\]')));
    expect(output, matches(RegExp(r'tina/goals[^\n]*\[ \]')));
    expect(app.commands['plugins'], isNull);
    expect(app.commands.all.any((command) => command.name == 'plugins'), false);
  });

  test(
      'workspace and session checkboxes preserve precedence without copying global list',
      () async {
    app.pluginSettings
        .apply('tina/goals', true, PluginScope.global, app.pluginManager);
    app.settings.reload();
    await drive([
      CharInput('Plugin scopes'), enter, ArrowKey(ArrowDirection.left), // workspace
      CharInput('tina/goals'), space,
      () {
        expect(app.commands['goal'], isNull);
        expect(app.pluginSettings.state('tina/goals').source, 'workspace');
      },
      clearFilter, escape, escape, escape,
    ]);
    final workspace = File('${project.path}/.tina/config');
    final persisted = workspace.readAsStringSync();
    expect(persisted, isNot(contains('enabled =')));
    await drive([
      CharInput('Plugin scopes'), enter, ArrowKey(ArrowDirection.left),
      ArrowKey(ArrowDirection.left), // session
      CharInput('tina/goals'), space,
      () {
        expect(app.commands['goal'], isNotNull);
        expect(app.pluginSettings.state('tina/goals').source, 'session');
      },
      reset,
      () => expect(app.commands['goal'], isNull),
      clearFilter, escape, escape, escape,
    ]);
    expect(workspace.readAsStringSync(), persisted);
    expect(
        app.pluginSettings
            .scopedState('tina/goals', PluginScope.global)
            .enabled,
        true);
  });

  test(
      'plugin saves preserve unsaved general settings and required plugins stay locked',
      () async {
    config.writeAsStringSync('${config.readAsStringSync()}\n'
        '[providers.anthropic]\nmodels = ["scripted", "next-model"]\n');
    final output = await drive([
      CharInput('Default model'),
      enter,
      CharInput('next-model'),
      enter, escape,
      CharInput('Plugin scopes'),
      enter,
      CharInput('tina/goals'),
      space,
      clearFilter, escape, escape,
      CharInput('Plugin scopes'),
      enter,
      CharInput('tina/tools'),
      space,
      clearFilter, escape,
      escape, escape,
    ]);
    expect(loadTinaConfig(path: config.path).config.model, 'next-model');
    expect(app.commands['goal'], isNotNull);
    expect(app.pluginSettings.state('tina/tools').source, 'required');
    expect(output, contains('required'));
    expect(
        app.settings.override(
            app.settings.catalog['tina/tools/enabled'], PluginScope.global),
        isNot(false));
  });

  test(
      'restart-only checkboxes report pending restart without constructing a store',
      () async {
    final output = await drive([
      CharInput('Plugin scopes'),
      enter,
      CharInput('tina/persistence'),
      space,
      clearFilter, escape,
      escape, escape,
    ]);
    expect(app.host.plugins.any((p) => p.id == 'tina/persistence'), false);
    expect(app.pluginSettings.state('tina/persistence').enabled, true);
    // Full status is available even when the small terminal clips a row.
    expect(app.pluginSettings.status('tina/persistence', app.pluginManager),
        contains('pending restart'));
    expect(output, matches(RegExp(r'tina/persiste[^\n]*\[✓\]')));
  });
}
